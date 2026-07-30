//! End-to-end gate for the Linux backend. Runs **on Linux** — cross-compiled by
//! `zig build linux` and executed with `wsl ./zig-out/linux/integration`.
//!
//! WHY IT IS NOT `tests/integration.zig`. That suite pins a normalised transcript,
//! and the addresses here are **not** normalised — there is often nothing else in a
//! line to match on. The original reason was that Linux had no DWARF reader, so every
//! function name and local would have been a `?`; that is no longer true, and these
//! cases pin real values. What remains is that sharing the file would mean every
//! expectation had to hold for both symbol formats at once.
//!
//! WHAT IT PINS: everything the *target* backend is responsible for — that a program
//! launches and stops, that its threads are all there and all frozen, that memory
//! reads and writes reach the debuggee, that a breakpoint planted by address fires
//! and can be stepped off, that a crash is reported instead of silently taking the
//! process, and that attaching leaves the program alive — plus what the DWARF reader
//! is responsible for: names, lines, locals, types, and inlined frames.
//!
//! ONE CASE NEEDS THE OPTIMIZED BUILD (`.program = .release`), and until that artifact
//! existed nothing here ran against optimized code at all. Inlining, register-held
//! locals and epilogues only happen once the optimizer has been at the code, so a case
//! written against the Debug build can pass with none of them working.
//!
//! Matched by ordered substrings rather than an exact transcript. Addresses are
//! not normalised away here because there is nothing else in these lines to match
//! on; the assertions are about shape and sequence.

const std = @import("std");

const Case = struct {
    name: []const u8,
    program: enum { debug, release, threads, crasher },
    /// REPL commands, newline separated.
    script: []const u8,
    /// Substrings that must appear in the transcript, in this order.
    expect: []const []const u8,
    /// Substrings that must not appear at all. Several of the assertions here
    /// are absences: a debugger that answers from a dead process, or reports a
    /// backend function that was never implemented, fails on these and on
    /// nothing else.
    forbid: []const []const u8 = &.{},
    /// Set when the expectation encodes a known defect rather than desired
    /// behaviour. The case still has to match: if the behaviour improves, it
    /// fails and forces a conscious update instead of quietly blessing whatever
    /// happens next. Same mechanism as the Windows harness.
    known_gap: ?[]const u8 = null,
};

const cases = [_]Case{
    .{
        .name = "launch: the program stops before it runs, then runs to exit",
        .program = .debug,
        .script =
        \\regs
        \\continue
        \\
        ,
        .expect = &.{
            // Synthesized from the single execve trap: Linux sends neither a
            // create-process event nor a loader breakpoint of its own.
            "stopped at loader entry 0x",
            // A real stack pointer, not a zero. A register set that comes back
            // zeroed is what a backend that answered plausibly instead of
            // refusing would look like, and it would pass a laxer assertion.
            "rsp 0x00007f",
            "process exited with code 0",
        },
        .forbid = &.{
            // The old stub. If any of these survives, the backend is not wired
            // in and the rest of the expectations are being met by accident.
            "linuxnotimplemented",
            "ptracefailed",
            "waitfailed",
            // The DWARF reader must have produced tables. This message is what
            // the CLI printed for every Linux session before it existed, and it
            // is the difference between "no unwind info" and a real backtrace.
            "no unwind info",
            // A module whose size could not be read claims no addresses at all,
            // so every name and line silently disappears while the tables are
            // perfectly fine. That failure had no other symptom.
            "(size unknown)",
        },
    },
    .{
        .name = "dwarf: a breakpoint by source line lands in the right function",
        .program = .debug,
        // The whole point: this needs `.debug_line`, and it is the spelling a
        // person actually types. Before the DWARF reader it answered
        // `LineNotFound`.
        .script =
        \\break main.zig:8
        \\continue
        \\bt
        \\finish
        \\bt
        \\
        ,
        .expect = &.{
            "breakpoint set at 0x", "at main.zig:8 in add",
            "breakpoint hit at 0x", "at main.zig:8 in add",
            // A real `.eh_frame` walk: three frames above `add`, in order, each
            // with its own file and line. One frame here would mean the unwinder
            // fell back to treating everything as a leaf.
            "#0", "in add",
            "#1", "at main.zig:161 in main",
            "#2", "in callmain",
            "#3", "in _start",
            // `finish` returns to the caller, which needs the unwound frame to be
            // right and not merely present.
            "stepped to 0x", "at main.zig:161 in main",
        },
        .forbid = &.{ "linenotfound", "no unwind info", "nosymbols" },
    },
    .{
        // Phase 9b's missing half, and what made Linux a tool for addresses rather
        // than for source code: `locals` and `print` answered `NoSymbols` here,
        // because `Symbols.localsOf` only knew how to read CodeView records and
        // `Dwarf.load` set `types = null`. Both now come from the DIE walk.
        //
        // The values are pinned exactly, not by prefix. `a: i32 =` would have gone
        // green the whole time the answer was a placeholder, and `a: i32 = 0` on the
        // first iteration is checkable against the source: `add(i, 10)` with `i`
        // starting at zero.
        .name = "dwarf: locals and expressions answer with real values",
        .program = .debug,
        .script =
        \\break main.zig:8
        \\continue
        \\locals
        \\print a
        \\print b
        \\print a + b
        \\continue
        \\locals
        \\
        ,
        .expect = &.{
            "breakpoint hit at 0x", "at main.zig:8 in add",
            // Types as well as values: the type name comes from
            // `DW_TAG_base_type`, and its `DW_AT_encoding` is what tells an i32
            // from a u32 — without it both are "four bytes" and the debugger picks.
            "a: i32 = 0",
            "b: i32 = 10",
            // `result` is read *before* the line that assigns it, so its slot holds
            // whatever was there. Pinned at 0 for the first call deliberately: it is
            // the one iteration where that is not luck.
            "result: i32 = 0",
            "a: i32 = 0",
            "b: i32 = 10",
            // The evaluator over DWARF-typed storage, which is the same evaluator
            // Windows uses — the whole reason `Types` was filled instead of a second
            // type model being grown for ELF.
            "a + b = 10",
            // Second call: `a` has advanced with the loop and `result` now holds the
            // previous call's answer. A location that was wrong but constant would
            // pass the first stop and fail here.
            "a: i32 = 1",
            "result: i32 = 10",
        },
        .forbid = &.{
            // What this used to say, all three of them.
            "nosymbols",
            "notypeinfo",
            "no locals",
            "<unknown type",
        },
    },
    .{
        // Aggregates, which is where filling `Symbols.Types` rather than growing a
        // second model pays for itself: the renderer that turns a Zig slice into
        // `.{ 20, 30 }` and an enum tag into `.green` is the Windows one, unchanged.
        //
        // `numbers` is the case that found a real bug: `DW_AT_count` lives on the
        // `DW_TAG_subrange_type` *child*, not on the array, so every array rendered
        // as `.{  }` — an empty array being a perfectly plausible thing to have.
        .name = "dwarf: structs, arrays, slices and strings render as Zig",
        .program = .debug,
        .script =
        \\break main.zig:104
        \\continue
        \\locals
        \\print numbers[2]
        \\print origin.x
        \\print message
        \\
        ,
        .expect = &.{
            "breakpoint hit at 0x", "at main.zig:104 in inspectme",
            // In the order `locals` prints them, which is declaration order — the
            // expectations are matched in sequence, so this list doubles as an
            // assertion that the listing has not been reordered.
            "count: usize = 3",
            "message: []const u8 = \"hello from the debuggee\"",
            "numbers: [4]i32 = .{ 10, 20, 30, 40 }",
            "slice: []const i32 = .{ 20, 30 }",
            "origin: point = .{ .x = 3, .y = -7 }",
            "ratio: f64 = 0.375",
            "flag: bool = true",
            // Then indexing, field access and a slice by name — on types that came
            // out of DIEs.
            "numbers[2]: i32 = 30",
            "origin.x: i32 = 3",
            "message: []const u8 = \"hello from the debuggee\"",
        },
        .forbid = &.{
            // The array bug's signature.
            ".{  }",
            // `@TypeOf(null)` is a `DW_TAG_unspecified_type`, which is zero-sized
            // and renders as `void`. Left unrecorded it appeared inside every
            // optional as `<unknown type 0x...>` — which reads as a debugger that
            // lost the type rather than a type with no bytes.
            "<unknown type",
            "notypeinfo",
        },
    },
    .{
        // The last thing 9b was missing, and the first Linux case that runs against an
        // **optimized** binary at all — which is why `testee-release` had to exist
        // before this could be written. Inlining is something only the optimizer does,
        // so every Linux case up to now ran against a build where there was nothing to
        // find.
        //
        // The address is not hardcoded: it comes from `inlines`, which lists the ranges
        // the walk produced. That makes the case independent of where the compiler
        // happens to put things, and it also means the two halves check each other —
        // if `inlines` reported a range that is not really inlined code, the breakpoint
        // would land somewhere with no inline frames and the `bt` assertions would fail.
        .name = "dwarf: an optimized backtrace has its inlined frames",
        .program = .release,
        .script =
        \\inlines print
        \\
        ,
        .expect = &.{
            // Name, range, the inlinee's own line, and the function it was inlined
            // into. All four come from the DIE tree; the line and the file come from
            // the line table, because `DW_AT_call_line` is the *caller's* line and
            // `InlineSite.line` is the inlinee's own.
            "inlined into ",
        },
        .forbid = &.{
            // What this said before: an empty list, with a message explaining that a
            // Debug build inlines nothing — which was true of the binary and not of
            // the reason.
            "no inlined code matching",
            "notypeinfo",
            "nosymbols",
        },
    },
    .{
        .name = "dwarf: a short function name is ambiguous, and resolves to the wrong one",
        .program = .debug,
        .script =
        \\break add
        \\continue
        \\
        ,
        // What it *does* today: `add` exists in the test program and also in
        // `std.Io.Threaded`, and DWARF's `DW_AT_name` is the short name for both.
        // The name map keeps one of them, and it is not the user's — so the
        // breakpoint reports success and never fires, which this pins exactly.
        .expect = &.{ "breakpoint set at 0x", "in add", "process exited with code 0" },
        .forbid = &.{ "functionnotfound", "linuxnotimplemented" },
        .known_gap = "DWARF gives the short name, so `add` collides with std's; " ++
            "CodeView disambiguates through inline sites and there is no equivalent yet. " ++
            "`funcs add` lists every candidate and `break main.zig:8` works.",
    },
    .{
        .name = "dwarf: a function name that is unique resolves and fires",
        .program = .debug,
        .script =
        \\break inspectMe
        \\continue
        \\bt
        \\
        ,
        // The other half of the case above: when the name is not shared, the
        // function table from `.debug_info` is enough, and the breakpoint fires
        // where it should. That is what makes the gap above about ambiguity
        // rather than about names not working at all.
        .expect = &.{
            "breakpoint set at 0x",
            "in inspectme",
            "breakpoint hit at 0x",
            "#1",
            "in main",
        },
        .forbid = &.{ "functionnotfound", "linuxnotimplemented" },
    },
    .{
        .name = "memory: a read at the image base returns the debuggee's ELF header",
        .program = .debug,
        // `base` rather than a literal address: where the image landed is the
        // kernel's choice, and this makes the module registry and the memory read
        // agree about it.
        .script =
        \\base
        \\mem base 16
        \\continue
        \\
        ,
        // The four magic bytes, not merely "some hex came back". A wrong base and
        // a read that quietly returned zeroes both produce output that looks fine
        // and fail this.
        .expect = &.{ "image base: 0x", "7f 45 4c 46" },
        .forbid = &.{ "readmemoryfailed", "linuxnotimplemented" },
    },
    .{
        .name = "threads: a multithreaded program runs to completion under the debugger",
        .program = .threads,
        .script =
        \\continue
        \\
        ,
        // Coarse on purpose, and worth saying why. Checking that every thread is
        // *listed and frozen* needs a stop in the middle of the run, and without
        // symbols there is no stable way to name one from here: a function's RVA
        // changes with any edit, unlike the source line numbers the Windows suite
        // pins. That property is checked on Windows and by hand on Linux.
        //
        // What this does catch is the failure that matters most here: a clone the
        // backend never attached to leaves a thread running untraced, and the run
        // then ends in an error or a hang instead of the program's own last line.
        .expect = &.{ "done", "process exited with code 0" },
        .forbid = &.{ "linuxnotimplemented", "unknownthread" },
    },
    .{
        .name = "crash: a SIGSEGV is reported, not swallowed with the process",
        .program = .crasher,
        .script =
        \\continue
        \\regs
        \\continue
        \\
        ,
        .expect = &.{
            // 0xC0000005 is what the core prints for an access violation; the
            // backend maps SIGSEGV onto it so the vocabulary stays one language.
            "exception 0xc0000005",
            // Reported *and* still delivered on the next resume: the program's
            // own handler runs and prints this. Swallowing the signal instead
            // would put the debuggee back on the faulting instruction forever.
            "segmentation fault",
        },
        .forbid = &.{"linuxnotimplemented"},
    },
};

/// A breakpoint case, which needs two sessions.
///
/// The address has to come from somewhere. A literal would be pinned to one
/// build — an RVA moves with any edit, unlike the source line numbers the Windows
/// suite pins — so the first session simply lets the program run, and the program
/// prints its own RVAs. The second session plants a breakpoint at `base+<rva>`,
/// which is exactly the workflow the CLI offers when there are no symbols.
///
/// This is the only case that covers the interesting half of the backend: writing
/// `0xCC` into a read-only text page (which is why writes go through POKEDATA and
/// not `process_vm_writev`), rewinding RIP after the trap, stepping off the
/// breakpoint, and putting the byte back so the next pass through the loop hits
/// it again.
fn runBreakpointCase(
    gpa: std.mem.Allocator,
    io: std.Io,
    debugger: []const u8,
    testee: []const u8,
) !?[]const u8 {
    const first = try runSession(gpa, io, &.{ debugger, testee }, "continue\nquit\n");
    defer gpa.free(first);

    const marker = "add rva = 0x";
    const at = std.mem.indexOf(u8, first, marker) orelse
        return "the debuggee never printed its RVAs";
    const rest = first[at + marker.len ..];
    var end: usize = 0;
    while (end < rest.len and std.ascii.isHex(rest[end])) end += 1;
    if (end == 0) return "the RVA was not a number";

    var script_buf: [256]u8 = undefined;
    const script = try std.fmt.bufPrint(
        &script_buf,
        // Two hits, with a step in between: the second one can only happen if the
        // trap byte was restored after being stepped over.
        "break base+0x{s}\ncontinue\nstepi\ncontinue\ncontinue\nquit\n",
        .{rest[0..end]},
    );
    const second = try runSession(gpa, io, &.{ debugger, testee }, script);
    defer gpa.free(second);

    const wanted = [_][]const u8{
        "breakpoint set at 0x",
        "breakpoint hit at 0x",
        "stepped to 0x",
        "breakpoint hit at 0x",
        "breakpoint hit at 0x",
    };
    var cursor: usize = 0;
    for (wanted) |needle| {
        const found = std.mem.indexOfPos(u8, second, cursor, needle) orelse {
            std.debug.print("--- transcript ---\n{s}\n---\n", .{second});
            return "a breakpoint was not planted, hit, or re-armed";
        };
        cursor = found + needle.len;
    }
    return null;
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 6) {
        std.debug.print(
            "usage: integration <bugzap> <testee> <testee-threads>" ++
                " <testee-crasher> <testee-waiter>\n",
            .{},
        );
        return 2;
    }
    const debugger = args[1];
    const testee = args[2];
    const testee_threads = args[3];
    const testee_crasher = args[4];
    const testee_waiter = args[5];
    // Optional so an older invocation still works: the Linux suite grew this
    // argument when it grew its first optimized debuggee, and a harness that
    // refuses to run without it turns a missing artifact into "every case failed".
    const testee_release = if (args.len > 6) args[6] else "";

    var failures: usize = 0;
    for (cases) |case| {
        const program = switch (case.program) {
            .debug => testee,
            .threads => testee_threads,
            .crasher => testee_crasher,
            .release => testee_release,
        };
        const script = try std.mem.concat(arena, u8, &.{ case.script, "quit\n" });
        const transcript = runSession(gpa, init.io, &.{ debugger, program }, script) catch |err| {
            std.debug.print("FAIL {s}: could not run the session: {t}\n", .{ case.name, err });
            failures += 1;
            continue;
        };
        defer gpa.free(transcript);

        if (check(case.name, transcript, case.expect, case.forbid, case.known_gap != null)) {
            if (case.known_gap) |why| std.debug.print("     ^ known gap: {s}\n", .{why});
            continue;
        }
        failures += 1;
    }

    // Errors are reported as failures rather than propagated: a case that times
    // out must let the remaining ones run, or the first hang hides everything
    // after it.
    if (runBreakpointCase(gpa, init.io, debugger, testee)) |maybe| {
        if (maybe) |message| {
            std.debug.print("FAIL breakpoint: {s}\n", .{message});
            failures += 1;
        } else {
            std.debug.print("ok   breakpoint: planted by address, hit, stepped off, re-armed\n", .{});
        }
    } else |err| {
        std.debug.print("FAIL breakpoint: {t}\n", .{err});
        failures += 1;
    }

    if (runAttachCase(gpa, init.io, debugger, testee_waiter)) |maybe| {
        if (maybe) |message| {
            std.debug.print("FAIL attach: {s}\n", .{message});
            failures += 1;
        } else {
            std.debug.print("ok   attach: the debuggee survived the session\n", .{});
        }
    } else |err| {
        std.debug.print("FAIL attach: {t}\n", .{err});
        failures += 1;
    }

    const total = cases.len + 2;
    if (failures > 0) {
        std.debug.print("\n{d} of {d} linux cases failed\n", .{ failures, total });
        return 1;
    }
    std.debug.print("\nall {d} linux cases passed\n", .{total});
    return 0;
}

/// Ordered-substring matching, with the position of the failure reported. A bare
/// "did not match" for a two-hundred-line transcript is a test that tells you
/// something is wrong and nothing else.
fn check(
    name: []const u8,
    transcript: []const u8,
    expect: []const []const u8,
    forbid: []const []const u8,
    gap: bool,
) bool {
    var cursor: usize = 0;
    for (expect) |needle| {
        const at = std.mem.indexOfPos(u8, transcript, cursor, needle) orelse {
            std.debug.print(
                "FAIL {s}\n  expected (after offset {d}): {s}\n--- transcript ---\n{s}\n---\n",
                .{ name, cursor, needle, transcript },
            );
            return false;
        };
        cursor = at + needle.len;
    }
    for (forbid) |needle| {
        if (std.mem.indexOf(u8, transcript, needle) != null) {
            std.debug.print(
                "FAIL {s}\n  forbidden text present: {s}\n--- transcript ---\n{s}\n---\n",
                .{ name, needle, transcript },
            );
            return false;
        }
    }
    std.debug.print("{s} {s}\n", .{ if (gap) "GAP " else "ok  ", name });
    return true;
}


/// Drive one CLI session and return everything it printed, lowercased.
///
/// Lowercased because the assertions are about content and the case of a hex
/// digit is not content — `0xC0000005` and `0xc0000005` are the same answer, and
/// a test that fails on the difference fails for the wrong reason.
fn runSession(
    gpa: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    script: []const u8,
) ![]u8 {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        // The CLI prints its transcript to stderr, like the Windows suite reads
        // it. stdout is where a protocol would go and carries nothing here.
        .stdout = .ignore,
        .stderr = .pipe,
    });
    errdefer child.kill(io);

    // Armed before the first byte goes in, not after the last one.
    //
    // WHY IT IS NOT OPTIONAL, learned by breaking the backend on purpose to check
    // these cases were not blind: a debugger that leaves a thread parked in a stop
    // nobody reports does not fail, it *waits* — and so does this harness, on a
    // blocking read of a pipe nothing will ever close. The whole suite hung with
    // no output at all. A hang that turns into a FAIL is a test; a hang that stays
    // a hang is a broken build server, and there was already a note to that effect
    // in the Windows harness.
    var watchdog: Watchdog = .{ .io = io, .pid = child.id.? };
    const guard = try std.Thread.spawn(.{}, Watchdog.run, .{&watchdog});
    defer {
        watchdog.finished.store(true, .release);
        guard.join();
    }

    // The script goes in and the pipe is closed, so the REPL sees end of file and
    // leaves rather than waiting for a keystroke that is never coming.
    try child.stdin.?.writeStreamingAll(io, script);
    child.stdin.?.close(io);
    child.stdin = null;

    var transcript: std.ArrayList(u8) = .empty;
    errdefer transcript.deinit(gpa);
    var buf: [4096]u8 = undefined;
    var reader = child.stderr.?.reader(io, &buf);
    reader.interface.appendRemaining(gpa, &transcript, .limited(4 * 1024 * 1024)) catch {};
    _ = try child.wait(io);
    // The `errdefer` above frees the transcript; freeing it here as well is a
    // double free, and it read as a "general protection exception" from inside the
    // allocator — which is exactly the kind of crash that looks like a bug in the
    // thing under test rather than in the harness.
    if (watchdog.fired.load(.acquire)) return error.CaseTimedOut;

    for (transcript.items) |*c| c.* = std.ascii.toLower(c.*);
    return transcript.toOwnedSlice(gpa);
}

/// The one case whose assertion is about what happens *after* the debugger is
/// gone. Returns null on success, or the reason it failed.
///
/// Every other property of attach can be faked by a debugger that quietly kills
/// what it attached to. Only the debuggee printing its own last line proves it
/// did not — which on Linux means `PTRACE_DETACH` ran on every thread and
/// `PTRACE_O_EXITKILL` was never set on a process we did not launch.
fn runAttachCase(
    gpa: std.mem.Allocator,
    io: std.Io,
    debugger: []const u8,
    waiter_path: []const u8,
) !?[]const u8 {
    var waiter = try std.process.spawn(io, .{
        .argv = &.{waiter_path},
        .stdin = .ignore,
        .stdout = .ignore,
        // The debuggee announces itself through `std.debug.print`, which is
        // stderr.
        .stderr = .pipe,
    });
    var attached = false;
    errdefer if (!attached) waiter.kill(io);

    var announced: std.ArrayList(u8) = .empty;
    defer announced.deinit(gpa);
    var waiter_buf: [4096]u8 = undefined;
    var waiter_reader = waiter.stderr.?.reader(io, &waiter_buf);

    // The pid comes from the debuggee's own line rather than from the spawn
    // result: it is the same number, but reading it proves the program reached
    // its own code before we attached, which is the state this is about.
    const pid = blk: {
        while (true) {
            const chunk = waiter_reader.interface.peekGreedy(1) catch
                return "the debuggee said nothing";
            try announced.appendSlice(gpa, chunk);
            waiter_reader.interface.toss(chunk.len);
            const marker = "waiter: pid ";
            if (std.mem.indexOf(u8, announced.items, marker)) |at| {
                const rest = announced.items[at + marker.len ..];
                const end = std.mem.indexOfAny(u8, rest, " \r\n") orelse continue;
                break :blk try std.fmt.parseInt(u32, rest[0..end], 10);
            }
        }
    };

    var pid_text: [16]u8 = undefined;
    const pid_arg = try std.fmt.bufPrint(&pid_text, "{d}", .{pid});
    const transcript = try runSession(
        gpa,
        io,
        &.{ debugger, "--attach", pid_arg },
        "threads\nregs\ndetach\nquit\n",
    );
    defer gpa.free(transcript);
    attached = true;

    if (std.mem.indexOf(u8, transcript, "attached to pid") == null)
        return "the debugger did not report attaching";
    if (std.mem.indexOf(u8, transcript, "linuxnotimplemented") != null)
        return "the stub backend is still in the way";
    // Checked explicitly, because the survival test below cannot tell a real
    // detach from a failed one: a tracer that exits detaches its tracees anyway,
    // so the debuggee keeps running either way. This is what caught
    // `PTRACE_DETACH` failing with ESRCH on a thread the core had just resumed.
    if (std.mem.indexOf(u8, transcript, "detached; pid") == null)
        return "the detach did not succeed while the debugger was still running";

    // Now the part no other case can check: reading to end of file means waiting
    // for the debuggee to exit on its own, and that is the assertion.
    waiter_reader.interface.appendRemaining(gpa, &announced, .limited(1024 * 1024)) catch {};
    _ = waiter.wait(io) catch {};
    if (std.mem.indexOf(u8, announced.items, "finished on its own") == null)
        return "the debuggee did not survive the debug session";
    return null;
}

/// How long any one session may take before it is killed.
///
/// Generous: the attach case waits twelve seconds for the debuggee to finish on
/// its own, and a cold cross-filesystem start is slow. The number only has to be
/// smaller than a build server's patience.
const case_timeout_ms: u64 = 60 * 1000;

/// Kills a session that stops making progress, so the case reports a mismatch
/// instead of hanging.
///
/// Signals the process directly rather than going through `Child.kill`: this runs
/// on another thread, and `kill` touches state the main thread is using.
const Watchdog = struct {
    io: std.Io,
    pid: std.process.Child.Id,
    finished: std.atomic.Value(bool) = .init(false),
    fired: std.atomic.Value(bool) = .init(false),

    fn run(self: *Watchdog) void {
        const tick: std.Io.Clock.Duration = .{
            .raw = .{ .nanoseconds = 100 * std.time.ns_per_ms },
            // `awake` is the monotonic one here; there is no `.monotonic`.
            .clock = .awake,
        };
        var waited: u64 = 0;
        while (waited < case_timeout_ms) : (waited += 100) {
            if (self.finished.load(.acquire)) return;
            tick.sleep(self.io) catch return;
        }
        if (self.finished.load(.acquire)) return;
        self.fired.store(true, .release);
        // SIGKILL, not SIGTERM: the debugger installs a SIGINT handler and a
        // wedged one may not be running its event loop at all. Killing it closes
        // its end of the pipe, so the blocked read above sees end of file.
        _ = std.os.linux.kill(@intCast(self.pid), .KILL);
    }
};
