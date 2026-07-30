//! The DIE walk: locals and types out of `.debug_info`.
//!
//! WHY THIS FILE EXISTS AT ALL. `std.debug.Dwarf` already finds subprograms and
//! runs the line program, and [Dwarf.zig](Dwarf.zig) uses it for both. What it does
//! not expose is the DIE *tree*: `Die.getAttr` is private and children are not
//! retained. Locals and types are properties of that tree, so they need their own
//! walk. `Dwarf.zig`'s header has promised "that is `Walker` below" since it was
//! written; this is that walker, finally written.
//!
//! WHAT MADE IT TRACTABLE, and it is worth writing down because it looked much
//! worse from the outside:
//!
//!   1. **The frame base is a register, not the CFA.** Zig emits
//!      `DW_AT_frame_base: DW_OP_reg6 (rbp)`, and the locals themselves mostly use
//!      `DW_OP_breg7 (rsp): 16` — a (register, offset) pair, which is exactly the
//!      shape `Symbols.Local` already has. Had it been `DW_OP_call_frame_cfa`, every
//!      local would have needed the CFI virtual machine run at the current pc and a
//!      new field threaded through `FrameView`.
//!   2. **A type reference needs no resolution.** A type index in `Symbols` is an
//!      opaque u32, and a DWARF type reference is a DIE offset — so the offset *is*
//!      the index (biased, see `type_index_bias`). Forward and backward references
//!      stop being a problem, and one pass over the tree is enough.
//!
//! THE RULE THIS FILE IS BUILT AROUND. A DIE tree is walked by skipping attributes
//! whose form you must know the length of. Get one form's length wrong and every
//! DIE after it is read from the middle of the previous one — producing names,
//! offsets and types that are all structurally valid and all wrong. So an unknown
//! form does not get a guessed length: it **abandons the compile unit** by name.
//! Fewer answers, never invented ones.

const std = @import("std");
const Symbols = @import("Symbols.zig");
const Types = @import("Types.zig");

pub const Error = error{
    /// A form this file cannot measure. See the header: the alternative to
    /// stopping is a desynchronised walk.
    UnsupportedForm,
    /// The unit header is not one we read (a DWARF version below 4, or 64-bit
    /// format where we assumed 32).
    UnsupportedUnit,
    /// Ran off the end of a section mid-record.
    Truncated,
    OutOfMemory,
};

/// Added to every DIE offset to make a `Symbols` type index.
///
/// Indices below 0x1000 are CodeView's *simple types* — `Types.resolve` answers
/// those from a built-in table without consulting anything else. The first compile
/// unit's DIEs live at offsets well under that (the root DIE is at 0xc), so using an
/// offset directly would have every early type silently answer as some unrelated
/// CodeView builtin. Biasing is one addition and removes the whole class.
pub const type_index_bias: u32 = 0x1000;

// ---------------------------------------------------------------------------
// DWARF constants. Spelled out rather than pulled from std, because std's sets
// are incomplete for what a walk needs and a missing one here is a silent
// misread rather than a compile error.
// ---------------------------------------------------------------------------

const Tag = struct {
    const array_type: u16 = 0x01;
    const class_type: u16 = 0x02;
    const enumeration_type: u16 = 0x04;
    const formal_parameter: u16 = 0x05;
    const lexical_block: u16 = 0x0b;
    const member: u16 = 0x0d;
    const pointer_type: u16 = 0x0f;
    const structure_type: u16 = 0x13;
    const typedef: u16 = 0x16;
    const union_type: u16 = 0x17;
    const inlined_subroutine: u16 = 0x1d;
    const subrange_type: u16 = 0x21;
    const base_type: u16 = 0x24;
    const const_type: u16 = 0x26;
    const enumerator: u16 = 0x28;
    const subprogram: u16 = 0x2e;
    const variable: u16 = 0x34;
    const volatile_type: u16 = 0x35;
    const restrict_type: u16 = 0x37;
    const unspecified_type: u16 = 0x3b;
    const atomic_type: u16 = 0x47;
};

const At = struct {
    const location: u16 = 0x02;
    const name: u16 = 0x03;
    const byte_size: u16 = 0x0b;
    const low_pc: u16 = 0x11;
    const high_pc: u16 = 0x12;
    const const_value: u16 = 0x1c;
    const upper_bound: u16 = 0x2f;
    /// Points at the *abstract* instance of an inlined thing, which is where its name
    /// lives. In an optimized build a variable inside an inlined body has **no**
    /// `DW_AT_name` at all — only this — so without following it those variables have
    /// no names and are dropped.
    const abstract_origin: u16 = 0x31;
    const count: u16 = 0x37;
    const data_member_location: u16 = 0x38;
    const encoding: u16 = 0x3e;
    const @"type": u16 = 0x49;
    const ranges: u16 = 0x55;
    const call_line: u16 = 0x59;
    const frame_base: u16 = 0x40;
};

const Form = struct {
    const addr: u16 = 0x01;
    const block2: u16 = 0x03;
    const block4: u16 = 0x04;
    const data2: u16 = 0x05;
    const data4: u16 = 0x06;
    const data8: u16 = 0x07;
    const string: u16 = 0x08;
    const block: u16 = 0x09;
    const block1: u16 = 0x0a;
    const data1: u16 = 0x0b;
    const flag: u16 = 0x0c;
    const sdata: u16 = 0x0d;
    const strp: u16 = 0x0e;
    const udata: u16 = 0x0f;
    const ref_addr: u16 = 0x10;
    const ref1: u16 = 0x11;
    const ref2: u16 = 0x12;
    const ref4: u16 = 0x13;
    const ref8: u16 = 0x14;
    const ref_udata: u16 = 0x15;
    const indirect: u16 = 0x16;
    const sec_offset: u16 = 0x17;
    const exprloc: u16 = 0x18;
    const flag_present: u16 = 0x19;
    const strx: u16 = 0x1a;
    const addrx: u16 = 0x1b;
    const ref_sup4: u16 = 0x1c;
    const strp_sup: u16 = 0x1d;
    const data16: u16 = 0x1e;
    const line_strp: u16 = 0x1f;
    const ref_sig8: u16 = 0x20;
    const implicit_const: u16 = 0x21;
    const loclistx: u16 = 0x22;
    const rnglistx: u16 = 0x23;
    const ref_sup8: u16 = 0x24;
    const strx1: u16 = 0x25;
    const strx2: u16 = 0x26;
    const strx3: u16 = 0x27;
    const strx4: u16 = 0x28;
    const addrx1: u16 = 0x29;
    const addrx2: u16 = 0x2a;
    const addrx3: u16 = 0x2b;
    const addrx4: u16 = 0x2c;
};

/// `DW_ATE_*`: what a base type's bytes mean. Without this a `bool` and a `u8` are
/// both "one byte" and the debugger picks one.
const Encoding = struct {
    const address: u8 = 0x01;
    const boolean: u8 = 0x02;
    const float: u8 = 0x04;
    const signed: u8 = 0x05;
    const signed_char: u8 = 0x06;
    const unsigned: u8 = 0x07;
    const unsigned_char: u8 = 0x08;
};

const Op = struct {
    const addr: u8 = 0x03;
    const reg0: u8 = 0x50;
    const reg31: u8 = 0x6f;
    const breg0: u8 = 0x70;
    const breg31: u8 = 0x8f;
    const fbreg: u8 = 0x91;
};

// ---------------------------------------------------------------------------
// Cursor
// ---------------------------------------------------------------------------

/// A bounds-checked reader over a section. Every read either advances by exactly
/// what it consumed or fails — there is no partial read, because a partial read is
/// how a walk desynchronises.
const Cursor = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn remaining(self: Cursor) usize {
        return self.bytes.len - self.pos;
    }

    fn atEnd(self: Cursor) bool {
        return self.pos >= self.bytes.len;
    }

    fn skip(self: *Cursor, n: usize) Error!void {
        if (n > self.remaining()) return error.Truncated;
        self.pos += n;
    }

    fn take(self: *Cursor, n: usize) Error![]const u8 {
        if (n > self.remaining()) return error.Truncated;
        defer self.pos += n;
        return self.bytes[self.pos..][0..n];
    }

    fn u8At(self: *Cursor) Error!u8 {
        return (try self.take(1))[0];
    }

    fn int(self: *Cursor, comptime T: type) Error!T {
        const n = @divExact(@typeInfo(T).int.bits, 8);
        const raw = try self.take(n);
        return std.mem.readVarInt(T, raw, .little);
    }

    /// LEB128, unsigned. Bounded at ten bytes: a u64 needs at most that, and a
    /// corrupt stream of high-bit-set bytes would otherwise run to the end of the
    /// section shifting a value that stopped meaning anything long before.
    /// The shift counter is deliberately **wider than the shift it performs**.
    ///
    /// FOUND BY THIS FILE'S OWN HOSTILE-INPUT TEST: as a `u6` — the exact width a
    /// u64 shift takes — `shift + 7` overflows the moment shift reaches 57, and
    /// `@min(shift + 7, 63)` does not save it because the addition happens first.
    /// A run of continuation bytes is a corrupt section, not a rare one, and this
    /// panicked before it could return `Truncated`.
    fn uleb(self: *Cursor) Error!u64 {
        var result: u64 = 0;
        var shift: u32 = 0;
        var count: usize = 0;
        while (count < 10) : (count += 1) {
            const byte = try self.u8At();
            // Bits past 63 are dropped rather than shifted. A value that needs them
            // is not a u64, and wrapping the shift would fold high bits back onto
            // the low ones — a number with no relation to what was encoded.
            if (shift < 64) result |= @as(u64, byte & 0x7f) << @intCast(shift);
            if (byte & 0x80 == 0) return result;
            shift += 7;
        }
        return error.Truncated;
    }

    fn sleb(self: *Cursor) Error!i64 {
        var result: i64 = 0;
        var shift: u32 = 0;
        var count: usize = 0;
        while (count < 10) : (count += 1) {
            const byte = try self.u8At();
            if (shift < 64) result |= @as(i64, byte & 0x7f) << @intCast(shift);
            if (byte & 0x80 == 0) {
                // Sign-extend from the last bit written, which is what makes a
                // negative frame offset negative instead of enormous.
                if (shift + 7 < 64 and byte & 0x40 != 0)
                    result |= @as(i64, -1) << @intCast(shift + 7);
                return result;
            }
            shift += 7;
        }
        return error.Truncated;
    }

    /// A NUL-terminated string in place.
    fn string(self: *Cursor) Error![]const u8 {
        const start = self.pos;
        while (self.pos < self.bytes.len) {
            if (self.bytes[self.pos] == 0) {
                defer self.pos += 1;
                return self.bytes[start..self.pos];
            }
            self.pos += 1;
        }
        return error.Truncated;
    }
};

// ---------------------------------------------------------------------------
// Abbreviations
// ---------------------------------------------------------------------------

const AttrSpec = struct {
    at: u16,
    form: u16,
    /// Only for `DW_FORM_implicit_const`, where the value lives in the abbrev
    /// rather than in the DIE and there are no bytes to read.
    implicit: i64 = 0,
};

const Abbrev = struct {
    tag: u16,
    has_children: bool,
    attrs: []const AttrSpec,
};

/// One compile unit's abbreviation table, by code.
const AbbrevTable = struct {
    map: std.AutoHashMapUnmanaged(u64, Abbrev) = .empty,

    fn deinit(self: *AbbrevTable, gpa: std.mem.Allocator) void {
        self.map.deinit(gpa);
    }
};

/// Parse the abbreviation table at `offset`. Allocates the attribute lists from
/// `arena`, which must outlive the walk.
fn parseAbbrev(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    section: []const u8,
    offset: u64,
) Error!AbbrevTable {
    var table: AbbrevTable = .{};
    errdefer table.deinit(gpa);
    if (offset > section.len) return error.Truncated;

    var cursor: Cursor = .{ .bytes = section, .pos = @intCast(offset) };
    while (true) {
        const code = try cursor.uleb();
        // Code zero terminates this unit's table.
        if (code == 0) return table;
        const tag: u16 = @truncate(try cursor.uleb());
        const has_children = (try cursor.u8At()) != 0;

        var attrs: std.ArrayList(AttrSpec) = .empty;
        defer attrs.deinit(gpa);
        while (true) {
            const at: u16 = @truncate(try cursor.uleb());
            const form: u16 = @truncate(try cursor.uleb());
            var spec: AttrSpec = .{ .at = at, .form = form };
            if (form == Form.implicit_const) spec.implicit = try cursor.sleb();
            // A (0, 0) pair ends the attribute list.
            if (at == 0 and form == 0) break;
            try attrs.append(gpa, spec);
        }
        try table.map.put(gpa, code, .{
            .tag = tag,
            .has_children = has_children,
            .attrs = try arena.dupe(AttrSpec, attrs.items),
        });
    }
}

// ---------------------------------------------------------------------------
// Attribute values
// ---------------------------------------------------------------------------

/// As much of an attribute as this file needs. Anything else is skipped by length
/// and never materialised.
const AttrValue = union(enum) {
    unsigned: u64,
    signed: i64,
    /// A DIE offset, already made absolute within `.debug_info`.
    reference: u64,
    string: []const u8,
    /// A DWARF expression, unevaluated.
    expression: []const u8,
    flag: bool,
    /// Present, and of no interest at this tag.
    ignored,
};

/// Where the strings come from. Two sections, and `.debug_str_offsets` is
/// deliberately absent: resolving `DW_FORM_strx` needs a per-unit
/// `DW_AT_str_offsets_base`, and a wrong base yields a *different real name* from
/// the pool — the most misleading answer available. Zig emits `strp` and
/// `line_strp`, so the unsupported path is refused rather than approximated.
const Strings = struct {
    debug_str: []const u8,
    debug_line_str: []const u8,

    /// A NUL-terminated string at `offset` in one of the two sections. Takes the
    /// section explicitly because the form decides which one: `strp` reads
    /// `.debug_str` and `line_strp` reads `.debug_line_str`, and the same offset
    /// means a different string in each.
    fn at(section: []const u8, offset: u64) Error![]const u8 {
        if (offset >= section.len) return error.Truncated;
        var cursor: Cursor = .{ .bytes = section, .pos = @intCast(offset) };
        return cursor.string();
    }
};

/// Read one attribute, or skip it and return `.ignored`.
///
/// `unit_offset` is where this unit's header began, which is what turns a
/// unit-relative `ref4` into an absolute `.debug_info` offset.
fn readAttr(
    cursor: *Cursor,
    spec: AttrSpec,
    unit_offset: u64,
    strings: Strings,
    wanted: bool,
) Error!AttrValue {
    switch (spec.form) {
        Form.implicit_const => return .{ .signed = spec.implicit },
        Form.flag_present => return .{ .flag = true },

        Form.addr, Form.data8, Form.ref_sup8, Form.ref_sig8 => {
            const v = try cursor.int(u64);
            return if (wanted) .{ .unsigned = v } else .ignored;
        },
        Form.data1 => {
            const v = try cursor.u8At();
            return if (wanted) .{ .unsigned = v } else .ignored;
        },
        Form.data2, Form.strx2, Form.addrx2 => {
            const v = try cursor.int(u16);
            return if (wanted) .{ .unsigned = v } else .ignored;
        },
        Form.data4, Form.strx4, Form.addrx4, Form.ref_sup4 => {
            const v = try cursor.int(u32);
            return if (wanted) .{ .unsigned = v } else .ignored;
        },
        Form.data16 => {
            try cursor.skip(16);
            return .ignored;
        },
        Form.flag => {
            const v = try cursor.u8At();
            return if (wanted) .{ .flag = v != 0 } else .ignored;
        },
        Form.sdata => {
            const v = try cursor.sleb();
            return if (wanted) .{ .signed = v } else .ignored;
        },
        Form.udata, Form.loclistx, Form.rnglistx, Form.strx, Form.addrx => {
            const v = try cursor.uleb();
            return if (wanted) .{ .unsigned = v } else .ignored;
        },
        Form.strx1, Form.addrx1 => {
            _ = try cursor.u8At();
            return .ignored;
        },
        Form.strx3, Form.addrx3 => {
            try cursor.skip(3);
            return .ignored;
        },

        // Unit-relative references.
        Form.ref1 => {
            const v = try cursor.u8At();
            return if (wanted) .{ .reference = unit_offset + v } else .ignored;
        },
        Form.ref2 => {
            const v = try cursor.int(u16);
            return if (wanted) .{ .reference = unit_offset + v } else .ignored;
        },
        Form.ref4 => {
            const v = try cursor.int(u32);
            return if (wanted) .{ .reference = unit_offset + v } else .ignored;
        },
        Form.ref8 => {
            const v = try cursor.int(u64);
            return if (wanted) .{ .reference = unit_offset + v } else .ignored;
        },
        Form.ref_udata => {
            const v = try cursor.uleb();
            return if (wanted) .{ .reference = unit_offset + v } else .ignored;
        },
        // Already section-relative, so no unit offset is added. Adding one anyway
        // is an easy mistake and lands on a real DIE in another unit.
        Form.ref_addr, Form.sec_offset => {
            const v = try cursor.int(u32);
            return if (wanted) .{ .reference = v } else .ignored;
        },

        Form.string => {
            const v = try cursor.string();
            return if (wanted) .{ .string = v } else .ignored;
        },
        Form.strp, Form.strp_sup => {
            const offset = try cursor.int(u32);
            if (!wanted) return .ignored;
            return .{ .string = try Strings.at(strings.debug_str, offset) };
        },
        Form.line_strp => {
            const offset = try cursor.int(u32);
            if (!wanted) return .ignored;
            return .{ .string = try Strings.at(strings.debug_line_str, offset) };
        },

        Form.exprloc, Form.block => {
            const len = try cursor.uleb();
            const raw = try cursor.take(@intCast(len));
            return if (wanted) .{ .expression = raw } else .ignored;
        },
        Form.block1 => {
            const len = try cursor.u8At();
            const raw = try cursor.take(len);
            return if (wanted) .{ .expression = raw } else .ignored;
        },
        Form.block2 => {
            const len = try cursor.int(u16);
            const raw = try cursor.take(len);
            return if (wanted) .{ .expression = raw } else .ignored;
        },
        Form.block4 => {
            const len = try cursor.int(u32);
            const raw = try cursor.take(len);
            return if (wanted) .{ .expression = raw } else .ignored;
        },

        // The form is named by the DIE itself. Legal, vanishingly rare, and the
        // recursion is not worth the surface: refused, which costs one unit.
        Form.indirect => return error.UnsupportedForm,
        else => return error.UnsupportedForm,
    }
}

// ---------------------------------------------------------------------------
// Locations
// ---------------------------------------------------------------------------

/// Where a variable lives, as far as a single-expression location can say.
pub const Location = union(enum) {
    /// `[register + offset]`, the register given as a DWARF number.
    register_offset: struct { dwarf_register: u8, offset: i64 },
    /// The value itself is in the register.
    in_register: u8,
    /// A fixed address: a global.
    address: u64,
    /// Anything else — a location list, a computed expression, a piece. Reported
    /// as its own case rather than as an absence, because a variable with a
    /// location we cannot read is a different fact from one with no location.
    unsupported,
};

/// Decode the location expressions this file understands.
///
/// Deliberately shallow. `DW_OP_breg`, `DW_OP_reg` and `DW_OP_addr` as the *whole*
/// expression are the three shapes Zig emits for ordinary locals and globals, and
/// each maps exactly onto something `Symbols.Local` can already express. Anything
/// longer is a computation, and half-evaluating a DWARF expression yields an
/// address that is arithmetically real and points at the wrong object.
pub fn decodeLocation(expression: []const u8) Location {
    if (expression.len == 0) return .unsupported;
    const op = expression[0];
    var cursor: Cursor = .{ .bytes = expression, .pos = 1 };

    if (op == Op.addr) {
        if (expression.len != 9) return .unsupported;
        const value = cursor.int(u64) catch return .unsupported;
        return .{ .address = value };
    }
    if (op >= Op.breg0 and op <= Op.breg31) {
        const offset = cursor.sleb() catch return .unsupported;
        if (!cursor.atEnd()) return .unsupported;
        return .{ .register_offset = .{ .dwarf_register = op - Op.breg0, .offset = offset } };
    }
    if (op >= Op.reg0 and op <= Op.reg31) {
        if (expression.len != 1) return .unsupported;
        return .{ .in_register = op - Op.reg0 };
    }
    if (op == Op.fbreg) {
        const offset = cursor.sleb() catch return .unsupported;
        if (!cursor.atEnd()) return .unsupported;
        // Relative to the frame base, which the caller resolves: the subprogram's
        // `DW_AT_frame_base` says which register that is. Reported with the
        // sentinel register below so the caller cannot forget to substitute it.
        return .{ .register_offset = .{ .dwarf_register = frame_base_register, .offset = offset } };
    }
    return .unsupported;
}

/// Stands for "whatever `DW_AT_frame_base` said". Not a real DWARF register
/// number — 255 is outside the range `DW_OP_breg` can encode — so it cannot be
/// confused with one.
pub const frame_base_register: u8 = 255;

// ---------------------------------------------------------------------------
// The walk
// ---------------------------------------------------------------------------

/// Everything one DIE contributes, before types are cross-referenced.
const Raw = struct {
    tag: u16,
    name: ?[]const u8 = null,
    type_ref: ?u32 = null,
    byte_size: ?u32 = null,
    encoding: ?u8 = null,
    count: ?u64 = null,
    members: []const Types.Member = &.{},
    enumerators: []const Types.EnumMember = &.{},
};

/// One inlined call, before the line table has been consulted.
///
/// `Symbols.InlineSite` wants a line and a file *index*, and both come from the line
/// table — which lives in `Dwarf.load`, not here. So this carries what the DIE tree
/// knows and that file finishes the job.
pub const InlineRange = struct {
    name: []const u8,
    low_pc: u64,
    /// Exclusive, already resolved: `DW_AT_high_pc` is a length in most encodings and
    /// an address in one, and telling those apart needs the *form* — see
    /// `high_pc_is_address`.
    high_pc: u64,
    parent_name: []const u8,
    parent_low_pc: u64,
    /// Identifies the inlined *instance*, so the variables declared inside it can be
    /// attributed to this frame and not to the function it was inlined into. The DIE
    /// offset of the `DW_TAG_inlined_subroutine`, which is unique per instance and
    /// shared by all the ranges of one inlined call — exactly what is wanted.
    inlinee_id: u32,
};

/// What the walk does on this pass.
///
/// TWO PASSES, AND WHY. A variable inside an inlined body carries no `DW_AT_name`:
/// only a `DW_AT_abstract_origin` pointing at the abstract instance, where the name is.
/// The abstract instance is usually earlier in the unit and is not guaranteed to be, so
/// resolving those references during a single forward walk would work for most of them
/// and silently drop the rest. A cheap first pass that records every `DW_AT_name` by
/// DIE offset removes the ordering question entirely — and the walk is linear, so
/// doing it twice costs a constant factor rather than changing the shape.
const Mode = enum { names, full };

/// Locals belonging to one function, keyed by the address the function starts at.
///
/// Matched to `Symbols.Function` by `low_pc` rather than by name: names are not
/// unique (two `deinit`s, a generic instantiated twice) and matching by one would
/// give a function another function's variables — which is a listing that is
/// complete, plausible and about the wrong code.
pub const FunctionLocals = struct {
    low_pc: u64,
    /// This function's run inside `Result.locals`, which is the shape
    /// `Symbols.Function.local_start`/`local_count` want.
    start: u32,
    count: u32,
};

pub const Result = struct {
    /// `(type index, type)` pairs, ready for `Types.fromEntries`.
    types: []const struct { u32, Types.Type },
    /// Every function's locals, back to back. One array rather than one per
    /// function so `Symbols` can hold a single slice and index into it.
    locals: []const Symbols.Local,
    functions: []const FunctionLocals,
    globals: []const Symbols.Global,
    inline_ranges: []const InlineRange,
    /// Compile units abandoned mid-walk, and why nothing pretends otherwise: with
    /// this above zero, some functions have no locals at all rather than an empty
    /// set, and the caller can say so.
    units_failed: u32,
    /// Inlined calls whose extent is a `DW_AT_ranges` list rather than a
    /// `low_pc`/`high_pc` pair, and which are therefore **absent** from
    /// `inline_ranges`.
    ///
    /// Counted rather than ignored: in an optimized build this is a real fraction of
    /// them — measured at about a quarter in the test program — so a backtrace can be
    /// missing source-level links for a reason the user can be told, instead of looking
    /// like a program that inlines less than it does.
    ranged_sites_skipped: u32,
};

/// One subprogram we are inside of, with the locals gathered so far.
const FunctionScope = struct {
    low_pc: u64,
    /// The physical function's name, carried so an inlined call inside it can say what
    /// it was inlined *into* — which is the frame that really exists on the stack.
    name: []const u8,
    /// The register `DW_OP_fbreg` is relative to, as a DWARF number, or null when
    /// the subprogram's `DW_AT_frame_base` was something we do not read.
    frame_base: ?u8,
    locals: std.ArrayList(Symbols.Local) = .empty,
};

/// An aggregate we are inside of, collecting children into.
const AggregateScope = struct {
    /// Index into `raws` of the DIE being filled.
    raw_index: usize,
    members: std.ArrayList(Types.Member) = .empty,
    enumerators: std.ArrayList(Types.EnumMember) = .empty,
};

/// What a DIE's children, when they end, have to close.
///
/// Kept as a stack parallel to the DIE tree's depth so a terminating zero pops the
/// scope its own parent opened. Without it, the members of a struct nested inside a
/// struct land in the outer one — at offsets measured from the inner, so every field
/// after them reads from the wrong place.
const Opened = enum { none, function, aggregate, inlined };

const Walker = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    strings: Strings,
    info: []const u8,
    abbrev_section: []const u8,
    /// Where the tables think the image is loaded, so a global's link-time address
    /// can become the RVA `Symbols` stores.
    preferred_base: u64,

    /// DIE offset -> index into `raws`, so a type reference can be followed in the
    /// resolution pass without re-reading the section.
    raw_by_offset: std.AutoHashMapUnmanaged(u32, usize) = .empty,
    raws: std.ArrayList(Raw) = .empty,

    functions: std.ArrayList(FunctionLocals) = .empty,
    /// Every function's locals concatenated; `functions` names the runs.
    locals: std.ArrayList(Symbols.Local) = .empty,
    globals: std.ArrayList(Symbols.Global) = .empty,
    inline_ranges: std.ArrayList(InlineRange) = .empty,
    units_failed: u32 = 0,
    ranged_sites_skipped: u32 = 0,
    mode: Mode = .names,
    /// DIE offset -> `DW_AT_name`, filled by the first pass. See `Mode`.
    name_by_offset: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    /// DIE offset -> `DW_AT_type`, from the same pass and for the same reason: a
    /// variable inside an inlined body carries neither its name nor its **type**, only
    /// the abstract origin that has both. Without this the names came back with `?` for
    /// a type and no value, which is a variable listed and not shown.
    type_by_offset: std.AutoHashMapUnmanaged(u32, u32) = .empty,

    fn deinit(self: *Walker) void {
        self.raw_by_offset.deinit(self.gpa);
        self.raws.deinit(self.gpa);
        self.functions.deinit(self.gpa);
        self.locals.deinit(self.gpa);
        self.globals.deinit(self.gpa);
        self.inline_ranges.deinit(self.gpa);
        self.name_by_offset.deinit(self.gpa);
        self.type_by_offset.deinit(self.gpa);
    }

    /// The type of an inlined thing: its own, or the abstract instance's.
    fn resolvedType(self: *const Walker, raw: Raw, origin: ?u32) ?u32 {
        if (raw.type_ref) |reference| return reference;
        const abstract = origin orelse return null;
        return self.type_by_offset.get(abstract);
    }

    /// The name of an inlined thing: its own, or the abstract instance's.
    ///
    /// **Always arena-owned.** `raw.name` points into the caller's file buffer, which
    /// `Symbols.load` frees on its way out — so returning it directly is a
    /// use-after-free that renders as perfectly ordinary function names until it
    /// doesn't. It cost a segfault in `inlines` on the first optimized ELF this was
    /// pointed at, and the header of `Dwarf.zig` had already written the warning down.
    /// The map's entries are duped when they go in, so only this branch needs it.
    fn resolvedName(self: *Walker, raw: Raw, origin: ?u32) Error!?[]const u8 {
        if (raw.name) |name| return try self.arena.dupe(u8, name);
        const reference = origin orelse return null;
        return self.name_by_offset.get(reference);
    }

    /// Every compile unit in turn. A unit that cannot be walked is counted and
    /// skipped: the others are independent, and one bad producer must not cost the
    /// whole program its locals.
    fn run(self: *Walker) Error!void {
        var pos: usize = 0;
        while (pos + 4 <= self.info.len) {
            var header: Cursor = .{ .bytes = self.info, .pos = pos };
            const unit_length = header.int(u32) catch break;
            // 0xfffffff0 and above are reserved; 0xffffffff introduces the 64-bit
            // format, whose offsets are eight bytes wide throughout. Refused as a
            // unit rather than read as if it were 32-bit.
            if (unit_length >= 0xffff_fff0) {
                self.units_failed += 1;
                break;
            }
            const unit_end = header.pos + unit_length;
            if (unit_length == 0 or unit_end > self.info.len) break;

            self.unit(pos, header.pos, unit_end) catch {
                self.units_failed += 1;
            };
            pos = unit_end;
        }
    }

    fn unit(self: *Walker, unit_offset: usize, after_length: usize, unit_end: usize) Error!void {
        var cursor: Cursor = .{ .bytes = self.info[0..unit_end], .pos = after_length };
        const version = try cursor.int(u16);
        if (version < 2 or version > 5) return error.UnsupportedUnit;

        var abbrev_offset: u64 = undefined;
        if (version >= 5) {
            _ = try cursor.u8At(); // unit_type
            const address_size = try cursor.u8At();
            if (address_size != 8) return error.UnsupportedUnit;
            abbrev_offset = try cursor.int(u32);
        } else {
            // DWARF 2-4 put the abbrev offset first and the address size after it.
            // Reading them in the version-5 order gives a plausible offset into
            // `.debug_abbrev` and a table of nonsense.
            abbrev_offset = try cursor.int(u32);
            const address_size = try cursor.u8At();
            if (address_size != 8) return error.UnsupportedUnit;
        }

        var table = try parseAbbrev(self.gpa, self.arena, self.abbrev_section, abbrev_offset);
        defer table.deinit(self.gpa);

        var functions: std.ArrayList(FunctionScope) = .empty;
        defer {
            for (functions.items) |*f| f.locals.deinit(self.gpa);
            functions.deinit(self.gpa);
        }
        var aggregates: std.ArrayList(AggregateScope) = .empty;
        defer {
            for (aggregates.items) |*a| {
                a.members.deinit(self.gpa);
                a.enumerators.deinit(self.gpa);
            }
            aggregates.deinit(self.gpa);
        }
        // What closes at each level, so a terminating zero pops the right scope.
        // Without this the members of a struct nested in a struct land in the
        // outer one, at offsets measured from the inner.
        var opened: std.ArrayList(Opened) = .empty;
        defer opened.deinit(self.gpa);
        var inlines: std.ArrayList(InlineScope) = .empty;
        defer inlines.deinit(self.gpa);

        while (!cursor.atEnd()) {
            const die_offset = cursor.pos;
            const code = try cursor.uleb();
            if (code == 0) {
                // End of a sibling chain: close whatever the matching parent opened.
                if (opened.pop()) |what| switch (what) {
                    .function => try self.closeFunction(&functions),
                    .aggregate => try self.closeAggregate(&aggregates),
                    .inlined => _ = inlines.pop(),
                    .none => {},
                };
                continue;
            }
            const abbrev = table.map.get(code) orelse return error.Truncated;

            var raw: Raw = .{ .tag = abbrev.tag };
            var location: ?[]const u8 = null;
            var frame_base: ?[]const u8 = null;
            var member_offset: ?u64 = null;
            var const_value: ?u64 = null;
            var low_pc: ?u64 = null;
            var high_pc: ?u64 = null;
            var high_pc_is_address = false;
            var abstract_origin: ?u32 = null;
            var has_ranges = false;

            for (abbrev.attrs) |spec| {
                const wanted = switch (spec.at) {
                    At.name,
                    At.@"type",
                    At.byte_size,
                    At.encoding,
                    At.location,
                    At.low_pc,
                    At.data_member_location,
                    At.const_value,
                    At.count,
                    At.upper_bound,
                    At.frame_base,
                    At.high_pc,
                    At.abstract_origin,
                    At.ranges,
                    => true,
                    else => false,
                };
                const value = try readAttr(&cursor, spec, unit_offset, self.strings, wanted);
                if (!wanted) continue;
                switch (spec.at) {
                    At.name => if (value == .string) {
                        raw.name = value.string;
                    },
                    At.@"type" => if (value == .reference) {
                        raw.type_ref = std.math.cast(u32, value.reference);
                    },
                    At.byte_size => raw.byte_size = numeric(value),
                    At.encoding => raw.encoding = if (numeric(value)) |n| @truncate(n) else null,
                    At.location => switch (value) {
                        .expression => |e| location = e,
                        // A `sec_offset` here is a location *list*: the variable
                        // moves as the pc advances. Left unread rather than
                        // guessed at, which is why `unsupported` exists.
                        else => {},
                    },
                    // A full address, not an offset: truncating it to u32 would work
                    // for a non-PIE at 0x1000000 and lose the high half of every
                    // function in a shared library.
                    At.low_pc => low_pc = numeric64(value),
                    At.high_pc => {
                        high_pc = numeric64(value);
                        high_pc_is_address = spec.form == Form.addr;
                    },
                    At.abstract_origin => if (value == .reference) {
                        abstract_origin = std.math.cast(u32, value.reference);
                    },
                    At.ranges => has_ranges = true,
                    At.data_member_location => member_offset = numeric64(value),
                    // A negative enumerator (`enum(i8) { a = -1 }`) is dropped
                    // rather than stored: the renderer matches enumerators against
                    // the *unsigned* bytes it read, so the key would have to be
                    // masked to the underlying width to match. Without it the name
                    // simply never matches and the value prints as a number — which
                    // is what dropping it does too, and this way nothing is carrying
                    // a key that looks right and is not.
                    At.const_value => const_value = numeric64(value),
                    At.count => raw.count = numeric64(value),
                    At.upper_bound => if (numeric64(value)) |n| {
                        // Inclusive, so the count is one more. An off-by-one here
                        // prints an array one element short, every time.
                        raw.count = n +| 1;
                    },
                    At.frame_base => if (value == .expression) {
                        frame_base = value.expression;
                    },
                    else => {},
                }
            }

            try self.record(
                die_offset,
                abbrev,
                raw,
                .{
                    .location = location,
                    .frame_base = frame_base,
                    .member_offset = member_offset,
                    .const_value = const_value,
                    .low_pc = low_pc,
                    .high_pc = high_pc,
                    .high_pc_is_address = high_pc_is_address,
                    .abstract_origin = abstract_origin,
                    .has_ranges = has_ranges,
                },
                &functions,
                &aggregates,
                &opened,
                &inlines,
            );
        }

        // A unit whose sibling chains do not close (truncated section) still hands
        // over what it gathered, rather than dropping it.
        while (opened.pop()) |what| switch (what) {
            .function => try self.closeFunction(&functions),
            .aggregate => try self.closeAggregate(&aggregates),
            .inlined => _ = inlines.pop(),
            .none => {},
        };
    }

    const Extras = struct {
        location: ?[]const u8,
        frame_base: ?[]const u8,
        member_offset: ?u64,
        const_value: ?u64,
        low_pc: ?u64,
        high_pc: ?u64 = null,
        /// `DW_AT_high_pc` is a *length* when its form is a data one and an absolute
        /// address when the form is `DW_FORM_addr`. Nothing in the value distinguishes
        /// them, so the form is what decides — and taking a length for an address gives
        /// a range that starts correctly and ends in the middle of another function.
        high_pc_is_address: bool = false,
        abstract_origin: ?u32 = null,
        has_ranges: bool = false,
    };

    /// One inlined call we are inside of. A stack because inlining nests: the variables
    /// that follow belong to the innermost entry, which is what tells an inlinee's
    /// locals from those of the inlinee that inlined it.
    const InlineScope = struct {
        id: u32,
        name: []const u8,
    };

    fn record(
        self: *Walker,
        die_offset: usize,
        abbrev: Abbrev,
        raw: Raw,
        extras: Extras,
        functions: *std.ArrayList(FunctionScope),
        aggregates: *std.ArrayList(AggregateScope),
        opened: *std.ArrayList(Opened),
        inlines: *std.ArrayList(InlineScope),
    ) Error!void {
        var this_opened: Opened = .none;

        // First pass: names only, so the second can follow `DW_AT_abstract_origin`
        // wherever it points. See `Mode`.
        if (self.mode == .names) {
            if (raw.name) |name| {
                const owned = try self.arena.dupe(u8, name);
                try self.name_by_offset.put(self.gpa, @intCast(die_offset), owned);
            }
            if (raw.type_ref) |reference| {
                try self.type_by_offset.put(self.gpa, @intCast(die_offset), reference);
            }
            if (abbrev.has_children) try opened.append(self.gpa, .none);
            return;
        }

        switch (abbrev.tag) {
            Tag.inlined_subroutine => {
                const name = (try self.resolvedName(raw, extras.abstract_origin)) orelse "";
                const id: u32 = @intCast(die_offset);
                // Pushed even when the extent cannot be read, so the variables inside
                // are still attributed to *this* body rather than to the function it
                // was inlined into — the scope nesting is a separate fact from the
                // address range, and losing one must not corrupt the other.
                try inlines.append(self.gpa, .{ .id = id, .name = name });
                this_opened = .inlined;

                if (name.len > 0 and functions.items.len > 0) {
                    const parent = functions.items[functions.items.len - 1];
                    if (extras.low_pc) |low| {
                        if (extras.high_pc) |high| {
                            const end = if (extras.high_pc_is_address) high else low +| high;
                            if (end > low) try self.inline_ranges.append(self.gpa, .{
                                .name = name,
                                .low_pc = low,
                                .high_pc = end,
                                .parent_name = parent.name,
                                .parent_low_pc = parent.low_pc,
                                .inlinee_id = id,
                            });
                        }
                    } else if (extras.has_ranges) {
                        // The extent is a `DW_AT_ranges` list, which this file does not
                        // read. Counted rather than dropped silently — see
                        // `Result.ranged_sites_skipped`.
                        self.ranged_sites_skipped +|= 1;
                    }
                }
            },
            Tag.subprogram => {
                if (extras.low_pc) |pc| {
                    try functions.append(self.gpa, .{
                        .low_pc = pc,
                        .name = (try self.resolvedName(raw, extras.abstract_origin)) orelse "",
                        .frame_base = frameBaseRegister(extras.frame_base),
                    });
                    this_opened = .function;
                }
            },

            Tag.formal_parameter, Tag.variable => {
                const expression = extras.location;
                if (functions.items.len > 0) {
                    // A variable inside an inlined body is tagged with that body's id,
                    // and it still lives in the *enclosing* function's list — because
                    // physically that is the frame it is in. Exactly the arrangement
                    // `Symbols.localsOf` produces for CodeView, so `scopeMatches` works
                    // on both without knowing which format it came from.
                    const inlinee: ?u32 = if (inlines.items.len == 0)
                        null
                    else
                        inlines.items[inlines.items.len - 1].id;
                    if (expression) |e| try self.addLocal(
                        &functions.items[functions.items.len - 1],
                        raw,
                        extras.abstract_origin,
                        inlinee,
                        e,
                        abbrev.tag == Tag.formal_parameter,
                    );
                } else if (expression) |e| {
                    // At unit level with a fixed address: a global.
                    switch (decodeLocation(e)) {
                        // DWARF records the link-time address and `Symbols` stores
                        // an RVA, because the debuggee's base moves. A global below
                        // the image base is not one of ours — dropped rather than
                        // wrapped into an enormous RVA that would resolve to
                        // somewhere inside the process.
                        .address => |address| if (raw.name) |name| {
                            if (address >= self.preferred_base) {
                                const rva = address - self.preferred_base;
                                if (std.math.cast(u32, rva)) |as_rva| {
                                    try self.globals.append(self.gpa, .{
                                        .name = try self.arena.dupe(u8, name),
                                        .rva = as_rva,
                                        .type_index = biased(self.resolvedType(raw, extras.abstract_origin)),
                                    });
                                }
                            }
                        },
                        else => {},
                    }
                }
            },

            Tag.member => if (aggregates.items.len > 0) {
                const scope = &aggregates.items[aggregates.items.len - 1];
                if (raw.name) |name| try scope.members.append(self.gpa, .{
                    .name = try self.arena.dupe(u8, name),
                    .offset = @intCast(extras.member_offset orelse 0),
                    .type_index = biased(self.resolvedType(raw, extras.abstract_origin)),
                });
            },

            // The length of one array dimension. Multiplied rather than assigned:
            // DWARF describes `[2][3]i32` as one array with two subranges, and
            // taking the last one alone would report six elements as three.
            Tag.subrange_type => if (aggregates.items.len > 0) {
                const parent = &self.raws.items[aggregates.items[aggregates.items.len - 1].raw_index];
                if (parent.tag == Tag.array_type) {
                    if (raw.count) |count| {
                        parent.count = if (parent.count) |existing| existing *| count else count;
                    }
                }
            },

            Tag.enumerator => if (aggregates.items.len > 0) {
                const scope = &aggregates.items[aggregates.items.len - 1];
                if (raw.name) |name| try scope.enumerators.append(self.gpa, .{
                    .name = try self.arena.dupe(u8, name),
                    .value = extras.const_value orelse 0,
                });
            },

            else => {},
        }

        // Type-carrying tags become a `Raw` the resolution pass reads. Recorded for
        // *every* such tag, including ones we will end up calling `.unknown`: the
        // entry is what stops `Types.resolve` from answering null for a type that
        // demonstrably exists, which reads as "no debug info" rather than "a type I
        // cannot render".
        if (isTypeTag(abbrev.tag)) {
            const index = self.raws.items.len;
            var stored = raw;
            if (stored.name) |name| stored.name = try self.arena.dupe(u8, name);
            try self.raws.append(self.gpa, stored);
            try self.raw_by_offset.put(self.gpa, @intCast(die_offset), index);
            if (collectsChildren(abbrev.tag) and abbrev.has_children) {
                try aggregates.append(self.gpa, .{ .raw_index = index });
                this_opened = .aggregate;
            }
        }

        if (abbrev.has_children) try opened.append(self.gpa, this_opened);
    }

    fn addLocal(
        self: *Walker,
        scope: *FunctionScope,
        raw: Raw,
        abstract_origin: ?u32,
        inlinee_id: ?u32,
        expression: []const u8,
        is_parameter: bool,
    ) Error!void {
        // Through the abstract origin when there is no name of its own, which for a
        // variable inside an inlined body is always: those DIEs carry only the origin,
        // so requiring `DW_AT_name` dropped every one of them.
        const name = (try self.resolvedName(raw, abstract_origin)) orelse return;
        switch (decodeLocation(expression)) {
            .register_offset => |ro| {
                // Substitute the frame base for the sentinel. A subprogram whose
                // `DW_AT_frame_base` we could not read cannot place its `fbreg`
                // variables at all — reporting them against rbp on the assumption
                // that it is usually rbp is exactly the plausible-and-wrong answer
                // this project refuses.
                const dwarf_register = if (ro.dwarf_register == frame_base_register)
                    scope.frame_base orelse return
                else
                    ro.dwarf_register;
                const cv = Symbols.cvRegisterForDwarf(dwarf_register) orelse return;
                try scope.locals.append(self.gpa, .{
                    .name = try self.arena.dupe(u8, name),
                    .register = cv,
                    .offset = std.math.cast(i32, ro.offset) orelse return,
                    .type_index = biased(self.resolvedType(raw, abstract_origin)),
                    .is_parameter = is_parameter,
                    .inlinee_id = inlinee_id,
                });
            },
            .in_register => |reg| {
                const cv = Symbols.cvRegisterForDwarf(reg) orelse return;
                try scope.locals.append(self.gpa, .{
                    .name = try self.arena.dupe(u8, name),
                    .register = cv,
                    .offset = 0,
                    .type_index = biased(self.resolvedType(raw, abstract_origin)),
                    .is_parameter = is_parameter,
                    .in_register = true,
                    .inlinee_id = inlinee_id,
                });
            },
            // A static local, and a location we do not read. Neither belongs in a
            // frame's variable list under a frame-relative address.
            .address, .unsupported => {},
        }
    }

    fn closeFunction(self: *Walker, functions: *std.ArrayList(FunctionScope)) Error!void {
        var scope = functions.pop() orelse return;
        defer scope.locals.deinit(self.gpa);
        if (scope.locals.items.len == 0) return;
        const start = std.math.cast(u32, self.locals.items.len) orelse return;
        try self.locals.appendSlice(self.gpa, scope.locals.items);
        try self.functions.append(self.gpa, .{
            .low_pc = scope.low_pc,
            .start = start,
            .count = std.math.cast(u32, scope.locals.items.len) orelse return,
        });
    }

    fn closeAggregate(self: *Walker, aggregates: *std.ArrayList(AggregateScope)) Error!void {
        var scope = aggregates.pop() orelse return;
        defer {
            scope.members.deinit(self.gpa);
            scope.enumerators.deinit(self.gpa);
        }
        const raw = &self.raws.items[scope.raw_index];
        raw.members = try self.arena.dupe(Types.Member, scope.members.items);
        raw.enumerators = try self.arena.dupe(Types.EnumMember, scope.enumerators.items);
    }
};

/// The full 64-bit value, for attributes that hold an address.
fn numeric64(value: AttrValue) ?u64 {
    return switch (value) {
        .unsigned => |n| n,
        .signed => |n| std.math.cast(u64, n),
        .reference => |n| n,
        else => null,
    };
}

fn numeric(value: AttrValue) ?u32 {
    return switch (value) {
        .unsigned => |n| std.math.cast(u32, n),
        .signed => |n| std.math.cast(u32, n),
        .reference => |n| std.math.cast(u32, n),
        else => null,
    };
}

fn biased(type_ref: ?u32) u32 {
    // Zero means "no type", which for a `Symbols` index means the same thing: a
    // resolve that answers null, so the caller says `?` rather than naming a type.
    const reference = type_ref orelse return 0;
    return reference +| type_index_bias;
}

fn isTypeTag(tag: u16) bool {
    return switch (tag) {
        Tag.base_type,
        Tag.pointer_type,
        Tag.typedef,
        Tag.const_type,
        Tag.volatile_type,
        Tag.restrict_type,
        Tag.atomic_type,
        Tag.structure_type,
        Tag.union_type,
        Tag.class_type,
        Tag.enumeration_type,
        Tag.array_type,
        Tag.unspecified_type,
        => true,
        else => false,
    };
}

/// Tags whose children carry part of the type: members, enumerators, and the
/// subrange that gives an array its length.
///
/// `array_type` is in this list, and leaving it out is what made every array render
/// as `.{  }`. `DW_AT_count` is **not** an attribute of the array — it sits on a
/// `DW_TAG_subrange_type` child, one per dimension. An array whose length attribute
/// is looked for on the array itself is always length zero, and an empty array is a
/// perfectly plausible thing for a program to have.
fn collectsChildren(tag: u16) bool {
    return switch (tag) {
        Tag.structure_type,
        Tag.union_type,
        Tag.class_type,
        Tag.enumeration_type,
        Tag.array_type,
        => true,
        else => false,
    };
}

/// The DWARF register number a `DW_AT_frame_base` expression names.
///
/// Only the plain `DW_OP_regN` form, which is what Zig emits (`DW_OP_reg6`).
/// `DW_OP_call_frame_cfa` — the other common one — is deliberately *not* mapped to
/// rsp or rbp: the CFA is neither, and pretending otherwise offsets every local in
/// the function by a whole frame.
fn frameBaseRegister(expression: ?[]const u8) ?u8 {
    const bytes = expression orelse return null;
    if (bytes.len != 1) return null;
    if (bytes[0] < Op.reg0 or bytes[0] > Op.reg31) return null;
    return bytes[0] - Op.reg0;
}

// ---------------------------------------------------------------------------
// Type resolution
// ---------------------------------------------------------------------------

const max_chain = 16;

/// Follow typedef/const/volatile/restrict/atomic to the type they qualify.
fn stripQualifiers(walker: *const Walker, start: usize) ?usize {
    var index = start;
    var hops: u32 = 0;
    while (hops < max_chain) : (hops += 1) {
        const raw = walker.raws.items[index];
        switch (raw.tag) {
            Tag.typedef, Tag.const_type, Tag.volatile_type, Tag.restrict_type, Tag.atomic_type => {
                const target = raw.type_ref orelse return null;
                index = walker.raw_by_offset.get(target) orelse return null;
            },
            else => return index,
        }
    }
    // A qualifier chain that loops. Corrupt, or a producer bug; either way there is
    // no type at the end of it.
    return null;
}

fn rawSize(walker: *const Walker, index: usize, depth: u32) u32 {
    if (depth > max_chain) return 0;
    const raw = walker.raws.items[index];
    if (raw.byte_size) |size| return size;
    switch (raw.tag) {
        Tag.pointer_type => return 8,
        Tag.typedef, Tag.const_type, Tag.volatile_type, Tag.restrict_type, Tag.atomic_type => {
            const target = raw.type_ref orelse return 0;
            const next = walker.raw_by_offset.get(target) orelse return 0;
            return rawSize(walker, next, depth + 1);
        },
        Tag.array_type => {
            const count = raw.count orelse return 0;
            const target = raw.type_ref orelse return 0;
            const next = walker.raw_by_offset.get(target) orelse return 0;
            const element = rawSize(walker, next, depth + 1);
            return std.math.cast(u32, count *| element) orelse 0;
        },
        else => return 0,
    }
}

fn baseKind(raw: Raw) Types.Kind {
    const size: u8 = std.math.cast(u8, raw.byte_size orelse 0) orelse return .unknown;
    if (size == 0) return .unknown;
    return switch (raw.encoding orelse 0) {
        Encoding.boolean => .{ .boolean = .{ .size = size } },
        Encoding.float => .{ .float = .{ .size = size } },
        Encoding.signed, Encoding.signed_char => .{ .integer = .{ .size = size, .signed = true } },
        Encoding.unsigned, Encoding.unsigned_char, Encoding.address => .{
            .integer = .{ .size = size, .signed = false },
        },
        // An encoding we do not know is not an integer by default. Complex, packed
        // decimal and the vendor range all exist, and rendering one as a number
        // produces a value that is real bytes read the wrong way.
        else => .unknown,
    };
}

fn typeOf(walker: *const Walker, index: usize) Types.Type {
    const raw = walker.raws.items[index];
    const fallback_name = raw.name orelse "?";

    switch (raw.tag) {
        Tag.base_type => return .{ .name = fallback_name, .kind = baseKind(raw) },

        Tag.pointer_type => return .{
            .name = fallback_name,
            .kind = .{ .pointer = .{ .child = biased(raw.type_ref), .size = 8 } },
        },

        Tag.structure_type, Tag.class_type, Tag.union_type => return .{
            .name = fallback_name,
            .kind = .{ .structure = .{
                .size = raw.byte_size orelse 0,
                .members = raw.members,
                .is_union = raw.tag == Tag.union_type,
            } },
        },

        Tag.enumeration_type => return .{
            .name = fallback_name,
            .kind = .{ .enumeration = .{
                .underlying = biased(raw.type_ref),
                .members = raw.enumerators,
            } },
        },

        Tag.array_type => return .{
            .name = fallback_name,
            .kind = .{ .array = .{
                .child = biased(raw.type_ref),
                .size = rawSize(walker, index, 0),
            } },
        },

        // `@TypeOf(null)` and friends: a type the producer names and gives no
        // representation. Zero-sized, so `void` is what it is — and saying so beats
        // `<unknown type 0x...>`, which appeared inside every optional on Linux and
        // reads as a debugger that lost the type rather than a type with no bytes.
        Tag.unspecified_type => return .{ .name = fallback_name, .kind = .void },

        // A qualifier renders as what it qualifies, under its own name when it has
        // one: `Point` for a typedef, and the underlying name for a bare `const`.
        Tag.typedef, Tag.const_type, Tag.volatile_type, Tag.restrict_type, Tag.atomic_type => {
            const target = stripQualifiers(walker, index) orelse
                return .{ .name = fallback_name, .kind = .unknown };
            if (target == index) return .{ .name = fallback_name, .kind = .unknown };
            const resolved = typeOf(walker, target);
            return .{ .name = raw.name orelse resolved.name, .kind = resolved.kind };
        },

        else => return .{ .name = fallback_name, .kind = .unknown },
    }
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

pub const Sections = struct {
    debug_info: []const u8,
    debug_abbrev: []const u8,
    debug_str: []const u8,
    debug_line_str: []const u8,
};

/// Walk `.debug_info` and return the locals, globals and types it describes.
///
/// Everything in the result is allocated from `arena`, which the caller must keep
/// alive for as long as the `Symbols` that holds it — the strings point into it, not
/// into the file.
pub fn walk(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    sections: Sections,
    preferred_base: u64,
) Error!Result {
    var walker: Walker = .{
        .gpa = gpa,
        .arena = arena,
        .strings = .{
            .debug_str = sections.debug_str,
            .debug_line_str = sections.debug_line_str,
        },
        .info = sections.debug_info,
        .abbrev_section = sections.debug_abbrev,
        .preferred_base = preferred_base,
    };
    defer walker.deinit();

    // Names first, then everything. See `Mode`: a variable inside an inlined body has
    // no name of its own, and the abstract instance that has it is not guaranteed to
    // come earlier in the unit.
    walker.mode = .names;
    try walker.run();
    walker.units_failed = 0; // counted on the pass that produces answers, not twice
    walker.mode = .full;
    try walker.run();

    var entries: std.ArrayList(struct { u32, Types.Type }) = .empty;
    defer entries.deinit(gpa);
    try entries.ensureTotalCapacity(gpa, walker.raws.items.len);
    var it = walker.raw_by_offset.iterator();
    while (it.next()) |entry| {
        const index = entry.value_ptr.*;
        entries.appendAssumeCapacity(.{
            entry.key_ptr.* +| type_index_bias,
            typeOf(&walker, index),
        });
    }

    return .{
        .types = try arena.dupe(struct { u32, Types.Type }, entries.items),
        .locals = try arena.dupe(Symbols.Local, walker.locals.items),
        .functions = try arena.dupe(FunctionLocals, walker.functions.items),
        .globals = try arena.dupe(Symbols.Global, walker.globals.items),
        .inline_ranges = try arena.dupe(InlineRange, walker.inline_ranges.items),
        .units_failed = walker.units_failed,
        .ranged_sites_skipped = walker.ranged_sites_skipped,
    };
}

// ---------------------------------------------------------------------------
// Tests
//
// The walk is driven by hand-built sections rather than by a compiler: that is the
// only way to reach the cases that matter — a form we cannot measure, a qualifier
// chain that loops, an `fbreg` in a function whose frame base we could not read.
// A real ELF exercises the happy path and none of those.
// ---------------------------------------------------------------------------

const testing = std.testing;

test "Cursor.sleb sign-extends, and neither LEB stops only at the end of the section" {
    var negative: Cursor = .{ .bytes = &[_]u8{0x70} }; // -16
    try testing.expectEqual(@as(i64, -16), try negative.sleb());

    var positive: Cursor = .{ .bytes = &[_]u8{0x10} };
    try testing.expectEqual(@as(i64, 16), try positive.sleb());

    // Two bytes, and the sign bit in the second: 0xb8 0x7f is -72. A missing
    // sign-extension gives 8120 — a frame offset that is positive, plausible, and
    // points at the caller's stack.
    var multi: Cursor = .{ .bytes = &[_]u8{ 0xb8, 0x7f } };
    try testing.expectEqual(@as(i64, -72), try multi.sleb());

    // A run of continuation bytes must not walk the whole section.
    var runaway: Cursor = .{ .bytes = &([_]u8{0x80} ** 64) };
    try testing.expectError(error.Truncated, runaway.uleb());
    var runaway_signed: Cursor = .{ .bytes = &([_]u8{0x80} ** 64) };
    try testing.expectError(error.Truncated, runaway_signed.sleb());

    // Truncated: a continuation byte and then nothing.
    var cut: Cursor = .{ .bytes = &[_]u8{0x80} };
    try testing.expectError(error.Truncated, cut.uleb());
}

test "decodeLocation reads the three shapes it claims and refuses the rest" {
    // `DW_OP_breg7 (rsp): 16` — what Zig emits for a parameter, and the shape the
    // whole feature rests on.
    switch (decodeLocation(&[_]u8{ 0x77, 0x10 })) {
        .register_offset => |ro| {
            try testing.expectEqual(@as(u8, 7), ro.dwarf_register);
            try testing.expectEqual(@as(i64, 16), ro.offset);
        },
        else => return error.TestUnexpectedResult,
    }
    // A negative offset, which is where the sign extension shows up.
    switch (decodeLocation(&[_]u8{ 0x76, 0x70 })) {
        .register_offset => |ro| {
            try testing.expectEqual(@as(u8, 6), ro.dwarf_register);
            try testing.expectEqual(@as(i64, -16), ro.offset);
        },
        else => return error.TestUnexpectedResult,
    }
    // `DW_OP_fbreg`, reported against the sentinel so the caller must substitute.
    switch (decodeLocation(&[_]u8{ 0x91, 0x70 })) {
        .register_offset => |ro| {
            try testing.expectEqual(frame_base_register, ro.dwarf_register);
            try testing.expectEqual(@as(i64, -16), ro.offset);
        },
        else => return error.TestUnexpectedResult,
    }
    // The value is in the register, not at it.
    try testing.expectEqual(@as(u8, 0), decodeLocation(&[_]u8{0x50}).in_register);
    try testing.expectEqual(@as(u8, 31), decodeLocation(&[_]u8{0x6f}).in_register);
    // A global.
    try testing.expectEqual(
        @as(u64, 0x1234),
        decodeLocation(&[_]u8{ 0x03, 0x34, 0x12, 0, 0, 0, 0, 0, 0 }).address,
    );

    // Everything else. Each of these is an expression that *computes* an address,
    // and taking its first operation alone yields a real number pointing at the
    // wrong object — which is the reason for `unsupported`.
    try testing.expect(decodeLocation(&.{}) == .unsupported);
    // A breg with trailing operations: `DW_OP_breg7 8; DW_OP_deref`.
    try testing.expect(decodeLocation(&[_]u8{ 0x77, 0x08, 0x06 }) == .unsupported);
    // A reg with anything after it.
    try testing.expect(decodeLocation(&[_]u8{ 0x50, 0x06 }) == .unsupported);
    // An addr of the wrong width.
    try testing.expect(decodeLocation(&[_]u8{ 0x03, 0x34, 0x12 }) == .unsupported);
    // DW_OP_call_frame_cfa, DW_OP_stack_value, a piece.
    try testing.expect(decodeLocation(&[_]u8{0x9c}) == .unsupported);
    try testing.expect(decodeLocation(&[_]u8{0x9f}) == .unsupported);
    // A truncated breg: the operand is missing.
    try testing.expect(decodeLocation(&[_]u8{0x77}) == .unsupported);
}

test "frameBaseRegister: only a plain register, never the CFA" {
    try testing.expectEqual(@as(?u8, 6), frameBaseRegister(&[_]u8{0x56})); // DW_OP_reg6 (rbp)
    try testing.expectEqual(@as(?u8, 7), frameBaseRegister(&[_]u8{0x57})); // DW_OP_reg7 (rsp)
    // DW_OP_call_frame_cfa. The CFA is neither rsp nor rbp, and mapping it to
    // either offsets every local in the function by a whole frame — a listing of
    // real-looking values, all from the wrong place.
    try testing.expectEqual(@as(?u8, null), frameBaseRegister(&[_]u8{0x9c}));
    try testing.expectEqual(@as(?u8, null), frameBaseRegister(&[_]u8{ 0x56, 0x00 }));
    try testing.expectEqual(@as(?u8, null), frameBaseRegister(&.{}));
    try testing.expectEqual(@as(?u8, null), frameBaseRegister(null));
}

test "biased: a type index never lands in CodeView's simple-type space" {
    // The whole reason the bias exists: the first compile unit's DIEs sit at tiny
    // offsets, and `Types.resolve` answers anything below 0x1000 from CodeView's
    // built-in table without consulting ours.
    try testing.expect(biased(0xb) >= 0x1000);
    try testing.expect(biased(0xc0a) >= 0x1000);
    // No type is still no type, not "the type at the bias".
    try testing.expectEqual(@as(u32, 0), biased(null));
    // Saturating: a DIE offset near the top of u32 must not wrap into the simple
    // space, which is exactly where it would land.
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), biased(std.math.maxInt(u32)));
}

test "baseKind refuses an encoding it does not know instead of calling it an int" {
    try testing.expectEqual(
        Types.Kind{ .boolean = .{ .size = 1 } },
        baseKind(.{ .tag = Tag.base_type, .byte_size = 1, .encoding = Encoding.boolean }),
    );
    try testing.expectEqual(
        Types.Kind{ .integer = .{ .size = 4, .signed = true } },
        baseKind(.{ .tag = Tag.base_type, .byte_size = 4, .encoding = Encoding.signed }),
    );
    try testing.expectEqual(
        Types.Kind{ .integer = .{ .size = 8, .signed = false } },
        baseKind(.{ .tag = Tag.base_type, .byte_size = 8, .encoding = Encoding.unsigned }),
    );
    try testing.expectEqual(
        Types.Kind{ .float = .{ .size = 8 } },
        baseKind(.{ .tag = Tag.base_type, .byte_size = 8, .encoding = Encoding.float }),
    );
    // DW_ATE_complex_float: real bytes that are not one number. Rendering it as an
    // integer would print half of it and look fine.
    try testing.expect(baseKind(.{ .tag = Tag.base_type, .byte_size = 16, .encoding = 0x03 }) == .unknown);
    // No size, or a size no scalar has.
    try testing.expect(baseKind(.{ .tag = Tag.base_type, .encoding = Encoding.signed }) == .unknown);
    try testing.expect(baseKind(.{
        .tag = Tag.base_type,
        .byte_size = 300,
        .encoding = Encoding.signed,
    }) == .unknown);
}
