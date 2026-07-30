//! Debuggee for the post-mortem half of Phase 7: a program that dies.
//!
//! The crash has to be a real access violation rather than a Zig panic, and it has
//! to happen with locals worth looking at in the frame — the whole point of a dump
//! is answering "what was it doing" after the fact, and a stack with nothing on it
//! proves nothing.
//!
//! Written through a volatile pointer so no optimizer decides the store is
//! unreachable and deletes the crash.

const std = @import("std");

const Record = struct {
    id: i32,
    scale: f64,
};

/// Where it dies. `record` and `offset` are what a post-mortem session reads out
/// of the dump, so their values are the assertion.
fn corrupt(record: Record, offset: usize) void {
    const bad: *volatile i32 = @ptrFromInt(offset);
    // Null plus a little: an access violation, not a Zig safety panic. A panic
    // would print a trace and exit cleanly, which is a different scenario.
    bad.* = record.id;
}

fn prepare(id: i32) Record {
    return .{ .id = id, .scale = @as(f64, @floatFromInt(id)) / 4.0 };
}

pub fn main() void {
    const record = prepare(41);
    std.debug.print("crasher: about to write to nothing\n", .{});
    corrupt(record, 8);
    std.debug.print("crasher: unreachable\n", .{});
}
