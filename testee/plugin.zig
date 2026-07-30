//! A DLL debuggee: code that lives in a *second* image, with its own .pdb.
//!
//! The exe (`testee/host.zig`) loads this at runtime rather than linking against
//! it, so the debugger has to learn about it from a `load_dll` event instead of
//! from the exe's imports. That is the path a real plugin, a real
//! `LoadLibrary`-based extension, and any DLL loaded after startup take.
//!
//! Line numbers here are pinned by the integration expectations. Adding lines
//! above an existing function moves them.

const std = @import("std");

/// Deliberately given locals of its own, and a struct return: locals inside a
/// DLL need that DLL's type stream to render, which is the whole point.
pub const Reading = extern struct {
    raw: i32,
    scaled: f64,
};

/// The function the host calls, and where the integration case breaks. `factor`
/// and `reading` are what get inspected there.
export fn plugin_measure(sample: i32) callconv(.c) f64 {
    const factor: i32 = 3;
    var reading: Reading = .{ .raw = sample, .scaled = 0 };
    reading.scaled = @as(f64, @floatFromInt(sample * factor)) / 2.0;
    return plugin_scale(reading.scaled);
}

/// A second level inside the DLL, so a backtrace taken here has to cross the
/// boundary twice: plugin → plugin → exe.
fn plugin_scale(value: f64) f64 {
    const bias: f64 = 0.5;
    return value + bias;
}

export fn plugin_version() callconv(.c) i32 {
    return 7;
}
