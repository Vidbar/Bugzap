const std = @import("std");
const Debugger = @import("core/Debugger.zig");
const x86 = @import("x86.zig");
const DapServer = @import("dap/Server.zig");
const McpServer = @import("mcp/Server.zig");
const Target = @import("target/Target.zig");

const usage =
    \\bugzap — a minimal debugger for Zig programs
    \\
    \\usage: bugzap <exe> [args...]
    \\       bugzap --attach <pid>     debug a process that is already running
    \\       bugzap --open <file.dmp>  inspect a minidump (post-mortem)
    \\
    \\commands:
    \\  continue, c, run    resume until the next breakpoint or exit. Ctrl+C
    \\                      breaks back in instead of killing the debugger
    \\  step, s             step one source line, into calls
    \\  next, n             step one source line, over calls
    \\  finish, fin         run until the current function returns
    \\  until, unt          like next, but never back to an earlier line in the
    \\                      same frame: this is how you get out of a loop
    \\  until <loc>         run to <loc>, or to wherever this function returns —
    \\  advance <loc>       whichever comes first, so a line that is never
    \\                      reached does not run the program to the end
    \\  return              pop this frame WITHOUT running the rest of it. Its
    \\                      remaining work — assignments, defers — does not
    \\                      happen, and rax is left alone rather than faking a
    \\                      return value
    \\  stepi, si           execute a single machine instruction
    \\  backtrace, bt       call stack (unwound from the PE exception tables).
    \\                      * marks the frame locals and print answer about
    \\  frame <n>, f        look at frame #n instead of the innermost one, using
    \\                      the registers the unwinder recovered for it. With no
    \\                      argument, says which frame is selected
    \\  up [n], down [n]    move the selection n frames outwards or inwards
    \\  break <loc>, b      set a breakpoint. <loc> is one of:
    \\                        main.zig:42     file and line
    \\                        add             function name
    \\                        0x7ff6218b0610  raw hex address
    \\                        entry | base | base+0x1234
    \\                      add 'if <expr>' to stop only when it holds
    \\  tbreak <loc>, tb    the same, deleted once it has actually stopped the
    \\                      program — a hit its condition rejected does not count
    \\  ignore <loc> <n>    skip the next n hits of that breakpoint
    \\  logpoint <loc> <msg>  print msg and keep running instead of stopping.
    \\                      {expr} in msg is evaluated (e.g. "i={i} r={r}")
    \\  locals, v           show locals and parameters of the selected frame
    \\  print <expr>, p     evaluate an expression and show it. Read-only:
    \\                        a.b.c   arr[i]   *ptr   ptr.*   maybe.?
    \\                        slice.len   &x   arithmetic and comparisons
    \\  set <lval> = <v>    change a variable, field or element in the selected
    \\                      frame (set count = 3, set p.x = -1, set ptr.* = 0).
    \\                      Registers take a $: set $rip = 0x7ff6218b0610.
    \\                      Refuses rather than truncate, and prints what the
    \\                      debuggee reads back
    \\  x[/NFU] <addr>      memory as typed units: N how many, F one of
    \\                      x hex, d signed, u unsigned, c char, s string, and
    \\                      U one of b h w g (1, 2, 4, 8 bytes). x/16xw <addr>
    \\  find <start> <len> <pat>
    \\                      search for bytes. <pat> is "text", 0xdeadbeef (the
    \\                      bytes as written) or a decimal number (8 bytes, so
    \\                      it finds pointers). Unreadable pages are skipped
    \\  funcs [needle]      list functions matching a substring
    \\  watch <name|addr>   stop when those bytes are written (hardware, max 4)
    \\  rwatch <name|addr>  stop when they are read or written
    \\  unwatch <n>         remove watchpoint #n
    \\  delete <addr>, d    remove a breakpoint
    \\  list, l             list breakpoints and watchpoints
    \\  threads             list the debuggee's threads (* marks the selected one)
    \\  thread <n>          select thread #n from that list; every other command
    \\                      (bt, locals, step, regs...) then applies to it
    \\  modules             list the loaded images (exe and DLLs) and their ranges
    \\  inlines [needle]    list code the optimizer inlined, and where it came from
    \\                      (the answer to "why did my breakpoint never fire")
    \\  regs                dump registers
    \\  mem <addr> [len]    hexdump memory (default 64 bytes)
    \\  disas [addr] [n]    disassemble from the selected frame's pc, 12 instructions.
    \\                      A bare number is a count (disas 30); an address needs
    \\                      0x, or base/entry (disas 0x7ff6218b0610, disas base+0x1000)
    \\  u [addr] [n]        the same, spelled the way WinDbg spells it
    \\  base                image base of the debuggee (moves every run: ASLR)
    \\  entry               entry point address from the PE headers
    \\  dump <path>         write a minidump of the debuggee to that file
    \\  detach              stop debugging and leave the program running
    \\  help, h             this text
    \\  quit, q             kill the debuggee and exit
    \\
;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    if (args.len < 2) {
        std.debug.print("{s}", .{usage});
        return;
    }

    // Protocol modes: stdout carries the protocol, so nothing else may print
    // to it while these run.
    if (eq(args[1], "--dap")) return DapServer.run(init.gpa, init.arena.allocator(), init.io);
    if (eq(args[1], "--mcp")) return McpServer.run(init.gpa, init.io);

    // Attaching takes a pid instead of a program. The rest of the session is the
    // same, which is the point of doing it in the core rather than here.
    const attaching = eq(args[1], "--attach") or eq(args[1], "-p");
    const opening = eq(args[1], "--open");
    if ((attaching or opening) and args.len < 3) {
        std.debug.print("usage: bugzap {s} <{s}>\n", .{
            args[1],
            if (opening) "file.dmp" else "pid",
        });
        return;
    }

    var dbg = if (opening) blk: {
        break :blk Debugger.openDump(init.gpa, init.io, args[2]) catch |err| {
            std.debug.print("could not open '{s}': {t}\n", .{ args[2], err });
            return;
        };
    } else if (attaching) blk: {
        const pid = std.fmt.parseInt(u32, args[2], 10) catch {
            std.debug.print("not a pid: '{s}'\n", .{args[2]});
            return;
        };
        break :blk Debugger.attach(init.gpa, init.io, pid) catch |err| {
            std.debug.print("could not attach to pid {d}: {t}\n", .{ pid, err });
            return;
        };
    } else try Debugger.init(init.gpa, init.io, args[1], args[2..]);
    defer dbg.deinit();

    // ^C now breaks *into* the debuggee instead of killing the debugger. It is
    // the only way to regain control of a program that runs forever or waits on
    // input, which until now ended the session with no way back.
    //
    // Pressed at the prompt it does nothing visible: the flag is read by the
    // wait loop, so it takes effect at the next `continue`. Preferable to the
    // alternative, which is the default handler tearing down a live session.
    Target.catchConsoleInterrupt(&dbg.interrupt_requested);

    if (opening) {
        std.debug.print("Opened {s}.\n", .{args[2]});
        // Said before anything else, because every command that would run
        // something is going to refuse and the reason should not be a surprise.
        std.debug.print(
            "Post-mortem: nothing here can run. Inspection works; stepping does not.\n\n",
            .{},
        );
    } else if (attaching) {
        std.debug.print("Attached to pid {d}.\n", .{dbg.target.processId()});
        // Said up front because it is the surprising half of attaching: the
        // program keeps running when we leave, on purpose.
        std.debug.print("Type 'help' for commands; 'detach' leaves it running.\n\n", .{});
    } else {
        std.debug.print("Launched {s} (pid {d}).\n", .{ args[1], dbg.target.processId() });
        std.debug.print("Type 'help' for commands.\n\n", .{});
    }

    // Run to the loader breakpoint so the process is fully mapped and we can
    // set breakpoints on real addresses.
    //
    // On attach the same call arrives at the breakpoint the kernel injects, after
    // the replayed create-process, load-dll and create-thread events — so the
    // module list and the thread list are complete by the time it returns.
    switch (try dbg.cont()) {
        .exited => |e| {
            std.debug.print("process exited with code {d} before reaching entry\n", .{e.exit_code});
            return;
        },
        else => |stop| printStop(&dbg, stop),
    }

    // Say so once if part of the .pdb was unreadable. These failures are
    // survivable — the modules that did parse still work — but they used to be
    // swallowed, so missing symbols looked like the program simply had none.
    if (dbg.mainSymbols()) |syms| {
        const d = syms.diagnostics;
        if (d.anyFailed()) std.debug.print(
            "warning: {d} of {d} modules in the .pdb parsed only partially" ++
                " ({d} symbols, {d} functions, {d} line tables). Some locations" ++
                " will be missing.\n",
            .{
                @max(d.symbols_dropped, @max(d.function_failures, d.line_failures)),
                d.modules,
                d.symbols_dropped,
                d.function_failures,
                d.line_failures,
            },
        );
    }

    // Unwind info is what makes `bt` and `finish` correct. Without it both
    // degrade to a single frame, which looks like a shallow stack rather than
    // like a missing capability — so say it once, up front.
    if (dbg.unwindError()) |err|
        std.debug.print("warning: no unwind info ({t}); backtraces stop at the current frame.\n", .{err});

    var stdin_buf: [1024]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(init.io, &stdin_buf);

    while (false) {
        std.debug.print("(bugzap) ", .{});
        const line = stdin.interface.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                std.debug.print("line too long ({d} bytes max); ignored\n", .{stdin_buf.len});
                // FOUND BY FUZZING: the over-long line stays in the buffer, so
                // without draining it the next pass hits the same wall — the
                // REPL spun at 100% CPU printing this message forever, with the
                // debuggee left suspended. Reachable by pasting a long
                // expression, not just by fuzzing.
                discardLine(&stdin.interface);
                continue;
            },
            else => return err,
        } orelse break; // EOF
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) continue;

        var it = std.mem.tokenizeAny(u8, trimmed, " \t");
        const cmd = it.next().?;

        if (eq(cmd, "quit") or eq(cmd, "q")) break;

        if (eq(cmd, "help") or eq(cmd, "h")) {
            std.debug.print("{s}", .{usage});
        } else if (eq(cmd, "continue") or eq(cmd, "c") or eq(cmd, "run") or eq(cmd, "r")) {
            const stop = dbg.cont() catch |err| {
                std.debug.print("error: {t}\n", .{err});
                continue;
            };
            printStop(&dbg, stop);
            if (stop == .exited) break;
        } else if (eq(cmd, "step") or eq(cmd, "s") or eq(cmd, "next") or eq(cmd, "n")) {
            const over = eq(cmd, "next") or eq(cmd, "n");
            const stop = dbg.stepLine(over) catch |err| {
                std.debug.print("error: {t}\n", .{err});
                continue;
            };
            printStop(&dbg, stop);
            if (stop == .exited) break;
        } else if (eq(cmd, "stepi") or eq(cmd, "si")) {
            const stop = dbg.stepInstruction() catch |err| {
                std.debug.print("error: {t}\n", .{err});
                continue;
            };
            printStop(&dbg, stop);
            if (stop == .exited) break;
        } else if (eq(cmd, "finish") or eq(cmd, "fin")) {
            const stop = dbg.finish() catch |err| {
                std.debug.print("error: {t}\n", .{err});
                continue;
            };
            printStop(&dbg, stop);
            if (stop == .exited) break;
            // NOT aliased to `u`, which is already `disas` here. GDB spells this
            // one `u`, but silently changing what an existing alias does is worse
            // than not having it.
        } else if (eq(cmd, "until") or eq(cmd, "unt")) {
            // `until` with no argument is "next, but do not go round the loop
            // again"; with one it is `advance`. Two commands in one name because
            // that is what GDB does, and muscle memory is the whole point of this
            // group of commands.
            const spec = it.next();
            const stop = blk: {
                if (spec) |where| {
                    const addr = resolveLocation(&dbg, where) catch {
                        std.debug.print("could not resolve '{s}'\n", .{where});
                        continue;
                    };
                    break :blk dbg.advanceTo(addr) catch |err| {
                        std.debug.print("error: {t}\n", .{err});
                        continue;
                    };
                }
                break :blk dbg.untilNextLine() catch |err| {
                    std.debug.print("error: {t}\n", .{err});
                    continue;
                };
            };
            printStop(&dbg, stop);
            if (stop == .exited) break;
        } else if (eq(cmd, "advance")) {
            const spec = it.next() orelse {
                std.debug.print("usage: advance <file:line>|<function>|<address>\n", .{});
                continue;
            };
            const addr = resolveLocation(&dbg, spec) catch {
                std.debug.print("could not resolve '{s}'\n", .{spec});
                continue;
            };
            const stop = dbg.advanceTo(addr) catch |err| {
                std.debug.print("error: {t}\n", .{err});
                continue;
            };
            printStop(&dbg, stop);
            if (stop == .exited) break;
        } else if (eq(cmd, "return")) {
            // Deliberately not abbreviated, and it says what it did rather than
            // just printing a new location: this is the only command in the REPL
            // that abandons work the program was going to do.
            const regs = dbg.returnFromFrame() catch |err| {
                std.debug.print("could not return from this frame: {t}\n", .{err});
                continue;
            };
            std.debug.print("returned without running the rest of the function\n", .{});
            std.debug.print("  rax is unchanged (0x{x}): no return value was invented\n", .{regs.rax});
            std.debug.print("* now at 0x{x}", .{regs.rip});
            printLocationSuffix(&dbg, regs.rip);
        } else if (eq(cmd, "backtrace") or eq(cmd, "bt")) {
            printBacktrace(&dbg, arena);
        } else if (eq(cmd, "frame") or eq(cmd, "f")) {
            selectFrame(&dbg, arena, it.next());
        } else if (eq(cmd, "up") or eq(cmd, "down")) {
            // Relative movement over the same selection `frame <n>` sets. Counting
            // frames by hand to get to the caller is the kind of friction that makes
            // people stop using a debugger's stack at all.
            const step = std.fmt.parseInt(usize, it.next() orelse "1", 10) catch {
                std.debug.print("usage: {s} [count]\n", .{cmd});
                continue;
            };
            const current = dbg.currentFrame();
            if (eq(cmd, "down") and current < step) {
                std.debug.print("already at the innermost frame\n", .{});
                continue;
            }
            const wanted = if (eq(cmd, "up")) current + step else current - step;
            var buffer: [24]u8 = undefined;
            selectFrame(&dbg, arena, std.fmt.bufPrint(&buffer, "{d}", .{wanted}) catch unreachable);
        } else if (eq(cmd, "locals") or eq(cmd, "v")) {
            printLocals(&dbg, init.gpa);
        } else if (eq(cmd, "print") or eq(cmd, "p")) {
            // The rest of the line, not just the next token: an expression has
            // spaces in it, and `print a + b` must not evaluate `a`.
            const expression = std.mem.trim(u8, trimmed[cmd.len..], " \t");
            if (expression.len == 0) {
                std.debug.print("usage: print <expression>\n", .{});
                continue;
            }
            const view = dbg.currentFrameView() catch |err| {
                std.debug.print("no frame to evaluate in: {t}\n", .{err});
                continue;
            };
            if (dbg.evaluateExpression(init.gpa, expression, view)) |text| {
                defer init.gpa.free(text);
                std.debug.print("  {s}\n", .{text});
            } else |err| std.debug.print("could not print '{s}': {t}\n", .{ expression, err });
        } else if (eq(cmd, "set")) {
            setValue(&dbg, init.gpa, std.mem.trim(u8, trimmed[cmd.len..], " \t"));
        } else if (eq(cmd, "base")) {
            std.debug.print("image base: 0x{x}\n", .{dbg.image_base});
        } else if (eq(cmd, "entry")) {
            if (dbg.entryPoint()) |addr| {
                std.debug.print("entry point: 0x{x}\n", .{addr});
            } else |err| std.debug.print("error: {t}\n", .{err});
        } else if (eq(cmd, "break") or eq(cmd, "b") or eq(cmd, "tbreak") or eq(cmd, "tb")) {
            // One body for both: a temporary breakpoint differs from a permanent
            // one in exactly one field, and resolving a location to *every* place
            // it belongs is the part worth not duplicating.
            const temporary = eq(cmd, "tbreak") or eq(cmd, "tb");
            const spec = it.next() orelse {
                std.debug.print("usage: {s} <file:line>|<function>|<address>\n", .{cmd});
                continue;
            };
            // Every place the name belongs, not just one. In an optimized build a
            // function usually has an out-of-line copy nothing calls *and* the
            // inlined ranges that actually run; one address would be a breakpoint
            // that reports success and never fires.
            const locations = dbg.resolveLocations(arena, spec) catch |err| {
                std.debug.print("could not resolve '{s}': {t}\n", .{ spec, err });
                continue;
            };
            // Everything after `if` is the condition, taken from the raw line so
            // it keeps its spaces.
            const condition = conditionOf(trimmed);
            var placed: usize = 0;
            for (locations) |location| {
                dbg.setBreakpointWithOptions(location.address, .{
                    .condition = condition,
                    .temporary = temporary,
                }) catch |err| {
                    std.debug.print("could not set breakpoint at 0x{x}: {t}\n", .{ location.address, err });
                    continue;
                };
                placed += 1;
            }
            if (placed == 0) continue;
            const kind = if (temporary) "temporary breakpoint" else "breakpoint";
            if (locations.len == 1) {
                std.debug.print("{s} set at 0x{x}", .{ kind, locations[0].address });
                if (condition) |text| std.debug.print(" if {s}", .{text});
                printLocationSuffix(&dbg, locations[0].address);
            } else {
                std.debug.print("{s} set at {d} locations", .{ kind, placed });
                if (condition) |text| std.debug.print(" if {s}", .{text});
                std.debug.print("\n", .{});
                for (locations) |location| {
                    std.debug.print("  0x{x}", .{location.address});
                    if (location.inlined_into) |into| {
                        // Which is the point: this address is not in the function
                        // the user named, it is inside the one that inlined it.
                        std.debug.print(" {s} inlined into {s}, line {d}\n", .{
                            spec,
                            into,
                            location.line,
                        });
                    } else {
                        printLocationSuffix(&dbg, location.address);
                    }
                }
            }
        } else if (eq(cmd, "ignore")) {
            const spec = it.next() orelse {
                std.debug.print("usage: ignore <loc> <count>\n", .{});
                continue;
            };
            const count = std.fmt.parseInt(u32, it.next() orelse "", 10) catch {
                std.debug.print("usage: ignore <loc> <count>\n", .{});
                continue;
            };
            retuneBreakpoint(&dbg, spec, .{ .ignore_count = count });
        } else if (eq(cmd, "logpoint")) {
            const spec = it.next() orelse {
                std.debug.print("usage: logpoint <loc> <message>\n", .{});
                continue;
            };
            // The message is the rest of the line, spaces and all.
            const after = trimmed[cmd.len..];
            const at = std.mem.indexOf(u8, after, spec).? + spec.len;
            const message = std.mem.trim(u8, after[at..], " \t");
            if (message.len == 0) {
                std.debug.print("usage: logpoint <loc> <message>\n", .{});
                continue;
            }
            retuneBreakpoint(&dbg, spec, .{ .log_message = message });
        } else if (eq(cmd, "funcs")) {
            listFunctions(&dbg, arena, it.next() orelse "");
        } else if (eq(cmd, "delete") or eq(cmd, "d")) {
            const spec = it.next() orelse {
                std.debug.print("usage: delete <file:line>|<function>|<address>\n", .{});
                continue;
            };
            const addr = resolveLocation(&dbg, spec) catch {
                std.debug.print("could not resolve '{s}'\n", .{spec});
                continue;
            };
            dbg.removeBreakpoint(addr) catch |err| {
                std.debug.print("could not remove breakpoint: {t}\n", .{err});
                continue;
            };
            std.debug.print("breakpoint removed\n", .{});
        } else if (eq(cmd, "list") or eq(cmd, "l")) {
            if (dbg.breakpointCount() == 0) {
                std.debug.print("no breakpoints\n", .{});
            } else {
                var bps = dbg.breakpointIterator();
                while (bps.next()) |addr| {
                    std.debug.print("  0x{x}", .{addr.*});
                    if (dbg.breakpointInfo(addr.*)) |info| {
                        // Said in the listing because it changes what the entry
                        // means: this one will not be here after the next stop.
                        if (info.temporary) std.debug.print(" (temporary)", .{});
                        if (info.condition) |text| std.debug.print(" if {s}", .{text});
                        if (info.log_message) |text| std.debug.print(" log \"{s}\"", .{text});
                        if (info.ignore_count > 0)
                            std.debug.print(" skipping {d}", .{info.ignore_count});
                        // The hit count is what tells you a condition is never
                        // true, as opposed to the code never running.
                        std.debug.print(" [{d} hit(s)]", .{info.hit_count});
                    }
                    printLocationSuffix(&dbg, addr.*);
                }
            }
            printWatchpoints(&dbg);
        } else if (eq(cmd, "watch") or eq(cmd, "rwatch")) {
            const spec = it.next() orelse {
                std.debug.print("usage: {s} <variable|address> [size]\n", .{cmd});
                continue;
            };
            const kind: @import("target/Target.zig").Watch.Kind =
                if (eq(cmd, "rwatch")) .read_write else .write;
            addWatchpoint(&dbg, spec, it.next(), kind);
        } else if (eq(cmd, "unwatch")) {
            const spec = it.next() orelse {
                std.debug.print("usage: unwatch <n>\n", .{});
                continue;
            };
            const n = std.fmt.parseInt(u8, spec, 10) catch 0;
            if (n == 0 or n > 4) {
                std.debug.print("no watchpoint '{s}' (they are numbered 1 to 4)\n", .{spec});
                continue;
            }
            dbg.removeWatchpoint(@intCast(n - 1)) catch |err| {
                std.debug.print("could not remove watchpoint {d}: {t}\n", .{ n, err });
                continue;
            };
            std.debug.print("watchpoint {d} removed\n", .{n});
        } else if (eq(cmd, "dump")) {
            const path = it.next() orelse {
                std.debug.print("usage: dump <path>\n", .{});
                continue;
            };
            if (dbg.writeDump(path)) {
                std.debug.print("wrote a minidump to {s}\n", .{path});
            } else |err| std.debug.print("could not write the dump: {t}\n", .{err});
        } else if (eq(cmd, "detach")) {
            if (dbg.detach()) {
                std.debug.print("detached; pid {d} keeps running\n", .{dbg.target.processId()});
                // Nothing useful is left to do: every command answers `Detached`
                // from here on, so leaving the loop is the honest end.
                break;
            } else |err| std.debug.print("could not detach: {t}\n", .{err});
        } else if (eq(cmd, "inlines")) {
            const needle = it.next() orelse "";
            printInlineSites(&dbg, arena, needle);
        } else if (eq(cmd, "modules")) {
            printModules(&dbg);
        } else if (eq(cmd, "threads")) {
            printThreads(&dbg, arena);
        } else if (eq(cmd, "thread")) {
            const spec = it.next() orelse {
                std.debug.print("usage: thread <n>   (n as shown by 'threads')\n", .{});
                continue;
            };
            selectThread(&dbg, arena, spec);
        } else if (eq(cmd, "regs")) {
            const r = dbg.registers(dbg.currentThread()) catch |err| {
                std.debug.print("error: {t}\n", .{err});
                continue;
            };
            printRegisters(r);
        } else if (eq(cmd, "mem")) {
            const addr = parseAddr(&dbg, it.next()) catch {
                std.debug.print("usage: mem <hex address> [length]\n", .{});
                continue;
            };
            const len = if (it.next()) |t| std.fmt.parseInt(usize, t, 10) catch 64 else 64;
            dumpMemory(&dbg, arena, addr, len);
        } else if (eq(cmd, "x") or std.mem.startsWith(u8, cmd, "x/")) {
            // `x/16xw <addr>`, and `x <addr>` for one word of hex.
            //
            // The prefix test is not a nicety: the REPL splits on whitespace, and
            // `x/16xw` has none in it — so comparing the whole token against "x"
            // made the spelling everybody actually types report "unknown command".
            // Everything after the leading `x` is handed over, slash and all.
            examineMemory(&dbg, init.gpa, std.mem.trim(u8, trimmed[1..], " \t"));
        } else if (eq(cmd, "find")) {
            findInMemory(&dbg, init.gpa, std.mem.trim(u8, trimmed[cmd.len..], " \t"));
        } else if (eq(cmd, "disas") or eq(cmd, "u")) {
            // Both spellings: `disas` is what gdb and lldb take, `u` is what WinDbg
            // and cdb take, and this debugger's users come from both.
            disassemble(&dbg, arena, it.next(), it.next());
        } else {
            std.debug.print("unknown command '{s}' (try 'help')\n", .{cmd});
        }
    }
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Throw away everything up to and including the next newline.
///
/// There is no "discard to delimiter" in the reader API, and `tossBuffered`
/// would only drop what is buffered — the tail of an over-long line is still
/// coming. A byte loop is the whole of it.
fn discardLine(reader: *std.Io.Reader) void {
    while (true) {
        const byte = reader.takeByte() catch return; // EOF: nothing left to skip
        if (byte == '\n') return;
    }
}

test "conditionOf: 'if' has to be a whole word" {
    const testing = std.testing;
    try testing.expectEqualStrings("i == 3", conditionOf("break main.zig:161 if i == 3").?);
    // Spaces inside the expression survive: the condition is the rest of the
    // line, not the next token.
    try testing.expectEqualStrings("a > 1 and b", conditionOf("b add if a > 1 and b").?);
    try testing.expect(conditionOf("break main.zig:161") == null);
    // A path that merely contains "if" is not a condition. This is why the match
    // is anchored on both sides instead of being an `indexOf`.
    try testing.expect(conditionOf("break iffy.zig:3") == null);
    try testing.expect(conditionOf("break notif.zig:3") == null);
    try testing.expect(conditionOf("break sniff") == null);
    // `if` with nothing after it is not a condition either.
    try testing.expect(conditionOf("break main.zig:161 if") == null);
    try testing.expect(conditionOf("break main.zig:161 if   ") == null);
    // The first whole-word `if` wins; the rest is expression text.
    try testing.expectEqualStrings("a if b", conditionOf("break x if a if b").?);
}

/// Accepts 0x-prefixed or bare hex (what a debugger user expects), plus the
/// symbolic names 'entry' and 'base' so addresses are usable despite ASLR.
fn parseAddr(dbg: *Debugger, token: ?[]const u8) !u64 {
    const t = token orelse return error.MissingArgument;
    // Allow "base+0x1234": RVAs are stable across runs while absolute
    // addresses are not, so this is the practical way to name a location
    // until real symbol support lands.
    if (std.mem.indexOfScalar(u8, t, '+')) |plus| {
        return try parseAddrAtom(dbg, t[0..plus]) + try parseAddrAtom(dbg, t[plus + 1 ..]);
    }
    return parseAddrAtom(dbg, t);
}

fn parseAddrAtom(dbg: *Debugger, t: []const u8) !u64 {
    if (eq(t, "entry")) return dbg.entryPoint();
    if (eq(t, "base")) return dbg.image_base;
    if (t.len == 0) return error.NotAnAddress;
    // A bare word like "add" is valid hex but is almost certainly a function
    // name; silently turning it into 0xadd would be baffling. Require either
    // the 0x prefix or a leading digit.
    const prefixed = std.mem.startsWith(u8, t, "0x") or std.mem.startsWith(u8, t, "0X");
    if (!prefixed and !std.ascii.isDigit(t[0])) return error.NotAnAddress;
    return std.fmt.parseInt(u64, if (prefixed) t[2..] else t, 16);
}

/// Accepts anything the user might type as a location: a symbolic spec that
/// needs debug info, or a plain address. Tries symbols first so `main.zig:12`
/// and `add` work, then falls back to hex arithmetic.
fn resolveLocation(dbg: *Debugger, spec: []const u8) !u64 {
    if (dbg.resolveLocation(spec)) |resolved| {
        return resolved.address;
    } else |err| switch (err) {
        // Not a symbolic location (or no symbols): maybe it's an address.
        error.NoSymbols, error.InvalidLocation, error.FunctionNotFound, error.LineNotFound => {
            return parseAddr(dbg, spec) catch err;
        },
    }
}

/// " at src/main.zig:12 in main" — appended after an address when symbols
/// allow it, so output stays useful (just terser) without debug info.
fn printLocationSuffix(dbg: *Debugger, address: u64) void {
    if (dbg.describeAddress(address)) |src| {
        std.debug.print(" at {s}:{d}", .{ std.fs.path.basename(src.file), src.line });
    }
    if (dbg.functionAt(address)) |func| {
        std.debug.print(" in {s}", .{func.name});
    }
    std.debug.print("\n", .{});
}

/// Print anything the debuggee sent via OutputDebugString since last time.
fn drainDebugStrings(dbg: *Debugger) void {
    var buffer: [4096]u8 = undefined;
    while (true) {
        const n = dbg.target.readOutput(&buffer);
        if (n == 0) break;
        std.debug.print("{s}", .{buffer[0..n]});
    }
}

fn printStop(dbg: *Debugger, stop: Debugger.Stop) void {
    // Every stop funnels through here, including `.exited` — and that matters,
    // because the REPL leaves its loop on exit, so draining at the top of the
    // next command would never run for a program's last words. In CLI mode the
    // debuggee writes straight to the terminal, so the only thing queued here
    // is OutputDebugString text, which reaches us solely through the event
    // stream. Zig's panic handler is one caller of it.
    drainDebugStrings(dbg);
    // Logpoint output and condition failures. Printed before the stop line for
    // the same reason as the debuggee's output: they happened earlier.
    const log = dbg.pendingLog();
    if (log.len > 0) {
        std.debug.print("{s}", .{log});
        dbg.clearLog();
    }

    switch (stop) {
        .entry => |e| {
            // The same event means two different things. On a launch it is the
            // loader breakpoint, before the program has run a single instruction.
            // On an attach it is the breakpoint the kernel injects into a program
            // that has been running for a while — calling that "loader entry"
            // would say the program had not started yet, which is false and
            // exactly backwards from what the user needs to know.
            if (dbg.isPostMortem()) {
                // A dump written on purpose rather than by a crash: there is no
                // exception to report, only where each thread happened to be.
                std.debug.print("* the dump was taken here: 0x{x} (thread {d})", .{ e.address, e.tid });
                printLocationSuffix(dbg, e.address);
                printSourceContext(dbg, e.address);
            } else if (dbg.owns_process) {
                std.debug.print("* stopped at loader entry 0x{x} (thread {d})\n", .{ e.address, e.tid });
            } else {
                std.debug.print(
                    "* attached and stopped at 0x{x} (thread {d}); the program was mid-run\n",
                    .{ e.address, e.tid },
                );
            }
            return; // inside ntdll: no source of ours to show
        },
        .breakpoint => |b| {
            std.debug.print("* breakpoint hit at 0x{x} (thread {d})", .{ b.address, b.tid });
            printLocationSuffix(dbg, b.address);
            printSourceContext(dbg, b.address);
        },
        .watchpoint => |w| {
            const watch = dbg.watchpoints[w.slot];
            std.debug.print("* watchpoint {d} hit", .{@as(u8, w.slot) + 1});
            if (watch) |info| {
                std.debug.print(" on {s} (0x{x}, {d} byte{s})", .{
                    info.label,
                    info.address,
                    info.size,
                    if (info.size == 1) "" else "s",
                });
            }
            // Data breakpoints are traps: the store has already happened and
            // rip is past it. Saying so beats letting the user assume the
            // instruction shown is the one about to run.
            std.debug.print(" after the access at 0x{x} (thread {d})", .{ w.address, w.tid });
            printLocationSuffix(dbg, w.address);
            printSourceContext(dbg, w.address);
        },
        .interrupted => |i| {
            // Where the *selected* thread is, not where the interrupt landed.
            // The address in `i` belongs to the thread Windows injected to
            // deliver the break; printing that would point at ntdll and tell the
            // user nothing about their own program.
            std.debug.print("* interrupted{s} (thread {d})", .{
                if (i.timed_out) " (ran out of time)" else "",
                dbg.currentThread(),
            });
            if (dbg.pcOf(dbg.currentThread())) |pc| {
                printLocationSuffix(dbg, pc);
                printSourceContext(dbg, pc);
            } else |_| std.debug.print("\n", .{});
        },
        .step => |s| {
            std.debug.print("* stepped to 0x{x} (thread {d})", .{ s.address, s.tid });
            printLocationSuffix(dbg, s.address);
            // Every other stop shows the source line; stepping did not, which
            // is backwards — landing on a new line is exactly when you want to
            // see it.
            printSourceContext(dbg, s.address);
        },
        .exception => |e| {
            std.debug.print("* exception 0x{x} at 0x{x} (thread {d})", .{ e.code, e.address, e.tid });
            printLocationSuffix(dbg, e.address);
            printSourceContext(dbg, e.address);
        },
        .exited => |e| std.debug.print("* process exited with code {d}\n", .{e.exit_code}),
    }
}

/// Show the source line we're stopped on, read from disk. Silently does
/// nothing if the file moved since compilation — a nicety, not a guarantee.
fn printSourceContext(dbg: *Debugger, address: u64) void {
    const src = dbg.describeAddress(address) orelse return;
    var buf: [4096]u8 = undefined;
    var file = std.Io.Dir.cwd().openFile(dbg.io, src.file, .{}) catch return;
    defer file.close(dbg.io);
    var reader = file.reader(dbg.io, &buf);

    var current: u32 = 0;
    while (reader.interface.takeDelimiter('\n') catch null) |line| {
        current += 1;
        if (current == src.line) {
            std.debug.print("  {d: >5} | {s}\n", .{ current, std.mem.trimEnd(u8, line, "\r") });
            return;
        }
    }
}

fn printLocals(dbg: *Debugger, allocator: std.mem.Allocator) void {
    const view = dbg.currentFrameView() catch |err| {
        std.debug.print("no locals available: {t}\n", .{err});
        return;
    };
    const locals = dbg.localsIn(allocator, view) catch |err| {
        std.debug.print("no locals available: {t}\n", .{err});
        return;
    };
    defer Debugger.freeLocals(allocator, locals);
    // Which frame these belong to, whenever it is not the innermost one. Without
    // it a list of locals is unattributed, and the frame selection is exactly the
    // kind of state that is easy to forget having changed.
    if (view.index != 0) std.debug.print("  (frame #{d})\n", .{view.index});
    if (locals.len == 0) {
        std.debug.print("  (no locals in scope)\n", .{});
        return;
    }
    for (locals) |l| {
        std.debug.print("  {s}: {s} = {s}\n", .{ l.name, l.type_name, l.value });
    }
}

/// The condition of a `break <loc> if <expr>` command, or null.
///
/// Taken from the raw line rather than from the tokenizer so the expression
/// keeps its spaces: `if x > 5` is three tokens and one condition. The `if` has
/// to be a whole word — a file called `iffy.zig:3` must not be read as a
/// condition.
fn conditionOf(line: []const u8) ?[]const u8 {
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, line, search, "if")) |at| {
        search = at + 2;
        const before_ok = at > 0 and (line[at - 1] == ' ' or line[at - 1] == '\t');
        const after_ok = search < line.len and (line[search] == ' ' or line[search] == '\t');
        if (!before_ok or !after_ok) continue;
        const condition = std.mem.trim(u8, line[search..], " \t");
        return if (condition.len == 0) null else condition;
    }
    return null;
}

/// Attach a condition, ignore count or log message to a location, creating the
/// breakpoint if it has none.
fn retuneBreakpoint(dbg: *Debugger, spec: []const u8, update: Debugger.BreakpointUpdate) void {
    const addr = resolveLocation(dbg, spec) catch |err| {
        std.debug.print("could not resolve '{s}': {t}\n", .{ spec, err });
        return;
    };
    dbg.updateBreakpoint(addr, update) catch |err| {
        std.debug.print("could not update breakpoint at 0x{x}: {t}\n", .{ addr, err });
        return;
    };
    switch (update) {
        .log_message => |message| std.debug.print("logpoint at 0x{x}: {s}", .{
            addr,
            message orelse "(cleared)",
        }),
        .ignore_count => |count| std.debug.print(
            "breakpoint at 0x{x} will skip its next {d} hit(s)",
            .{ addr, count },
        ),
        .condition => |text| std.debug.print("breakpoint at 0x{x} if {s}", .{
            addr,
            text orelse "(cleared)",
        }),
    }
    printLocationSuffix(dbg, addr);
}

/// Resolve what the user typed into an address and a byte count, then arm it.
/// A bare name is a local in the current frame — its type gives the size, which
/// is the whole point of watching by name instead of by address.
fn addWatchpoint(
    dbg: *Debugger,
    spec: []const u8,
    size_token: ?[]const u8,
    kind: @import("target/Target.zig").Watch.Kind,
) void {
    var address: u64 = undefined;
    var size: u32 = 0;

    // Resolved in the frame the user is looking at, like `print`: `watch total`
    // after `frame 2` must watch frame 2's `total`, not a same-named variable
    // three frames down.
    const view = dbg.currentFrameView() catch {
        std.debug.print("could not watch '{s}': no frame\n", .{spec});
        return;
    };
    if (dbg.resolveWatchTarget(spec, view)) |target| {
        address = target.address;
        size = target.size;
    } else |name_err| {
        // The CLI accepts more address spellings than the shared resolver does
        // ("base+0x1234", "entry"), so try those before giving up. The variable
        // error is the one worth reporting: a bare word is far more likely a
        // misspelled local than a hex literal.
        address = parseAddr(dbg, spec) catch {
            std.debug.print("could not watch '{s}': {t}\n", .{ spec, name_err });
            return;
        };
        size = 8; // a bare address has no type; a machine word is the useful default
    }
    if (size_token) |token| size = std.fmt.parseInt(u32, token, 10) catch size;

    if (size == 0 or size > 8) {
        // The four slots watch at most eight bytes each. Refusing beats
        // watching the first eight and calling the whole object covered.
        std.debug.print(
            "cannot watch '{s}': {d} bytes, but the hardware covers at most 8." ++
                " Watch a field, or an address with an explicit size.\n",
            .{ spec, size },
        );
        return;
    }

    const slot = dbg.setWatchpoint(address, @intCast(size), kind, spec) catch |err| {
        std.debug.print("could not watch '{s}' at 0x{x}: {t}\n", .{ spec, address, err });
        return;
    };
    std.debug.print("watchpoint {d} on {s} at 0x{x} ({d} byte{s}, {s})\n", .{
        @as(u8, slot) + 1,
        spec,
        address,
        size,
        if (size == 1) "" else "s",
        if (kind == .write) "write" else "read/write",
    });
}

fn printWatchpoints(dbg: *Debugger) void {
    if (dbg.watchpointCount() == 0) return;
    for (dbg.watchpoints, 1..) |slot, n| {
        const w = slot orelse continue;
        std.debug.print("  watchpoint {d} on {s} at 0x{x} ({d} byte{s}, {s})\n", .{
            n,
            w.label,
            w.address,
            w.size,
            if (w.size == 1) "" else "s",
            if (w.kind == .write) "write" else "read/write",
        });
    }
}

/// `* #1 thread 1234 0xADDR at main.zig:12 in main`, one per line. The index is
/// what `thread <n>` takes: thread ids change every run, so they are shown for
/// correlation with other tools but are not the handle you type.
fn printThreads(dbg: *Debugger, allocator: std.mem.Allocator) void {
    const ids = dbg.threads(allocator) catch |err| {
        std.debug.print("error: {t}\n", .{err});
        return;
    };
    defer allocator.free(ids);
    for (ids, 1..) |tid, index| {
        const marker: u8 = if (tid == dbg.currentThread()) '*' else ' ';
        std.debug.print("{c} #{d} thread {d}", .{ marker, index, tid });
        if (dbg.pcOf(tid)) |pc| {
            std.debug.print(" 0x{x}", .{pc});
            printLocationSuffix(dbg, pc);
        } else |err| {
            // Honest about not knowing, rather than printing a zero that reads
            // like an address.
            std.debug.print(" <no registers: {t}>\n", .{err});
        }
    }
}

/// Every image in the process, with its range and whether its debug info was
/// found. Two things make this worth a command rather than a debug aid: a
/// backtrace that stops at a DLL boundary is explained by the line for that DLL,
/// and "which of these two `add`s did I break on" is answered by the ranges.
///
/// Symbol state is reported as **not yet looked at** until something asks about
/// an address in the module, because that is the truth — loading is lazy, and
/// printing "no symbols" for a module nobody has asked about would be a claim we
/// have not checked.
/// The ranges the optimizer inlined, which is the answer to "why did my
/// breakpoint on that function not fire".
fn printInlineSites(dbg: *Debugger, allocator: std.mem.Allocator, needle: []const u8) void {
    var found: std.ArrayList(@import("symbols/Symbols.zig").InlineSite) = .empty;
    defer found.deinit(allocator);
    dbg.findInlineSites(allocator, needle, &found) catch return;
    if (found.items.len == 0) {
        std.debug.print("no inlined code matching '{s}'\n", .{needle});
        // Worth saying: an empty list in a Debug build means nothing was inlined,
        // not that the lookup failed.
        std.debug.print("(a Debug build inlines nothing, so this is normal there)\n", .{});
        return;
    }
    const limit = @min(found.items.len, 40);
    for (found.items[0..limit]) |site| {
        std.debug.print("  0x{x}-0x{x} {s} at line {d}, inlined into {s}\n", .{
            dbg.image_base + site.rva_start,
            dbg.image_base + site.rva_end,
            site.name,
            site.line,
            site.parent_name,
        });
    }
    if (found.items.len > limit)
        std.debug.print("  ... and {d} more\n", .{found.items.len - limit});
}

fn printModules(dbg: *Debugger) void {
    const list = dbg.moduleList();
    if (list.len == 0) {
        std.debug.print("no modules yet (the process has not started)\n", .{});
        return;
    }
    for (list) |module| {
        std.debug.print("  0x{x:0>16}", .{module.base});
        if (module.size == 0) {
            // No range means no address can be attributed to it. Say so: it is
            // the reason a function in this module will not be found.
            std.debug.print("  (size unknown)      ", .{});
        } else {
            std.debug.print("-0x{x:0>16}", .{module.base + module.size});
        }
        std.debug.print(" {s}", .{if (module.path.len > 0) module.name() else "<unnamed>"});
        if (module.is_main) std.debug.print(" (exe)", .{});
        if (!module.attempted) {
            std.debug.print("  [symbols not loaded yet]", .{});
        } else if (module.symbols == null) {
            std.debug.print("  [no symbols: {?t}]", .{module.symbol_error});
        }
        std.debug.print("\n", .{});
    }
}

fn selectThread(dbg: *Debugger, allocator: std.mem.Allocator, spec: []const u8) void {
    const index = std.fmt.parseInt(usize, spec, 10) catch {
        std.debug.print("not a thread number: '{s}'\n", .{spec});
        return;
    };
    const ids = dbg.threads(allocator) catch |err| {
        std.debug.print("error: {t}\n", .{err});
        return;
    };
    defer allocator.free(ids);
    if (index == 0 or index > ids.len) {
        std.debug.print("no thread #{d} (there are {d})\n", .{ index, ids.len });
        return;
    }
    dbg.selectThread(ids[index - 1]) catch |err| {
        std.debug.print("error: {t}\n", .{err});
        return;
    };
    std.debug.print("now on thread #{d} (thread {d})", .{ index, ids[index - 1] });
    if (dbg.pcOf(ids[index - 1])) |pc| {
        printLocationSuffix(dbg, pc);
    } else |_| std.debug.print("\n", .{});
}

fn printBacktrace(dbg: *Debugger, allocator: std.mem.Allocator) void {
    const frames = dbg.backtrace(allocator, 64, dbg.currentThread()) catch |err| {
        std.debug.print("error: {t}\n", .{err});
        return;
    };
    defer allocator.free(frames);
    const selected = dbg.currentFrame();
    for (frames, 0..) |frame, i| {
        // For return addresses, the call instruction is just before, so look
        // up address-1 or we'd report the line *after* the call.
        const lookup = if (frame.is_return_address) frame.address - 1 else frame.address;
        // The marker is what makes `frame <n>` visible: `locals` answers about
        // this row, and nothing else on screen would say which one it is.
        std.debug.print("{s} #{d: <2} 0x{x}", .{ if (i == selected) "*" else " ", i, frame.address });
        if (frame.inlined) |inlined| {
            // Marked, and it has to be: this frame is not on the machine stack,
            // and a reader who takes it for a real one would look for a return
            // address that does not exist.
            const src = dbg.describeAddress(lookup);
            std.debug.print(" in {s} [inlined]", .{inlined.name});
            if (src) |s| {
                std.debug.print(" at {s}:{d}\n", .{ std.fs.path.basename(s.file), inlined.line });
            } else {
                std.debug.print(" at line {d}\n", .{inlined.line});
            }
            continue;
        }
        printLocationSuffix(dbg, lookup);
    }
}

/// `set <target> = <value>`: change a variable or a register.
///
/// The split is on the first `=`, not on whitespace, so both sides keep their
/// spaces: `set nested.point.x = -1` is one target and one value. A register is
/// spelled with a `$` — `set $rip = 0x...` — because a bare `rip` could just as
/// well be a variable, and picking one silently would write to the wrong thing.
fn setValue(dbg: *Debugger, allocator: std.mem.Allocator, rest: []const u8) void {
    const eq_at = std.mem.indexOfScalar(u8, rest, '=') orelse {
        std.debug.print("usage: set <variable|$register> = <value>\n", .{});
        return;
    };
    const target = std.mem.trim(u8, rest[0..eq_at], " \t");
    const value = std.mem.trim(u8, rest[eq_at + 1 ..], " \t");
    if (target.len == 0 or value.len == 0) {
        std.debug.print("usage: set <variable|$register> = <value>\n", .{});
        return;
    }

    if (target[0] == '$') {
        const number = std.fmt.parseInt(u64, value, 0) catch {
            std.debug.print("not a number: '{s}'\n", .{value});
            return;
        };
        dbg.writeRegister(dbg.currentThread(), target, number) catch |err| {
            std.debug.print("could not set {s}: {t}\n", .{ target, err });
            return;
        };
        std.debug.print("  {s} = 0x{x}\n", .{ target, number });
        return;
    }

    const view = dbg.currentFrameView() catch |err| {
        std.debug.print("could not set '{s}': {t}\n", .{ target, err });
        return;
    };
    const written = dbg.writeExpression(allocator, target, value, view) catch |err| {
        std.debug.print("could not set '{s}': {t}\n", .{ target, err });
        return;
    };
    defer allocator.free(written.rendered);
    // The value read back out of the debuggee, not the text that was typed.
    // Echoing the input would report success for a write that did not land.
    std.debug.print("  {s} = {s}\n", .{ target, written.rendered });
}

/// `frame <n>`: point `locals` and `print` at another frame of the stack.
///
/// The number is the one `bt` prints, inlined frames included. With no argument
/// it reports the current selection rather than resetting it — a bare `frame` is
/// a question, and silently jumping back to 0 would answer it by changing it.
fn selectFrame(dbg: *Debugger, allocator: std.mem.Allocator, argument: ?[]const u8) void {
    const spec = argument orelse {
        describeFrame(dbg, allocator, dbg.currentFrame());
        return;
    };
    const index = std.fmt.parseInt(usize, spec, 10) catch {
        std.debug.print("usage: frame <n>   (the number `bt` prints)\n", .{});
        return;
    };
    dbg.selectFrame(index) catch |err| switch (err) {
        // Named rather than clamped. Selecting frame 9 of a five-frame stack and
        // getting frame 4's locals under the number 9 is the failure this whole
        // change exists to remove.
        error.NoSuchFrame => {
            std.debug.print("no frame #{d}: the stack is not that deep\n", .{index});
            return;
        },
        else => {
            std.debug.print("could not select frame #{d}: {t}\n", .{ index, err });
            return;
        },
    };
    describeFrame(dbg, allocator, index);
}

fn describeFrame(dbg: *Debugger, allocator: std.mem.Allocator, index: usize) void {
    const frames = dbg.backtrace(allocator, index + 1, dbg.currentThread()) catch {
        std.debug.print("frame #{d}\n", .{index});
        return;
    };
    defer allocator.free(frames);
    if (index >= frames.len) {
        std.debug.print("frame #{d}\n", .{index});
        return;
    }
    const frame = frames[index];
    const lookup = if (frame.is_return_address) frame.address - 1 else frame.address;
    std.debug.print("frame #{d} 0x{x}", .{ index, frame.address });
    if (frame.inlined) |inlined| {
        std.debug.print(" in {s} [inlined] at line {d}\n", .{ inlined.name, inlined.line });
        return;
    }
    printLocationSuffix(dbg, lookup);
}

fn listFunctions(dbg: *Debugger, allocator: std.mem.Allocator, needle: []const u8) void {
    if (dbg.mainSymbols() == null) {
        std.debug.print("no debug info: {?t}\n", .{dbg.symbolError()});
        return;
    }
    var found: std.ArrayList(Debugger.FoundFunction) = .empty;
    defer found.deinit(allocator);
    dbg.findFunctions(allocator, needle, &found) catch return;
    if (found.items.len == 0) {
        std.debug.print("no functions matching '{s}'\n", .{needle});
        return;
    }
    // Long lists are usually the std library; keep the output readable.
    const limit = @min(found.items.len, 40);
    for (found.items[0..limit]) |f| {
        // The module is named only when it is not the exe: `add` in the program
        // being debugged needs no qualifier, and one in a DLL does.
        if (std.mem.eql(u8, f.module, std.fs.path.basename(dbg.exe_path))) {
            std.debug.print("  0x{x} {s}\n", .{ f.address, f.name });
        } else {
            std.debug.print("  0x{x} {s}  [{s}]\n", .{ f.address, f.name, f.module });
        }
    }
    if (found.items.len > limit)
        std.debug.print("  ... and {d} more (narrow the search)\n", .{found.items.len - limit});
}

fn printRegisters(r: @import("target/Target.zig").Registers) void {
    std.debug.print(
        \\  rip 0x{x:0>16}  rsp 0x{x:0>16}  rbp 0x{x:0>16}
        \\  rax 0x{x:0>16}  rbx 0x{x:0>16}  rcx 0x{x:0>16}
        \\  rdx 0x{x:0>16}  rsi 0x{x:0>16}  rdi 0x{x:0>16}
        \\  r8  0x{x:0>16}  r9  0x{x:0>16}  r10 0x{x:0>16}
        \\  r11 0x{x:0>16}  r12 0x{x:0>16}  r13 0x{x:0>16}
        \\  r14 0x{x:0>16}  r15 0x{x:0>16}  eflags 0x{x}
        \\
    , .{
        r.rip, r.rsp, r.rbp,
        r.rax, r.rbx, r.rcx,
        r.rdx, r.rsi, r.rdi,
        r.r8,  r.r9,  r.r10,
        r.r11, r.r12, r.r13,
        r.r14, r.r15, r.eflags,
    });
    // Raw bits rather than a float rendering: an XMM register does not know
    // whether it holds two f64s, four f32s or sixteen bytes, and picking one
    // interpretation would be authoritative-looking guesswork. `print` renders
    // a float local properly because there the *type* says how to read it.
    if (r.xmm) |xmm| {
        var i: usize = 0;
        while (i < 16) : (i += 2) {
            std.debug.print("  xmm{d:<2} 0x{x:0>32}  xmm{d:<2} 0x{x:0>32}\n", .{
                i, xmm[i], i + 1, xmm[i + 1],
            });
        }
    } else {
        std.debug.print("  xmm: not captured for this thread\n", .{});
    }
}

/// Biggest hexdump the CLI will produce. `mem 0x0 999999999` allocated a
/// gigabyte on the user's word, and a bigger number failed the allocation and
/// then printed *nothing* — which reads as "that memory is empty".
const max_dump_bytes = 64 * 1024;

/// How many instructions `disas` shows without being asked for a number, and the most
/// it will show when asked. The cap is not politeness: a count read from a command line
/// is user input, and a listing of four billion lines is a hung terminal.
const default_disas_count = 12;
const max_disas_count = 400;

/// Is this the whole text of a plain decimal number?
///
/// Deliberately strict: `0x10` has a prefix, `1227e0` has hex digits, and both are
/// addresses. Only an unadorned run of decimal digits reads as a count.
fn isDecimal(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

test "isDecimal: only a bare decimal number is a count" {
    const testing = std.testing;
    try testing.expect(isDecimal("6"));
    try testing.expect(isDecimal("400"));
    // Anything that could be an address is one. `1227e0` is what the test program
    // prints as an RVA, and reading it as a count would disassemble nothing.
    try testing.expect(!isDecimal("0x6"));
    try testing.expect(!isDecimal("1227e0"));
    try testing.expect(!isDecimal("base"));
    try testing.expect(!isDecimal("base+0x10"));
    try testing.expect(!isDecimal("entry"));
    try testing.expect(!isDecimal(""));
    try testing.expect(!isDecimal("-6"));
}

/// Disassemble from `address_spec`, or from the selected frame's pc.
///
/// The selected frame's pc and not the live thread's: `frame 1` then `disas` should
/// show the caller, which is the whole reason frame selection exists.
///
/// The decoding lives in `Debugger.disassemble` and not here, because the DAP and MCP
/// surfaces ask the same question — this function is only the layout.
fn disassemble(dbg: *Debugger, allocator: std.mem.Allocator, first: ?[]const u8, second: ?[]const u8) void {
    // `disas 6` means six instructions, not address 6.
    //
    // FOUND BY USING IT: the CLI's address parser accepts bare digits as *hex*, so
    // `mem 1000` reads 0x1000 — a deliberate convenience there, and the wrong reading
    // here, where a small bare number is almost always a count. Nobody writes a code
    // address as a two-digit decimal; anybody who means one can write `0x6`. With two
    // arguments there is no ambiguity at all, so this only applies to a lone one.
    const count_only = second == null and if (first) |t| isDecimal(t) else false;
    const address_spec = if (count_only) null else first;
    const count_spec = if (count_only) first else second;

    const start = if (address_spec) |spec|
        parseAddr(dbg, spec) catch {
            std.debug.print("usage: disas [address] [count]   (a bare number is a count)\n", .{});
            return;
        }
    else blk: {
        const view = dbg.currentFrameView() catch |err| {
            std.debug.print("error: {t}\n", .{err});
            return;
        };
        break :blk view.pc;
    };

    const requested = if (count_spec) |t|
        std.fmt.parseInt(usize, t, 10) catch default_disas_count
    else
        default_disas_count;
    const count = @min(@max(requested, 1), max_disas_count);
    if (count < requested)
        std.debug.print("  (showing {d} of {d} instructions requested)\n", .{ count, requested });

    // Where the program actually is, so the listing can mark it. Taken from the live
    // thread rather than from `start`, because they are the same only when `disas` was
    // given no address.
    const current_pc = dbg.pcOf(dbg.currentThread()) catch null;

    const list = dbg.disassemble(allocator, start, count) catch |err| {
        std.debug.print("error: {t}\n", .{err});
        return;
    };
    defer Debugger.freeInstructions(allocator, list);

    var previous_function: ?[]const u8 = null;
    for (list) |insn| {
        // A heading whenever the listing crosses into another function, because a
        // straight run of addresses gives no clue that it has.
        if (insn.function) |name| {
            if (previous_function == null or !eq(previous_function.?, name)) {
                std.debug.print("{s}:\n", .{name});
                previous_function = name;
            }
        }

        const marker: []const u8 = if (current_pc != null and current_pc.? == insn.address) "->" else "  ";
        std.debug.print("{s}0x{x:0>16}  ", .{ marker, insn.address });
        // The raw bytes, in a fixed-width column so the mnemonics line up.
        var written: usize = 0;
        for (insn.bytes) |byte| {
            std.debug.print("{x:0>2} ", .{byte});
            written += 3;
        }
        for (written..x86.max_length * 3) |_| std.debug.print(" ", .{});
        std.debug.print("{s}\n", .{insn.text orelse "(unknown)"});
    }

    // Fewer than asked for means the walk hit something it would not guess at. Said
    // out loud, because a listing that just stops looks like the function ended.
    if (list.len < count) {
        const next = if (list.len == 0) start else list[list.len - 1].address + list[list.len - 1].bytes.len;
        std.debug.print("  0x{x:0>16}  <unreadable>\n", .{next});
    }
}

/// `x[/spec] <address>` — memory as typed units instead of a hex dump.
///
/// Kept separate from `mem`, which stays what it is: `mem` answers "what bytes are
/// here", and this answers "read this as numbers". Both are worth having, and
/// merging them would mean one of the two questions gets a worse answer.
fn examineMemory(dbg: *Debugger, allocator: std.mem.Allocator, rest: []const u8) void {
    var text = rest;
    var spec_text: []const u8 = "";
    // The leading slash is optional, and so is the whole spec.
    if (std.mem.startsWith(u8, text, "/")) text = text[1..];
    if (std.mem.indexOfAny(u8, text, " \t")) |space| {
        // A first token that is not an address is the spec.
        const first = text[0..space];
        if (!std.mem.startsWith(u8, first, "0x") and !eq(first, "base") and !eq(first, "entry")) {
            spec_text = first;
            text = std.mem.trimStart(u8, text[space..], " \t");
        }
    }
    if (text.len == 0) {
        std.debug.print("usage: x[/count][format][size] <address>   (e.g. x/16xw base+0x1000)\n", .{});
        std.debug.print("  formats: x hex, d signed, u unsigned, c char, s string\n", .{});
        std.debug.print("  sizes:   b 1 byte, h 2, w 4, g 8   (use disas for instructions)\n", .{});
        return;
    }

    const spec = Debugger.ExamineSpec.parse(spec_text) catch {
        std.debug.print("bad format '{s}': expected a count and letters from xducs and bhwg\n", .{spec_text});
        return;
    };
    var address_it = std.mem.tokenizeAny(u8, text, " \t");
    const address = parseAddr(dbg, address_it.next()) catch {
        std.debug.print("could not read '{s}' as an address\n", .{text});
        return;
    };

    if (spec.format == .string) {
        // One string per item, following the NUL each time: `x/2s` on two strings
        // back to back is how anyone reads an array of them.
        var at = address;
        for (0..spec.count) |_| {
            const text_bytes = dbg.readCString(allocator, at, 512) catch |err| {
                std.debug.print("could not read a string at 0x{x}: {t}\n", .{ at, err });
                return;
            };
            defer allocator.free(text_bytes);
            std.debug.print("  0x{x:0>16} \"{s}\"\n", .{ at, text_bytes });
            at += text_bytes.len + 1;
        }
        return;
    }

    const items = dbg.examine(allocator, address, spec) catch |err| {
        std.debug.print("could not examine 0x{x}: {t}\n", .{ address, err });
        return;
    };
    defer allocator.free(items);

    // Column count from the width, so a line stays about the same length whatever
    // the unit is. Bytes eight to a row rather than sixteen: with `0x` prefixes,
    // sixteen wraps in a normal terminal and a wrapped table is unreadable.
    const per_row: usize = switch (spec.unit) {
        1 => 8,
        2 => 8,
        4 => 4,
        else => 2,
    };
    var index: usize = 0;
    while (index < items.len) {
        std.debug.print("  0x{x:0>16} ", .{items[index].address});
        const end = @min(index + per_row, items.len);
        for (items[index..end]) |item| {
            switch (spec.format) {
                .hex => switch (spec.unit) {
                    1 => std.debug.print(" 0x{x:0>2}", .{item.value}),
                    2 => std.debug.print(" 0x{x:0>4}", .{item.value}),
                    4 => std.debug.print(" 0x{x:0>8}", .{item.value}),
                    else => std.debug.print(" 0x{x:0>16}", .{item.value}),
                },
                .unsigned => std.debug.print(" {d}", .{item.value}),
                // Sign-extended from the *named* width, not from 64 bits: reading a
                // u32 0xffffffff as -1 is the whole point of asking for `d`, and
                // printing 4294967295 there would be the unsigned answer twice.
                .signed => std.debug.print(" {d}", .{signExtend(item.value, spec.unit)}),
                .char => std.debug.print(" {c}", .{
                    if (item.value >= 0x20 and item.value < 0x7f) @as(u8, @intCast(item.value)) else '.',
                }),
                .string => unreachable, // handled above
            }
        }
        std.debug.print("\n", .{});
        index = end;
    }
}

/// Interpret the low `width` bytes of `value` as a signed number.
fn signExtend(value: u64, width: u8) i64 {
    return switch (width) {
        1 => @as(i8, @bitCast(@as(u8, @truncate(value)))),
        2 => @as(i16, @bitCast(@as(u16, @truncate(value)))),
        4 => @as(i32, @bitCast(@as(u32, @truncate(value)))),
        else => @bitCast(value),
    };
}

/// `find <start> <length> <pattern>` — where a value lives.
///
/// The pattern is bytes, and how they are spelled is this function's problem: a
/// quoted string, a `0x`-prefixed byte sequence, or a decimal number with an
/// optional width suffix. All three are things a person has in hand when they are
/// hunting a pointer.
fn findInMemory(dbg: *Debugger, allocator: std.mem.Allocator, rest: []const u8) void {
    var it = std.mem.tokenizeAny(u8, rest, " \t");
    const start = parseAddr(dbg, it.next()) catch {
        std.debug.print("usage: find <start> <length> <pattern>\n", .{});
        std.debug.print("  pattern: \"text\" | 0xdeadbeef (bytes, as written) | 1234 (8 bytes)\n", .{});
        return;
    };
    const length = blk: {
        const token = it.next() orelse {
            std.debug.print("usage: find <start> <length> <pattern>\n", .{});
            return;
        };
        if (std.mem.startsWith(u8, token, "0x")) {
            break :blk std.fmt.parseInt(u64, token[2..], 16) catch {
                std.debug.print("could not read '{s}' as a length\n", .{token});
                return;
            };
        }
        break :blk std.fmt.parseInt(u64, token, 10) catch {
            std.debug.print("could not read '{s}' as a length\n", .{token});
            return;
        };
    };
    const pattern_text = std.mem.trim(u8, rest[it.index..], " \t");
    if (pattern_text.len == 0) {
        std.debug.print("usage: find <start> <length> <pattern>\n", .{});
        return;
    }

    var buffer: [Debugger.max_pattern_bytes]u8 = undefined;
    const pattern = Debugger.parseSearchPattern(pattern_text, &buffer) catch {
        std.debug.print("could not read '{s}' as a pattern\n", .{pattern_text});
        return;
    };

    const hits = dbg.findInMemory(allocator, start, length, pattern) catch |err| {
        std.debug.print("could not search: {t}\n", .{err});
        return;
    };
    defer allocator.free(hits);

    if (hits.len == 0) {
        // Said explicitly, and with the range: "no matches" for the wrong range
        // looks exactly like "no matches" for the right one.
        std.debug.print("no match for {d} byte(s) in 0x{x}..0x{x}\n", .{
            pattern.len,
            start,
            start + length,
        });
        return;
    }
    for (hits) |hit| {
        std.debug.print("  0x{x:0>16}", .{hit});
        printLocationSuffix(dbg, hit);
    }
    if (hits.len >= Debugger.max_search_hits) {
        // A truncated list must say so: silently showing the first 256 of many
        // reads as "these are the matches".
        std.debug.print("(stopped at {d} matches; narrow the range)\n", .{hits.len});
    }
}

fn dumpMemory(dbg: *Debugger, allocator: std.mem.Allocator, address: u64, requested: usize) void {
    const len = @min(requested, max_dump_bytes);
    if (len < requested)
        std.debug.print("  (showing {d} of {d} bytes requested)\n", .{ len, requested });
    const buf = allocator.alloc(u8, len) catch {
        std.debug.print("  out of memory for {d} bytes\n", .{len});
        return;
    };
    defer allocator.free(buf);
    dbg.readMemory(address, buf) catch |err| {
        std.debug.print("could not read 0x{x}: {t}\n", .{ address, err });
        return;
    };
    var offset: usize = 0;
    while (offset < buf.len) : (offset += 16) {
        const end = @min(offset + 16, buf.len);
        std.debug.print("  0x{x:0>16} ", .{address + offset});
        for (buf[offset..end]) |byte| std.debug.print("{x:0>2} ", .{byte});
        for (end..offset + 16) |_| std.debug.print("   ", .{});
        std.debug.print(" |", .{});
        for (buf[offset..end]) |byte| {
            std.debug.print("{c}", .{if (byte >= 0x20 and byte < 0x7f) byte else '.'});
        }
        std.debug.print("|\n", .{});
    }
}
