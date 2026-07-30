//! Debuggee for Phase 6: an exe that loads a DLL at runtime and calls into it.
//!
//! `LoadLibrary` rather than linking, because that is the case the debugger has
//! to *learn* about: the DLL is not in the exe's import table, its base is only
//! known at runtime, and its symbols only exist if the debugger followed the
//! `load_dll` event. It also means the stack has a real cross-module boundary to
//! unwind through, which is where using one image's `.pdata` for every frame
//! produced an invented caller.
//!
//! The DLL's path comes from the environment rather than from a fixed name: the
//! build puts artifacts in separate cache directories, and hardcoding a relative
//! path would work in `zig-out` and nowhere else.

const std = @import("std");

extern "kernel32" fn LoadLibraryA(name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn FreeLibrary(module: *anyopaque) callconv(.winapi) i32;
extern "kernel32" fn GetEnvironmentVariableA(
    name: [*:0]const u8,
    buffer: [*]u8,
    size: u32,
) callconv(.winapi) u32;

const Measure = *const fn (i32) callconv(.c) f64;
const Version = *const fn () callconv(.c) i32;

pub fn main() !void {
    // `std.debug.print` like the other debuggees: in CLI mode the debugger and
    // the debuggee share one stream, and the harness reads that one.
    // Straight from kernel32 rather than through std: this debuggee is
    // Windows-only by construction, and the API gives a NUL-terminated string,
    // which is what LoadLibrary wants anyway.
    var path_buffer: [1024]u8 = undefined;
    const length = GetEnvironmentVariableA("BUGZAP_PLUGIN", &path_buffer, path_buffer.len);
    if (length == 0 or length >= path_buffer.len) {
        std.debug.print("host: no BUGZAP_PLUGIN in the environment\n", .{});
        return;
    }
    path_buffer[length] = 0;
    const path: [:0]const u8 = path_buffer[0..length :0];

    const module = LoadLibraryA(path.ptr) orelse {
        std.debug.print("host: LoadLibrary failed\n", .{});
        return;
    };
    // Freed explicitly at the end instead of here — see `afterUnload`.

    const measure: Measure = @ptrCast(GetProcAddress(module, "plugin_measure") orelse {
        std.debug.print("host: plugin_measure not found\n", .{});
        return;
    });
    const version: Version = @ptrCast(GetProcAddress(module, "plugin_version") orelse {
        std.debug.print("host: plugin_version not found\n", .{});
        return;
    });

    std.debug.print("host: plugin version {d}\n", .{version()});

    var total: f64 = 0;
    var sample: i32 = 1;
    while (sample <= 3) : (sample += 1) {
        const value = callPlugin(measure, sample);
        total += value;
        std.debug.print("host: sample {d} -> {d}\n", .{ sample, value });
    }
    std.debug.print("host: total {d}\n", .{total});

    // The unload, and then work after it. WHY IT IS NOT A `defer`: with the free
    // at the end of scope there is no instruction where the program is still
    // running *and* the DLL is already gone, so a debug session had no place to
    // stop and ask whether the module was forgotten. `unload_dll` could only be
    // tested against `Modules.zig` directly.
    //
    // The early returns above no longer free it. That is deliberate and harmless:
    // each of them exits the process immediately, and Windows unmaps everything.
    _ = FreeLibrary(module);
    afterUnload(total);
}

/// Where a debug session stops to find out what the debugger did with the
/// unloaded image's symbols. Takes an argument so the frame has a local worth
/// reading, like the others.
fn afterUnload(total: f64) void {
    std.debug.print("host: after unload, total {d}\n", .{total});
}

/// A frame of our own between `main` and the DLL, so the boundary is in the
/// middle of the backtrace rather than at its edge.
fn callPlugin(measure: Measure, sample: i32) f64 {
    const scaled = measure(sample);
    return scaled;
}
