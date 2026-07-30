//! Debug Adapter Protocol server: what lets VS Code (and Neovim, Zed, Helix)
//! drive this debugger with F5 and gutter breakpoints.
//!
//! DAP is JSON over stdio with `Content-Length` framing. stdout carries the
//! protocol and nothing else — any stray print would corrupt the stream, so
//! diagnostics go to stderr.

const std = @import("std");
const Session = @import("../session/Session.zig");
const Debugger = @import("../core/Debugger.zig");

const Self = @This();

/// Fallback for a stop that names no thread (only `exited` does) — DAP requires
/// an id on every `stopped` event. Real stops carry the debuggee's actual
/// thread id, which is also what the `threads` response reports, so the client
/// can correlate the two.
const unknown_thread_id: i64 = 1;

/// What a `frameId` (and the `variablesReference` derived from it) refers to.
///
/// THE BUG THIS CLOSES: `scopes` used to throw the `frameId` away and hand back
/// one fixed handle, and `variables` answered from frame 0 no matter what. In VS
/// Code, clicking frame #2 in the call stack showed frame #0's locals **labelled
/// as frame #2's** — not a missing feature but a wrong answer, which is the worst
/// thing a debugger can give you.
///
/// The id has to name a thread as well as a depth: DAP frame ids are global, and
/// "#1" means a different frame on every thread.
/// A handle the client holds. Two kinds, because DAP uses one number space for
/// both: `scopes` hands out one that means "the locals of this frame", and an
/// expandable variable hands out one that means "what is inside this value".
const FrameRef = union(enum) {
    frame: struct { thread_id: u32, index: usize },
    /// A composite value the user opened. The frame comes along because a stack
    /// address only means anything against the frame it was computed in, and the
    /// type index only against that frame's module.
    value: struct {
        thread_id: u32,
        index: usize,
        address: u64,
        type_index: u32,
    },
};

/// `.{}` is an empty *tuple* and serializes as `[]`, so a response with no body
/// was going out as `"body":[]` where the protocol says object. A real empty
/// struct serializes as `{}`.
const empty_body: struct {} = .{};

allocator: std.mem.Allocator,
io: std.Io,
session: Session,
sequence: i64 = 1,
out: *std.Io.Writer,
/// Set once the client has finished sending its initial configuration.
configured: bool = false,
launched: bool = false,
terminated: bool = false,
/// Frames handed to the client since the last stop, indexed by `frameId - 1`.
/// Cleared on every stop: an id names a frame of one stack, and honouring a
/// stale one would answer about a frame that no longer exists.
frame_refs: std.ArrayList(FrameRef) = .empty,
/// Requests the reader thread has pulled off stdin. Also how a `pause` reaches
/// the debuggee while this thread is blocked waiting for it to stop.
inbox: *Inbox,

/// Requests read off stdin, waiting for the main loop to handle them.
///
/// WHY A QUEUE AND A THREAD AT ALL: the adapter used to read a request, handle
/// it, and read the next. While handling `continue` it was blocked inside the
/// debug event wait, so nothing on stdin was read until the program stopped —
/// and `pause` is the request you send *because* it will not stop. It could
/// never arrive in time to be the thing that helps.
const Inbox = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    ready: std.Io.Condition = .init,
    queue: std.ArrayList([]u8) = .empty,
    /// stdin reached EOF: no more requests will ever arrive.
    closed: bool = false,
    allocator: std.mem.Allocator,
    /// Set by the reader thread the moment a `pause` is read, and consumed by
    /// the debugger's wait loop.
    ///
    /// It lives **here** rather than in the debugger, and that is the fix for a
    /// race the first version had: the reader can see a `pause` before the main
    /// thread has finished handling `launch`, and a flag that only existed once
    /// a debuggee did would have dropped it on the floor. Owned by the inbox, it
    /// is there from the start; a pause that arrives early simply means the
    /// program stops as soon as it starts, which is the honest reading.
    pause_requested: std.atomic.Value(bool) = .init(false),

    fn push(self: *Inbox, payload: []u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // Nobody is going to read it. Checked under the same lock that
        // `shutdown` takes, which is what makes it safe for the main thread to
        // tear the queue down while this thread is still running: after
        // `closed` there is no path here that touches the list.
        if (self.closed) {
            self.allocator.free(payload);
            return;
        }
        self.queue.append(self.allocator, payload) catch {
            self.allocator.free(payload);
            return;
        };
        self.ready.signal(self.io);
    }

    /// Next request, or null once stdin is closed and the backlog is drained.
    fn take(self: *Inbox) ?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.queue.items.len == 0) {
            if (self.closed) return null;
            self.ready.waitUncancelable(self.io, &self.mutex);
        }
        return self.queue.orderedRemove(0);
    }

    fn close(self: *Inbox) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.closed = true;
        self.ready.signal(self.io);
    }

    /// Called by the main thread on its way out, while the reader may still be
    /// running. Marking closed first is what makes that safe: any push after
    /// this frees its payload instead of touching a list that is about to go.
    fn shutdown(self: *Inbox) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.closed = true;
        for (self.queue.items) |payload| self.allocator.free(payload);
        self.queue.deinit(self.allocator);
        self.queue = .empty;
    }
};

/// Is this payload a `pause` request?
///
/// A scan rather than a parse, on purpose: this runs on the reader thread while
/// the main thread is inside the debugger, and the cheapest correct thing beats
/// dragging a JSON parser into that position. The cost of being fooled is one
/// unnecessary break-in, not a wrong answer — and the main loop parses the same
/// message properly a moment later and replies to whatever it really was.
fn looksLikePause(payload: []const u8) bool {
    const key = "\"command\"";
    const at = std.mem.indexOf(u8, payload, key) orelse return false;
    var i = at + key.len;
    while (i < payload.len and (payload[i] == ' ' or payload[i] == ':')) i += 1;
    return std.mem.startsWith(u8, payload[i..], "\"pause\"");
}

fn readLoop(inbox: *Inbox, reader: *std.Io.Reader) void {
    while (true) {
        const payload = readMessage(inbox.allocator, reader) catch |err| switch (err) {
            error.EndOfStream => break, // the editor closed the connection
            // FOUND BY FUZZING: every one of these killed the adapter, so the
            // editor saw the debug session die with a stack trace on stderr and
            // no response. One malformed frame is not a reason to end a session
            // — report it and pick up at the next one.
            error.MissingContentLength,
            error.MessageTooLarge,
            error.InvalidCharacter,
            error.Overflow,
            error.StreamTooLong,
            => {
                std.debug.print("dap: malformed frame ({t}); skipping it\n", .{err});
                continue;
            },
            else => break,
        };
        // Acted on here, before queueing. Queueing alone would not help: the
        // main thread only drains the queue between requests, and the whole
        // point of `pause` is to reach a main thread that is not coming back.
        if (looksLikePause(payload)) inbox.pause_requested.store(true, .release);
        inbox.push(payload);
    }
    inbox.close();
}

pub fn run(allocator: std.mem.Allocator, long_lived: std.mem.Allocator, io: std.Io) !void {
    var out_buffer: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buffer);

    // Both live as long as the reader thread does, which is until the process
    // exits: there is no portable way to interrupt a blocking read, so the
    // thread is left running and its memory has to outlive this frame. From the
    // long-lived arena rather than leaked from the gpa, so it is deliberate
    // rather than a leak report at exit.
    const in_buffer = try long_lived.alloc(u8, 64 * 1024);
    const stdin = try long_lived.create(std.Io.File.Reader);
    stdin.* = std.Io.File.stdin().reader(io, in_buffer);
    const inbox = try long_lived.create(Inbox);
    inbox.* = .{ .io = io, .allocator = allocator };

    var self: Self = .{
        .allocator = allocator,
        .io = io,
        .session = Session.init(allocator, io),
        .out = &stdout.interface,
        .inbox = inbox,
    };
    defer self.session.deinit();
    defer self.frame_refs.deinit(allocator);
    defer inbox.shutdown();

    const reader_thread = try std.Thread.spawn(.{}, readLoop, .{ inbox, &stdin.interface });
    // Detached, not joined. Joining would mean waiting on a thread blocked in a
    // read that only the client can end — exactly the kind of unbounded wait
    // this change exists to remove. The process exiting is what stops it.
    reader_thread.detach();

    while (!self.terminated) {
        const payload = inbox.take() orelse break;
        defer allocator.free(payload);

        const parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch |err| {
            std.debug.print("dap: malformed message ({t}), {d} bytes: {s}\n", .{
                err,
                payload.len,
                payload[0..@min(payload.len, 200)],
            });
            continue;
        };
        defer parsed.deinit();

        self.dispatch(parsed.value) catch |err| {
            std.debug.print("dap: error handling request: {t}\n", .{err});
        };
        try self.out.flush();
    }
}

/// Nothing legitimate comes close: real DAP messages are kilobytes. The cap
/// exists because the length arrives from outside and drives an allocation —
/// `Content-Length: 999999999999` asked for a terabyte and took the adapter down
/// with an OutOfMemory it could do nothing about.
const max_message_bytes = 16 * 1024 * 1024;

/// Read one `Content-Length: N\r\n\r\n<body>` message.
fn readMessage(allocator: std.mem.Allocator, reader: *std.Io.Reader) ![]u8 {
    var length: ?usize = null;
    while (true) {
        // Inclusive: the exclusive variant leaves the '\n' in the stream, and
        // it would then be read as the first byte of the body.
        const line = try reader.takeDelimiterInclusive('\n');
        const trimmed = std.mem.trimEnd(u8, line, "\r\n");
        if (trimmed.len == 0) break; // blank line ends the header block
        const prefix = "Content-Length:";
        if (std.ascii.startsWithIgnoreCase(trimmed, prefix)) {
            const digits = std.mem.trim(u8, trimmed[prefix.len..], " ");
            length = try std.fmt.parseInt(usize, digits, 10);
        }
    }
    const len = length orelse return error.MissingContentLength;
    if (len > max_message_bytes) return error.MessageTooLarge;
    const body = try allocator.alloc(u8, len);
    errdefer allocator.free(body);
    try reader.readSliceAll(body);
    return body;
}

fn send(self: *Self, value: anytype) !void {
    // Serialize first: the header must carry the exact byte count.
    var allocating: std.Io.Writer.Allocating = .init(self.allocator);
    defer allocating.deinit();
    try allocating.writer.print("{f}", .{std.json.fmt(value, .{})});
    const payload = allocating.written();

    try self.out.print("Content-Length: {d}\r\n\r\n", .{payload.len});
    try self.out.writeAll(payload);
    try self.out.flush();
}

fn nextSeq(self: *Self) i64 {
    self.sequence += 1;
    return self.sequence;
}

fn respond(self: *Self, request_seq: i64, command: []const u8, body: anytype) !void {
    try self.send(.{
        .seq = self.nextSeq(),
        .type = "response",
        .request_seq = request_seq,
        .success = true,
        .command = command,
        .body = body,
    });
}

fn respondError(self: *Self, request_seq: i64, command: []const u8, message: []const u8) !void {
    try self.send(.{
        .seq = self.nextSeq(),
        .type = "response",
        .request_seq = request_seq,
        .success = false,
        .command = command,
        .message = message,
    });
}

fn event(self: *Self, name: []const u8, body: anytype) !void {
    try self.send(.{
        .seq = self.nextSeq(),
        .type = "event",
        .event = name,
        .body = body,
    });
}

fn dispatch(self: *Self, message: std.json.Value) !void {
    const object = switch (message) {
        .object => |o| o,
        else => return,
    };
    const command = if (object.get("command")) |c| switch (c) {
        .string => |s| s,
        else => return,
    } else return;
    const seq: i64 = if (object.get("seq")) |s| switch (s) {
        .integer => |i| i,
        else => 0,
    } else 0;
    const arguments = object.get("arguments");

    if (eq(command, "initialize")) {
        try self.respond(seq, command, .{
            .supportsConfigurationDoneRequest = true,
            .supportsEvaluateForHovers = true,
            .supportsTerminateRequest = true,
            .supportsSingleThreadExecutionRequests = false,
            .supportsDataBreakpoints = true,
            .supportsConditionalBreakpoints = true,
            .supportsHitConditionalBreakpoints = true,
            .supportsLogPoints = true,
            // The variables pane and the watch pane both become editable.
            .supportsSetVariable = true,
            .supportsSetExpression = true,
            // The loaded-images view, which the core has always had and the
            // adapter never offered.
            .supportsModulesRequest = true,
            // The disassembly view. Without this the editor never offers it, so the
            // decoder existed and no editor could reach it.
            .supportsDisassembleRequest = true,
        });
    } else if (eq(command, "launch")) {
        try self.handleLaunch(seq, command, arguments);
    } else if (eq(command, "setBreakpoints")) {
        try self.handleSetBreakpoints(seq, command, arguments);
    } else if (eq(command, "dataBreakpointInfo")) {
        try self.handleDataBreakpointInfo(seq, command, arguments);
    } else if (eq(command, "setDataBreakpoints")) {
        try self.handleSetDataBreakpoints(seq, command, arguments);
    } else if (eq(command, "setExceptionBreakpoints")) {
        try self.respond(seq, command, empty_body);
    } else if (eq(command, "configurationDone")) {
        self.configured = true;
        try self.respond(seq, command, empty_body);
        // Everything is in place: let the program run to its first breakpoint.
        try self.resumeAnd(.cont);
    } else if (eq(command, "threads")) {
        try self.handleThreads(seq, command);
    } else if (eq(command, "stackTrace")) {
        try self.handleStackTrace(
            seq,
            command,
            threadArgument(arguments),
            if (intArgument(arguments, "startFrame")) |n| std.math.cast(usize, n) orelse 0 else 0,
            if (intArgument(arguments, "levels")) |n| blk: {
                // Zero means "all of them" in the protocol, not "none".
                const as_usize = std.math.cast(usize, n) orelse break :blk null;
                break :blk if (as_usize == 0) null else as_usize;
            } else null,
        );
    } else if (eq(command, "scopes")) {
        try self.handleScopes(seq, command, arguments);
    } else if (eq(command, "variables")) {
        try self.handleVariables(seq, command, arguments);
    } else if (eq(command, "continue")) {
        try self.respond(seq, command, .{ .allThreadsContinued = true });
        try self.resumeAnd(.cont);
    } else if (eq(command, "next") or eq(command, "stepIn") or eq(command, "stepOut")) {
        // Stepping requests name the thread to step, and the client expects
        // that thread to advance — not whichever one stopped last.
        if (threadArgument(arguments)) |tid| self.session.selectThread(tid) catch {};
        try self.respond(seq, command, empty_body);
        try self.resumeAnd(if (eq(command, "next"))
            .step_over
        else if (eq(command, "stepIn"))
            .step_in
        else
            .step_out);
    } else if (eq(command, "pause")) {
        // The interrupt itself already happened, on the reader thread, the
        // moment this request was read — see `readLoop`. By the time we get
        // here the program has usually stopped and the `stopped` event is out.
        // Acknowledging is all that is left, and it must still happen or the
        // client waits for a response that never comes.
        //
        // Requested again here for the case where it did *not* already happen:
        // a `pause` that arrives while the debuggee is stopped anyway. The flag
        // is consumed by the next resume, so the effect is "stop again as soon
        // as you start", which is the honest reading of a redundant pause.
        self.inbox.pause_requested.store(true, .release);
        try self.respond(seq, command, empty_body);
    } else if (eq(command, "attach")) {
        try self.handleAttach(seq, command, arguments);
    } else if (eq(command, "disassemble")) {
        try self.handleDisassemble(seq, command, arguments);
    } else if (eq(command, "modules")) {
        try self.handleModules(seq, command);
    } else if (eq(command, "setVariable") or eq(command, "setExpression")) {
        try self.handleSetValue(seq, command, arguments);
    } else if (eq(command, "evaluate")) {
        try self.handleEvaluate(seq, command, arguments);
    } else if (eq(command, "disconnect") or eq(command, "terminate")) {
        try self.respond(seq, command, empty_body);
        self.terminated = true;
    } else {
        // Unknown requests must still get a response or the client hangs.
        try self.respondError(seq, command, "unsupported request");
    }
}

fn handleLaunch(self: *Self, seq: i64, command: []const u8, arguments: ?std.json.Value) !void {
    const program = getString(arguments, "program") orelse {
        return self.respondError(seq, command, "launch requires a 'program' path");
    };

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(self.allocator);
    if (arguments) |a| {
        if (a == .object) {
            if (a.object.get("args")) |list| {
                if (list == .array) {
                    for (list.array.items) |item| {
                        if (item == .string) try args.append(self.allocator, item.string);
                    }
                }
            }
        }
    }

    _ = self.session.launch(program, args.items) catch |err| {
        var buffer: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "could not launch: {t}", .{err}) catch "launch failed";
        return self.respondError(seq, command, text);
    };
    self.launched = true;
    // Now that a debuggee exists, tell the reader thread where to put a
    // `pause`. Published from this thread, which is the only one that creates
    // the debugger, so the pointer is never read before it is valid.
    self.session.watchInterruptFlag(&self.inbox.pause_requested);

    if (!self.session.symbolsAvailable()) {
        try self.output("stderr", "warning: no debug info found; breakpoints by line will not bind\n");
    }
    try self.respond(seq, command, empty_body);
    // Tells the client we're ready to receive breakpoints.
    try self.event("initialized", empty_body);
}

/// `attach`, which the core has been able to do since phase 7 and the adapter
/// could not ask for. An editor's "attach to process" configuration sends this
/// instead of `launch`; everything after it is identical.
fn handleAttach(self: *Self, seq: i64, command: []const u8, arguments: ?std.json.Value) !void {
    const raw = intArgument(arguments, "processId") orelse intArgument(arguments, "pid") orelse
        return self.respondError(seq, command, "attach requires a 'processId'");
    const pid = std.math.cast(u32, raw) orelse
        return self.respondError(seq, command, "not a process id");

    _ = self.session.attach(pid) catch |err| {
        var buffer: [160]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "could not attach to {d}: {t}", .{ pid, err }) catch
            "attach failed";
        return self.respondError(seq, command, text);
    };
    self.launched = true;
    self.session.watchInterruptFlag(&self.inbox.pause_requested);

    // Said out loud, because it is the surprising half: leaving the session
    // does not kill the program we attached to.
    try self.output("stderr", "attached; the program stays alive when this session ends\n");
    try self.respond(seq, command, empty_body);
    try self.event("initialized", empty_body);
}

/// The loaded images. The core has had this since phase 6 and the CLI and MCP
/// both show it; an editor could not see it at all, which is what leaves a
/// frame with no function name unexplained — "no .pdb for this DLL" and "this
/// address is nowhere" look identical without it.
/// The editor's disassembly view.
///
/// Two things about this request make it more than a wrapper around the decoder.
///
/// **`instructionOffset` is routinely negative.** A client opening the view asks for a
/// window *around* the pc — typically fifty instructions before it. There is no way to
/// step backwards through variable-length instructions, so this is answered by
/// anchoring on the containing function's start and walking forward; see
/// `Debugger.disassembleAround`. Where there is no function to anchor on, the answer
/// simply starts at the target, which is less context and not invented context.
///
/// **The client expects exactly `instructionCount` entries.** The protocol says so, and
/// a view that gets fewer renders a short page and asks again for the same range,
/// forever. So the list is padded with entries whose text says they could not be read —
/// which is also the honest thing to show for an address that cannot be.
fn handleDisassemble(self: *Self, seq: i64, command: []const u8, arguments: ?std.json.Value) !void {
    const DapInstruction = struct {
        address: []const u8,
        instructionBytes: ?[]const u8 = null,
        instruction: []const u8,
        symbol: ?[]const u8 = null,
        location: ?struct { name: []const u8, path: []const u8 } = null,
        line: ?i64 = null,
    };

    const reference = getString(arguments, "memoryReference") orelse
        return self.respondError(seq, command, "disassemble: no memoryReference");
    const hex = if (std.mem.startsWith(u8, reference, "0x")) reference[2..] else reference;
    const base = std.fmt.parseInt(u64, hex, 16) catch
        return self.respondError(seq, command, "disassemble: memoryReference is not an address");

    const byte_offset = intArgument(arguments, "offset") orelse 0;
    const instruction_offset = intArgument(arguments, "instructionOffset") orelse 0;
    const raw_count = intArgument(arguments, "instructionCount") orelse 0;
    const count = std.math.cast(usize, raw_count) orelse
        return self.respondError(seq, command, "disassemble: instructionCount out of range");
    if (count == 0) return self.respond(seq, command, .{ .instructions = &[_]DapInstruction{} });

    // The byte offset applies before anything else, and it can be negative.
    const target = if (byte_offset >= 0)
        base +% @as(u64, @intCast(byte_offset))
    else
        base -% @as(u64, @intCast(-byte_offset));

    // A positive instruction offset means "start that many instructions later", which
    // is just a forward walk that throws the first few away.
    const before: usize = if (instruction_offset < 0)
        std.math.cast(usize, -instruction_offset) orelse 0
    else
        0;
    const skip: usize = if (instruction_offset > 0)
        std.math.cast(usize, instruction_offset) orelse 0
    else
        0;

    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var out: std.ArrayList(DapInstruction) = .empty;
    defer out.deinit(self.allocator);

    const list = self.session.disassemble(scratch, target, before, count + skip) catch
        &[_]Debugger.Instruction{};
    const usable = if (skip < list.len) list[skip..] else &[_]Debugger.Instruction{};

    for (usable) |insn| {
        if (out.items.len >= count) break;
        var bytes: std.ArrayList(u8) = .empty;
        for (insn.bytes) |byte| try bytes.print(scratch, "{x:0>2} ", .{byte});
        try out.append(self.allocator, .{
            .address = try std.fmt.allocPrint(scratch, "0x{x}", .{insn.address}),
            .instructionBytes = std.mem.trimEnd(u8, bytes.items, " "),
            .instruction = insn.text orelse "(unknown)",
            // Only on the function's first instruction: the protocol's `symbol` is the
            // label a client shows for a *location*, and repeating it on every line
            // turns the view into a column of the same name.
            .symbol = if (insn.starts_function) insn.function else null,
            .location = if (insn.line) |src| .{ .name = std.fs.path.basename(src.file), .path = src.file } else null,
            .line = if (insn.line) |src| @intCast(src.line) else null,
        });
    }

    // Pad to exactly what was asked for. The addresses are unknown past the point the
    // walk stopped, so they carry the last address it did reach — a client uses them
    // only to key rows, and inventing plausible ones would put addresses on a page that
    // do not exist.
    const last = if (usable.len > 0) usable[usable.len - 1].address else target;
    while (out.items.len < count) {
        try out.append(self.allocator, .{
            .address = try std.fmt.allocPrint(scratch, "0x{x}", .{last}),
            .instruction = "(unreadable)",
        });
    }

    try self.respond(seq, command, .{ .instructions = out.items });
}

fn handleModules(self: *Self, seq: i64, command: []const u8) !void {
    const DapModule = struct {
        id: i64,
        name: []const u8,
        addressRange: []const u8,
        symbolStatus: []const u8,
    };
    const list = self.session.modules(self.allocator) catch
        return self.respondError(seq, command, "no modules: not running");
    defer self.allocator.free(list);

    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    var out: std.ArrayList(DapModule) = .empty;
    defer out.deinit(self.allocator);

    for (list, 0..) |module, i| {
        try out.append(self.allocator, .{
            .id = @intCast(i + 1),
            .name = module.name,
            .addressRange = std.fmt.allocPrint(arena.allocator(), "0x{x}", .{module.base}) catch "0x0",
            // Three states, not two. "Not looked at yet" is the normal case for
            // a system DLL nobody has asked about, and calling it "no symbols"
            // would report a failure that never happened.
            .symbolStatus = if (module.symbols_loaded) |ok|
                (if (ok) "symbols loaded" else "no symbols found")
            else
                "not examined yet",
        });
    }
    try self.respond(seq, command, .{ .modules = out.items, .totalModules = @as(i64, @intCast(out.items.len)) });
}

fn handleSetBreakpoints(self: *Self, seq: i64, command: []const u8, arguments: ?std.json.Value) !void {
    const path = blk: {
        const a = arguments orelse break :blk null;
        if (a != .object) break :blk null;
        const source = a.object.get("source") orelse break :blk null;
        if (source != .object) break :blk null;
        const p = source.object.get("path") orelse break :blk null;
        break :blk if (p == .string) p.string else null;
    } orelse return self.respondError(seq, command, "missing source path");

    // DAP semantics: this request replaces all breakpoints for the file. We
    // clear everything because we don't track which file each one came from.
    self.session.clearAllBreakpoints() catch {};

    const Verified = struct { verified: bool, line: i64 };
    var results: std.ArrayList(Verified) = .empty;
    defer results.deinit(self.allocator);

    if (arguments.?.object.get("breakpoints")) |list| {
        if (list == .array) {
            for (list.array.items) |item| {
                const line: i64 = if (item == .object) blk: {
                    const l = item.object.get("line") orelse break :blk 0;
                    break :blk if (l == .integer) l.integer else 0;
                } else 0;
                if (line <= 0) {
                    try results.append(self.allocator, .{ .verified = false, .line = line });
                    continue;
                }

                var spec_buffer: [1024]u8 = undefined;
                const spec = std.fmt.bufPrint(&spec_buffer, "{s}:{d}", .{ path, line }) catch {
                    try results.append(self.allocator, .{ .verified = false, .line = line });
                    continue;
                };
                // VS Code has had UI for these three since forever; ignoring
                // them made the editor show a conditional breakpoint that
                // stopped unconditionally.
                const options: Session.BreakpointOptions = .{
                    .condition = objectString(item, "condition"),
                    .log_message = objectString(item, "logMessage"),
                    .ignore_count = hitConditionToIgnoreCount(objectString(item, "hitCondition")),
                };
                if (self.session.setBreakpoint(spec, options)) |bound| {
                    // The line may move: a blank line or comment has no code,
                    // so the breakpoint binds to the next line that does.
                    try results.append(self.allocator, .{
                        .verified = true,
                        .line = if (bound.line) |l| @intCast(l) else line,
                    });
                } else |_| {
                    try results.append(self.allocator, .{ .verified = false, .line = line });
                }
            }
        }
    }
    try self.respond(seq, command, .{ .breakpoints = results.items });
}

/// The client asks whether a variable can be watched before offering the menu
/// entry. Answering honestly here is what keeps "Break on Value Change" from
/// appearing on variables we would then fail to watch — a register-resident
/// local, or anything bigger than eight bytes.
fn handleDataBreakpointInfo(
    self: *Self,
    seq: i64,
    command: []const u8,
    arguments: ?std.json.Value,
) !void {
    const name = getString(arguments, "name") orelse
        return self.respond(seq, command, .{ .dataId = null, .description = "no variable named" });

    const dbg = if (self.session.debugger) |*d| d else
        return self.respond(seq, command, .{ .dataId = null, .description = "not running" });

    const target = dbg.resolveWatchTarget(name, dbg.currentFrameView() catch {
        return self.respondError(seq, command, "no frame to resolve the name in");
    }) catch |err| {
        var buffer: [128]u8 = undefined;
        const why = std.fmt.bufPrint(&buffer, "cannot watch {s}: {t}", .{ name, err }) catch "cannot watch";
        return self.respond(seq, command, .{ .dataId = null, .description = why });
    };
    if (target.size == 0 or target.size > 8) {
        return self.respond(seq, command, .{
            .dataId = null,
            .description = "hardware watchpoints cover at most 8 bytes",
        });
    }

    // The dataId is opaque to the client and comes back verbatim in
    // setDataBreakpoints, so the variable name is all we need to put in it.
    try self.respond(seq, command, .{
        .dataId = name,
        .description = name,
        .accessTypes = &[_][]const u8{ "write", "readWrite" },
        .canPersist = false,
    });
}

/// Like `setBreakpoints`, this request replaces the whole set.
fn handleSetDataBreakpoints(
    self: *Self,
    seq: i64,
    command: []const u8,
    arguments: ?std.json.Value,
) !void {
    for (0..4) |slot| self.session.clearWatchpoint(@intCast(slot)) catch {};

    const Verified = struct { verified: bool, message: ?[]const u8 = null };
    var results: std.ArrayList(Verified) = .empty;
    defer results.deinit(self.allocator);

    if (arguments) |a| {
        if (a == .object) {
            if (a.object.get("breakpoints")) |list| {
                if (list == .array) {
                    for (list.array.items) |item| {
                        const id = if (item == .object) blk: {
                            const v = item.object.get("dataId") orelse break :blk null;
                            break :blk if (v == .string) v.string else null;
                        } else null;
                        const access = if (item == .object) blk: {
                            const v = item.object.get("accessType") orelse break :blk "write";
                            break :blk if (v == .string) v.string else "write";
                        } else "write";

                        const spec = id orelse {
                            try results.append(self.allocator, .{ .verified = false });
                            continue;
                        };
                        if (self.session.setWatchpoint(spec, eq(access, "readWrite"))) |_| {
                            try results.append(self.allocator, .{ .verified = true });
                        } else |_| {
                            // Running out of the four slots is the common case,
                            // and the client shows this text next to the greyed
                            // marker instead of silently dropping it.
                            try results.append(self.allocator, .{
                                .verified = false,
                                .message = "no free hardware watchpoint slot (there are 4)",
                            });
                        }
                    }
                }
            }
        }
    }
    try self.respond(seq, command, .{ .breakpoints = results.items });
}

/// The real thread list. This used to be one hard-coded entry called "main",
/// so a multithreaded program looked single-threaded in the editor and every
/// stop in a worker was attributed to the wrong row.
fn handleThreads(self: *Self, seq: i64, command: []const u8) !void {
    const list = self.session.threads(self.allocator) catch {
        // Before launch there is no process to ask; DAP clients call `threads`
        // anyway, and an error response makes some of them give up.
        return self.respond(seq, command, .{
            .threads = &[_]struct { id: i64, name: []const u8 }{
                .{ .id = unknown_thread_id, .name = "main" },
            },
        });
    };
    defer self.allocator.free(list);

    const DapThread = struct { id: i64, name: []const u8 };
    var threads: std.ArrayList(DapThread) = .empty;
    defer threads.deinit(self.allocator);
    // Names are arena-allocated for the length of the response only.
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();

    for (list) |thread| {
        const name = std.fmt.allocPrint(arena.allocator(), "#{d} ({d}) {s}", .{
            thread.index,
            thread.id,
            thread.function orelse "???",
        }) catch "thread";
        try threads.append(self.allocator, .{ .id = @intCast(thread.id), .name = name });
    }
    try self.respond(seq, command, .{ .threads = threads.items });
}

/// DAP puts `threadId` on stackTrace, variables, and the stepping requests.
/// Ignoring it answered every question about the thread that last stopped,
/// which is the wrong one as soon as the user clicks another row.
fn threadArgument(arguments: ?std.json.Value) ?u32 {
    const a = arguments orelse return null;
    if (a != .object) return null;
    const value = a.object.get("threadId") orelse return null;
    if (value != .integer) return null;
    return std.math.cast(u32, value.integer);
}

/// An integer argument by name, or null. `frameId` and `variablesReference`
/// both arrive this way.
fn intArgument(arguments: ?std.json.Value, name: []const u8) ?i64 {
    const a = arguments orelse return null;
    if (a != .object) return null;
    const value = a.object.get(name) orelse return null;
    return if (value == .integer) value.integer else null;
}

/// Resolve a client-supplied `frameId` back to the frame it was minted for.
///
/// Null when the id is unknown — a stale one from before the last stop, or a
/// number the client invented. The callers treat that as "the current frame"
/// rather than as an error, because an editor sending an id we no longer
/// recognise is a race, not a bug in the request.
fn frameRef(self: *Self, id: ?i64) ?FrameRef {
    const raw = id orelse return null;
    if (raw < 1) return null;
    const index: usize = @intCast(raw - 1);
    if (index >= self.frame_refs.items.len) return null;
    return self.frame_refs.items[index];
}

/// The id for one frame, minted once per stop and stable for the rest of it.
///
/// Stable matters: an editor asks for one thread's stack, then another's, then
/// sends back an id from the first. Re-minting per request would have made that
/// id mean a frame of the wrong thread.
fn frameId(self: *Self, thread_id: u32, index: u32) !i64 {
    for (self.frame_refs.items, 0..) |ref, i| {
        switch (ref) {
            .frame => |f| if (f.thread_id == thread_id and f.index == index) return @intCast(i + 1),
            .value => {},
        }
    }
    try self.frame_refs.append(self.allocator, .{
        .frame = .{ .thread_id = thread_id, .index = index },
    });
    return @intCast(self.frame_refs.items.len);
}

/// A handle for opening one composite value.
///
/// Not deduplicated, unlike frames: two variables can share an address (a union,
/// a pointer to a field) and mean different things to the user, and collapsing
/// them would make one row's arrow open the other's contents.
fn valueId(self: *Self, ref: FrameRef) !i64 {
    try self.frame_refs.append(self.allocator, ref);
    return @intCast(self.frame_refs.items.len);
}

fn handleScopes(self: *Self, seq: i64, command: []const u8, arguments: ?std.json.Value) !void {
    // The reference handed back is the frameId itself. One number instead of two
    // tables, and it makes the `variables` request that follows carry the frame
    // it was opened for — which is the whole point.
    const reference = intArgument(arguments, "frameId") orelse 0;
    try self.respond(seq, command, .{
        .scopes = &[_]struct {
            name: []const u8,
            variablesReference: i64,
            expensive: bool,
        }{
            .{ .name = "Locals", .variablesReference = reference, .expensive = false },
        },
    });
}

/// `startFrame` and `levels` are the protocol's paging, and they were ignored — a
/// client asking for one frame got all of them.
///
/// Harmless for a client that pages by choice, and not harmless for one that pages
/// because it means it: `totalFrames` is supposed to say how deep the stack really is
/// while `stackFrames` carries only the window asked for, and answering with everything
/// makes those two disagree about what was returned.
fn handleStackTrace(
    self: *Self,
    seq: i64,
    command: []const u8,
    thread_id: ?u32,
    start_frame: usize,
    levels: ?usize,
) !void {
    const frames = self.session.backtrace(self.allocator, 64, thread_id) catch |err| {
        // An *error*, not an empty stack.
        //
        // This used to answer `success: true` with `stackFrames: ""` — an empty
        // string where the protocol requires an array (`&[_]u8{}` is a `[]const
        // u8`, which serializes as a string). The editor's call stack pane went
        // blank, which reads as "this thread has no stack" rather than "the
        // request failed".
        var buffer: [128]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "no stack trace: {t}", .{err}) catch
            "no stack trace";
        return self.respondError(seq, command, text);
    };
    defer self.allocator.free(frames);

    const DapFrame = struct {
        id: i64,
        name: []const u8,
        line: i64,
        column: i64,
        source: ?struct { name: []const u8, path: []const u8 },
        /// `subtle` is how DAP says "this frame is not quite like the others".
        /// An inlined frame has no return address of its own, and a reader who
        /// takes it for a physical one goes looking for something that is not
        /// there.
        presentationHint: []const u8,
        /// Where this frame's code is, as a `memoryReference` the client can send
        /// straight back in a `disassemble` request.
        ///
        /// WITHOUT THIS THE DISASSEMBLY VIEW IS UNREACHABLE. VS Code anchors it on the
        /// frame the user has selected, and the only address it has for a frame is this
        /// field — so advertising `supportsDisassembleRequest` and omitting it offers a
        /// feature no editor can open. The capability and the reference are one change,
        /// not two.
        instructionPointerReference: []const u8,
    };
    var list: std.ArrayList(DapFrame) = .empty;
    defer list.deinit(self.allocator);
    // For the address strings, which have to outlive the loop and die with the
    // response.
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();

    // Minted fresh for this stack. The ids the client gets back are indices into
    // this table, so `scopes`/`variables`/`evaluate` can name the exact frame the
    // user clicked instead of guessing.
    const tid = thread_id orelse (self.session.currentThread() catch 0);

    // The window the client asked for. `frameId` still names the frame's real depth,
    // because ids are minted from `frame.index` and not from a position in this page —
    // paging must not change what an id means.
    const from = @min(start_frame, frames.len);
    const to = if (levels) |n| @min(from +| n, frames.len) else frames.len;

    for (frames[from..to]) |frame| {
        try list.append(self.allocator, .{
            .id = try self.frameId(tid, frame.index),
            .name = frame.function orelse "???",
            .line = if (frame.line) |l| @intCast(l) else 0,
            .column = 1,
            .source = if (frame.file) |f| .{
                .name = std.fs.path.basename(f),
                .path = f,
            } else null,
            .presentationHint = if (frame.inlined) "subtle" else "normal",
            .instructionPointerReference = try std.fmt.allocPrint(
                arena.allocator(),
                "0x{x}",
                .{frame.address},
            ),
        });
    }
    try self.respond(seq, command, .{
        .stackFrames = list.items,
        // The depth of the *whole* stack, not of this page. That is what the field
        // means, and it is how a client knows whether to ask for more.
        .totalFrames = @as(i64, @intCast(frames.len)),
    });
}

fn handleVariables(self: *Self, seq: i64, command: []const u8, arguments: ?std.json.Value) !void {
    const DapVariable = struct {
        name: []const u8,
        value: []const u8,
        type: []const u8,
        variablesReference: i64,
    };
    // The reference is the handle `scopes` (or an expandable variable) handed
    // out. A `variables` request carries no `threadId` at all, which is why
    // reading one here answered every request from whichever frame the debugger
    // happened to be sitting on.
    const ref = self.frameRef(intArgument(arguments, "variablesReference"));
    const thread: ?u32 = if (ref) |r| switch (r) {
        inline else => |x| x.thread_id,
    } else null;
    const frame: ?usize = if (ref) |r| switch (r) {
        inline else => |x| x.index,
    } else null;

    const vars = (if (ref) |r| switch (r) {
        .frame => self.session.variables(self.allocator, thread, frame),
        // Opening a value rather than a frame: the same shape comes back, so
        // everything below is shared.
        .value => |v| self.session.childrenOf(
            self.allocator,
            thread,
            frame,
            v.address,
            v.type_index,
        ),
    } else self.session.variables(self.allocator, thread, frame)) catch {
        // An empty list is a legitimate answer here — a frame can genuinely have
        // no locals in scope — so this stays a success. Typed empty slice, not
        // `&[_]u8{}`: that serialized as `""` instead of `[]`.
        return self.respond(seq, command, .{ .variables = &[_]DapVariable{} });
    };
    defer Session.freeVariables(self.allocator, vars);

    var list: std.ArrayList(DapVariable) = .empty;
    defer list.deinit(self.allocator);
    for (vars) |v| {
        // Zero means "nothing to open", which is what every variable used to
        // get: the pane was a flat list of finished strings, and a struct with
        // more fields than the renderer prints was simply not reachable.
        const reference: i64 = if (v.expandable) try self.valueId(.{ .value = .{
            .thread_id = thread orelse 0,
            .index = frame orelse 0,
            .address = v.address,
            .type_index = v.type_index,
        } }) else 0;
        try list.append(self.allocator, .{
            .name = v.name,
            .value = v.value,
            .type = v.type_name,
            .variablesReference = reference,
        });
    }
    try self.respond(seq, command, .{ .variables = list.items });
}

/// `setVariable` (edit in the variables pane) and `setExpression` (edit in the
/// watch pane). Two requests, one operation: both name a place and a new value.
///
/// They differ only in where the place comes from. `setVariable` gives a `name`
/// relative to a scope's `variablesReference`; `setExpression` gives a full
/// expression and a `frameId`. Both resolve to the same frame-scoped lvalue, so
/// they share everything after that.
fn handleSetValue(self: *Self, seq: i64, command: []const u8, arguments: ?std.json.Value) !void {
    const value = getString(arguments, "value") orelse
        return self.respondError(seq, command, "missing value");
    const target = getString(arguments, "name") orelse getString(arguments, "expression") orelse
        return self.respondError(seq, command, "missing name");

    const ref = self.frameRef(intArgument(arguments, "variablesReference") orelse
        intArgument(arguments, "frameId"));

    const written = self.session.setValue(
        self.allocator,
        target,
        value,
        if (ref) |r| switch (r) { inline else => |x| x.thread_id } else null,
        if (ref) |r| switch (r) { inline else => |x| x.index } else null,
    ) catch |err| {
        // Named, not generic. The client shows this string in the cell the user
        // just typed into, and "ValueOutOfRange" tells them what to do next
        // where "could not set" does not.
        var buffer: [160]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "cannot set {s}: {t}", .{ target, err }) catch
            "cannot set";
        return self.respondError(seq, command, text);
    };
    defer self.allocator.free(written.rendered);

    // The protocol wants the resulting value back so the pane can refresh from
    // the debuggee rather than from what was typed.
    try self.respond(seq, command, .{ .value = written.rendered, .variablesReference = 0 });
}

fn handleEvaluate(self: *Self, seq: i64, command: []const u8, arguments: ?std.json.Value) !void {
    const expression = getString(arguments, "expression") orelse
        return self.respondError(seq, command, "missing expression");

    // Hover and the watch pane both send the frame the user is looking at.
    // Ignoring it evaluated `total` against frame 0 while the editor showed
    // frame 2 — the same lie as `variables`, one expression at a time.
    const ref = self.frameRef(intArgument(arguments, "frameId"));
    const text = self.session.evaluate(
        self.allocator,
        expression,
        if (ref) |r| switch (r) { inline else => |x| x.thread_id } else null,
        if (ref) |r| switch (r) { inline else => |x| x.index } else null,
    ) catch
        return self.respondError(seq, command, "cannot evaluate");
    defer self.allocator.free(text);

    try self.respond(seq, command, .{ .result = text, .variablesReference = 0 });
}

/// Resume, then report where we ended up. DAP is event-driven: the response
/// to `continue` only acknowledges the request; the interesting part is the
/// `stopped` event that follows.
fn resumeAnd(self: *Self, kind: Session.ResumeKind) !void {
    if (!self.launched or self.session.state == .exited) return;

    const stop = self.session.resumeExecution(kind) catch |err| {
        var buffer: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "debugger error: {t}\n", .{err}) catch "error\n";
        try self.output("stderr", text);
        return;
    };
    try self.flushProgramOutput();

    // Every frame id the client holds refers to the stack we just left. Honouring
    // one afterwards would answer about a frame that is gone, using a number the
    // editor still shows.
    self.frame_refs.clearRetainingCapacity();

    // The thread that actually stopped, not a constant: with several threads
    // running, the editor highlights whichever row this names.
    const stopped_thread: i64 = if (stop.thread_id == 0)
        unknown_thread_id
    else
        @intCast(stop.thread_id);

    switch (stop.reason) {
        .exited => {
            try self.event("exited", .{ .exitCode = @as(i64, @intCast(stop.exit_code orelse 0)) });
            try self.event("terminated", empty_body);
        },
        .exception => try self.event("stopped", .{
            .reason = "exception",
            .threadId = stopped_thread,
            .allThreadsStopped = true,
            .description = "exception",
        }),
        .breakpoint => try self.event("stopped", .{
            .reason = "breakpoint",
            .threadId = stopped_thread,
            .allThreadsStopped = true,
        }),
        .watchpoint => try self.event("stopped", .{
            .reason = "data breakpoint",
            .threadId = stopped_thread,
            .allThreadsStopped = true,
            .description = stop.watch_label orelse "watched memory changed",
        }),
        .entry => try self.event("stopped", .{
            .reason = "entry",
            .threadId = stopped_thread,
            .allThreadsStopped = true,
        }),
        // `pause` is the protocol's word for it, and the editor uses it to
        // decide what the toolbar looks like. Reporting this as a step — which
        // is what it did before, by falling through — would have VS Code show a
        // program that had stepped, on a line the user never asked to reach.
        .interrupted => try self.event("stopped", .{
            .reason = "pause",
            .threadId = stopped_thread,
            .allThreadsStopped = true,
            .description = if (stop.timed_out)
                "the program had not stopped on its own"
            else
                "paused",
        }),
        else => try self.event("stopped", .{
            .reason = "step",
            .threadId = stopped_thread,
            .allThreadsStopped = true,
        }),
    }
}

/// Forward anything the debuggee printed to the client's debug console, plus
/// whatever the debugger itself has to say (logpoints).
fn flushProgramOutput(self: *Self) !void {
    const log = self.session.takeDebuggerLog();
    // "console" rather than "stdout": the client styles it differently, which is
    // right — a logpoint is the debugger talking, not the program.
    if (log.len > 0) try self.output("console", log);
    const text = self.session.takeOutput();
    if (text.len == 0) return;
    try self.output("stdout", text);
}

fn output(self: *Self, category: []const u8, text: []const u8) !void {
    try self.event("output", .{ .category = category, .output = text });
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn objectString(value: std.json.Value, key: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const field = value.object.get(key) orelse return null;
    if (field != .string or field.string.len == 0) return null;
    return field.string;
}

/// DAP's `hitCondition` is an expression; VS Code's own UI produces a bare
/// count meaning "stop on the Nth hit", which maps onto skipping N-1. Anything
/// fancier (">5", "%3") is not supported, and is ignored rather than
/// misinterpreted — a breakpoint that stops on the wrong hit is harder to
/// notice than one that stops on every hit.
fn hitConditionToIgnoreCount(text: ?[]const u8) u32 {
    const raw = text orelse return 0;
    const n = std.fmt.parseInt(u32, std.mem.trim(u8, raw, " \t"), 10) catch return 0;
    return if (n > 0) n - 1 else 0;
}

test "readMessage: a malformed frame is an error, never an allocation on trust" {
    const testing = std.testing;
    const gpa = testing.allocator;

    // The good case first, so the test cannot pass by rejecting everything.
    {
        var reader: std.Io.Reader = .fixed("Content-Length: 2\r\n\r\n{}");
        const body = try readMessage(gpa, &reader);
        defer gpa.free(body);
        try testing.expectEqualStrings("{}", body);
    }

    // FOUND BY FUZZING: this asked the allocator for a terabyte and took the
    // adapter down with an OutOfMemory it could do nothing about. The length
    // comes from outside; it does not get to drive an allocation unchecked.
    {
        var reader: std.Io.Reader = .fixed("Content-Length: 999999999999\r\n\r\n{}");
        try testing.expectError(error.MessageTooLarge, readMessage(gpa, &reader));
    }
    {
        var reader: std.Io.Reader = .fixed("Content-Length: -5\r\n\r\n{}");
        try testing.expectError(error.Overflow, readMessage(gpa, &reader));
    }
    {
        var reader: std.Io.Reader = .fixed("Content-Length: abc\r\n\r\n{}");
        try testing.expectError(error.InvalidCharacter, readMessage(gpa, &reader));
    }
    {
        var reader: std.Io.Reader = .fixed("Nonsense: 1\r\n\r\n{}");
        try testing.expectError(error.MissingContentLength, readMessage(gpa, &reader));
    }
    // A body shorter than the header claims: the read must fail rather than hand
    // back a buffer with uninitialised tail bytes as if it were a message.
    {
        var reader: std.Io.Reader = .fixed("Content-Length: 100\r\n\r\n{}");
        try testing.expectError(error.EndOfStream, readMessage(gpa, &reader));
    }
    // Exactly at the cap is still refused only above it, and a zero-length body
    // is a valid frame, not a crash.
    {
        var reader: std.Io.Reader = .fixed("Content-Length: 0\r\n\r\n");
        const body = try readMessage(gpa, &reader);
        defer gpa.free(body);
        try testing.expectEqual(@as(usize, 0), body.len);
    }
}

test "hitConditionToIgnoreCount: 'stop on the Nth hit' means skip N-1" {
    const testing = std.testing;
    try testing.expectEqual(@as(u32, 0), hitConditionToIgnoreCount(null));
    try testing.expectEqual(@as(u32, 0), hitConditionToIgnoreCount("1"));
    try testing.expectEqual(@as(u32, 4), hitConditionToIgnoreCount("5"));
    try testing.expectEqual(@as(u32, 4), hitConditionToIgnoreCount(" 5 "));
    // Zero is not a hit number. Underflowing to 4294967295 would make the
    // breakpoint never fire, which looks exactly like a broken breakpoint.
    try testing.expectEqual(@as(u32, 0), hitConditionToIgnoreCount("0"));
    // Forms we do not implement are ignored rather than half-read: stopping on
    // every hit is noticeable, stopping on the wrong hit is not.
    try testing.expectEqual(@as(u32, 0), hitConditionToIgnoreCount(">5"));
    try testing.expectEqual(@as(u32, 0), hitConditionToIgnoreCount("%3"));
    try testing.expectEqual(@as(u32, 0), hitConditionToIgnoreCount("-2"));
    try testing.expectEqual(@as(u32, 0), hitConditionToIgnoreCount(""));
    // Bigger than u32: parseInt fails and we fall back to stopping every time.
    try testing.expectEqual(@as(u32, 0), hitConditionToIgnoreCount("99999999999999999999"));
}

fn getString(arguments: ?std.json.Value, key: []const u8) ?[]const u8 {
    const a = arguments orelse return null;
    if (a != .object) return null;
    const value = a.object.get(key) orelse return null;
    return if (value == .string) value.string else null;
}
