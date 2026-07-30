//! MCP server: lets an AI agent drive the debugger.
//!
//! Same session core as the DAP adapter, different envelope: MCP is JSON-RPC
//! 2.0 with one JSON object per line (no Content-Length framing).
//!
//! The caller is an agent rather than an editor, so every tool answers with
//! text a model can read directly: a resume reports the program's output, the
//! stop location and the source line in one response, with no follow-up call
//! needed to find out where execution landed.
//!
//! `debug_continue` blocks until the debuggee stops **or until its deadline**.
//! An agent cannot interrupt itself — its request is unanswered, so nothing it
//! sends afterwards is read — which is why the deadline exists and why it has a
//! default. Against a program that loops forever the call comes back saying so,
//! with the program stopped where it was, instead of never coming back.

const std = @import("std");
const Session = @import("../session/Session.zig");
const Debugger = @import("../core/Debugger.zig");
const x86 = @import("../x86.zig");

const Self = @This();

const protocol_version = "2024-11-05";

/// `.{}` is an empty *tuple* and serializes as `[]`. JSON Schema and the MCP
/// handshake both require `{}` there, so use a real empty struct.
const empty: struct {} = .{};

allocator: std.mem.Allocator,
io: std.Io,
session: Session,
out: *std.Io.Writer,
launched: bool = false,

pub fn run(allocator: std.mem.Allocator, io: std.Io) !void {
    var in_buffer: [1024 * 1024]u8 = undefined;
    var out_buffer: [256 * 1024]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(io, &in_buffer);
    var stdout = std.Io.File.stdout().writer(io, &out_buffer);

    var self: Self = .{
        .allocator = allocator,
        .io = io,
        .session = Session.init(allocator, io),
        .out = &stdout.interface,
    };
    defer self.session.deinit();

    while (true) {
        const line = stdin.interface.takeDelimiter('\n') catch |err| switch (err) {
            // A request longer than the buffer used to end the server without a
            // word, which to an agent looks like the debugger dying for no
            // reason. Skip the request and carry on. The line has to be drained
            // first: `takeDelimiter` consumes nothing on this error, so a plain
            // `continue` would spin on it forever.
            error.StreamTooLong => {
                std.debug.print("mcp: request longer than {d} bytes; skipped\n", .{in_buffer.len});
                skipLine(&stdin.interface);
                continue;
            },
            error.ReadFailed => break,
        } orelse break;
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) continue;

        const parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch {
            continue; // notifications we can't parse are not worth an error
        };
        defer parsed.deinit();

        self.dispatch(parsed.value) catch |err| {
            std.debug.print("mcp: {t}\n", .{err});
        };
    }
}

/// Throw away everything up to and including the next newline. There is no
/// discard-to-delimiter in the reader API, and the tail of an over-long line is
/// still coming, so a byte loop is the whole of it.
fn skipLine(reader: *std.Io.Reader) void {
    while (true) {
        const byte = reader.takeByte() catch return; // EOF: nothing left to skip
        if (byte == '\n') return;
    }
}

fn send(self: *Self, value: anytype) !void {
    try self.out.print("{f}\n", .{std.json.fmt(value, .{})});
    try self.out.flush();
}

fn dispatch(self: *Self, message: std.json.Value) !void {
    if (message != .object) return;
    const object = message.object;
    const method = if (object.get("method")) |m| switch (m) {
        .string => |s| s,
        else => return,
    } else return;
    // Notifications carry no id and must not be answered.
    const id = object.get("id");

    if (eq(method, "initialize")) {
        return self.send(.{
            .jsonrpc = "2.0",
            .id = id,
            .result = .{
                .protocolVersion = protocol_version,
                .capabilities = .{ .tools = empty },
                .serverInfo = .{ .name = "bugzap", .version = "0.1.0" },
            },
        });
    }
    if (eq(method, "tools/list")) return self.sendToolList(id);
    if (eq(method, "tools/call")) return self.callTool(id, object.get("params"));
    if (std.mem.startsWith(u8, method, "notifications/")) return; // nothing to do

    if (id != null) try self.send(.{
        .jsonrpc = "2.0",
        .id = id,
        .@"error" = .{ .code = -32601, .message = "method not found" },
    });
}

/// Tool descriptions are the agent's only documentation, so they say what the
/// tool answers with, not just what it does.
fn sendToolList(self: *Self, id: ?std.json.Value) !void {
    const string_prop = .{ .type = "string" };
    const thread_id_prop = .{
        .type = "integer",
        .description = "Thread id as reported by debug_threads",
    };
    const frame_index_prop = .{
        .type = "integer",
        .description = "Which frame of the call stack to answer about, as numbered by debug_backtrace (0 = innermost). Defaults to 0.",
    };
    const timeout_prop = .{
        .type = "integer",
        .description = "Give up waiting after this many milliseconds and break into the program where it is. Defaults to 30000. Pass 0 to wait indefinitely, which will never return if the program never stops.",
    };
    try self.send(.{
        .jsonrpc = "2.0",
        .id = id,
        .result = .{
            .tools = .{
                .{
                    .name = "debug_launch",
                    .description = "Start a Zig program under the debugger and stop before it runs. Returns whether debug symbols were found. Call this first.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{
                            .program = .{ .type = "string", .description = "Path to the executable to debug" },
                            .args = .{ .type = "string", .description = "Optional space-separated arguments for the program" },
                        },
                        .required = .{"program"},
                    },
                },
                .{
                    .name = "debug_attach",
                    .description = "Attach to a program that is already running, given its process id, and stop it where it currently is. Use this instead of debug_launch when the program is a running service, or when it was started outside the debugger. The program stays alive when you call debug_detach or when this server exits; it is never killed on your behalf.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{ .pid = .{ .type = "integer", .description = "Process id to attach to" } },
                        .required = .{"pid"},
                    },
                },
                .{
                    .name = "debug_open_dump",
                    .description = "Open a Windows minidump (.dmp) and inspect the crash it recorded: threads, backtraces, locals and memory, exactly as for a live process. Nothing in a dump can run, so stepping, continuing and breakpoints are refused. Use this for a crash you cannot reproduce.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{ .path = .{ .type = "string", .description = "Path to the .dmp file" } },
                        .required = .{"path"},
                    },
                },
                .{
                    .name = "debug_write_dump",
                    .description = "Write a minidump of the running program to a file, with full memory. Useful before letting a crashed program go, or to hand the state to someone else. Breakpoints are removed from the snapshot so the dump shows the program's real code.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{ .path = .{ .type = "string", .description = "Where to write the .dmp" } },
                        .required = .{"path"},
                    },
                },
                .{
                    .name = "debug_detach",
                    .description = "Stop debugging and leave the program running. Removes every breakpoint and watchpoint first — a breakpoint left behind would crash the program later, with no debugger to catch it. Nothing can be inspected after this.",
                    .inputSchema = .{ .type = "object", .properties = empty },
                },
                .{
                    .name = "debug_set_breakpoint",
                    .description = "Set a breakpoint. Location can be 'file.zig:42', a function name like 'main', or a hex address. Function breakpoints skip the prologue so arguments are readable. Optionally: condition (an expression that must hold, e.g. 'i > 3'), ignore_count (skip that many qualifying hits), log_message (print it and keep running instead of stopping; {expr} is evaluated), temporary (delete it once it has actually stopped the program — a hit its condition rejected does not count). Setting a breakpoint again on the same location updates these.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{
                            .location = string_prop,
                            .condition = string_prop,
                            .ignore_count = .{ .type = "integer" },
                            .log_message = string_prop,
                            .temporary = .{ .type = "boolean" },
                        },
                        .required = .{"location"},
                    },
                },
                .{
                    .name = "debug_clear_breakpoint",
                    .description = "Remove a breakpoint previously set at this location.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{ .location = string_prop },
                        .required = .{"location"},
                    },
                },
                .{
                    .name = "debug_continue",
                    .description = "Resume until the next breakpoint or exit. Returns the stop location, the source line, and any output the program printed. If the program has not stopped within timeout_ms (30 seconds by default), the debugger breaks into it and says so, rather than never answering.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{ .timeout_ms = timeout_prop },
                    },
                },
                .{
                    .name = "debug_step",
                    .description = "Advance one source line. mode: 'over' runs calls whole (default), 'into' follows them, 'out' runs until the current function returns, 'instruction' is a single machine instruction, 'until' is like 'over' but never lands back on an earlier line of the same function — use it to get out of a loop instead of stepping once per iteration.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{
                            .mode = .{
                                .type = "string",
                                .description = "over | into | out | instruction | until",
                            },
                            .timeout_ms = timeout_prop,
                        },
                    },
                },
                .{
                    .name = "debug_run_to",
                    .description = "Run to a location, or to wherever the current function returns — whichever happens first. Use this instead of a breakpoint plus continue when you only want to get somewhere once: a line that this call never reaches (a branch not taken, a loop that exits early) stops on the return rather than running the program to the end.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{
                            .location = string_prop,
                            .timeout_ms = timeout_prop,
                        },
                        .required = .{"location"},
                    },
                },
                .{
                    .name = "debug_return",
                    .description = "Pop the current frame WITHOUT running the rest of it, leaving execution at the return address. Everything the function had left to do — assignments, defers, frees — does not happen, so the program's state afterwards is not a state it could have reached on its own. rax is left untouched rather than faking a return value: use debug_set_register if the caller needs a specific one. Refused unless the caller's frame can be reconstructed with confidence.",
                    .inputSchema = .{ .type = "object", .properties = empty },
                },
                .{
                    .name = "debug_locals",
                    .description = "Show a frame's variables and parameters with their values, rendered in Zig syntax (slices show contents, optionals show the value or null, tagged unions show the active variant). Defaults to the innermost frame of the selected thread; pass frame_index to inspect a caller further up the stack, or thread_id for another thread.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{
                            .thread_id = thread_id_prop,
                            .frame_index = frame_index_prop,
                        },
                    },
                },
                .{
                    .name = "debug_backtrace",
                    .description = "Show the call stack with function names, files and line numbers. Defaults to the selected thread; pass thread_id for another one.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{ .thread_id = thread_id_prop },
                    },
                },
                .{
                    .name = "debug_set_watchpoint",
                    .description = "Stop when a variable or address is written to. location is a variable in the current frame (its type gives the size) or a hex address. Set mode to 'read_write' to also stop on reads. Hardware-backed: four at a time, at most 8 aligned bytes each. The stop lands on the instruction *after* the access.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{
                            .location = string_prop,
                            .mode = .{ .type = "string", .description = "write (default) | read_write" },
                        },
                        .required = .{"location"},
                    },
                },
                .{
                    .name = "debug_clear_watchpoint",
                    .description = "Remove a watchpoint by the number debug_set_watchpoint reported. With no argument, lists the watchpoints currently set.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{ .number = .{ .type = "integer" } },
                    },
                },
                .{
                    .name = "debug_threads",
                    .description = "List the debugged program's threads and where each one is stopped. Pass select with a thread id to make it the thread every other tool reports on.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{ .select = thread_id_prop },
                    },
                },
                .{
                    .name = "debug_evaluate",
                    .description = "Evaluate a read-only expression in a frame and show the result, rendered in Zig syntax. Supports field access (a.b.c), indexing with bounds checking (arr[i], slice[i]), dereference (*ptr or ptr.*), optional unwrap (maybe.?), slice.len and slice.ptr, address-of (&x), integer and float arithmetic, and comparisons. Cannot call functions or assign — evaluating never changes the program's behaviour. Names resolve in the innermost frame unless frame_index says otherwise.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{
                            .expression = string_prop,
                            .thread_id = thread_id_prop,
                            .frame_index = frame_index_prop,
                        },
                        .required = .{"expression"},
                    },
                },
                .{
                    .name = "debug_set_variable",
                    .description = "Change a variable, field or element in the debugged program: target is anything debug_evaluate accepts as storage (count, nested.point.x, list.items[2], ptr.*). Integers, floats, booleans, enums and pointers only; assigning to a struct, array or slice is refused rather than partially written. A value the type cannot hold is refused rather than truncated. Returns what the program reads back afterwards, which is the proof the write landed.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{
                            .target = string_prop,
                            .value = .{ .type = "string", .description = "The new value, as you would write it in Zig source: 42, -1, 0x1f, 3.5, true" },
                            .thread_id = thread_id_prop,
                            .frame_index = frame_index_prop,
                        },
                        .required = .{ "target", "value" },
                    },
                },
                .{
                    .name = "debug_set_register",
                    .description = "Set one x86-64 register of the selected thread: rip, rsp, rbp, rax..r15, eflags. Changing rip or rsp redirects execution and can crash the program; that is on purpose and is sometimes the point.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{
                            .register = .{ .type = "string", .description = "Register name, with or without a leading $" },
                            .value = .{ .type = "string", .description = "New value: decimal, or 0x-prefixed hex" },
                            .thread_id = thread_id_prop,
                        },
                        .required = .{ "register", "value" },
                    },
                },
                .{
                    .name = "debug_write_memory",
                    .description = "Write raw bytes to an address in the debugged program. bytes is hex, two characters per byte, optionally space separated ('90 90' or '9090'). Breakpoints inside the range survive: the byte is recorded as the program's own and the trap stays armed.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{
                            .address = .{ .type = "string", .description = "Address, 0x-prefixed hex" },
                            .bytes = .{ .type = "string", .description = "Hex bytes to write" },
                        },
                        .required = .{ "address", "bytes" },
                    },
                },
                .{
                    .name = "debug_registers",
                    .description = "Dump the x86-64 registers of the current thread.",
                    .inputSchema = .{ .type = "object", .properties = empty },
                },
                .{
                    .name = "debug_modules",
                    .description = "List the images loaded into the debugged process: the exe and every DLL, with the address range each one occupies and whether its debug symbols were found. Use it when a backtrace frame or a breakpoint location has no function name — the module tells you whether debug info for that address exists at all. Symbols are loaded on first use, so a module can be listed as not yet examined.",
                    .inputSchema = .{ .type = "object", .properties = empty },
                },
                .{
                    .name = "debug_read_memory",
                    .description = "Hexdump memory of the debugged process. address is hex (0x...), length defaults to 64 bytes.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{
                            .address = string_prop,
                            .length = .{ .type = "integer" },
                        },
                        .required = .{"address"},
                    },
                },
                .{
                    .name = "debug_examine_memory",
                    .description = "Read memory as typed units instead of a hexdump. format is a GDB-style spec: a count, a format letter (x hex, d signed, u unsigned, c char, s string) and a size letter (b 1 byte, h 2, w 4, g 8) in any order — '16xw' is sixteen four-byte words in hex, '4dg' four signed 8-byte numbers, '2s' two NUL-terminated strings. Use this when you know what the bytes mean; use debug_read_memory when you do not. For instructions use debug_disassemble.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{
                            .address = string_prop,
                            .format = string_prop,
                        },
                        .required = .{"address"},
                    },
                },
                .{
                    .name = "debug_find_memory",
                    .description = "Search a range of the debuggee's memory for a byte pattern, and return the addresses where it starts. pattern is \"text\" for characters, 0xdeadbeef for those bytes in the order written, or a decimal number for eight little-endian bytes — which is what a pointer looks like in memory, so that is how you find who points at something. Unreadable pages inside the range are skipped rather than ending the search, so a whole module or heap can be swept.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{
                            .start = string_prop,
                            .length = .{ .type = "integer" },
                            .pattern = string_prop,
                        },
                        .required = .{ "start", "length", "pattern" },
                    },
                },
                .{
                    .name = "debug_disassemble",
                    .description = "Disassemble machine code, in Intel syntax, with branch and call targets resolved to symbols. Defaults to the selected frame's program counter, so with no arguments it shows the code around where execution stopped. THIS IS WHAT TO REACH FOR WHEN THE SOURCE-LEVEL VIEW RUNS OUT: an optimized build where a local reads as unavailable, a crash in a function with no line info, or a step that landed somewhere unexpected. address is hex (0x...); count defaults to 12. The listing stops at the first address that cannot be read or cannot be decoded rather than guessing an instruction length, so a short answer means it reached one.",
                    .inputSchema = .{
                        .type = "object",
                        .properties = .{
                            .address = string_prop,
                            .count = .{ .type = "integer" },
                        },
                    },
                },
                .{
                    .name = "debug_output",
                    .description = "Return anything the debugged program has printed since the last check.",
                    .inputSchema = .{ .type = "object", .properties = empty },
                },
            },
        },
    });
}

fn callTool(self: *Self, id: ?std.json.Value, params: ?std.json.Value) !void {
    const name = getString(params, "name") orelse
        return self.toolError(id, "missing tool name");
    const arguments = if (params) |p| switch (p) {
        .object => |o| o.get("arguments"),
        else => null,
    } else null;

    // Everything a tool prints goes into this buffer and comes back as one
    // text block, which is the shape MCP clients expect.
    var text: std.Io.Writer.Allocating = .init(self.allocator);
    defer text.deinit();
    const w = &text.writer;

    self.execute(name, arguments, w) catch |err| {
        var buffer: [256]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, "{s} failed: {t}", .{ name, err }) catch "tool failed";
        return self.toolError(id, message);
    };

    try self.send(.{
        .jsonrpc = "2.0",
        .id = id,
        .result = .{
            .content = .{.{ .type = "text", .text = text.written() }},
            .isError = false,
        },
    });
}

fn execute(self: *Self, name: []const u8, arguments: ?std.json.Value, w: *std.Io.Writer) !void {
    if (eq(name, "debug_launch")) {
        const program = getString(arguments, "program") orelse return error.MissingProgram;
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(self.allocator);
        if (getString(arguments, "args")) |raw| {
            var it = std.mem.tokenizeAny(u8, raw, " \t");
            while (it.next()) |arg| try args.append(self.allocator, arg);
        }

        const stop = try self.session.launch(program, args.items);
        self.launched = true;
        try w.print("Launched {s}.\n", .{program});
        if (self.session.symbolsAvailable()) {
            try w.writeAll("Debug symbols loaded: breakpoints by file:line and function name will work.\n");
        } else {
            try w.print(
                "No debug symbols ({?t}): only raw addresses will work, and locals are unavailable.\n",
                .{self.session.symbolError()},
            );
        }
        try w.writeAll("Stopped before the program ran. Set breakpoints, then continue.\n");
        _ = stop;
        return;
    }

    if (eq(name, "debug_attach")) {
        const raw = getInteger(arguments, "pid") orelse return error.MissingPid;
        // JSON has no unsigned type, and a negative pid is a bad request rather
        // than something to cast into a huge positive one.
        const pid = std.math.cast(u32, raw) orelse return error.InvalidPid;
        const stop = try self.session.attach(pid);
        self.launched = true;
        try w.print("Attached to pid {d}.\n", .{pid});
        if (self.session.symbolsAvailable()) {
            try w.writeAll("Debug symbols loaded: breakpoints by file:line and function name will work.\n");
        } else {
            try w.print(
                "No debug symbols ({?t}): only raw addresses will work, and locals are unavailable.\n",
                .{self.session.symbolError()},
            );
        }
        // Where it *was*, not where it starts: attaching interrupts a program in
        // the middle of whatever it was doing, and the stop location is usually
        // inside the runtime rather than in the user's code.
        try w.print("Stopped at 0x{x}", .{stop.address});
        if (stop.function) |function| try w.print(" in {s}", .{function});
        if (stop.file) |file| {
            try w.print(" at {s}", .{std.fs.path.basename(file)});
            if (stop.line) |line| try w.print(":{d}", .{line});
        }
        try w.writeAll("\nThe program keeps running when you detach.\n");
        return;
    }

    if (eq(name, "debug_open_dump")) {
        const path = getString(arguments, "path") orelse return error.MissingPath;
        const stop = try self.session.openDump(path);
        self.launched = true;
        try w.print("Opened {s}.\n", .{path});
        if (self.session.symbolsAvailable()) {
            try w.writeAll("Debug symbols loaded.\n");
        } else {
            try w.print("No debug symbols ({?t}): only raw addresses will work.\n", .{self.session.symbolError()});
        }
        // The stop reason carries the crash. Reported plainly, because it is the
        // one thing the caller opened this file to find out.
        if (stop.reason == .exception) {
            try w.print("The process died of exception 0x{x} at 0x{x}", .{
                stop.exception_code orelse 0,
                stop.address,
            });
        } else {
            try w.print("The dump was taken at 0x{x}", .{stop.address});
        }
        if (stop.function) |function| try w.print(" in {s}", .{function});
        if (stop.file) |file| {
            try w.print(" at {s}", .{std.fs.path.basename(file)});
            if (stop.line) |line| try w.print(":{d}", .{line});
        }
        try w.writeAll("\nPost-mortem: inspection works, nothing can run.\n");
        return;
    }

    if (eq(name, "debug_write_dump")) {
        const path = getString(arguments, "path") orelse return error.MissingPath;
        try self.session.writeDump(path);
        try w.print("Wrote a minidump to {s}.\n", .{path});
        return;
    }

    if (eq(name, "debug_detach")) {
        try self.session.detach();
        try w.writeAll("Detached. The program is still running, and nothing can be inspected now.\n");
        return;
    }

    if (eq(name, "debug_set_breakpoint")) {
        const location = getString(arguments, "location") orelse return error.MissingLocation;
        const raw_ignore = getInteger(arguments, "ignore_count") orelse 0;
        const options: Session.BreakpointOptions = .{
            .condition = getString(arguments, "condition"),
            .log_message = getString(arguments, "log_message"),
            .ignore_count = std.math.cast(u32, raw_ignore) orelse 0,
            .temporary = getBool(arguments, "temporary"),
        };
        const bound = try self.session.setBreakpoint(location, options);
        try w.print("Breakpoint set at 0x{x}", .{bound.address});
        if (bound.file) |file| {
            try w.print(" ({s}", .{std.fs.path.basename(file)});
            if (bound.line) |line| try w.print(":{d}", .{line});
            try w.writeAll(")");
        }
        // More than one place for one name means the function was inlined: the
        // name covers each copy the compiler made, and a caller that assumes one
        // address would be surprised by which one reports the hit.
        if (bound.locations > 1)
            try w.print(" and {d} more location(s) (the function is inlined)", .{bound.locations - 1});
        if (options.condition) |text| try w.print(", stopping only if {s}", .{text});
        if (options.ignore_count > 0) try w.print(", skipping {d} hit(s)", .{options.ignore_count});
        if (options.log_message) |text|
            try w.print(", logging \"{s}\" instead of stopping", .{text});
        // Reported back so a caller that sent the flag by mistake sees it, and one
        // that meant it does not have to assume.
        if (options.temporary) try w.writeAll(", and deleted once it stops the program");
        try w.writeAll("\n");
        return;
    }

    if (eq(name, "debug_clear_breakpoint")) {
        const location = getString(arguments, "location") orelse return error.MissingLocation;
        try self.session.clearBreakpoint(location);
        try w.print("Breakpoint at {s} removed.\n", .{location});
        return;
    }

    if (eq(name, "debug_continue")) return self.resumeAndReport(.cont, arguments, w);

    if (eq(name, "debug_step")) {
        const mode = getString(arguments, "mode") orelse "over";
        const kind: Session.ResumeKind = if (eq(mode, "into"))
            .step_in
        else if (eq(mode, "out"))
            .step_out
        else if (eq(mode, "instruction"))
            .step_instruction
        else if (eq(mode, "until"))
            .until
        else
            .step_over;

        // An unknown mode still steps — a typo should make progress, which is the
        // decision this surface already took — but it is now **said**, and that part
        // is new. Silence was affordable when the modes were four ways of stepping;
        // with `until` among them, "untill" quietly meaning `over` is the debugger
        // answering a different question and reporting success. The pattern is the
        // same one used for a resume that hits its deadline: do the useful thing,
        // and name what happened.
        if (!eq(mode, "over") and kind == .step_over) {
            try w.print(
                "'{s}' is not a step mode I know; stepped over instead. Modes: over, into, out, instruction, until.\n\n",
                .{mode},
            );
        }
        return self.resumeAndReport(kind, arguments, w);
    }

    if (eq(name, "debug_run_to")) {
        const location = getString(arguments, "location") orelse return error.MissingLocation;
        const stop = try self.session.advanceTo(location, timeoutOf(arguments));
        return self.describeStop(stop, w);
    }

    if (eq(name, "debug_return")) {
        const regs = try self.session.returnFromFrame();
        // Said, not implied: an agent that reads "returned" and nothing else will
        // reason about the program as if the function had run.
        try w.writeAll("Popped the frame without running the rest of the function.\n");
        try w.print("rip is now 0x{x}, rsp 0x{x}. rax is unchanged (0x{x}): no return value was invented.\n", .{
            regs.rip, regs.rsp, regs.rax,
        });
        return;
    }

    if (eq(name, "debug_set_watchpoint")) {
        const location = getString(arguments, "location") orelse return error.MissingLocation;
        const read_write = eq(getString(arguments, "mode") orelse "write", "read_write");
        return describeWatch(w, try self.session.setWatchpoint(location, read_write));
    }

    if (eq(name, "debug_clear_watchpoint")) {
        if (getInteger(arguments, "number")) |raw| {
            if (raw < 1 or raw > 4) return error.NoSuchWatchpoint;
            try self.session.clearWatchpoint(@intCast(raw - 1));
            try w.print("Watchpoint {d} removed.\n", .{raw});
            return;
        }
        const list = try self.session.watchpoints(self.allocator);
        defer self.allocator.free(list);
        if (list.len == 0) return w.writeAll("No watchpoints set.\n");
        for (list) |item| try describeWatch(w, item);
        return;
    }

    if (eq(name, "debug_threads")) {
        if (getInteger(arguments, "select")) |raw| {
            const tid = std.math.cast(u32, raw) orelse return error.NoSuchThread;
            try self.session.selectThread(tid);
        }
        const list = try self.session.threads(self.allocator);
        defer self.allocator.free(list);
        for (list) |thread| {
            try w.print("{s} #{d} thread {d} 0x{x} {s}", .{
                if (thread.selected) "*" else " ",
                thread.index,
                thread.id,
                thread.address,
                thread.function orelse "???",
            });
            if (thread.file) |file| {
                try w.print(" at {s}", .{std.fs.path.basename(file)});
                if (thread.line) |line| try w.print(":{d}", .{line});
            }
            try w.writeAll("\n");
        }
        try w.writeAll("(* marks the thread other tools report on.)\n");
        return;
    }

    if (eq(name, "debug_modules")) {
        const list = try self.session.modules(self.allocator);
        defer self.allocator.free(list);
        for (list) |module| {
            try w.print("0x{x:0>16} ", .{module.base});
            // No range means no address is attributed to this module, which is
            // why a function in it will not be found. Say that rather than
            // printing an end address we do not know.
            if (module.size == 0) {
                try w.writeAll("(size unknown)      ");
            } else {
                try w.print("- 0x{x:0>16} ", .{module.base + module.size});
            }
            try w.print("{s}", .{module.name});
            if (module.is_main) try w.writeAll(" (the executable)");
            if (module.symbols_loaded) |loaded| {
                if (!loaded) try w.print("  no symbols: {?t}", .{module.symbol_error});
            } else {
                // Lazy loading is visible on purpose: "not looked at" is a
                // different fact from "looked at and not there".
                try w.writeAll("  symbols not examined yet");
            }
            try w.writeAll("\n");
        }
        return;
    }

    if (eq(name, "debug_locals")) {
        const frame = frameArgument(arguments);
        const vars = try self.session.variables(self.allocator, threadArgument(arguments), frame);
        defer Session.freeVariables(self.allocator, vars);
        // Which frame these came from, whenever it is not the innermost. An agent
        // reading an unlabelled list has no way to tell it asked about frame 2 and
        // got frame 2 rather than the default.
        if (frame) |index| if (index != 0) try w.print("(frame #{d})\n", .{index});
        if (vars.len == 0) return w.writeAll("No locals in scope here.\n");
        for (vars) |v| try w.print("{s}: {s} = {s}\n", .{ v.name, v.type_name, v.value });
        return;
    }

    if (eq(name, "debug_backtrace")) {
        const frames = try self.session.backtrace(self.allocator, 64, threadArgument(arguments));
        defer self.allocator.free(frames);
        const main_module = self.session.mainModuleName();
        for (frames) |frame| {
            try w.print("#{d} 0x{x} {s}", .{
                frame.index,
                frame.address,
                frame.function orelse "???",
            });
            if (frame.file) |file| {
                try w.print(" at {s}", .{std.fs.path.basename(file)});
                if (frame.line) |line| try w.print(":{d}", .{line});
            }
            // Marked, because it is not a frame on the machine stack: there is no
            // return address of its own and no separate set of locals. Reading it
            // as a real frame would send someone looking for both.
            if (frame.inlined) try w.writeAll(" [inlined]");
            // The image, when it is not the exe. A frame in a DLL looks identical
            // to one in the program otherwise, and "which module is this in" is
            // the first question when the function name is missing.
            if (frame.module) |module| {
                if (!std.mem.eql(u8, module, main_module)) try w.print(" [{s}]", .{module});
            }
            try w.writeAll("\n");
        }
        return;
    }

    if (eq(name, "debug_evaluate")) {
        const expression = getString(arguments, "expression") orelse return error.MissingExpression;
        const value = try self.session.evaluate(
            self.allocator,
            expression,
            threadArgument(arguments),
            frameArgument(arguments),
        );
        defer self.allocator.free(value);
        try w.print("{s}\n", .{value});
        return;
    }

    if (eq(name, "debug_registers")) {
        const r = try self.session.registers();
        try w.print(
            \\rip 0x{x:0>16}  rsp 0x{x:0>16}  rbp 0x{x:0>16}
            \\rax 0x{x:0>16}  rbx 0x{x:0>16}  rcx 0x{x:0>16}
            \\rdx 0x{x:0>16}  rsi 0x{x:0>16}  rdi 0x{x:0>16}
            \\r8  0x{x:0>16}  r9  0x{x:0>16}  eflags 0x{x}
            \\
        , .{ r.rip, r.rsp, r.rbp, r.rax, r.rbx, r.rcx, r.rdx, r.rsi, r.rdi, r.r8, r.r9, r.eflags });
        // Raw bits, not floats: the register does not say how to interpret
        // itself. `debug_evaluate` on the variable is the typed reading.
        if (r.xmm) |xmm| {
            for (xmm, 0..) |value, i| {
                if (value == 0) continue; // sixteen zero lines help nobody
                try w.print("xmm{d} 0x{x:0>32}\n", .{ i, value });
            }
        }
        return;
    }

    if (eq(name, "debug_set_variable")) {
        const target = getString(arguments, "target") orelse return error.MissingTarget;
        const value = getString(arguments, "value") orelse return error.MissingValue;
        const written = try self.session.setValue(
            self.allocator,
            target,
            value,
            threadArgument(arguments),
            frameArgument(arguments),
        );
        defer self.allocator.free(written.rendered);
        // What the program reads back, not what was asked for. An agent that
        // sees its own input echoed learns nothing about whether it took. The
        // address comes along because the next useful thing to do with a
        // variable you just changed is often to watch it or dump around it.
        try w.print("{s} = {s}  ({d} byte{s} at address 0x{x})\n", .{
            target,
            written.rendered,
            written.bytes,
            if (written.bytes == 1) "" else "s",
            written.address,
        });
        return;
    }

    if (eq(name, "debug_set_register")) {
        const register = getString(arguments, "register") orelse return error.MissingRegister;
        const text = getString(arguments, "value") orelse return error.MissingValue;
        const value = std.fmt.parseInt(u64, text, 0) catch return error.NotANumber;
        try self.session.setRegister(register, value, threadArgument(arguments));
        try w.print("{s} = 0x{x}\n", .{ register, value });
        return;
    }

    if (eq(name, "debug_write_memory")) {
        const address_text = getString(arguments, "address") orelse return error.MissingAddress;
        const hex_text = getString(arguments, "bytes") orelse return error.MissingBytes;
        const address = std.fmt.parseInt(u64, address_text, 0) catch return error.NotAnAddress;

        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(self.allocator);
        var nibbles: [2]u8 = undefined;
        var have: usize = 0;
        for (hex_text) |c| {
            if (c == ' ' or c == '\t' or c == ',') continue;
            nibbles[have] = c;
            have += 1;
            if (have == 2) {
                try bytes.append(self.allocator, std.fmt.parseInt(u8, &nibbles, 16) catch
                    return error.NotHex);
                have = 0;
            }
        }
        // An odd number of hex digits is ambiguous — is the stray one the high
        // or the low nibble? — and guessing writes a byte nobody asked for.
        if (have != 0) return error.OddHexDigits;
        if (bytes.items.len == 0) return error.NoBytesGiven;

        try self.session.writeMemory(address, bytes.items);
        try w.print("wrote {d} byte{s} at 0x{x}\n", .{
            bytes.items.len,
            if (bytes.items.len == 1) "" else "s",
            address,
        });
        return;
    }

    if (eq(name, "debug_examine_memory")) {
        const address = try parseHexArgument(getString(arguments, "address") orelse
            return error.MissingAddress);
        const spec = try Debugger.ExamineSpec.parse(getString(arguments, "format") orelse "");

        if (spec.format == .string) {
            var at = address;
            for (0..spec.count) |_| {
                const text = try self.session.readCString(self.allocator, at, 512);
                defer self.allocator.free(text);
                try w.print("0x{x:0>16} \"{s}\"\n", .{ at, text });
                at += text.len + 1;
            }
            return;
        }

        const items = try self.session.examine(self.allocator, address, spec);
        defer self.allocator.free(items);
        // One item per line, with its own address: an agent quoting a value back
        // has to be able to say where it read it, and a packed table makes that a
        // counting exercise it can get wrong.
        for (items) |item| {
            try w.print("0x{x:0>16} ", .{item.address});
            switch (spec.format) {
                .hex => try w.print("0x{x}", .{item.value}),
                .unsigned => try w.print("{d}", .{item.value}),
                .signed => try w.print("{d}", .{signExtend(item.value, spec.unit)}),
                .char => try w.print("'{c}'", .{
                    if (item.value >= 0x20 and item.value < 0x7f) @as(u8, @intCast(item.value)) else '.',
                }),
                .string => unreachable,
            }
            try w.writeAll("\n");
        }
        return;
    }

    if (eq(name, "debug_find_memory")) {
        const start = try parseHexArgument(getString(arguments, "start") orelse
            return error.MissingAddress);
        const raw_length = getInteger(arguments, "length") orelse return error.MissingLength;
        const length = std.math.cast(u64, raw_length) orelse return error.InvalidLength;
        const pattern_text = getString(arguments, "pattern") orelse return error.MissingPattern;

        var buffer: [Debugger.max_pattern_bytes]u8 = undefined;
        const pattern = try Debugger.parseSearchPattern(pattern_text, &buffer);

        const hits = try self.session.findInMemory(self.allocator, start, length, pattern);
        defer self.allocator.free(hits);
        if (hits.len == 0) {
            // With the range in it: "no match" against the wrong range reads
            // exactly like "no match" against the right one.
            try w.print("No match for {d} byte(s) in 0x{x}..0x{x}.\n", .{
                pattern.len,
                start,
                start + length,
            });
            return;
        }
        for (hits) |hit| try w.print("0x{x:0>16}\n", .{hit});
        if (hits.len >= Debugger.max_search_hits) {
            try w.print(
                "Stopped at {d} matches; there may be more. Narrow the range.\n",
                .{hits.len},
            );
        }
        return;
    }

    if (eq(name, "debug_read_memory")) {
        const address = try parseHexArgument(getString(arguments, "address") orelse
            return error.MissingAddress);
        // `@intCast` panics on a negative length, and JSON has no unsigned type:
        // a caller passing -5 took the whole server down with it, session and
        // all. Anything outside range is a bad request, not a crash.
        const raw_length = getInteger(arguments, "length") orelse 64;
        const length = std.math.cast(usize, raw_length) orelse return error.InvalidLength;

        const buffer = try self.allocator.alloc(u8, @min(length, 4096));
        defer self.allocator.free(buffer);
        try self.session.readMemory(address, buffer);

        var offset: usize = 0;
        while (offset < buffer.len) : (offset += 16) {
            const end = @min(offset + 16, buffer.len);
            try w.print("0x{x:0>16} ", .{address + offset});
            for (buffer[offset..end]) |byte| try w.print("{x:0>2} ", .{byte});
            try w.writeAll(" |");
            for (buffer[offset..end]) |byte| {
                try w.writeByte(if (byte >= 0x20 and byte < 0x7f) byte else '.');
            }
            try w.writeAll("|\n");
        }
        return;
    }

    if (eq(name, "debug_disassemble")) {
        const address: ?u64 = if (getString(arguments, "address")) |text| blk: {
            const hex = if (std.mem.startsWith(u8, text, "0x")) text[2..] else text;
            break :blk try std.fmt.parseInt(u64, hex, 16);
        } else null;
        // Same guard as `debug_read_memory`: JSON has no unsigned type, and a negative
        // count reaching `@intCast` took the whole server down — session and all.
        const raw_count = getInteger(arguments, "count") orelse 12;
        const count = std.math.cast(usize, raw_count) orelse return error.InvalidCount;

        const list = try self.session.disassemble(self.allocator, address, 0, @max(count, 1));
        defer Debugger.freeInstructions(self.allocator, list);
        if (list.len == 0) return w.writeAll("(nothing readable at that address)\n");

        var previous: ?[]const u8 = null;
        for (list) |insn| {
            if (insn.function) |function| {
                if (previous == null or !eq(previous.?, function)) {
                    try w.print("{s}:\n", .{function});
                    previous = function;
                }
            }
            try w.print("0x{x:0>16}  ", .{insn.address});
            for (insn.bytes) |byte| try w.print("{x:0>2} ", .{byte});
            // Padded so an agent reading this sees columns rather than having to parse
            // a variable number of byte pairs to find the mnemonic.
            for (insn.bytes.len..x86.max_length) |_| try w.writeAll("   ");
            try w.print("{s}", .{insn.text orelse "(unknown)"});
            // The source line, when there is one: it is what ties a machine
            // instruction back to the code the user wrote.
            if (insn.line) |src| try w.print("    ; {s}:{d}", .{ src.file, src.line });
            try w.writeAll("\n");
        }
        return;
    }

    if (eq(name, "debug_output")) {
        const output = self.session.takeOutput();
        if (output.len == 0) return w.writeAll("(no new output)\n");
        try w.writeAll(output);
        return;
    }

    return error.UnknownTool;
}

/// How long a resume waits before breaking in, when the caller says nothing.
///
/// A default at all is the point. An agent cannot press ^C: its request is
/// unanswered, so nothing it sends afterwards will be read, and a debuggee that
/// loops forever used to end the conversation with no error and no reply. Thirty
/// seconds is long enough that no ordinary run reaches it and short enough that
/// a stuck one comes back while the agent still has the thread of what it asked.
const default_resume_timeout_ms: u64 = 30_000;

/// Resume and describe the landing spot in one answer, so the agent doesn't need a
/// second call to find out where it is.
fn resumeAndReport(
    self: *Self,
    kind: Session.ResumeKind,
    arguments: ?std.json.Value,
    w: *std.Io.Writer,
) !void {
    if (!self.launched) return error.NotLaunched;
    const stop = try self.session.resumeWithDeadline(kind, timeoutOf(arguments));
    return self.describeStop(stop, w);
}

/// The deadline a request asked for, or the default.
///
/// `0` means "wait as long as it takes", which is the only way to ask for the old
/// behaviour on purpose rather than by accident.
fn timeoutOf(arguments: ?std.json.Value) ?u64 {
    const requested = getInteger(arguments, "timeout_ms") orelse
        return default_resume_timeout_ms;
    if (requested <= 0) return null;
    return @intCast(requested);
}

/// Everything an agent needs to know about where the program ended up. Shared by
/// every tool that resumes, so a new one cannot accidentally report less.
fn describeStop(self: *Self, stop: Session.StopInfo, w: *std.Io.Writer) !void {
    // Logpoint output first, and labelled as the debugger's: an agent that reads
    // it as program output would draw conclusions about code that never printed
    // anything.
    const log = self.session.takeDebuggerLog();
    if (log.len > 0) {
        try w.writeAll("Debugger log:\n");
        try w.writeAll(log);
        if (log[log.len - 1] != '\n') try w.writeAll("\n");
        try w.writeAll("\n");
    }

    const output = self.session.takeOutput();
    if (output.len > 0) {
        try w.writeAll("Program output:\n");
        try w.writeAll(output);
        if (output[output.len - 1] != '\n') try w.writeAll("\n");
        try w.writeAll("\n");
    }

    switch (stop.reason) {
        .exited => {
            try w.print("Process exited with code {d}. The session is over.\n", .{stop.exit_code orelse 0});
            return;
        },
        .exception => try w.print("Stopped: exception 0x{x} at 0x{x}\n", .{
            stop.exception_code orelse 0,
            stop.address,
        }),
        .breakpoint => try w.writeAll("Stopped at breakpoint.\n"),
        .watchpoint => {
            try w.print("Stopped: {s} was written.\n", .{stop.watch_label orelse "a watched location"});
            // Data breakpoints are traps, so the store already happened and the
            // reported line is the one *after* it. An agent that assumes
            // otherwise reads the pre-write value and concludes the wrong thing.
            try w.print(
                "  (the access already completed; watched address 0x{x})\n",
                .{stop.watch_address orelse 0},
            );
        },
        .entry => try w.writeAll("Stopped at program entry.\n"),
        // Said plainly, because the difference matters to what the agent does
        // next: the program did not reach anything it was asked to reach. It is
        // still exactly where the report says, and can be inspected or resumed.
        .interrupted => if (stop.timed_out) {
            try w.writeAll("Still running: broke in after the timeout. " ++
                "The program had not stopped on its own.\n");
        } else {
            try w.writeAll("Interrupted: broke into the running program.\n");
        },
        else => try w.writeAll("Stepped.\n"),
    }

    try w.print("  address: 0x{x}\n", .{stop.address});
    if (stop.function) |function| try w.print("  function: {s}\n", .{function});
    if (stop.file) |file| {
        try w.print("  location: {s}", .{std.fs.path.basename(file)});
        if (stop.line) |line| try w.print(":{d}", .{line});
        try w.writeAll("\n");
    }
    if (stop.source_line) |source| try w.print("  source: {s}\n", .{std.mem.trim(u8, source, " \t")});
}

fn toolError(self: *Self, id: ?std.json.Value, message: []const u8) !void {
    // MCP convention: tool failures are results with isError, not JSON-RPC
    // errors, so the model can read the message and adapt.
    try self.send(.{
        .jsonrpc = "2.0",
        .id = id,
        .result = .{
            .content = .{.{ .type = "text", .text = message }},
            .isError = true,
        },
    });
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn getString(value: ?std.json.Value, key: []const u8) ?[]const u8 {
    const v = value orelse return null;
    if (v != .object) return null;
    const field = v.object.get(key) orelse return null;
    return if (field == .string) field.string else null;
}

fn describeWatch(w: *std.Io.Writer, watch: Session.Watch) !void {
    try w.print("Watchpoint {d} on {s} at 0x{x} ({d} byte{s}, {s}).\n", .{
        @as(u8, watch.slot) + 1,
        watch.label,
        watch.address,
        watch.size,
        if (watch.size == 1) "" else "s",
        if (watch.read_write) "read/write" else "write",
    });
}

/// An out-of-range `thread_id` reads as "not given" rather than failing the
/// call: the tools that take it all have a sensible default.
fn threadArgument(arguments: ?std.json.Value) ?u32 {
    const raw = getInteger(arguments, "thread_id") orelse return null;
    return std.math.cast(u32, raw);
}

/// `frame_index`, or null for "the innermost".
///
/// A negative index is rejected rather than clamped: `-1` means "the outermost"
/// in some debuggers and "an error" here, and quietly answering about frame 0
/// would look like it meant the former.
fn frameArgument(arguments: ?std.json.Value) ?usize {
    const raw = getInteger(arguments, "frame_index") orelse return null;
    if (raw < 0) return null;
    return std.math.cast(usize, raw);
}

/// An address argument: `0x`-prefixed or bare hex, always hex.
///
/// Shared so three tools cannot disagree about whether the prefix is required —
/// which they did: `debug_set_breakpoint` accepted a bare number as a *symbol* and
/// `debug_read_memory` read it as hex.
fn parseHexArgument(text: []const u8) !u64 {
    const hex = if (std.mem.startsWith(u8, text, "0x")) text[2..] else text;
    return std.fmt.parseInt(u64, hex, 16);
}

/// Interpret the low `width` bytes as signed. The named width, not 64 bits: asking
/// for `d` on a u32 0xffffffff means -1, and printing 4294967295 there would be the
/// unsigned answer under a different letter.
fn signExtend(value: u64, width: u8) i64 {
    return switch (width) {
        1 => @as(i8, @bitCast(@as(u8, @truncate(value)))),
        2 => @as(i16, @bitCast(@as(u16, @truncate(value)))),
        4 => @as(i32, @bitCast(@as(u32, @truncate(value)))),
        else => @bitCast(value),
    };
}

/// A boolean argument. Absent means false, and a value of the wrong JSON type is
/// treated as absent rather than as true: an agent that sends `"temporary": "yes"`
/// has not asked for a temporary breakpoint, and guessing that it did would delete
/// a breakpoint it expects to keep.
fn getBool(value: ?std.json.Value, key: []const u8) bool {
    const v = value orelse return false;
    if (v != .object) return false;
    const field = v.object.get(key) orelse return false;
    return field == .bool and field.bool;
}

fn getInteger(value: ?std.json.Value, key: []const u8) ?i64 {
    const v = value orelse return null;
    if (v != .object) return null;
    const field = v.object.get(key) orelse return null;
    return if (field == .integer) field.integer else null;
}
