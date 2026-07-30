//! A debug session with a machine-readable surface.
//!
//! Both the DAP server (for editors) and the MCP server (for AI agents) sit on
//! top of this. It differs from the CLI in two ways that matter:
//!
//!   1. Results are data, not printed text.
//!   2. The debuggee's output is captured and buffered instead of going to a
//!      shared terminal.
//!
//! Resuming no longer blocks forever. It used to: the event wait underneath was
//! infinite, so a program that loops or waits on stdin took the session with it
//! and there was nothing the caller could do about it. Two ways out now, and
//! which one applies depends on whether the caller can speak while it waits:
//!
//!   - `resumeWithDeadline` breaks in after a set time. That is the answer for
//!     an agent over MCP, whose own request is unanswered and who therefore
//!     cannot send anything else.
//!   - `watchInterruptFlag` lets a caller that *does* have another thread — the
//!     DAP adapter's stdin reader, the CLI's ^C handler — ask for a stop while
//!     the resume is still in progress.

const std = @import("std");
const Debugger = @import("../core/Debugger.zig");
const Symbols = @import("../symbols/Symbols.zig");

const Self = @This();

pub const State = enum { not_started, stopped, exited };

/// Re-exported so the DAP and MCP servers do not have to reach past the session
/// into the core to name it.
pub const BreakpointOptions = Debugger.BreakpointOptions;

pub const StopReason = enum { entry, breakpoint, watchpoint, step, exception, interrupted, exited };

pub const Frame = struct {
    index: u32,
    address: u64,
    function: ?[]const u8,
    file: ?[]const u8,
    line: ?u32,
    /// Set when this frame is a function the compiler inlined: it exists in the
    /// source-level call chain and not on the machine stack. Reported because
    /// otherwise an optimized backtrace silently skips however many calls the
    /// optimizer folded together — a stack that looks shallower than the program.
    inlined: bool = false,
    /// Which image the frame is in. Null when no loaded module covers the
    /// address. Reported because a frame with no function name is explained by
    /// the module it is in — `kernel32.dll` says "no .pdb for this, and that is
    /// normal", where a bare address says nothing.
    module: ?[]const u8,
};

pub const Variable = struct {
    name: []const u8,
    type_name: []const u8,
    value: []const u8,
    address: u64,
    /// The type this value is stored as, needed to go one level into it.
    type_index: u32 = 0,
    /// True when there is something inside worth opening. An editor turns this
    /// into the disclosure arrow.
    expandable: bool = false,
};

/// What every resume-like operation answers with.
pub const StopInfo = struct {
    reason: StopReason,
    thread_id: u32 = 0,
    address: u64 = 0,
    function: ?[]const u8 = null,
    file: ?[]const u8 = null,
    line: ?u32 = null,
    /// Source text of the line we stopped on, when the file is readable.
    source_line: ?[]const u8 = null,
    exit_code: ?u32 = null,
    exception_code: ?u32 = null,
    /// Set on a watchpoint stop: what the user asked to watch, and where.
    watch_label: ?[]const u8 = null,
    watch_address: ?u64 = null,
    /// Set on an `interrupted` stop when a deadline caused it rather than a
    /// person. A caller that set the deadline needs to tell "I broke in" from
    /// "you asked me to break in".
    timed_out: bool = false,
};

allocator: std.mem.Allocator,
io: std.Io,
debugger: ?Debugger,
state: State,
/// Everything the debuggee has printed, accumulated so a caller that polls
/// slowly still sees all of it.
output: std.ArrayList(u8),
/// Read position, so `takeOutput` returns only what's new.
output_cursor: usize,
/// Latest debugger-generated text, kept alive for the caller.
log: std.ArrayList(u8),
exit_code: ?u32,

pub fn init(allocator: std.mem.Allocator, io: std.Io) Self {
    return .{
        .allocator = allocator,
        .io = io,
        .debugger = null,
        .state = .not_started,
        .output = .empty,
        .output_cursor = 0,
        .log = .empty,
        .exit_code = null,
    };
}

pub fn deinit(self: *Self) void {
    if (self.debugger) |*d| d.deinit();
    self.output.deinit(self.allocator);
    self.log.deinit(self.allocator);
}

/// Refuse a second debuggee while the first is live — or let go of one that is
/// over, so the session can start another.
///
/// FOUND DRIVING THE MCP SURFACE, not reading it: a session whose process had
/// exited answered `AlreadyLaunched` to the next launch, forever. For the CLI that
/// is invisible (the REPL leaves its loop when the debuggee exits), but an agent
/// holds one server for a whole conversation — so "debug two programs" required
/// restarting the server, which is the one thing the agent cannot do.
///
/// Only a session that ended on its own is released: `exited` covers both a dead
/// process and a detach, and in each case every inspection tool has already been
/// refusing with the state's name. A *live* debuggee still gets `AlreadyLaunched` —
/// silently replacing a running session would discard it, breakpoints and all.
fn releaseFinishedSession(self: *Self) !void {
    if (self.debugger == null) return;
    // A post-mortem session counts as finished the moment something else is
    // opened: a dump is a file being read, nothing in it can run, and the only
    // thing discarded by letting it go is the handle. Without this, an agent
    // triaging a series of crashes is stuck on the first one — a dump session has
    // no exit and `detach` on it is refused by name.
    const stuck_forever = self.debugger.?.isPostMortem();
    if (self.state != .exited and !stuck_forever) return error.AlreadyLaunched;
    self.debugger.?.deinit();
    self.debugger = null;
    // Fresh output and exit state, so nothing from the previous debuggee can be
    // read as the new one's. The buffers are kept allocated; only the content and
    // the read cursor reset.
    self.output.clearRetainingCapacity();
    self.output_cursor = 0;
    self.log.clearRetainingCapacity();
    self.exit_code = null;
    self.state = .not_started;
}

/// Start the debuggee and run to the loader entry, where the image is mapped
/// and breakpoints can be bound to real addresses.
pub fn launch(self: *Self, exe_path: []const u8, args: []const []const u8) !StopInfo {
    try self.releaseFinishedSession();
    self.debugger = try Debugger.initCaptured(self.allocator, self.io, exe_path, args);
    self.state = .stopped;

    const stop = try self.debugger.?.cont();
    return self.recordStop(stop);
}

/// Attach to a process that is already running. Same session shape afterwards:
/// the first `cont` lands on the breakpoint the kernel injects, by which point the
/// replayed module and thread events have all arrived.
pub fn attach(self: *Self, pid: u32) !StopInfo {
    try self.releaseFinishedSession();
    self.debugger = try Debugger.attach(self.allocator, self.io, pid);
    self.state = .stopped;

    const stop = try self.debugger.?.cont();
    return self.recordStop(stop);
}

/// Open a minidump. Inspection only: the session is a corpse, and every command
/// that would run something says so.
pub fn openDump(self: *Self, path: []const u8) !StopInfo {
    try self.releaseFinishedSession();
    self.debugger = try Debugger.openDump(self.allocator, self.io, path);
    self.state = .stopped;

    const stop = try self.debugger.?.cont();
    return self.recordStop(stop);
}

/// Snapshot the live debuggee to a minidump file.
pub fn writeDump(self: *Self, path: []const u8) !void {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    return dbg.writeDump(path);
}

/// True when this session is a dump rather than a process.
pub fn isPostMortem(self: *Self) bool {
    const dbg = if (self.debugger) |*d| d else return false;
    return dbg.isPostMortem();
}

/// Stop debugging and leave the process running. The session is over afterwards —
/// not because the program ended, but because we can no longer see it.
pub fn detach(self: *Self) !void {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    try dbg.detach();
    self.state = .exited;
}

pub fn setBreakpoint(
    self: *Self,
    spec: []const u8,
    options: Debugger.BreakpointOptions,
) !struct { address: u64, file: ?[]const u8, line: ?u32, locations: u32 } {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    // Every place the name belongs. In an optimized build a function name usually
    // covers an out-of-line copy that nothing calls *plus* the inlined ranges that
    // actually run, and setting only the first is a breakpoint that reports
    // success and never fires.
    const locations = try dbg.resolveLocations(self.allocator, spec);
    defer self.allocator.free(locations);
    if (locations.len == 0) return error.LineNotFound;

    var placed: u32 = 0;
    // The first failure is kept and re-raised if *nothing* could be placed. A
    // generic "could not set breakpoint" would replace the real reason —
    // `ReadMemoryFailed` for an address outside the image says what went wrong;
    // an invented error says only that something did.
    var first_error: ?anyerror = null;
    for (locations) |location| {
        dbg.setBreakpointWithOptions(location.address, options) catch |err| {
            if (first_error == null) first_error = err;
            continue;
        };
        placed += 1;
    }
    if (placed == 0) return first_error orelse error.CannotSetBreakpoint;
    return .{
        .address = locations[0].address,
        .file = locations[0].file,
        .line = if (locations[0].line == 0) null else locations[0].line,
        .locations = placed,
    };
}

pub fn clearBreakpoint(self: *Self, spec: []const u8) !void {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    const resolved = try dbg.resolveLocation(spec);
    return dbg.removeBreakpoint(resolved.address);
}

pub fn clearAllBreakpoints(self: *Self) !void {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    return dbg.removeAllBreakpoints();
}

pub const Watch = struct {
    /// 0-based slot; the CLI and the tool descriptions show slot + 1.
    slot: u2,
    address: u64,
    size: u8,
    read_write: bool,
    label: []const u8,
};

/// Arm a hardware watchpoint on a variable in the current frame or on a hex
/// address. Fails rather than approximating: four slots, at most eight aligned
/// bytes each.
pub fn setWatchpoint(self: *Self, spec: []const u8, read_write: bool) !Watch {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    const target = try dbg.resolveWatchTarget(spec, try dbg.currentFrameView());
    if (target.size == 0 or target.size > 8) return error.WatchTooLarge;
    const kind: @import("../target/Target.zig").Watch.Kind =
        if (read_write) .read_write else .write;
    const slot = try dbg.setWatchpoint(target.address, @intCast(target.size), kind, spec);
    return .{
        .slot = slot,
        .address = target.address,
        .size = @intCast(target.size),
        .read_write = read_write,
        .label = dbg.watchpoints[slot].?.label,
    };
}

pub fn clearWatchpoint(self: *Self, slot: u2) !void {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    return dbg.removeWatchpoint(slot);
}

pub fn watchpoints(self: *Self, allocator: std.mem.Allocator) ![]Watch {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    var out: std.ArrayList(Watch) = .empty;
    errdefer out.deinit(allocator);
    for (dbg.watchpoints, 0..) |slot, i| {
        const w = slot orelse continue;
        try out.append(allocator, .{
            .slot = @intCast(i),
            .address = w.address,
            .size = w.size,
            .read_write = w.kind == .read_write,
            .label = w.label,
        });
    }
    return out.toOwnedSlice(allocator);
}

pub const ResumeKind = enum { cont, step_in, step_over, step_out, step_instruction, until };

pub fn resumeExecution(self: *Self, kind: ResumeKind) !StopInfo {
    return self.resumeWithDeadline(kind, null);
}

/// Resume, and break in after `timeout_ms` if the program has not stopped by
/// itself. Null means wait as long as it takes.
///
/// This is the machine-surface answer to a debuggee that never stops. A person
/// at the REPL presses ^C; an agent driving MCP cannot, because its own request
/// is still unanswered and nothing else it sends will be read. A clock is the
/// only thing that can rescue that caller.
pub fn resumeWithDeadline(self: *Self, kind: ResumeKind, timeout_ms: ?u64) !StopInfo {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    if (self.state == .exited) return StopInfo{ .reason = .exited, .exit_code = self.exit_code };

    dbg.resume_deadline_ms = timeout_ms;
    // Cleared however this ends. A deadline that outlived its resume would
    // apply to the next one, which nobody asked for and which would look like
    // the debugger interrupting at random.
    defer dbg.resume_deadline_ms = null;

    const stop = switch (kind) {
        .cont => try dbg.cont(),
        .step_in => try dbg.stepLine(false),
        .step_over => try dbg.stepLine(true),
        .step_out => try dbg.finish(),
        .step_instruction => try dbg.stepInstruction(),
        .until => try dbg.untilNextLine(),
    };
    return self.recordStop(stop);
}

/// Run to a location, or to wherever the current function returns — `advance`.
///
/// Its own entry point rather than another `ResumeKind` because it takes an
/// argument, and threading a payload through an enum would touch every caller of
/// `resumeWithDeadline` to say nothing new. The deadline dance is repeated on
/// purpose: it is four lines, and the alternative is a union that every surface
/// then has to build.
pub fn advanceTo(self: *Self, spec: []const u8, timeout_ms: ?u64) !StopInfo {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    if (self.state == .exited) return StopInfo{ .reason = .exited, .exit_code = self.exit_code };

    // Resolved before the deadline is armed: a location that does not exist is a
    // bad request, not a run that timed out.
    const resolved = try dbg.resolveLocation(spec);

    dbg.resume_deadline_ms = timeout_ms;
    defer dbg.resume_deadline_ms = null;
    return self.recordStop(try dbg.advanceTo(resolved.address));
}

/// Pop the current frame without running the rest of it. Returns the registers the
/// debuggee reads back, like every other write on this surface.
pub fn returnFromFrame(self: *Self) !@import("../target/Target.zig").Registers {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    if (self.state == .exited) return error.ProcessExited;
    return dbg.returnFromFrame();
}

/// Translate a core stop into the session's flat, serializable shape, and
/// drain any output the debuggee produced along the way.
fn recordStop(self: *Self, stop: Debugger.Stop) !StopInfo {
    const dbg = &self.debugger.?;
    self.drainOutput();

    var info: StopInfo = switch (stop) {
        .entry => |e| .{ .reason = .entry, .thread_id = e.tid, .address = e.address },
        .breakpoint => |b| .{ .reason = .breakpoint, .thread_id = b.tid, .address = b.address },
        .step => |s| .{ .reason = .step, .thread_id = s.tid, .address = s.address },
        .watchpoint => |w| .{
            .reason = .watchpoint,
            .thread_id = w.tid,
            .address = w.address,
            .watch_label = if (dbg.watchpoints[w.slot]) |info| info.label else null,
            .watch_address = if (dbg.watchpoints[w.slot]) |info| info.address else null,
        },
        .exception => |e| .{
            .reason = .exception,
            .thread_id = e.tid,
            .address = e.address,
            .exception_code = e.code,
        },
        // Reported at the **selected thread's** position, not at the injected
        // thread's. The address the OS breaks in at is inside ntdll on a thread
        // the program never made; answering with it would tell an editor to
        // highlight a file nobody has.
        .interrupted => |i| .{
            .reason = .interrupted,
            .thread_id = dbg.currentThread(),
            .address = dbg.pcOf(dbg.currentThread()) catch i.address,
            .timed_out = i.timed_out,
        },
        .exited => |e| .{ .reason = .exited, .exit_code = e.exit_code },
    };

    if (info.reason == .exited) {
        self.state = .exited;
        self.exit_code = info.exit_code;
        return info;
    }

    self.state = .stopped;
    if (dbg.describeAddress(info.address)) |src| {
        info.file = src.file;
        info.line = src.line;
        info.source_line = self.readSourceLine(src.file, src.line);
    }
    if (dbg.functionAt(info.address)) |func| info.function = func.name;
    return info;
}

/// Source text for a stop location. Returned memory is owned by the session's
/// line buffer and is valid until the next stop.
var source_line_buffer: [512]u8 = undefined;

fn readSourceLine(self: *Self, path: []const u8, line: u32) ?[]const u8 {
    var buf: [4096]u8 = undefined;
    var file = std.Io.Dir.cwd().openFile(self.io, path, .{}) catch return null;
    defer file.close(self.io);
    var reader = file.reader(self.io, &buf);

    var current: u32 = 0;
    while (reader.interface.takeDelimiter('\n') catch null) |text| {
        current += 1;
        if (current != line) continue;
        const trimmed = std.mem.trimEnd(u8, text, "\r");
        const n = @min(trimmed.len, source_line_buffer.len);
        @memcpy(source_line_buffer[0..n], trimmed[0..n]);
        return source_line_buffer[0..n];
    }
    return null;
}

/// One entry of the thread list. `index` is the 1-based position in creation
/// order, which is what the CLI's `thread <n>` takes: thread ids are assigned
/// by the OS and differ every run.
pub const ThreadInfo = struct {
    index: u32,
    id: u32,
    selected: bool,
    address: u64,
    function: ?[]const u8,
    file: ?[]const u8,
    line: ?u32,
};

pub fn threads(self: *Self, allocator: std.mem.Allocator) ![]ThreadInfo {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    const ids = try dbg.threads(allocator);
    defer allocator.free(ids);

    var out = try allocator.alloc(ThreadInfo, ids.len);
    errdefer allocator.free(out);
    for (ids, 0..) |id, i| {
        // A thread whose registers we cannot read still belongs on the list:
        // dropping it would hide it, and reporting an invented address would
        // be worse. Say the address is unknown by leaving it at zero.
        const pc = dbg.pcOf(id) catch 0;
        const src = if (pc == 0) null else dbg.describeAddress(pc);
        out[i] = .{
            .index = @intCast(i + 1),
            .id = id,
            .selected = id == dbg.currentThread(),
            .address = pc,
            .function = if (pc == 0) null else if (dbg.functionAt(pc)) |f| f.name else null,
            .file = if (src) |s| s.file else null,
            .line = if (src) |s| s.line else null,
        };
    }
    return out;
}

/// One loaded image. `symbols_loaded` is three-valued on purpose: null means
/// nothing has asked about this module yet, so its .pdb has not been looked for.
/// Reporting "no symbols" there would be a claim we never checked.
pub const ModuleInfo = struct {
    base: u64,
    size: u64,
    name: []const u8,
    is_main: bool,
    symbols_loaded: ?bool,
    symbol_error: ?anyerror,
};

/// Name of the exe's own image, so callers can tell "this frame is in the
/// program" from "this frame is in a DLL" without comparing paths themselves.
pub fn mainModuleName(self: *Self) []const u8 {
    const dbg = if (self.debugger) |*d| d else return "";
    for (dbg.moduleList()) |module| {
        if (module.is_main and module.path.len > 0) return module.name();
    }
    return "";
}

pub fn modules(self: *Self, allocator: std.mem.Allocator) ![]ModuleInfo {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    const list = dbg.moduleList();
    var out = try allocator.alloc(ModuleInfo, list.len);
    for (list, 0..) |module, i| {
        out[i] = .{
            .base = module.base,
            .size = module.size,
            .name = if (module.path.len > 0) module.name() else "<unnamed>",
            .is_main = module.is_main,
            .symbols_loaded = if (module.attempted) module.symbols != null else null,
            .symbol_error = module.symbol_error,
        };
    }
    return out;
}

/// Select by thread id. The index shown in `threads` is a display convenience;
/// programmatic callers (DAP, MCP) always speak in real ids.
pub fn selectThread(self: *Self, thread_id: u32) !void {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    return dbg.selectThread(thread_id);
}

pub fn backtrace(
    self: *Self,
    allocator: std.mem.Allocator,
    max_frames: usize,
    thread_id: ?u32,
) ![]Frame {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    const raw = try dbg.backtrace(allocator, max_frames, thread_id orelse dbg.currentThread());
    defer allocator.free(raw);

    var frames = try allocator.alloc(Frame, raw.len);
    for (raw, 0..) |frame, i| {
        // For return addresses the call instruction sits just before, so look
        // up address-1 or we report the line after the call.
        const lookup = if (frame.is_return_address) frame.address - 1 else frame.address;
        const src = dbg.describeAddress(lookup);
        frames[i] = .{
            .index = @intCast(i),
            .address = frame.address,
            // An inlined frame carries the inlinee's name and its own line, not
            // the enclosing function's: the whole point is that they differ.
            .function = if (frame.inlined) |inl| inl.name else if (dbg.functionAt(lookup)) |f| f.name else null,
            .file = if (src) |s| s.file else null,
            .line = if (frame.inlined) |inl| inl.line else if (src) |s| s.line else null,
            .inlined = frame.inlined != null,
            .module = dbg.moduleNameAt(lookup),
        };
    }
    return frames;
}

/// Resolve `(thread, frame)` the way every machine surface names one.
///
/// Both are optional and default to the session's selection, which is what
/// keeps a caller that never mentions frames behaving exactly as before.
fn viewOf(dbg: *Debugger, thread_id: ?u32, frame_index: ?usize) !Debugger.FrameView {
    const tid = thread_id orelse dbg.currentThread();
    const index = frame_index orelse
        // Only the selected thread has a selected frame. Asking about another
        // thread and getting *this* thread's frame number applied to its stack
        // would silently answer about an unrelated frame.
        (if (tid == dbg.currentThread()) dbg.currentFrame() else 0);
    return dbg.frameView(tid, index);
}

/// Variables visible in a frame. Caller frees with `freeVariables`.
pub fn variables(
    self: *Self,
    allocator: std.mem.Allocator,
    thread_id: ?u32,
    frame_index: ?usize,
) ![]Variable {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    const view = try viewOf(dbg, thread_id, frame_index);
    return convert(dbg, allocator, view, try dbg.localsIn(allocator, view));
}

/// One level down into a composite variable. Caller frees with `freeVariables`.
pub fn childrenOf(
    self: *Self,
    allocator: std.mem.Allocator,
    thread_id: ?u32,
    frame_index: ?usize,
    address: u64,
    type_index: u32,
) ![]Variable {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    const view = try viewOf(dbg, thread_id, frame_index);
    return convert(dbg, allocator, view, try dbg.childrenOf(allocator, view, address, type_index));
}

/// Shared tail of `variables` and `childrenOf`: the two produce the same shape
/// and differ only in where the list came from.
fn convert(
    dbg: *Debugger,
    allocator: std.mem.Allocator,
    view: Debugger.FrameView,
    locals: []const Debugger.RenderedLocal,
) ![]Variable {
    defer Debugger.freeLocals(allocator, locals);

    var out = try allocator.alloc(Variable, locals.len);
    errdefer allocator.free(out);
    for (locals, 0..) |local, i| {
        out[i] = .{
            .name = try allocator.dupe(u8, local.name),
            .type_name = try allocator.dupe(u8, local.type_name),
            .value = try allocator.dupe(u8, local.value),
            .address = local.address,
            .type_index = local.type_index,
            // Asked per variable rather than guessed from the type name: a
            // pointer to null and a slice of length zero are composite types
            // with nothing inside, and offering an arrow that opens onto an
            // empty list is a small lie the pane repeats on every refresh.
            .expandable = local.address != 0 and
                dbg.hasChildren(view, local.address, local.type_index),
        };
    }
    return out;
}

pub fn freeVariables(allocator: std.mem.Allocator, vars: []const Variable) void {
    for (vars) |v| {
        allocator.free(v.name);
        allocator.free(v.type_name);
        allocator.free(v.value);
    }
    allocator.free(vars);
}

pub fn evaluate(
    self: *Self,
    allocator: std.mem.Allocator,
    expression: []const u8,
    thread_id: ?u32,
    frame_index: ?usize,
) ![]const u8 {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    return dbg.evaluateExpression(allocator, expression, try viewOf(dbg, thread_id, frame_index));
}

/// Watch `flag` for interrupt requests, on top of the debugger's own.
///
/// The caller owns it because the caller exists first. A DAP adapter can read a
/// `pause` off stdin before `launch` has finished being handled, and a flag that
/// only came into being with the debuggee would have lost it — so the surface
/// keeps the flag and lends it here.
pub fn watchInterruptFlag(self: *Self, flag: *std.atomic.Value(bool)) void {
    const dbg = if (self.debugger) |*d| d else return;
    dbg.external_interrupt = flag;
}

/// Ask the debuggee to stop, from this thread. Null-safe before a launch.
pub fn requestInterrupt(self: *Self) void {
    const dbg = if (self.debugger) |*d| d else return;
    dbg.requestInterrupt();
}

/// The thread the surfaces answer about when a request names none.
pub fn currentThread(self: *Self) !u32 {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    return dbg.currentThread();
}

/// Point the inspection surfaces at another frame of the selected thread.
pub fn selectFrame(self: *Self, index: usize) !void {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    return dbg.selectFrame(index);
}

/// Assign to a variable, field or element. Caller frees `.rendered`.
pub fn setValue(
    self: *Self,
    allocator: std.mem.Allocator,
    target: []const u8,
    value: []const u8,
    thread_id: ?u32,
    frame_index: ?usize,
) !Debugger.Written {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    return dbg.writeExpression(
        allocator,
        target,
        value,
        try viewOf(dbg, thread_id, frame_index),
    );
}

pub fn setRegister(self: *Self, name: []const u8, value: u64, thread_id: ?u32) !void {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    return dbg.writeRegister(thread_id orelse dbg.currentThread(), name, value);
}

pub fn writeMemory(self: *Self, address: u64, bytes: []const u8) !void {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    return dbg.writeMemoryRaw(address, bytes);
}

pub fn readMemory(self: *Self, address: u64, buffer: []u8) !void {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    return dbg.readMemory(address, buffer);
}

/// Memory as typed units. Caller owns the result.
pub fn examine(
    self: *Self,
    allocator: std.mem.Allocator,
    address: u64,
    spec: Debugger.ExamineSpec,
) ![]Debugger.ExaminedItem {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    return dbg.examine(allocator, address, spec);
}

/// A NUL-terminated string at `address`. Caller owns the result.
pub fn readCString(
    self: *Self,
    allocator: std.mem.Allocator,
    address: u64,
    limit: usize,
) ![]u8 {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    return dbg.readCString(allocator, address, limit);
}

/// Addresses where `pattern` occurs in `[start, start + length)`. Caller owns the
/// result. Unreadable pages inside the range are skipped — see `Debugger.findInMemory`.
pub fn findInMemory(
    self: *Self,
    allocator: std.mem.Allocator,
    start: u64,
    length: u64,
    pattern: []const u8,
) ![]u64 {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    return dbg.findInMemory(allocator, start, length, pattern);
}

/// Disassemble `count` instructions from `address`, or from the selected frame's pc
/// when no address is given.
///
/// `before` asks for context above the target, which only an editor's disassembly view
/// wants — see `Debugger.disassembleAround` for why it cannot be done by subtracting
/// bytes.
pub fn disassemble(
    self: *Self,
    allocator: std.mem.Allocator,
    address: ?u64,
    before: usize,
    count: usize,
) ![]Debugger.Instruction {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    const start = address orelse blk: {
        const view = try dbg.currentFrameView();
        break :blk view.pc;
    };
    return dbg.disassembleAround(allocator, start, before, count);
}

pub fn registers(self: *Self) !@import("../target/Target.zig").Registers {
    const dbg = if (self.debugger) |*d| d else return error.NotLaunched;
    return dbg.registers(dbg.currentThread());
}

/// Text the *debugger* produced: logpoint output, and any condition it could
/// not evaluate. Separate from `takeOutput`, which is the debuggee's own.
pub fn takeDebuggerLog(self: *Self) []const u8 {
    const dbg = if (self.debugger) |*d| d else return "";
    const text = dbg.pendingLog();
    if (text.len == 0) return "";
    // Copied into the session so the caller can keep it past the next stop.
    self.log.clearRetainingCapacity();
    self.log.appendSlice(self.allocator, text) catch {};
    dbg.clearLog();
    return self.log.items;
}

/// Pull whatever the debuggee wrote into our buffer. Cheap and non-blocking,
/// so it's safe to call after every operation.
pub fn drainOutput(self: *Self) void {
    const dbg = if (self.debugger) |*d| d else return;
    var buffer: [8192]u8 = undefined;
    while (true) {
        const n = dbg.target.readOutput(&buffer);
        if (n == 0) break;
        self.output.appendSlice(self.allocator, buffer[0..n]) catch break;
    }
}

/// Output produced since the last call.
pub fn takeOutput(self: *Self) []const u8 {
    self.drainOutput();
    const text = self.output.items[self.output_cursor..];
    self.output_cursor = self.output.items.len;
    return text;
}

pub fn symbolsAvailable(self: *Self) bool {
    const dbg = if (self.debugger) |*d| d else return false;
    return dbg.mainSymbols() != null;
}

pub fn symbolError(self: *Self) ?anyerror {
    const dbg = if (self.debugger) |*d| d else return null;
    return dbg.symbolError();
}
