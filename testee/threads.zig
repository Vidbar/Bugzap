//! Debuggee with a real second thread.
//!
//! Its whole purpose is to make "did the other threads keep running?" a
//! question with a *deterministic* answer. A worker spins bumping a counter as
//! fast as it can; `observe` reads that counter on two consecutive source
//! lines. Step between the two reads and the difference is either:
//!
//!   - exactly 0, meaning the debugger froze the world while it stepped, or
//!   - some large number, meaning the worker ran free during the step.
//!
//! No sleeping, no timing window to tune: on any machine the worker performs
//! millions of increments in the time one single-step takes, so a zero delta
//! cannot happen by luck.
//!
//! Atomic *builtins*, not `std.atomic.Value`: its `load` is a real function
//! call in a Debug build, and a `step` would then dive into std instead of
//! moving one line. Everything here must compile to straight-line code.

const std = @import("std");

var counter: u64 = 0;
var stop_flag: bool = false;

/// The loop body is on a single source line on purpose: wherever the worker
/// happens to be frozen, the debugger reports the same line, which is what
/// makes the `threads` listing comparable.
fn worker() void {
    while (!@atomicLoad(bool, &stop_flag, .monotonic)) { _ = @atomicRmw(u64, &counter, .Add, 1, .monotonic); }
}

/// The `burn` line is one source line containing a whole loop, and it is there
/// for a reason found the hard way: a *short* step proves nothing. Between
/// resuming the process and the trap arriving one instruction later, the worker
/// never even gets scheduled onto a core, so the counter does not move whether
/// the debugger froze it or not. Only a step long enough to be measured in
/// milliseconds tells the two apart — hence a line the debugger has to
/// single-step tens of thousands of instructions through.
fn observe() u64 {
    const first = @atomicLoad(u64, &counter, .monotonic);
    var burn: u64 = 0; var k: u64 = 0; while (k < 2_000) : (k += 1) burn +%= k;
    const second = @atomicLoad(u64, &counter, .monotonic);
    const delta = second - first;
    // The printing happens in `main`, not here. The integration harness cuts
    // the debuggee's output out of the transcript by looking for the `[threads]`
    // marker, and a `std.debug.print("[threads] ...")` on this line would put
    // that marker in the *source text* the debugger echoes — chopping the
    // listing in half. `burn` is folded in so it stays live to the end.
    return delta +% (burn & 0);
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    const spinner = try std.Thread.spawn(.{}, worker, .{});

    // Wait until the worker is provably running before observing anything. A
    // zero delta only means something once the counter is known to be moving.
    while (@atomicLoad(u64, &counter, .monotonic) == 0) std.atomic.spinLoopHint();

    const delta = observe();

    @atomicStore(bool, &stop_flag, true, .monotonic);
    spinner.join();

    // A watchpoint set on `cell` here is programmed into the threads that exist
    // *now*. The thread that writes it does not exist yet. Debug registers are
    // per thread, so unless the debugger copies the slot into every thread it
    // creates afterwards, this write is never caught.
    var cell: u64 = 0;
    const poker = try std.Thread.spawn(.{}, poke, .{&cell});
    poker.join();

    const clock = try std.Thread.spawn(.{}, ticker, .{});
    clock.join();

    std.debug.print("[threads] delta {d}, cell {d}, ticks {d}, done\n", .{ delta, cell, ticks });
}

fn poke(cell: *u64) void {
    @atomicStore(u64, cell, 48879, .monotonic);
}

var ticks: u64 = 0;

/// A bounded loop on its own thread, for conditional breakpoints.
///
/// Bounded and joined immediately, unlike `worker`, so a condition on `i` is
/// false a fixed number of times and then true — no race with anything else in
/// the program. The point it tests is that a breakpoint which does *not* fire is
/// resumed on the thread that hit it: the debugger's selected thread is `main`
/// here, and arming the single step on that one instead would drop the
/// breakpoint for the rest of the loop.
fn ticker() void {
    var i: u64 = 0;
    while (i < 5) : (i += 1) {
        @atomicStore(u64, &ticks, i + 1, .monotonic);
    }
}
