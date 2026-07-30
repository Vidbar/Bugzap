//! The OS-agnostic core: breakpoints, stepping and the event loop policy.
//! It only ever talks to the platform through the Target contract, so this
//! file compiles unchanged once a linux.zig backend exists.

const std = @import("std");
const target_mod = @import("../target/Target.zig");
const Target = target_mod.Target;
const DebugEvent = target_mod.DebugEvent;
const Registers = target_mod.Registers;
const x86 = @import("../x86.zig");
const Symbols = @import("../symbols/Symbols.zig");
const Unwind = @import("../symbols/Unwind.zig");
const Modules = @import("Modules.zig");
const Value = @import("Value.zig");
const Expr = @import("Expr.zig");

const Self = @This();

/// x86/x64 `int3`: one byte, raises a breakpoint exception when executed.
const INT3: u8 = 0xCC;

const Breakpoint = struct {
    address: u64,
    /// The instruction byte we overwrote with 0xCC, needed to restore it.
    original_byte: u8,
    enabled: bool,
    /// Expression that must be true to stop. Owned. When it cannot be
    /// evaluated we stop anyway and say why — see `shouldStop`.
    condition: ?[]const u8 = null,
    /// Qualifying hits so far, where "qualifying" means the condition was true.
    hit_count: u32 = 0,
    /// Qualifying hits still to be skipped. Counts *down*, so "skip the next
    /// three" means the same thing whether it is set before the run or halfway
    /// through it — a threshold compared against the total would not.
    ignore_count: u32 = 0,
    /// A logpoint: print this and keep running instead of stopping. `{expr}`
    /// is evaluated and substituted. Owned.
    log_message: ?[]const u8 = null,
    /// Delete this breakpoint once it has actually stopped the program — `tbreak`.
    ///
    /// "Stopped", not "was reached": a hit the condition rejected, or one an ignore
    /// count swallowed, has not done the job the breakpoint was set for. Deleting
    /// on the first *reach* would make `tbreak ... if x > 5` a breakpoint that
    /// disappears the first time x is 3.
    temporary: bool = false,
};

/// What to attach to a breakpoint beyond "stop here".
pub const BreakpointOptions = struct {
    condition: ?[]const u8 = null,
    ignore_count: u32 = 0,
    log_message: ?[]const u8 = null,
    temporary: bool = false,
};

/// A breakpoint as the surfaces report it.
pub const BreakpointInfo = struct {
    address: u64,
    condition: ?[]const u8,
    hit_count: u32,
    ignore_count: u32,
    log_message: ?[]const u8,
    temporary: bool,
};

/// A hardware watchpoint occupying one of the four debug-register slots.
pub const Watchpoint = struct {
    address: u64,
    size: u8,
    kind: target_mod.Watch.Kind,
    /// What the user asked for ("total", "0x7ff6...") so the stop can name it
    /// instead of an address they would have to recognise.
    label: []const u8,
};

/// Why the debuggee is currently stopped.
pub const Stop = union(enum) {
    /// The loader's initial breakpoint: the image and its DLLs are mapped, so
    /// this is the first moment real addresses can be patched.
    entry: struct { address: u64, tid: u32 },
    breakpoint: struct { address: u64, tid: u32 },
    step: struct { address: u64, tid: u32 },
    /// A watched location was touched. `address` is where execution is now,
    /// which is the instruction *after* the access: data breakpoints are traps,
    /// not faults, so by the time we hear about it the write has happened.
    watchpoint: struct { address: u64, tid: u32, slot: u2 },
    exception: struct { address: u64, code: u32, tid: u32 },
    /// Somebody broke in from outside: ^C at the REPL, a DAP `pause`, or a
    /// resume that ran out of the time it was given.
    ///
    /// Reported as its own reason rather than as a breakpoint, because it is one
    /// the debugger caused. Calling it a breakpoint would have the user looking
    /// for which of theirs fired, and the address belongs to the thread the OS
    /// injected to deliver it — not to their code.
    interrupted: struct { address: u64, tid: u32, timed_out: bool },
    exited: struct { exit_code: u32 },
};

allocator: std.mem.Allocator,
target: Target,
breakpoints: std.AutoHashMapUnmanaged(u64, Breakpoint),
/// Windows delivers a synthetic breakpoint from the loader when the process
/// starts. It isn't ours, so we swallow the first one.
loader_breakpoint_seen: bool,
/// Set while we single-step off a breakpoint so we know to re-arm it.
stepping_over: ?u64,
/// True when that single-step is our own plumbing (part of `cont`) rather
/// than a step the user asked for, so we keep running instead of reporting.
internal_step: bool,
/// False until the first debug event arrives. Right after launch there is no
/// pending event, and ContinueDebugEvent would fail with INVALID_PARAMETER.
started: bool,
exited: bool,
/// Set by `detach`. Kept apart from `exited` on purpose: the process is still
/// running, and every command must say so rather than claim it terminated.
detached: bool,
/// False when we attached to a process someone else started. It decides whether
/// shutting down may kill the debuggee, and whether the breakpoints have to come
/// out first.
owns_process: bool,
/// Load address of the debuggee's own image, from CREATE_PROCESS_DEBUG_EVENT.
/// Everything in the PE is relative to this (ASLR moves it every run).
image_base: u64,
/// Every image in the process: the exe and each DLL, with the symbols and
/// unwind tables of whichever ones have been asked about.
///
/// This used to be a single `symbols`/`unwind` pair for the exe. Anything inside
/// a DLL had no name and no line — and, less visibly, was unwound against the
/// *exe's* `.pdata`, where it has no record, so `Unwind.step` fell through to its
/// leaf-function path and reported `[rsp]` as the caller. See `Modules.zig`.
modules: Modules.Registry,
/// Kept so symbols can be loaded once the image base is known.
exe_path: []const u8,
io: std.Io,
/// The thread every inspection and every step applies to. Distinct from
/// `target.lastEventTid()`, which is whichever thread happened to raise the
/// last event: those coincide right after a stop, and stop coinciding the
/// moment the user selects another thread.
selected_tid: u32,
/// Which frame of `selected_tid` the inspection commands look at. Index into the
/// backtrace, so inlined frames count: they are frames as far as the user is
/// concerned, and skipping them here would make the number in `bt` mean something
/// different from the number in `frame`.
///
/// Reset to 0 at every stop. A frame number only means anything against one
/// stack, and carrying a selection across a `step` would silently point at a
/// frame that is no longer the same one.
selected_frame: usize,
/// Nesting depth of the stop-the-world lock (see `lockWorld`). A counter
/// rather than a flag because `stepLine` holds it across many `stepInstruction`
/// calls, each of which would otherwise take and release it.
world_lock: u32,
/// The one thread left running while the lock is held.
world_keep: u32,
/// Addresses of the temporary breakpoints a run-to-address has in flight.
/// `finish` and `next` plant one at the return site; this is what stops a user's
/// condition on that line from vetoing our arrival at it. Two slots because
/// `advance` watches a destination *and* the return address — see `runToAddresses`.
internal_targets: [internal_target_slots]?u64,
/// Text produced by the debugger itself — logpoint output, and the reason a
/// condition could not be evaluated. Kept apart from the debuggee's output: the
/// two have different authors and conflating them would make a logpoint look
/// like something the program printed.
log: std.ArrayList(u8),
/// Set from **outside the wait** — a ^C handler on its own thread, or the DAP's
/// stdin reader — to ask the debuggee to stop. Atomic for exactly that reason:
/// the thread that sets it is not the thread that reads it.
///
/// A flag rather than a direct call into the target: interrupting means talking
/// to the OS about a process the waiting thread is in the middle of a syscall
/// about, and doing that from a signal handler is how debuggers deadlock. The
/// wait loop notices between events and acts there, where it owns everything.
interrupt_requested: std.atomic.Value(bool),
/// A second flag, owned by whoever is driving us.
///
/// It exists because ours does not exist early enough. A DAP client can send
/// `pause` before `launch` has finished being handled, and a flag that only
/// comes into being with the debuggee would silently lose it. A surface that
/// owns its own flag from the start hands it over here, and the wait loop
/// consults both.
external_interrupt: ?*std.atomic.Value(bool),
/// True once we have asked the OS to break in and are waiting for the exception
/// that results. It is what tells that breakpoint — at an address nobody planted
/// anything at, on a thread the program never created — apart from a real one.
interrupt_pending: bool,
/// Set when the interrupt came from a deadline rather than from a person, so the
/// stop can say which it was. "It ran out of time" and "you pressed ^C" lead to
/// different next questions.
interrupt_was_timeout: bool,
/// A ceiling on how long a resume waits before breaking in, or null for none.
///
/// This is what stops a surface that cannot receive a `pause` from hanging
/// forever: an agent driving MCP has no way to send one while its own request is
/// still unanswered, so the only thing that can rescue it is a clock.
resume_deadline_ms: ?u64,
/// The four hardware watchpoint slots. Fixed-size because the hardware is:
/// there is no queue to fall back on, and pretending otherwise would mean
/// telling the user a watchpoint is set when nothing is watching.
watchpoints: [4]?Watchpoint,

pub fn init(
    allocator: std.mem.Allocator,
    io: std.Io,
    exe_path: []const u8,
    args: []const []const u8,
) !Self {
    return fromTarget(allocator, io, exe_path, try Target.launch(allocator, exe_path, args));
}

/// Take over a process that is already running.
///
/// There is no `exe_path` to pass: attaching gets no command line, so the image
/// path comes from the OS once the synthesized create-process event arrives. That
/// is also why nothing here enumerates modules or threads — the kernel replays
/// them as events, which is a single source of truth instead of two that can
/// disagree.
pub fn attach(allocator: std.mem.Allocator, io: std.Io, pid: u32) !Self {
    var self = fromTarget(allocator, io, "", try Target.attach(allocator, pid));
    self.owns_process = false;
    return self;
}

/// Open a minidump and inspect it as if it were a stopped process.
///
/// The dump replays itself as events — create-process, the modules, the threads,
/// and the exception that killed it — so everything downstream (the module
/// registry, the thread list, symbol loading) works exactly as it does for a live
/// process. The first `cont` walks that replay and returns the crash.
pub fn openDump(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !Self {
    var self = fromTarget(allocator, io, "", try Target.open(allocator, io, path));
    // Not ours to kill, and there is nothing to kill.
    self.owns_process = false;
    return self;
}

/// Snapshot the debuggee to a minidump file. What makes a crash that only happens
/// on someone else's machine debuggable at all.
pub fn writeDump(self: *Self, path: []const u8) !void {
    try self.ensureAlive();
    // The breakpoints are ours, not the program's: a dump written with `0xCC`
    // still patched in would show a program whose code does not match its source,
    // and anyone reading it later would be looking at our edits.
    var it = self.breakpoints.iterator();
    while (it.next()) |entry| {
        const bp = entry.value_ptr;
        if (bp.enabled) self.target.writeMemory(bp.address, &.{bp.original_byte}) catch {};
    }
    defer {
        var again = self.breakpoints.iterator();
        while (again.next()) |entry| {
            const bp = entry.value_ptr;
            if (bp.enabled) self.target.writeMemory(bp.address, &.{0xCC}) catch {};
        }
    }
    return self.target.writeDump(path);
}

/// True when this session is a dump: no thread will ever run again.
pub fn isPostMortem(self: *const Self) bool {
    return !self.target.canResume();
}

/// Refuse to run when there is nothing to run.
///
/// Checked at the entry points, and **also** a layer down: `DumpTarget` refuses
/// `writeMemory`, `setSingleStep` and the rest by the same name. So this is the
/// outer half of a pair, not the only guard — measured by mutation, removing this
/// alone changes no observable behaviour, because every path it covers is refused
/// again below with the same error.
///
/// It stays because it refuses at the entry point rather than partway through an
/// operation that has already changed something. What it does *not* do is improve
/// the error: an earlier version of this comment claimed the symptom would
/// otherwise be "a failed memory write", and that was wrong.
fn ensureRunnable(self: *const Self) !void {
    if (!self.target.canResume() and self.started) return error.PostMortemDump;
}

/// Stop debugging and leave the process running.
///
/// Order matters and is the whole content of this function: every `0xCC` has to
/// come out *before* we let go. A trap instruction left in a program with no
/// debugger attached kills it at the next execution of that byte — so a detach
/// that skipped this would look clean and take the process down seconds later,
/// somewhere else entirely. Same for the debug registers: a watchpoint left armed
/// raises a single-step exception nobody handles.
pub fn detach(self: *Self) !void {
    self.removeAllBreakpoints() catch {};
    for (self.watchpoints, 0..) |slot, index| {
        if (slot != null) self.removeWatchpoint(@intCast(index)) catch {};
    }
    // The trap flag is per thread and survives us. A thread left with single-step
    // armed raises an exception on its next instruction, with nobody to handle it.
    if (self.target.threads(self.allocator)) |ids| {
        defer self.allocator.free(ids);
        for (ids) |tid| self.target.setSingleStep(tid, false) catch {};
    } else |_| {}

    // FOUND THE HARD WAY: detaching while an exception event is still pending
    // hands that exception to the *process*. We are normally stopped on our own
    // breakpoint trap, so a detach that skipped this looked perfectly clean and
    // the debuggee died on an unhandled breakpoint the moment we let go — the
    // program disappearing seconds later, with nothing pointing back at the debug
    // session that ended fine. The 0xCC being gone by then makes no difference:
    // the exception had already been raised and was waiting for our verdict.
    //
    // So: report it handled first, and only then stop debugging.
    if (self.started and !self.exited) self.target.resumeExecution(true) catch {};

    try self.target.detach();
    // Deliberately NOT `exited`. The process is alive and well; we simply cannot
    // see it any more. Reusing the exited flag would make every inspection answer
    // `ProcessExited` — a false statement about another process's state, which is
    // this project's most expensive kind of wrong answer.
    self.detached = true;
}

/// Same as `init`, but the debuggee's stdout/stderr go to a pipe we can read
/// instead of the shared console. Used by the DAP and MCP servers.
pub fn initCaptured(
    allocator: std.mem.Allocator,
    io: std.Io,
    exe_path: []const u8,
    args: []const []const u8,
) !Self {
    return fromTarget(
        allocator,
        io,
        exe_path,
        try Target.launchWithOptions(allocator, exe_path, args, true),
    );
}

/// Shared tail of both constructors. Split out because `selected_tid` has to
/// start at the thread the launch produced, which a single struct literal
/// cannot name while it is still building `target`.
fn fromTarget(
    allocator: std.mem.Allocator,
    io: std.Io,
    exe_path: []const u8,
    target: Target,
) Self {
    return .{
        .allocator = allocator,
        .io = io,
        .exe_path = exe_path,
        .modules = .{ .allocator = allocator },
        .target = target,
        .breakpoints = .empty,
        .loader_breakpoint_seen = false,
        .stepping_over = null,
        .internal_step = false,
        .started = false,
        .exited = false,
        .detached = false,
        .owns_process = true,
        .image_base = 0,
        .selected_tid = target.lastEventTid(),
        .selected_frame = 0,
        .interrupt_requested = .init(false),
        .external_interrupt = null,
        .interrupt_pending = false,
        .interrupt_was_timeout = false,
        .resume_deadline_ms = null,
        .world_lock = 0,
        .world_keep = 0,
        .watchpoints = @splat(null),
        .internal_targets = @splat(null),
        .log = .empty,
    };
}

pub fn deinit(self: *Self) void {
    // Shutting down while attached to somebody else's process: the traps have to
    // come out here too, not only in an explicit `detach`. Letting go leaves the
    // process running, and a `0xCC` still planted in it is a delayed crash with
    // no debugger to catch it — the program dies later, somewhere unrelated, and
    // nothing connects it to a debug session that ended cleanly.
    if (!self.owns_process and !self.detached and !self.exited) {
        self.removeAllBreakpoints() catch {};
        for (self.watchpoints, 0..) |slot, index| {
            if (slot != null) self.removeWatchpoint(@intCast(index)) catch {};
        }
    }
    for (self.watchpoints) |slot| {
        if (slot) |w| self.allocator.free(w.label);
    }
    var bps = self.breakpoints.valueIterator();
    while (bps.next()) |bp| {
        if (bp.condition) |owned| self.allocator.free(owned);
        if (bp.log_message) |owned| self.allocator.free(owned);
    }
    self.log.deinit(self.allocator);
    self.modules.deinit();
    self.breakpoints.deinit(self.allocator);
    self.target.deinit();
}

// ---------------------------------------------------------------------------
// Breakpoints
// ---------------------------------------------------------------------------

pub fn setBreakpoint(self: *Self, address: u64) !void {
    return self.setBreakpointWithOptions(address, .{});
}

/// Set a breakpoint, or update the policy of one that is already there.
///
/// Updating rather than returning early matters: `break main.zig:10 if x > 5`
/// on a line that already has a plain breakpoint is how anyone would expect to
/// add a condition, and silently ignoring the second command would leave them
/// wondering why it never took.
pub fn setBreakpointWithOptions(
    self: *Self,
    address: u64,
    options: BreakpointOptions,
) !void {
    try self.ensureAlive();
    // A breakpoint in a dump can never be reached. Refused here rather than
    // failing on the memory write, so the reason given is the real one.
    try self.ensureRunnable();
    const condition = if (options.condition) |text| try self.allocator.dupe(u8, text) else null;
    errdefer if (condition) |owned| self.allocator.free(owned);
    const log_message = if (options.log_message) |text| try self.allocator.dupe(u8, text) else null;
    errdefer if (log_message) |owned| self.allocator.free(owned);

    if (self.breakpoints.getPtr(address)) |existing| {
        if (existing.condition) |old| self.allocator.free(old);
        if (existing.log_message) |old| self.allocator.free(old);
        existing.condition = condition;
        existing.log_message = log_message;
        existing.ignore_count = options.ignore_count;
        existing.temporary = options.temporary;
        // The hit count is deliberately kept: it counts what the program did,
        // not what the debugger was told.
        return;
    }

    var original: [1]u8 = undefined;
    try self.target.readMemory(address, &original);
    try self.target.writeMemory(address, &.{INT3});
    try self.breakpoints.put(self.allocator, address, .{
        .address = address,
        .original_byte = original[0],
        .enabled = true,
        .condition = condition,
        .ignore_count = options.ignore_count,
        .log_message = log_message,
        .temporary = options.temporary,
    });
}

pub fn removeBreakpoint(self: *Self, address: u64) !void {
    const bp = self.breakpoints.fetchRemove(address) orelse return error.NoSuchBreakpoint;
    if (bp.value.condition) |owned| self.allocator.free(owned);
    if (bp.value.log_message) |owned| self.allocator.free(owned);
    if (bp.value.enabled) try self.target.writeMemory(address, &.{bp.value.original_byte});
}

/// One facet of a breakpoint's policy.
pub const BreakpointUpdate = union(enum) {
    condition: ?[]const u8,
    ignore_count: u32,
    log_message: ?[]const u8,
};

/// Change one facet, creating the breakpoint if the location has none.
///
/// Partial on purpose. Writing the whole record would mean `ignore main.zig:42 3`
/// silently drops the condition that was already there — the user would see the
/// ignore count take effect and never learn that their condition is gone.
pub fn updateBreakpoint(self: *Self, address: u64, update: BreakpointUpdate) !void {
    if (!self.breakpoints.contains(address)) try self.setBreakpoint(address);
    const bp = self.breakpoints.getPtr(address).?;
    switch (update) {
        .condition => |text| {
            const owned = if (text) |t| try self.allocator.dupe(u8, t) else null;
            if (bp.condition) |old| self.allocator.free(old);
            bp.condition = owned;
        },
        .log_message => |text| {
            const owned = if (text) |t| try self.allocator.dupe(u8, t) else null;
            if (bp.log_message) |old| self.allocator.free(old);
            bp.log_message = owned;
        },
        .ignore_count => |count| bp.ignore_count = count,
    }
}

pub fn breakpointInfo(self: *const Self, address: u64) ?BreakpointInfo {
    const bp = self.breakpoints.get(address) orelse return null;
    return .{
        .address = bp.address,
        .condition = bp.condition,
        .hit_count = bp.hit_count,
        .ignore_count = bp.ignore_count,
        .log_message = bp.log_message,
        .temporary = bp.temporary,
    };
}

/// Remove every breakpoint, restoring the original bytes. DAP clients set
/// breakpoints by replacing the whole list for a file, so they need this.
pub fn removeAllBreakpoints(self: *Self) !void {
    var it = self.breakpoints.iterator();
    while (it.next()) |entry| {
        const bp = entry.value_ptr.*;
        if (bp.condition) |owned| self.allocator.free(owned);
        if (bp.log_message) |owned| self.allocator.free(owned);
        if (bp.enabled) self.target.writeMemory(bp.address, &.{bp.original_byte}) catch {};
    }
    self.breakpoints.clearRetainingCapacity();
}

pub fn breakpointCount(self: *const Self) usize {
    return self.breakpoints.count();
}

pub fn breakpointIterator(self: *const Self) @TypeOf(self.breakpoints).KeyIterator {
    return self.breakpoints.keyIterator();
}

// ---------------------------------------------------------------------------
// Watchpoints
// ---------------------------------------------------------------------------

/// Watch `size` bytes at `address`. Returns the slot it landed in, which is
/// what `unwatch` takes.
///
/// The debug registers are **per thread**, so the slot is programmed into every
/// live thread and into every thread born afterwards (see `waitForStop`).
/// Setting it on the current thread only is the classic version of this bug: it
/// works perfectly in a single-threaded program and never fires in any other.
pub fn setWatchpoint(
    self: *Self,
    address: u64,
    size: u8,
    kind: target_mod.Watch.Kind,
    label: []const u8,
) !u2 {
    try self.ensureAlive();
    // Same as breakpoints: nothing in a dump will ever touch this memory again.
    try self.ensureRunnable();
    const slot: u2 = blk: {
        for (self.watchpoints, 0..) |occupied, i| {
            if (occupied == null) break :blk @intCast(i);
        }
        // There are four registers and no software fallback. An error naming
        // the limit beats a watchpoint that reports success and never fires.
        return error.NoFreeWatchpointSlot;
    };

    const watch: target_mod.Watch = .{ .address = address, .size = size, .kind = kind };
    const threads_list = try self.target.threads(self.allocator);
    defer self.allocator.free(threads_list);

    for (threads_list, 0..) |tid, done| {
        self.target.setWatchpoint(tid, slot, watch) catch |err| {
            // Half-programmed is the worst outcome: the watchpoint would fire
            // on some threads and not others, which looks like a flaky bug in
            // the debuggee. Undo and report.
            for (threads_list[0..done]) |undo| self.target.setWatchpoint(undo, slot, null) catch {};
            return err;
        };
    }

    self.watchpoints[slot] = .{
        .address = address,
        .size = size,
        .kind = kind,
        .label = try self.allocator.dupe(u8, label),
    };
    return slot;
}

pub fn removeWatchpoint(self: *Self, slot: u2) !void {
    const w = self.watchpoints[slot] orelse return error.NoSuchWatchpoint;
    const threads_list = try self.target.threads(self.allocator);
    defer self.allocator.free(threads_list);
    for (threads_list) |tid| self.target.setWatchpoint(tid, slot, null) catch {};
    self.allocator.free(w.label);
    self.watchpoints[slot] = null;
}

pub fn watchpointCount(self: *const Self) usize {
    var n: usize = 0;
    for (self.watchpoints) |slot| {
        if (slot != null) n += 1;
    }
    return n;
}

/// Copy every armed slot into a thread that did not exist when they were set.
fn armWatchpoints(self: *Self, tid: u32) void {
    for (self.watchpoints, 0..) |slot, i| {
        const w = slot orelse continue;
        self.target.setWatchpoint(tid, @intCast(i), .{
            .address = w.address,
            .size = w.size,
            .kind = w.kind,
        }) catch {};
    }
}

/// An address as an offset into the module it belongs to, or null when it is not
/// expressible as one.
///
/// The two callers wrote this as `@intCast(address - base)`, which asserts twice:
/// once that the address is not below the base, and once that the difference fits
/// in 32 bits. Both hold for every module a loader actually maps, and an assertion
/// that holds "for every real input" is still a crash for the one that is not —
/// a debugger dying while answering a question about an address.
fn moduleRva(address: u64, base: u64) ?u32 {
    if (address < base) return null;
    return std.math.cast(u32, address - base);
}

test "moduleRva: refuses what it cannot express instead of asserting" {
    const testing = std.testing;
    try testing.expectEqual(@as(?u32, 0), moduleRva(0x1000, 0x1000));
    try testing.expectEqual(@as(?u32, 0x2a0), moduleRva(0x1_0000_02a0, 0x1_0000_0000));
    // Below the base: an address the module does not contain.
    try testing.expectEqual(@as(?u32, null), moduleRva(0xfff, 0x1000));
    // Further than 4 GiB above it. Not reachable from a normally mapped image,
    // which is exactly why nothing would have caught it.
    try testing.expectEqual(@as(?u32, null), moduleRva(0x2_0000_0000, 0x1_0000_0000));
    try testing.expectEqual(@as(?u32, std.math.maxInt(u32)), moduleRva(0xffff_ffff, 0));
    try testing.expectEqual(@as(?u32, null), moduleRva(0x1_0000_0000, 0));
}

/// Address and byte size of a named local in the selected frame — enough to
/// watch it. Separate from `printVariable` because a watchpoint needs the
/// storage, not the rendering.
pub fn variableLocation(
    self: *Self,
    name: []const u8,
    view: FrameView,
) !struct { address: u64, size: u32, type_index: u32 } {
    const regs = view.regs;
    // The module the *frame* is in, which is not necessarily the exe: a
    // breakpoint inside a DLL has its locals described by that DLL's .pdb.
    const module = self.moduleAt(view.pc) orelse return error.NoSymbols;
    const syms = if (module.symbols) |*s| s else return error.NoSymbols;
    const types = if (syms.types) |*t| t else return error.NoTypeInfo;
    const func = syms.functionForAddress(view.pc) orelse return error.NoFunction;
    const rva = moduleRva(view.pc, module.base) orelse return error.AddressOutsideModule;

    const locals = try syms.localsOf(func, self.allocator);
    defer self.allocator.free(locals);
    // The right name in the right scope, with no range covering this pc. Decided
    // only after every record has been tried: `appendLiveRanges` produces several
    // records per variable, and one being dead says nothing about the others.
    var out_of_range = false;
    for (locals) |local| {
        if (!std.mem.eql(u8, local.name, name)) continue;
        if (!scopeMatches(local, view)) continue;
        if (!local.isLiveAt(rva)) {
            out_of_range = true;
            continue;
        }
        // A register-resident variable has no address to watch. Saying so is
        // the honest answer; watching register-value-as-address would stop on
        // whatever unrelated memory that number points at.
        if (local.in_register) return error.VariableInRegister;
        const address = Symbols.localAddress(local, regs) orelse continue;
        const ty = types.resolve(local.type_index) orelse return error.UnknownType;
        return .{ .address = address, .size = ty.size(types), .type_index = local.type_index };
    }
    // MEASURED AGAINST `matrix` IN THE TESTEE: the variable exists — `locals`
    // lists it as unavailable — but this used to say `VariableNotFound`, and the
    // evaluator then fell through to globals and functions and answered
    // `UnknownIdentifier`. "There is no such variable" sends the user hunting
    // for a typo; the truth is "move to a line where the compiler kept it
    // alive". Worse: a *global* of the same name would have been answered while
    // the local shadows it.
    //
    // And said with a *direction* when there is one: someone stepping line by
    // line past an assignment reads "not available" as "the debugger lost it".
    // "Not yet" and "no longer" tell them which way to move — a real user asked
    // exactly this about a variable whose window closed one byte before their
    // breakpoint.
    if (out_of_range) return switch (availabilityAmong(locals, name, view, rva)) {
        .not_yet => error.NotYetAvailableHere,
        .no_longer => error.NoLongerAvailableHere,
        .gap => error.NotAvailableHere,
    };
    return error.VariableNotFound;
}

/// Which side of its live ranges an out-of-range variable's pc falls on.
pub const Availability = enum { not_yet, no_longer, gap };

/// Classify why `name` is out of range at `rva`: before its first range opens
/// (`not_yet` — the assignment is below), past its last one (`no_longer` — the
/// last use is above), or in a hole between ranges (`gap`). Only meaningful
/// once every record has already refused the pc.
fn availabilityAmong(
    locals: []const Symbols.Local,
    name: []const u8,
    view: FrameView,
    rva: u32,
) Availability {
    var first_from: ?u32 = null;
    var last_to: ?u32 = null;
    for (locals) |local| {
        if (!std.mem.eql(u8, local.name, name)) continue;
        if (!scopeMatches(local, view)) continue;
        // A record with no range is always live; if the caller still could not
        // use it, the reason is not a range and no direction can be claimed.
        const from = local.valid_from orelse return .gap;
        const to = local.valid_to orelse return .gap;
        if (first_from == null or from < first_from.?) first_from = from;
        if (last_to == null or to > last_to.?) last_to = to;
    }
    if (first_from) |from| if (rva < from) return .not_yet;
    if (last_to) |to| if (rva >= to) return .no_longer;
    return .gap;
}

/// The value of a register-held local in `view`, as a finished number.
///
/// Separate from `variableLocation` because there is nothing to locate: this is the
/// path for a variable that has no address at all, and the one that makes `print i`
/// and `break ... if i > 5` work in an optimized build. Null when the name is not a
/// live register-held local here, or when its type is not one a register can hold —
/// never a guess, since a plausible number for the wrong variable is exactly what a
/// condition would then silently act on.
fn registerLocalValue(self: *Self, name: []const u8, view: FrameView) ?Expr.Result {
    const found = self.findRegisterLocal(name, view) orelse return null;
    const local = found.local;
    const types = found.types;

    {
        const bytes, const width = registerLocalBytes(local, view.regs) orelse return null;
        const ty = types.resolve(local.type_index) orelse return null;
        const size = ty.size(types);
        if (size == 0 or size > width) return null;

        return switch (ty.kind) {
            .integer => |i| if (i.signed)
                .{ .integer = Value.readSigned128(bytes[0..size]) }
            else
                .{ .integer = @intCast(Value.readUnsigned128(bytes[0..size])) },
            .boolean => .{ .boolean = for (bytes[0..size]) |b| {
                if (b != 0) break true;
            } else false },
            .float => |f| switch (f.size) {
                4 => .{ .float = @as(f32, @bitCast(std.mem.readInt(u32, bytes[0..4], .little))) },
                8 => .{ .float = @bitCast(std.mem.readInt(u64, bytes[0..8], .little)) },
                // f16 and f80 have bit patterns worth not guessing at.
                else => null,
            },
            // A pointer and an enum tag are both machine words here, which is what
            // `.integer` means to the evaluator: `ptr.*` still refuses, because
            // dereferencing wants an address and this has none.
            .pointer, .enumeration => .{ .integer = @intCast(Value.readUnsigned128(bytes[0..size])) },
            // Aggregates do not live in one register. A record claiming otherwise is
            // one we have misread, and rendering it would invent a struct.
            else => null,
        };
    }
}

/// The raw bytes and named width of a register-held local, from whichever bank
/// holds it: the integer pipeline (masked to the sub-register CodeView named) or
/// an XMM register. One function so the two readers of it — `print` and the
/// `locals` renderer — cannot disagree about which bank a CV number belongs to.
///
/// Null for an XMM local in a frame whose `regs.xmm` is null: an outer frame's
/// XMM state is not recoverable, and the refusal is the answer.
fn registerLocalBytes(local: Symbols.Local, regs: Registers) ?struct { [16]u8, u8 } {
    if (Symbols.registerBytes(local, regs)) |bytes| {
        var wide: [16]u8 = @splat(0);
        @memcpy(wide[0..8], &bytes);
        return .{ wide, Symbols.registerWidth(local) orelse return null };
    }
    if (Symbols.xmmBytes(local, regs)) |bytes| {
        return .{ bytes, Symbols.xmmWidth(local) orelse return null };
    }
    return null;
}

/// A live, in-scope, register-held local of `view` by name, with the type table to
/// read it against.
///
/// One walk shared by the three callers that need it, on purpose: the live-range
/// test, the inline-scope test and the "is it actually in a register" test all have
/// to agree, and three copies of them would eventually not.
fn findRegisterLocal(self: *Self, name: []const u8, view: FrameView) ?struct {
    local: Symbols.Local,
    types: *const Symbols.Types,
} {
    const module = self.moduleAt(view.pc) orelse return null;
    const syms = if (module.symbols) |*s| s else return null;
    const types = if (syms.types) |*t| t else return null;
    const func = syms.functionForAddress(view.pc) orelse return null;
    const rva = moduleRva(view.pc, module.base) orelse return null;

    const locals = syms.localsOf(func, self.allocator) catch return null;
    defer self.allocator.free(locals);

    for (locals) |local| {
        if (!local.in_register) continue;
        if (!std.mem.eql(u8, local.name, name)) continue;
        if (!local.isLiveAt(rva)) continue;
        if (!scopeMatches(local, view)) continue;
        return .{ .local = local, .types = types };
    }
    return null;
}

/// Is this the whole text of one identifier, rather than an expression?
///
/// Used to decide whether `print` can take the register-local shortcut below. A
/// conservative test: anything with an operator, a dot or a bracket in it goes down
/// the ordinary evaluator, which is where it belongs.
fn isBareIdentifier(source: []const u8) bool {
    if (source.len == 0) return false;
    if (std.ascii.isDigit(source[0])) return false;
    for (source) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

test "isBareIdentifier: only a plain name takes the register shortcut" {
    const testing = std.testing;
    try testing.expect(isBareIdentifier("count"));
    try testing.expect(isBareIdentifier("_x9"));
    // Anything the evaluator has to parse must reach the evaluator: these all
    // *contain* a name, and rendering the name alone would answer a different
    // question from the one asked.
    try testing.expect(!isBareIdentifier("a.b"));
    try testing.expect(!isBareIdentifier("a + 1"));
    try testing.expect(!isBareIdentifier("ptr.*"));
    try testing.expect(!isBareIdentifier("list[0]"));
    try testing.expect(!isBareIdentifier("-x"));
    try testing.expect(!isBareIdentifier("1"));
    try testing.expect(!isBareIdentifier("1x"));
    try testing.expect(!isBareIdentifier(""));
}

/// `name: type = value` for a register-held local, or null when `source` is not
/// one.
///
/// WHY THIS EXISTS RATHER THAN LETTING THE EVALUATOR HANDLE IT: the evaluator
/// returns a `Result`, which carries no type — so an enum in a register printed as
/// `3` through `print` while `locals` showed `.blocked` for the same variable at the
/// same instruction. Two surfaces disagreeing about one value is worse than either
/// answer alone, because it makes both untrustworthy.
fn renderRegisterLocalText(
    self: *Self,
    allocator: std.mem.Allocator,
    source: []const u8,
    view: FrameView,
    echo: bool,
) ?[]const u8 {
    const found = self.findRegisterLocal(source, view) orelse return null;
    var buffer: [512]u8 = undefined;
    const rendered = self.renderRegisterLocal(found.local, found.types, view.regs, &buffer) orelse
        return null;
    if (!echo) return allocator.dupe(u8, rendered) catch null;
    const ty = found.types.resolve(found.local.type_index);
    return std.fmt.allocPrint(allocator, "{s}: {s} = {s}", .{
        source,
        if (ty) |t| t.name else "?",
        rendered,
    }) catch null;
}

/// What a watch target resolves to. Runs the full expression evaluator, so
/// `watch nested.point.x` and `watch list.items[0]` work and are watched at the
/// right *size* — the type of the thing being watched, not a guess.
///
/// A computed number is taken as a raw address (a machine word), which is what
/// `watch 0x7ff6...` means.
pub fn resolveWatchTarget(
    self: *Self,
    spec: []const u8,
    view: FrameView,
) !struct { address: u64, size: u32 } {
    const syms = self.symbolsAt(view.pc) orelse return error.NoSymbols;
    const types = if (syms.types) |*t| t else return error.NoTypeInfo;
    switch (try self.evaluateRaw(spec, view)) {
        .lvalue => |l| {
            const ty = types.resolve(l.type_index) orelse return error.UnknownType;
            return .{ .address = l.address, .size = ty.size(types) };
        },
        .integer => |n| {
            if (n < 0) return error.NotAnAddress;
            return .{ .address = @intCast(n), .size = 8 };
        },
        else => return error.NotAnAddress,
    }
}

// ---------------------------------------------------------------------------
// Threads
// ---------------------------------------------------------------------------

/// Live thread ids, in creation order. Caller owns the slice.
pub fn threads(self: *Self, allocator: std.mem.Allocator) ![]u32 {
    try self.ensureAlive();
    return self.target.threads(allocator);
}

/// Point the inspection and stepping commands at another thread.
pub fn selectThread(self: *Self, tid: u32) !void {
    const list = try self.target.threads(self.allocator);
    defer self.allocator.free(list);
    for (list) |live| {
        if (live == tid) {
            self.selected_tid = tid;
            // A frame number indexes one thread's stack; carrying it to another
            // thread would point at an unrelated frame that happens to sit at
            // the same depth.
            self.selected_frame = 0;
            return;
        }
    }
    return error.NoSuchThread;
}

/// Freeze every thread but `keep` for the duration of a single-step.
///
/// THE BUG THIS CLOSES: `setSingleStep` arms the trap flag on one thread, and
/// the debug API resumes the *process*. So while we crawled one thread
/// instruction by instruction, every other thread ran at full speed — and one
/// of them hitting a breakpoint mid-`stepLine` delivered a `.breakpoint` event
/// that the step loop read as its own, leaving the trap flag armed on a thread
/// nobody was watching.
///
/// Deliberately NOT held while running a whole callee to completion (see
/// `stepLine`): that can block on a lock another thread owns, and a frozen
/// world would turn a `next` into a hang. Single instructions cannot wait, so
/// holding it there is safe.
///
/// Best-effort by design: a thread that exits between the listing and the
/// suspend is normal, and failing the user's step over it would be worse than
/// stepping with one thread unfrozen.
///
/// NOT CLOSED, deliberately: `cont` un-patches a breakpoint, steps one
/// instruction and re-arms it with the other threads running, so a thread
/// crossing that address in the window misses the breakpoint. The same lock
/// would fix it, but here it can deadlock for real: if the patched instruction
/// is a syscall that waits on another thread, a frozen world never delivers.
fn lockWorld(self: *Self, keep: u32) void {
    if (self.world_lock == 0) {
        self.world_keep = keep;
        const list = self.target.threads(self.allocator) catch return;
        defer self.allocator.free(list);
        for (list) |tid| {
            if (tid != keep) self.target.suspendThread(tid) catch {};
        }
    }
    self.world_lock += 1;
}

fn unlockWorld(self: *Self) void {
    if (self.world_lock == 0) return;
    self.world_lock -= 1;
    if (self.world_lock != 0) return;
    // Re-listed rather than remembered: threads created while the world was
    // frozen were suspended too (see waitForStop), and threads that exited are
    // already gone. `resumeThread` ignores anything we did not suspend.
    const list = self.target.threads(self.allocator) catch return;
    defer self.allocator.free(list);
    for (list) |tid| self.target.resumeThread(tid) catch {};
}

// ---------------------------------------------------------------------------
// Execution control
// ---------------------------------------------------------------------------

/// Resume until the next interesting stop (breakpoint, exception or exit).
pub fn cont(self: *Self) !Stop {
    try self.ensureRunnable();
    if (self.exited) return .{ .exited = .{ .exit_code = 0 } };

    // Nothing to continue from yet: just collect the first event.
    if (!self.started) {
        self.started = true;
        return self.waitForStop();
    }

    // If we're sitting *on* a breakpoint, its 0xCC is still patched in. Restore
    // the real byte, execute just that one instruction, then re-arm it —
    // otherwise we'd either loop on the same breakpoint forever or skip the
    // instruction entirely. waitForStop() finishes the dance and resumes.
    if (try self.breakpointAtPc()) |addr| {
        try self.stepOverBreakpoint(addr, self.selected_tid);
        self.internal_step = true;
    }

    try self.target.resumeExecution(true);
    return self.waitForStop();
}

/// Execute exactly one machine instruction.
pub fn stepInstruction(self: *Self) !Stop {
    try self.ensureRunnable();
    if (self.exited) return .{ .exited = .{ .exit_code = 0 } };
    const tid = self.selected_tid;

    // One instruction of one thread: nothing else may move underneath us.
    self.lockWorld(tid);
    defer self.unlockWorld();

    if (try self.breakpointAtPc()) |addr| {
        // Same dance as in cont(), but here the step IS what the user wanted,
        // so internal_step stays false and waitForStop reports it.
        try self.stepOverBreakpoint(addr, self.selected_tid);
        try self.target.resumeExecution(true);
        return self.waitForStop();
    }

    try self.target.setSingleStep(tid, true);
    try self.target.resumeExecution(true);
    return self.waitForStop();
}

/// Run until `address` is reached in a frame at or shallower than `min_rsp`,
/// using a temporary breakpoint. The rsp guard is what makes this correct for
/// recursive functions: an inner call hitting the same address isn't us.
fn runToAddress(self: *Self, address: u64, min_rsp: u64) !Stop {
    return self.runToAddresses(&.{address}, min_rsp);
}

/// The same, for more than one destination: stop at whichever is reached first.
///
/// WHY MORE THAN ONE: `advance` and `until <location>` have to stop if the current
/// function returns before the line is reached. Without that second destination, a
/// line that this call never reaches — a branch not taken, a loop that exits early
/// — turns the command into "run to the end of the program", which is the one
/// answer the user did not ask for and cannot undo.
fn runToAddresses(self: *Self, targets: []const u64, min_rsp: u64) !Stop {
    std.debug.assert(targets.len <= internal_target_slots);

    // Which of them we planted, so only those come out again. One of the targets
    // may already carry a user breakpoint, and removing it would silently delete
    // something the user set.
    var planted: [internal_target_slots]bool = @splat(false);
    defer for (targets, 0..) |address, i| {
        if (planted[i]) self.removeBreakpoint(address) catch {};
    };
    for (targets, 0..) |address, i| {
        if (self.breakpoints.contains(address)) continue;
        try self.setBreakpoint(address);
        planted[i] = true;
    }

    // Saved and restored rather than just set: `stepLine` runs to an address and
    // that path can reach here again.
    const previous = self.internal_targets;
    self.internal_targets = @splat(null);
    for (targets, 0..) |address, i| self.internal_targets[i] = address;
    defer self.internal_targets = previous;

    while (true) {
        const stop = try self.cont();
        switch (stop) {
            .breakpoint => |b| {
                if (std.mem.indexOfScalar(u64, targets, b.address) == null) {
                    return stop; // a real user breakpoint
                }
                const regs = try self.registers(b.tid);
                if (regs.rsp >= min_rsp) return stop;
                // Deeper recursion level; keep going.
            },
            else => return stop,
        }
    }
}

/// Run to `address`, or to wherever the current function returns to — whichever
/// happens first. This is `advance` and `until <location>`.
///
/// The return address is the second destination for the reason in
/// `runToAddresses`. The rsp guard comes from the *caller's* frame, so a recursive
/// call passing through the same line does not count as arrival, exactly as in
/// `finish`.
pub fn advanceTo(self: *Self, address: u64) !Stop {
    try self.ensureRunnable();
    if (self.exited) return .{ .exited = .{ .exit_code = 0 } };

    const regs = try self.registers(self.selected_tid);
    // The current frame's rsp is the floor: arriving at `address` deeper than
    // here is a different invocation.
    var targets: [2]u64 = .{ address, 0 };
    var count: usize = 1;
    var min_rsp = regs.rsp;

    // A frame with no unwind information gets the destination alone. Refusing
    // outright would be worse: `advance` still does what it says, it just cannot
    // also promise to stop on return — and that is said out loud by the surface
    // through `advance_has_return_guard`.
    if (self.unwindAt(regs.rip)) |uw| {
        var ctx = unwindContext(regs);
        if (uw.step(&ctx, self.unwindReader())) |_| {
            if (ctx.rip != 0 and self.looksLikeCode(ctx.rip) and ctx.rip != address) {
                targets[1] = ctx.rip;
                count = 2;
                min_rsp = regs.rsp;
            }
        } else |_| {}
    }

    const stop = try self.runToAddresses(targets[0..count], min_rsp);
    // Same reasoning as `finish`: arriving where the debugger aimed is a step
    // completing, not a breakpoint firing. Only for our own destinations — a user
    // breakpoint hit on the way stays a breakpoint.
    switch (stop) {
        .breakpoint => |b| if (std.mem.indexOfScalar(u64, targets[0..count], b.address) != null) {
            return .{ .step = .{ .address = b.address, .tid = b.tid } };
        },
        else => {},
    }
    return stop;
}

/// How many destinations `runToAddresses` can watch at once. Two: a line and the
/// return address.
const internal_target_slots = 2;

/// `until` with no argument: like `next`, except it will not stop at a line
/// *earlier* than where it started in the same frame.
///
/// WHY IT EXISTS: `next` at the bottom of a loop lands back at the top, so walking
/// out of a loop means pressing it once per iteration — with a hundred iterations
/// that is not a workflow. This is the GDB behaviour: keep going until a line past
/// the starting point is reached, or until the frame changes.
///
/// The comparison is on addresses and not on line numbers, deliberately: a line
/// number can go backwards for code that did not loop (a `while` condition emitted
/// after the body), and forwards for a jump into an inlined body. The address of
/// the next line in the same frame is the thing that actually orders.
pub fn untilNextLine(self: *Self) !Stop {
    try self.ensureRunnable();
    if (self.exited) return .{ .exited = .{ .exit_code = 0 } };

    const start_regs = try self.registers(self.selected_tid);
    const start_rsp = start_regs.rsp;
    const start_address = start_regs.rip;

    // Bounded: a loop whose body never passes the starting address — an infinite
    // one — must give the prompt back rather than hang the debugger. The number is
    // an iteration count over source lines, not instructions, so it is generous.
    var rounds: u32 = 0;
    while (rounds < max_until_rounds) : (rounds += 1) {
        const stop = try self.stepLine(true);
        switch (stop) {
            .step => |s| {
                const regs = try self.registers(s.tid);
                // Left the frame: `until` is done either way. A shallower rsp is a
                // return, a deeper one means `next` ended up inside something
                // (a breakpoint in a callee), and neither is "still looping".
                if (regs.rsp != start_rsp) return stop;
                if (regs.rip > start_address) return stop;
            },
            // Anything else — a user breakpoint, an exception, the program
            // exiting — is a stop in its own right and is not overridden.
            else => return stop,
        }
    }
    self.note("until: gave up after {d} lines without passing 0x{x}\n", .{ max_until_rounds, start_address });
    return .{ .step = .{ .address = (try self.registers(self.selected_tid)).rip, .tid = self.selected_tid } };
}

/// The budget for `untilNextLine`. Large enough that no real loop body hits it,
/// small enough that an infinite one gives the prompt back in seconds.
const max_until_rounds: u32 = 10_000;

/// Longest possible x86-64 instruction. The architectural limit, not an estimate:
/// the decoder refuses anything longer.
const max_instruction_bytes = x86.max_length;

/// Decode the instruction at `address` in the debuggee, or null.
///
/// The shrinking read is the whole reason this is a function. `readMemory` is
/// all-or-nothing, and an instruction near the end of a mapped page cannot be read
/// fifteen bytes at a time — so a single fixed-size read reports "undecodable" for
/// the last instruction of every page, which is not a property of the instruction.
/// Eight bytes covers every `call` encoding there is, which is what the caller
/// actually asks about.
fn instructionAt(self: *Self, address: u64) ?x86.Insn {
    var buffer: [max_instruction_bytes]u8 = undefined;
    var want: usize = buffer.len;
    while (want > 0) : (want /= 2) {
        if (self.readMemory(address, buffer[0..want])) |_| {
            return x86.decode(buffer[0..want]);
        } else |_| {}
    }
    return null;
}

/// Could the qword now on top of the stack have been pushed by a `call` at
/// `call_site`? That is: does it point just past an instruction starting there?
///
/// This is the discriminator `stepLine` needs and could not otherwise have. Telling
/// a `call` from a `push` properly wants an instruction-length decoder, which this
/// project does not have — but a `call` pushes *the address immediately after
/// itself*, and that is checkable from the pc we already know without decoding
/// anything. A `push rbp` pushes a stack pointer, a spilled value, a constant; none
/// of them lands in the fifteen bytes after the instruction that pushed it, except
/// by a coincidence too narrow to construct.
///
/// Deliberately not a symbol lookup. `looksLikeCode` would accept any address in
/// any mapped image, which is most saved pointers.
fn looksLikeReturnAddressFor(call_site: u64, candidate: u64) bool {
    if (candidate <= call_site) return false;
    return candidate - call_site <= max_instruction_bytes;
}

test "looksLikeReturnAddressFor: a call's own return address, and nothing else" {
    const testing = std.testing;
    // The everyday shapes: `call rel32` is 5 bytes, `call [rip+disp]` is 6 or 7.
    try testing.expect(looksLikeReturnAddressFor(0x1400, 0x1405));
    try testing.expect(looksLikeReturnAddressFor(0x1400, 0x1407));
    // The two extremes of a legal instruction.
    try testing.expect(looksLikeReturnAddressFor(0x1400, 0x1401));
    try testing.expect(looksLikeReturnAddressFor(0x1400, 0x1400 + max_instruction_bytes));
    try testing.expect(!looksLikeReturnAddressFor(0x1400, 0x1400 + max_instruction_bytes + 1));

    // What a `push` actually leaves there. Each of these used to become a
    // breakpoint address with the whole program resumed towards it.
    try testing.expect(!looksLikeReturnAddressFor(0x1400, 0x7fff_0000_0000)); // a saved rbp
    try testing.expect(!looksLikeReturnAddressFor(0x1400, 0)); // push 0
    try testing.expect(!looksLikeReturnAddressFor(0x1400, 0x1400)); // the pc itself
    try testing.expect(!looksLikeReturnAddressFor(0x1400, 0x13ff)); // just behind it
    try testing.expect(!looksLikeReturnAddressFor(0x1400, 0x1380)); // a backward branch target

    // No wrapping at either end of the address space: `candidate - call_site` on a
    // pc of 0 must not accept an enormous address, and at maxInt there is nothing
    // above to accept at all.
    try testing.expect(!looksLikeReturnAddressFor(0, std.math.maxInt(u64)));
    try testing.expect(looksLikeReturnAddressFor(0, 1));
    try testing.expect(!looksLikeReturnAddressFor(std.math.maxInt(u64), 0));
    try testing.expect(!looksLikeReturnAddressFor(std.math.maxInt(u64), std.math.maxInt(u64)));
}

/// Step one *source line*. With `over` set, calls are executed whole
/// (`next`); otherwise we follow them in (`step`).
///
/// This is the classic algorithm: single-step instructions until the line
/// table says we're somewhere new. The subtlety is detecting that a `call`
/// just happened — at the callee's first instruction the return address is
/// sitting at the top of the stack, so we can plant a temporary breakpoint
/// there instead of single-stepping through the whole callee.
pub fn stepLine(self: *Self, over: bool) !Stop {
    try self.ensureRunnable();
    if (self.exited) return .{ .exited = .{ .exit_code = 0 } };

    const tid = self.selected_tid;
    // Held across the whole line, not re-taken per instruction: the nested
    // lock in `stepInstruction` is then a no-op, and the other threads stay
    // frozen for the duration instead of thawing between instructions.
    self.lockWorld(tid);
    defer self.unlockWorld();

    const start_regs = try self.registers(tid);
    const start_line = self.describeAddress(start_regs.rip);
    const start_func = self.functionAt(start_regs.rip);

    // Runaway guard: without it, a step into code with no line info would
    // single-step until the heat death of the universe.
    var budget: usize = 400_000;
    // Stack pointer before the instruction we're about to execute, used to
    // recognise a `call`: it is the only thing that pushes exactly 8 bytes
    // and lands on another function.
    var previous_rsp = start_regs.rsp;
    // Where the instruction we are about to execute begins. A real `call` pushes
    // the address just past itself, so this is what makes the pushed value
    // checkable — see `looksLikeReturnAddressFor`.
    var previous_rip = start_regs.rip;
    while (budget > 0) : (budget -= 1) {
        const stop = try self.stepInstruction();
        switch (stop) {
            .step => {},
            else => return stop, // exited, hit a user breakpoint, faulted...
        }

        const regs = try self.registers(tid);
        const func = self.functionAt(regs.rip);
        const rsp_before = previous_rsp;
        previous_rsp = regs.rsp;
        const rip_before = previous_rip;
        previous_rip = regs.rip;

        // Compared by address range, not by name. Names are not unique — two
        // `deinit`s from different modules, or a generic instantiated twice,
        // share one — and confusing them here makes the step logic think it
        // never left the function.
        const same_func = if (func != null and start_func != null)
            func.?.rva_start == start_func.?.rva_start
        else
            false;

        // Only a `call` that *just* executed leaves the return address at the
        // top of the stack. Testing `rsp < start_rsp` alone was wrong: it
        // stays true for every instruction inside the callee, and we'd read
        // whatever happened to be on the stack as a return address.
        //
        // Was the instruction we just executed a `call`? **Asked, not inferred.**
        //
        // This used to be `rsp went down by 8 and we are in another function`, which
        // is what a debugger has to guess when it cannot read instructions.
        // `same_func` is false whenever *either* side has no symbols, so in code with
        // no debug info the test collapsed to "rsp went down by 8" — true of every
        // `push`. Now the opcode decides, and the shape test is only the fallback for
        // an instruction the decoder will not measure.
        const entered_call = regs.rsp == rsp_before -% 8 and
            if (self.instructionAt(rip_before)) |insn| insn.kind == .call else !same_func;

        if (entered_call and (over or func == null)) {
            // Either the user asked to step over, or we'd be stepping into
            // code with no symbols (runtime internals) — run it to completion
            // instead of crawling through it.
            var buf: [8]u8 = undefined;
            self.readMemory(regs.rsp, &buf) catch continue;
            const return_address = std.mem.readInt(u64, &buf, .little);
            // The value has to be one a `call` could have pushed. Without this,
            // any `push` that happened to land in another function's range — or
            // any `push` at all in code with no symbols, where `same_func` is
            // always false — got its operand read as a return address, planted a
            // breakpoint there and resumed the whole program towards it. When the
            // operand happened to be a plausible code address, the program ran on
            // to somewhere nobody asked about and it was reported as the step
            // completing.
            if (!looksLikeReturnAddressFor(rip_before, return_address)) continue;
            // The world thaws here. The callee runs whole, and it may well
            // wait on something another thread has to deliver — a frozen world
            // would deadlock a plain `next` over a lock acquisition. The step
            // loop re-freezes as soon as we are back to single-stepping.
            const s = blk: {
                self.unlockWorld();
                defer self.lockWorld(tid);
                break :blk try self.runToAddress(return_address, regs.rsp);
            };
            switch (s) {
                .breakpoint => |b| {
                    // A breakpoint the user set inside the callee wins over
                    // finishing the step.
                    if (b.address != return_address) return s;
                },
                else => return s,
            }
            previous_rsp = (try self.registers(tid)).rsp;
            continue;
        }

        // Stop as soon as we're on a different source line with real code.
        if (self.describeAddress(regs.rip)) |line| {
            if (func == null) continue;
            const changed = if (start_line) |sl|
                line.line != sl.line or !std.mem.eql(u8, line.file, sl.file)
            else
                true;
            if (changed) return .{ .step = .{ .address = regs.rip, .tid = tid } };
        }
    }
    return error.StepBudgetExhausted;
}

// ---------------------------------------------------------------------------
// Modules
// ---------------------------------------------------------------------------

/// Register an image and read its extent out of the mapped PE headers.
///
/// The size comes from memory rather than from the file because the range has to
/// be the one the loader actually used. A module whose headers cannot be read is
/// still registered — its base and path are known — but with size 0, which means
/// no address will be attributed to it. See `Modules.Module.contains`.
fn addModule(self: *Self, base: u64, path: []const u8, is_main: bool) void {
    const size = self.imageSize(base) catch 0;
    _ = self.modules.add(base, size, path, is_main) catch return;
}

/// How far an image extends from its base, read out of the *mapped* headers.
///
/// Two formats, told apart by their magic rather than by which OS we are on —
/// the same reason `Symbols.load` sniffs: a dump of one platform can be opened
/// on the other.
///
/// WHY THIS MATTERS MORE THAN IT LOOKS: `Modules.Module.contains` claims nothing
/// when the size is zero, deliberately, so that a guessed range never attributes
/// an address to the wrong image. The consequence is that a module whose size
/// cannot be read has **no symbols at all** for lookup purposes — `forAddress`
/// returns null and every name, line and local goes with it.
///
/// FOUND ON LINUX: with only the PE reader here, every ELF module got size 0. The
/// DWARF tables were parsed, complete and correct, and the debugger still reported
/// `#0 0x11eb54e` with no function and no line, because nothing could decide which
/// module that address belonged to. The symptom pointed at the symbol reader; the
/// cause was here.
fn imageSize(self: *Self, base: u64) !u64 {
    var magic: [4]u8 = undefined;
    try self.target.readMemory(base, &magic);
    if (std.mem.eql(u8, &magic, std.elf.MAGIC)) return self.elfImageSize(base);
    return self.peImageSize(base);
}

/// The extent of a mapped ELF: the highest `p_vaddr + p_memsz` of its loadable
/// segments, relative to the base.
///
/// Read from the program headers rather than the section headers, and not only
/// because they are the ones guaranteed to be mapped: sections describe the file's
/// layout, segments describe the process's. `p_memsz` rather than `p_filesz` is
/// the same distinction — `.bss` occupies address space and no file space, and
/// stopping at `p_filesz` would leave every global in it outside the module.
fn elfImageSize(self: *Self, base: u64) !u64 {
    var header: [64]u8 = undefined;
    try self.target.readMemory(base, &header);
    if (header[4] != std.elf.ELFCLASS64) return error.NotAnElfImage;

    const e_phoff = std.mem.readInt(u64, header[32..40], .little);
    const e_phentsize = std.mem.readInt(u16, header[54..56], .little);
    const e_phnum = std.mem.readInt(u16, header[56..58], .little);
    if (e_phentsize != 56 or e_phnum == 0) return error.NotAnElfImage;

    var highest: u64 = 0;
    var i: u16 = 0;
    while (i < e_phnum) : (i += 1) {
        var entry: [56]u8 = undefined;
        try self.target.readMemory(base + e_phoff + @as(u64, i) * 56, &entry);
        const p_type = std.mem.readInt(u32, entry[0..4], .little);
        if (p_type != std.elf.PT_LOAD) continue;
        const p_vaddr = std.mem.readInt(u64, entry[16..24], .little);
        const p_memsz = std.mem.readInt(u64, entry[40..48], .little);
        // A PIE's segment addresses are relative to the base; a non-PIE's are
        // absolute. Subtracting the base handles the second and is a no-op for the
        // first only if the base is where it was linked — which is why anything
        // below the base is skipped rather than wrapped into an enormous size.
        const end = p_vaddr +| p_memsz;
        const relative = if (end > base) end - base else p_vaddr +| p_memsz;
        if (relative > highest) highest = relative;
    }
    if (highest == 0) return error.NotAnElfImage;
    return highest;
}

/// `SizeOfImage` from the optional header: DOS header → e_lfanew → PE signature
/// → optional header + 56.
fn peImageSize(self: *Self, base: u64) !u64 {
    var e_lfanew: [4]u8 = undefined;
    try self.target.readMemory(base + 0x3c, &e_lfanew);
    const pe_offset = std.mem.readInt(u32, &e_lfanew, .little);

    var signature: [4]u8 = undefined;
    try self.target.readMemory(base + pe_offset, &signature);
    if (!std.mem.eql(u8, &signature, "PE\x00\x00")) return error.NotAPeImage;

    var raw: [4]u8 = undefined;
    try self.target.readMemory(base + pe_offset + 4 + 20 + 56, &raw);
    const size = std.mem.readInt(u32, &raw, .little);
    if (size == 0) return error.NotAPeImage;
    return size;
}

/// Load a module's symbols and unwind tables, once.
///
/// Lazy on purpose. A trivial process maps thirty-odd system DLLs, and none of
/// them ships a .pdb next to it; parsing every one at load time would spend real
/// milliseconds per launch on debug info nobody asked about. `attempted` is set
/// even when both loads fail, so a module with no debug info is tried once and
/// then left alone — otherwise every `bt` through kernel32 would retry the same
/// missing file.
fn ensureLoaded(self: *Self, module: *Modules.Module) void {
    if (module.attempted) return;
    module.attempted = true;

    if (module.path.len > 0) {
        module.symbols = Symbols.load(self.allocator, self.io, module.path, module.base) catch |err| blk: {
            module.symbol_error = err;
            break :blk null;
        };
    } else {
        module.symbol_error = error.ModulePathUnknown;
    }

    // On ELF the unwind tables come from the symbol reader, which is the only
    // thing that has read the file.
    //
    // That asymmetry with `.pdata` is forced, not stylistic. A PE's exception
    // directory is reachable from the *mapped* image, so it is read from the
    // debuggee — which also makes it work for a DLL with relocations already
    // applied. `.eh_frame`'s extent, on the other hand, is only recorded in the
    // section headers, and those are not mapped at run time: there is no way to
    // learn where the section ends by looking at the process.
    if (module.symbols) |*symbols| {
        if (symbols.eh_frame) |section| {
            module.unwind = Unwind.loadEhFrame(
                self.allocator,
                module.base,
                symbols.preferred_base,
                section,
                symbols.eh_frame_vaddr,
            ) catch |err| blk: {
                module.unwind_error = err;
                break :blk null;
            };
            return;
        }
    }

    // Read from the mapped image rather than from the file: the loader has
    // already applied relocations, so this works identically for a DLL.
    module.unwind = Unwind.load(self.allocator, module.base, self.unwindReader()) catch |err| blk: {
        module.unwind_error = err;
        break :blk null;
    };
}

/// The module covering `address`, with its debug info loaded.
fn moduleAt(self: *Self, address: u64) ?*Modules.Module {
    const module = self.modules.forAddress(address) orelse return null;
    self.ensureLoaded(module);
    return module;
}

/// Symbols for whichever image `address` lives in. This is the accessor almost
/// everything should use: asking the exe's tables about a DLL address gets a
/// confident wrong answer, not a null one.
fn symbolsAt(self: *Self, address: u64) ?*Symbols {
    const module = self.moduleAt(address) orelse return null;
    return if (module.symbols) |*s| s else null;
}

/// Unwind tables for the image `address` lives in. Chosen per frame, because a
/// stack that crosses a DLL boundary needs a different `.pdata` on either side.
fn unwindAt(self: *Self, address: u64) ?*Unwind {
    const module = self.moduleAt(address) orelse return null;
    return if (module.unwind) |*u| u else null;
}

/// The exe's own symbols. Where name lookups start, and what "no debug info"
/// refers to when the REPL says it.
pub fn mainSymbols(self: *Self) ?*Symbols {
    const module = self.modules.main() orelse return null;
    self.ensureLoaded(module);
    return if (module.symbols) |*s| s else null;
}

pub fn symbolError(self: *Self) ?anyerror {
    const module = self.modules.main() orelse return null;
    self.ensureLoaded(module);
    return module.symbol_error;
}

pub fn unwindError(self: *Self) ?anyerror {
    const module = self.modules.main() orelse return null;
    self.ensureLoaded(module);
    return module.unwind_error;
}

/// Every module's symbols in turn, **exe first**, loading each on the way.
///
/// This is what the lookups that take a *name* iterate: a name carries no address
/// to pick a module with, so the only honest answer is to search all of them. It
/// is also the one place laziness gives nothing back — a name the exe does not
/// have costs one PDB attempt per DLL. Cheap in practice, since the attempt for a
/// module with no debug info fails on the missing file and is remembered.
///
/// Exe first is deliberate: a name defined in both the exe and a DLL resolves to
/// the exe's, which is what the linker did and therefore what the user means.
const SymbolWalk = struct {
    debugger: *Self,
    /// 0 = the main image, 1 = the DLLs, 2 = done.
    phase: u2 = 0,
    index: usize = 0,

    fn next(self: *SymbolWalk) ?*Symbols {
        while (self.phase < 2) {
            const modules = self.debugger.modules.all();
            if (self.index >= modules.len) {
                self.phase += 1;
                self.index = 0;
                continue;
            }
            const module = &modules[self.index];
            self.index += 1;
            if (module.is_main != (self.phase == 0)) continue;
            self.debugger.ensureLoaded(module);
            if (module.symbols) |*s| return s;
        }
        return null;
    }
};

fn symbolWalk(self: *Self) SymbolWalk {
    return .{ .debugger = self };
}

/// A function found by name, with the address it actually has in memory and the
/// image it came from. Both matter once there is more than one image: the same
/// `rva_start` means two different addresses in two modules, and adding the exe's
/// base to a DLL's rva produces an address that points at nothing.
pub const FoundFunction = struct {
    address: u64,
    name: []const u8,
    module: []const u8,
};

/// Every function whose name contains `needle`, across all modules.
pub fn findFunctions(
    self: *Self,
    allocator: std.mem.Allocator,
    needle: []const u8,
    out: *std.ArrayList(FoundFunction),
) !void {
    var scratch: std.ArrayList(Symbols.Function) = .empty;
    defer scratch.deinit(allocator);

    for (self.modules.all()) |*module| {
        self.ensureLoaded(module);
        const syms = if (module.symbols) |*s| s else continue;
        scratch.clearRetainingCapacity();
        try syms.findFunctions(needle, &scratch, allocator);
        for (scratch.items) |f| {
            try out.append(allocator, .{
                .address = module.base + f.rva_start,
                .name = f.name,
                .module = module.name(),
            });
        }
    }
}

/// One place a breakpoint for a name has to go.
///
/// A name can have several. In an optimized build a small function typically has
/// an out-of-line copy that nothing calls *and* a handful of inlined ranges that
/// are what actually runs, so a breakpoint on the name has to cover all of them —
/// that is what other debuggers mean by "breakpoint with 3 locations".
pub const Location = struct {
    address: u64,
    line: u32,
    file: ?[]const u8,
    /// Set when this location is an inlined copy rather than a real function.
    inlined_into: ?[]const u8 = null,
};

/// Every place a breakpoint on `spec` belongs.
///
/// FOUND BY THE PINNED GAP: `break add` in a ReleaseFast build reported success
/// and never fired. `add` does have a proc symbol — an out-of-line copy the linker
/// kept and nothing calls — so the lookup succeeded, the breakpoint went there,
/// and the program ran to completion past five inlined copies of the code the user
/// asked to stop in. Accepting a breakpoint that cannot fire is the worst of the
/// available answers: nothing at all was said.
pub fn resolveLocations(
    self: *Self,
    allocator: std.mem.Allocator,
    spec: []const u8,
) ![]Location {
    var out: std.ArrayList(Location) = .empty;
    errdefer out.deinit(allocator);

    // An address or a file:line names exactly one place, by construction.
    const resolved = try self.resolveLocation(spec);
    try out.append(allocator, .{
        .address = resolved.address,
        .line = resolved.line,
        .file = resolved.file,
    });
    if (self.parseAddressSpec(spec) != null or std.mem.lastIndexOfScalar(u8, spec, ':') != null)
        return out.toOwnedSlice(allocator);

    // A function name, so also every range that was inlined from it — but only the
    // ranges from the *same source file* as the function that was found.
    //
    // FOUND BY THIS FEATURE'S OWN FIRST RUN: `break add` in the test program
    // produced ten locations, nine of them inlined copies of compiler-rt's `add`
    // inside `fma` and `add_and_denorm`. Short names collide, and a breakpoint
    // planted in unrelated soft-float code because it shares a name with the
    // user's function is worse than no inline support at all.
    var walk = self.symbolWalk();
    while (walk.next()) |syms| {
        for (syms.inline_sites) |site| {
            if (!std.mem.eql(u8, site.name, spec)) continue;
            if (site.file_index >= syms.files.len) continue;
            // Compared by basename: the .pdb records the compiler's absolute path
            // for one and a possibly different spelling for the other, and the
            // question here is only "same source file".
            const site_file = std.fs.path.basename(syms.files[site.file_index]);
            if (!std.mem.eql(u8, site_file, std.fs.path.basename(resolved.file))) continue;
            const address = syms.actual_base + site.rva_start;
            // One breakpoint per *entry* to an inlined body. Consecutive ranges of
            // the same inlined call would otherwise stop several times for one
            // logical arrival.
            var already = false;
            for (out.items) |existing| {
                if (existing.address == address) already = true;
            }
            if (already) continue;
            try out.append(allocator, .{
                .address = address,
                .line = site.line,
                .file = if (syms.lineForAddress(address)) |src| src.file else null,
                .inlined_into = site.parent_name,
            });
        }
    }
    return out.toOwnedSlice(allocator);
}

/// The innermost function inlined at `address`, or null when the address is
/// ordinary code. Used to disclose that locals belong to the surrounding frame.
pub fn inlinedAt(self: *Self, address: u64) ?[]const u8 {
    const syms = self.symbolsAt(address) orelse return null;
    const site = syms.inlineSiteForAddress(address) orelse return null;
    return site.name;
}

/// Inlined ranges matching `needle`, for the `inlines` command. Mostly a window
/// into what the optimizer did, and the answer to "why did my breakpoint not
/// fire".
pub fn findInlineSites(
    self: *Self,
    allocator: std.mem.Allocator,
    needle: []const u8,
    out: *std.ArrayList(Symbols.InlineSite),
) !void {
    var walk = self.symbolWalk();
    while (walk.next()) |syms| {
        for (syms.inline_sites) |site| {
            if (needle.len > 0 and std.mem.indexOf(u8, site.name, needle) == null) continue;
            try out.append(allocator, site);
        }
    }
}

/// The loaded modules, for the `modules` command. Loading is *not* forced here:
/// listing what is mapped should not cost thirty PDB parses.
pub fn moduleList(self: *Self) []Modules.Module {
    return self.modules.all();
}

/// Memory access for the unwinder. Goes through our own `readMemory`, so the
/// 0xCC of a breakpoint planted in a prologue can never be mistaken for data.
fn unwindReader(self: *Self) Unwind.Reader {
    return .{
        .ctx = self,
        .readFn = struct {
            fn read(ctx: *anyopaque, address: u64, buffer: []u8) Unwind.ReadError!void {
                const dbg: *Self = @ptrCast(@alignCast(ctx));
                dbg.readMemory(address, buffer) catch return error.ReadFailed;
            }
        }.read,
    };
}

/// Seed an unwind context from a live thread's registers.
fn unwindContext(regs: Registers) Unwind.Context {
    var ctx: Unwind.Context = .{ .rip = regs.rip };
    ctx.set(.rax, regs.rax);
    ctx.set(.rcx, regs.rcx);
    ctx.set(.rdx, regs.rdx);
    ctx.set(.rbx, regs.rbx);
    ctx.set(.rsp, regs.rsp);
    ctx.set(.rbp, regs.rbp);
    ctx.set(.rsi, regs.rsi);
    ctx.set(.rdi, regs.rdi);
    ctx.set(.r8, regs.r8);
    ctx.set(.r9, regs.r9);
    ctx.set(.r10, regs.r10);
    ctx.set(.r11, regs.r11);
    ctx.set(.r12, regs.r12);
    ctx.set(.r13, regs.r13);
    ctx.set(.r14, regs.r14);
    ctx.set(.r15, regs.r15);
    return ctx;
}

/// Pop the current frame **without running the rest of it**: the caller's
/// registers are put back and execution is left sitting at the return address.
///
/// This is the one command here that changes what the program does rather than
/// where the debugger looks, so the rules are strict:
///
///   - It runs nothing. `finish` lets the function complete and returns its value;
///     this abandons it. Anything the rest of the function would have done —
///     assignments, frees, a `defer` — does not happen. That is the point of it and
///     also its whole danger.
///   - It refuses unless the caller's frame is reconstructed with confidence. The
///     unwinder has to produce a return address that lands in known code, and the
///     caller's rsp has to be *above* the current one — a computed rsp that goes
///     the wrong way means the unwind was wrong, and setting it would hand the
///     program a stack pointer into its own live frame.
///   - It does not fabricate a return value. `rax` is left exactly as it is, so
///     what the caller reads is whatever happened to be there. Writing a zero
///     would look like a function that returned zero, which is a lie the caller
///     cannot distinguish from a real result. Use `set` afterwards to choose one.
pub fn returnFromFrame(self: *Self) !Registers {
    try self.ensureRunnable();
    if (self.exited) return error.ProcessExited;

    // FOUND BY MEASURING, not by reasoning: in an optimized build the innermost
    // frame is very often an *inlined* body, and popping "the current frame" there
    // pops the physical one — so a user looking at `inspectMe` asked to return from
    // it and the debugger returned from `main`, silently. An inlined body has no
    // return of its own: there is no frame to pop, and the honest answer is to say
    // so by name.
    //
    // The same applies to a selected frame that is not the innermost: GDB pops
    // every frame up to the selected one, and doing that *almost* right is worse
    // than not doing it — so it is refused rather than approximated.
    const view = try self.currentFrameView();
    if (view.inlinee_id != null) return error.CannotReturnFromInlinedFrame;
    if (self.selected_frame != 0) return error.SelectedFrameIsNotInnermost;

    const regs = try self.registers(self.selected_tid);
    const uw = self.unwindAt(regs.rip) orelse return error.NoUnwindInfo;
    var ctx = unwindContext(regs);
    _ = uw.step(&ctx, self.unwindReader()) catch return error.CannotFindReturnAddress;
    if (ctx.rip == 0 or !self.looksLikeCode(ctx.rip)) return error.CannotFindReturnAddress;
    // Strictly above: equal would mean the frame was never popped, and below means
    // the unwind produced something that is not a caller at all.
    if (ctx.rsp() <= regs.rsp) return error.CannotFindReturnAddress;

    var next = regs;
    next.rip = ctx.rip;
    next.rsp = ctx.rsp();
    // The callee-saved registers as the unwind left them, and that is the whole
    // reason this is not just "set rip and rsp": a caller resuming with the
    // callee's rbp would read its own locals from the wrong place, and the
    // corruption would look like a bug in the program rather than like this
    // command.
    //
    // No `orelse` needed, and it would be wrong to add one: the context starts as a
    // copy of the current registers, so a register the unwind information says
    // nothing about keeps the value it has — which is exactly the right answer for
    // a callee-saved register, because "the callee did not save it" means "the
    // callee never changed it". Volatile registers are left alone: the caller
    // cannot rely on them either way.
    next.rbp = ctx.get(.rbp);
    next.rbx = ctx.get(.rbx);
    next.r12 = ctx.get(.r12);
    next.r13 = ctx.get(.r13);
    next.r14 = ctx.get(.r14);
    next.r15 = ctx.get(.r15);
    // Callee-saved on Windows x64 (they are not on SysV, where their value means
    // nothing to the caller anyway).
    next.rsi = ctx.get(.rsi);
    next.rdi = ctx.get(.rdi);

    try self.target.setRegisters(self.selected_tid, next);
    // The frame selection counted frames on a stack that no longer exists.
    self.selected_frame = 0;
    return try self.registers(self.selected_tid);
}

/// Run until the current function returns.
pub fn finish(self: *Self) !Stop {
    try self.ensureRunnable();
    if (self.exited) return .{ .exited = .{ .exit_code = 0 } };
    // No stop-the-world here: `finish` runs the rest of the function at full
    // speed, and that can legitimately need another thread to make progress.
    const regs = try self.registers(self.selected_tid);

    // One unwind step gives both the return address and the caller's rsp. The
    // old code read [rbp+8], which is only the return address when the prologue
    // was exactly `push rbp; mov rbp, rsp` — not true for large frames, and not
    // true at all without a frame pointer.
    const uw = self.unwindAt(regs.rip) orelse return error.NoUnwindInfo;
    var ctx = unwindContext(regs);
    _ = uw.step(&ctx, self.unwindReader()) catch return error.CannotFindReturnAddress;
    if (ctx.rip == 0 or !self.looksLikeCode(ctx.rip)) return error.CannotFindReturnAddress;

    // The caller's frame is at a higher rsp than ours, which is exactly the
    // guard runToAddress needs to ignore recursive hits below us.
    const stop = try self.runToAddress(ctx.rip, ctx.rsp());

    // Arriving at the return address is the step completing, not a breakpoint
    // being hit. Reporting it as a breakpoint said "you hit a breakpoint" about
    // an address the *debugger* chose — and to an agent driving this through a
    // tool call, that reads as one of its own breakpoints firing.
    //
    // Only when the address is the one we were heading for: a user breakpoint
    // inside the callee is a real breakpoint stop and stays one.
    switch (stop) {
        .breakpoint => |b| if (b.address == ctx.rip) {
            return .{ .step = .{ .address = b.address, .tid = b.tid } };
        },
        else => {},
    }
    return stop;
}

/// Does this address fall inside a known function? Unwinding is exact now, so
/// this is no longer the criterion for where a backtrace ends — it is the
/// sanity check that catches the cases where the unwind tables and the actual
/// stack disagree, before we plant a breakpoint on random memory.
fn looksLikeCode(self: *Self, address: u64) bool {
    if (address == 0) return false;
    // With the module list known, the first question is a stronger one than
    // symbols can answer: is this address inside any image the loader mapped? A
    // return address that is not belongs to no code at all.
    //
    // Inside a module with no .pdb — every system DLL — there is nothing to check
    // it against, and the frame is real: a backtrace from a Zig program passes
    // through kernel32 and ntdll on its way out. Cutting it there would report a
    // stack that ends where our debug info ends, which is a different claim.
    const module = self.moduleAt(address) orelse return false;
    const syms = if (module.symbols) |*s| s else return true;
    // Either test passing is enough: some real frames (std startup, inlined
    // thunks) have line info but no proc symbol of their own.
    return syms.functionForAddress(address) != null or syms.lineForAddress(address) != null;
}

pub const Frame = struct {
    address: u64,
    /// Null for frame 0, where `address` is already exact.
    is_return_address: bool,
    /// Set when this frame is a function the compiler **inlined**: there is no
    /// such frame on the machine stack, only a stretch of the enclosing function
    /// that came from this source function.
    ///
    /// It is reported anyway because the *source-level* call chain is what a
    /// person is following, and in an optimized build several links of it can be
    /// inlined. The name is the inlinee's; `line` is its own line, not the
    /// caller's; and the address is the physical one it shares with the real
    /// frame it lives in.
    inlined: ?struct {
        name: []const u8,
        line: u32,
        /// CodeView item id of the inlinee, so the locals declared in that
        /// inlined body can be told apart from the enclosing function's.
        id: u32,
    } = null,
    /// Register values **as they were in this frame**, recovered by the unwinder
    /// on its way out.
    ///
    /// This used to be computed and thrown away, and it is the whole reason
    /// `locals` and `print` could only ever answer about frame 0: resolving a
    /// stack slot needs the rbp/rsp *of that frame*, and the only ones anybody
    /// kept were the live thread's. An inlined frame carries the registers of the
    /// physical frame it lives in, because physically that is the frame it is.
    regs: Registers,
};

/// Unwind the stack through the PE exception directory.
///
/// This used to walk the rbp chain, which only works when every frame happens
/// to keep a frame pointer — true in Zig's Debug builds and false in the ones
/// people actually ship. It also needed a hand-written special case for being
/// stopped at a function's first instruction; `.pdata` describes exactly which
/// prologue steps have run, so that case is no longer special.
pub fn backtrace(self: *Self, allocator: std.mem.Allocator, max_frames: usize, tid: u32) ![]Frame {
    const regs = try self.registers(tid);

    var frames: std.ArrayList(Frame) = .empty;
    errdefer frames.deinit(allocator);
    try self.appendFrame(allocator, &frames, regs.rip, false, regs);

    var ctx = unwindContext(regs);
    const reader = self.unwindReader();
    while (frames.items.len < max_frames) {
        // The tables are picked per frame, from the module the *current* rip is
        // in. Using one image's `.pdata` for every frame is not a partial answer:
        // `Unwind.step` treats an address it has no record for as a leaf function
        // and reports `[rsp]` as the caller, so a DLL frame came back with a
        // plausible, invented parent.
        //
        // Without unwind info there is nothing honest to say beyond the frame we
        // already have. Inventing frames from the rbp chain would be worse than
        // stopping.
        const uw = self.unwindAt(ctx.rip) orelse break;
        // A false return means the frame we just produced is not trustworthy —
        // a zero return address, or a stack that stopped growing — so stop
        // before recording it.
        const more = uw.step(&ctx, reader) catch break;
        if (!more) break;
        // Kept only as a sanity check now that unwinding is exact: a return
        // address outside all known code means the .pdata and the stack
        // disagree, and printing the result would be inventing a frame.
        if (!self.looksLikeCode(ctx.rip)) break;
        try self.appendFrame(allocator, &frames, ctx.rip, true, registersFrom(ctx, regs));
    }
    return frames.toOwnedSlice(allocator);
}

/// Append one real frame, preceded by any frames the compiler inlined into it.
///
/// Order is inner-to-outer, like the rest of the backtrace: at an address where
/// `main` inlined `inspectMe` which inlined `helper`, the frames come out
/// `helper`, `inspectMe`, `main`. All three share one physical address, because
/// physically there is one frame — the other two exist only in the source.
///
/// Before this, those links were simply missing: an optimized backtrace jumped
/// from the innermost real function straight to its caller, skipping however many
/// source-level calls the optimizer had folded in. Nothing said so, which made a
/// stack look shallower than the program's own structure.
fn appendFrame(
    self: *Self,
    allocator: std.mem.Allocator,
    frames: *std.ArrayList(Frame),
    address: u64,
    is_return_address: bool,
    regs: Registers,
) !void {
    // For a return address the call instruction is just before it, so the inline
    // ranges to consult are the ones covering the call, not the byte after it.
    const lookup = if (is_return_address and address > 0) address - 1 else address;

    if (self.symbolsAt(lookup)) |syms| {
        var chain: std.ArrayList(Symbols.InlineSite) = .empty;
        defer chain.deinit(allocator);
        syms.inlineChainForAddress(lookup, &chain, allocator) catch {};
        // The chain arrives outermost-first; a backtrace reads innermost-first.
        var index = chain.items.len;
        while (index > 0) {
            index -= 1;
            const site = chain.items[index];
            try frames.append(allocator, .{
                .address = address,
                .is_return_address = is_return_address,
                .inlined = .{ .name = site.name, .line = site.line, .id = site.inlinee_id },
                .regs = regs,
            });
        }
    }

    try frames.append(allocator, .{
        .address = address,
        .is_return_address = is_return_address,
        .regs = regs,
    });
}

/// Turn an unwound context back into a full register set.
///
/// `eflags` is carried over from the live thread rather than invented: the flags
/// of a caller mid-call are not recoverable from the unwind tables, and the ones
/// this frame had are simply not recorded anywhere. Copying is not a claim that
/// they are that frame's — nothing reads them per frame — where a zero would look
/// like a measurement.
fn registersFrom(ctx: Unwind.Context, base: Registers) Registers {
    return .{
        .rip = ctx.rip,
        .rsp = ctx.get(.rsp),
        .rbp = ctx.get(.rbp),
        .rax = ctx.get(.rax),
        .rbx = ctx.get(.rbx),
        .rcx = ctx.get(.rcx),
        .rdx = ctx.get(.rdx),
        .rsi = ctx.get(.rsi),
        .rdi = ctx.get(.rdi),
        .r8 = ctx.get(.r8),
        .r9 = ctx.get(.r9),
        .r10 = ctx.get(.r10),
        .r11 = ctx.get(.r11),
        .r12 = ctx.get(.r12),
        .r13 = ctx.get(.r13),
        .r14 = ctx.get(.r14),
        .r15 = ctx.get(.r15),
        .eflags = base.eflags,
        // `xmm` stays null, deliberately — this is the per-frame trust rule.
        // The unwinder recovers the integer registers; it does not track
        // SAVE_XMM128, and the volatile XMMs are not saved anywhere at all.
        // Carrying `base.xmm` here would give every outer frame the innermost
        // code's float values under that frame's own names.
    };
}

test "registersFrom: XMM never leaks into an unwound frame" {
    // Not observable end-to-end with the current testees — in ReleaseFast every
    // callee below a float-holding frame is inlined, so there is no stop from
    // which an outer frame's XMM local can be asked for. Pinned here instead:
    // an unwound frame's register set must refuse XMM, because the live
    // thread's values under an outer frame's names are the wrong frame's data.
    var base = std.mem.zeroes(Registers);
    base.xmm = @splat(0x3ff0_0000_0000_0000); // plausible f64s, not zeroes
    var ctx = unwindContext(base);
    ctx.rip = 0x1234;
    try std.testing.expect(registersFrom(ctx, base).xmm == null);
}

/// One frame of one thread, resolved: the machine state to read it with, and the
/// address to look its symbols up at.
///
/// Every inspection command takes one of these instead of a bare thread id. That
/// is the fix for the whole family of "the debugger only knows how to look at
/// frame 0" bugs: with a thread id alone there was nothing to pass but the live
/// registers, so every answer was about the innermost frame no matter which one
/// the user had selected.
pub const FrameView = struct {
    /// Index into the backtrace this came from, inlined frames included.
    index: usize,
    regs: Registers,
    /// Where to resolve symbols, live ranges and types. For a caller frame this
    /// is the **call site**, not the return address: the byte after a call can
    /// belong to the next line, or to no line at all when the call was the last
    /// thing in the function.
    pc: u64,
    /// Set when the frame is an inlined body. Locals are then the ones declared
    /// inside that body, not the enclosing function's.
    inlinee_id: ?u32,
};

/// Resolve `(tid, index)` into a frame to inspect.
///
/// `error.NoSuchFrame` when the stack is shorter than that — never a silent
/// fallback to frame 0, which would answer a question about a frame that does
/// not exist with the innermost one's values.
pub fn frameView(self: *Self, tid: u32, index: usize) !FrameView {
    const frames = try self.backtrace(self.allocator, index + 1, tid);
    defer self.allocator.free(frames);
    if (index >= frames.len) return error.NoSuchFrame;
    const frame = frames[index];
    return .{
        .index = index,
        .regs = frame.regs,
        .pc = if (frame.is_return_address and frame.address > 0)
            frame.address - 1
        else
            frame.address,
        .inlinee_id = if (frame.inlined) |inl| inl.id else null,
    };
}

/// The frame the user is looking at: the selection, on the selected thread.
pub fn currentFrameView(self: *Self) !FrameView {
    return self.frameView(self.selected_tid, self.selected_frame);
}

/// Point the inspection commands at another frame of the selected thread.
pub fn selectFrame(self: *Self, index: usize) !void {
    _ = try self.frameView(self.selected_tid, index);
    self.selected_frame = index;
}

pub fn currentFrame(self: *const Self) usize {
    return self.selected_frame;
}

/// Is the current instruction pointer parked on one of our breakpoints?
fn breakpointAtPc(self: *Self) !?u64 {
    const regs = self.target.getRegisters(self.selected_tid) catch return null;
    if (self.breakpoints.get(regs.rip)) |bp| {
        if (bp.enabled) return bp.address;
    }
    return null;
}

/// Un-patch the breakpoint at `address`, arm single-step on `tid` and let it run
/// one instruction. waitForStop() re-arms the 0xCC when the step lands.
///
/// The thread is explicit because a conditional breakpoint that does not fire is
/// resumed from inside the event loop, before the selection has moved: arming
/// the trap flag on the previously selected thread would leave the 0xCC
/// un-patched with nothing stepping over it, and the breakpoint would be lost.
fn stepOverBreakpoint(self: *Self, address: u64, tid: u32) !void {
    const bp = self.breakpoints.get(address).?;
    try self.target.writeMemory(address, &.{bp.original_byte});
    try self.target.setSingleStep(tid, true);
    self.stepping_over = address;
}

/// Apply a breakpoint's policy. False means "keep running, transparently".
///
/// Order matters and follows GDB: the condition decides whether a hit *counts*,
/// then the ignore count consumes counted hits, then a logpoint prints and
/// carries on. Counting hits the condition rejected would make `ignore 3` mean
/// something different depending on how often the condition happened to fail.
fn shouldStop(self: *Self, address: u64, tid: u32) bool {
    // A breakpoint we planted ourselves is not up for debate. `finish` and `next`
    // head for the return site, and if the user happens to have a conditional
    // breakpoint on that line, a false condition sent execution *straight past
    // the place we were going* — `finish` then ran on to some later stop, or
    // `next` kept single-stepping until its budget ran out. Their policy still
    // governs their own breakpoint; it just cannot veto our arrival.
    //
    // Not counted as a hit of theirs either: this arrival is ours, and the hit
    // count means "times the condition held and we reported it".
    if (std.mem.indexOfScalar(?u64, &self.internal_targets, address) != null) return true;

    const bp = self.breakpoints.getPtr(address) orelse return true;

    if (bp.condition) |condition| {
        if (self.evaluateCondition(condition, tid)) |is_true| {
            if (!is_true) return false;
        } else |err| {
            // A condition that cannot be evaluated must NOT be treated as
            // false. Silently running past a breakpoint the user asked for is
            // the worst outcome available: they wait at a prompt that never
            // comes and conclude the code never runs.
            self.note("breakpoint at 0x{x}: condition '{s}' could not be evaluated ({t}); stopping anyway\n", .{
                address, condition, err,
            });
            return true;
        }
    }

    bp.hit_count +|= 1;
    if (bp.ignore_count > 0) {
        bp.ignore_count -= 1;
        return false;
    }

    if (bp.log_message) |message| {
        self.emitLogpoint(address, message, tid);
        return false;
    }
    return true;
}

/// Frame 0 of `tid`: where a breakpoint's own condition and its logpoint are
/// evaluated. Not the user's frame selection — a condition belongs to the place
/// execution actually is, and the selection is only about what is being looked
/// at afterwards.
fn innermostFrame(self: *Self, tid: u32) !FrameView {
    return self.frameView(tid, 0);
}

fn evaluateCondition(self: *Self, condition: []const u8, tid: u32) !bool {
    return switch (try self.evaluateRaw(condition, try self.innermostFrame(tid))) {
        .boolean => |b| b,
        // `break ... if count` with an integer condition: non-zero is true,
        // which is what anyone coming from C expects and costs nothing.
        .integer => |n| n != 0,
        .float => |f| f != 0,
        // A struct or a slice is not a yes/no answer. Refusing sends us down
        // the "stop and say why" path rather than guessing.
        .lvalue => error.ConditionIsNotBoolean,
    };
}

/// Expand `{expr}` in a logpoint message and queue the result.
fn emitLogpoint(self: *Self, address: u64, message: []const u8, tid: u32) void {
    self.note("logpoint 0x{x}: ", .{address});
    var rest = message;
    while (std.mem.indexOfScalar(u8, rest, '{')) |open| {
        self.log.appendSlice(self.allocator, rest[0..open]) catch {};
        const close = std.mem.indexOfScalarPos(u8, rest, open, '}') orelse {
            // An unbalanced brace is literal text, not an error: a logpoint
            // exists to print, and failing to print anything would be worse.
            rest = rest[open..];
            break;
        };
        const expression = rest[open + 1 .. close];
        const view = self.innermostFrame(tid) catch {
            self.note("<{s}: no frame>", .{rest[open + 1 .. close]});
            rest = rest[close + 1 ..];
            continue;
        };
        if (self.renderExpression(self.allocator, expression, view, false)) |text| {
            defer self.allocator.free(text);
            self.log.appendSlice(self.allocator, text) catch {};
        } else |err| {
            self.note("<{s}: {t}>", .{ expression, err });
        }
        rest = rest[close + 1 ..];
    }
    self.log.appendSlice(self.allocator, rest) catch {};
    self.log.append(self.allocator, '\n') catch {};
}

fn note(self: *Self, comptime fmt: []const u8, args: anytype) void {
    // Best-effort: losing a log line to an allocation failure must not take the
    // session with it.
    self.log.print(self.allocator, fmt, args) catch {};
}

/// Debugger-generated text (logpoints, condition failures) not yet shown.
/// Borrowed, not consumed: the caller copies or prints it and then calls
/// `clearLog`. Two steps because the buffer's memory belongs to the debugger and
/// the surfaces want to hand the slice straight to a writer.
pub fn pendingLog(self: *const Self) []const u8 {
    return self.log.items;
}

pub fn clearLog(self: *Self) void {
    self.log.clearRetainingCapacity();
}

/// Pump debug events, handling the bookkeeping ones internally, until
/// something the user should see happens.
fn waitForStop(self: *Self) !Stop {
    const stop = try self.nextStop();
    // A frame selection belongs to one stop. The stack it was made against is
    // gone, so keeping the number would leave `locals` reporting frame 3 of a
    // stack that may not have three frames — or, worse, a different frame 3.
    self.selected_frame = 0;
    // Every stop moves the selection to the thread that produced it, which is
    // what makes the single-threaded case behave exactly as it did before.
    switch (stop) {
        .entry => |e| self.selected_tid = e.tid,
        .breakpoint => |b| self.selected_tid = b.tid,
        .step => |s| self.selected_tid = s.tid,
        .watchpoint => |w| self.selected_tid = w.tid,
        .exception => |e| self.selected_tid = e.tid,
        // Deliberately *not* selected. The thread carrying an injected
        // breakpoint is Windows' own, with a stack of two frames and none of
        // them the program's; landing the user there after ^C would show them a
        // backtrace with nothing of theirs in it. The selection stays on the
        // thread they were already looking at.
        .interrupted => {},
        .exited => {},
    }
    return stop;
}

/// How long a single wait blocks before the loop looks around.
///
/// Short enough that ^C feels immediate, long enough that an idle debuggee costs
/// nothing measurable — twenty wakeups a second doing one comparison each. It is
/// not a deadline on anything: the loop goes straight back to waiting.
const poll_interval_ms: u32 = 50;

/// Ask the debuggee to stop, from another thread.
///
/// Safe to call while the debugger is blocked in a wait, which is the only time
/// it is any use. Safe to call twice: the flag collapses.
pub fn requestInterrupt(self: *Self) void {
    self.interrupt_requested.store(true, .release);
}

/// Has anyone asked us to break in? Consumes the request.
///
/// Both flags are cleared, not just the one that fired: a ^C and a `pause` that
/// arrive together are one request to stop, and leaving the other set would
/// interrupt the *next* resume for no reason anyone could trace.
fn takeInterruptRequest(self: *Self) bool {
    var asked = self.interrupt_requested.swap(false, .acquire);
    if (self.external_interrupt) |flag| {
        if (flag.swap(false, .acquire)) asked = true;
    }
    return asked;
}

fn nextStop(self: *Self) !Stop {
    // Measured across the whole resume, not per wait: `nextStop` loops over
    // events it handles internally (a condition that did not hold, a DLL
    // loading), and restarting the clock at each one would mean a busy program
    // never reaches its deadline.
    var elapsed_ms: u64 = 0;

    while (true) {
        // Whoever asked, ask the OS once and then wait for the exception like
        // any other event. Doing it here rather than in the interrupting thread
        // keeps every call about the debuggee on the thread that owns it.
        if (!self.interrupt_pending and self.takeInterruptRequest()) {
            self.interrupt_pending = true;
            // A failure here is worth reporting rather than swallowing: the user
            // asked to break in, and silently carrying on looks like the
            // keystroke was lost.
            self.target.interrupt() catch |err| {
                self.interrupt_pending = false;
                self.note("could not interrupt the debuggee: {t}\n", .{err});
            };
        }

        const maybe_event = try self.target.waitForEvent(poll_interval_ms);
        const event = maybe_event orelse {
            elapsed_ms += poll_interval_ms;
            // The deadline only applies while we are still waiting for the
            // program to do something. Once the interrupt is in flight we wait
            // for it without a limit: asking twice would inject a second thread
            // into the debuggee for no reason.
            if (!self.interrupt_pending) {
                if (self.resume_deadline_ms) |limit| {
                    if (elapsed_ms >= limit) {
                        self.interrupt_was_timeout = true;
                        self.requestInterrupt();
                    }
                }
            }
            continue;
        };

        switch (event) {
            .process_exited => |info| {
                self.exited = true;
                return .{ .exited = .{ .exit_code = info.exit_code } };
            },

            .exception => |exc| {
                const is_bp = exc.code == 0x80000003; // EXCEPTION_BREAKPOINT
                const is_step = exc.code == 0x80000004; // EXCEPTION_SINGLE_STEP

                if (is_step) {
                    // A watchpoint hit arrives as EXCEPTION_SINGLE_STEP too —
                    // there is no separate code for it — so the only way to
                    // tell one from our own stepping is Dr6. Consulted before
                    // anything else, but *after* deciding to do the re-arming
                    // below, because a watchpoint can fire in the middle of
                    // stepping off a breakpoint and that 0xCC still has to go
                    // back. Skipped entirely when nothing is watched: this is
                    // two syscalls on a path that runs once per instruction.
                    const fired: ?u2 = if (self.watchpointCount() == 0)
                        null
                    else
                        self.target.watchpointHit(exc.tid) catch null;

                    // Landed after stepping off a breakpoint: put the 0xCC back
                    // so the breakpoint survives for the next pass.
                    if (self.stepping_over) |addr| {
                        self.stepping_over = null;
                        if (self.breakpoints.get(addr)) |bp| {
                            if (bp.enabled) try self.target.writeMemory(addr, &.{INT3});
                        }
                    }
                    try self.target.setSingleStep(exc.tid, false);
                    if (fired) |slot| {
                        // Wins over whatever we were in the middle of: the user
                        // asked to be told when this memory changed, and it
                        // just did. `internal_step` is cleared so the plumbing
                        // does not resume on the next event.
                        self.internal_step = false;
                        return .{ .watchpoint = .{
                            .address = exc.address,
                            .tid = exc.tid,
                            .slot = slot,
                        } };
                    }
                    if (self.internal_step) {
                        // Plumbing for cont(): the user never asked to stop here.
                        self.internal_step = false;
                        try self.target.resumeExecution(true);
                        continue;
                    }
                    return .{ .step = .{ .address = exc.address, .tid = exc.tid } };
                }

                if (is_bp) {
                    // Ours, and asked for. Checked before everything else: the
                    // address belongs to a thread Windows injected, so it
                    // matches no breakpoint of the user's and no loader entry,
                    // and every test below it would misread it.
                    if (self.interrupt_pending) {
                        self.interrupt_pending = false;
                        const timed_out = self.interrupt_was_timeout;
                        self.interrupt_was_timeout = false;
                        // Whatever we were in the middle of is over: a `next`
                        // that gets interrupted must not resume by itself on the
                        // next event.
                        self.internal_step = false;
                        return .{ .interrupted = .{
                            .address = exc.address,
                            .tid = exc.tid,
                            .timed_out = timed_out,
                        } };
                    }
                    if (!self.loader_breakpoint_seen) {
                        // The loader's own breakpoint, not one of ours. We stop
                        // here anyway: it's the natural place to hand control
                        // to the user before the program runs.
                        self.loader_breakpoint_seen = true;
                        return .{ .entry = .{ .address = exc.address, .tid = exc.tid } };
                    }
                    // After int3 the CPU has already advanced RIP past the
                    // patched byte; rewind it so the real instruction runs.
                    const bp_address = exc.address;
                    if (self.breakpoints.contains(bp_address)) {
                        var regs = try self.target.getRegisters(exc.tid);
                        regs.rip = bp_address;
                        try self.target.setRegisters(exc.tid, regs);

                        // Conditions, ignore counts and logpoints are decided
                        // here, with the debuggee stopped and its registers
                        // already correct — the condition has to see the frame
                        // as it is at the breakpoint, not one instruction later.
                        if (!self.shouldStop(bp_address, exc.tid)) {
                            try self.stepOverBreakpoint(bp_address, exc.tid);
                            self.internal_step = true;
                            try self.target.resumeExecution(true);
                            continue;
                        }
                        // A `tbreak` goes away now that it has done its job. Done
                        // here rather than in `shouldStop` because "it stopped the
                        // program" is only true once that decision is final: a hit
                        // the condition rejected keeps the breakpoint.
                        //
                        // The 0xCC comes out with it, so the resume after this
                        // needs no step-over dance — which is also why this cannot
                        // wait until the next `cont`: by then the user may have
                        // deleted it, or set another one here.
                        if (self.breakpoints.get(bp_address)) |bp| {
                            if (bp.temporary) {
                                self.removeBreakpoint(bp_address) catch |err| {
                                    // Left in place rather than reported gone: a
                                    // breakpoint whose 0xCC is still patched in but
                                    // that the debugger has forgotten would crash
                                    // the program later with nothing to catch it.
                                    self.note(
                                        "temporary breakpoint at 0x{x} could not be removed ({t}); it stays set\n",
                                        .{ bp_address, err },
                                    );
                                };
                            }
                        }
                        return .{ .breakpoint = .{ .address = bp_address, .tid = exc.tid } };
                    }
                }

                // Not ours: report it, and let the debuggee's own handlers try.
                if (!exc.first_chance) {
                    return .{ .exception = .{
                        .address = exc.address,
                        .code = exc.code,
                        .tid = exc.tid,
                    } };
                }
                try self.target.resumeExecution(false);
                continue;
            },

            // Bookkeeping events: the backend already updated its state.
            else => {
                // A thread born while the world is frozen must be frozen too,
                // or a `step` quietly acquires a second runner. It arrives
                // stopped by the debug event itself, so suspending it now is
                // enough — it never gets a chance to run.
                if (event == .thread_created) {
                    const tid = event.thread_created.tid;
                    if (self.world_lock > 0 and tid != self.world_keep)
                        self.target.suspendThread(tid) catch {};
                    // Debug registers are per thread and start empty, so a
                    // watchpoint set before this thread existed would simply
                    // not apply to it.
                    self.armWatchpoints(tid);
                }
                if (event == .process_created) {
                    self.image_base = event.process_created.base_address;
                    // Only now do we know where the image landed, which the
                    // symbol tables need to turn RVAs into live addresses.
                    //
                    // The exe is loaded eagerly, unlike the DLLs: its symbols are
                    // wanted in essentially every session, and the REPL reports
                    // whether they were found as part of starting up.
                    //
                    // On attach there is no command line, so the path comes from
                    // the loader. Asked for only in that case: the launched path
                    // is the one the user named, and replacing it with the OS's
                    // idea of it would quietly change which .pdb gets read.
                    if (self.exe_path.len == 0) {
                        const path = self.target.mainImagePath();
                        // Copied into the registry immediately — the backend's
                        // buffer is reused by the next event.
                        self.addModule(self.image_base, path, true);
                    } else {
                        self.addModule(self.image_base, self.exe_path, true);
                    }
                    if (self.modules.main()) |module| self.ensureLoaded(module);
                }
                if (event == .module_loaded) {
                    // Registered, not parsed. The .pdb is read on the first
                    // question about an address inside this range — see
                    // `ensureLoaded`. The path is copied here because the event
                    // only borrows it until the next wait.
                    self.addModule(
                        event.module_loaded.base_address,
                        event.module_loaded.path,
                        false,
                    );
                }
                if (event == .module_unloaded) {
                    // The symbols go with it. Answering about a range that is no
                    // longer mapped is the same lie as answering from a process
                    // that has exited, and Windows reuses these addresses.
                    self.modules.remove(event.module_unloaded.base_address);
                }
                try self.target.resumeExecution(true);
                continue;
            },
        }
    }
}

// ---------------------------------------------------------------------------
// Inspection helpers (thin pass-throughs the REPL uses)
// ---------------------------------------------------------------------------

/// Refuse to answer questions about a process that is gone.
///
/// FOUND BY FUZZING: after the debuggee exited, `backtrace`, `registers` and
/// `threads` kept answering. The handles outlive the process, so Windows still
/// served a register set and the unwinder still walked a stack — and the result
/// looked exactly like a live one. That is this project's most expensive failure
/// mode: a plausible, false answer about another process's state. Worse still,
/// `watch` reported success for a watchpoint that could never fire.
fn ensureAlive(self: *const Self) !void {
    // Two different facts, and they get two different errors. After a detach the
    // program is still running — saying "the process exited" would be a confident
    // false claim about it, and the user would go looking for a crash that never
    // happened.
    if (self.detached) return error.Detached;
    if (self.exited) return error.ProcessExited;
}

pub fn registers(self: *Self, tid: u32) !Registers {
    try self.ensureAlive();
    return self.target.getRegisters(tid);
}

/// Where `point` falls inside `[start, start + len)`, or null when it does not.
///
/// FOUND BY AUDIT: the two callers spelled this as `point >= start and point <
/// start + len`, and `start + len` is u64 addition. A `mem 0xfffffffffffffff0 32`
/// — or `debug_write_memory` at the same place — overflowed it, which in a safe
/// build is a panic: the debugger dies on a question about an address instead of
/// answering it. A wrapping build would be worse, quietly patching byte zero of
/// the buffer with some unrelated breakpoint's saved byte.
fn overlapOffset(start: u64, len: usize, point: u64) ?usize {
    if (point < start) return null;
    const distance = point - start;
    if (distance >= len) return null;
    return @intCast(distance);
}

test "overlapOffset: a range at the top of the address space does not overflow" {
    const testing = std.testing;
    try testing.expectEqual(@as(?usize, 0), overlapOffset(0x1000, 16, 0x1000));
    try testing.expectEqual(@as(?usize, 15), overlapOffset(0x1000, 16, 0x100f));
    // Exclusive upper bound.
    try testing.expectEqual(@as(?usize, null), overlapOffset(0x1000, 16, 0x1010));
    try testing.expectEqual(@as(?usize, null), overlapOffset(0x1000, 16, 0xfff));
    // Zero bytes covers nothing, not "the byte at start".
    try testing.expectEqual(@as(?usize, null), overlapOffset(0x1000, 0, 0x1000));

    // The reason this function exists: `start + len` wraps here. A breakpoint at
    // the very last byte is inside the range; one at `start - 1` is not, and must
    // not be reported as offset 0 by a wrapped comparison.
    const top = std.math.maxInt(u64) - 15;
    try testing.expectEqual(@as(?usize, 15), overlapOffset(top, 16, std.math.maxInt(u64)));
    try testing.expectEqual(@as(?usize, null), overlapOffset(top, 16, top - 1));
    try testing.expectEqual(@as(?usize, 0), overlapOffset(std.math.maxInt(u64), 1, std.math.maxInt(u64)));
    // A length that reaches past the end of the address space still answers about
    // the addresses that do exist, rather than panicking about the ones that
    // do not.
    try testing.expectEqual(@as(?usize, 0), overlapOffset(std.math.maxInt(u64), 64, std.math.maxInt(u64)));
}

/// Read memory as the debuggee would see it: our 0xCC patches are an
/// implementation detail, so swap the original bytes back into the result.
pub fn readMemory(self: *Self, address: u64, buffer: []u8) !void {
    try self.ensureAlive();
    try self.target.readMemory(address, buffer);
    var it = self.breakpoints.iterator();
    while (it.next()) |entry| {
        const bp = entry.value_ptr.*;
        if (!bp.enabled) continue;
        // Saturating, not wrapping, and not plain `+`: at the top of the address
        // space `address + buffer.len` overflows, which in a safe build is a panic
        // — the debugger dying on a question about an address rather than
        // answering it. See `overlapOffset`.
        if (overlapOffset(address, buffer.len, bp.address)) |offset| {
            buffer[offset] = bp.original_byte;
        }
    }
}

/// The thread commands act on. Follows the last stop, until the user selects
/// another one explicitly.
pub fn currentThread(self: *const Self) u32 {
    return self.selected_tid;
}

// ---------------------------------------------------------------------------
// Examining memory as typed units, and searching it.
//
// The spec parsing lives here rather than in the CLI so every surface accepts the
// same `16xw`, and the reading lives here because a search has to know how to skip
// what it cannot read. What each surface does *not* share is the layout: the same
// reasoning as `disassemble`, where the core produces the data and each surface
// decides how it looks.
// ---------------------------------------------------------------------------

/// How to interpret a stretch of memory: how many items, how wide, and as what.
pub const ExamineSpec = struct {
    count: usize = 1,
    /// Bytes per item: 1, 2, 4 or 8.
    unit: u8 = 4,
    format: Format = .hex,

    pub const Format = enum { hex, signed, unsigned, char, string };

    /// Parse a GDB-style suffix: a count, a format letter and a size letter, in
    /// any order and all optional (`16xw`, `xg`, `8`, `s`).
    ///
    /// WHY ANY ORDER: this is what the muscle memory produces. `x/16xw`, `x/x16w`
    /// and `x/w16x` all mean the same thing to anyone who has typed the real one,
    /// and rejecting two of the three would be a debugger that is technically right.
    ///
    /// An unknown letter is an error rather than a default. A silent default turns
    /// `x/16z addr` into sixteen words of hex, which is *an* answer to a question
    /// nobody asked, and the user has no way to see that their letter was dropped.
    pub fn parse(text: []const u8) !ExamineSpec {
        var spec: ExamineSpec = .{};
        var seen_count = false;
        var i: usize = 0;
        while (i < text.len) {
            const c = text[i];
            if (std.ascii.isDigit(c)) {
                if (seen_count) return error.InvalidExamineSpec;
                var end = i;
                while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
                spec.count = std.fmt.parseInt(usize, text[i..end], 10) catch
                    return error.InvalidExamineSpec;
                if (spec.count == 0) return error.InvalidExamineSpec;
                seen_count = true;
                i = end;
                continue;
            }
            switch (c) {
                'x' => spec.format = .hex,
                'd' => spec.format = .signed,
                'u' => spec.format = .unsigned,
                'c' => spec.format = .char,
                's' => spec.format = .string,
                'b' => spec.unit = 1,
                'h' => spec.unit = 2,
                'w' => spec.unit = 4,
                'g' => spec.unit = 8,
                // `i` is deliberately absent: this debugger disassembles through
                // `disas`, which resolves jump targets and names them. Accepting
                // `x/i` here would be a second, worse disassembler.
                else => return error.InvalidExamineSpec,
            }
            i += 1;
        }
        // A char is a byte unless the user said otherwise, which is what makes
        // `x/8c` mean eight characters rather than eight four-byte numbers.
        if (spec.format == .char and std.mem.indexOfAny(u8, text, "whg") == null) {
            spec.unit = 1;
        }
        return spec;
    }
};

test "ExamineSpec.parse: the letters mean the same thing in any order" {
    const testing = std.testing;

    // The three orders anyone actually types.
    for ([_][]const u8{ "16xw", "x16w", "w16x" }) |text| {
        const spec = try ExamineSpec.parse(text);
        try testing.expectEqual(@as(usize, 16), spec.count);
        try testing.expectEqual(@as(u8, 4), spec.unit);
        try testing.expectEqual(ExamineSpec.Format.hex, spec.format);
    }

    // Defaults: one word of hex.
    const bare = try ExamineSpec.parse("");
    try testing.expectEqual(@as(usize, 1), bare.count);
    try testing.expectEqual(@as(u8, 4), bare.unit);

    // A char is a byte unless a width says otherwise.
    try testing.expectEqual(@as(u8, 1), (try ExamineSpec.parse("8c")).unit);
    try testing.expectEqual(@as(u8, 4), (try ExamineSpec.parse("8cw")).unit);

    // Each width letter, and the widest count that still fits the cap.
    try testing.expectEqual(@as(u8, 8), (try ExamineSpec.parse("g")).unit);
    try testing.expectEqual(@as(u8, 2), (try ExamineSpec.parse("h")).unit);
    try testing.expectEqual(@as(usize, 4096), (try ExamineSpec.parse("4096b")).count);
}

test "ExamineSpec.parse: refuses rather than defaulting" {
    const testing = std.testing;
    // An unknown letter is the one that matters: silently ignoring `z` answers a
    // question the user did not ask, with no sign that anything was dropped.
    try testing.expectError(error.InvalidExamineSpec, ExamineSpec.parse("16z"));
    try testing.expectError(error.InvalidExamineSpec, ExamineSpec.parse("q"));
    // Zero items is not a smaller request, it is a mistake.
    try testing.expectError(error.InvalidExamineSpec, ExamineSpec.parse("0x"));
    // Two counts: which one wins is a guess either way.
    try testing.expectError(error.InvalidExamineSpec, ExamineSpec.parse("4x8"));
    // Hostile widths: a count that does not fit a usize must not wrap into a small
    // one, which is exactly how a request for nothing becomes a request for four
    // billion items.
    try testing.expectError(error.InvalidExamineSpec, ExamineSpec.parse("99999999999999999999999x"));
}

/// One item read for `examine`, kept as a value plus its own address so a surface
/// can lay them out in any number of columns without recomputing anything.
pub const ExaminedItem = struct {
    address: u64,
    /// Zero-extended: the width is in the spec, and sign interpretation belongs to
    /// whoever renders it. Storing it signed here would force every surface to know
    /// which of the two it was handed.
    value: u64,
};

/// The most memory one `examine` will read. Same reasoning as `max_instructions`:
/// a request for a gigabyte is a mistake, and answering it slowly is worse than
/// refusing it quickly.
pub const max_examine_bytes: usize = 4096;

/// Read `spec.count` items of `spec.unit` bytes starting at `address`.
///
/// All-or-nothing on purpose. A partial read would have to be reported per item,
/// and a table where some rows are values and others are "unreadable" invites
/// reading the last good value as though it continued — so an unreadable range
/// fails by name and the caller says so once.
pub fn examine(
    self: *Self,
    allocator: std.mem.Allocator,
    address: u64,
    spec: ExamineSpec,
) ![]ExaminedItem {
    if (spec.unit != 1 and spec.unit != 2 and spec.unit != 4 and spec.unit != 8)
        return error.InvalidExamineSpec;
    const total = std.math.mul(usize, spec.count, spec.unit) catch return error.TooMuchMemory;
    if (total > max_examine_bytes) return error.TooMuchMemory;
    // The end of the address space is a real place: `address + total` must not wrap
    // into a small number that reads fine.
    _ = std.math.add(u64, address, total - 1) catch return error.InvalidAddress;

    const bytes = try allocator.alloc(u8, total);
    defer allocator.free(bytes);
    try self.readMemory(address, bytes);

    const items = try allocator.alloc(ExaminedItem, spec.count);
    errdefer allocator.free(items);
    for (items, 0..) |*item, index| {
        const at = index * spec.unit;
        const chunk = bytes[at .. at + spec.unit];
        item.* = .{
            .address = address + at,
            .value = switch (spec.unit) {
                1 => chunk[0],
                2 => std.mem.readInt(u16, chunk[0..2], .little),
                4 => std.mem.readInt(u32, chunk[0..4], .little),
                8 => std.mem.readInt(u64, chunk[0..8], .little),
                else => unreachable,
            },
        };
    }
    return items;
}

/// Read a NUL-terminated string, for `x/s`.
///
/// Stops at the limit and says so through the length rather than pretending the
/// string ended: a missing NUL means the pointer was wrong, and a quietly truncated
/// answer looks like a short string. Reads a byte at a time, because a string near
/// the end of a mapped page cannot be read in one block — and reporting "no string
/// here" for that would be a property of the page, not of the data.
pub fn readCString(
    self: *Self,
    allocator: std.mem.Allocator,
    address: u64,
    limit: usize,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var at = address;
    while (out.items.len < limit) : (at += 1) {
        var byte: [1]u8 = undefined;
        self.readMemory(at, &byte) catch {
            // Nothing readable at all is an error; a string that runs into an
            // unmapped page is what we have got, and it is worth showing.
            if (out.items.len == 0) return error.ReadMemoryFailed;
            break;
        };
        if (byte[0] == 0) break;
        try out.append(allocator, byte[0]);
    }
    return out.toOwnedSlice(allocator);
}

/// How many matches a search reports before it stops. A pattern that occurs
/// everywhere — a zero byte — would otherwise produce a list nobody can read.
pub const max_search_hits: usize = 256;

/// The longest search pattern. A caller's buffer, so it is a constant they can size
/// against rather than a number each surface picks for itself.
pub const max_pattern_bytes: usize = 64;

/// A search pattern as bytes. Here rather than in a surface for the same reason as
/// `ExamineSpec.parse`: the CLI and the agent surface must accept the same
/// spellings, or a pattern that works in one is a mystery in the other.
///
///   "text"        its characters, without the quotes
///   0xdeadbeef    those bytes in the order written — de ad be ef
///   1234          eight little-endian bytes, which is what a pointer looks like
///                 in memory, because "find this pointer" is the common case
///
/// The `0x` form is deliberately NOT a number: someone who writes `0xdeadbeef` is
/// looking at a hex dump, and reversing their bytes for them would find nothing and
/// look like the value is absent. A decimal number is the opposite — nobody reads
/// pointers in decimal out of a dump, so it can only have come from a value, and a
/// value in memory is little-endian.
pub fn parseSearchPattern(text: []const u8, buffer: []u8) ![]const u8 {
    if (text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"') {
        const inner = text[1 .. text.len - 1];
        if (inner.len == 0) return error.EmptyPattern;
        if (inner.len > buffer.len) return error.PatternTooLong;
        @memcpy(buffer[0..inner.len], inner);
        return buffer[0..inner.len];
    }
    if (std.mem.startsWith(u8, text, "0x")) {
        const digits = text[2..];
        // An odd number of digits has no reading that is not a guess: is `0xabc`
        // the bytes 0a bc or ab c0? Refusing says so; picking one hides it.
        if (digits.len == 0 or digits.len % 2 != 0) return error.OddDigits;
        const count = digits.len / 2;
        if (count > buffer.len) return error.PatternTooLong;
        for (0..count) |i| {
            buffer[i] = try std.fmt.parseInt(u8, digits[i * 2 ..][0..2], 16);
        }
        return buffer[0..count];
    }
    const value = try std.fmt.parseInt(u64, text, 10);
    if (buffer.len < 8) return error.PatternTooLong;
    std.mem.writeInt(u64, buffer[0..8], value, .little);
    return buffer[0..8];
}

test "parseSearchPattern: the three spellings, and what each one means in memory" {
    const testing = std.testing;
    var buffer: [max_pattern_bytes]u8 = undefined;

    // Bytes as written, not as a number: this is what a hex dump shows.
    try testing.expectEqualSlices(
        u8,
        &.{ 0xde, 0xad, 0xbe, 0xef },
        try parseSearchPattern("0xdeadbeef", &buffer),
    );
    // A decimal number is a value, so it is little-endian and eight bytes wide.
    try testing.expectEqualSlices(
        u8,
        &.{ 1, 0, 0, 0, 0, 0, 0, 0 },
        try parseSearchPattern("1", &buffer),
    );
    try testing.expectEqualSlices(u8, "hi", try parseSearchPattern("\"hi\"", &buffer));

    // Hostile: an odd digit count, an empty string, a pattern longer than the
    // buffer, and a number that does not fit.
    try testing.expectError(error.OddDigits, parseSearchPattern("0xabc", &buffer));
    try testing.expectError(error.EmptyPattern, parseSearchPattern("\"\"", &buffer));
    try testing.expectError(error.Overflow, parseSearchPattern("99999999999999999999999", &buffer));
    var tiny: [2]u8 = undefined;
    try testing.expectError(error.PatternTooLong, parseSearchPattern("\"abc\"", &tiny));
    // And eight bytes do not fit in a two-byte buffer either.
    try testing.expectError(error.PatternTooLong, parseSearchPattern("7", &tiny));
}

/// Search `[start, start + length)` for `pattern`, returning the addresses where it
/// begins.
///
/// THE RULE THAT MATTERS: an unreadable block is skipped, not fatal. A search that
/// stops at the first unmapped page has not searched — and the ranges a person
/// wants to sweep (a whole module, a heap) always contain holes. Blocks overlap by
/// `pattern.len - 1` bytes so a match that straddles a block boundary is still
/// found; without that, whether a hit is reported depends on where the reader
/// happened to cut, which is the kind of bug that makes a tool untrustworthy
/// rather than broken.
pub fn findInMemory(
    self: *Self,
    allocator: std.mem.Allocator,
    start: u64,
    length: u64,
    pattern: []const u8,
) ![]u64 {
    if (pattern.len == 0) return error.EmptyPattern;
    if (length == 0 or pattern.len > length) return error.EmptyRange;

    const block_size: usize = 4096;
    var buffer = try allocator.alloc(u8, block_size);
    defer allocator.free(buffer);

    var hits: std.ArrayList(u64) = .empty;
    errdefer hits.deinit(allocator);

    var offset: u64 = 0;
    while (offset < length and hits.items.len < max_search_hits) {
        const remaining = length - offset;
        const want: usize = @intCast(@min(@as(u64, block_size), remaining));
        const at = start + offset;
        const advance: u64 = if (want > pattern.len) want - (pattern.len - 1) else want;

        if (self.readMemory(at, buffer[0..want])) |_| {
            var search_from: usize = 0;
            while (std.mem.indexOfPos(u8, buffer[0..want], search_from, pattern)) |found| {
                // A match must lie wholly inside the requested range: the overlap
                // makes the last block read past `length` otherwise.
                if (at + found + pattern.len > start + length) break;
                try hits.append(allocator, at + found);
                if (hits.items.len >= max_search_hits) break;
                search_from = found + 1;
            }
        } else |_| {
            // Unreadable: step over the whole block rather than the overlapped
            // amount. Retrying byte by byte through an unmapped region would turn a
            // sweep of a module into millions of failing reads.
            offset += want;
            continue;
        }
        offset += advance;
    }
    return hits.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Symbol-aware helpers. All of them degrade gracefully to null when the
// debuggee has no debug info.
// ---------------------------------------------------------------------------

/// Resolve a user-supplied location: "file.zig:42", a function name, or null
/// if neither matches. Returns the address a breakpoint should go on.
pub fn resolveLocation(self: *Self, spec: []const u8) !Symbols.Resolved {
    // A `0x`-prefixed address first, and *before* the symbol check: it needs no
    // debug info at all.
    //
    // FOUND BY FUZZING: this lived only in the CLI, so `debug_set_breakpoint`
    // with a hex address failed with `FunctionNotFound` — while the tool's own
    // description promised addresses worked. A surface that documents what it
    // cannot do is worse than one that documents less.
    if (self.parseAddressSpec(spec)) |address| {
        const src = self.describeAddress(address);
        return .{
            .address = address,
            .line = if (src) |s| s.line else 0,
            .file = if (src) |s| s.file else spec,
        };
    }

    if (self.modules.main() == null) return error.NoSymbols;

    // Both lookups search every module, exe first: a function in a DLL is as
    // legitimate a breakpoint target as one in the exe, and a source file belongs
    // to whichever image was built from it.
    if (std.mem.lastIndexOfScalar(u8, spec, ':')) |colon| {
        // Careful: "C:\path\file.zig:42" also contains a drive colon, which is
        // why we search from the end.
        const file = spec[0..colon];
        const line = std.fmt.parseInt(u32, spec[colon + 1 ..], 10) catch
            return error.InvalidLocation;
        var walk = self.symbolWalk();
        while (walk.next()) |syms| {
            if (syms.addressForLine(file, line)) |resolved| return resolved;
        }
        return error.LineNotFound;
    }

    var walk = self.symbolWalk();
    const found = while (walk.next()) |syms| {
        if (syms.addressForFunction(spec)) |address| break .{ syms, address };
    } else {
        // No proc symbol with that name. In an optimized build that is the normal
        // case for a small function: it was inlined, so there is no `add` in the
        // binary to break on — only stretches of its callers that came from it.
        //
        // Breaking on the first of those is the honest best answer. It used to
        // report success and never fire, which is the worst of the three options:
        // the breakpoint was accepted, the program ran to completion, and nothing
        // said why.
        var inline_walk = self.symbolWalk();
        while (inline_walk.next()) |syms| {
            const site = syms.inlineSiteByName(spec) orelse continue;
            return .{
                .address = syms.actual_base + site.rva_start,
                .line = site.line,
                .file = if (syms.lineForAddress(syms.actual_base + site.rva_start)) |src|
                    src.file
                else
                    spec,
            };
        }
        return error.FunctionNotFound;
    };
    const syms, const func = found;
    // Stop after the prologue, where arguments and locals are live.
    const address = if (syms.functionForAddress(func)) |f| syms.skipPrologue(f) else func;
    const src = syms.lineForAddress(address);
    return .{
        .address = address,
        .line = if (src) |s| s.line else 0,
        .file = if (src) |s| s.file else spec,
    };
}

/// A `0x`-prefixed hex address, or null.
///
/// The prefix is required. A bare word like `add` is valid hex and is almost
/// certainly a function name; turning it into 0xadd would silently put the
/// breakpoint somewhere nobody asked for.
/// An address, written any of the ways a user is entitled to write one:
/// `0x1200a50`, `base`, `base+0x200a50`, `entry+0x10`.
///
/// WHY THIS EXISTS RATHER THAN JUST `parseHexAddress`: the `base+rva` form was
/// implemented in the CLI only, for `mem`. So `mem base+0x200a50` worked and
/// `break base+0x200a50` answered `FunctionNotFound` — while the CLI's own usage
/// line offers `<address>` and the test program prints its RVAs with a comment
/// saying to feed them back exactly like that. A promise the tool does not keep.
///
/// It went unnoticed on Windows because symbols make `break add` the obvious way
/// to say it. On Linux there is no DWARF reader yet, so an RVA is the *only* way
/// to name a location — and the one spelling that survives a rebuild, since
/// launched processes run with ASLR off but absolute addresses still move whenever
/// the code does.
///
/// Living here rather than in the CLI means the MCP and DAP surfaces get it too,
/// which is the same reason `parseHexAddress` was moved down here before it.
fn parseAddressSpec(self: *Self, spec: []const u8) ?u64 {
    return parseAddressWith(spec, self.image_base, self.entryPoint() catch null);
}

/// The arithmetic, with the two symbolic values passed in so it can be tested
/// without a live process behind it.
fn parseAddressWith(spec: []const u8, base: u64, entry: ?u64) ?u64 {
    if (std.mem.indexOfScalar(u8, spec, '+')) |plus| {
        const left = parseAddressAtom(spec[0..plus], base, entry) orelse return null;
        const right = parseAddressAtom(spec[plus + 1 ..], base, entry) orelse return null;
        // Saturating rather than wrapping: `base+0xffffffffffffffff` is a typo,
        // and wrapping it into a low address would plant a breakpoint somewhere
        // nobody named, and report success for it.
        return left +| right;
    }
    return parseAddressAtom(spec, base, entry);
}

fn parseAddressAtom(text: []const u8, base: u64, entry: ?u64) ?u64 {
    if (std.mem.eql(u8, text, "base")) return base;
    if (std.mem.eql(u8, text, "entry")) return entry;
    return parseHexAddress(text);
}

fn parseHexAddress(spec: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, spec, "0x") and !std.mem.startsWith(u8, spec, "0X")) return null;
    return std.fmt.parseInt(u64, spec[2..], 16) catch null;
}

test "parseHexAddress: the 0x prefix is required" {
    const testing = std.testing;
    try testing.expectEqual(@as(?u64, 0x7ff6218b0610), parseHexAddress("0x7ff6218b0610"));
    try testing.expectEqual(@as(?u64, 0x1f), parseHexAddress("0X1f"));
    try testing.expectEqual(@as(?u64, 0), parseHexAddress("0x0"));
    // `add` is valid hex and is a function name in the test programs. Reading it
    // as 0xadd would put a breakpoint somewhere nobody asked for, and the
    // breakpoint would report success.
    try testing.expectEqual(@as(?u64, null), parseHexAddress("add"));
    try testing.expectEqual(@as(?u64, null), parseHexAddress("main.zig:42"));
    try testing.expectEqual(@as(?u64, null), parseHexAddress(""));
    try testing.expectEqual(@as(?u64, null), parseHexAddress("0x"));
    try testing.expectEqual(@as(?u64, null), parseHexAddress("0xzz"));
    // Wider than 64 bits: refused, not truncated to a plausible address.
    try testing.expectEqual(@as(?u64, null), parseHexAddress("0xfffffffffffffffff"));
}

// ---------------------------------------------------------------------------
// Disassembly
//
// In the core rather than in the CLI, and that is the point: three surfaces ask this
// question — a person at the REPL, an editor's disassembly view over DAP, and an agent
// over MCP — and a decoder reachable from only one of them is a feature two thirds of
// the product does not have. The core produces the data; each surface formats it.
// ---------------------------------------------------------------------------

/// One disassembled instruction, with everything the three surfaces need between them.
pub const Instruction = struct {
    address: u64,
    /// The instruction's own bytes. Owned.
    bytes: []const u8,
    /// Mnemonic and operands, already formatted, with branch targets symbolized.
    /// Owned. `null` for an instruction that could be measured but not named.
    text: ?[]const u8,
    /// The function this instruction is *inside*, for every instruction and not only
    /// the first — so a surface can print a heading whenever the listing crosses into
    /// another function, which is the thing a reader needs to be told. Borrowed from
    /// the symbol tables, which outlive any listing.
    function: ?[]const u8,
    /// Whether this address is that function's first instruction.
    ///
    /// Separate from `function` because the two answer different questions, and
    /// collapsing them cost the CLI its function headings: with only "is this a start",
    /// a listing that begins mid-function never names the function it is in.
    starts_function: bool,
    /// Source position, when there is line info for this address. An editor shows it
    /// alongside the machine code, which is the whole value of a disassembly view.
    line: ?Symbols.SourceLine,
};

/// Free what `disassemble` allocated.
pub fn freeInstructions(allocator: std.mem.Allocator, list: []const Instruction) void {
    for (list) |insn| {
        allocator.free(insn.bytes);
        if (insn.text) |owned| allocator.free(owned);
    }
    allocator.free(list);
}

/// The most instructions one request may produce.
///
/// A count arrives from a command line, a JSON-RPC field or a DAP request — all user
/// input — and an unbounded one is a listing nobody asked for and a wait nobody can
/// interrupt.
pub const max_instructions = 4096;

/// Names an address as `function` or `function+0x1f`, for the symbolizer.
///
/// The buffer lives in the struct because `x86.Symbolizer` borrows what it returns:
/// the printer writes it out immediately, so this path needs no allocator — and on the
/// paths that call it there is not always one to hand.
const InstructionSymbolizer = struct {
    debugger: *Self,
    buffer: [512]u8 = undefined,

    fn name(ctx: *anyopaque, address: u64) ?[]const u8 {
        const self: *InstructionSymbolizer = @ptrCast(@alignCast(ctx));
        const found = self.debugger.symbolAt(address) orelse return null;
        if (address == found.start) return found.name;
        // The offset is what makes a branch target readable: every jump inside a
        // function lands mid-function, and a bare name for all of them says nothing
        // about where.
        return std.fmt.bufPrint(&self.buffer, "{s}+0x{x}", .{
            found.name,
            address - found.start,
        }) catch found.name;
    }

    fn interface(self: *InstructionSymbolizer) x86.Symbolizer {
        return .{ .ctx = self, .nameFn = name };
    }
};

/// Decode `count` instructions starting at `start`.
///
/// Stops early — returning fewer than asked — at the first address that cannot be read
/// or cannot be decoded. Both are honest ends to a listing: a guessed length would
/// make every instruction after it decode from the middle of the previous one, which
/// is the failure mode `x86.zig`'s header is built around.
pub fn disassemble(
    self: *Self,
    allocator: std.mem.Allocator,
    start: u64,
    count: usize,
) ![]Instruction {
    try self.ensureAlive();
    var out: std.ArrayList(Instruction) = .empty;
    errdefer {
        for (out.items) |insn| {
            allocator.free(insn.bytes);
            if (insn.text) |owned| allocator.free(owned);
        }
        out.deinit(allocator);
    }

    var symbolizer: InstructionSymbolizer = .{ .debugger = self };
    var address = start;
    var produced: usize = 0;
    while (produced < @min(count, max_instructions)) : (produced += 1) {
        var buffer: [x86.max_length]u8 = undefined;
        const bytes = self.readCode(address, &buffer) orelse break;
        const insn = x86.decodeAt(bytes, address) orelse break;

        var text_buffer: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&text_buffer);
        const text: ?[]const u8 = if (x86.writeInsn(&writer, insn, symbolizer.interface()))
            try allocator.dupe(u8, writer.buffered())
        else |_|
            null;
        errdefer if (text) |owned| allocator.free(owned);

        const found = self.symbolAt(address);
        try out.append(allocator, .{
            .address = address,
            .bytes = try allocator.dupe(u8, bytes[0..insn.length]),
            .text = text,
            .function = if (found) |f| f.name else null,
            .starts_function = found != null and found.?.start == address,
            .line = self.describeAddress(address),
        });
        address += insn.length;
    }
    return out.toOwnedSlice(allocator);
}

/// Decode a window *around* `address`: `before` instructions of context, then
/// `address` itself, then the rest.
///
/// WHY THIS IS NOT JUST `disassemble(address - something)`. x86 instructions are
/// variable length, so there is no way to step backwards through them — starting a few
/// bytes early lands mid-instruction and decodes a stream of plausible garbage that
/// happens to resynchronise eventually. An editor's disassembly view asks for exactly
/// this, though (a negative `instructionOffset`), so the honest way to answer is to
/// start from a point known to *be* an instruction boundary — the beginning of the
/// containing function — and walk forward.
///
/// With no function to anchor on there is no such point, and this says so by returning
/// a list that simply starts at `address`. Fewer instructions of context, never
/// invented ones.
pub fn disassembleAround(
    self: *Self,
    allocator: std.mem.Allocator,
    address: u64,
    before: usize,
    count: usize,
) ![]Instruction {
    if (before == 0) return self.disassemble(allocator, address, count);

    const anchor = if (self.symbolAt(address)) |found| found.start else address;
    if (anchor >= address) return self.disassemble(allocator, address, count);

    // Everything from the function's start up to and including the target, so the
    // instruction boundaries are known rather than guessed.
    const lead = try self.disassemble(allocator, anchor, max_instructions);
    defer freeInstructions(allocator, lead);

    var index_of_target: ?usize = null;
    for (lead, 0..) |insn, i| {
        if (insn.address == address) {
            index_of_target = i;
            break;
        }
    }
    // The walk forward never landed on `address`, which means it is not an instruction
    // boundary in this function at all. Starting there anyway is still the caller's
    // question; inventing a boundary is not an option.
    const target = index_of_target orelse return self.disassemble(allocator, address, count);

    const first = target - @min(target, before);
    return self.disassemble(allocator, lead[first].address, count);
}

/// Read up to fifteen bytes of code, shrinking on failure.
///
/// `readMemory` is all-or-nothing, so one fixed-size read fails for the last
/// instruction before an unmapped page — which is not a property of the instruction,
/// and would end a listing early for a reason that has nothing to do with the code.
fn readCode(self: *Self, address: u64, buffer: *[x86.max_length]u8) ?[]const u8 {
    var want: usize = buffer.len;
    while (want > 0) : (want /= 2) {
        if (self.readMemory(address, buffer[0..want])) |_| return buffer[0..want] else |_| {}
    }
    return null;
}

/// Locals and parameters visible at `address`, with their live values already
/// formatted. Caller owns the returned slice and its strings (arena-friendly).
pub const RenderedLocal = struct {
    name: []const u8,
    type_name: []const u8,
    value: []const u8,
    address: u64,
    /// Carried so a caller can go one level down into it. The rendered text is
    /// enough for a terminal and not enough for a tree: without the type there
    /// is no way to ask what the fields of this value are.
    type_index: u32 = 0,
};

/// Locals visible in `view`, rendered.
///
/// The view is what makes this answer about the frame the user selected. It used
/// to take a bare `(address, tid)` and read the live thread's registers, so a
/// stack slot of frame 3 was resolved against frame 0's rbp — a plausible number
/// read out of the wrong frame, which is exactly the kind of confident-and-wrong
/// answer that sends someone after the wrong bug.
pub fn localsIn(
    self: *Self,
    allocator: std.mem.Allocator,
    view: FrameView,
) ![]RenderedLocal {
    const address = view.pc;
    const module = self.moduleAt(address) orelse return error.NoSymbols;
    const syms = if (module.symbols) |*s| s else return error.NoSymbols;
    const types = if (syms.types) |*t| t else return error.NoTypeInfo;
    const func = syms.functionForAddress(address) orelse return error.NoFunction;

    const locals = try syms.localsOf(func, allocator);
    defer allocator.free(locals);
    const regs = view.regs;
    // Relative to the module the address is in, not to the exe. Against the wrong
    // base this is a wild number, and `isLiveAt` then answers with confidence
    // about a range it knows nothing about.
    const rva = moduleRva(address, module.base) orelse return error.AddressOutsideModule;

    var out: std.ArrayList(RenderedLocal) = .empty;
    errdefer out.deinit(allocator);

    // A variable can have several location records (memory here, a register
    // there). Report each name once, preferring the memory location because
    // that is the one we can actually format.
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);

    for (locals) |local| {
        // Outside every range the debug info gives for this variable.
        //
        // It is **reported**, not dropped. The compiler is saying "the value is
        // not at this location right now" — it moved to a register, or the slot
        // has not been filled yet — and reading the slot anyway is reading a
        // place we were told not to. But a variable that is right there in the
        // source and simply missing from the list is its own kind of wrong
        // answer: the user is left guessing whether the debugger lost it, the
        // optimizer removed it, or they misread the scope.
        //
        // Emitted only once, and only if no other record covers the pc — a
        // variable with a memory range and a register range has two entries
        // here, and one of them being out of range is normal.
        if (!local.isLiveAt(rva)) {
            if (!scopeMatches(local, view)) continue;
            if (seen.contains(local.name)) continue;
            var covered_elsewhere = false;
            for (locals) |other| {
                if (!std.mem.eql(u8, other.name, local.name)) continue;
                if (scopeMatches(other, view) and other.isLiveAt(rva)) covered_elsewhere = true;
            }
            if (covered_elsewhere) continue;
            try seen.put(allocator, local.name, {});
            const unavailable_type = types.resolve(local.type_index);
            // With a direction when the ranges give one: "not yet" means the
            // assignment is below, "no longer" that the last use is above. A
            // bare "not available" reads as "the debugger lost it" to someone
            // who just stepped past the assignment.
            const message: []const u8 = switch (availabilityAmong(locals, local.name, view, rva)) {
                .not_yet => "<not yet available: assigned below this instruction>",
                .no_longer => "<no longer available: last use is above this instruction>",
                .gap => "<not available at this instruction>",
            };
            try out.append(allocator, .{
                .name = try allocator.dupe(u8, local.name),
                .type_name = if (unavailable_type) |t| try allocator.dupe(u8, t.name) else "?",
                .value = try allocator.dupe(u8, message),
                .address = 0,
                .type_index = local.type_index,
            });
            continue;
        }
        // Scope. An inlined body's variables sit in the caller's frame, so
        // without this a real frame listed the inlinee's locals as its own and
        // an inlined frame listed the caller's — both under a function name the
        // variables do not belong to.
        if (!scopeMatches(local, view)) continue;
        if (local.in_register) {
            var has_memory_location = false;
            for (locals) |other| {
                if (other.in_register or !other.isLiveAt(rva)) continue;
                if (!scopeMatches(other, view)) continue;
                if (std.mem.eql(u8, other.name, local.name)) has_memory_location = true;
            }
            if (has_memory_location) continue;
        }
        if (seen.contains(local.name)) continue;
        try seen.put(allocator, local.name, {});

        const ty = types.resolve(local.type_index);

        if (local.in_register) {
            // There is no address for it — reading one would show whatever happens
            // to be at register-value-as-address — but there is a *value*, and the
            // frame's registers are right here.
            //
            // FOUND BY AUDIT: this printed `<held in a register>` unconditionally
            // while holding everything needed to render the value. In a Debug build
            // that is a rare case; in the ReleaseFast builds this debugger exists to
            // handle, it is where most locals live, so `locals` was mostly a list of
            // names. `address` stays 0: there is still nothing to watch or write, and
            // claiming otherwise would point `set` and `watch` at a made-up address.
            var register_buffer: [512]u8 = undefined;
            const rendered = self.renderRegisterLocal(local, types, regs, &register_buffer);
            try out.append(allocator, .{
                .name = try allocator.dupe(u8, local.name),
                .type_name = if (ty) |t| try allocator.dupe(u8, t.name) else "?",
                .value = try allocator.dupe(u8, rendered orelse "<held in a register>"),
                .address = 0,
                .type_index = local.type_index,
            });
            continue;
        }

        const local_address = Symbols.localAddress(local, regs) orelse continue;

        var buffer: [512]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        Value.format(self.valueContext(types), &writer, local_address, local.type_index, 0) catch {
            // A local can legitimately be unreadable: it may live in a
            // register, or not be initialised yet this early in the frame.
            // Say so instead of failing the whole listing.
            writer = .fixed(&buffer);
            writer.writeAll("<unavailable>") catch {};
        };

        try out.append(allocator, .{
            .name = try allocator.dupe(u8, local.name),
            .type_name = if (ty) |t| try allocator.dupe(u8, t.name) else "?",
            .value = try allocator.dupe(u8, writer.buffered()),
            .address = local_address,
            .type_index = local.type_index,
        });
    }
    return out.toOwnedSlice(allocator);
}

/// Does this variable belong to the frame being looked at?
///
/// Both sides are the CodeView item id of an inlined body, or null for the
/// physical function. Comparing ids rather than "is this frame inlined at all"
/// matters when one function inlines two different ones: the ranges overlap in
/// the parent, and only the id says which body a variable was written in.
fn scopeMatches(local: Symbols.Local, view: FrameView) bool {
    const want = view.inlinee_id orelse return local.inlinee_id == null;
    const got = local.inlinee_id orelse return false;
    return want == got;
}

/// Evaluate an expression in the selected frame and render the result.
///
/// This replaces what `print` used to be — a name lookup, and nothing else.
/// The result is rendered by `Value.format` whenever it still lives in the
/// debuggee, so field accesses and indexing inherit the Zig-aware rendering for
/// free: `nested.point` prints as `.{ .x = 1, .y = 2 }`, not as a hex dump.
pub fn evaluateExpression(
    self: *Self,
    allocator: std.mem.Allocator,
    source: []const u8,
    view: FrameView,
) ![]const u8 {
    return self.renderExpression(allocator, source, view, true);
}

/// `echo` controls whether the expression itself is repeated in front of the
/// result. `print` wants it; a logpoint does not — `"i={i}"` should expand to
/// `i=3`, not to `i=i: i32 = 3`.
fn renderExpression(
    self: *Self,
    allocator: std.mem.Allocator,
    source: []const u8,
    view: FrameView,
    echo: bool,
) ![]const u8 {
    const types = try self.typesForFrame(view);

    // A bare name that is a register-held local: rendered with its type, by the same
    // path `locals` uses. Taken before the evaluator, which would reduce it to a
    // typeless number — see `renderRegisterLocalText`. A name with storage never
    // reaches this: `findRegisterLocal` only matches `in_register` records.
    if (isBareIdentifier(source)) {
        try self.ensureAlive();
        if (self.renderRegisterLocalText(allocator, source, view, echo)) |text| return text;
    }

    const result = try self.evaluateRaw(source, view);

    // Allocating rather than a fixed buffer: with 1024 bytes, echoing a long
    // expression exhausted the buffer before the value was written and the
    // whole thing failed with `WriteFailed` — a valid expression rejected for
    // being long, reported with an error that explains nothing.
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    defer allocating.deinit();
    const writer = &allocating.writer;

    // Echo what was asked. For a plain name this reproduces the familiar
    // `name: type = value`; for a computed expression it is the only way to tell
    // which of several `print`s a number belongs to. Long ones are cut: the echo
    // is there to identify the answer, not to repeat the question.
    if (echo) {
        const max_echo = 120;
        if (source.len > max_echo) {
            try writer.print("{s}...", .{source[0..max_echo]});
        } else {
            try writer.print("{s}", .{source});
        }
    }
    switch (result) {
        .lvalue => |l| {
            const ty = types.resolve(l.type_index);
            if (echo) {
                if (ty) |t| try writer.print(": {s} = ", .{t.name}) else try writer.writeAll(" = ");
            }
            Value.format(self.valueContext(types), writer, l.address, l.type_index, 0) catch
                try writer.writeAll("<unreadable>");
        },
        // A computed value has no debug-info type to name. Integers get a hex
        // form alongside the decimal one because half of what gets computed in
        // a debugger is an address.
        .integer, .float, .boolean => {
            if (echo) try writer.writeAll(" = ");
            switch (result) {
                // Integers get a hex form alongside the decimal one because half
                // of what gets computed in a debugger is an address.
                .integer => |n| if (n > 9)
                    try writer.print("{d} (0x{x})", .{ n, n })
                else
                    try writer.print("{d}", .{n}),
                .float => |f| try writer.print("{d}", .{f}),
                .boolean => |b| try writer.writeAll(if (b) "true" else "false"),
                .lvalue => unreachable,
            }
        },
    }
    return allocating.toOwnedSlice();
}

/// The type table an expression in this frame is resolved against.
///
/// It has to be the **current frame's module**: a type index is an index into one
/// image's TPI stream, so rendering a DLL's local against the exe's table would
/// name an unrelated type and print a value that looks perfectly reasonable. That
/// is also why the name resolver only takes globals from this module.
///
/// When the frame's module has no debug info — sitting at the loader breakpoint
/// inside ntdll, or anywhere in a system DLL — the exe's table is used instead.
/// That is safe rather than sloppy: with no symbols for the frame there are no
/// locals and no globals to resolve, so nothing carrying a type index can be
/// produced, and the fallback exists only so `print 1 + 1` still answers instead
/// of failing with `NoSymbols` at the loader entry.
fn typesForFrame(self: *Self, view: FrameView) !*const Symbols.Types {
    if (self.symbolsAt(view.pc)) |syms| {
        if (syms.types) |*t| return t;
    }
    const syms = self.mainSymbols() orelse return error.NoSymbols;
    return if (syms.types) |*t| t else error.NoTypeInfo;
}

/// Evaluate without rendering. Shared by `print` and by the watchpoint
/// resolver, which needs the address rather than the text.
fn evaluateRaw(self: *Self, source: []const u8, view: FrameView) !Expr.Result {
    // Guarded even though a pure `1 + 1` needs no process: after the debuggee
    // exits, looking up a local fails, the resolver falls through to globals and
    // then to function names, and the answer comes back `UnknownIdentifier` —
    // "there is no such variable", when the truth is "there is no such process".
    // Losing post-mortem arithmetic is a fair price for not saying that.
    try self.ensureAlive();
    const types = try self.typesForFrame(view);
    var resolver: NameResolver = .{ .debugger = self, .view = view };
    return Expr.evaluate(.{
        .types = types,
        .read = readForValue,
        .read_ctx = self,
        .lookup = NameResolver.lookup,
        .lookup_ctx = &resolver,
    }, source);
}

/// Identifier resolution policy: locals of the selected frame, then statics,
/// then function names. Locals first because an inner name shadows an outer one
/// — answering with the global when a local of the same name exists would be
/// quietly wrong.
const NameResolver = struct {
    debugger: *Self,
    view: FrameView,

    fn lookup(ctx: *anyopaque, name: []const u8) ?Expr.Symbol {
        const self: *NameResolver = @ptrCast(@alignCast(ctx));
        const dbg = self.debugger;

        var local_out_of_range: ?Expr.Symbol.Unavailable = null;
        if (dbg.variableLocation(name, self.view)) |location| {
            return .{ .storage = .{
                .address = location.address,
                .type_index = location.type_index,
            } };
        } else |err| {
            // Remembered, not returned yet: the same variable can be dead in its
            // memory records and alive in a register one, and the register path
            // below answers for that case.
            switch (err) {
                error.NotYetAvailableHere => local_out_of_range = .not_yet,
                error.NoLongerAvailableHere => local_out_of_range = .no_longer,
                error.NotAvailableHere => local_out_of_range = .gap,
                else => {},
            }
        }

        // A local the compiler put in a register: no address, but a value. Tried
        // before globals, for the same reason locals are — an inner name shadows an
        // outer one whether or not it happens to have storage.
        if (dbg.registerLocalValue(name, self.view)) |value| return .{ .computed = value };

        // A local of this function whose every range excludes this pc. Said by
        // name, and — the part that matters as much — **not** allowed to fall
        // through: a global with the same name would be answered while the local
        // shadows it, which is a plausible value for the wrong variable.
        if (local_out_of_range) |side| return .{ .unavailable = side };

        const pc = self.view.pc;
        // Globals from **this frame's module only**. A global in another image is
        // findable, but its `type_index` indexes that image's TPI stream, and the
        // caller renders with this one's: the value would come out as some
        // unrelated type, formatted without complaint. A name that cannot be
        // resolved honestly is better left unresolved.
        if (dbg.symbolsAt(pc)) |syms| {
            if (syms.globalByName(name)) |global| {
                return .{ .storage = .{
                    .address = syms.globalAddress(global),
                    .type_index = global.type_index,
                } };
            }
        }
        // A function has an address and no value. Reporting the address is
        // useful (`break` takes it, and it appears in backtraces); pretending it
        // has a readable value would not be. Addresses carry no type index, so
        // this one *can* safely search every module.
        var walk = dbg.symbolWalk();
        while (walk.next()) |syms| {
            if (syms.addressForFunction(name)) |address| return .{ .address = address };
        }
        return null;
    }
};

fn readForValue(ctx: *anyopaque, address: u64, buffer: []u8) anyerror!void {
    const dbg: *Self = @ptrCast(@alignCast(ctx));
    return dbg.readMemory(address, buffer);
}

/// Format a single named variable in the current frame. Kept for `locals`-style
/// callers that want the `name: type = value` shape.
pub fn printVariable(
    self: *Self,
    allocator: std.mem.Allocator,
    name: []const u8,
    view: FrameView,
) ![]const u8 {
    const locals = try self.localsIn(allocator, view);
    defer freeLocals(allocator, locals);
    for (locals) |local| {
        if (std.mem.eql(u8, local.name, name))
            return std.fmt.allocPrint(allocator, "{s}: {s} = {s}", .{
                local.name,
                local.type_name,
                local.value,
            });
    }
    return error.VariableNotFound;
}

// ---------------------------------------------------------------------------
// Writing. Everything above this line only reads the debuggee; everything below
// changes it, which is a different kind of promise and worth keeping together.
//
// The rule for all of it: **refuse rather than approximate**. A write that
// silently truncates, or that lands on a type it does not understand, corrupts
// the program being debugged and then lies about having done what was asked.
// That is worse than any refusal, because the damage shows up later and
// somewhere else.
// ---------------------------------------------------------------------------

/// What a write actually did, so the caller can report it rather than assume.
pub const Written = struct {
    address: u64,
    bytes: u32,
    /// The value as the debugger now reads it back. Not the text that was
    /// typed: a round trip through the debuggee is the only proof the write
    /// landed, and it is what catches a store to unwritable memory that the OS
    /// reported as success.
    rendered: []const u8,
};

/// Assign to a variable, field or element named by an expression.
///
/// The expression is evaluated for its **address**, not its value, so anything
/// the reader understands can be written to: `count`, `nested.point.x`,
/// `list.items[2]`, `ptr.*`.
pub fn writeExpression(
    self: *Self,
    allocator: std.mem.Allocator,
    target: []const u8,
    value_text: []const u8,
    view: FrameView,
) !Written {
    const types = try self.typesForFrame(view);
    const lvalue = switch (try self.evaluateRaw(target, view)) {
        .lvalue => |l| l,
        // A computed number has no storage. `set a + b = 3` is not a mistake
        // worth guessing at, and picking one of the operands would be a guess.
        else => return error.NotAssignable,
    };
    const ty = types.resolve(lvalue.type_index) orelse return error.UnknownType;

    var buffer: [16]u8 = undefined;
    const bytes = try encodeValue(ty, types, value_text, &buffer);
    try self.writeMemoryRaw(lvalue.address, bytes);

    // Read back through the ordinary rendering path. If the store did not take
    // — read-only memory the OS accepted the write to, a page that changed
    // under us — this is what notices.
    var render_buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&render_buffer);
    Value.format(self.valueContext(types), &writer, lvalue.address, lvalue.type_index, 0) catch
        return error.WroteButCannotReadBack;

    return .{
        .address = lvalue.address,
        .bytes = @intCast(bytes.len),
        .rendered = try allocator.dupe(u8, writer.buffered()),
    };
}

/// Turn the text the user typed into the bytes this type is stored as.
///
/// Every path here either produces exactly the right width or fails by name.
/// The one thing it must never do is write a value the type cannot hold: a
/// `300` stored into an `i8` is not 300, and a debugger that accepts it has
/// changed the program to something the user did not ask for.
fn encodeValue(
    ty: Symbols.Types.Type,
    types: *const Symbols.Types,
    text: []const u8,
    buffer: *[16]u8,
) ![]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return error.EmptyValue;

    switch (ty.kind) {
        .boolean => |b| {
            const on = std.mem.eql(u8, trimmed, "true") or std.mem.eql(u8, trimmed, "1");
            const off = std.mem.eql(u8, trimmed, "false") or std.mem.eql(u8, trimmed, "0");
            if (!on and !off) return error.NotABoolean;
            const size = @min(b.size, buffer.len);
            if (size == 0) return error.UnsupportedWidth;
            @memset(buffer[0..size], 0);
            buffer[0] = if (on) 1 else 0;
            return buffer[0..size];
        },

        .integer => |i| {
            if (i.size == 0 or i.size > 16) return error.UnsupportedWidth;
            const value = std.fmt.parseInt(i128, trimmed, 0) catch return error.NotAnInteger;
            // The bounds check that makes this safe. Computed from the *stored*
            // width, which is the only width the debug info actually knows —
            // see the note in the plan about `i24` arriving as `i32`.
            const bits: u16 = @as(u16, i.size) * 8;
            if (!fitsInWidth(value, bits, i.signed)) return error.ValueOutOfRange;
            std.mem.writeInt(i128, buffer, value, .little);
            return buffer[0..i.size];
        },

        .float => |f| {
            const value = std.fmt.parseFloat(f64, trimmed) catch return error.NotAFloat;
            switch (f.size) {
                4 => {
                    std.mem.writeInt(u32, buffer[0..4], @bitCast(@as(f32, @floatCast(value))), .little);
                    return buffer[0..4];
                },
                8 => {
                    std.mem.writeInt(u64, buffer[0..8], @bitCast(value), .little);
                    return buffer[0..8];
                },
                // f16 and f80/f128 exist and are not worth guessing at: the bit
                // patterns differ and a wrong one is a plausible number.
                else => return error.UnsupportedWidth,
            }
        },

        // A pointer is a machine word, and writing one is a legitimate thing to
        // want (redirect a pointer at another object). Only accepted in the form
        // that says so: a number, decimal or hex.
        .pointer => |p| {
            if (p.size == 0 or p.size > 8) return error.UnsupportedWidth;
            const value = std.fmt.parseInt(u64, trimmed, 0) catch return error.NotAnAddress;
            std.mem.writeInt(u64, buffer[0..8], value, .little);
            return buffer[0..p.size];
        },

        // The tag's underlying integer. Assigning by member name would be nicer
        // and is not done here: it needs the enumerator list, and getting it
        // wrong writes a valid-looking tag for the wrong variant.
        .enumeration => |e| {
            const underlying = types.resolve(e.underlying) orelse return error.UnknownType;
            return encodeValue(underlying, types, trimmed, buffer);
        },

        // Structs, unions, arrays and slices. Refused deliberately: a partial
        // write to an aggregate leaves the program in a state no source-level
        // assignment could produce.
        else => return error.CannotAssignToThisType,
    }
}

/// Does `value` fit in `bits` bits of the given signedness?
fn fitsInWidth(value: i128, bits: u16, signed: bool) bool {
    if (bits >= 128) return true;
    if (signed) {
        const limit = @as(i128, 1) << @intCast(bits - 1);
        return value >= -limit and value < limit;
    }
    if (value < 0) return false;
    const limit = @as(i128, 1) << @intCast(bits);
    return value < limit;
}

/// Write bytes into the debuggee, keeping our breakpoints intact.
///
/// A breakpoint is a `0xCC` we substituted for the program's own byte. Writing
/// straight over it would either destroy the breakpoint (if the write lands on
/// it) or, worse, be undone the next time the breakpoint is removed and the
/// saved original byte is put back. Overlapping bytes are redirected into that
/// saved copy, so the write survives and the trap stays armed.
pub fn writeMemoryRaw(self: *Self, address: u64, bytes: []const u8) !void {
    try self.ensureAlive();
    if (bytes.len == 0) return; // nothing to do, and not an error

    var patched: std.ArrayList(u8) = .empty;
    defer patched.deinit(self.allocator);
    var to_write = bytes;

    var it = self.breakpoints.iterator();
    while (it.next()) |entry| {
        const bp = entry.value_ptr;
        if (!bp.enabled) continue;
        const offset = overlapOffset(address, bytes.len, bp.address) orelse continue;
        // The program's byte at that address is now what the user asked for, so
        // that is what must be restored when the breakpoint comes out.
        bp.original_byte = bytes[offset];
        if (patched.items.len == 0) try patched.appendSlice(self.allocator, bytes);
        patched.items[offset] = INT3;
        to_write = patched.items;
    }

    try self.target.writeMemory(address, to_write);
}

/// Set one register of one thread by name.
///
/// Named rather than indexed because the caller is a person or an agent typing
/// `rip`, and because an unknown name has to be refused: writing the wrong
/// register — especially `rip` or `rsp` — is how a debugging session turns into
/// a crash with no explanation.
pub fn writeRegister(self: *Self, tid: u32, name: []const u8, value: u64) !void {
    try self.ensureAlive();
    var regs = try self.target.getRegisters(tid);
    const field = std.mem.trimStart(u8, name, "$");
    inline for (@typeInfo(Registers).@"struct".fields) |f| {
        // Only the u64 fields are settable by this path; `xmm` is a bank, not
        // a register, and matching it here would stuff a 64-bit value into a
        // 128-bit slot and call it done.
        if (f.type == u64 and std.mem.eql(u8, f.name, field)) {
            @field(regs, f.name) = value;
            return self.target.setRegisters(tid, regs);
        }
    }
    // `set_register xmm6 0x...` deserves a real answer some day; today the
    // honest one is refusal — a u64 covers half an XMM register, and writing
    // half while claiming to write it all is a debugger lying about state.
    return error.NoSuchRegister;
}

/// One level down into a composite value, each child rendered like a local.
///
/// This is what makes an editor's variables pane a tree instead of a list of
/// finished strings. It is also the only way to see an aggregate the renderer
/// truncates: `format` stops after a handful of elements and says how many it
/// left out, and before this those were unreachable by any means.
pub fn childrenOf(
    self: *Self,
    allocator: std.mem.Allocator,
    view: FrameView,
    address: u64,
    type_index: u32,
) ![]RenderedLocal {
    const types = try self.typesForFrame(view);
    const ctx = self.valueContext(types);
    const kids = try Value.children(ctx, allocator, address, type_index);
    defer Value.freeChildren(allocator, kids);

    var out: std.ArrayList(RenderedLocal) = .empty;
    errdefer out.deinit(allocator);
    for (kids) |kid| {
        const ty = types.resolve(kid.type_index);
        var buffer: [512]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        Value.format(ctx, &writer, kid.address, kid.type_index, 0) catch {
            writer = .fixed(&buffer);
            writer.writeAll("<unavailable>") catch {};
        };
        try out.append(allocator, .{
            .name = try allocator.dupe(u8, kid.name),
            .type_name = if (ty) |t| try allocator.dupe(u8, t.name) else "?",
            .value = try allocator.dupe(u8, writer.buffered()),
            .address = kid.address,
            .type_index = kid.type_index,
        });
    }
    return out.toOwnedSlice(allocator);
}

/// Would `childrenOf` return anything? Asked before offering to expand.
///
/// Cheaper than it looks: it stops at the first child rather than rendering
/// them. Answering "yes" for a scalar would put an arrow next to an integer.
pub fn hasChildren(self: *Self, view: FrameView, address: u64, type_index: u32) bool {
    const types = self.typesForFrame(view) catch return false;
    const kids = Value.children(self.valueContext(types), self.allocator, address, type_index) catch
        return false;
    defer Value.freeChildren(self.allocator, kids);
    return kids.len > 0;
}

/// Release what `localsAt` allocated.
pub fn freeLocals(allocator: std.mem.Allocator, locals: []const RenderedLocal) void {
    for (locals) |local| {
        allocator.free(local.name);
        allocator.free(local.value);
        // type_name is either arena-owned ("?") or duped; free only the latter.
        if (!std.mem.eql(u8, local.type_name, "?")) allocator.free(local.type_name);
    }
    allocator.free(locals);
}

pub fn pcOf(self: *Self, tid: u32) !u64 {
    const regs = try self.registers(tid);
    return regs.rip;
}

/// A value that is in a register, presented to the renderer as if it had an
/// address.
///
/// WHY THE SHIM RATHER THAN A SECOND FORMATTER: every scalar case in
/// `Value.format` reads `size` bytes from the address it is given and does nothing
/// else with it. So serving those bytes from a buffer gets the whole tested
/// rendering path for free — the enum member lookup, the error-set spelling, the
/// signed/unsigned widths — instead of a parallel implementation that would drift.
///
/// The sentinel address is deliberately one no mapping can contain, and reads
/// outside the eight bytes are **refused**. That is what makes an aggregate fail
/// rather than render: a struct in a register does not happen, but a struct whose
/// debug info *claims* a register would otherwise have its fields read from
/// whatever the buffer happened to hold, and print perfectly calmly.
const RegisterValue = struct {
    debugger: *Self,
    bytes: [16]u8,
    /// How many of those bytes are the variable's. A type wider than this is not
    /// the thing in the register, so it is refused rather than zero-extended.
    width: u8,

    /// One past the top of the address space is not a legal address for anything,
    /// which is the property being relied on: nothing else can collide with it.
    const sentinel: u64 = std.math.maxInt(u64) - 15;

    fn read(ctx: *anyopaque, address: u64, buffer: []u8) anyerror!void {
        const self: *RegisterValue = @ptrCast(@alignCast(ctx));
        // A real address: the value is in a register, but whatever it *points at*
        // is in memory, so a pointer held in a register still shows its target and
        // a `[*:0]const u8` still shows its string. Forwarded, not faked.
        if (address < sentinel) return self.debugger.readMemory(address, buffer);

        const offset = address - sentinel;
        // Inside the reserved band but past the value. Refused rather than served
        // from the rest of the buffer: this is the read an aggregate would make for
        // its second field, and answering it would print a struct assembled from
        // zeroes as though it had been measured.
        if (offset >= self.width or offset + buffer.len > self.width)
            return error.ReadMemoryFailed;
        @memcpy(buffer, self.bytes[@intCast(offset)..][0..buffer.len]);
    }

    fn context(self: *RegisterValue, types: *const Symbols.Types) Value.Context {
        return .{ .types = types, .read_ctx = self, .read = read };
    }
};

/// Render a register-held local, or null when this value cannot honestly be shown
/// from a register: an aggregate, or a type wider than the register named.
fn renderRegisterLocal(
    self: *Self,
    local: Symbols.Local,
    types: *const Symbols.Types,
    regs: Registers,
    buffer: []u8,
) ?[]const u8 {
    const bytes, const width = registerLocalBytes(local, regs) orelse return null;
    const ty = types.resolve(local.type_index) orelse return null;
    // A type that does not fit in the part of the register the compiler named is
    // not the thing in that register — most likely a location record we have
    // misread. Refusing keeps this from printing the low half of a struct.
    if (ty.size(types) > width) return null;
    switch (ty.kind) {
        .integer, .float, .boolean, .pointer, .enumeration => {},
        // Everything else needs storage the renderer will walk into.
        else => return null,
    }

    var shim: RegisterValue = .{ .debugger = self, .bytes = bytes, .width = width };
    var writer: std.Io.Writer = .fixed(buffer);
    Value.format(shim.context(types), &writer, RegisterValue.sentinel, local.type_index, 0) catch
        return null;
    return writer.buffered();
}

/// Wire the value formatter to this debuggee's memory.
fn valueContext(self: *Self, types: *const Symbols.Types) Value.Context {
    return .{
        .types = types,
        .read_ctx = self,
        .read = struct {
            fn read(ctx: *anyopaque, address: u64, buffer: []u8) anyerror!void {
                const dbg: *Self = @ptrCast(@alignCast(ctx));
                return dbg.readMemory(address, buffer);
            }
        }.read,
    };
}

/// Both take `*Self` rather than `*const Self` because looking up an address may
/// be the first question asked about a module, and that is what loads its .pdb.
pub fn describeAddress(self: *Self, address: u64) ?Symbols.SourceLine {
    const syms = self.symbolsAt(address) orelse return null;
    return syms.lineForAddress(address);
}

/// The function containing `address`, with the address it *starts* at.
///
/// The start is what lets a caller print `<main.add+0x35>` instead of just
/// `<main.add>`. Computing it needs the module's load base, which is why this exists
/// rather than the caller deriving it from `functionAt` — a `Function` carries an RVA,
/// and adding the wrong base to it names a function in the wrong image.
pub fn symbolAt(self: *Self, address: u64) ?struct { name: []const u8, start: u64 } {
    const module = self.moduleAt(address) orelse return null;
    const syms = if (module.symbols) |*s| s else return null;
    const func = syms.functionForAddress(address) orelse return null;
    return .{ .name = func.name, .start = module.base + func.rva_start };
}

pub fn functionAt(self: *Self, address: u64) ?Symbols.Function {
    const syms = self.symbolsAt(address) orelse return null;
    return syms.functionForAddress(address);
}

/// Which image an address is in, for the `where`-style reporting that wants to
/// say "in mydll.dll" when the exe is not the answer.
pub fn moduleNameAt(self: *Self, address: u64) ?[]const u8 {
    const module = self.modules.forAddress(address) orelse return null;
    return module.name();
}

/// Read the entry point out of the debuggee's PE headers, in memory.
/// Walk: DOS header -> e_lfanew -> PE signature -> optional header.
/// (On Linux this same idea reads the ELF header instead; the caller
/// only ever sees an absolute address.)
pub fn entryPoint(self: *Self) !u64 {
    if (self.image_base == 0) return error.ImageBaseUnknown;

    var e_lfanew: [4]u8 = undefined;
    try self.target.readMemory(self.image_base + 0x3c, &e_lfanew);
    const pe_offset = std.mem.readInt(u32, &e_lfanew, .little);

    var signature: [4]u8 = undefined;
    try self.target.readMemory(self.image_base + pe_offset, &signature);
    if (!std.mem.eql(u8, &signature, "PE\x00\x00")) return error.NotAPeImage;

    // COFF header is 20 bytes after the signature; AddressOfEntryPoint sits
    // 16 bytes into the optional header that follows it.
    var rva: [4]u8 = undefined;
    try self.target.readMemory(self.image_base + pe_offset + 4 + 20 + 16, &rva);
    return self.image_base + std.mem.readInt(u32, &rva, .little);
}

test "parseAddressWith: base+rva is an address everywhere, not just in the CLI" {
    const testing = std.testing;
    const base: u64 = 0x1000000;
    const entry: ?u64 = 0x11eab50;

    // The form the test program prints and tells you to feed back. `break` used
    // to answer FunctionNotFound for exactly this.
    try testing.expectEqual(@as(?u64, 0x1200a50), parseAddressWith("base+0x200a50", base, entry));
    try testing.expectEqual(@as(?u64, base), parseAddressWith("base", base, entry));
    try testing.expectEqual(@as(?u64, 0x11eab60), parseAddressWith("entry+0x10", base, entry));
    // A plain address still works, and still requires the prefix.
    try testing.expectEqual(@as(?u64, 0x1200a50), parseAddressWith("0x1200a50", base, entry));

    // Not addresses. A function name must stay a function name: reading `add` as
    // 0xadd would plant a breakpoint nobody asked for and report success.
    try testing.expectEqual(@as(?u64, null), parseAddressWith("add", base, entry));
    try testing.expectEqual(@as(?u64, null), parseAddressWith("main.zig:42", base, entry));
    try testing.expectEqual(@as(?u64, null), parseAddressWith("", base, entry));
    // One bad half poisons the whole thing, rather than the good half being used
    // on its own — `base+oops` is not `base`.
    try testing.expectEqual(@as(?u64, null), parseAddressWith("base+oops", base, entry));
    try testing.expectEqual(@as(?u64, null), parseAddressWith("oops+0x10", base, entry));
    try testing.expectEqual(@as(?u64, null), parseAddressWith("base+", base, entry));
    try testing.expectEqual(@as(?u64, null), parseAddressWith("+0x10", base, entry));

    // `entry` with no process yet: unknown, not zero. Zero would be an address,
    // and `entry+0x10` would resolve to 0x10.
    try testing.expectEqual(@as(?u64, null), parseAddressWith("entry", base, null));
    try testing.expectEqual(@as(?u64, null), parseAddressWith("entry+0x10", base, null));

    // Overflow saturates instead of wrapping into a low address.
    try testing.expectEqual(
        @as(?u64, std.math.maxInt(u64)),
        parseAddressWith("base+0xffffffffffffffff", base, entry),
    );
}
