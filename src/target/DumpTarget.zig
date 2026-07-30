//! A `Target` backed by a minidump instead of a live process.
//!
//! Everything a debugger does splits into questions and commands. A dump answers
//! the questions — threads, registers, modules, memory — and cannot take a single
//! command. So every mutating entry point here fails, by name, rather than
//! pretending: `setSingleStep` on a corpse has no honest no-op.
//!
//! The interesting part is `waitForEvent`. Rather than inventing a second way for
//! the core to learn about modules and threads, the dump **replays itself as an
//! event stream** — a create-process, one module-loaded per image, one
//! thread-created per thread, and finally the exception that killed it. That is
//! exactly the sequence the kernel produces when attaching to a live process, so
//! the core needs no idea that any of this is post-mortem.

const std = @import("std");
const iface = @import("Target.zig");
const Minidump = @import("Minidump.zig");

const Self = @This();

allocator: std.mem.Allocator,
/// The whole file, kept alive because the parser slices into it.
bytes: []u8,
dump: Minidump,
/// Where the replay has got to. Counted rather than a state machine because the
/// order is fixed and the core must see it exactly once.
replay: usize = 0,
last_event_tid: u32 = 0,
process_id: u32 = 0,

pub fn open(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !Self {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(2 * 1024 * 1024 * 1024)) catch
        return error.CannotReadDump;
    errdefer allocator.free(bytes);

    var dump = try Minidump.parse(allocator, bytes);
    errdefer dump.deinit();
    // A dump with no threads has no register set, no stack and no thread to
    // report on: there is nothing a debugger could say about it.
    if (dump.threads.len == 0) return error.DumpHasNoThreads;

    return .{
        .allocator = allocator,
        .bytes = bytes,
        .dump = dump,
        .last_event_tid = dump.threads[0].id,
    };
}

pub fn deinit(self: *Self) void {
    self.dump.deinit();
    self.allocator.free(self.bytes);
}

/// A dump cannot be resumed. The core asks before offering to, so the refusal is
/// a clear message instead of a failed memory write three layers down.
pub fn canResume(self: *const Self) bool {
    _ = self;
    return false;
}

pub fn processId(self: *const Self) u32 {
    return self.process_id;
}

pub fn lastEventTid(self: *const Self) u32 {
    return self.last_event_tid;
}

/// The dump, replayed as the events a live attach would produce.
///
/// Order matters: the create-process event carries the exe's base (the first
/// module, by the format's convention), then the remaining modules, then the
/// threads, and last the exception. The core builds its module registry and its
/// thread list from exactly these, so anything out of order would leave it with
/// symbols it cannot place.
/// Refused by name, like everything else that would touch a running process.
/// There is nothing to interrupt: a dump is already as stopped as it gets, and a
/// silent success would let a caller believe it had broken in somewhere.
pub fn interrupt(self: *Self) !void {
    _ = self;
    return error.CannotResumeADump;
}

/// The timeout is accepted and ignored, deliberately: the replay never blocks,
/// so it can never time out. Taking the parameter keeps the signature honest
/// against the contract instead of making the core special-case which kind of
/// target it is talking to.
pub fn waitForEvent(self: *Self, timeout_ms: ?u32) !?iface.DebugEvent {
    _ = timeout_ms;
    const step = self.replay;
    self.replay += 1;

    if (step == 0) {
        const main_base = if (self.dump.modules.len > 0) self.dump.modules[0].base else 0;
        return .{ .process_created = .{ .pid = self.process_id, .base_address = main_base } };
    }

    // Modules after the first: the first one *is* the process image, already
    // reported above.
    const module_count = if (self.dump.modules.len > 0) self.dump.modules.len - 1 else 0;
    if (step - 1 < module_count) {
        const module = self.dump.modules[step];
        return .{ .module_loaded = .{ .base_address = module.base, .path = module.path } };
    }

    const after_modules = step - 1 - module_count;
    if (after_modules < self.dump.threads.len) {
        const thread = self.dump.threads[after_modules];
        self.last_event_tid = thread.id;
        return .{ .thread_created = .{ .tid = thread.id } };
    }

    if (after_modules == self.dump.threads.len) {
        if (self.dump.exception) |exception| {
            self.last_event_tid = exception.thread_id;
            return .{ .exception = .{
                .tid = exception.thread_id,
                .address = exception.address,
                .code = exception.code,
                // Nothing is going to handle it. It already killed the process,
                // which is why there is a dump to read.
                .first_chance = false,
            } };
        }
        // A dump taken on purpose rather than by a crash. Reported as the
        // breakpoint the loader would have raised, which is how the core says
        // "stopped, here, with nothing wrong".
        const thread = self.dump.threads[0];
        self.last_event_tid = thread.id;
        const registers_or = self.getRegisters(thread.id);
        const address = if (registers_or) |r| r.rip else |_| 0;
        return .{ .exception = .{
            .tid = thread.id,
            .address = address,
            .code = 0x8000_0003, // EXCEPTION_BREAKPOINT
            .first_chance = true,
        } };
    }

    // The replay is over and there is nothing to run. Not `process_exited`: that
    // would report an exit code this dump does not contain.
    return error.NoMoreDumpEvents;
}

pub fn readMemory(self: *Self, address: u64, buffer: []u8) !void {
    return self.dump.readMemory(address, buffer);
}

pub fn getRegisters(self: *Self, tid: u32) !iface.Registers {
    return self.dump.registers(tid);
}

pub fn threads(self: *Self, allocator: std.mem.Allocator) ![]u32 {
    const out = try allocator.alloc(u32, self.dump.threads.len);
    for (self.dump.threads, 0..) |thread, i| out[i] = thread.id;
    return out;
}

/// The exception the dump recorded, for callers that want to explain the crash
/// without going through the event replay.
pub fn crash(self: *const Self) ?Minidump.Exception {
    return self.dump.exception;
}

// ---------------------------------------------------------------------------
// Everything that would change the debuggee. A dump has no debuggee.
//
// Each one names itself rather than returning a generic failure: "you cannot
// write memory in a dump" is actionable, and a silent no-op here would let a
// breakpoint report success against a file.
// ---------------------------------------------------------------------------

pub fn launch(allocator: std.mem.Allocator, exe_path: []const u8, args: []const []const u8) !Self {
    _ = .{ allocator, exe_path, args };
    return error.NotALiveTarget;
}

pub fn attach(allocator: std.mem.Allocator, pid: u32) !Self {
    _ = .{ allocator, pid };
    return error.NotALiveTarget;
}

pub fn detach(self: *Self) !void {
    _ = self;
    return error.PostMortemDump;
}

pub fn mainImagePath(self: *Self) []const u8 {
    if (self.dump.modules.len == 0) return "";
    return self.dump.modules[0].path;
}

pub fn resumeExecution(self: *Self, handled: bool) !void {
    _ = .{ self, handled };
    // Deliberately not an error: the core calls this after each bookkeeping event
    // to let the debuggee continue, and during the replay there is nothing to
    // continue *to*. Refusing here would abort the replay itself. Actually running
    // is blocked by `canResume`, which the core checks before it offers.
}

pub fn writeMemory(self: *Self, address: u64, bytes: []const u8) !void {
    _ = .{ self, address, bytes };
    return error.PostMortemDump;
}

pub fn setRegisters(self: *Self, tid: u32, regs: iface.Registers) !void {
    _ = .{ self, tid, regs };
    return error.PostMortemDump;
}

pub fn setSingleStep(self: *Self, tid: u32, enabled: bool) !void {
    _ = .{ self, tid, enabled };
    return error.PostMortemDump;
}

pub fn suspendThread(self: *Self, tid: u32) !void {
    _ = .{ self, tid };
    return error.PostMortemDump;
}

pub fn resumeThread(self: *Self, tid: u32) !void {
    _ = .{ self, tid };
    return error.PostMortemDump;
}

pub fn setWatchpoint(self: *Self, tid: u32, slot: u2, watch: ?iface.Watch) !void {
    _ = .{ self, tid, slot, watch };
    return error.PostMortemDump;
}

pub fn watchpointHit(self: *Self, tid: u32) !?u2 {
    _ = .{ self, tid };
    return null;
}

pub fn writeDump(self: *Self, path: []const u8) !void {
    _ = .{ self, path };
    // Copying a dump is a file operation, not a debugger one.
    return error.PostMortemDump;
}

pub fn readOutput(self: *Self, buffer: []u8) usize {
    _ = .{ self, buffer };
    // A dump holds no console output. Zero, not an error: draining output is
    // something every caller does on every stop.
    return 0;
}
