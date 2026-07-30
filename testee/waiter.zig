//! Debuggee for Phase 7: a program that is *already running* when the debugger
//! arrives.
//!
//! Everything about attach depends on the process outliving the debug session, so
//! this program has to do three things:
//!
//!   1. Announce a pid the harness can attach to, and flush immediately.
//!   2. Stay alive long enough to be attached to, without spinning a core.
//!   3. Exit **on its own** afterwards, printing a line that only appears if it
//!      survived the detach. That last line is the whole assertion: a debugger
//!      that kills what it attached to is the failure this exists to catch.
//!
//! Bounded rather than infinite. An integration case that leaves a process behind
//! on failure is a case that poisons the next run.

const std = @import("std");

const builtin = @import("builtin");
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;

/// What the debugger breaks on. Called every tick, with locals worth inspecting.
fn tick(counter: u32) u32 {
    const doubled = counter * 2;
    const label: u8 = if (counter == 0) 'a' else 'b';
    return doubled + label;
}

pub fn main(init: std.process.Init) void {
    // stderr, like the other debuggees: in CLI mode the debugger shares that
    // stream, and the harness reads it.
    std.debug.print("waiter: pid {d} ready\n", .{currentProcessId()});

    var total: u32 = 0;
    var counter: u32 = 0;
    // Twelve seconds at most. Long enough for a debug session to attach, break,
    // inspect and detach; short enough that a failure cleans up after itself.
    while (counter < 120) : (counter += 1) {
        total += tick(counter);
        sleepMilliseconds(init.io, 100);
    }
    // Only reachable if the debugger left the process alive.
    std.debug.print("waiter: finished on its own, total {d}\n", .{total});
}

// Everything below is defined *after* main on purpose. The integration
// expectations pin the line numbers of `tick` and of the loop in `main`, so a
// helper added above them silently breaks four cases in the Windows suite —
// which is exactly what happened the first time these two were written inline.

/// Own pid, on either OS. Attach is the one feature whose test needs the
/// debuggee to say who it is, and there is no portable spelling of that.
fn currentProcessId() u32 {
    return switch (builtin.os.tag) {
        .windows => GetCurrentProcessId(),
        else => @intCast(std.os.linux.getpid()),
    };
}

/// Not spinning a core, on either OS. This used to be Win32's `Sleep`, which has
/// no Linux twin; sleeping now lives on `Io`, and the waiting is not what this
/// debuggee is testing.
fn sleepMilliseconds(io: std.Io, milliseconds: u64) void {
    const duration: std.Io.Clock.Duration = .{
        .raw = .{ .nanoseconds = milliseconds * std.time.ns_per_ms },
        // `awake` is the monotonic clock here; there is no `.monotonic`.
        .clock = .awake,
    };
    duration.sleep(io) catch {};
}
