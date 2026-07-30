//! CodeView type parsing (the PDB's TPI stream).
//!
//! The standard library parses PDB *symbols* but not *types*, so this is
//! hand-rolled. We only decode what's needed to render a value: the shape
//! (integer, pointer, struct...), the size, and the name.
//!
//! Zig's great advantage here: it writes real Zig type names into the type
//! records ("[]const u8", "?*Node", "ErrorSet!void"), so the name alone tells
//! us how a value should be presented.

const std = @import("std");

const Self = @This();

/// CodeView leaf record kinds we understand.
const LF = struct {
    const modifier: u16 = 0x1001;
    const pointer: u16 = 0x1002;
    const procedure: u16 = 0x1008;
    const field_list: u16 = 0x1203;
    const bitfield: u16 = 0x1205;
    const array: u16 = 0x1503;
    const class: u16 = 0x1504;
    const structure: u16 = 0x1505;
    const @"union": u16 = 0x1506;
    const @"enum": u16 = 0x1507;
    const enumerate: u16 = 0x1502;
    const index: u16 = 0x1404;
    const member: u16 = 0x150d;
    const static_member: u16 = 0x150e;
    const method: u16 = 0x150f;
    const nested_type: u16 = 0x1510;
    const one_method: u16 = 0x1511;
};

pub const Member = struct {
    name: []const u8,
    offset: u32,
    type_index: u32,
};

/// One named value of an enum. Zig error sets are lowered to enums too, so
/// this is what turns `142` into `error.InvalidInput`.
pub const EnumMember = struct {
    name: []const u8,
    value: u64,
};

pub const Kind = union(enum) {
    void,
    boolean: struct { size: u8 },
    integer: struct { size: u8, signed: bool },
    float: struct { size: u8 },
    pointer: struct { child: u32, size: u8 },
    array: struct { child: u32, size: u32 },
    structure: struct { size: u32, members: []const Member, is_union: bool = false },
    enumeration: struct { underlying: u32, members: []const EnumMember },
    /// Known to exist, but we can't render it meaningfully.
    unknown,
};

pub const Type = struct {
    name: []const u8,
    kind: Kind,

    pub fn size(self: Type, types: *const Self) u32 {
        return switch (self.kind) {
            .void => 0,
            .boolean => |b| b.size,
            .integer => |i| i.size,
            .float => |f| f.size,
            .pointer => |p| p.size,
            .array => |a| a.size,
            .structure => |s| s.size,
            .enumeration => |e| if (types.resolve(e.underlying)) |u| u.size(types) else 4,
            .unknown => 0,
        };
    }
};

arena: std.heap.ArenaAllocator,
/// Raw TPI record bytes, indexed by `offsets`.
records: []const u8,
/// Byte offset of each record, indexed by (type_index - first_index).
offsets: []u32,
first_index: u32,
/// Resolved records, cached because struct members are parsed eagerly.
cache: std.AutoHashMapUnmanaged(u32, Type),
/// Complete (non-forward-reference) tag records by name. CodeView refers to
/// aggregates through stub "forward reference" records whose member list is
/// empty; the real definition is a separate record with the same name.
complete_by_name: std.StringHashMapUnmanaged(u32),
/// Nesting depth of the current `resolve` call, to break reference cycles in
/// corrupt records. See `max_resolve_depth`.
resolve_depth: u16 = 0,

/// A modifier or pointer record whose target is itself (or a cycle of them)
/// would recurse forever: `resolve` writes the cache only *after* `parseRecord`
/// returns, so the cache cannot break the loop. Real Zig types nest nowhere
/// near this deep.
const max_resolve_depth: u16 = 32;

pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
    self.complete_by_name.deinit(gpa);
    self.cache.deinit(gpa);
    gpa.free(self.offsets);
    gpa.free(self.records);
    self.arena.deinit();
}

/// `stream_bytes` is the whole TPI stream, header included. Takes ownership.
pub fn init(gpa: std.mem.Allocator, stream_bytes: []const u8) !Self {
    if (stream_bytes.len < 24) return error.InvalidTpiStream;
    // TpiStreamHeader: version, header_size, type_index_begin, type_index_end,
    // type_record_bytes, then hash table info we don't need.
    const header_size = std.mem.readInt(u32, stream_bytes[4..8], .little);
    const index_begin = std.mem.readInt(u32, stream_bytes[8..12], .little);
    const index_end = std.mem.readInt(u32, stream_bytes[12..16], .little);
    if (header_size >= stream_bytes.len or index_end < index_begin) return error.InvalidTpiStream;

    var offsets: std.ArrayList(u32) = .empty;
    errdefer offsets.deinit(gpa);
    // The header's index range is a hint, and a corrupt one can claim four
    // billion records. Clamp it by what the stream could physically hold: the
    // smallest possible record is 2 bytes of length plus a 2-byte leaf kind.
    const claimed = index_end - index_begin;
    try offsets.ensureTotalCapacity(gpa, @min(claimed, stream_bytes.len / 4));

    // Records are laid out back to back: u16 length, then that many bytes
    // starting with the u16 leaf kind.
    var cursor: u32 = header_size;
    while (cursor + 2 <= stream_bytes.len) {
        const len = std.mem.readInt(u16, stream_bytes[cursor..][0..2], .little);
        if (len < 2 or cursor + 2 + len > stream_bytes.len) break;
        try offsets.append(gpa, cursor + 2);
        cursor += 2 + len;
    }

    var self: Self = .{
        .arena = std.heap.ArenaAllocator.init(gpa),
        .records = stream_bytes,
        .offsets = try offsets.toOwnedSlice(gpa),
        .first_index = index_begin,
        .cache = .empty,
        .complete_by_name = .empty,
    };
    try self.indexCompleteRecords(gpa);
    return self;
}

/// One pass over every record to note where each aggregate's *complete*
/// definition lives, so forward references can be redirected to it.
fn indexCompleteRecords(self: *Self, gpa: std.mem.Allocator) !void {
    const names = self.arena.allocator();
    for (self.offsets, 0..) |offset, slot| {
        var r: Reader = .{ .bytes = self.records, .pos = offset };
        const leaf = r.readU16() catch continue;
        switch (leaf) {
            LF.structure, LF.class, LF.@"union", LF.@"enum" => {},
            else => continue,
        }
        _ = r.readU16() catch continue; // member count
        const props = r.readU16() catch continue;
        if ((props & 0x80) != 0) continue; // a forward reference, skip

        // Skip to the name, whose position depends on the leaf kind.
        switch (leaf) {
            LF.structure, LF.class => {
                _ = r.readU32() catch continue; // field list
                _ = r.readU32() catch continue; // derived
                _ = r.readU32() catch continue; // vtable shape
                _ = r.numeric() catch continue; // size
            },
            LF.@"union" => {
                _ = r.readU32() catch continue; // field list
                _ = r.numeric() catch continue; // size
            },
            LF.@"enum" => {
                _ = r.readU32() catch continue; // underlying type
                _ = r.readU32() catch continue; // field list
            },
            else => unreachable,
        }
        const name = r.name(names) catch continue;
        if (name.len == 0) continue;
        // First definition wins; duplicates are the same type from other
        // translation units.
        _ = try self.complete_by_name.getOrPutValue(gpa, name, @intCast(self.first_index + slot));
    }
}

/// The index of a named aggregate — a struct, union or enum — or null.
///
/// WHY A LOOKUP BY NAME EXISTS AT ALL, given that everything else here is by
/// index: a generic's type arguments are only recorded in its *name*.
/// `hash_map.HashMapUnmanaged(u32,u32,...)` has no member whose type is the key
/// type, so the only way to render a map's keys is to take `u32` out of the name
/// and find it. See `Value.formatHashMap`.
///
/// Primitives are deliberately absent: they have fixed indices and no record, so
/// `simpleType` answers for them and a caller has to try both.
pub fn indexOfName(self: *const Self, name: []const u8) ?u32 {
    return self.complete_by_name.get(name);
}

/// Turn a type index into something renderable. Returns null for indices we
/// can't make sense of, which callers show as a raw hex dump.
pub fn resolve(self: *const Self, index: u32) ?Type {
    if (index < 0x1000) return simpleType(index);
    // Cache first: it is authoritative once populated, and this is the hot path
    // (every struct member of every rendered value lands here). It also lets a
    // `forTesting` instance work with no record bytes at all.
    if (self.cache.get(index)) |cached| return cached;
    const slot = index - self.first_index;
    if (slot >= self.offsets.len) return null;

    // resolve() is logically const, but memoizes; the mutation is invisible.
    const mutable: *Self = @constCast(self);
    if (mutable.resolve_depth >= max_resolve_depth) return null;
    mutable.resolve_depth += 1;
    defer mutable.resolve_depth -= 1;
    const parsed = mutable.parseRecord(self.offsets[slot]) catch return null;
    mutable.cache.put(mutable.arena.child_allocator, index, parsed) catch {};
    return parsed;
}

/// A type table built from `(index, type)` pairs instead of from a TPI stream.
///
/// Only `cache` is populated; `resolve` consults it before touching the record
/// bytes, so no records are needed. `Type` values may point at static literals or
/// at a caller-owned arena — nothing here takes ownership of names or member lists,
/// so whatever they point at must outlive the table.
///
/// It was `forTesting`, and it existed so the value formatter could be tested
/// without synthesising CodeView records by hand. **DWARF is now a real caller**:
/// `DwarfInfo` produces exactly this shape, which is what let the ELF side reuse the
/// whole renderer instead of growing a second type model. The rename is the point —
/// a production path calling something named `forTesting` invites someone to
/// "clean it up".
pub fn fromEntries(gpa: std.mem.Allocator, entries: []const struct { u32, Type }) !Self {
    var self: Self = .{
        .arena = std.heap.ArenaAllocator.init(gpa),
        // Zero-length but properly allocated, so `deinit` can free them like
        // any other instance.
        .records = try gpa.alloc(u8, 0),
        .offsets = try gpa.alloc(u32, 0),
        .first_index = 0x1000,
        .cache = .empty,
        .complete_by_name = .empty,
    };
    errdefer self.deinit(gpa);
    for (entries) |entry| {
        // Below 0x1000, `simpleType` answers first and this entry would never be
        // consulted. Skipped rather than asserted: with a real producer feeding
        // this, an index that cannot be addressed is bad input, and bad input must
        // not take the process down. `DwarfInfo.biased` is what keeps it from
        // happening in the first place.
        if (entry[0] < 0x1000) continue;
        try self.cache.put(gpa, entry[0], entry[1]);
    }
    return self;
}

/// Builtin types have no record: the index itself encodes the type. The low
/// byte is the kind and bits 8-11 the "mode" (non-zero means pointer-to).
fn simpleType(index: u32) ?Type {
    const mode = (index >> 8) & 0xf;
    const kind = index & 0xff;
    // Modes 1-6 are the assigned pointer modes (near/far/huge/near32/far32/
    // near64; x64 only ever uses near64). Treating 7-15 as pointers too meant
    // any corrupt index rendered as a plausible `*anyopaque` instead of being
    // reported as unknown.
    if (mode > 6) return null;
    if (mode != 0) {
        // A pointer to a builtin. Name it after what it points at; CodeView
        // can't distinguish Zig's `*T` from `[*]T`, so `*T` is as close as we
        // can honestly get.
        const child_name = if (simpleType(kind)) |c| c.name else "anyopaque";
        return .{
            .name = pointerName(child_name),
            .kind = .{ .pointer = .{ .child = kind, .size = 8 } },
        };
    }
    return switch (kind) {
        0x03 => .{ .name = "void", .kind = .void },
        0x10, 0x68 => .{ .name = "i8", .kind = .{ .integer = .{ .size = 1, .signed = true } } },
        0x20, 0x69, 0x70 => .{ .name = "u8", .kind = .{ .integer = .{ .size = 1, .signed = false } } },
        0x11, 0x72 => .{ .name = "i16", .kind = .{ .integer = .{ .size = 2, .signed = true } } },
        0x21, 0x73 => .{ .name = "u16", .kind = .{ .integer = .{ .size = 2, .signed = false } } },
        0x12, 0x74 => .{ .name = "i32", .kind = .{ .integer = .{ .size = 4, .signed = true } } },
        0x22, 0x75 => .{ .name = "u32", .kind = .{ .integer = .{ .size = 4, .signed = false } } },
        0x13, 0x76 => .{ .name = "i64", .kind = .{ .integer = .{ .size = 8, .signed = true } } },
        0x23, 0x77 => .{ .name = "u64", .kind = .{ .integer = .{ .size = 8, .signed = false } } },
        // T_OCT / T_UOCT: 128-bit integers. Zig's `i128`/`u128` are ordinary
        // types and reached the formatter as `<unknown type 0x14>` until these
        // were mapped. 0x78/0x79 are the T_INT128/T_UINT128 spellings other
        // producers use for the same thing.
        0x14, 0x78 => .{ .name = "i128", .kind = .{ .integer = .{ .size = 16, .signed = true } } },
        0x24, 0x79 => .{ .name = "u128", .kind = .{ .integer = .{ .size = 16, .signed = false } } },
        0x40 => .{ .name = "f32", .kind = .{ .float = .{ .size = 4 } } },
        0x41 => .{ .name = "f64", .kind = .{ .float = .{ .size = 8 } } },
        // T_REAL16: Zig has f16. f80/f128 (T_REAL80 = 0x42, T_REAL128 = 0x43)
        // are deliberately left out until the formatter can render them; a
        // wrong number is worse than an honest "<float>".
        0x46 => .{ .name = "f16", .kind = .{ .float = .{ .size = 2 } } },
        0x30 => .{ .name = "bool", .kind = .{ .boolean = .{ .size = 1 } } },
        0x31 => .{ .name = "bool16", .kind = .{ .boolean = .{ .size = 2 } } },
        0x32 => .{ .name = "bool32", .kind = .{ .boolean = .{ .size = 4 } } },
        else => null,
    };
}

/// Comptime table of `*T` names for the builtin types, so `simpleType` can
/// name pointers without needing an allocator.
fn pointerName(child: []const u8) []const u8 {
    const names = .{ "u8", "i8", "u16", "i16", "u32", "i32", "u64", "i64", "f32", "f64", "bool", "void" };
    inline for (names) |name| {
        if (std.mem.eql(u8, child, name)) return "*" ++ name;
    }
    return "*anyopaque";
}

/// What a record that we could read but cannot trust resolves to. Better an
/// honest "unknown" than a fabricated size.
const unparseable: Type = .{ .name = "?", .kind = .unknown };

/// Sizes come out of numeric leaves as u64, but a Type stores u32. A value that
/// does not fit means the record is corrupt: `@intCast` used to panic on it,
/// killing the session over one bad type.
fn castSize(bytes: u64) ?u32 {
    return std.math.cast(u32, bytes);
}

fn parseRecord(self: *Self, offset: u32) !Type {
    var r: Reader = .{ .bytes = self.records, .pos = offset };
    const leaf = try r.readU16();
    switch (leaf) {
        LF.modifier => {
            // const/volatile wrapper: transparent for our purposes.
            const underlying = try r.readU32();
            return self.resolve(underlying) orelse Type{ .name = "?", .kind = .unknown };
        },
        LF.pointer => {
            const child = try r.readU32();
            const attr = try r.readU32();
            const size: u8 = @intCast((attr >> 13) & 0x3f);
            const name = if (self.resolve(child)) |c|
                try std.fmt.allocPrint(self.arena.allocator(), "*{s}", .{c.name})
            else
                "*anyopaque";
            return .{ .name = name, .kind = .{ .pointer = .{
                .child = child,
                .size = if (size == 0) 8 else size,
            } } };
        },
        LF.array => {
            const child = try r.readU32();
            _ = try r.readU32(); // index type, always an integer
            const bytes = try r.numeric();
            const name = try r.name(self.arena.allocator());
            return .{
                .name = if (name.len > 0) name else "[_]",
                .kind = .{ .array = .{ .child = child, .size = castSize(bytes) orelse return unparseable } },
            };
        },
        LF.structure, LF.class, LF.@"union" => {
            _ = try r.readU16(); // member count
            const props = try r.readU16();
            const field_list = try r.readU32();
            if (leaf != LF.@"union") {
                _ = try r.readU32(); // derived
                _ = try r.readU32(); // vtable shape
            }
            const bytes = try r.numeric();
            const name = try r.name(self.arena.allocator());

            // A forward reference is a stub with no members. Redirect to the
            // complete definition, which is what actually describes the type.
            if ((props & 0x80) != 0) {
                if (self.complete_by_name.get(name)) |complete| {
                    const complete_slot = complete - self.first_index;
                    if (complete_slot < self.offsets.len and self.offsets[complete_slot] != offset)
                        return self.parseRecord(self.offsets[complete_slot]);
                }
                return .{
                    .name = name,
                    .kind = .{ .structure = .{ .size = castSize(bytes) orelse return unparseable, .members = &.{} } },
                };
            }
            const members = self.parseFieldList(field_list) catch &[_]Member{};
            return .{
                .name = name,
                .kind = .{ .structure = .{
                    .size = castSize(bytes) orelse return unparseable,
                    .members = members,
                    .is_union = leaf == LF.@"union",
                } },
            };
        },
        LF.@"enum" => {
            _ = try r.readU16(); // member count
            const props = try r.readU16();
            const underlying = try r.readU32();
            const field_list = try r.readU32();
            const name = try r.name(self.arena.allocator());

            if ((props & 0x80) != 0) {
                if (self.complete_by_name.get(name)) |complete| {
                    const complete_slot = complete - self.first_index;
                    if (complete_slot < self.offsets.len and self.offsets[complete_slot] != offset)
                        return self.parseRecord(self.offsets[complete_slot]);
                }
            }
            return .{ .name = name, .kind = .{ .enumeration = .{
                .underlying = underlying,
                .members = self.parseEnumerates(field_list) catch &.{},
            } } };
        },
        LF.procedure => return .{ .name = "fn", .kind = .unknown },
        else => return .{ .name = "?", .kind = .unknown },
    }
}

fn parseFieldList(self: *Self, index: u32) ![]const Member {
    if (index < self.first_index) return &.{};
    const slot = index - self.first_index;
    if (slot >= self.offsets.len) return &.{};

    const start = self.offsets[slot];
    var r: Reader = .{ .bytes = self.records, .pos = start };
    if (try r.readU16() != LF.field_list) return &.{};

    // The list ends where the next record starts.
    const end = if (slot + 1 < self.offsets.len) self.offsets[slot + 1] - 2 else self.records.len;

    var members: std.ArrayList(Member) = .empty;
    const gpa = self.arena.allocator();
    while (r.pos + 4 <= end) {
        const kind = try r.readU16();
        switch (kind) {
            LF.member => {
                _ = try r.readU16(); // attributes
                const type_index = try r.readU32();
                const offset = try r.numeric();
                const name = try r.name(gpa);
                try members.append(gpa, .{
                    .name = name,
                    .offset = @intCast(offset),
                    .type_index = type_index,
                });
            },
            // Members we skip: they carry no runtime storage.
            LF.static_member, LF.nested_type, LF.method, LF.one_method => break,
            else => break,
        }
        r.alignTo4();
    }
    return members.toOwnedSlice(gpa);
}

/// Collect an enum's named values. Long lists (a big error set, for example)
/// are split across records chained by LF_INDEX, so follow the chain.
fn parseEnumerates(self: *Self, first_list: u32) ![]const EnumMember {
    const gpa = self.arena.allocator();
    var members: std.ArrayList(EnumMember) = .empty;

    var list_index = first_list;
    var guard: u32 = 0;
    while (list_index >= self.first_index and guard < 256) : (guard += 1) {
        const slot = list_index - self.first_index;
        if (slot >= self.offsets.len) break;
        const start = self.offsets[slot];
        var r: Reader = .{ .bytes = self.records, .pos = start };
        if (try r.readU16() != LF.field_list) break;
        const end = if (slot + 1 < self.offsets.len) self.offsets[slot + 1] - 2 else self.records.len;

        var continuation: ?u32 = null;
        while (r.pos + 4 <= end) {
            const kind = r.readU16() catch break;
            switch (kind) {
                LF.enumerate => {
                    _ = r.readU16() catch break; // attributes
                    const value = r.numeric() catch break;
                    const name = r.name(gpa) catch break;
                    try members.append(gpa, .{ .name = name, .value = value });
                },
                LF.index => {
                    _ = r.readU16() catch break; // padding
                    continuation = r.readU32() catch break;
                    break;
                },
                else => break,
            }
            r.alignTo4();
        }
        list_index = continuation orelse break;
    }
    return members.toOwnedSlice(gpa);
}

/// Tiny cursor over the record bytes; CodeView is full of variable-length
/// fields so a plain slice index is easier to follow than a generic reader.
const Reader = struct {
    bytes: []const u8,
    pos: usize,

    fn readU16(self: *Reader) !u16 {
        if (self.pos + 2 > self.bytes.len) return error.EndOfRecord;
        defer self.pos += 2;
        return std.mem.readInt(u16, self.bytes[self.pos..][0..2], .little);
    }

    fn readU32(self: *Reader) !u32 {
        if (self.pos + 4 > self.bytes.len) return error.EndOfRecord;
        defer self.pos += 4;
        return std.mem.readInt(u32, self.bytes[self.pos..][0..4], .little);
    }

    /// A "numeric leaf": a bare u16 when small, otherwise a tag plus payload.
    fn numeric(self: *Reader) !u64 {
        const first = try self.readU16();
        if (first < 0x8000) return first;
        return switch (first) {
            0x8000 => blk: { // LF_CHAR
                if (self.pos >= self.bytes.len) return error.EndOfRecord;
                defer self.pos += 1;
                break :blk self.bytes[self.pos];
            },
            0x8001, 0x8002 => try self.readU16(), // LF_SHORT / LF_USHORT
            0x8003, 0x8004 => try self.readU32(), // LF_LONG / LF_ULONG
            0x8009, 0x800a => blk: { // LF_QUADWORD / LF_UQUADWORD
                if (self.pos + 8 > self.bytes.len) return error.EndOfRecord;
                defer self.pos += 8;
                break :blk std.mem.readInt(u64, self.bytes[self.pos..][0..8], .little);
            },
            else => error.UnsupportedNumericLeaf,
        };
    }

    fn name(self: *Reader, gpa: std.mem.Allocator) ![]const u8 {
        const start = self.pos;
        while (self.pos < self.bytes.len and self.bytes[self.pos] != 0) self.pos += 1;
        const text = self.bytes[start..self.pos];
        self.pos += 1; // the NUL
        return gpa.dupe(u8, text);
    }

    fn alignTo4(self: *Reader) void {
        // Field list entries are padded with 0xf1/0xf2/0xf3 bytes.
        while (self.pos < self.bytes.len and self.bytes[self.pos] >= 0xf0) self.pos += 1;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "simpleType: integer primitives, both CodeView spellings" {
    const testing = std.testing;
    const cases = [_]struct { kind: u32, name: []const u8, size: u32, signed: bool }{
        .{ .kind = 0x10, .name = "i8", .size = 1, .signed = true },
        .{ .kind = 0x68, .name = "i8", .size = 1, .signed = true },
        .{ .kind = 0x20, .name = "u8", .size = 1, .signed = false },
        .{ .kind = 0x13, .name = "i64", .size = 8, .signed = true },
        .{ .kind = 0x76, .name = "i64", .size = 8, .signed = true },
        .{ .kind = 0x23, .name = "u64", .size = 8, .signed = false },
        // The 128-bit pair, which used to fall through to null and render as
        // "<unknown type 0x14>" for a plain Zig i128.
        .{ .kind = 0x14, .name = "i128", .size = 16, .signed = true },
        .{ .kind = 0x78, .name = "i128", .size = 16, .signed = true },
        .{ .kind = 0x24, .name = "u128", .size = 16, .signed = false },
        .{ .kind = 0x79, .name = "u128", .size = 16, .signed = false },
    };
    for (cases) |c| {
        const ty = simpleType(c.kind) orelse {
            std.debug.print("simpleType(0x{x}) returned null\n", .{c.kind});
            return error.UnmappedPrimitive;
        };
        try testing.expectEqualStrings(c.name, ty.name);
        try testing.expectEqual(c.size, ty.kind.integer.size);
        try testing.expectEqual(c.signed, ty.kind.integer.signed);
    }
}

test "simpleType: unknown primitives stay null rather than guessing" {
    const testing = std.testing;
    // f80 and f128 are intentionally unmapped: the formatter cannot render
    // them, and a plausible-looking wrong number is worse than "<float>".
    try testing.expect(simpleType(0x42) == null);
    try testing.expect(simpleType(0x43) == null);
    // Genuinely unassigned indices.
    try testing.expect(simpleType(0x00) == null);
    try testing.expect(simpleType(0xfff) == null);
}

// ---------------------------------------------------------------------------
// Malformed TPI streams
//
// A .pdb is untrusted input: it can be truncated, stale, or corrupt. One bad
// record must cost us that record, never the debug session. `Symbols.load`
// already treats a failed `Types.init` as "no type info", so returning an error
// is fine -- panicking is not.
// ---------------------------------------------------------------------------

const tpi_header_size: u32 = 24;

/// Build a TPI stream: a 24-byte header followed by length-prefixed records.
/// Returned memory is owned by the caller, matching what `init` expects.
fn buildStream(
    gpa: std.mem.Allocator,
    index_begin: u32,
    index_end: u32,
    records: []const []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendNTimes(gpa, 0, tpi_header_size);
    std.mem.writeInt(u32, out.items[4..8], tpi_header_size, .little);
    std.mem.writeInt(u32, out.items[8..12], index_begin, .little);
    std.mem.writeInt(u32, out.items[12..16], index_end, .little);
    for (records) |record| {
        var len: [2]u8 = undefined;
        std.mem.writeInt(u16, &len, @intCast(record.len), .little);
        try out.appendSlice(gpa, &len);
        try out.appendSlice(gpa, record);
    }
    return out.toOwnedSlice(gpa);
}

/// LF_ARRAY: u32 element type, u32 index type, numeric size, name.
fn arrayRecord(gpa: std.mem.Allocator, size_leaf: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, &.{ 0x03, 0x15 }); // LF_ARRAY
    try out.appendNTimes(gpa, 0, 4); // element type
    try out.appendNTimes(gpa, 0, 4); // index type
    try out.appendSlice(gpa, size_leaf);
    try out.appendSlice(gpa, "arr\x00");
    return out.toOwnedSlice(gpa);
}

test "Types.init: rejects headers that cannot be true" {
    const gpa = std.testing.allocator;

    // Shorter than the header itself.
    const tiny = try gpa.dupe(u8, "abc");
    defer gpa.free(tiny);
    try std.testing.expectError(error.InvalidTpiStream, Self.init(gpa, tiny));

    // header_size past the end of the stream.
    const bad_header = try gpa.alloc(u8, 32);
    defer gpa.free(bad_header);
    @memset(bad_header, 0);
    std.mem.writeInt(u32, bad_header[4..8], 9999, .little);
    try std.testing.expectError(error.InvalidTpiStream, Self.init(gpa, bad_header));

    // index_end before index_begin: the subtraction below would wrap.
    const inverted = try gpa.alloc(u8, 32);
    defer gpa.free(inverted);
    @memset(inverted, 0);
    std.mem.writeInt(u32, inverted[4..8], tpi_header_size, .little);
    std.mem.writeInt(u32, inverted[8..12], 0x2000, .little);
    std.mem.writeInt(u32, inverted[12..16], 0x1000, .little);
    try std.testing.expectError(error.InvalidTpiStream, Self.init(gpa, inverted));
}

test "Types.init: a truncated or zero-length record ends the scan cleanly" {
    const gpa = std.testing.allocator;

    // A record whose declared length runs past the end of the stream.
    const overrun = try buildStream(gpa, 0x1000, 0x1002, &.{});
    const with_bad_len = try gpa.realloc(overrun, overrun.len + 4);
    std.mem.writeInt(u16, with_bad_len[tpi_header_size..][0..2], 0xffff, .little);
    var types = try Self.init(gpa, with_bad_len);
    defer types.deinit(gpa);
    // The record was skipped, so nothing resolves; no crash, no partial record.
    try std.testing.expect(types.resolve(0x1000) == null);
}

test "Types.init: a record shorter than its own leaf kind is skipped" {
    const gpa = std.testing.allocator;
    // Declared length 1: too short to even hold the u16 leaf.
    const stream = try buildStream(gpa, 0x1000, 0x1002, &.{});
    var padded = try gpa.realloc(stream, stream.len + 3);
    std.mem.writeInt(u16, padded[tpi_header_size..][0..2], 1, .little);
    padded[tpi_header_size + 2] = 0;
    var types = try Self.init(gpa, padded);
    defer types.deinit(gpa);
    try std.testing.expect(types.resolve(0x1000) == null);
}

test "Types.init: an absurd index range does not attempt a huge allocation" {
    const gpa = std.testing.allocator;
    // A corrupt header claiming four billion type records, over a stream that
    // holds exactly one. The capacity hint comes from the header, so it must be
    // clamped by what the stream can physically hold, or this asks the
    // allocator for ~16 GB.
    const procedure: [2]u8 = .{ 0x08, 0x10 }; // LF_PROCEDURE, no payload
    const stream = try buildStream(gpa, 0x1000, 0xffff_fff0, &.{&procedure});
    var types = Self.init(gpa, stream) catch |err| {
        gpa.free(stream);
        return err;
    };
    defer types.deinit(gpa);
    // The one real record still parses; only the bogus capacity hint was clamped.
    try std.testing.expect(types.resolve(0x1000) != null);
    try std.testing.expect(types.resolve(0x2000) == null);
}

test "Types.resolve: an oversized array size is rejected, not truncated" {
    const gpa = std.testing.allocator;
    // LF_UQUADWORD size that cannot fit in the u32 the Type uses. Truncating it
    // silently would render a wrong element count; panicking would kill the
    // session. Neither is acceptable.
    const record = try arrayRecord(gpa, &.{ 0x0a, 0x80, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00, 0x00 });
    defer gpa.free(record);
    const stream = try buildStream(gpa, 0x1000, 0x1001, &.{record});
    var types = Self.init(gpa, stream) catch |err| {
        gpa.free(stream);
        return err;
    };
    defer types.deinit(gpa);

    // The record must not come back as an array: a truncated size would report
    // a plausible element count that is pure fiction. `.unknown` is the honest
    // answer. (Asserting `size <= maxInt(u32)` here would be a tautology — the
    // field is a u32 — and passes even when the value is truncated garbage.)
    const ty = types.resolve(0x1000).?;
    try std.testing.expect(ty.kind == .unknown);
}

test "Types.resolve: a self-referential modifier terminates" {
    const gpa = std.testing.allocator;
    // LF_MODIFIER whose underlying type is itself. `resolve` populates the cache
    // only after `parseRecord` returns, so nothing breaks the cycle and this
    // recurses until the stack dies.
    var record: [8]u8 = .{ 0x01, 0x10, 0x00, 0x10, 0x00, 0x00, 0x00, 0x00 };
    const stream = try buildStream(gpa, 0x1000, 0x1001, &.{&record});
    var types = Self.init(gpa, stream) catch |err| {
        gpa.free(stream);
        return err;
    };
    defer types.deinit(gpa);

    // Any answer is fine as long as we get one.
    _ = types.resolve(0x1000);
}

test "Types.resolve: a modifier cycle between two records terminates" {
    const gpa = std.testing.allocator;
    // A -> B -> A, which a single-step self-reference check would not catch.
    var a: [8]u8 = .{ 0x01, 0x10, 0x01, 0x10, 0x00, 0x00, 0x00, 0x00 }; // -> 0x1001
    var b: [8]u8 = .{ 0x01, 0x10, 0x00, 0x10, 0x00, 0x00, 0x00, 0x00 }; // -> 0x1000
    const stream = try buildStream(gpa, 0x1000, 0x1002, &.{ &a, &b });
    var types = Self.init(gpa, stream) catch |err| {
        gpa.free(stream);
        return err;
    };
    defer types.deinit(gpa);

    _ = types.resolve(0x1000);
}

test "Reader.numeric: bounds and unsupported leaves" {
    // Small values are the bare u16.
    {
        var r: Reader = .{ .bytes = &.{ 0x2a, 0x00 }, .pos = 0 };
        try std.testing.expectEqual(@as(u64, 42), try r.numeric());
    }
    // LF_USHORT / LF_ULONG / LF_UQUADWORD.
    {
        var r: Reader = .{ .bytes = &.{ 0x02, 0x80, 0x34, 0x12 }, .pos = 0 };
        try std.testing.expectEqual(@as(u64, 0x1234), try r.numeric());
    }
    {
        var r: Reader = .{ .bytes = &.{ 0x04, 0x80, 0x78, 0x56, 0x34, 0x12 }, .pos = 0 };
        try std.testing.expectEqual(@as(u64, 0x12345678), try r.numeric());
    }
    // Truncated payloads must error, not read past the end.
    {
        var r: Reader = .{ .bytes = &.{ 0x02, 0x80 }, .pos = 0 };
        try std.testing.expectError(error.EndOfRecord, r.numeric());
    }
    {
        var r: Reader = .{ .bytes = &.{ 0x0a, 0x80, 0x01, 0x02 }, .pos = 0 };
        try std.testing.expectError(error.EndOfRecord, r.numeric());
    }
    {
        var r: Reader = .{ .bytes = &.{0x00}, .pos = 0 };
        try std.testing.expectError(error.EndOfRecord, r.numeric());
    }
    // A leaf kind we do not decode.
    {
        var r: Reader = .{ .bytes = &.{ 0x05, 0x80, 0x00, 0x00 }, .pos = 0 };
        try std.testing.expectError(error.UnsupportedNumericLeaf, r.numeric());
    }
}

test "Reader.name: an unterminated name stops at the end of the record" {
    const gpa = std.testing.allocator;
    // No NUL anywhere: the cursor must not run past the buffer.
    var r: Reader = .{ .bytes = "abc", .pos = 0 };
    const text = try r.name(gpa);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("abc", text);
    try std.testing.expect(r.pos <= r.bytes.len + 1);
}

test "Type.size: every kind reports something usable" {
    const gpa = std.testing.allocator;
    var types = try Self.fromEntries(gpa, &.{
        .{ 0x1000, .{ .name = "Empty", .kind = .{ .structure = .{ .size = 24, .members = &.{} } } } },
        // An enum whose underlying type cannot be resolved falls back to 4.
        .{ 0x1001, .{ .name = "E", .kind = .{ .enumeration = .{ .underlying = 0x9999, .members = &.{} } } } },
        .{ 0x1002, .{ .name = "E8", .kind = .{ .enumeration = .{ .underlying = 0x20, .members = &.{} } } } },
    });
    defer types.deinit(gpa);

    const void_ty: Type = .{ .name = "void", .kind = .void };
    try std.testing.expectEqual(@as(u32, 0), void_ty.size(&types));
    const unknown_ty: Type = .{ .name = "?", .kind = .unknown };
    try std.testing.expectEqual(@as(u32, 0), unknown_ty.size(&types));
    const bool_ty: Type = .{ .name = "bool", .kind = .{ .boolean = .{ .size = 1 } } };
    try std.testing.expectEqual(@as(u32, 1), bool_ty.size(&types));
    const int_ty: Type = .{ .name = "i32", .kind = .{ .integer = .{ .size = 4, .signed = true } } };
    try std.testing.expectEqual(@as(u32, 4), int_ty.size(&types));
    const float_ty: Type = .{ .name = "f64", .kind = .{ .float = .{ .size = 8 } } };
    try std.testing.expectEqual(@as(u32, 8), float_ty.size(&types));
    const ptr_ty: Type = .{ .name = "*u8", .kind = .{ .pointer = .{ .child = 0x20, .size = 8 } } };
    try std.testing.expectEqual(@as(u32, 8), ptr_ty.size(&types));
    const arr_ty: Type = .{ .name = "[3]i32", .kind = .{ .array = .{ .child = 0x74, .size = 12 } } };
    try std.testing.expectEqual(@as(u32, 12), arr_ty.size(&types));

    try std.testing.expectEqual(@as(u32, 24), types.resolve(0x1000).?.size(&types));
    try std.testing.expectEqual(@as(u32, 4), types.resolve(0x1001).?.size(&types));
    try std.testing.expectEqual(@as(u32, 1), types.resolve(0x1002).?.size(&types));
}
