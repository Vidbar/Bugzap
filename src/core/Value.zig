//! Rendering values read out of the debuggee.
//!
//! This is where a debugger either helps or gets in the way. GDB and LLDB show
//! Zig values through a C-shaped lens: a `[]const u8` becomes `struct { ptr,
//! len }`, an optional becomes a struct with a mystery bool. We use the fact
//! that Zig writes real Zig type names into the debug info to render values
//! the way the programmer wrote them.

const std = @import("std");
const Symbols = @import("../symbols/Symbols.zig");
const Types = Symbols.Types;

/// How much of a string/array to print before truncating.
const max_elements = 32;
const max_string_bytes = 64;
/// Nested struct rendering depth, to keep recursive types finite.
const max_depth = 3;

pub const Context = struct {
    types: *const Types,
    /// Reads debuggee memory; returns an error when the address is unmapped.
    read: *const fn (ctx: *anyopaque, address: u64, buffer: []u8) anyerror!void,
    read_ctx: *anyopaque,

    fn readMemory(self: Context, address: u64, buffer: []u8) !void {
        return self.read(self.read_ctx, address, buffer);
    }
};

/// One step down into a composite value: a struct field, an array element, or
/// what a pointer points at.
///
/// WHY THIS EXISTS SEPARATELY FROM `format`: the renderer prints a value whole,
/// which is the right answer in a terminal and the wrong one in an editor's
/// variables pane, where the user expects a tree they can open. It is also the
/// only way to see past the truncation — `format` stops at `max_elements` and
/// says "...55 more", and those 55 were simply unreachable.
pub const Child = struct {
    /// `.x` for a field, `[3]` for an element, `.*` for a pointee. Spelled the
    /// way it would be written in Zig, so the name doubles as the expression
    /// that reaches it.
    name: []const u8,
    address: u64,
    type_index: u32,
};

/// How many children `children` will produce for one value at most.
///
/// Far above `max_elements`, because this is the path that exists to get past
/// truncation — but still bounded: a corrupt length field describing four
/// billion elements must not become four billion rows.
pub const max_children = 512;

/// The children of the value at `address`, or an empty slice for a scalar.
///
/// Names are allocated from `gpa`; the caller frees them with `freeChildren`.
pub fn children(
    ctx: Context,
    gpa: std.mem.Allocator,
    address: u64,
    type_index: u32,
) ![]Child {
    const ty = ctx.types.resolve(type_index) orelse return &.{};

    var out: std.ArrayList(Child) = .empty;
    errdefer freeChildrenList(gpa, &out);

    switch (ty.kind) {
        .structure => |s| {
            for (s.members) |member| {
                if (out.items.len >= max_children) break;
                try out.append(gpa, .{
                    .name = try std.fmt.allocPrint(gpa, ".{s}", .{member.name}),
                    .address = address + member.offset,
                    .type_index = member.type_index,
                });
            }
        },

        .array => |a| {
            const child = ctx.types.resolve(a.child) orelse return out.toOwnedSlice(gpa);
            const child_size = child.size(ctx.types);
            if (child_size == 0) return out.toOwnedSlice(gpa);
            // A byte array renders as text and has nothing useful to open.
            if (isByte(child)) return out.toOwnedSlice(gpa);
            const count = @min(a.size / child_size, max_children);
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                try out.append(gpa, .{
                    .name = try std.fmt.allocPrint(gpa, "[{d}]", .{i}),
                    .address = address + i * child_size,
                    .type_index = a.child,
                });
            }
        },

        // One child: what it points at. Read through, because the pane shows
        // the pointee and not the address — which is what `format` does too.
        .pointer => |p| {
            var buffer: [8]u8 = undefined;
            const size = @min(@max(p.size, 1), 8);
            ctx.readMemory(address, buffer[0..size]) catch return out.toOwnedSlice(gpa);
            const target = readUnsigned(buffer[0..size]);
            // A null pointer has no child. Offering one would invite a read of
            // address zero and report `<unreadable>` as if something were wrong
            // with the memory rather than with the pointer.
            if (target == 0) return out.toOwnedSlice(gpa);
            try out.append(gpa, .{
                .name = try gpa.dupe(u8, ".*"),
                .address = target,
                .type_index = p.child,
            });
        },

        else => {},
    }

    return out.toOwnedSlice(gpa);
}

pub fn freeChildren(gpa: std.mem.Allocator, list: []const Child) void {
    for (list) |c| gpa.free(c.name);
    gpa.free(list);
}

fn freeChildrenList(gpa: std.mem.Allocator, list: *std.ArrayList(Child)) void {
    for (list.items) |c| gpa.free(c.name);
    list.deinit(gpa);
}

/// Format the value of type `type_index` stored at `address`.
pub fn format(
    ctx: Context,
    writer: *std.Io.Writer,
    address: u64,
    type_index: u32,
    depth: u32,
) !void {
    const ty = ctx.types.resolve(type_index) orelse {
        try writer.print("<unknown type 0x{x}>", .{type_index});
        return;
    };
    return formatTyped(ctx, writer, address, ty, depth);
}

fn formatTyped(
    ctx: Context,
    writer: *std.Io.Writer,
    address: u64,
    ty: Types.Type,
    depth: u32,
) anyerror!void {
    switch (ty.kind) {
        .void => try writer.writeAll("void"),

        .boolean => |b| {
            var buf: [8]u8 = undefined;
            try ctx.readMemory(address, buf[0..b.size]);
            const truthy = for (buf[0..b.size]) |byte| {
                if (byte != 0) break true;
            } else false;
            try writer.writeAll(if (truthy) "true" else "false");
        },

        .integer => |i| {
            var buf: [16]u8 = undefined;
            if (i.size > buf.len) return writer.writeAll("<oversized int>");
            try ctx.readMemory(address, buf[0..i.size]);
            // 128-bit path for everything: it is correct at every width up to
            // 16 bytes, so `u128`/`i128` print their real value instead of a
            // truncated low half.
            if (i.signed) {
                try writer.print("{d}", .{readSigned128(buf[0..i.size])});
            } else {
                try writer.print("{d}", .{readUnsigned128(buf[0..i.size])});
            }
        },

        .float => |f| {
            var buf: [8]u8 = undefined;
            try ctx.readMemory(address, buf[0..f.size]);
            switch (f.size) {
                4 => try writer.print("{d}", .{@as(f32, @bitCast(std.mem.readInt(u32, buf[0..4], .little)))}),
                8 => try writer.print("{d}", .{@as(f64, @bitCast(std.mem.readInt(u64, buf[0..8], .little)))}),
                else => try writer.writeAll("<float>"),
            }
        },

        .pointer => |p| {
            var buf: [8]u8 = undefined;
            try ctx.readMemory(address, &buf);
            const target = std.mem.readInt(u64, &buf, .little);
            if (target == 0) return writer.writeAll("null");
            try writer.print("0x{x}", .{target});

            // Follow the pointer and show what it points at. This matters more
            // in Zig than in C: the calling convention passes many arguments
            // by reference, so a parameter the programmer declared as `?Point`
            // shows up here as `*?Point`. Depth-limited for recursive types.
            if (depth >= max_depth) return;
            const child = ctx.types.resolve(p.child) orelse return;
            switch (child.kind) {
                .void, .unknown => return,
                else => {},
            }
            // A pointer to bytes is nearly always text in Zig ([*:0]const u8,
            // C strings). Showing the first byte as a number helps nobody.
            if (isByte(child)) {
                try writer.writeAll(" ");
                try formatCString(ctx, writer, target);
                return;
            }
            try writer.writeAll(" -> ");
            formatTyped(ctx, writer, target, child, depth + 1) catch
                try writer.writeAll("<unreadable>");
        },

        .enumeration => |e| {
            const underlying = ctx.types.resolve(e.underlying);
            const size = if (underlying) |u| @min(@max(u.size(ctx.types), 1), 8) else 4;
            var buf: [8]u8 = undefined;
            try ctx.readMemory(address, buf[0..size]);
            const value = readUnsigned(buf[0..size]);

            for (e.members) |member| {
                if (member.value != value) continue;
                // Zig lowers error sets to enums too, so the same table gives
                // us `error.OutOfMemory` instead of a meaningless number.
                if (!isErrorSet(ty.name)) {
                    try writer.print(".{s}", .{member.name});
                } else if (std.mem.startsWith(u8, member.name, "error.")) {
                    // Zig already spells the enumerator "error.Foo" for error
                    // sets; adding our own prefix produced "error.error.Foo".
                    try writer.writeAll(member.name);
                } else {
                    try writer.print("error.{s}", .{member.name});
                }
                return;
            }
            // Unnamed value: a cast from an integer, or debug info we can't
            // fully read. The number is still better than nothing.
            if (isErrorSet(ty.name) and value == 0) return writer.writeAll("no error");
            try writer.print("{d}", .{value});
        },

        .array => |a| {
            const child = ctx.types.resolve(a.child) orelse {
                try writer.writeAll("<array>");
                return;
            };
            const child_size = child.size(ctx.types);
            if (child_size == 0) return writer.writeAll("[]");

            // A byte array is almost always text in Zig code.
            if (isByte(child)) return formatString(ctx, writer, address, a.size);

            const count = a.size / child_size;
            try writer.writeAll(".{ "); // Zig's own literal syntax
            var i: u32 = 0;
            while (i < @min(count, max_elements)) : (i += 1) {
                if (i > 0) try writer.writeAll(", ");
                try formatTyped(ctx, writer, address + i * child_size, child, depth + 1);
            }
            if (count > max_elements) try writer.print(", ...{d} more", .{count - max_elements});
            try writer.writeAll(" }");
        },

        .structure => |s| {
            // Zig-aware rendering: the type name tells us what this really is.
            if (try formatZigType(ctx, writer, address, ty, s.members, depth)) return;

            // A packed struct reaches debug info as its backing integer: the
            // field names are gone. Show the bits rather than a `.bits = 5`
            // that pretends to be a normal struct.
            if (s.members.len == 1 and std.mem.eql(u8, s.members[0].name, "bits")) {
                const backing = ctx.types.resolve(s.members[0].type_index);
                const size = if (backing) |b| @min(@max(b.size(ctx.types), 1), 8) else 1;
                var buf: [8]u8 = undefined;
                try ctx.readMemory(address, buf[0..size]);
                // The type name is printed alongside the value already.
                try writer.print("0b{b:0>8}", .{readUnsigned(buf[0..size])});
                return;
            }

            if (depth >= max_depth) return writer.print("{s}{{ ... }}", .{ty.name});
            try writer.writeAll(".{ ");
            for (s.members, 0..) |member, i| {
                if (i > 0) try writer.writeAll(", ");
                if (i >= max_elements) {
                    try writer.writeAll("...");
                    break;
                }
                try writer.print(".{s} = ", .{member.name});
                try format(ctx, writer, address + member.offset, member.type_index, depth + 1);
            }
            try writer.writeAll(" }");
        },

        .unknown => try writer.print("<{s}>", .{ty.name}),
    }
}

/// Recognise the Zig types that CodeView flattens into plain structs, and
/// render them the way Zig source spells them. Returns true when handled.
fn formatZigType(
    ctx: Context,
    writer: *std.Io.Writer,
    address: u64,
    ty: Types.Type,
    members: []const Types.Member,
    depth: u32,
) !bool {
    // The standard library's containers, which CodeView describes as the plain
    // structs they are. Before the slice check, because `ArrayList` *contains* a
    // slice and would otherwise never be looked at as a whole.
    if (try formatStdContainer(ctx, writer, address, ty, members, depth)) return true;

    // Slices are lowered to { ptr, len }. Detect them structurally rather than
    // by name: `[]u8`, `[]const u8`, `[:0]const u8` and `[:0]u8` all have to
    // work, and matching on the spelling missed the sentinel forms.
    if (findMember(members, "ptr")) |ptr_member| if (findMember(members, "len")) |len_member| {
        return try formatSlice(ctx, writer, address, ty.name, ptr_member, len_member, depth);
    };

    // Optionals: Zig lowers `?T` to { payload: T, some: bool }.
    if (findMember(members, "some")) |flag| {
        if (findMember(members, "payload")) |payload| {
            var buf: [1]u8 = undefined;
            try ctx.readMemory(address + flag.offset, &buf);
            if (buf[0] == 0) {
                try writer.writeAll("null");
            } else {
                try format(ctx, writer, address + payload.offset, payload.type_index, depth);
            }
            return true;
        }
    }

    // Tagged unions: { payload: union {...}, tag: E }. Show only the active
    // variant — the whole point of a tagged union, and exactly what GDB and
    // LLDB fail to do for Zig.
    if (findMember(members, "tag")) |tag_member| {
        if (findMember(members, "payload")) |payload_member| {
            const payload_type = ctx.types.resolve(payload_member.type_index);
            if (payload_type != null and payload_type.?.kind == .structure and
                payload_type.?.kind.structure.is_union)
            {
                const variants = payload_type.?.kind.structure.members;
                var buf: [8]u8 = undefined;
                const tag_type = ctx.types.resolve(tag_member.type_index);
                const tag_size = if (tag_type) |t| @min(@max(t.size(ctx.types), 1), 8) else 1;
                try ctx.readMemory(address + tag_member.offset, buf[0..tag_size]);
                const tag = readUnsigned(buf[0..tag_size]);

                // Zig numbers enum tags from 0 in declaration order, which is
                // the same order the union members appear in.
                if (tag < variants.len) {
                    const variant = variants[tag];
                    try writer.print(".{{ .{s} = ", .{variant.name});
                    try format(
                        ctx,
                        writer,
                        address + payload_member.offset + variant.offset,
                        variant.type_index,
                        depth + 1,
                    );
                    try writer.writeAll(" }");
                    return true;
                }
                try writer.print("<invalid tag {d}>", .{tag});
                return true;
            }
        }
    }

    // Error unions: Zig lowers `E!T` to { error: E, payload: T }. A non-zero
    // error wins; otherwise the payload is the real value.
    if (findMember(members, "error")) |err_member| {
        var buf: [8]u8 = undefined;
        const err_type = ctx.types.resolve(err_member.type_index);
        const err_size = if (err_type) |t| @min(@max(t.size(ctx.types), 1), 8) else 2;
        try ctx.readMemory(address + err_member.offset, buf[0..err_size]);
        const code = readUnsigned(buf[0..err_size]);

        if (code != 0) {
            if (err_type) |t| {
                try formatTyped(ctx, writer, address + err_member.offset, t, depth);
            } else {
                try writer.print("error(0x{x})", .{code});
            }
            return true;
        }
        if (findMember(members, "payload")) |payload| {
            try format(ctx, writer, address + payload.offset, payload.type_index, depth);
            return true;
        }
    }

    return false;
}

/// Render a `{ ptr, len }` pair — a slice, or the `items` of a container.
///
/// Extracted from `formatZigType` so the container recognisers can reuse it: an
/// `ArrayList` is exactly this plus a capacity, and printing the elements a second
/// way would be a second set of truncation and string rules to keep in step.
fn formatSlice(
    ctx: Context,
    writer: *std.Io.Writer,
    address: u64,
    type_name: []const u8,
    ptr_member: Types.Member,
    len_member: Types.Member,
    depth: u32,
) !bool {
    var buf: [8]u8 = undefined;
    try ctx.readMemory(address + ptr_member.offset, &buf);
    const data_ptr = std.mem.readInt(u64, &buf, .little);
    try ctx.readMemory(address + len_member.offset, &buf);
    const len = std.mem.readInt(u64, &buf, .little);

    if (data_ptr == 0) {
        try writer.print("{s}{{ null, len = {d} }}", .{ type_name, len });
        return true;
    }
    // A length no allocation could have means the variable isn't really
    // live here (declared but not yet assigned, or its slot was reused).
    // Saying so beats printing megabytes of stack garbage.
    if (len > (1 << 32)) {
        try writer.writeAll("<not initialised yet>");
        return true;
    }

    // Strings are the common case and deserve to look like strings.
    const child = childOfPointer(ctx, ptr_member.type_index);
    if (child != null and isByte(child.?)) {
        try formatString(ctx, writer, data_ptr, @intCast(@min(len, max_string_bytes)));
        if (len > max_string_bytes) try writer.print("...({d} bytes)", .{len});
        return true;
    }

    try writer.writeAll(".{ ");
    if (child) |c| {
        const elem_size = c.size(ctx.types);
        var i: u64 = 0;
        while (i < @min(len, max_elements) and elem_size > 0) : (i += 1) {
            if (i > 0) try writer.writeAll(", ");
            try formatTyped(ctx, writer, data_ptr + i * elem_size, c, depth + 1);
        }
    }
    // Only spell out the length when the list was cut short; otherwise
    // it's visible by counting and just adds noise.
    if (len > max_elements) {
        try writer.print(", ...{d} more }} (len {d})", .{ len - max_elements, len });
    } else {
        try writer.writeAll(" }");
    }
    return true;
}

// ---------------------------------------------------------------------------
// Standard-library containers.
//
// WHY THIS IS THE POINT OF THE WHOLE FILE: a debugger that shows an `ArrayList`
// as `.{ .items = .{ 11, 22 }, .capacity = 33 }` is showing its implementation.
// The programmer wrote a list, and every generic debugger — GDB, LLDB — can only
// show the struct, because the struct is all the debug info says. What Zig gives
// us is enough type detail to recognise the container and print the *thing*.
//
// THE RULE, and it matters more here than anywhere else in this file: a recogniser
// that is not certain **does not format**, and falls through to the structural
// rendering. An `ArrayList` misread by one field prints a list with an invented
// length and invented elements — a plausible, false answer, which is the failure
// this project spends most of its comments avoiding. Every recogniser therefore
// checks the *shape* (which fields, of which kinds) as well as the name: a
// generic's mangled name is not stable between compiler versions, so the name
// alone would rot, and the shape alone could match somebody's own two-field
// struct.
// ---------------------------------------------------------------------------

/// Try every container recogniser. False means "not one of these", and the
/// caller carries on as if this had never been asked.
fn formatStdContainer(
    ctx: Context,
    writer: *std.Io.Writer,
    address: u64,
    ty: Types.Type,
    members: []const Types.Member,
    depth: u32,
) !bool {
    if (try formatArrayList(ctx, writer, address, ty, members, depth)) return true;
    if (try formatHashMap(ctx, writer, address, ty, members, depth)) return true;
    if (try formatManagedWrapper(ctx, writer, address, ty, members, depth)) return true;
    return false;
}

/// The *managed* containers, which are a thin wrapper: `std.AutoHashMap(K,V)` is
/// `{ unmanaged: HashMapUnmanaged(...), allocator: Allocator, ctx: Context }`.
///
/// FOUND BY MEASURING, and it would have been an embarrassing hole: the recognisers
/// above look at the fields of the value they are handed, so a managed map — the
/// spelling most user code actually writes — matched none of them and printed as a
/// wrapper around a struct around a pointer.
///
/// Delegation rather than a second recogniser: whatever the inner value is, it is
/// rendered by whoever knows how, and this stays correct when a new container is
/// added. The allocator and the context are dropped on purpose — they are
/// bookkeeping, not the value, and an `Allocator` is a vtable pointer that tells
/// the reader nothing about their data.
// WHY `MultiArrayList` AND `ArrayHashMap` ARE NOT HERE, and should not be added
// without solving this first.
//
// A `MultiArrayList(T)` is `{ bytes: [*]u8, len, capacity }`: one allocation with a
// separate contiguous array per field of `T`. To read element `i` of field `f` you
// need where field `f`'s array starts, and that depends on the order the arrays are
// laid out in — which std computes as **sorted by alignment, descending**. Two
// things make that order unreachable from here:
//
//   1. `Types.Member` has no alignment, because CodeView does not record one. It
//      could be *guessed* from field sizes, but `align(N)` attributes are invisible
//      in the debug info and would make the guess silently wrong.
//   2. The sort is `std.mem.sort`, which is **not stable**. Fields with equal
//      alignment — the common case, `struct { a: u32, b: u32 }` — end up in an order
//      that is deterministic for the algorithm and not derivable from the type.
//      Reproducing it means reimplementing block sort against a version of std.
//
// And unlike the hash map, there is no redundant field to check a hypothesis
// against: a wrong order does not fail, it prints a table of real bytes read from
// the wrong columns. Values that are individually plausible, in a shape that looks
// authoritative, with nothing to reveal the error — the single most expensive answer
// a debugger can give. `ArrayHashMap` is excluded for the same reason: its entries
// *are* a `MultiArrayList`.
//
// The structural rendering of both is honest and less useful, which is the right way
// round.

/// `anyerror` rather than an inferred set, because this and `formatStdContainer`
/// call each other: a managed container delegates to the recognisers, and the
/// recognisers include this one. Two inferred error sets that depend on each other
/// are a dependency loop the compiler refuses.
fn formatManagedWrapper(
    ctx: Context,
    writer: *std.Io.Writer,
    address: u64,
    ty: Types.Type,
    members: []const Types.Member,
    depth: u32,
) anyerror!bool {
    _ = ty;
    const inner = findMember(members, "unmanaged") orelse return false;
    // Only when the wrapper is exactly that: a wrapper. A struct that happens to
    // have a field called `unmanaged` among many others is not one.
    if (members.len > 3) return false;
    const inner_type = ctx.types.resolve(inner.type_index) orelse return false;
    if (inner_type.kind != .structure) return false;
    // And only when the inner value is something we recognise. Otherwise the
    // wrapper would be hidden to show a struct anyway, which loses the field name
    // for nothing.
    return formatStdContainer(
        ctx,
        writer,
        address + inner.offset,
        inner_type,
        inner_type.kind.structure.members,
        depth,
    );
}

/// `std.HashMapUnmanaged` and everything built on it — `AutoHashMap`,
/// `StringHashMap`, managed or not.
///
/// This is the container that is genuinely unreadable without help. What the debug
/// info describes is `{ metadata: ?[*]u8, size: u32, available: u32 }`, so what a
/// debugger shows today is a pointer and two counters: the keys and values are in
/// one allocation reachable only through that pointer, laid out in a way nothing in
/// the type record mentions.
///
/// THE LAYOUT, read out of `std/hash_map.zig` rather than remembered: `metadata`
/// points into the *middle* of a single allocation. Immediately before it sits a
/// `Header { values: [*]V, keys: [*]K, capacity: u32 }`, so the pointers to the two
/// arrays and the real capacity are at `metadata - @sizeOf(Header)`. Each metadata
/// byte is a packed `{ fingerprint: u7, used: u1 }`, so bit 7 says whether slot i
/// holds a live entry.
///
/// AND WHY THE GUARDS MATTER MORE THAN THE FEATURE: every one of those facts is an
/// assumption about somebody else's data structure, and the std library is free to
/// change it. A wrong assumption here does not produce an error — it produces a map
/// with plausible keys and values that the program never contained, which is the
/// most expensive kind of wrong a debugger can be. So the layout is *validated*
/// before anything is printed, and the strongest check is the last one: the number
/// of slots whose used bit is set has to equal the `size` the struct itself
/// reports. Those two numbers come from completely different places, and if the
/// layout hypothesis is wrong they will not agree.
fn formatHashMap(
    ctx: Context,
    writer: *std.Io.Writer,
    address: u64,
    ty: Types.Type,
    members: []const Types.Member,
    depth: u32,
) !bool {
    if (std.mem.indexOf(u8, ty.name, "HashMap") == null and
        std.mem.indexOf(u8, ty.name, "hash_map") == null) return false;

    const metadata_member = findMember(members, "metadata") orelse return false;
    const size_member = findMember(members, "size") orelse return false;
    const available_member = findMember(members, "available") orelse return false;
    _ = available_member;

    // The key and value types come out of the *name*, because the struct has no
    // member of either type. Both have to resolve or nothing is printed: a map
    // whose values cannot be rendered is not a map this function can honestly
    // describe.
    var args_buf: [2][]const u8 = undefined;
    const args = genericArgs(ty.name, &args_buf) orelse return false;
    const key_type = resolveTypeName(ctx, args[0]) orelse return false;
    const value_type = resolveTypeName(ctx, args[1]) orelse return false;

    var buf: [8]u8 = @splat(0);
    try ctx.readMemory(address + metadata_member.offset, &buf);
    const metadata = std.mem.readInt(u64, &buf, .little);

    const size_type = ctx.types.resolve(size_member.type_index) orelse return false;
    if (size_type.kind != .integer) return false;
    const size_width = @min(@max(size_type.kind.integer.size, 1), 8);
    @memset(&buf, 0);
    try ctx.readMemory(address + size_member.offset, buf[0..size_width]);
    const size = readUnsigned(buf[0..size_width]);

    // A null metadata pointer is an empty map — and the *only* correct answer for
    // it, because there is no allocation and therefore no header. Reading one
    // would be a read of address -24.
    if (metadata == 0) {
        if (size != 0) return false; // a map with entries and no allocation is not a map
        try writer.writeAll(".{}");
        return true;
    }

    // Header, at metadata - sizeof(Header). Two 8-byte pointers and a u32,
    // 8-aligned, so 24 bytes.
    const header_size: u64 = 24;
    if (metadata < header_size) return false;
    var header: [header_size]u8 = undefined;
    ctx.readMemory(metadata - header_size, &header) catch return false;
    const values_ptr = std.mem.readInt(u64, header[0..8], .little);
    const keys_ptr = std.mem.readInt(u64, header[8..16], .little);
    const capacity = std.mem.readInt(u32, header[16..20], .little);

    // Everything that must hold if this really is a hash map's header.
    if (capacity == 0 or capacity > max_map_capacity) return false;
    if (!std.math.isPowerOfTwo(capacity)) return false; // std always grows by doubling
    if (size > capacity) return false;
    if (keys_ptr == 0 or values_ptr == 0) return false;

    const key_size = key_type.size(ctx.types);
    const value_size = value_type.size(ctx.types);
    if (key_size == 0) return false;

    // The metadata array, in chunks off the stack: this renderer has no allocator,
    // and a map's capacity can be large. Every slot is examined, not just the ones
    // that get printed, because the count is the check.
    var slots: [256]u8 = undefined;
    var used: u64 = 0;
    {
        var at: u32 = 0;
        while (at < capacity) {
            const want = @min(slots.len, capacity - at);
            ctx.readMemory(metadata + at, slots[0..want]) catch return false;
            for (slots[0..want]) |slot| {
                if (slot & 0x80 != 0) used += 1;
            }
            at += @intCast(want);
        }
    }
    // THE CHECK. `size` is a field of the struct; `used` was counted through a
    // pointer whose meaning this function assumed. If they disagree, the
    // assumption is wrong and nothing here may be printed.
    if (used != size) return false;

    try writer.writeAll(".{ ");
    var shown: u64 = 0;
    {
        var at: u32 = 0;
        outer: while (at < capacity) {
            const want = @min(slots.len, capacity - at);
            // Already read once above; a second read can only fail if the program
            // is being changed underneath us, and then nothing is worth printing.
            ctx.readMemory(metadata + at, slots[0..want]) catch return false;
            for (slots[0..want], 0..) |slot, offset| {
                if (slot & 0x80 == 0) continue;
                if (shown >= max_elements) break :outer;
                if (shown > 0) try writer.writeAll(", ");
                const i = at + offset;
                try formatTyped(ctx, writer, keys_ptr + i * key_size, key_type, depth + 1);
                try writer.writeAll(" -> ");
                try formatTyped(ctx, writer, values_ptr + i * value_size, value_type, depth + 1);
                shown += 1;
            }
            at += @intCast(want);
        }
    }
    if (shown < size) {
        try writer.print(", ...{d} more }} (size {d})", .{ size - shown, size });
    } else {
        try writer.print(" }} (size {d})", .{size});
    }
    return true;
}

/// The largest map this will read. A capacity beyond this is not a map we are
/// looking at — and the metadata array is read whole, so it also bounds that read.
const max_map_capacity: u32 = 1 << 20;

/// The first two comma-separated arguments of `Name(a,b,...)`, or null.
///
/// Paren-aware, and that is the whole difficulty: the third argument of a
/// `HashMapUnmanaged` is itself a generic —
/// `hash_map.HashMapUnmanaged(u32,u32,hash_map.AutoContext(u32),80)` — so splitting
/// on commas gives `AutoContext(u32` and `80` as separate arguments. Only depth-1
/// commas separate.
fn genericArgs(name: []const u8, out: *[2][]const u8) ?[]const []const u8 {
    const open = std.mem.indexOfScalar(u8, name, '(') orelse return null;
    if (!std.mem.endsWith(u8, name, ")")) return null;
    const inner = name[open + 1 .. name.len - 1];

    var found: usize = 0;
    var depth: usize = 0;
    var start: usize = 0;
    for (inner, 0..) |c, i| {
        switch (c) {
            '(' => depth += 1,
            ')' => {
                if (depth == 0) return null;
                depth -= 1;
            },
            ',' => if (depth == 0) {
                if (found < out.len) {
                    out[found] = std.mem.trim(u8, inner[start..i], " ");
                    found += 1;
                }
                start = i + 1;
                if (found == out.len) return out[0..found];
            },
            else => {},
        }
    }
    if (depth != 0) return null;
    if (found < out.len and start < inner.len) {
        out[found] = std.mem.trim(u8, inner[start..], " ");
        found += 1;
    }
    if (found < out.len) return null;
    return out[0..found];
}

/// A type index for a type written by name. Primitives first — they have fixed
/// indices and no record — then the stream's own table of named aggregates.
fn resolveTypeName(ctx: Context, name: []const u8) ?Types.Type {
    if (name.len == 0) return null;
    if (builtinTypeIndex(name)) |index| return ctx.types.resolve(index);
    const index = ctx.types.indexOfName(name) orelse return null;
    return ctx.types.resolve(index);
}

/// CodeView's fixed indices for the primitive types, by their Zig spelling.
///
/// A table rather than a search because these have no records to search: they are
/// numbers the format reserves. The values are the same ones `Types.simpleType`
/// decodes, so the two must agree — which is why the sizes are spelled out here
/// instead of being computed.
fn builtinTypeIndex(name: []const u8) ?u32 {
    const table = [_]struct { []const u8, u32 }{
        .{ "u8", 0x20 },  .{ "i8", 0x10 },
        .{ "u16", 0x21 }, .{ "i16", 0x11 },
        .{ "u32", 0x75 }, .{ "i32", 0x74 },
        .{ "u64", 0x23 }, .{ "i64", 0x13 },
        .{ "usize", 0x23 }, .{ "isize", 0x13 },
        .{ "bool", 0x30 },
    };
    for (table) |entry| {
        if (std.mem.eql(u8, entry[0], name)) return entry[1];
    }
    return null;
}

/// `std.ArrayList(T)` in all its spellings — the name Zig 0.16 emits is
/// `array_list.Aligned(u32,null)`, and older ones say `ArrayList(u32)` or
/// `ArrayListUnmanaged(u32)`.
///
/// Rendered as the list plus what a list has that a slice does not: its capacity.
/// The elements come out of `formatSlice`, so they truncate and turn into strings
/// by exactly the same rules as any other slice.
fn formatArrayList(
    ctx: Context,
    writer: *std.Io.Writer,
    address: u64,
    ty: Types.Type,
    members: []const Types.Member,
    depth: u32,
) !bool {
    if (!nameLooksLikeArrayList(ty.name)) return false;
    // Exactly two fields, and both the right ones. A struct that merely *has* an
    // `items` and a `capacity` among five other fields is something else.
    if (members.len != 2) return false;
    const items = findMember(members, "items") orelse return false;
    const capacity = findMember(members, "capacity") orelse return false;

    // `items` must itself be a slice, and `capacity` an integer. Without these
    // two checks the name is doing all the work, and a name is a string.
    const items_type = ctx.types.resolve(items.type_index) orelse return false;
    if (items_type.kind != .structure) return false;
    const items_members = items_type.kind.structure.members;
    const ptr_member = findMember(items_members, "ptr") orelse return false;
    const len_member = findMember(items_members, "len") orelse return false;

    const capacity_type = ctx.types.resolve(capacity.type_index) orelse return false;
    if (capacity_type.kind != .integer) return false;
    const capacity_size = @min(capacity_type.kind.integer.size, 8);
    if (capacity_size == 0) return false;

    var buf: [8]u8 = @splat(0);
    try ctx.readMemory(address + capacity.offset, buf[0..capacity_size]);
    const cap = readUnsigned(buf[0..capacity_size]);

    // Read the length too, only to sanity-check it against the capacity. A list
    // whose length exceeds its capacity is not a list — it is an uninitialised
    // variable, or the wrong struct — and `formatSlice` would happily print
    // `cap`-worth of stack garbage as elements.
    try ctx.readMemory(address + items.offset + len_member.offset, buf[0..8]);
    const len = std.mem.readInt(u64, &buf, .little);
    if (len > cap) return false;

    if (!try formatSlice(ctx, writer, address + items.offset, ty.name, ptr_member, len_member, depth))
        return false;
    // The capacity is what distinguishes this from the slice inside it, so it is
    // always printed — unlike the length, which `formatSlice` only spells out
    // when it had to truncate.
    try writer.print(" (len {d}, capacity {d})", .{ len, cap });
    return true;
}

fn nameLooksLikeArrayList(name: []const u8) bool {
    // Both spellings, because the emitted name has changed across compiler
    // versions and will change again: `array_list.Aligned(...)` today,
    // `ArrayList(...)`/`ArrayListAligned(...)`/`ArrayListUnmanaged(...)` before.
    return std.mem.indexOf(u8, name, "array_list") != null or
        std.mem.indexOf(u8, name, "ArrayList") != null;
}

fn formatString(ctx: Context, writer: *std.Io.Writer, address: u64, len: u32) !void {
    var buf: [max_string_bytes]u8 = undefined;
    const n = @min(len, buf.len);
    ctx.readMemory(address, buf[0..n]) catch {
        try writer.print("<unreadable @0x{x}>", .{address});
        return;
    };
    try writer.writeByte('"');
    for (buf[0..n]) |byte| {
        switch (byte) {
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            0x20...0x21, 0x23...0x5b, 0x5d...0x7e => try writer.writeByte(byte),
            else => try writer.print("\\x{x:0>2}", .{byte}),
        }
    }
    try writer.writeByte('"');
}

/// Zig names error-set types `anyerror` or `error{A,B}`.
fn isErrorSet(name: []const u8) bool {
    return std.mem.eql(u8, name, "anyerror") or std.mem.startsWith(u8, name, "error{");
}

/// Print bytes up to a NUL as a quoted string. Used for pointers-to-bytes,
/// where no length is available.
fn formatCString(ctx: Context, writer: *std.Io.Writer, address: u64) !void {
    var buf: [max_string_bytes]u8 = undefined;
    var length: u32 = 0;
    while (length < buf.len) : (length += 1) {
        var byte: [1]u8 = undefined;
        ctx.readMemory(address + length, &byte) catch break;
        if (byte[0] == 0) break;
        buf[length] = byte[0];
    }
    try formatString(ctx, writer, address, length);
    if (length == buf.len) try writer.writeAll("...");
}

fn findMember(members: []const Types.Member, name: []const u8) ?Types.Member {
    for (members) |m| {
        if (std.mem.eql(u8, m.name, name)) return m;
    }
    return null;
}

fn childOfPointer(ctx: Context, pointer_type: u32) ?Types.Type {
    const ptr = ctx.types.resolve(pointer_type) orelse return null;
    return switch (ptr.kind) {
        .pointer => |p| ctx.types.resolve(p.child),
        else => null,
    };
}

fn isByte(ty: Types.Type) bool {
    return switch (ty.kind) {
        .integer => |i| i.size == 1,
        else => false,
    };
}

fn readUnsigned(bytes: []const u8) u64 {
    var value: u64 = 0;
    // Clamped: a 16-byte value (u128) made `i * 8` reach 64, which does not fit
    // the u6 shift amount and panicked. Callers that need the full width use
    // readUnsigned128.
    // Explicit usize: @min narrows its result type to the value range (u4 here),
    // and `n * 8` then overflows that narrow type for any n > 1.
    const n: usize = @min(bytes.len, 8);
    for (bytes[0..n], 0..) |byte, i| value |= @as(u64, byte) << @intCast(i * 8);
    return value;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "readUnsigned: little-endian at every width the debug info uses" {
    try testing.expectEqual(@as(u64, 0), readUnsigned(&.{0}));
    try testing.expectEqual(@as(u64, 0xff), readUnsigned(&.{0xff}));
    try testing.expectEqual(@as(u64, 0x1234), readUnsigned(&.{ 0x34, 0x12 }));
    try testing.expectEqual(@as(u64, 0xdead_beef), readUnsigned(&.{ 0xef, 0xbe, 0xad, 0xde }));
    try testing.expectEqual(
        @as(u64, 0xffff_ffff_ffff_ffff),
        readUnsigned(&.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }),
    );
    // Odd widths are real in Zig: u24, u40, u48, u56 all appear in packed data.
    try testing.expectEqual(@as(u64, 0xabcdef), readUnsigned(&.{ 0xef, 0xcd, 0xab }));
    try testing.expectEqual(@as(u64, 0x01_0203_0405), readUnsigned(&.{ 0x05, 0x04, 0x03, 0x02, 0x01 }));
}

test "readUnsigned: zero bytes is zero, not a crash" {
    // `u0` is a legitimate Zig type and its size in debug info is 0.
    try testing.expectEqual(@as(u64, 0), readUnsigned(&.{}));
}

test "readSigned: sign-extends from the value's own width" {
    // -1 at each width: the sign bit must be read from the value, not from u64.
    try testing.expectEqual(@as(i64, -1), readSigned(&.{0xff}));
    try testing.expectEqual(@as(i64, -1), readSigned(&.{ 0xff, 0xff }));
    try testing.expectEqual(@as(i64, -1), readSigned(&.{ 0xff, 0xff, 0xff, 0xff }));
    try testing.expectEqual(
        @as(i64, -1),
        readSigned(&.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }),
    );
    // Positive values must not be sign-extended.
    try testing.expectEqual(@as(i64, 127), readSigned(&.{0x7f}));
    try testing.expectEqual(@as(i64, 1), readSigned(&.{ 0x01, 0x00 }));
    // The extremes of each width, where an off-by-one in the shift shows up.
    try testing.expectEqual(@as(i64, -128), readSigned(&.{0x80}));
    try testing.expectEqual(@as(i64, -32768), readSigned(&.{ 0x00, 0x80 }));
    try testing.expectEqual(@as(i64, std.math.minInt(i32)), readSigned(&.{ 0, 0, 0, 0x80 }));
    try testing.expectEqual(
        @as(i64, std.math.minInt(i64)),
        readSigned(&.{ 0, 0, 0, 0, 0, 0, 0, 0x80 }),
    );
    try testing.expectEqual(
        @as(i64, std.math.maxInt(i64)),
        readSigned(&.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f }),
    );
    // i24: an odd width where the sign bit is nowhere near a byte boundary of
    // u64, so a hardcoded 32- or 64-bit mask gets it wrong.
    try testing.expectEqual(@as(i64, -1), readSigned(&.{ 0xff, 0xff, 0xff }));
    try testing.expectEqual(@as(i64, -8_388_608), readSigned(&.{ 0x00, 0x00, 0x80 }));
    try testing.expectEqual(@as(i64, 8_388_607), readSigned(&.{ 0xff, 0xff, 0x7f }));
}

test "readSigned: zero bytes is zero, not a crash" {
    // `i0` exists, and a width of 0 makes the sign-bit shift underflow.
    try testing.expectEqual(@as(i64, 0), readSigned(&.{}));
}

test "read128: u128 and i128 are ordinary Zig types and must not crash" {
    // 16-byte integers reach the formatter because the `.integer` branch uses a
    // [16]u8 buffer. Anything that narrows to u64 either panics on the shift or
    // silently truncates the high half.
    const all_ff = [_]u8{0xff} ** 16;
    try testing.expectEqual(@as(u128, std.math.maxInt(u128)), readUnsigned128(&all_ff));
    try testing.expectEqual(@as(i128, -1), readSigned128(&all_ff));

    var low_one = [_]u8{0} ** 16;
    low_one[0] = 1;
    try testing.expectEqual(@as(u128, 1), readUnsigned128(&low_one));
    try testing.expectEqual(@as(i128, 1), readSigned128(&low_one));

    // A value that does not fit in u64: the high half must survive.
    var high = [_]u8{0} ** 16;
    high[8] = 1; // bit 64
    try testing.expectEqual(@as(u128, 1) << 64, readUnsigned128(&high));

    var min_i128 = [_]u8{0} ** 16;
    min_i128[15] = 0x80;
    try testing.expectEqual(@as(i128, std.math.minInt(i128)), readSigned128(&min_i128));

    // Narrower widths through the same path, so callers need only one entry point.
    try testing.expectEqual(@as(u128, 0x1234), readUnsigned128(&.{ 0x34, 0x12 }));
    try testing.expectEqual(@as(i128, -1), readSigned128(&.{0xff}));
    try testing.expectEqual(@as(u128, 0), readUnsigned128(&.{}));
    try testing.expectEqual(@as(i128, 0), readSigned128(&.{}));
}

// ---------------------------------------------------------------------------
// format() against a fake debuggee
//
// The point of these: `format` is the project's differentiator, and until now
// only its leaf helpers were covered. A fake `Context.read` over a fixed byte
// array plus a `Types.forTesting` table exercises the real rendering paths with
// no process and no .pdb.
// ---------------------------------------------------------------------------

/// Stands in for the debuggee's address space. Reads outside the array fail the
/// same way an unmapped page does.
const FakeMemory = struct {
    base: u64,
    bytes: []const u8,

    fn read(ctx: *anyopaque, address: u64, buffer: []u8) anyerror!void {
        const self: *FakeMemory = @ptrCast(@alignCast(ctx));
        if (address < self.base) return error.Unmapped;
        const offset = address - self.base;
        if (offset > self.bytes.len or offset + buffer.len > self.bytes.len)
            return error.Unmapped;
        @memcpy(buffer, self.bytes[@intCast(offset)..][0..buffer.len]);
    }
};

// Primitive CodeView indices used below. Mode 6 (near64) makes an index a
// pointer to the low-byte type, which is how `*u8` and `*i32` are spelled.
const t_u8: u32 = 0x20;
const t_u16: u32 = 0x21;
const t_i32: u32 = 0x74;
const t_u64: u32 = 0x23;
const t_bool: u32 = 0x30;
const t_ptr_u8: u32 = 0x620;
const t_ptr_i32: u32 = 0x674;

// Custom indices, resolved from the test table.
const t_slice_u8: u32 = 0x1000;
const t_slice_i32: u32 = 0x1001;
const t_opt_i32: u32 = 0x1002;
const t_union_payload: u32 = 0x1003;
const t_tagged: u32 = 0x1004;
const t_tag_enum: u32 = 0x1005;
const t_err_union: u32 = 0x1006;
const t_err_set: u32 = 0x1007;
const t_node: u32 = 0x1008;
const t_ptr_node: u32 = 0x1009;
const t_array_i32: u32 = 0x100a;
const t_plain: u32 = 0x100b;
const t_array_list: u32 = 0x100c;
const t_not_a_list: u32 = 0x100d;
const t_list_extra_field: u32 = 0x100e;
const t_hash_map: u32 = 0x100f;
const t_managed_map: u32 = 0x1010;
const t_fat_wrapper: u32 = 0x1011;
// CodeView's own index for u32, spelled out because the map's key and value types
// are resolved from the *name* through `builtinTypeIndex` and the two must agree.
const t_u32: u32 = 0x75;

fn testTypes(gpa: std.mem.Allocator) !Types {
    return Types.fromEntries(gpa, &.{
        // Slices: CodeView flattens `[]T` to { ptr, len }.
        .{ t_slice_u8, .{ .name = "[]const u8", .kind = .{ .structure = .{ .size = 16, .members = &.{
            .{ .name = "ptr", .offset = 0, .type_index = t_ptr_u8 },
            .{ .name = "len", .offset = 8, .type_index = t_u64 },
        } } } } },
        .{ t_slice_i32, .{ .name = "[]const i32", .kind = .{ .structure = .{ .size = 16, .members = &.{
            .{ .name = "ptr", .offset = 0, .type_index = t_ptr_i32 },
            .{ .name = "len", .offset = 8, .type_index = t_u64 },
        } } } } },
        // Optional: `?T` becomes { payload, some }.
        .{ t_opt_i32, .{ .name = "?i32", .kind = .{ .structure = .{ .size = 8, .members = &.{
            .{ .name = "payload", .offset = 0, .type_index = t_i32 },
            .{ .name = "some", .offset = 4, .type_index = t_bool },
        } } } } },
        // Tagged union: { payload: union {...}, tag: E }.
        .{ t_union_payload, .{ .name = "anon_union", .kind = .{ .structure = .{
            .size = 4,
            .is_union = true,
            .members = &.{
                .{ .name = "int", .offset = 0, .type_index = t_i32 },
                .{ .name = "byte", .offset = 0, .type_index = t_u8 },
            },
        } } } },
        .{ t_tag_enum, .{ .name = "Tag", .kind = .{ .enumeration = .{ .underlying = t_u8, .members = &.{
            .{ .name = "int", .value = 0 },
            .{ .name = "byte", .value = 1 },
        } } } } },
        .{ t_tagged, .{ .name = "Shape", .kind = .{ .structure = .{ .size = 16, .members = &.{
            .{ .name = "payload", .offset = 0, .type_index = t_union_payload },
            .{ .name = "tag", .offset = 8, .type_index = t_tag_enum },
        } } } } },
        // Error union: `E!T` becomes { error, payload }.
        .{ t_err_set, .{ .name = "error{Bad}", .kind = .{ .enumeration = .{ .underlying = t_u16, .members = &.{
            .{ .name = "error.Bad", .value = 1 },
        } } } } },
        .{ t_err_union, .{ .name = "error{Bad}!i32", .kind = .{ .structure = .{ .size = 8, .members = &.{
            .{ .name = "error", .offset = 0, .type_index = t_err_set },
            .{ .name = "payload", .offset = 4, .type_index = t_i32 },
        } } } } },
        // Self-referential struct, to pin down the depth limit.
        .{ t_node, .{ .name = "Node", .kind = .{ .structure = .{ .size = 16, .members = &.{
            .{ .name = "value", .offset = 0, .type_index = t_i32 },
            .{ .name = "next", .offset = 8, .type_index = t_ptr_node },
        } } } } },
        .{ t_ptr_node, .{ .name = "*Node", .kind = .{ .pointer = .{ .child = t_node, .size = 8 } } } },
        .{ t_array_i32, .{ .name = "[3]i32", .kind = .{ .array = .{ .child = t_i32, .size = 12 } } } },
        // An ordinary struct: none of the Zig-shape heuristics must fire.
        .{ t_plain, .{ .name = "Point", .kind = .{ .structure = .{ .size = 8, .members = &.{
            .{ .name = "x", .offset = 0, .type_index = t_i32 },
            .{ .name = "y", .offset = 4, .type_index = t_i32 },
        } } } } },
        // The `std.ArrayList(i32)` shape, spelled the way Zig 0.16 emits it.
        .{ t_array_list, .{
            .name = "array_list.Aligned(i32,null)",
            .kind = .{ .structure = .{ .size = 24, .members = &.{
                .{ .name = "items", .offset = 0, .type_index = t_slice_i32 },
                .{ .name = "capacity", .offset = 16, .type_index = t_u64 },
            } } },
        } },
        // The same shape under a name that is not a list's. The recogniser must
        // NOT fire: two fields called `items` and `capacity` are somebody else's
        // struct as easily as they are a list.
        .{ t_not_a_list, .{
            .name = "Inventory",
            .kind = .{ .structure = .{ .size = 24, .members = &.{
                .{ .name = "items", .offset = 0, .type_index = t_slice_i32 },
                .{ .name = "capacity", .offset = 16, .type_index = t_u64 },
            } } },
        } },
        // The `std.AutoHashMapUnmanaged(u32,u32)` shape and name, exactly as Zig
        // 0.16 emits them — the key and value types are only in the name, which is
        // why `genericArgs` exists.
        .{ t_hash_map, .{
            .name = "hash_map.HashMapUnmanaged(u32,u32,hash_map.AutoContext(u32),80)",
            .kind = .{ .structure = .{ .size = 16, .members = &.{
                .{ .name = "metadata", .offset = 0, .type_index = t_ptr_u8 },
                .{ .name = "size", .offset = 8, .type_index = t_u32 },
                .{ .name = "available", .offset = 12, .type_index = t_u32 },
            } } },
        } },
        // The managed wrapper: `std.AutoHashMap(u32,u32)` is the unmanaged map plus
        // an allocator and a context.
        .{ t_managed_map, .{
            .name = "hash_map.HashMap(u32,u32,hash_map.AutoContext(u32),80)",
            .kind = .{ .structure = .{ .size = 32, .members = &.{
                .{ .name = "unmanaged", .offset = 0, .type_index = t_hash_map },
                .{ .name = "allocator", .offset = 16, .type_index = t_u64 },
                .{ .name = "ctx", .offset = 24, .type_index = t_u64 },
            } } },
        } },
        // Four fields, one of them called `unmanaged`. Not a wrapper: delegating
        // would hide the other three without saying so.
        .{ t_fat_wrapper, .{
            .name = "SomethingElse",
            .kind = .{ .structure = .{ .size = 40, .members = &.{
                .{ .name = "unmanaged", .offset = 0, .type_index = t_hash_map },
                .{ .name = "allocator", .offset = 16, .type_index = t_u64 },
                .{ .name = "ctx", .offset = 24, .type_index = t_u64 },
                .{ .name = "extra", .offset = 32, .type_index = t_u64 },
            } } },
        } },
        // A list's name over a third field. Also refused: the shape has to match
        // exactly, or the offsets being read are a guess.
        .{ t_list_extra_field, .{
            .name = "array_list.Aligned(i32,null)",
            .kind = .{ .structure = .{ .size = 32, .members = &.{
                .{ .name = "items", .offset = 0, .type_index = t_slice_i32 },
                .{ .name = "capacity", .offset = 16, .type_index = t_u64 },
                .{ .name = "allocator", .offset = 24, .type_index = t_u64 },
            } } },
        } },
    });
}

const fake_base: u64 = 0x1000_0000;

fn render(types: *const Types, memory: *FakeMemory, buffer: []u8, offset: u64, type_index: u32) ![]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    const ctx: Context = .{ .types = types, .read = FakeMemory.read, .read_ctx = memory };
    try format(ctx, &writer, fake_base + offset, type_index, 0);
    return writer.buffered();
}

test "format: a HashMap renders as key -> value pairs" {
    const gpa = std.testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);

    var bytes = [_]u8{0} ** 0x200;
    // The map struct at 0x00: metadata -> 0x80, size 2, available 1.
    std.mem.writeInt(u64, bytes[0x00..0x08], fake_base + 0x80, .little);
    std.mem.writeInt(u32, bytes[0x08..0x0c], 2, .little);
    std.mem.writeInt(u32, bytes[0x0c..0x10], 1, .little);
    // The header sits immediately BEFORE the metadata pointer: values, keys,
    // capacity. 24 bytes, so 0x80 - 24 = 0x68.
    std.mem.writeInt(u64, bytes[0x68..0x70], fake_base + 0x100, .little); // values
    std.mem.writeInt(u64, bytes[0x70..0x78], fake_base + 0xc0, .little); // keys
    std.mem.writeInt(u32, bytes[0x78..0x7c], 4, .little); // capacity
    // Metadata: four slots, used bit (0x80) set on slots 1 and 3.
    bytes[0x80] = 0x00;
    bytes[0x81] = 0x81;
    bytes[0x82] = 0x00;
    bytes[0x83] = 0x9f;
    // Keys and values, indexed by slot.
    std.mem.writeInt(u32, bytes[0xc4..0xc8], 7, .little); // keys[1]
    std.mem.writeInt(u32, bytes[0xcc..0xd0], 9, .little); // keys[3]
    std.mem.writeInt(u32, bytes[0x104..0x108], 700, .little); // values[1]
    std.mem.writeInt(u32, bytes[0x10c..0x110], 900, .little); // values[3]

    var memory: FakeMemory = .{ .base = fake_base, .bytes = &bytes };
    var out: [512]u8 = undefined;

    // In slot order, which is the truth about a hash table — not insertion order,
    // which the data structure does not record.
    try std.testing.expectEqualStrings(
        ".{ 7 -> 700, 9 -> 900 } (size 2)",
        try render(&types, &memory, &out, 0x00, t_hash_map),
    );

    // A null metadata pointer is an empty map, and the only safe answer: there is
    // no allocation, so there is no header to read at -24.
    @memset(bytes[0x00..0x10], 0);
    try std.testing.expectEqualStrings(
        ".{}",
        try render(&types, &memory, &out, 0x00, t_hash_map),
    );
}

test "format: a HashMap whose layout does not check out is left as a struct" {
    const gpa = std.testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);

    var bytes = [_]u8{0} ** 0x200;
    std.mem.writeInt(u64, bytes[0x00..0x08], fake_base + 0x80, .little);
    std.mem.writeInt(u32, bytes[0x08..0x0c], 2, .little);
    std.mem.writeInt(u64, bytes[0x68..0x70], fake_base + 0x100, .little);
    std.mem.writeInt(u64, bytes[0x70..0x78], fake_base + 0xc0, .little);
    std.mem.writeInt(u32, bytes[0x78..0x7c], 4, .little);

    var memory: FakeMemory = .{ .base = fake_base, .bytes = &bytes };
    var out: [512]u8 = undefined;

    // THE CHECK THAT MATTERS: the struct says two entries, the metadata bytes say
    // one. Those two numbers come from different places — the field, and a pointer
    // whose meaning the formatter assumed — so disagreeing means the layout
    // assumption is wrong, and a map printed from a wrong layout is a map with
    // keys the program never held.
    bytes[0x81] = 0x81;
    var rendered = try render(&types, &memory, &out, 0x00, t_hash_map);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "->") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, ".metadata") != null);

    // A capacity that is not a power of two: std grows by doubling, always.
    bytes[0x83] = 0x9f; // two used slots now, matching `size`
    std.mem.writeInt(u32, bytes[0x78..0x7c], 5, .little);
    rendered = try render(&types, &memory, &out, 0x00, t_hash_map);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "->") == null);

    // And a capacity smaller than the number of entries.
    std.mem.writeInt(u32, bytes[0x78..0x7c], 1, .little);
    rendered = try render(&types, &memory, &out, 0x00, t_hash_map);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "->") == null);
}

test "format: a managed container is rendered through its unmanaged field" {
    const gpa = std.testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);

    var bytes = [_]u8{0} ** 0x200;
    // The wrapper at 0x00: `unmanaged` at offset 0, then an allocator's two words.
    // The inner map is the same one the test above builds, so only the wrapping is
    // under test here.
    std.mem.writeInt(u64, bytes[0x00..0x08], fake_base + 0x80, .little);
    std.mem.writeInt(u32, bytes[0x08..0x0c], 1, .little);
    std.mem.writeInt(u64, bytes[0x68..0x70], fake_base + 0x100, .little); // values
    std.mem.writeInt(u64, bytes[0x70..0x78], fake_base + 0xc0, .little); // keys
    std.mem.writeInt(u32, bytes[0x78..0x7c], 2, .little); // capacity
    bytes[0x81] = 0x81; // slot 1 used
    std.mem.writeInt(u32, bytes[0xc4..0xc8], 3, .little);
    std.mem.writeInt(u32, bytes[0x104..0x108], 300, .little);

    var memory: FakeMemory = .{ .base = fake_base, .bytes = &bytes };
    var out: [512]u8 = undefined;

    // The map, not the wrapper: the allocator and the context are bookkeeping, and
    // an `Allocator` is a vtable pointer that says nothing about the data.
    try std.testing.expectEqualStrings(
        ".{ 3 -> 300 } (size 1)",
        try render(&types, &memory, &out, 0x00, t_managed_map),
    );

    // A struct with more fields than a wrapper has is not a wrapper, even with a
    // field of that name: the delegation would be hiding the other fields.
    const rendered = try render(&types, &memory, &out, 0x00, t_fat_wrapper);
    try std.testing.expect(std.mem.indexOf(u8, rendered, ".unmanaged") != null);
}

test "genericArgs: the arguments of a generic's name, parens and all" {
    var buf: [2][]const u8 = undefined;

    // The real thing: the third argument is itself a generic, so a plain split on
    // commas would produce `hash_map.AutoContext(u32` as an argument.
    const args = genericArgs(
        "hash_map.HashMapUnmanaged(u32,u32,hash_map.AutoContext(u32),80)",
        &buf,
    ).?;
    try std.testing.expectEqualStrings("u32", args[0]);
    try std.testing.expectEqualStrings("u32", args[1]);

    // A key type with commas *and* parens in it.
    const nested = genericArgs("Map(Pair(u8,u8),i32,Ctx,80)", &buf).?;
    try std.testing.expectEqualStrings("Pair(u8,u8)", nested[0]);
    try std.testing.expectEqualStrings("i32", nested[1]);

    // Slices, which is what a StringHashMap's key is.
    const slice_key = genericArgs("hash_map.HashMapUnmanaged([]const u8,u32,C,80)", &buf).?;
    try std.testing.expectEqualStrings("[]const u8", slice_key[0]);

    // Hostile: no parens, no closing paren, unbalanced, and too few arguments.
    // Every one of these has to be null rather than a guess — a wrong key type
    // renders the right bytes as the wrong values.
    try std.testing.expect(genericArgs("NotGeneric", &buf) == null);
    try std.testing.expect(genericArgs("Map(u32,u32", &buf) == null);
    try std.testing.expect(genericArgs("Map(u32))", &buf) == null);
    try std.testing.expect(genericArgs("Map(u32)", &buf) == null);
    try std.testing.expect(genericArgs("Map()", &buf) == null);
}

test "format: an ArrayList renders as a list, not as its implementation" {
    const gpa = std.testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);

    var bytes = [_]u8{0} ** 0x100;
    // items = { ptr = 0x50, len = 3 }, capacity = 8.
    std.mem.writeInt(u64, bytes[0x00..0x08], fake_base + 0x50, .little);
    std.mem.writeInt(u64, bytes[0x08..0x10], 3, .little);
    std.mem.writeInt(u64, bytes[0x10..0x18], 8, .little);
    std.mem.writeInt(i32, bytes[0x50..0x54], 10, .little);
    std.mem.writeInt(i32, bytes[0x54..0x58], 20, .little);
    std.mem.writeInt(i32, bytes[0x58..0x5c], 30, .little);

    var memory: FakeMemory = .{ .base = fake_base, .bytes = &bytes };
    var out: [512]u8 = undefined;

    // The list, and the one thing a list has that a slice does not.
    try std.testing.expectEqualStrings(
        ".{ 10, 20, 30 } (len 3, capacity 8)",
        try render(&types, &memory, &out, 0x00, t_array_list),
    );

    // The same bytes under a name that is not a list's: the structural rendering,
    // because a two-field struct is not evidence of anything.
    try std.testing.expectEqualStrings(
        ".{ .items = .{ 10, 20, 30 }, .capacity = 8 }",
        try render(&types, &memory, &out, 0x00, t_not_a_list),
    );

    // A list's name over an extra field: also structural. The recogniser reads
    // fields by offset, so a shape it does not fully recognise is one whose
    // offsets it is guessing at.
    try std.testing.expectEqualStrings(
        ".{ .items = .{ 10, 20, 30 }, .capacity = 8, .allocator = 0 }",
        try render(&types, &memory, &out, 0x00, t_list_extra_field),
    );
}

test "format: a list whose length exceeds its capacity is not rendered as a list" {
    const gpa = std.testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);

    var bytes = [_]u8{0} ** 0x100;
    std.mem.writeInt(u64, bytes[0x00..0x08], fake_base + 0x50, .little);
    // The hostile part: len 9 with capacity 8 cannot have come from a live
    // ArrayList. It is an uninitialised variable, or the wrong struct — and
    // printing nine elements would be nine invented numbers with a plausible
    // shape around them.
    std.mem.writeInt(u64, bytes[0x08..0x10], 9, .little);
    std.mem.writeInt(u64, bytes[0x10..0x18], 8, .little);

    var memory: FakeMemory = .{ .base = fake_base, .bytes = &bytes };
    var out: [512]u8 = undefined;

    // Falls through to the struct, where the numbers are visibly the raw fields
    // and nobody is claiming they are a list.
    const rendered = try render(&types, &memory, &out, 0x00, t_array_list);
    try std.testing.expect(std.mem.indexOf(u8, rendered, ".items") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "(len 9") == null);
}

test "format: slices render as Zig spells them" {
    const gpa = std.testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);

    var bytes = [_]u8{0} ** 0x100;
    // A []const u8 at 0x00 pointing at "hello" stored at 0x40.
    std.mem.writeInt(u64, bytes[0x00..0x08], fake_base + 0x40, .little);
    std.mem.writeInt(u64, bytes[0x08..0x10], 5, .little);
    @memcpy(bytes[0x40..0x45], "hello");
    // A []const i32 at 0x10 pointing at {10, 20, 30} stored at 0x50.
    std.mem.writeInt(u64, bytes[0x10..0x18], fake_base + 0x50, .little);
    std.mem.writeInt(u64, bytes[0x18..0x20], 3, .little);
    std.mem.writeInt(i32, bytes[0x50..0x54], 10, .little);
    std.mem.writeInt(i32, bytes[0x54..0x58], 20, .little);
    std.mem.writeInt(i32, bytes[0x58..0x5c], 30, .little);

    var memory: FakeMemory = .{ .base = fake_base, .bytes = &bytes };
    var out: [512]u8 = undefined;

    // A byte slice is text, not a struct of two numbers.
    try std.testing.expectEqualStrings(
        "\"hello\"",
        try render(&types, &memory, &out, 0x00, t_slice_u8),
    );
    // A non-byte slice is a Zig array literal.
    try std.testing.expectEqualStrings(
        ".{ 10, 20, 30 }",
        try render(&types, &memory, &out, 0x10, t_slice_i32),
    );
}

test "format: a slice with an impossible length is reported, not dumped" {
    const gpa = std.testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);

    var bytes = [_]u8{0} ** 0x40;
    std.mem.writeInt(u64, bytes[0x00..0x08], fake_base + 0x20, .little);
    // Stack garbage in the len slot: the variable is not live yet. Printing
    // this many bytes would be worse than useless.
    std.mem.writeInt(u64, bytes[0x08..0x10], 0xffff_ffff_ffff, .little);

    var memory: FakeMemory = .{ .base = fake_base, .bytes = &bytes };
    var out: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "<not initialised yet>",
        try render(&types, &memory, &out, 0x00, t_slice_u8),
    );
}

test "format: a null slice pointer keeps the length visible" {
    const gpa = std.testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);

    var bytes = [_]u8{0} ** 0x20;
    std.mem.writeInt(u64, bytes[0x00..0x08], 0, .little);
    std.mem.writeInt(u64, bytes[0x08..0x10], 7, .little);

    var memory: FakeMemory = .{ .base = fake_base, .bytes = &bytes };
    var out: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "[]const u8{ null, len = 7 }",
        try render(&types, &memory, &out, 0x00, t_slice_u8),
    );
}

test "format: an empty slice is not mistaken for uninitialised" {
    const gpa = std.testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);

    var bytes = [_]u8{0} ** 0x20;
    // A real empty string: non-null pointer, zero length.
    std.mem.writeInt(u64, bytes[0x00..0x08], fake_base + 0x10, .little);
    std.mem.writeInt(u64, bytes[0x08..0x10], 0, .little);

    var memory: FakeMemory = .{ .base = fake_base, .bytes = &bytes };
    var out: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "\"\"",
        try render(&types, &memory, &out, 0x00, t_slice_u8),
    );
}

test "format: optionals show the payload or null, never the flag" {
    const gpa = std.testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);

    var bytes = [_]u8{0} ** 0x20;
    std.mem.writeInt(i32, bytes[0x00..0x04], 42, .little);
    bytes[0x04] = 1; // some = true
    std.mem.writeInt(i32, bytes[0x08..0x0c], 99, .little);
    bytes[0x0c] = 0; // some = false, payload is stale

    var memory: FakeMemory = .{ .base = fake_base, .bytes = &bytes };
    var out: [512]u8 = undefined;
    try std.testing.expectEqualStrings("42", try render(&types, &memory, &out, 0x00, t_opt_i32));
    // The stale 99 must not leak out.
    try std.testing.expectEqualStrings("null", try render(&types, &memory, &out, 0x08, t_opt_i32));
}

test "format: a tagged union shows only the active variant" {
    const gpa = std.testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);

    var bytes = [_]u8{0} ** 0x40;
    // tag = 0 -> the i32 variant.
    std.mem.writeInt(i32, bytes[0x00..0x04], 7, .little);
    bytes[0x08] = 0;
    // tag = 1 -> the u8 variant, reading the same storage.
    std.mem.writeInt(i32, bytes[0x10..0x14], 200, .little);
    bytes[0x18] = 1;

    var memory: FakeMemory = .{ .base = fake_base, .bytes = &bytes };
    var out: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        ".{ .int = 7 }",
        try render(&types, &memory, &out, 0x00, t_tagged),
    );
    try std.testing.expectEqualStrings(
        ".{ .byte = 200 }",
        try render(&types, &memory, &out, 0x10, t_tagged),
    );
}

test "format: an out-of-range union tag is reported, not indexed" {
    const gpa = std.testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);

    var bytes = [_]u8{0} ** 0x20;
    std.mem.writeInt(i32, bytes[0x00..0x04], 7, .little);
    bytes[0x08] = 9; // only two variants exist

    var memory: FakeMemory = .{ .base = fake_base, .bytes = &bytes };
    var out: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "<invalid tag 9>",
        try render(&types, &memory, &out, 0x00, t_tagged),
    );
}

test "format: error unions pick the error over the payload" {
    const gpa = std.testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);

    var bytes = [_]u8{0} ** 0x20;
    // A set error: the payload slot is meaningless and must not be shown.
    std.mem.writeInt(u16, bytes[0x00..0x02], 1, .little);
    std.mem.writeInt(i32, bytes[0x04..0x08], 12345, .little);
    // No error: the payload is the real value.
    std.mem.writeInt(u16, bytes[0x08..0x0a], 0, .little);
    std.mem.writeInt(i32, bytes[0x0c..0x10], 777, .little);

    var memory: FakeMemory = .{ .base = fake_base, .bytes = &bytes };
    var out: [512]u8 = undefined;
    // Not "error.error.Bad": Zig already spells the enumerator with the prefix.
    try std.testing.expectEqualStrings(
        "error.Bad",
        try render(&types, &memory, &out, 0x00, t_err_union),
    );
    try std.testing.expectEqualStrings(
        "777",
        try render(&types, &memory, &out, 0x08, t_err_union),
    );
}

test "format: an ordinary struct uses Zig literal syntax" {
    const gpa = std.testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);

    var bytes = [_]u8{0} ** 0x20;
    std.mem.writeInt(i32, bytes[0x00..0x04], 3, .little);
    std.mem.writeInt(i32, bytes[0x04..0x08], -4, .little);

    var memory: FakeMemory = .{ .base = fake_base, .bytes = &bytes };
    var out: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        ".{ .x = 3, .y = -4 }",
        try render(&types, &memory, &out, 0x00, t_plain),
    );
}

test "format: arrays of bytes are text, arrays of others are lists" {
    const gpa = std.testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);

    var bytes = [_]u8{0} ** 0x20;
    std.mem.writeInt(i32, bytes[0x00..0x04], 1, .little);
    std.mem.writeInt(i32, bytes[0x04..0x08], 2, .little);
    std.mem.writeInt(i32, bytes[0x08..0x0c], 3, .little);

    var memory: FakeMemory = .{ .base = fake_base, .bytes = &bytes };
    var out: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        ".{ 1, 2, 3 }",
        try render(&types, &memory, &out, 0x00, t_array_i32),
    );
}

test "format: a self-referential type terminates at the depth limit" {
    const gpa = std.testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);

    // A cycle: node A -> node B -> node A. Without a depth limit this recurses
    // until the stack dies.
    var bytes = [_]u8{0} ** 0x40;
    std.mem.writeInt(i32, bytes[0x00..0x04], 1, .little);
    std.mem.writeInt(u64, bytes[0x08..0x10], fake_base + 0x10, .little);
    std.mem.writeInt(i32, bytes[0x10..0x14], 2, .little);
    std.mem.writeInt(u64, bytes[0x18..0x20], fake_base + 0x00, .little);

    var memory: FakeMemory = .{ .base = fake_base, .bytes = &bytes };
    var out: [1024]u8 = undefined;
    const text = try render(&types, &memory, &out, 0x00, t_node);
    // The exact shape is not the contract; terminating is.
    try std.testing.expect(std.mem.startsWith(u8, text, ".{ .value = 1,"));
    try std.testing.expect(text.len < out.len);
}

test "format: a null pointer says null, a live one shows its target" {
    const gpa = std.testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);

    var bytes = [_]u8{0} ** 0x40;
    std.mem.writeInt(u64, bytes[0x00..0x08], 0, .little); // null
    std.mem.writeInt(u64, bytes[0x08..0x10], fake_base + 0x20, .little);
    std.mem.writeInt(i32, bytes[0x20..0x24], 5, .little);
    std.mem.writeInt(u64, bytes[0x28..0x30], 0, .little);

    var memory: FakeMemory = .{ .base = fake_base, .bytes = &bytes };
    var out: [512]u8 = undefined;
    try std.testing.expectEqualStrings("null", try render(&types, &memory, &out, 0x00, t_ptr_node));
    const text = try render(&types, &memory, &out, 0x08, t_ptr_node);
    try std.testing.expect(std.mem.indexOf(u8, text, "-> .{ .value = 5") != null);
}

test "format: unreadable memory is reported at the offending address" {
    const gpa = std.testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);

    var bytes = [_]u8{0} ** 0x20;
    // A slice pointing outside the mapped range: a dangling or wild pointer.
    std.mem.writeInt(u64, bytes[0x00..0x08], 0xdead_0000, .little);
    std.mem.writeInt(u64, bytes[0x08..0x10], 4, .little);

    var memory: FakeMemory = .{ .base = fake_base, .bytes = &bytes };
    var out: [512]u8 = undefined;
    const text = try render(&types, &memory, &out, 0x00, t_slice_u8);
    try std.testing.expectEqualStrings("<unreadable @0xdead0000>", text);
}

test "format: string escaping and truncation" {
    const gpa = std.testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);

    var bytes = [_]u8{0} ** 0x100;
    std.mem.writeInt(u64, bytes[0x00..0x08], fake_base + 0x40, .little);
    const payload = "a\nb\t\"c\\d\x01";
    std.mem.writeInt(u64, bytes[0x08..0x10], payload.len, .little);
    @memcpy(bytes[0x40 .. 0x40 + payload.len], payload);

    var memory: FakeMemory = .{ .base = fake_base, .bytes = &bytes };
    var out: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "\"a\\nb\\t\\\"c\\\\d\\x01\"",
        try render(&types, &memory, &out, 0x00, t_slice_u8),
    );

    // Longer than max_string_bytes: truncated, and the real length reported.
    const long_len = max_string_bytes + 10;
    std.mem.writeInt(u64, bytes[0x08..0x10], long_len, .little);
    @memset(bytes[0x40 .. 0x40 + long_len], 'x');
    const text = try render(&types, &memory, &out, 0x00, t_slice_u8);
    try std.testing.expect(std.mem.endsWith(u8, text, "...(74 bytes)"));
}

test "format: an unknown type index is named, not silently dropped" {
    const gpa = std.testing.allocator;
    var types = try testTypes(gpa);
    defer types.deinit(gpa);

    var bytes = [_]u8{0} ** 0x10;
    var memory: FakeMemory = .{ .base = fake_base, .bytes = &bytes };
    var out: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "<unknown type 0x9999>",
        try render(&types, &memory, &out, 0x00, 0x9999),
    );
}

test "isErrorSet: recognises how Zig names error-set types" {
    try testing.expect(isErrorSet("anyerror"));
    try testing.expect(isErrorSet("error{OutOfMemory}"));
    try testing.expect(isErrorSet("error{}"));
    // Must not fire on ordinary types whose names merely contain "error".
    try testing.expect(!isErrorSet("ErrorKind"));
    try testing.expect(!isErrorSet("my.errors.Code"));
    try testing.expect(!isErrorSet("anyerror!void")); // an error union, not a set
    try testing.expect(!isErrorSet(""));
    try testing.expect(!isErrorSet("u8"));
}

fn readSigned(bytes: []const u8) i64 {
    // `bits` was a u6, which cannot represent 64: every 8-byte value — every
    // `i64` and `isize` in the debuggee — panicked here on the @intCast, and the
    // `bits == 64` early return below was unreachable dead code.
    // Explicit usize: @min narrows its result type to the value range (u4 here),
    // and `n * 8` then overflows that narrow type for any n > 1.
    const n: usize = @min(bytes.len, 8);
    if (n == 0) return 0; // `i0` has no bits to sign-extend from
    const raw = readUnsigned(bytes[0..n]);
    const bits: u7 = @intCast(n * 8);
    if (bits >= 64) return @bitCast(raw);
    // Sign-extend from the value's own width.
    const sign_bit = @as(u64, 1) << @intCast(bits - 1);
    if (raw & sign_bit != 0) {
        const extended = raw | ~((@as(u64, 1) << @intCast(bits)) - 1);
        return @bitCast(extended);
    }
    return @intCast(raw);
}

// 128-bit variants. `u128`/`i128` are ordinary Zig types, and the `.integer`
// branch reads into a 16-byte buffer, so they do reach the formatter. Narrowing
// them to u64 either panicked on the shift or silently dropped the high half.

/// Public because the expression evaluator reads the same integers through the
/// same widths; two implementations of sign extension would drift.
pub fn readUnsigned128(bytes: []const u8) u128 {
    var value: u128 = 0;
    const n: usize = @min(bytes.len, 16);
    for (bytes[0..n], 0..) |byte, i| value |= @as(u128, byte) << @intCast(i * 8);
    return value;
}

pub fn readSigned128(bytes: []const u8) i128 {
    const n: usize = @min(bytes.len, 16);
    if (n == 0) return 0;
    const raw = readUnsigned128(bytes[0..n]);
    const bits: u8 = @intCast(n * 8);
    if (bits >= 128) return @bitCast(raw);
    const sign_bit = @as(u128, 1) << @intCast(bits - 1);
    if (raw & sign_bit != 0) {
        const extended = raw | ~((@as(u128, 1) << @intCast(bits)) - 1);
        return @bitCast(extended);
    }
    return @intCast(raw);
}
