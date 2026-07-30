//! Platform interface: the ONLY thing the core knows about the OS.
//! Each backend (windows.zig, linux.zig) implements this contract.
//! The backend is selected at comptime based on the build OS.

const std = @import("std");
const builtin = @import("builtin");

/// The live backend for this OS. Selected at comptime: there is only ever one.
pub const Live = switch (builtin.os.tag) {
    .windows => @import("windows.zig"),
    // Declared but not implemented — see the header of linux.zig. It is here so
    // `zig build -Dtarget=x86_64-linux` type-checks the whole core against a
    // backend that is not Windows, which is the only way to actually verify the
    // claim this interface exists to make.
    .linux => @import("linux.zig"),
    else => @compileError("unsupported OS"),
};

/// A minidump, read as if it were a target. Not an OS backend — a second *kind*
/// of target, which is why the choice moved from comptime to runtime.
pub const Dump = @import("DumpTarget.zig");

/// Route the console's interrupt key to `flag` instead of killing us.
///
/// Not a method on a target: it is about the terminal the debugger is running
/// in, not about the debuggee. It lives behind this boundary anyway because
/// "how does ^C reach a program" is exactly the kind of OS detail the core is
/// not allowed to know.
///
/// The flag is set from a thread the OS owns, which is the whole reason it has
/// to be atomic and the whole reason the handler does nothing else: the wait
/// loop reads it and does the interrupting where it can be done safely.
pub fn catchConsoleInterrupt(flag: *std.atomic.Value(bool)) void {
    Live.catchConsoleInterrupt(flag);
}

/// What the core talks to.
///
/// This was the live backend directly, chosen at comptime. Post-mortem debugging
/// is what forced the change: which backend to use is a property of what the user
/// opened, not of the machine the debugger was built for.
///
/// A tagged union with hand-written forwarding rather than a vtable, on purpose.
/// It makes the set of kinds closed and visible, keeps the calls direct, and every
/// method below is a place where a kind that cannot do something says so by name.
pub const Target = union(enum) {
    live: Live,
    dump: Dump,

    pub fn launch(allocator: std.mem.Allocator, exe_path: []const u8, args: []const []const u8) !Target {
        return .{ .live = try Live.launch(allocator, exe_path, args) };
    }

    pub fn launchWithOptions(
        allocator: std.mem.Allocator,
        exe_path: []const u8,
        args: []const []const u8,
        capture_output: bool,
    ) !Target {
        return .{ .live = try Live.launchWithOptions(allocator, exe_path, args, capture_output) };
    }

    pub fn attach(allocator: std.mem.Allocator, pid: u32) !Target {
        return .{ .live = try Live.attach(allocator, pid) };
    }

    pub fn open(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !Target {
        return .{ .dump = try Dump.open(allocator, io, path) };
    }

    pub fn deinit(self: *Target) void {
        switch (self.*) {
            inline else => |*t| t.deinit(),
        }
    }

    /// False for a dump. The core asks *before* offering to run, so the answer is
    /// a clear refusal rather than a failed write several layers down.
    pub fn canResume(self: *const Target) bool {
        return switch (self.*) {
            .live => true,
            .dump => |*d| d.canResume(),
        };
    }

    pub fn processId(self: *const Target) u32 {
        return switch (self.*) {
            .live => |*t| t.process_id,
            .dump => |*d| d.processId(),
        };
    }

    /// The thread the last event named. `ContinueDebugEvent` needs exactly that
    /// thread, which is why it is part of the contract rather than bookkeeping.
    pub fn lastEventTid(self: *const Target) u32 {
        return switch (self.*) {
            .live => |*t| t.last_event_tid,
            .dump => |*d| d.lastEventTid(),
        };
    }

    pub fn detach(self: *Target) !void {
        switch (self.*) {
            inline else => |*t| return t.detach(),
        }
    }

    pub fn mainImagePath(self: *Target) []const u8 {
        switch (self.*) {
            inline else => |*t| return t.mainImagePath(),
        }
    }

    /// Wait for the next debug event, giving up after `timeout_ms`.
    ///
    /// `null` for the timeout means "however long it takes", which is what every
    /// caller used to get whether it wanted it or not. A returned `null` is a
    /// timeout: the debuggee is still running and nothing has happened yet.
    ///
    /// THE LIMITATION THIS REMOVES: with an infinite wait and no other thread,
    /// a debuggee that loops forever or blocks on stdin took the whole session
    /// with it — no ^C, no `pause`, no way back. The deadline is what gives the
    /// caller a chance to look at the world between events.
    pub fn waitForEvent(self: *Target, timeout_ms: ?u32) !?DebugEvent {
        switch (self.*) {
            inline else => |*t| return t.waitForEvent(timeout_ms),
        }
    }

    /// Ask the OS to break the debuggee into the debugger.
    ///
    /// Asynchronous by nature: it arranges for a breakpoint exception to be
    /// raised, and the caller learns it worked by receiving that event from
    /// `waitForEvent` like any other. On Windows the exception arrives on a
    /// thread the OS injects for the purpose, which is why the core has to
    /// recognise it rather than match it against a breakpoint it planted.
    pub fn interrupt(self: *Target) !void {
        switch (self.*) {
            inline else => |*t| return t.interrupt(),
        }
    }

    pub fn resumeExecution(self: *Target, handled: bool) !void {
        switch (self.*) {
            inline else => |*t| return t.resumeExecution(handled),
        }
    }

    pub fn readMemory(self: *Target, address: u64, buffer: []u8) !void {
        switch (self.*) {
            inline else => |*t| return t.readMemory(address, buffer),
        }
    }

    pub fn writeMemory(self: *Target, address: u64, bytes: []const u8) !void {
        switch (self.*) {
            inline else => |*t| return t.writeMemory(address, bytes),
        }
    }

    pub fn getRegisters(self: *Target, tid: u32) !Registers {
        switch (self.*) {
            inline else => |*t| return t.getRegisters(tid),
        }
    }

    pub fn setRegisters(self: *Target, tid: u32, regs: Registers) !void {
        switch (self.*) {
            inline else => |*t| return t.setRegisters(tid, regs),
        }
    }

    pub fn setSingleStep(self: *Target, tid: u32, enabled: bool) !void {
        switch (self.*) {
            inline else => |*t| return t.setSingleStep(tid, enabled),
        }
    }

    pub fn threads(self: *Target, allocator: std.mem.Allocator) ![]u32 {
        switch (self.*) {
            inline else => |*t| return t.threads(allocator),
        }
    }

    pub fn suspendThread(self: *Target, tid: u32) !void {
        switch (self.*) {
            inline else => |*t| return t.suspendThread(tid),
        }
    }

    pub fn resumeThread(self: *Target, tid: u32) !void {
        switch (self.*) {
            inline else => |*t| return t.resumeThread(tid),
        }
    }

    pub fn setWatchpoint(self: *Target, tid: u32, slot: u2, watch: ?Watch) !void {
        switch (self.*) {
            inline else => |*t| return t.setWatchpoint(tid, slot, watch),
        }
    }

    pub fn watchpointHit(self: *Target, tid: u32) !?u2 {
        switch (self.*) {
            inline else => |*t| return t.watchpointHit(tid),
        }
    }

    pub fn readOutput(self: *Target, buffer: []u8) usize {
        switch (self.*) {
            inline else => |*t| return t.readOutput(buffer),
        }
    }

    pub fn writeDump(self: *Target, path: []const u8) !void {
        switch (self.*) {
            inline else => |*t| return t.writeDump(path),
        }
    }
};

/// Normalized debug events. Backends translate native events
/// (WaitForDebugEvent / waitpid) into this.
pub const DebugEvent = union(enum) {
    process_created: struct { pid: u32, base_address: u64 },
    process_exited: struct { exit_code: u32 },
    thread_created: struct { tid: u32 },
    thread_exited: struct { tid: u32 },
    /// A DLL arrived. `path` is where the loader got the image from, which is
    /// what finding its .pdb starts from; it is empty when the OS would not say.
    ///
    /// The slice is borrowed from the backend and is only valid until the next
    /// `waitForEvent` — the core copies it into the module registry immediately.
    /// Documented rather than owned because every other event is borrow-free, and
    /// an event that must be freed is an event someone will leak.
    module_loaded: struct { base_address: u64, path: []const u8 },
    /// A DLL went away. This used to be reported as `module_loaded`, which
    /// actively misleads the module registry: the range stays claimed by symbols
    /// for an image that is no longer mapped.
    module_unloaded: struct { base_address: u64 },
    breakpoint_hit: struct { tid: u32, address: u64 },
    single_step: struct { tid: u32, address: u64 },
    exception: struct { tid: u32, address: u64, code: u32, first_chance: bool },
    output_string: []const u8,
};

/// A hardware watchpoint: stop when the debuggee touches these bytes.
///
/// `size` is what the *caller* wants covered, in bytes. Backends round it up to
/// whatever widths their hardware supports and reject what they cannot express,
/// because those limits (x86 watches 1, 2, 4 or 8 aligned bytes) are not
/// something the core should encode.
pub const Watch = struct {
    address: u64,
    size: u8,
    kind: Kind,

    /// Read watching alone does not exist on x86: the hardware offers
    /// write-only or read-and-write, so those are the two we expose rather
    /// than a third that would silently behave like the second.
    pub const Kind = enum { write, read_write };
};

/// Minimal x86-64 registers for Milestone 1. Extend as needed.
pub const Registers = struct {
    rip: u64,
    rsp: u64,
    rbp: u64,
    rax: u64,
    rbx: u64,
    rcx: u64,
    rdx: u64,
    rsi: u64,
    rdi: u64,
    r8: u64,
    r9: u64,
    r10: u64,
    r11: u64,
    r12: u64,
    r13: u64,
    r14: u64,
    r15: u64,
    eflags: u64,
    /// XMM0..XMM15, or null when the backend (or the frame) cannot vouch for
    /// them. Null is a refusal, not a zero: a frame above the innermost one has
    /// no trustworthy XMM values — the unwind tables restore the integer
    /// registers but this debugger does not track `SAVE_XMM128` ops, and the
    /// volatile half of the set is not saved anywhere at all. Copying the live
    /// thread's values into an outer frame would render a float local with
    /// whatever the *innermost* code left there: a plausible number belonging
    /// to the wrong frame, which is worse than saying nothing.
    xmm: ?[16]u128 = null,
};

// The contract: every backend must declare these functions. This block runs
// at compile time and fails the build naming the missing one, so the list
// of comments above each backend can't drift out of sync with reality.
comptime {
    // Checked against **both** kinds. A dump implements most of these by refusing
    // by name, which is the point: the compiler makes sure it refuses rather than
    // silently not having the function at all.
    for ([_][]const u8{
        "launch", // (allocator, exe_path, args) !Target
        "deinit", // (self) void
        // Attaching to a process that is already running, and letting go of it
        // again. `attach` must arrange for the debuggee to *survive* us — on
        // Windows that is DebugSetProcessKillOnExit(false), and the default is
        // the destructive one. `detach` assumes the core has already removed its
        // breakpoints: a leftover trap instruction with no debugger to catch it
        // kills the process at the next execution of that byte.
        "attach", // (allocator, pid: u32) !Target
        "detach", // (self) !void
        // The debuggee's own image path. On attach there is no command line to
        // take it from, and it is where the debug info is looked for.
        "mainImagePath", // (self) []const u8
        "waitForEvent", // (self, timeout_ms: ?u32) !?DebugEvent  -- null = timed out
        // Breaking into a program that is running. Without it, a debuggee that
        // never stops on its own cannot be stopped at all: the wait is the only
        // thing the debugger is doing, and nothing else can reach the process.
        "interrupt", // (self) !void
        "resumeExecution", // (self, handled: bool) !void
        "readMemory", // (self, address: u64, buffer: []u8) !void
        "writeMemory", // (self, address: u64, bytes: []const u8) !void
        "getRegisters", // (self, tid: u32) !Registers
        "setRegisters", // (self, tid: u32, regs: Registers) !void
        "setSingleStep", // (self, tid: u32, enabled: bool) !void
        // Multithreading. `threads` lists live thread ids in creation order —
        // not hash order, which varies run to run and would make `thread 2`
        // mean a different thread each time. Suspend and resume must be
        // idempotent: the underlying OS primitive is usually a counter, and an
        // unbalanced pair leaves a thread frozen forever.
        "threads", // (self, allocator) ![]u32
        "suspendThread", // (self, tid: u32) !void
        "resumeThread", // (self, tid: u32) !void
        // Hardware watchpoints. They live in per-thread registers, so the core
        // programs every slot into every thread — including threads that are
        // born later. Forgetting that is the classic way to end up with a
        // watchpoint that only fires on the main thread.
        "setWatchpoint", // (self, tid: u32, slot: u2, watch: ?Watch) !void
        "watchpointHit", // (self, tid: u32) !?u2   -- reads and clears the status
        "readOutput", // (self, buffer: []u8) usize
        // Post-mortem. Writing a dump is what turns a crash you cannot reproduce
        // into one you can look at later; a dump target refuses, having nothing
        // live to snapshot.
        "writeDump", // (self, path: []const u8) !void
    }) |name| {
        for ([_]type{ Live, Dump }) |backend| {
            if (!@hasDecl(backend, name))
                @compileError("target backend " ++ @typeName(backend) ++ " is missing: pub fn " ++ name);
        }
    }
}
