//! Debuggee: the program our debugger will debug.
//! Simple and predictable on purpose, but covering the Zig types whose
//! rendering we care about.

const std = @import("std");

fn add(a: i32, b: i32) i32 {
    const result = a + b; // <- good spot for a breakpoint
    return result;
}

const Point = struct {
    x: i32,
    y: i32,
};

const Shape = union(enum) {
    circle: f64,
    rect: Point,
};

const Color = enum { red, green, blue };

const Flags = packed struct(u8) {
    visible: bool,
    dirty: bool,
    _pad: u6 = 0,
};

const MyError = error{ OutOfMemory, InvalidInput };

const Nested = struct {
    point: Point,
    color: Color,
    label: []const u8,
};

/// A wide sample of Zig types, taken as parameters so none get folded away.
/// This is the function used to review how idiomatic the debugger's output is.
fn inspectTypes(
    color: Color,
    flags: Flags,
    err: MyError,
    err_union: MyError!u32,
    nested: Nested,
    array: [4]i32,
    matrix: [2][2]u8,
    sentinel: [:0]const u8,
    many: [*]const u8,
    maybe_ptr: ?*const Point,
    small: u3,
    negative: i16,
    list: *std.ArrayList(u32),
    // Integer widths chosen to break the value reader rather than to be
    // realistic. An 8-byte signed value used to crash the debugger outright,
    // and 16-byte ones are read through a separate 128-bit path.
    big_negative: i64,
    big_unsigned: u64,
    huge: u128,
    huge_negative: i128,
    odd_width: i24,
) void {
    const tuple = .{ @as(i32, 7), true };
    const empty_slice: []const u8 = "";
    // <- breakpoint here
    // Everything is consumed so the compiler must keep it on the stack.
    std.debug.print("[testee] types: {any} {d} {s} {any} {d} {s} {d} {d} {any} {d} {d} {d} {d} {d}\n", .{
        color,          small,          sentinel,     flags,
        @intFromError(err),             nested.label, array[0],
        matrix[1][1],   err_union catch 0,            many[0],
        maybe_ptr.?.x,  negative,       list.items.len,
        tuple[0],
    });
    std.debug.print("[testee] widths: {d} {d} {d} {d} {d}\n", .{
        big_negative, big_unsigned, huge, huge_negative, odd_width,
    });
    _ = empty_slice;
}

/// Optionals and unions are passed in as parameters: parameters always get
/// real storage, while a comptime-known local const may be folded away and
/// never appear in the debug info at all.
fn inspectMe(count: usize, maybe: ?Point, nothing: ?u32, shape: Shape) !void {
    // Derived from `count` on purpose: a comptime-known constant gets folded
    // away and never reaches the stack, so there'd be nothing to inspect.
    const message: []const u8 = "hello from the debuggee";
    const numbers = [_]i32{ 10, 20, 30, 40 };
    const slice: []const i32 = numbers[1..3];
    const origin = Point{ .x = @intCast(count), .y = -7 };
    const ratio: f64 = @as(f64, @floatFromInt(count)) / 8.0;
    const flag = count > 1;
    const pointer: *const Point = &origin;

    // Everything is genuinely used below: a value that is only discarded with
    // `_ = x` may never be emitted into the debug info at all.
    const shape_area: f64 = switch (shape) {
        .circle => |r| 3.14 * r * r,
        .rect => |p| @floatFromInt(p.x * p.y),
    };
    const maybe_x: i32 = if (maybe) |m| m.x else -1;
    const nothing_or: u32 = nothing orelse 0;

    // <- breakpoint here: every local above is live
    std.debug.print("[testee] {s} ({d} items, ratio {d}, flag {}, area {d}, x {d}, n {d}, ptr {d})\n", .{
        message, slice.len, ratio, flag, shape_area, maybe_x, nothing_or, pointer.y,
    });
}

var origin_for_ptr = Point{ .x = 100, .y = 200 };

pub fn main(init: std.process.Init) !void {
    // Print our own addresses as offsets from the module base (RVAs). Absolute
    // addresses change every run because of ASLR, but RVAs don't, so these can
    // be fed to the debugger as `break base+0x...` on a later run.
    const base = imageBase(); // defined at the bottom: see the note there
    std.debug.print("[testee] main RVA = 0x{x}, add RVA = 0x{x}\n", .{
        @intFromPtr(&main) - base,
        @intFromPtr(&add) - base,
    });

    // Derived from argv so nothing can be constant-folded away.
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const count = args.len + 2;
    try inspectMe(
        count,
        .{ .x = @intCast(count), .y = -7 },
        null,
        .{ .circle = 2.5 },
    );

    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(init.gpa);
    try list.append(init.gpa, 11);
    try list.append(init.gpa, 22);

    inspectTypes(
        .green,
        .{ .visible = true, .dirty = false },
        error.InvalidInput,
        if (count > 1) 42 else error.OutOfMemory,
        .{ .point = .{ .x = 1, .y = 2 }, .color = .blue, .label = "nested label" },
        .{ 5, 6, 7, 8 },
        .{ .{ 1, 2 }, .{ 3, 4 } },
        "sentinel string",
        "many pointer",
        &origin_for_ptr,
        @intCast(count & 0x7),
        -1234,
        &list,
        // Extremes, not typical values: these are where sign extension and
        // width handling break.
        std.math.minInt(i64),
        std.math.maxInt(u64),
        std.math.maxInt(u128),
        std.math.minInt(i128),
        std.math.minInt(i24),
    );

    var i: i32 = 0;
    while (i < 5) : (i += 1) {
        const r = add(i, 10);
        std.debug.print("iteration {d}: add = {d}\n", .{ i, r });
    }

    // Deliberately last, and defined at the bottom of the file: everything
    // above keeps its line numbers, which the integration expectations pin.
    emitDebugString();
    try inspectContainers(init.gpa);
}

extern "kernel32" fn OutputDebugStringA(lpOutputString: [*:0]const u8) callconv(.winapi) void;

/// Reaches the debugger through the debug event stream, not through stdout.
/// It used to be dropped on the floor; this keeps that path exercised.
///
/// Windows only, and not by omission: Linux has no equivalent channel. A program
/// there talks to its debugger through its own output like everything else, so
/// there is no second path for the Linux suite to exercise — and inventing one
/// (a write to stderr, say) would be testing the plumbing of this file rather
/// than the debugger.
fn emitDebugString() void {
    if (@import("builtin").os.tag != .windows) return;
    OutputDebugStringA("[testee] via OutputDebugString\n");
}

/// Where this image is loaded, on either OS.
///
/// Defined here at the bottom, like `emitDebugString`, because the integration
/// expectations pin the line numbers of everything above — a helper added higher
/// up would move `main` and `add` and break every one of them.
///
/// Two different questions with two different answers:
///
///   - Windows keeps it in the PEB, which is where this used to read it from,
///     unconditionally. That call segfaults on Linux at address 0x60, and it took
///     the debuggee down before it printed anything.
///   - On ELF, `__ehdr_start` is defined by the linker at the ELF header, which
///     *is* the load address. No syscall, no /proc, and it is correct for a
///     position-independent executable too.
fn imageBase() usize {
    if (@import("builtin").os.tag == .windows)
        return @intFromPtr(std.os.windows.peb().ImageBaseAddress);
    return @intFromPtr(&__ehdr_start);
}

extern const __ehdr_start: u8;

/// Containers for the type formatters, and **deliberately the last function in
/// the file**: every line number above this point is pinned by an integration
/// expectation, so new debuggee code goes at the bottom where it shifts nothing.
///
/// A map with two entries and a map with none. The empty one matters as much as
/// the full one: its `metadata` pointer is null, and a formatter that reads a
/// header through it would be reading address `-24`.
fn inspectContainers(gpa: std.mem.Allocator) !void {
    var map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer map.deinit(gpa);
    try map.put(gpa, 7, 700);
    try map.put(gpa, 9, 900);

    // A map that was never populated: its `metadata` is null, so there is no
    // header and no arrays. A formatter that read one anyway would be reading
    // address -24.
    //
    // `var` and its address taken, not `const`: a comptime-known `const .empty`
    // gets folded away and never appears in the debug info at all — measured, and
    // the first attempt at this case resolved the name to an unrelated global in
    // std, which looked like a value and was not one.
    var blank: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    std.mem.doNotOptimizeAway(&blank);

    // The *managed* spelling, which is what most code writes and which wraps the
    // unmanaged one in a field: `{ unmanaged, allocator, ctx }`. It matched none of
    // the recognisers until they learned to delegate through it.
    var managed = std.AutoHashMap(u32, u32).init(gpa);
    defer managed.deinit();
    try managed.put(3, 300);

    // <- breakpoint here: all three maps are live.
    //
    // A line whose source text does NOT contain the `[testee]` marker, on purpose:
    // the integration harness treats everything from that marker to the end of a
    // line as program output and cuts it, so a breakpoint on the `print` below
    // produces an expectation nobody can write.
    const total = map.count() + blank.count();
    std.debug.print("[testee] containers: {d} entries across two maps\n", .{total});
}
