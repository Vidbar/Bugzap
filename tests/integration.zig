//! End-to-end regression gate: drives the real debugger against real compiled
//! programs and compares a normalised transcript.
//!
//! Run with `zig build integration`. The build passes the artifact paths, so it
//! never touches `zig-out/` — which matters because a running MCP server keeps
//! `bugzap.exe` locked there.
//!
//! WHY NORMALISE: addresses move with ASLR, and pids and thread ids change
//! every run, so a literal comparison would fail always. RVAs are stable and
//! are deliberately left alone.
//!
//! WHY FILTER THE DEBUGGEE: the debuggee shares our stdout pipe in CLI mode, so
//! its writes land at flush-dependent points — sometimes glued onto the middle
//! of a prompt line. Its output is cut out here and asserted separately, by
//! content rather than position.

const std = @import("std");
const builtin = @import("builtin");

/// The values a case cannot write down because only the harness knows them.
///
/// `program` is the artifact path. `pid` is set for a case the harness started a
/// debuggee for, and `dump` for one that writes a file the runner then deletes;
/// both are null otherwise, and asking for a null one is an error rather than a
/// substitution — see `expandMarkers`.
const Subst = struct {
    program: []const u8,
    pid: ?u32 = null,
    dump: ?[]const u8 = null,
};

const Case = struct {
    name: []const u8,
    /// Which compiled program to debug.
    program: enum { debug, release, threads, host, waiter },
    /// Commands fed to the REPL, newline separated.
    script: []const u8,
    /// Expected transcript after normalisation, one line per entry.
    expect: []const []const u8,
    /// Debuggee output that must appear somewhere, order-independent.
    expect_program_output: []const []const u8 = &.{},
    /// Set when the expectation encodes a known defect rather than desired
    /// behaviour. The case still has to match exactly: if the behaviour
    /// improves, this fails and forces a conscious update instead of quietly
    /// blessing whatever happens next.
    known_gap: ?[]const u8 = null,
};

/// A case against the MCP surface instead of the CLI.
///
/// WHY THIS EXISTS: a brute-force session against the machine-facing surfaces
/// turned up six defects that no CLI transcript could have caught — inspection
/// answering from a process that had already exited, a negative length taking
/// the server down, a request longer than the buffer killing it silently. The
/// CLI leaves its loop when the debuggee exits, so those states are only
/// reachable through a session that outlives the process.
///
/// Matched by ordered substrings rather than an exact transcript: the responses
/// are JSON with addresses and pids in them, and pinning every byte would make
/// the case fail for reasons that have nothing to do with what it tests.
const McpCase = struct {
    name: []const u8,
    program: enum { debug, release, threads, host, waiter, crasher },
    /// JSON-RPC lines. `{PROGRAM}` becomes the artifact path, `{HUGE}` becomes
    /// two megabytes of filler.
    requests: []const []const u8,
    /// Substrings that must appear in the responses, in this order.
    expect: []const []const u8,
    /// Substrings that must not appear at all. This is how "does not answer from
    /// a corpse" gets pinned: the absence is the point.
    forbid: []const []const u8 = &.{},
    /// Start the debuggee *before* the server and publish its pid as `{PID}`, for
    /// a case that attaches instead of launching. `program` is ignored for
    /// choosing what runs — the waiter is the only debuggee that stays up long
    /// enough to be attached to — but it still selects the path used to normalise.
    attach: bool = false,
    /// Substrings the *debuggee* must print after the server has exited. Only
    /// meaningful with `attach`, and it is the assertion that matters there: every
    /// other property of attach can be faked by a debugger that quietly kills what
    /// it attached to.
    expect_after: []const []const u8 = &.{},
    /// Give the case a `{DUMP}` path, deleted before and after. A full-memory dump
    /// is some fifteen megabytes, so leaving them behind is a slow leak.
    dump: bool = false,
    /// A second server, started once the first has exited, driven over the same
    /// `{DUMP}` file and appending to the same transcript.
    ///
    /// WHY A SECOND PROCESS AND NOT MORE REQUESTS: `debug_open_dump` refuses in a
    /// session that already launched something, so reading back a dump is two
    /// sessions — which is also what makes the assertion worth anything. A second
    /// server has no process and no handles, so nothing it reports can have come
    /// from a live program.
    second: []const []const u8 = &.{},
    /// The case pins codegen that only exists when the *build host* has
    /// AVX-512: the Debug testee targets the native CPU, so on a machine
    /// without it the compiler emits SSE and the pinned mnemonics are not
    /// there to find. Skipped (with a printed reason, never silently) rather
    /// than weakened — on a capable machine the case still pins everything.
    requires_avx512: bool = false,
};

/// A case against the DAP surface: the one an editor drives.
///
/// Same shape as `McpCase` — ordered substrings and a `forbid` list — but the
/// requests are wrapped in `Content-Length` framing on the way in. `{SOURCE}`
/// expands to the debuggee's source path, which is what a client sends in
/// `setBreakpoints`.
///
/// One case deliberately supplies its own framing (`raw = true`) so the header
/// parser can be driven with headers a client would never send.
const DapCase = struct {
    name: []const u8,
    program: enum { debug, release, threads, host, waiter },
    /// JSON request bodies, framed automatically unless `raw`.
    requests: []const []const u8,
    /// When set, the entries are written verbatim: they *are* the framing.
    raw: bool = false,
    expect: []const []const u8,
    forbid: []const []const u8 = &.{},
};

/// A case that attaches to a process the harness started itself.
///
/// Its own kind because the shape of the test is different: the debuggee is
/// running *before* the debugger exists, so the harness has to start it, wait for
/// it to announce its pid, drive a session against that pid, and then — the part
/// that matters — check what the debuggee prints **after** the session is over.
///
/// That last line is the real assertion. Every other property of attach can be
/// faked by a debugger that quietly kills what it attached to; only the debuggee
/// finishing on its own proves it did not.
const AttachCase = struct {
    name: []const u8,
    /// REPL commands, exactly as the CLI cases use them.
    script: []const u8,
    /// Substrings that must appear in the debug session's transcript, in order.
    expect: []const []const u8,
    forbid: []const []const u8 = &.{},
    /// Substrings the *debuggee* must print after the debugger has let go.
    expect_after: []const []const u8 = &.{},
};

const attach_cases = [_]AttachCase{
    .{
        .name = "attach: a running process is inspected and left alive",
        .script =
        \\modules
        \\break tick
        \\continue
        \\bt
        \\locals
        \\detach
        \\
        ,
        .expect = &.{
            "Attached to pid",
            // Not "loader entry": this program has been running for a while, and
            // saying otherwise would state the opposite of the truth.
            "attached and stopped at 0x",
            "the program was mid-run",
            // The module list is complete without enumerating anything: attaching
            // makes the kernel replay a load event per mapped image.
            "testee-waiter.exe (exe)",
            "ntdll.dll",
            "breakpoint set at 0x",
            "waiter.zig:23 in tick",
            // The breakpoint lands on a thread that existed before we attached.
            "breakpoint hit at 0x",
            "in tick",
            "waiter.zig:38 in main",
            "start.zig:485 in WinStartup",
            // A program caught mid-flight: the counter is whatever it had reached.
            "counter: u32 = ",
            "detached; pid",
            "keeps running",
        },
        // The two ways attach fails destructively.
        .forbid = &.{ "loader entry", "could not attach" },
        // Printed only if the process survived the whole session: the breakpoints
        // came out, the pending exception was reported handled, and nobody killed
        // it on the way out.
        .expect_after = &.{"waiter: finished on its own"},
    },
};

/// The post-mortem round trip: crash a program, write a dump, open the dump.
///
/// Two sessions, because that is the actual workflow — the second one has no
/// process, no handles and no way to run anything, and everything it reports has
/// to come out of the file the first one wrote. Splitting them also means the
/// second session cannot accidentally be answering from a live process, which is
/// the failure that would make this test worthless.
const DumpCase = struct {
    name: []const u8,
    /// Run against the crashing debuggee. `{DUMP}` becomes the dump's path.
    write_script: []const u8,
    /// Run against the dump that produced.
    read_script: []const u8,
    expect_write: []const []const u8 = &.{},
    expect_read: []const []const u8,
    forbid_read: []const []const u8 = &.{},
};

const dump_cases = [_]DumpCase{
    .{
        .name = "post-mortem: a crash is dumped, then read back from the file",
        .write_script =
        \\continue
        \\dump {DUMP}
        \\quit
        \\
        ,
        .read_script =
        \\modules
        \\threads
        \\bt
        \\regs
        \\step
        \\break main
        \\quit
        \\
        ,
        .expect_write = &.{
            // The program really did die of an access violation, not a panic.
            "crasher: about to write to nothing",
            "wrote a minidump to",
        },
        .expect_read = &.{
            "Post-mortem: nothing here can run",
            // Every module the process had, read out of the dump's own module
            // list — including the exe, whose .pdb is found from the path the
            // dump records.
            "testee-crasher.exe (exe)",
            "ntdll.dll",
            // The thread that crashed, and the stack that reaches the line the
            // program died on. Frames 0-3 are Zig's own segfault handler, which
            // runs before the process goes down.
            "thread ",
            "crasher.zig:24 in corrupt",
            "crasher.zig:34 in main",
            "start.zig:485 in WinStartup",
            // Registers come from the thread's saved CONTEXT record.
            "rip 0x",
            // And the two refusals, by name. A dump that accepted a breakpoint
            // would be reporting success for something that can never happen.
            "PostMortemDump",
            "PostMortemDump",
        },
        // Nothing may claim the process is alive or that it exited with a code:
        // neither is a fact this file contains.
        .forbid_read = &.{ "loader entry", "process exited with code" },
    },
};

const dap_cases = [_]DapCase{
    .{
        // The whole editor flow, in the order VS Code sends it. Everything an
        // editor shows comes out of these responses, so this pins the shapes as
        // well as the values.
        .name = "dap: the full editor flow, from initialize to terminated",
        .program = .debug,
        .requests = &.{
            \\{"seq":1,"type":"request","command":"initialize","arguments":{}}
            ,
            \\{"seq":2,"type":"request","command":"launch","arguments":{"program":"{PROGRAM}"}}
            ,
            \\{"seq":3,"type":"request","command":"setBreakpoints","arguments":{"source":{"path":"{SOURCE}"},"breakpoints":[{"line":101}]}}
            ,
            \\{"seq":4,"type":"request","command":"configurationDone"}
            ,
            \\{"seq":5,"type":"request","command":"threads"}
            ,
            \\{"seq":6,"type":"request","command":"stackTrace","arguments":{}}
            ,
            \\{"seq":7,"type":"request","command":"scopes","arguments":{"frameId":1}}
            ,
            \\{"seq":8,"type":"request","command":"variables","arguments":{"variablesReference":1}}
            ,
            \\{"seq":9,"type":"request","command":"evaluate","arguments":{"expression":"origin.y"}}
            ,
            // Editing in the variables pane, and in the watch pane. Both were
            // simply absent: the panes were read-only because the adapter
            // declared no support and answered neither request.
            \\{"seq":10,"type":"request","command":"setVariable","arguments":{"variablesReference":1,"name":"ratio","value":"2.5"}}
            ,
            \\{"seq":11,"type":"request","command":"setExpression","arguments":{"frameId":1,"expression":"origin.y","value":"11"}}
            ,
            // A value the type cannot hold comes back as a failure the editor
            // can show in the cell, not as a silent truncation.
            \\{"seq":12,"type":"request","command":"setExpression","arguments":{"frameId":1,"expression":"origin.y","value":"99999999999"}}
            ,
            // Opening a composite value. The pane was a flat list of finished
            // strings before this: every variable came back with
            // `variablesReference: 0`, so a struct could not be opened and
            // anything the renderer truncated was unreachable by any means.
            //
            // Reference 12 is `origin`, the seventh variable in the list above
            // and the first struct in it. Brittle by construction — the ids are
            // handed out in order — and that is the price of not adding a
            // marker to a case that is already the longest one here.
            \\{"seq":13,"type":"request","command":"variables","arguments":{"variablesReference":12}}
            ,
            \\{"seq":14,"type":"request","command":"modules"}
            ,
            \\{"seq":15,"type":"request","command":"continue"}
            ,
            \\{"seq":16,"type":"request","command":"disconnect"}
            ,
        },
        .expect = &.{
            "\"command\":\"initialize\"",
            "\"supportsConditionalBreakpoints\":true",
            "\"supportsSetVariable\":true",
            "\"event\":\"initialized\"",
            "\"breakpoints\":[{\"verified\":true,\"line\":101}]",
            // The editor learns where it stopped from this event, and the id has
            // to be the debuggee's real thread — it was a hard-coded 1.
            "\"event\":\"stopped\"",
            "\"reason\":\"breakpoint\"",
            "\"allThreadsStopped\":true",
            "inspectMe",
            // A real array of frames. This used to be `"stackFrames":""` — an
            // empty *string*, with success true, so the call stack pane went
            // blank as if the thread had no stack.
            "\"stackFrames\":[{",
            "\"name\":\"main\"",
            "\"line\":124",
            // Five, not three: Phase 6 stopped cutting the stack where our debug
            // info ends, so kernel32's and ntdll's unnamed frames are reported
            // too. An editor showing them is right — they are on the stack.
            "\"totalFrames\":6",
            "\"name\":\"Locals\"",
            // Values reach the variables pane rendered as Zig, which is the
            // point of the project.
            "\"value\":\".{ 20, 30 }\"",
            "\"type\":\"[]const i32\"",
            "origin.y: i32 = -7",
            // The value the debuggee reads back, which is what the pane
            // refreshes from. Echoing the input would report success for a
            // write that never landed.
            "\"value\":\"2.5\"",
            "\"value\":\"11\"",
            "cannot set origin.y: ValueOutOfRange",
            // The fields of `origin`, one level down, named the way they would
            // be written in Zig. `.y` is 11 because `setExpression` above set
            // it: the tree reads the debuggee, not a cached render.
            "\"name\":\".x\"",
            "\"name\":\".y\"",
            "\"value\":\"11\"",
            // The loaded images, which an editor could not see at all.
            "symbols loaded",
            "\"totalModules\"",
            "\"allThreadsContinued\":true",
            "\"event\":\"exited\"",
            "\"exitCode\":0",
            "\"event\":\"terminated\"",
        },
        // A bodyless response must carry `{}`, not `[]`: `.{}` in Zig is an empty
        // tuple and serialized as an array, which is not what the protocol says.
        .forbid = &.{ "\"body\":[]", "\"stackFrames\":\"\"", "\"threadId\":1," },
    },
    .{
        // The editor's stop button, which did not exist. Worse than not
        // existing: the adapter read one request at a time, so while it was
        // running the program it was not reading stdin at all — a `pause` could
        // not even be received until the program stopped on its own, which is
        // the one thing it was being sent to deal with.
        //
        // What makes this case discriminating is the debuggee. The waiter sleeps
        // in a loop for twelve seconds and hits nothing; an adapter that cannot
        // be interrupted reports `exited`, which the forbid list rejects.
        .name = "dap: a running program can be paused",
        .program = .waiter,
        .requests = &.{
            \\{"seq":1,"type":"request","command":"initialize","arguments":{}}
            ,
            // A breakpoint first, so the program is demonstrably alive and
            // stopped somewhere real before anything is paused. Without it the
            // case could not tell "paused a running program" from "never got
            // started".
            \\{"seq":2,"type":"request","command":"launch","arguments":{"program":"{PROGRAM}"}}
            ,
            \\{"seq":3,"type":"request","command":"setBreakpoints","arguments":{"source":{"path":"{SOURCE}"},"breakpoints":[{"line":24}]}}
            ,
            \\{"seq":4,"type":"request","command":"configurationDone"}
            ,
            \\{"seq":5,"type":"request","command":"stackTrace","arguments":{}}
            ,
            \\{"seq":6,"type":"request","command":"continue"}
            ,
            // Held back until the program has demonstrably started: the marker
            // waits for the pid the waiter prints, which the adapter only
            // forwards once the first resume has stopped somewhere. Without the
            // wait the runner writes everything at once, the flag is set before
            // anything has run, and the very first resume consumes it — correct
            // behaviour, but it tests nothing about pausing a *running* program.
            \\{"seq":7,"type":"request","command":"pause","arguments":{"threadId":1,"_after_pid":"{AFTER:waiter: pid }"}}
            ,
            // Answerable only because the program really is stopped: a report
            // with nothing behind it would fail here rather than in the event.
            \\{"seq":8,"type":"request","command":"stackTrace","arguments":{}}
            ,
            \\{"seq":9,"type":"request","command":"disconnect"}
            ,
        },
        .expect = &.{
            "\"event\":\"initialized\"",
            "\"reason\":\"breakpoint\"",
            "waiter.zig",
            // The protocol's own word for it. Reported as a step before, which
            // told the editor the program had arrived somewhere it was asked to.
            "\"reason\":\"pause\"",
            "\"command\":\"pause\"",
            "\"totalFrames\"",
        },
        .forbid = &.{
            "\"body\":[]",
            // Ran to completion, which is what an adapter that cannot be
            // interrupted does with this program.
            "\"event\":\"exited\"",
        },
    },
    .{
        // THE WORST BUG THIS RELEASE FIXES, because it did not fail — it lied.
        // `scopes` threw away the `frameId` the editor sends when you click a
        // frame, and `variables` answered from frame 0 regardless. VS Code showed
        // the innermost frame's locals under the name and line of the frame you
        // had selected, and there was nothing on screen to suggest otherwise.
        //
        // The whole case rests on the `forbid` list: asserting that main's
        // variables appear is not enough, because a `variables` that ignored the
        // reference would still be judged on whatever it answered with. What
        // makes it a real test is that `add`'s own locals must be **absent**.
        // The editor's disassembly view. Substring-matched rather than pinned line by
        // line, for the same reason the CLI case tests only the failure path: the
        // instruction text is the compiler's output, and asserting it here would break
        // on a codegen change. What is asserted is what the *adapter* owes the client —
        // the capability, the response shape, and the negative `instructionOffset` a
        // real client sends, which has no honest answer by subtracting bytes.
        .name = "dap: the disassembly view, including the context above the pc",
        .program = .debug,
        .requests = &.{
            \\{"seq":1,"type":"request","command":"initialize","arguments":{}}
            ,
            \\{"seq":2,"type":"request","command":"launch","arguments":{"program":"{PROGRAM}"}}
            ,
            \\{"seq":3,"type":"request","command":"setBreakpoints","arguments":{"source":{"path":"{SOURCE}"},"breakpoints":[{"line":8}]}}
            ,
            \\{"seq":4,"type":"request","command":"configurationDone"}
            ,
            // `levels: 1` so only the innermost frame comes back, which makes the
            // capture below unambiguous — `{AFTER:}` takes the *last* occurrence, and
            // with the whole stack that would be the outermost frame, in a system
            // library with no symbols at all.
            \\{"seq":5,"type":"request","command":"stackTrace","arguments":{"levels":1}}
            ,
            // Anchored on the frame's own address, with context *above* it — which is
            // what a client actually sends, and the case that cannot be answered by
            // subtracting bytes from the pc. Resolved by anchoring on the containing
            // function's start; see `Debugger.disassembleAround`.
            // The count is deliberately small. `add` has about a dozen instructions
            // after the pc, so a *forward-only* answer cannot reach another function's
            // prologue — which means `push rbp` below can only come from the context
            // above the pc. With a larger count the listing runs into the next function
            // and the assertion passes either way: that is exactly how the first version
            // of this case turned out to be blind, and mutating the anchoring is what
            // showed it.
            \\{"seq":6,"type":"request","command":"disassemble","arguments":{"memoryReference":"{AFTER:"instructionPointerReference":"}","instructionOffset":-20,"instructionCount":8}}
            ,
            // And an address that cannot be read at all, to pin the padding: the
            // protocol requires exactly `instructionCount` entries, and a client that
            // gets fewer re-requests the same range forever.
            \\{"seq":7,"type":"request","command":"disassemble","arguments":{"memoryReference":"0x0","instructionCount":3}}
            ,
            \\{"seq":8,"type":"request","command":"disconnect"}
            ,
        },
        .expect = &.{
            // The capability, without which no editor ever sends the request.
            "\"supportsDisassembleRequest\":true",
            "\"name\":\"add\"",
            // The reference the client anchors the view on. Advertising the capability
            // without this offers a view no editor can open.
            "\"instructionPointerReference\":\"0x",
            // Real instructions, with the source line an editor shows beside them. Only
            // the shape is pinned: the mnemonics are the compiler's output.
            "\"instructions\":[",
            "\"instructionBytes\":\"",
            // Context above the pc really came back: `add`'s prologue is the first
            // thing in the function, and it is only reachable by anchoring there.
            // Before `location` because that is the field order inside one entry —
            // these are matched in sequence, so the order is part of the assertion.
            "push rbp",
            // The symbol, on the function's first instruction and only there.
            "\"symbol\":\"add\"",
            // The source position an editor shows beside the machine code.
            "\"location\":{\"name\":\"main.zig\"",
            // Then the unreadable request, padded to three.
            "(unreadable)",
        },
        .forbid = &.{
            // The request must be answered, not reported as unknown. An adapter that
            // advertises the capability and then rejects the request is worse than one
            // that never advertised it.
            "unknown command",
        },
    },
    .{
        .name = "dap: selecting a frame changes which locals come back",
        .program = .debug,
        .requests = &.{
            \\{"seq":1,"type":"request","command":"initialize","arguments":{}}
            ,
            \\{"seq":2,"type":"request","command":"launch","arguments":{"program":"{PROGRAM}"}}
            ,
            \\{"seq":3,"type":"request","command":"setBreakpoints","arguments":{"source":{"path":"{SOURCE}"},"breakpoints":[{"line":8}]}}
            ,
            \\{"seq":4,"type":"request","command":"configurationDone"}
            ,
            \\{"seq":5,"type":"request","command":"stackTrace","arguments":{}}
            ,
            // frameId 2 is the second frame the stackTrace above handed out:
            // `main`, the caller.
            \\{"seq":6,"type":"request","command":"scopes","arguments":{"frameId":2}}
            ,
            \\{"seq":7,"type":"request","command":"variables","arguments":{"variablesReference":2}}
            ,
            \\{"seq":8,"type":"request","command":"evaluate","arguments":{"expression":"count","frameId":2}}
            ,
            // And the same expression against the frame that cannot see it.
            \\{"seq":9,"type":"request","command":"evaluate","arguments":{"expression":"result","frameId":1}}
            ,
            \\{"seq":10,"type":"request","command":"disconnect"}
            ,
        },
        .expect = &.{
            "\"name\":\"add\"",
            "\"name\":\"main\"",
            "\"line\":161",
            // The scope's reference is the frame id, so the request that follows
            // carries the frame it was opened for.
            "\"variablesReference\":2",
            // main's variables, read against main's frame pointer. `3` is what
            // the debuggee itself prints, so a number read from the wrong frame
            // would not pass by looking plausible.
            "\"name\":\"count\"",
            "\"value\":\"3\"",
            "count: u64 = 3",
            // add's local, still reachable from add's own frame: the routing has
            // to move with the id rather than replace one fixed answer with
            // another.
            "result: i32 = 0",
        },
        .forbid = &.{
            "\"body\":[]",
            // add's parameters and local must not appear in main's scope. This
            // is the assertion; everything above it would pass a broken adapter.
            "\"name\":\"result\"",
            "\"name\":\"a\"",
            "\"name\":\"b\"",
        },
    },
    .{
        // FOUND BY FUZZING: each of these headers killed the adapter, so the
        // editor saw the session die with a stack trace on stderr and no
        // response. The last frame is well formed — the adapter has to still be
        // there to answer it.
        .name = "dap: malformed frames are skipped and the adapter survives",
        .program = .debug,
        .raw = true,
        .requests = &.{
            // A terabyte, asked for on trust.
            "Content-Length: 999999999999\r\n\r\n{}\r\n",
            "Content-Length: -5\r\n\r\n{}\r\n",
            "Content-Length: abc\r\n\r\n{}\r\n",
            "Nonsense: 1\r\n\r\n{}\r\n",
            // Framed by the runner, since this one has to be well formed.
            \\{"seq":9,"type":"request","command":"initialize","arguments":{}}
            ,
        },
        .expect = &.{
            "\"request_seq\":9",
            "\"command\":\"initialize\"",
            "\"supportsDataBreakpoints\":true",
        },
    },
    .{
        // The three fields VS Code has had UI for since forever, and which this
        // adapter ignored until Phase 4.2 — a conditional breakpoint stopped
        // unconditionally.
        .name = "dap: conditions, hit conditions and log messages are honoured",
        .program = .debug,
        .requests = &.{
            \\{"seq":1,"type":"request","command":"initialize","arguments":{}}
            ,
            \\{"seq":2,"type":"request","command":"launch","arguments":{"program":"{PROGRAM}"}}
            ,
            \\{"seq":3,"type":"request","command":"setBreakpoints","arguments":{"source":{"path":"{SOURCE}"},"breakpoints":[{"line":161,"condition":"i == 3"}]}}
            ,
            \\{"seq":4,"type":"request","command":"configurationDone"}
            ,
            \\{"seq":5,"type":"request","command":"evaluate","arguments":{"expression":"i"}}
            ,
            // Replace the set: a logpoint instead, which must print and never
            // stop, so the program runs to the end.
            \\{"seq":6,"type":"request","command":"setBreakpoints","arguments":{"source":{"path":"{SOURCE}"},"breakpoints":[{"line":161,"logMessage":"tick i={i}"}]}}
            ,
            \\{"seq":7,"type":"request","command":"continue"}
            ,
        },
        .expect = &.{
            "\"reason\":\"breakpoint\"",
            // Stopped on the iteration the condition names, not the first one.
            "i: i32 = 3",
            // Logpoint output goes to the console category, not stdout: it is the
            // debugger talking, not the program.
            "\"category\":\"console\"",
            "tick i=4",
            "\"event\":\"exited\"",
        },
    },
    .{
        .name = "dap: data breakpoints are offered only where they can work",
        .program = .debug,
        .requests = &.{
            \\{"seq":1,"type":"request","command":"initialize","arguments":{}}
            ,
            \\{"seq":2,"type":"request","command":"launch","arguments":{"program":"{PROGRAM}"}}
            ,
            \\{"seq":3,"type":"request","command":"setBreakpoints","arguments":{"source":{"path":"{SOURCE}"},"breakpoints":[{"line":101}]}}
            ,
            \\{"seq":4,"type":"request","command":"configurationDone"}
            ,
            \\{"seq":5,"type":"request","command":"dataBreakpointInfo","arguments":{"name":"origin"}}
            ,
            // A 16-byte slice: the hardware covers eight aligned bytes, so the
            // client is told no rather than being offered a menu item that would
            // then fail.
            \\{"seq":6,"type":"request","command":"dataBreakpointInfo","arguments":{"name":"message"}}
            ,
            \\{"seq":7,"type":"request","command":"dataBreakpointInfo","arguments":{"name":"nope"}}
            ,
            \\{"seq":8,"type":"request","command":"setDataBreakpoints","arguments":{"breakpoints":[{"dataId":"origin.x","accessType":"write"}]}}
            ,
            \\{"seq":9,"type":"request","command":"continue"}
            ,
        },
        .expect = &.{
            "\"dataId\":\"origin\"",
            "\"accessTypes\":[\"write\",\"readWrite\"]",
            "hardware watchpoints cover at most 8 bytes",
            "cannot watch nope",
            "\"verified\":true",
            // The watchpoint fires, and the editor is told which kind of stop it
            // was and what was being watched.
            "\"reason\":\"data breakpoint\"",
            "\"description\":\"origin.x\"",
        },
    },
    .{
        // A client that gets no response to a request waits for it forever, so
        // every one of these has to be answered even though none of them can do
        // anything useful yet.
        .name = "dap: requests before launch are answered rather than dropped",
        .program = .debug,
        .requests = &.{
            \\{"seq":1,"type":"request","command":"initialize","arguments":{}}
            ,
            \\{"seq":2,"type":"request","command":"threads"}
            ,
            \\{"seq":3,"type":"request","command":"stackTrace","arguments":{}}
            ,
            \\{"seq":4,"type":"request","command":"variables","arguments":{"variablesReference":1000}}
            ,
            \\{"seq":5,"type":"request","command":"evaluate","arguments":{"expression":"origin"}}
            ,
            \\{"seq":6,"type":"request","command":"dataBreakpointInfo","arguments":{"name":"origin"}}
            ,
            \\{"seq":7,"type":"request","command":"nonsense"}
            ,
            \\{"seq":8,"type":"request","command":"disconnect"}
            ,
        },
        .expect = &.{
            "\"request_seq\":2",
            // A placeholder thread, so the editor has something to attach the
            // session to before the program starts.
            "\"name\":\"main\"",
            "\"request_seq\":3",
            "\"request_seq\":4",
            "\"request_seq\":5",
            "\"request_seq\":6",
            "not running",
            "\"request_seq\":7",
            "unsupported request",
            "\"request_seq\":8",
        },
        .forbid = &.{"\"stackFrames\":\"\""},
    },
};

const mcp_cases = [_]McpCase{
    .{
        // FOUND DRIVING THE REAL SERVER, not reading it: a session whose process
        // had exited answered AlreadyLaunched to the next launch, forever. The CLI
        // never sees this (its REPL ends with the debuggee), but an agent holds one
        // server for a whole conversation — "debug two programs" required
        // restarting the server, which is the one thing an agent cannot do.
        .name = "mcp: a finished session releases the server for the next launch",
        .program = .debug,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            // The second launch, after the first program exited on its own. The
            // breakpoint afterwards proves the new session is whole, not merely
            // accepted: it binds symbols and stops the new process.
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"add"}}}
            ,
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"debug_evaluate","arguments":{"expression":"a + b"}}}
            ,
        },
        .expect = &.{
            "Process exited with code 0",
            "Debug symbols loaded",
            "Breakpoint set at",
            "function: add",
            "a + b = 10",
        },
        // A live session must still refuse — that is the other half of the rule,
        // and it is covered by the dump case's AlreadyLaunched. What may never
        // appear here is the old dead end.
        .forbid = &.{"debug_launch failed: AlreadyLaunched"},
    },
    .{
        // WHY THIS EXISTS: `debug_attach`, `debug_detach`, `debug_open_dump`,
        // `debug_write_dump` and `debug_output` had no case at all — they were
        // driven only through the REPL, and the machine-facing surface is exactly
        // where the brute-force session found eleven of its thirteen defects.
        //
        // The strong assertion is `expect_after`: a debugger that quietly kills
        // what it attached to satisfies every other line here.
        .name = "mcp: attach inspects a running program and leaves it alive",
        .program = .waiter,
        .attach = true,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_attach","arguments":{"pid":{PID}}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"tick"}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_backtrace","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_locals","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"debug_detach","arguments":{}}}
            ,
            // After the detach, inspection has to fail. The tool's own
            // description promises "nothing can be inspected after this", and
            // the handles outlive the session — which is precisely how the
            // answers-from-a-corpse defects happened the first time.
            \\{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"debug_backtrace","arguments":{}}}
            ,
        },
        .expect = &.{
            "Attached to pid {PID}",
            "The program keeps running when you detach.",
            "Breakpoint set at",
            // A breakpoint that hits on a thread that existed before we attached.
            "function: tick",
            // And a stack under it, out of a program nobody launched.
            "tick at waiter.zig:23",
            "main at waiter.zig:38",
            // Caught mid-flight: the counter is whatever it had reached, so only
            // the name and type can be pinned.
            "counter: u32 = ",
            "Detached. The program is still running",
            // Named, not just "failed": `Detached` is the state, and it is a
            // different answer from `ProcessExited` — the program is alive and it
            // is *this session* that has no business inspecting it.
            "debug_backtrace failed: Detached",
        },
        .forbid = &.{
            // The launch wording. An attach that reported it would be stating the
            // opposite of the truth: this program has been running for a while.
            "Stopped before the program ran",
            "could not attach",
        },
        .expect_after = &.{"waiter: finished on its own"},
    },
    .{
        // The post-mortem round trip driven by the agent surface: crash, write the
        // file, and read it back. `debug_output` is here rather than in a case of
        // its own because this is where there is real output to take — the crashing
        // program prints before it dies.
        .name = "mcp: a dump is written from a crash and read back",
        .program = .crasher,
        .dump = true,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            // MEASURED, NOT ASSUMED: every stop description already drains the
            // program's output, so by here there is nothing left to take. That is
            // the assertion — an agent that saw the same line from both the stop
            // and this tool would count the program's output twice.
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_output","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_write_dump","arguments":{"path":"{DUMP}"}}}
            ,
            // And the refusal an agent will walk into: opening a dump in a session
            // that already has a program is refused by name. Pinned because the
            // tool's own description does not say so, and because a server that
            // accepted it would have a live process and a dump at once.
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_open_dump","arguments":{"path":"{DUMP}"}}}
            ,
        },
        // A second server: no process, no handles, nothing to answer from except
        // the file the first one wrote.
        .second = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_open_dump","arguments":{"path":"{DUMP}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_backtrace","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_registers","arguments":{}}}
            ,
            // Nothing in a dump can run, and both refusals are by name.
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_step","arguments":{"mode":"over"}}}
            ,
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"main"}}}
            ,
            // A dump session is replaceable, unlike a live one: nothing in it can
            // run, so opening the next crash discards only a file handle. Without
            // this, an agent triaging a series of dumps was stuck on the first —
            // a dump has no exit, and detach on it is refused by name.
            \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"debug_open_dump","arguments":{"path":"{DUMP}"}}}
            ,
        },
        .expect = &.{
            "Debug symbols loaded",
            // The program's own output, reported by the stop that collected it.
            "crasher: about to write to nothing",
            // Drained by that stop, so the dedicated tool has nothing to add.
            "(no new output)",
            "Wrote a minidump to",
            "debug_open_dump failed: AlreadyLaunched",
            // Second session, from the file alone.
            "Post-mortem: inspection works, nothing can run.",
            "corrupt at crasher.zig:24",
            "main at crasher.zig:34",
            "rip 0x",
            "debug_step failed: PostMortemDump",
            "debug_set_breakpoint failed: PostMortemDump",
            // The re-open: a second post-mortem session in the same server, which
            // is what triaging more than one crash looks like.
            "Post-mortem: inspection works, nothing can run.",
        },
        // The dump records a process that died of an exception; nothing in either
        // session may call that an exit.
        .forbid = &.{"Process exited with code"},
    },
    .{
        // Every one of these used to answer. `backtrace` walked a stack,
        // `registers` produced a register set, and `set_watchpoint` reported
        // success for a watchpoint that could never fire — all from a process
        // that had exited. The handles outlive the process, so the results
        // looked exactly like live ones.
        .name = "mcp: nothing is answered from a process that has exited",
        .program = .debug,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_backtrace","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_registers","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_threads","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"debug_set_watchpoint","arguments":{"location":"0x1000"}}}
            ,
            \\{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"debug_locals","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"debug_evaluate","arguments":{"expression":"origin"}}}
            ,
        },
        .expect = &.{
            "Process exited with code 0",
            "debug_backtrace failed: ProcessExited",
            "debug_registers failed: ProcessExited",
            "debug_threads failed: ProcessExited",
            "debug_set_watchpoint failed: ProcessExited",
            "debug_locals failed: ProcessExited",
            "debug_evaluate failed: ProcessExited",
        },
        // A register dump or a frame listing after the exit means we are reading
        // a corpse again. And `UnknownIdentifier` is the answer the evaluator
        // used to give for a local of a dead process: the resolver failed
        // silently, fell through to globals and then to function names, and
        // reported "there is no such variable" when the truth was "there is no
        // such process".
        .forbid = &.{ "rip 0x", "#0 0x", "Watchpoint 1", "UnknownIdentifier" },
    },
    .{
        .name = "mcp: a bad request is answered, not fatal",
        .program = .debug,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            // A negative length: JSON has no unsigned type, and `@intCast` of
            // this panicked and took the session with it.
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_read_memory","arguments":{"address":"0x1000","length":-5}}}
            ,
            // A hex address: the tool's description promises these work, and
            // they resolved as function names — so this failed with
            // FunctionNotFound instead of reaching memory at all.
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"0x1"}}}
            ,
            // Longer than the read buffer: used to end the server without a word.
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_evaluate","arguments":{"expression":"{HUGE}"}}}
            ,
            // Still alive and still correct after all of that.
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"add"}}}
            ,
        },
        .expect = &.{
            "Debug symbols loaded",
            "debug_read_memory failed: InvalidLength",
            "debug_set_breakpoint failed: ReadMemoryFailed",
            "\"id\":5",
            "Breakpoint set at",
        },
        // The panic message from the old `@intCast`, and the FunctionNotFound
        // that meant the address path was never taken.
        .forbid = &.{ "integer does not fit", "FunctionNotFound" },
    },
    .{
        // The values an agent actually reads. A wrong number here is the
        // expensive failure, so this pins the rendering rather than just the
        // absence of a crash.
        .name = "mcp: inspection answers with the real values",
        .program = .debug,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"main.zig:101"}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_locals","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_backtrace","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"debug_evaluate","arguments":{"expression":"origin.y"}}}
            ,
            \\{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"debug_evaluate","arguments":{"expression":"slice[2]"}}}
            ,
            \\{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"debug_registers","arguments":{}}}
            ,
        },
        .expect = &.{
            "Debug symbols loaded",
            "Stopped at breakpoint.",
            "function: inspectMe",
            "location: main.zig:101",
            // Zig-shaped rendering, which is the point of the whole project:
            // a slice shows its contents and a struct its fields. In
            // declaration order, since the match is ordered — `shape` is
            // declared before `slice`.
            //
            // A pointer to a tagged union, followed through and showing only the
            // active variant.
            "-> .{ .circle = 2.5 }",
            "slice: []const i32 = .{ 20, 30 }",
            "origin: main.Point = .{ .x = 3, .y = -7 }",
            "ratio: f64 = 0.375",
            "flag: bool = true",
            "inspectMe at main.zig:101",
            "main at main.zig:124",
            "WinStartup at start.zig:485",
            "origin.y: i32 = -7",
            // `slice` is numbers[1..3] with len 2, so element 2 exists in memory
            // and is still out of bounds.
            "debug_evaluate failed: IndexOutOfBounds",
            "rip 0x",
        },
        // A degraded rendering is a silent loss of the thing this debugger is
        // for, so neither placeholder may appear anywhere in a clean session.
        .forbid = &.{ "<unavailable>", "<unknown type", "<unreadable>" },
    },
    .{
        // The machine surface half of the frame selection. `frame_index` is new,
        // and an agent asking about a caller is the case that matters most: the
        // frame worth looking at after a crash is rarely the innermost one.
        .name = "mcp: locals and expressions answer about the frame asked for",
        .program = .debug,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"add"}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_locals","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_locals","arguments":{"frame_index":1}}}
            ,
            \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"debug_evaluate","arguments":{"expression":"count","frame_index":1}}}
            ,
            \\{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"debug_evaluate","arguments":{"expression":"a","frame_index":1}}}
            ,
            \\{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"debug_locals","arguments":{"frame_index":99}}}
            ,
        },
        .expect = &.{
            "function: add",
            // Frame 0, unchanged: the default still answers about the innermost.
            "a: i32 = 0",
            "result: i32 = 0",
            // Frame 1, labelled and answering with main's variables read against
            // main's frame pointer. `3` is the value the debuggee prints as
            // `x 3`, so a plausible-looking wrong number would not pass.
            "(frame #1)",
            "count: u64 = 3",
            "count: u64 = 3",
            // add's parameter is out of scope one frame up. Without this the
            // case would still pass if `frame_index` were quietly ignored for
            // everything except the label.
            "debug_evaluate failed: UnknownIdentifier",
            // A frame that does not exist is named as such, not served from the
            // deepest one there is.
            "NoSuchFrame",
        },
        .forbid = &.{ "<unavailable>", "<unreadable>" },
    },
    .{
        // Pendiente 3: an inlined body's locals live in the caller's frame, so
        // `localsOf` handed back both sets mixed together and whichever frame you
        // asked about got all of them. The debugger used to print a warning
        // saying so — an honest workaround for not knowing the answer.
        //
        // `main` inlined `inspectMe` here, so the frame reported as `inspectMe`
        // must show `inspectMe`'s variables and **not** `main`'s. `list` is
        // main's and nothing else's, which is why the forbid list is the
        // assertion: without the scope filter it comes back under the inlinee's
        // name.
        .name = "mcp: an inlined frame shows its own locals, not the caller's",
        .program = .release,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"inspectMe"}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_backtrace","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_locals","arguments":{}}}
            ,
        },
        .expect = &.{
            "inspectMe",
            "[inlined]",
            // inspectMe's own parameter. Optimized away into a register, which
            // the debugger says rather than reading register-value-as-address.
            "count: u64 =",
        },
        // main's local, and the whole point: it must not be attributed to the
        // function main inlined.
        .forbid = &.{"list:"},
    },
    .{
        // THE LIMITATION THIS CLOSES, and it was the worst one left: a debuggee
        // that does not stop by itself took the whole session with it. The wait
        // was infinite and the adapter was inside it, so there was no ^C to
        // press and no request that could be read. The agent got no answer, ever
        // — not an error, not a timeout, nothing.
        //
        // The waiter sleeps in a loop for twelve seconds. A second and a half is
        // comfortably inside that, so this case can only pass if the debugger
        // broke in on purpose.
        .name = "mcp: a program that never stops is broken into, not waited on forever",
        .program = .waiter,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_continue","arguments":{"timeout_ms":1500}}}
            ,
            // The proof that it is a real stop and not a giving-up: the program
            // can still be asked where it is, and the answer is its own code.
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_backtrace","arguments":{}}}
            ,
            // And that the session survives it: a second resume, with its own
            // deadline, behaves the same rather than inheriting anything.
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_continue","arguments":{"timeout_ms":1000}}}
            ,
        },
        .expect = &.{
            "waiter: pid",
            "Still running: broke in after the timeout.",
            // Stopped inside the sleep, called from the program's own main. The
            // frame is what distinguishes "we broke in" from "we gave up and
            // said something": a report with no reachable state behind it would
            // be the same kind of confident nothing the project keeps refusing.
            "main at waiter.zig",
            "Still running: broke in after the timeout.",
        },
        // It must not claim to have arrived anywhere. Those are the words for a
        // program that stopped on its own, and this one did not.
        .forbid = &.{ "Stopped at breakpoint", "Process exited" },
    },
    .{
        // The machine surfaces get the same three writes, and the same refusal.
        // Worth its own case rather than trusting the CLI's: the brute-force
        // session found eleven defects on these surfaces and none on that one,
        // and a write is the first thing here that can corrupt the debuggee.
        .name = "mcp: variables, registers and raw memory can be written",
        .program = .debug,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"main.zig:101"}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_set_variable","arguments":{"target":"origin.y","value":"42"}}}
            ,
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_evaluate","arguments":{"expression":"origin.y"}}}
            ,
            \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"debug_set_variable","arguments":{"target":"origin.y","value":"99999999999"}}}
            ,
            \\{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"debug_set_variable","arguments":{"target":"message","value":"3"}}}
            ,
            \\{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"debug_set_register","arguments":{"register":"rax","value":"0x1234"}}}
            ,
            \\{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"debug_registers","arguments":{}}}
            ,
            // Raw bytes, at the address of a variable the case can then read
            // back through the type system: 0x0100 little-endian into the two
            // low bytes of an i32 that currently holds 42.
            \\{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"debug_write_memory","arguments":{"address":"0x{AFTER:at address 0x}","bytes":"01 00 00 00"}}}
            ,
            \\{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"debug_evaluate","arguments":{"expression":"origin.y"}}}
            ,
            // An odd number of hex digits is ambiguous about which nibble is
            // meant, so it is refused rather than padded.
            \\{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"debug_write_memory","arguments":{"address":"0x1000","bytes":"abc"}}}
            ,
        },
        .expect = &.{
            "origin.y = 42  (4 bytes at address 0x",
            "origin.y: i32 = 42",
            "debug_set_variable failed: ValueOutOfRange",
            "debug_set_variable failed: CannotAssignToThisType",
            "rax = 0x1234",
            "rax 0x0000000000001234",
            "wrote 4 bytes at 0x",
            // The raw write, read back through the type. This is the assertion
            // that the bytes went where they were said to go.
            "origin.y: i32 = 1",
            "debug_write_memory failed: OddHexDigits",
        },
    },
    .{
        // Every `S_DEFRANGE_*` record may be followed by a list of
        // `LocalVariableAddrGap` entries: sub-ranges where the location is NOT
        // valid, because the compiler moved the value elsewhere or has not
        // filled the slot yet. They were read as padding and dropped, so the
        // debugger reported the variable as live inside its own holes and
        // rendered it from storage the debug info says not to read.
        //
        // `args` in the test program has exactly one such gap, and it starts at
        // the address of `main.zig:123`. The old behaviour printed
        // `.{ "testee.exe" }` there — right by luck, because the slot happened
        // to still hold it, which is precisely the kind of correct-by-accident
        // answer that stops being correct without warning.
        .name = "mcp: a local is not read from a range the compiler excluded",
        .program = .debug,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"main.zig:123"}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_locals","arguments":{}}}
            ,
        },
        .expect = &.{
            "location: main.zig:123",
            // Reported, not dropped. A variable that is right there in the
            // source and simply missing from the list leaves the user guessing
            // whether the debugger lost it or the optimizer removed it.
            "args: []const [:0]const u8 = <not available at this instruction>",
        },
        // The value the old code read out of the excluded range. This is the
        // assertion: the `expect` above would also pass if the variable were
        // listed twice.
        .forbid = &.{"testee.exe\""},
    },
    .{
        .name = "mcp: each stepping mode reports where it landed",
        .program = .debug,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"main.zig:101"}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_step","arguments":{"mode":"over"}}}
            ,
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_step","arguments":{"mode":"into"}}}
            ,
            \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"debug_step","arguments":{"mode":"out"}}}
            ,
            // An unknown mode falls back to `over` rather than failing, which is
            // deliberate: the tool description lists the modes, and a typo should
            // still make progress. What is NOT optional is saying so — see the
            // expectation below. With `until` among the modes, a silent fallback
            // means a caller asked to leave a loop, got one plain step, and read
            // success.
            \\{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"debug_step","arguments":{"mode":"sideways"}}}
            ,
        },
        .expect = &.{
            "location: main.zig:101",
            "Stepped.",
            "location: main.zig:105",
            "Stepped.",
            "location: main.zig:104",
            // Out of `inspectMe` and back into its caller.
            "function: main",
            "location: main.zig:124",
            // The unknown mode: it stepped, and it said what it did instead. Both
            // halves matter — the step is why a typo is not fatal, the sentence is
            // why it is not a lie.
            "'sideways' is not a step mode I know; stepped over instead",
            "location: main.zig:131",
        },
    },
    .{
        // The Phase 4.2 features had no coverage on this surface at all.
        .name = "mcp: a conditional breakpoint stops on the hit that matches",
        .program = .debug,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"main.zig:161","condition":"i == 3"}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_evaluate","arguments":{"expression":"i"}}}
            ,
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_clear_breakpoint","arguments":{"location":"main.zig:161"}}}
            ,
            // On `add`, with its next hit skipped: `a` is the loop counter passed
            // in, so it names the hit we stopped on. Only one can be skipped —
            // we are already at `i == 3` and the loop ends at 4, so asking for
            // two would run the program to completion instead.
            \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"add","ignore_count":1}}}
            ,
            \\{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"debug_evaluate","arguments":{"expression":"a"}}}
            ,
        },
        .expect = &.{
            "stopping only if i == 3",
            // The three earlier iterations ran through: the condition was seen
            // and rejected, not ignored.
            "iteration 2: add = 12",
            "i: i32 = 3",
            "Breakpoint at main.zig:161 removed.",
            "skipping 1 hit(s)",
            "a: i32 = 4",
        },
    },
    .{
        .name = "mcp: a logpoint prints and never stops",
        .program = .debug,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"main.zig:161","log_message":"tick i={i} double={i * 2}"}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
        },
        .expect = &.{
            "instead of stopping",
            // Labelled as the debugger's own words, not the program's: an agent
            // that reads a logpoint as program output concludes things about code
            // that printed nothing.
            "Debugger log:",
            "tick i=0 double=0",
            "tick i=4 double=8",
            "Process exited with code 0",
        },
        .forbid = &.{"Stopped at breakpoint"},
    },
    .{
        .name = "mcp: four watchpoint slots, and the fifth is refused",
        .program = .debug,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"main.zig:101"}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_set_watchpoint","arguments":{"location":"origin.x"}}}
            ,
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_set_watchpoint","arguments":{"location":"origin.y","mode":"read_write"}}}
            ,
            \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"debug_set_watchpoint","arguments":{"location":"ratio"}}}
            ,
            \\{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"debug_set_watchpoint","arguments":{"location":"flag"}}}
            ,
            \\{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"debug_set_watchpoint","arguments":{"location":"count"}}}
            ,
            \\{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"debug_set_watchpoint","arguments":{"location":"message"}}}
            ,
            \\{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"debug_clear_watchpoint","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"debug_clear_watchpoint","arguments":{"number":2}}}
            ,
            \\{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"debug_set_watchpoint","arguments":{"location":"count"}}}
            ,
        },
        .expect = &.{
            // The size comes from each variable's type, which is the whole point
            // of watching by name: 4 bytes for an i32, 8 for an f64, 1 for a bool.
            "Watchpoint 1 on origin.x at 0x",
            "(4 bytes, write)",
            "Watchpoint 2 on origin.y at 0x",
            "(4 bytes, read/write)",
            "Watchpoint 3 on ratio at 0x",
            "(8 bytes, write)",
            "Watchpoint 4 on flag at 0x",
            "(1 byte, write)",
            // Four physical registers and no software fallback.
            "debug_set_watchpoint failed: NoFreeWatchpointSlot",
            // A 16-byte slice cannot be covered by 8 aligned bytes, and half of
            // it is not an answer.
            "debug_set_watchpoint failed: WatchTooLarge",
            "Watchpoint 2 removed.",
            // The freed slot is reused rather than leaked.
            "Watchpoint 2 on count at 0x",
        },
    },
    .{
        .name = "mcp: the thread list names both threads and marks the selected one",
        .program = .threads,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"threads.zig:41"}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_threads","arguments":{}}}
            ,
            // An id no thread has: refused, rather than silently reporting on
            // whatever thread was selected before.
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_threads","arguments":{"select":1}}}
            ,
            \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"debug_locals","arguments":{"thread_id":1}}}
            ,
        },
        .expect = &.{
            "function: observe",
            // Creation order, so `main` is #1 and the worker #2 whatever ids the
            // OS handed out. The `*` is on the thread that stopped.
            "* #1 thread ",
            "observe at threads.zig:41",
            "#2 thread ",
            "worker at threads.zig:28",
            "debug_threads failed: NoSuchThread",
            "debug_locals failed: UnknownThread",
        },
    },
    .{
        // The defect this exists for had no test until the harness could chain:
        // `finish` and `next` reach their destination by planting a breakpoint at
        // the return address, and a *user* breakpoint at that same address with a
        // false condition used to veto it. Execution went straight past the place
        // we were going to — `finish` ran on to some later stop, `next`
        // single-stepped until its budget ran out.
        //
        // Reaching that state needs a breakpoint at exactly a return address, and
        // a line cannot express one: `addressForLine` gives the first address of
        // the line, while the return address sits mid-line. Only the debuggee
        // itself knows the number, so the case reads it out of the backtrace.
        .name = "mcp: a false condition cannot veto the debugger's own step out",
        .program = .debug,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"add"}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            // Frame #1 is `main`, and its address is where `add` returns to.
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_backtrace","arguments":{}}}
            ,
            // A user breakpoint on that exact address, with a condition that can
            // never hold. It must govern this breakpoint and nothing else.
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"0x{AFTER:#1 0x}","condition":"1 == 2"}}}
            ,
            \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"debug_step","arguments":{"mode":"out"}}}
            ,
        },
        .expect = &.{
            "function: add",
            "stopping only if 1 == 2",
            // Arrival is reported as a step, because the breakpoint it stopped on
            // is the debugger's own — and at the address the backtrace named, not
            // at whatever later stop a vetoed step ran on to.
            "Stepped.",
            "address: 0x{AFTER:#1 0x}",
            "function: main",
        },
        // If the veto held, `step out` ran the program to its end instead of
        // arriving anywhere. The other failure — the user's breakpoint credited
        // with our arrival — is caught by the ordering above: `Stepped.` has to
        // come after the condition was set, and a `Stopped at breakpoint.` there
        // leaves nothing for it to match.
        .forbid = &.{"Process exited"},
    },
    .{
        // `debug_read_memory` had no happy path for the same reason: every
        // address the case could name was one it made up, and those all land
        // outside the mapping. This reads a real one out of the register dump.
        .name = "mcp: memory is dumped from an address the session reported",
        .program = .debug,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"main.zig:101"}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_registers","arguments":{}}}
            ,
            // The code at rip: mapped, readable, and it belongs to the debuggee.
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_read_memory","arguments":{"address":"0x{AFTER:rip 0x}","length":16}}}
            ,
            // A length of zero is a request for nothing, not a failure and not a
            // default-sized dump.
            \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"debug_read_memory","arguments":{"address":"0x{AFTER:rip 0x}","length":0}}}
            ,
        },
        .expect = &.{
            "rip 0x",
            // The dump is labelled with the address it was asked for, so an agent
            // can tell what it is looking at.
            "0x{AFTER:rip 0x} ",
            "\"id\":6",
        },
        // Reading a live process must not fall back to an error, and the zero
        // length must not silently become 64 bytes.
        .forbid = &.{"debug_read_memory failed"},
    },
    .{
        // `select` by a real id was untestable before chaining: the ids come from
        // the OS, so a case could only pass one it invented — and the only
        // coverage was the refusal. This selects the worker by the id the thread
        // list just printed, and then reads that thread's locals.
        .name = "mcp: a thread is selected by the id the list reported",
        .program = .threads,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"threads.zig:41"}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_threads","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_threads","arguments":{"select":{AFTER:#2 thread }}}}
            ,
            // The selection has to move what the other tools report on, or it is
            // decoration: this backtrace must be the worker's, not main's.
            \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"debug_backtrace","arguments":{}}}
            ,
        },
        .expect = &.{
            "* #1 thread ",
            "#2 thread ",
            "worker at threads.zig:28",
            // The mark moved to the worker, and main is no longer selected.
            "* #2 thread {AFTER:#2 thread }",
            "#0 0x",
            "worker at threads.zig:28",
        },
        .forbid = &.{ "debug_threads failed", "debug_backtrace failed" },
    },
    .{
        // The machine-facing half of Phase 6. An agent's first question when a
        // frame has no function name is "what image is this?", and before
        // `debug_modules` there was no way to ask.
        .name = "mcp: the module list grows when a DLL loads, and frames name their image",
        .program = .host,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            // Before the LoadLibrary: the plugin is not in the list, and its
            // function cannot be found. Both are the truth at this point.
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_modules","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"plugin_measure"}}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"host.zig:63"}}}
            ,
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"debug_modules","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"plugin_measure"}}}
            ,
            \\{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"debug_backtrace","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"debug_evaluate","arguments":{"expression":"reading"}}}
            ,
        },
        .expect = &.{
            "Debug symbols loaded",
            // The exe is there from the start; the DLL is not.
            "testee-host.exe (the executable)",
            "debug_set_breakpoint failed: FunctionNotFound",
            "Breakpoint set at",
            "Stopped at breakpoint.",
            "location: host.zig:63",
            // Now it is loaded — and listed as not examined yet, because nothing
            // has asked about an address inside it. "Not looked at" and "looked at
            // and absent" are different facts, and the list says which.
            "testee-plugin.dll",
            "symbols not examined yet",
            // The same name that failed before now resolves, in the second image.
            "Breakpoint set at",
            "plugin.zig:23",
            "function: plugin_measure",
            // The image is named on the frames that are not in the exe, and only
            // on those: the boundary is visible without guessing from addresses.
            "#0 0x",
            "plugin_measure at plugin.zig:23 [testee-plugin.dll]",
            "#1 0x",
            "callPlugin at host.zig:91",
            "#2 0x",
            "main at host.zig:63",
            // A struct declared in the DLL, named and rendered from the DLL's own
            // type stream. The exe's TPI has no such type, and the same index in
            // it would name something unrelated — with no complaint. Zeroes
            // because the assignment on the next line has not run.
            "reading: plugin.Reading = .{ .raw = 0, .scaled = 0 }",
        },
        // The frames in the exe must NOT carry a module suffix, or every line in
        // every backtrace grows noise. And nothing here may be attributed to the
        // wrong image: `callPlugin` is in the exe.
        .forbid = &.{
            "callPlugin at host.zig:91 [testee-plugin.dll]",
            "main at host.zig:63 [testee-host.exe]",
        },
    },
    .{
        // W1 on the surface an agent drives. The two assertions that carry this
        // case are both about the debugger *not* doing something: `run_to` stopping
        // on the return instead of running the program away, and `return` leaving
        // the callee's work undone.
        .name = "mcp: run_to stops on the return, and return leaves the work undone",
        .program = .debug,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"add","temporary":true}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            // `main.zig:104` is inside `inspectMe`, which ran before the loop and is
            // never called again, so this location cannot be reached from inside
            // `add`. The answer has to be `add`'s return address.
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_run_to","arguments":{"location":"main.zig:104"}}}
            ,
            // Settable again, which is only true if the first one was really gone.
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"add","temporary":true}}}
            ,
            \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"debug_return","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"debug_step","arguments":{"mode":"over"}}}
            ,
            // `add` was going to compute 0 + 10. It never ran, so what the caller
            // assigned is whatever was in rax — see the `forbid`.
            \\{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"debug_evaluate","arguments":{"expression":"r"}}}
            ,
        },
        .expect = &.{
            "and deleted once it stops the program",
            "function: add",
            // Arriving where the debugger aimed is a step, not a breakpoint: an
            // agent reading "breakpoint" would go looking for which of its own
            // breakpoints fired.
            "Stepped.",
            "location: main.zig:161",
            "and deleted once it stops the program",
            "function: add",
            "Popped the frame without running the rest of the function.",
            "rax is unchanged",
            "location: main.zig:162",
            "r: i32 = ",
        },
        .forbid = &.{
            // The whole point. 10 is what `add(0, 10)` returns, and reading it here
            // would mean the function ran after all — `return` would be `finish`
            // wearing a different name, and the state an agent reasons about would
            // be one the program never had.
            //
            // The trailing escaped newline pins the value exactly: without it this
            // would also fire on a garbage value that happens to start with 10.
            "r: i32 = 10\\n",
            // And `run_to` must not have reported its own arrival as a breakpoint,
            // nor let the program run to the end.
            "Process exited",
        },
    },
    .{
        // Memory as values, on the surface where an agent has to be able to say
        // *where* it read something. Anchored to a global whose contents are known
        // and fixed — `origin_for_ptr` is `Point{ .x = 100, .y = 200 }` — because a
        // stack address would only prove that some bytes were read.
        .name = "mcp: memory is examined as typed units and searched by bytes",
        .program = .debug,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"main.zig:161"}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_evaluate","arguments":{"expression":"&origin_for_ptr"}}}
            ,
            // Two signed words at the address the session just reported: the
            // struct's own fields, read as numbers.
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_examine_memory","arguments":{"address":"0x{AFTER:(0x}","format":"2dw"}}}
            ,
            // The same eight bytes as a pattern, spelled the way a hex dump shows
            // them. Finding them *at that address* is what proves the byte order
            // rule: reversed, this would find nothing and look like the value is
            // not in memory at all.
            \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"debug_find_memory","arguments":{"start":"0x{AFTER:(0x}","length":16,"pattern":"0x64000000c8000000"}}}
            ,
            \\{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"debug_find_memory","arguments":{"start":"0x{AFTER:(0x}","length":16,"pattern":"0xdeadbeef"}}}
            ,
            // A size letter that does not exist. Refused by name rather than
            // defaulting to words, which would answer a different question in
            // silence.
            \\{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"debug_examine_memory","arguments":{"address":"0x{AFTER:(0x}","format":"16q"}}}
            ,
        },
        .expect = &.{
            "&origin_for_ptr = ",
            // x, then y — in that order and at consecutive addresses.
            " 100",
            " 200",
            // The hit, at the same address the evaluation reported.
            "0x0000{AFTER:(0x}",
            "No match for 4 byte(s)",
            "debug_examine_memory failed: InvalidExamineSpec",
        },
    },
    .{
        // The other half of the module registry, and the one that had no
        // end-to-end case: that a *forgotten* image is really forgotten. It was
        // verified against `Modules.zig` directly, which cannot show the state an
        // agent would actually be in — a session holding stale symbols answers
        // about the unloaded DLL with names and lines that look exactly right.
        //
        // Both assertions are positive, and that is on purpose: "the name no
        // longer appears in a listing" cannot be checked with `forbid` here, since
        // the same name legitimately appears earlier while the DLL is loaded.
        .name = "mcp: an unloaded DLL is forgotten, by symbol and by address",
        .program = .host,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            // Two steps to get into the DLL, and not one: `plugin_measure` does
            // not exist until the LoadLibrary has run, so the session has to stop
            // somewhere in the exe first. That is the same order the module case
            // above uses, and skipping it is how this case was wrong the first time.
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"host.zig:63"}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"plugin_measure"}}}
            ,
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            // Inside the DLL: this is where a real address in the image comes
            // from. Registers rather than a backtrace, so the only `rip 0x` in the
            // transcript is this one and the capture below cannot pick up another.
            \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"debug_registers","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"debug_modules","arguments":{}}}
            ,
            // Both cleared, or the remaining samples stop in the loop again.
            \\{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"debug_clear_breakpoint","arguments":{"location":"plugin_measure"}}}
            ,
            \\{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"debug_clear_breakpoint","arguments":{"location":"host.zig:63"}}}
            ,
            \\{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"afterUnload"}}}
            ,
            \\{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"debug_locals","arguments":{}}}
            ,
            // The DLL is gone by here. The name that resolved above must now fail
            // exactly as it did before the LoadLibrary — same answer, same reason:
            // there is no such function in any loaded image.
            \\{"jsonrpc":"2.0","id":13,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"plugin_measure"}}}
            ,
            // And the address it used to be at is not readable, which is the other
            // half: the image was unmapped, not merely dropped from a list.
            \\{"jsonrpc":"2.0","id":14,"method":"tools/call","params":{"name":"debug_read_memory","arguments":{"address":"0x{AFTER:rip 0x}","length":4}}}
            ,
        },
        .expect = &.{
            "Debug symbols loaded",
            "function: plugin_measure",
            "rip 0x",
            "testee-plugin.dll",
            // Stopped in the exe, after the FreeLibrary.
            "function: afterUnload",
            "total: f64 = 10.5",
            // The symbols were forgotten.
            "debug_set_breakpoint failed: FunctionNotFound",
            // And the memory with them.
            "debug_read_memory failed:",
        },
        // Nothing may still call the plugin's address part of a loaded image: a
        // frame or a symbol attributed to it after the unload is the stale-symbol
        // failure this case exists for.
        .forbid = &.{"plugin_measure at plugin.zig"},
    },
    .{
        // Phase 8 on the machine surface. An agent reading an optimized backtrace
        // has to be able to tell a source-level frame from a physical one:
        // otherwise it goes looking for the return address and the locals of a
        // frame that does not exist on the stack.
        .name = "mcp: an inlined function is a breakpoint location and a marked frame",
        .program = .release,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"inspectMe"}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_backtrace","arguments":{}}}
            ,
        },
        .expect = &.{
            "Breakpoint set at 0x",
            // The count, and the reason for it. A caller that assumed one address
            // would be surprised by which of the four reports the hit.
            "more location(s) (the function is inlined)",
            "Stopped at breakpoint.",
            // The inlined frame carries the inlinee's name and the inlinee's line,
            // and says what it is.
            "#0 0x",
            "inspectMe at main.zig:90 [inlined]",
            "#1 0x",
            "main at main.zig:124",
        },
        // The real frame must NOT be marked: the mark is what distinguishes them,
        // and marking everything would make it meaningless.
        .forbid = &.{"main at main.zig:124 [inlined]"},
    },
    .{
        // The agent's view of machine code, which is what it has left when the
        // source-level one runs out. Substring-matched for the same reason as the DAP
        // case: the mnemonics are the compiler's output, and the assertions here are
        // about what the *tool* owes its caller.
        .name = "mcp: machine code is disassembled, with symbols and source lines",
        .program = .debug,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"main.zig:8"}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            // No address: it should default to where execution stopped, which is the
            // whole point for an agent that has just been told it is at a breakpoint.
            // Eight, not four: the `call` this asserts on is the seventh instruction
            // after the breakpoint, and a count that stops short would have the
            // assertion fail for a reason that has nothing to do with symbolization.
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_disassemble","arguments":{"count":8}}}
            ,
            // And an explicit address, to pin that the argument is honoured at all.
            \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"debug_disassemble","arguments":{"address":"0x0","count":2}}}
            ,
        },
        .expect = &.{
            "Stopped at breakpoint.",
            // The instruction at the breakpoint, its bytes, and the source line that
            // ties it back to the code the user wrote.
            "add edx, r8d",
            "main.zig:8",
            // A call target resolved to a name: without this an agent reading a `call`
            // learns an address and nothing else.
            "<integerOverflow>",
            // An address that cannot be read says so rather than answering with
            // something.
            "(nothing readable at that address)",
        },
        .forbid = &.{
            // A negative count used to be the shape that took servers down. Not tested
            // here — `debug_read_memory` covers it — but the tool must not be reporting
            // an error for the ordinary calls above.
            "\"isError\":true",
        },
    },
    .{
        // The vector encodings, on the real program. `ratio` at main.zig:90 is
        // computed in EVEX (`vcvtusi2sd` — this machine has AVX-512 and Zig
        // targets native) followed by VEX (`vmovsd`/`vmulsd`). Before the
        // decoder knew those prefixes the listing here read a `dec` and a
        // `jnp` out of the middle of the convert and then stopped — so this
        // case pins both that the names are right and that the walk stays
        // aligned across all three encodings in sequence.
        .name = "mcp: VEX and EVEX float code disassembles, aligned and named",
        .program = .debug,
        .requires_avx512 = true,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"debug_launch","arguments":{"program":"{PROGRAM}"}}}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"debug_set_breakpoint","arguments":{"location":"main.zig:90"}}}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"debug_continue","arguments":{}}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_disassemble","arguments":{"count":6}}}
            ,
        },
        .expect = &.{
            "Stopped at breakpoint.",
            // The EVEX convert: the u64 count becoming an f64, unsigned form.
            "vcvtusi2sd xmm0, xmm0, rcx",
            // The VEX pair after it — reachable only if the EVEX length was
            // exact. The multiply is by the reciprocal the compiler chose.
            "vmovsd xmm1, qword ptr",
            "vmulsd xmm0, xmm0, xmm1",
            // And the store back to the stack slot `locals` reads.
            "vmovsd qword ptr [rbp - 0x40], xmm0",
        },
        .forbid = &.{
            "(unknown)",
            "\"isError\":true",
        },
    },
    .{
        // Protocol level, with no debuggee involved. Every one of these must be
        // answered and none of them may end the server: an agent that loses the
        // connection mid-session has no way to tell a crash from a finished job.
        .name = "mcp: protocol errors are answered and the server survives",
        .program = .debug,
        .requests = &.{
            \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}
            ,
            // Not JSON at all: skipped without comment, because a notification
            // we cannot parse is not worth an error.
            \\this is not json
            ,
            // A notification carries no id and must not be answered.
            \\{"jsonrpc":"2.0","method":"notifications/initialized"}
            ,
            \\{"jsonrpc":"2.0","id":2,"method":"no_such_method"}
            ,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{}}
            ,
            \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"debug_nope","arguments":{}}}
            ,
            // Still serving after all of that.
            \\{"jsonrpc":"2.0","id":5,"method":"tools/list"}
            ,
        },
        .expect = &.{
            "\"protocolVersion\"",
            "method not found",
            "missing tool name",
            "debug_nope failed: UnknownTool",
            "\"id\":5",
            "debug_set_watchpoint",
        },
        // A reply to a notification would be a protocol violation, and the only
        // way that string reaches stdout is if we echoed one.
        .forbid = &.{"notifications/initialized"},
    },
};

const cases = [_]Case{
    .{
        .name = "breakpoint on a function, backtrace, locals",
        .program = .debug,
        .script =
        \\break add
        \\continue
        \\bt
        \\locals
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at main.zig:8 in add",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:8 in add",
            "      8 |     const result = a + b; // <- good spot for a breakpoint",
            "(bugzap) * #0  0xADDR at main.zig:8 in add",
            "  #1  0xADDR at main.zig:161 in main",
            // Phase 2: unwinding through .pdata reaches Zig's startup code,
            // which the rbp chain never got to — `main`'s caller does not keep
            // a frame pointer, so the old walker stopped one frame short.
            // Phase 8: the frame Zig's startup inlined, which used to be missing
            // entirely — an optimized stack that looked shallower than the
            // program's own call chain.
            "  #2  0xADDR in callMain [inlined] at start.zig:737",
            "  #3  0xADDR at start.zig:485 in WinStartup",
            // Phase 6: and two more, with no names. These are kernel32's
            // `BaseThreadInitThunk` and ntdll's `RtlUserThreadStart`, which have
            // no .pdb on any machine. They used to be cut off, because the test
            // for "is this real code" was "do we have symbols for it" — which
            // reported a stack that ended where our debug info ended. The
            // criterion is now whether the address is inside a mapped image.
            "  #4  0xADDR",
            "  #5  0xADDR",
            "(bugzap)   a: i32 = 0",
            "  b: i32 = 10",
            "  result: i32 = 0",
            "(bugzap)",
        },
        .expect_program_output = &.{"hello from the debuggee"},
    },
    .{
        // THE BUG THIS PINS: `locals` and `print` always answered about frame 0.
        // The caller's variables were not merely hard to reach — there was no
        // way to reach them at all, because the registers the unwinder computes
        // per frame were thrown away as soon as the backtrace was printed.
        //
        // The assertions are chosen so that only a real per-frame context passes:
        // `count` is main's and unreachable from `add`, `a` is add's and must
        // stop resolving once the selection moves, and the value has to be the
        // one the debuggee itself printed (`x 3`), not merely some number.
        .name = "a frame can be selected, and locals follow it",
        .program = .debug,
        .script =
        \\break add
        \\continue
        \\print a
        \\frame 1
        \\print count
        \\print a
        \\frame 9
        \\bt
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at main.zig:8 in add",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:8 in add",
            "      8 |     const result = a + b; // <- good spot for a breakpoint",
            "(bugzap)   a: i32 = 0",
            "(bugzap) frame #1 0xADDR at main.zig:161 in main",
            // main's own local, read against main's rbp. Before this it was
            // unreachable: the name fell through to the global and function
            // lookups and came back as an address, or as UnknownIdentifier.
            "(bugzap)   count: u64 = 3",
            // And the other direction, which is the half that a fallback to
            // frame 0 would still pass: `add`'s parameter must stop existing
            // once we are looking at its caller.
            "(bugzap) could not print 'a': UnknownIdentifier",
            // Named, not clamped to the deepest frame there is.
            "(bugzap) no frame #9: the stack is not that deep",
            "(bugzap)   #0  0xADDR at main.zig:8 in add",
            "* #1  0xADDR at main.zig:161 in main",
            "  #2  0xADDR in callMain [inlined] at start.zig:737",
            "  #3  0xADDR at start.zig:485 in WinStartup",
            "  #4  0xADDR",
            "  #5  0xADDR",
            "(bugzap)",
        },
        .expect_program_output = &.{"hello from the debuggee"},
    },
    .{
        // The debugger was read-only. Not by design — nothing offered to write —
        // which is a real gap: half of using a debugger is asking "what if this
        // value were different", and the answer needed a rebuild.
        //
        // What the case pins is not that a write happens but that a write the
        // type cannot hold is **refused**. A debugger that truncates 99999999999
        // into an i32 has changed the program to something the user did not ask
        // for and reported success; the damage then shows up somewhere else.
        .name = "values can be written, and a value that does not fit is refused",
        .program = .debug,
        .script =
        \\break main.zig:101
        \\continue
        \\set origin.y = 42
        \\print origin.y
        \\set origin.y = 99999999999
        \\set ratio = 1.5
        \\print ratio
        \\set flag = false
        \\print flag
        \\set message = 3
        \\set $rax = 0x1234
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at main.zig:101 in inspectMe",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:101 in inspectMe",
            "    101 |     const nothing_or: u32 = nothing orelse 0;",
            // Echoed from what the debuggee reads back, not from what was typed:
            // a write that did not land would print the old value here.
            "(bugzap)   origin.y = 42",
            "(bugzap)   origin.y: i32 = 42",
            // The refusals, each naming its own reason.
            "(bugzap) could not set 'origin.y': ValueOutOfRange",
            "(bugzap)   ratio = 1.5",
            "(bugzap)   ratio: f64 = 1.5",
            "(bugzap)   flag = false",
            "(bugzap)   flag: bool = false",
            // A slice. Refused rather than half-written: no source-level
            // assignment could produce the state a partial write would leave.
            "(bugzap) could not set 'message': CannotAssignToThisType",
            "(bugzap)   $rax = 0x1234",
            "(bugzap)",
        },
    },
    .{
        .name = "integer widths render correctly",
        .program = .debug,
        .script =
        \\break inspectTypes
        \\continue
        \\print big_negative
        \\print huge
        \\print huge_negative
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at main.zig:64 in inspectTypes",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:64 in inspectTypes",
            "     64 |     const empty_slice: []const u8 = \"\";",
            // An i64 used to crash the debugger outright here.
            "(bugzap)   big_negative: i64 = -9223372036854775808",
            "(bugzap)   huge: u128 = 340282366920938463463374607431768211455",
            "(bugzap)   huge_negative: i128 = -170141183460469231731687303715884105728",
            "(bugzap)",
        },
    },
    .{
        .name = "stepping over a call stays in the caller",
        .program = .debug,
        .script =
        \\break main.zig:161
        \\continue
        \\next
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at main.zig:161 in main",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:161 in main",
            "    161 |         const r = add(i, 10);",
            "(bugzap) * stepped to 0xADDR (thread TID) at main.zig:162 in main",
            "    162 |         std.debug.print(\"iteration {d}: add = {d}\\n\", .{ i, r });",
            "(bugzap)",
        },
    },
    .{
        // OutputDebugString reaches the debugger through the event stream, not
        // through any pipe, and used to be discarded. Zig's panic handler is one
        // caller, so losing it lost exactly the message you most want.
        .name = "OutputDebugString reaches the user",
        .program = .debug,
        .script =
        \\continue
        \\continue
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            // The queued text is flushed just before the stop line, so the
            // prompt ends up alone on its line once the debuggee's output is
            // filtered out.
            "(bugzap)",
            "* process exited with code 0",
        },
        .expect_program_output = &.{"via OutputDebugString"},
    },
    .{
        // FOUND BY AUDIT, and it was the largest functional gap left on the
        // platform this project calls complete: `locals` printed `<held in a
        // register>` for a variable whose value the debugger was already holding.
        //
        // The location record carries the CV register number, and `FrameView.regs`
        // carries that frame's registers as the unwinder recovered them — so the
        // value was two lookups away and reported as unavailable instead. In a
        // Debug build that case is rare; in a build with `omit_frame_pointer` and
        // ReleaseFast, which is what this program is and what people ship, it is
        // where most locals live. `locals` was a list of names.
        //
        // Pinned on `count` specifically because it is a parameter derived from
        // argv, so nothing can constant-fold it away, and 3 is what one argument
        // plus two makes. An exact value rather than a prefix: `count: u64 =`
        // passed just as happily while the answer was the placeholder.
        .name = "optimized build: a local in a register shows its value",
        .program = .release,
        .script =
        \\break inspectMe
        \\continue
        \\locals
        \\print count
        \\print count * 2 + 1
        \\print count > 1
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 4 locations",
            "  0xADDR at main.zig:124 in main",
            "  0xADDR inspectMe inlined into main, line 105",
            "  0xADDR inspectMe inlined into main, line 104",
            "  0xADDR inspectMe inlined into main, line 104",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:124 in main",
            "    124 |     try inspectMe(",
            // The value, and its type. Not the placeholder.
            "(bugzap)   count: u64 = 3",
            // Its neighbour, unchanged and deliberately kept in the expectation:
            // `ratio` is outside every location range the compiler gave for it at
            // this instruction, which is a different statement from "it is in a
            // register" and must not start rendering a value too. This is the line
            // that would break if the register path ever answered for a variable
            // whose location record does not cover the pc. "Not yet" is the
            // direction: this stop is one instruction before ratio's first range
            // opens, and the message says which way to move.
            "  ratio: f64 = <not yet available: assigned below this instruction>",
            // `print` has to agree with `locals` about the same variable at the
            // same instruction, type name included. It used to answer
            // `UnknownIdentifier` — "there is no such variable" — because the
            // resolver had nothing to return for a variable with no address.
            "(bugzap)   count: u64 = 3",
            // And it is a *number*, not just text: arithmetic and comparison on it
            // are what a breakpoint condition is made of, and conditions on a
            // register-held variable could not be written at all before.
            "(bugzap)   count * 2 + 1 = 7",
            "(bugzap)   count > 1 = true",
            "(bugzap)",
        },
    },
    .{
        // A float local living in an XMM register. This was point 15: the
        // CONTEXT used to be fetched without the floating-point flag, so every
        // XMM read back as zero and `ratio` was unreachable in the build where
        // it matters. The anchor is deliberate: `break inspectMe` resolves to
        // several locations, the *first* hit sits just before `ratio`'s
        // location range opens (the case above pins that refusal), and the
        // second sits inside it — so one more `continue` reaches a pc where
        // the compiler vouches for the value, without pinning any RVA.
        //
        // 0.375 is 3/8 with count = 3: derived from argv, so it cannot be
        // constant-folded, and it is exact in binary floating point — a pinned
        // decimal that a correct read cannot miss by rounding.
        .name = "optimized build: a float local in an XMM register shows its value",
        .program = .release,
        .script =
        \\break inspectMe
        \\continue
        \\continue
        \\locals
        \\print ratio
        \\print ratio * 8.0
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 4 locations",
            "  0xADDR at main.zig:124 in main",
            "  0xADDR inspectMe inlined into main, line 105",
            "  0xADDR inspectMe inlined into main, line 104",
            "  0xADDR inspectMe inlined into main, line 104",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:124 in main",
            "    124 |     try inspectMe(",
            "(bugzap) * breakpoint hit at 0xADDR (thread TID) at main.zig:124 in main",
            "    124 |     try inspectMe(",
            "(bugzap)   count: u64 = 3",
            // The value from XMM6, in `locals`. The case above pins the refusal
            // one stop earlier; this pins the value once the range opens.
            "  ratio: f64 = 0.375",
            // `print` must agree with `locals`...
            "(bugzap)   ratio: f64 = 0.375",
            // ...and it is a *number* the evaluator can do arithmetic on, which
            // is what a breakpoint condition on a float is made of.
            "(bugzap)   ratio * 8.0 = 3",
            "(bugzap)",
        },
    },
    .{
        // The other half of the same claim: a condition on a register-held local
        // has to decide correctly in both directions. A condition that cannot be
        // evaluated stops anyway and says why (which is the right policy, and is
        // tested elsewhere) — so a version that still could not read `count` would
        // pass a "it stopped" assertion while getting this exactly backwards.
        .name = "optimized build: a condition on a register-held local decides both ways",
        .program = .release,
        .script =
        \\break main.zig:124 if count == 99
        \\continue
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR if count == 99 at main.zig:124 in main",
            "(bugzap)",
            // False, so it never stops, and the program runs to the end. No
            // "condition could not be evaluated" note either: that is what this
            // used to do, and it looks identical to a working conditional
            // breakpoint from one line away.
            "* process exited with code 0",
        },
    },
    .{
        // THE EPILOGUE GAP, closed. `.pdata` describes a function's prologue and
        // unwinding replays it backwards — but inside an epilogue the program has
        // already undone part of it, and replaying the whole thing on top produces a
        // frame base computed from a register that no longer holds what it did.
        //
        // The instant that shows it is the `ret`: by then `pop rbp` has restored the
        // **caller's** rbp, so the replay anchors on that and lands nowhere. The
        // symptom is not a wrong frame, it is a *missing* stack — `looksLikeCode`
        // rejects the nonsense and the backtrace truncates to frame 0. Measured: this
        // exact script printed only `#0` before, and the whole stack after.
        //
        // Reached by stepping rather than by a breakpoint, because `break
        // main.zig:10` does not resolve — the closing brace has no line-table row of
        // its own, so there is no way to ask for this address by name.
        .name = "a backtrace from a function's `ret` is the whole stack, not one frame",
        .program = .debug,
        .script =
        \\break main.zig:9
        \\continue
        \\si
        \\si
        \\bt
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at main.zig:9 in add",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:9 in add",
            "      9 |     return result;",
            // Two instructions into the epilogue: the stack restore and the `pop`.
            // Both still report line 9, which is why only the address distinguishes
            // them — and why this case cannot be written as a breakpoint.
            "(bugzap) * stepped to 0xADDR (thread TID) at main.zig:9 in add",
            "      9 |     return result;",
            "(bugzap) * stepped to 0xADDR (thread TID) at main.zig:9 in add",
            "      9 |     return result;",
            // Standing on the `ret`, with rbp already belonging to the caller. Every
            // frame below is what the epilogue walk recovers; without it the listing
            // stopped dead after `#0`.
            "(bugzap) * #0  0xADDR at main.zig:9 in add",
            "  #1  0xADDR at main.zig:161 in main",
            "  #2  0xADDR in callMain [inlined] at start.zig:737",
            "  #3  0xADDR at start.zig:485 in WinStartup",
            "  #4  0xADDR",
            "  #5  0xADDR",
            "(bugzap)",
        },
    },
    .{
        // WHY THIS CASE TESTS THE FAILURE PATH AND NOT A LISTING. An exact-transcript
        // test of a disassembly would pin the **compiler's** output: the byte column is
        // not normalised, so every line would carry the machine code Zig happened to
        // emit, and the case would break on a codegen change for reasons that have
        // nothing to do with this debugger. What is about the debugger — the argument
        // parsing, the shrinking read, and refusing an address it cannot read instead
        // of printing something for it — is codegen-independent, and that is what is
        // here. The instruction text itself is pinned by `x86.zig`'s unit tests, which
        // are checked against `objdump`'s output for the same bytes.
        .name = "disas refuses an address it cannot read, rather than inventing a line",
        .program = .debug,
        .script =
        \\break main.zig:8
        \\continue
        \\disas 0xdeadbeefdead 3
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at main.zig:8 in add",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:8 in add",
            "      8 |     const result = a + b; // <- good spot for a breakpoint",
            // One line, and the listing stops there. Asked for three instructions: the
            // other two are not printed as anything, because there is nothing to print
            // and a `(undecodable)` for unmapped memory would be a claim about bytes
            // that were never read.
            "(bugzap)   0xADDR  <unreadable>",
            "(bugzap)",
        },
    },
    .{
        .name = "optimized build: line breakpoint works",
        .program = .release,
        .script =
        \\break main.zig:161
        \\continue
        \\bt
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at main.zig:162 in main",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:162 in main",
            "    162 |         std.debug.print(\"iteration {d}: add = {d}\\n\", .{ i, r });",
            // The Phase 2 acceptance criterion: a real backtrace in a build with
            // no frame pointer at all. This was ONE frame before, because the
            // rbp chain had nothing to walk.
            // Phase 8: `std.debug.print` is inlined into `main` here, so the
            // innermost frame is source-level rather than physical. It shares an
            // address with the frame below it, which is the honest picture: one
            // machine frame, two source functions.
            // The `__anon_NNNN` suffix is the compiler's counter for anonymous
            // instantiations, not anything about the debugger: it moves whenever
            // the number of generic instantiations in the *whole* compilation
            // changes — including across machines (CI's runner has no AVX-512,
            // so std instantiates differently than a machine that does). The
            // harness masks the digits to `__anon_N`; the `print` before the
            // suffix is the part that is the debugger's answer, and it stays.
            "(bugzap) * #0  0xADDR in print__anon_N [inlined] at main.zig:309",
            "  #1  0xADDR at main.zig:162 in main",
            "  #2  0xADDR in callMain [inlined] at start.zig:737",
            "  #3  0xADDR at start.zig:485 in WinStartup",
            // Phase 6: the two unnamed system frames above WinStartup — see the
            // note in the Debug-build case.
            "  #4  0xADDR",
            "  #5  0xADDR",
            "(bugzap)",
        },
    },
    .{
        // The other consumer Phase 2 rewrote. `finish` used to read [rbp+8],
        // which is a local — not a return address — in any function whose
        // prologue is not exactly `push rbp; mov rbp, rsp`, and rejected the
        // whole thing with NoFramePointer when rbp was zero.
        .name = "finish returns to the caller, in an optimized build",
        .program = .release,
        // In this build everything but `main` is inlined, so `main` is the only
        // function that can be entered once — which is what this needs: a
        // breakpoint the loop cannot hit again and mask the result with.
        //
        // It also lands on `main`'s very first instruction, so the prologue has
        // not run: rbp still holds the caller's value and the frame is not set
        // up. That is precisely where reading [rbp+8] returned nonsense.
        .script =
        \\break main.zig:110
        \\continue
        \\finish
        \\bt
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at main.zig:111 in main",
            "(bugzap) * breakpoint hit at 0xADDR (thread TID) at main.zig:111 in main",
            "    111 | pub fn main(init: std.process.Init) !void {",
            "(bugzap)",
            // A step, not a breakpoint: `finish` gets there by planting a
            // temporary breakpoint at the return address, and calling that a
            // breakpoint hit attributed the stop to an address the *debugger*
            // chose. A user breakpoint inside the callee is still reported as
            // one.
            "* stepped to 0xADDR (thread TID) at start.zig:485 in WinStartup",
            "    485 |         callMain(std.os.windows.peb().ProcessParameters.CommandLine.slice(), .global),",
            // Two inlined frames of Zig's startup, then the real one.
            "(bugzap) * #0  0xADDR in wrapMain [inlined] at start.zig:760",
            "  #1  0xADDR in callMain [inlined] at start.zig:737",
            "  #2  0xADDR at start.zig:485 in WinStartup",
            "  #3  0xADDR",
            "  #4  0xADDR",
            "(bugzap)",
        },
    },
    .{
        // Phase 6's acceptance criterion: code in a second image.
        //
        // The DLL is loaded with `LoadLibrary` at runtime, so none of this is
        // reachable from the exe's own tables — the function has no name, the line
        // has no file, and the locals have no types unless the debugger followed
        // the `load_dll` event and read that image's .pdb.
        //
        // The backtrace is the part that was quietly wrong rather than missing.
        // Unwinding used one image's `.pdata`, and `Unwind.step` treats an address
        // with no record there as a leaf function: it reads `[rsp]` and calls that
        // the caller. A DLL frame came back with an invented parent that looked
        // like any other frame.
        .name = "a DLL loaded at runtime gets symbols, locals and a real backtrace",
        .program = .host,
        .script =
        \\break host.zig:63
        \\continue
        \\break plugin_measure
        \\continue
        \\bt
        \\locals
        \\finish
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at host.zig:63 in main",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at host.zig:63 in main",
            "     63 |         const value = callPlugin(measure, sample);",
            // The DLL is only in the process by now, and this name only resolves
            // because the name lookup searches every module, not just the exe.
            "(bugzap) breakpoint set at 0xADDR at plugin.zig:23 in plugin_measure",
            "(bugzap) * breakpoint hit at 0xADDR (thread TID) at plugin.zig:23 in plugin_measure",
            "     23 |     const factor: i32 = 3;",
            // Two images in one stack: plugin.zig → host.zig → host.zig → the Zig
            // startup → two unnamed system frames. Every one of the named frames
            // needs the right module's `.pdata` to be reached at all.
            "(bugzap) * #0  0xADDR at plugin.zig:23 in plugin_measure",
            "  #1  0xADDR at host.zig:91 in callPlugin",
            "  #2  0xADDR at host.zig:63 in main",
            "  #3  0xADDR in callMain [inlined] at start.zig:698",
            "  #4  0xADDR at start.zig:485 in WinStartup",
            "  #5  0xADDR",
            "  #6  0xADDR",
            // Locals from the DLL's own .pdb, rendered against the DLL's own type
            // stream — `plugin.Reading` is a type the exe has never heard of.
            // `factor` is 0 because we are stopped *before* its assignment, which
            // is the honest answer rather than the value it is about to get.
            "(bugzap)   sample: i32 = 1",
            "  factor: i32 = 0",
            "  reading: plugin.Reading = .{ .raw = 0, .scaled = 0 }",
            // Stepping out crosses the boundary back into the exe.
            "(bugzap) * stepped to 0xADDR (thread TID) at host.zig:91 in callPlugin",
            "     91 |     const scaled = measure(sample);",
            "(bugzap)",
        },
        // Only what has been printed by the time `quit` kills the debuggee: the
        // per-sample lines come after the frame we stopped in.
        .expect_program_output = &.{"host: plugin version 7"},
    },
    .{
        // MEASURED, NOT IDEALISED. The claim `until` is worth having is "you do not
        // press it once per iteration", and that is what this pins — not a prettier
        // story about landing on the line after the loop.
        //
        // What it actually does here, and why: the `while` header (line 160, the
        // condition and the increment) is emitted at a *higher* address than the
        // body, so the first `until` from the bottom of the body stops there. The
        // second one runs the four remaining iterations in one go, because every
        // address inside the loop is below where it started — and then keeps going
        // past the end of `main`, stopping only when the frame changes.
        //
        // That last part is GDB's documented behaviour and its documented hazard:
        // `until` with no argument is counterintuitive exactly when the machine code
        // order does not match the source order. The answer for "stop at that line"
        // is `until <loc>`/`advance`, which is the case below. Pinned here so nobody
        // "fixes" this into a heuristic that guesses the loop's shape.
        .name = "until does not walk a loop one iteration at a time",
        .program = .debug,
        .script =
        \\break main.zig:162
        \\continue
        \\until
        \\until
        \\bt
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at main.zig:162 in main",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:162 in main",
            "    162 |         std.debug.print(\"iteration {d}: add = {d}\\n\", .{ i, r });",
            // First `until`: the loop header, once — not the top of the body.
            "(bugzap)",
            "* stepped to 0xADDR (thread TID) at main.zig:160 in main",
            "    160 |     while (i < 5) : (i += 1) {",
            // Second: out of the loop and through the four remaining iterations
            // without stopping again, landing on `main`'s deferred `list.deinit` —
            // which is line **132**, far *above* where we started, because that is
            // where the compiler put the code that runs at the end of the function.
            //
            // This is the same hazard as the loop header above, and the reason
            // `until` compares addresses and not line numbers: by address this is
            // forward progress, and by source line it looks like going backwards.
            // A debugger that ordered by line number would have kept running here.
            "(bugzap)",
            "* stepped to 0xADDR (thread TID) at main.zig:132 in main",
            "    132 |     defer list.deinit(init.gpa);",
            "(bugzap) * #0  0xADDR at main.zig:132 in main",
            "  #1  0xADDR in callMain [inlined] at start.zig:737",
            "  #2  0xADDR at start.zig:485 in WinStartup",
            "  #3  0xADDR",
            "  #4  0xADDR",
            "(bugzap)",
        },
        // The four iterations the second `until` ran through. Their presence is the
        // assertion that it did not stop per iteration: if it had, the transcript
        // above would have four more stops in it and this case would fail on that.
        .expect_program_output = &.{
            "iteration 1: add = 11",
            "iteration 4: add = 14",
        },
    },
    .{
        // The three that are about *not* doing something: a temporary breakpoint
        // that is gone afterwards, a relative frame move, and an `advance` to a line
        // this call never reaches.
        .name = "tbreak fires once, up/down move the selection, advance stops on the return",
        .program = .debug,
        .script =
        \\tbreak add
        \\continue
        \\list
        \\up
        \\down
        \\advance main.zig:104
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            // Said differently from a permanent one, because it behaves differently.
            "(bugzap) temporary breakpoint set at 0xADDR at main.zig:8 in add",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:8 in add",
            "      8 |     const result = a + b; // <- good spot for a breakpoint",
            // The assertion for `tbreak`: it is not in the list any more. Nothing
            // else in this suite can tell "deleted" from "still there but not hit
            // again".
            "(bugzap) no breakpoints",
            // Relative movement, and back.
            "(bugzap) frame #1 0xADDR at main.zig:161 in main",
            "(bugzap) frame #0 0xADDR at main.zig:8 in add",
            // `main.zig:104` is inside `inspectMe`, which ran before the loop and is
            // never called again — so this `advance` can only end on `add`'s return
            // address. Without that second destination it would have run the program
            // to exit, which is the one outcome nobody can undo.
            "(bugzap) * stepped to 0xADDR (thread TID) at main.zig:161 in main",
            "    161 |         const r = add(i, 10);",
            "(bugzap)",
        },
    },
    .{
        // FOUND BY MEASURING, and the reason this case exists. `return` used to pop
        // "the current frame", which in an optimized build is very often an *inlined*
        // body — so someone looking at `inspectMe` asked to return from it and the
        // debugger returned from `main` instead, without a word. An inlined body has
        // no return of its own; there is nothing to pop.
        //
        // Both refusals are named. Neither is a limitation to be fixed by removing
        // the check: popping the physical frame when asked about an inlined one, or
        // popping the innermost when a caller frame is selected, is the debugger
        // doing something other than what it was told and reporting success.
        .name = "optimized build: return refuses an inlined frame, and a frame that is not innermost",
        .program = .release,
        .script =
        \\break inspectMe
        \\continue
        \\return
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            // Four locations because the function is inlined into three places plus
            // its out-of-line copy — which is exactly why the innermost frame here
            // is an inlined one.
            "(bugzap) breakpoint set at 4 locations",
            "  0xADDR at main.zig:124 in main",
            "  0xADDR inspectMe inlined into main, line 105",
            "  0xADDR inspectMe inlined into main, line 104",
            "  0xADDR inspectMe inlined into main, line 104",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:124 in main",
            "    124 |     try inspectMe(",
            "(bugzap) could not return from this frame: CannotReturnFromInlinedFrame",
            "(bugzap)",
        },
    },
    .{
        .name = "return refuses a frame that is not the innermost one",
        .program = .debug,
        .script =
        \\break add
        \\continue
        \\up
        \\return
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at main.zig:8 in add",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:8 in add",
            "      8 |     const result = a + b; // <- good spot for a breakpoint",
            "(bugzap) frame #1 0xADDR at main.zig:161 in main",
            // GDB pops every frame up to the selected one. Doing that *almost* right
            // is worse than not doing it, so it is refused by name instead.
            "(bugzap) could not return from this frame: SelectedFrameIsNotInnermost",
            "(bugzap)",
        },
    },
    .{
        // W2, and the whole reason this debugger exists rather than using LLDB: an
        // `ArrayList` is a list, and it used to print as
        // `.{ .items = .{ 11, 22 }, .capacity = 33 }` — its implementation.
        //
        // Nothing asserted this before, which is why the change that improved it
        // broke no case. It is asserted now.
        .name = "an ArrayList renders as a list, and its parts are still reachable",
        .program = .debug,
        .script =
        \\break main.zig:136
        \\continue
        \\print list
        \\print list.items
        \\print list.items[1]
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at main.zig:136 in main",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:136 in main",
            "    136 |     inspectTypes(",
            // The elements, the length and the capacity — and no `.items` in
            // sight. The type name is left exactly as the debug info spells it:
            // `array_list.Aligned(u32,null)` is what `@typeName` gives for
            // `std.ArrayList(u32)` in this compiler, so prettifying it would be
            // the debugger inventing a name the program does not use.
            "(bugzap)   list: array_list.Aligned(u32,null) = .{ 11, 22 } (len 2, capacity 33)",
            // The recogniser hides the field, it does not remove it: someone
            // debugging the list itself still needs to reach inside.
            "(bugzap)   list.items: []u32 = .{ 11, 22 }",
            "(bugzap)   list.items[1]: u32 = 22",
            "(bugzap)",
        },
    },
    .{
        // The container that is genuinely unreadable without help. What the debug
        // info describes is `{ metadata: ?[*]u8, size: u32, available: u32 }`, so
        // what every other debugger can show is a pointer and two counters — the
        // keys and values live in one allocation reachable only through that
        // pointer, laid out in a way no type record mentions.
        //
        // Both maps matter. The empty one is the dangerous case: its `metadata` is
        // null, so there is no header, and a formatter that read one anyway would
        // be reading twenty-four bytes below a null pointer.
        .name = "a HashMap renders as key -> value pairs, and an empty one as empty",
        .program = .debug,
        .script =
        \\break main.zig:245
        \\continue
        \\print map
        \\print blank
        \\print managed
        \\print map.size
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at main.zig:245 in inspectContainers",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:245 in inspectContainers",
            // A line whose source text carries no `[testee]` marker, deliberately:
            // the harness cuts everything from that marker to the end of the line
            // as program output, so a breakpoint on the `print` below could not be
            // written down here at all.
            "    245 |     const total = map.count() + blank.count();",
            // In slot order, not insertion order: 9 before 7, because that is
            // where the hash function put them and the data structure does not
            // record the order they arrived in. Printing them "in order" would be
            // inventing information.
            "(bugzap)   map: hash_map.HashMapUnmanaged(u32,u32,hash_map.AutoContext(u32),80) = .{ 9 -> 900, 7 -> 700 } (size 2)",
            "(bugzap)   blank: hash_map.HashMapUnmanaged(u32,u32,hash_map.AutoContext(u32),80) = .{}",
            // The *managed* spelling, which is what most code writes: the map, not
            // the wrapper around it. Without the delegation this printed
            // `.{ .unmanaged = .{ 3 -> 300 } (size 1), .allocator = .{ .ptr = ...,
            // .vtable = ... } }` — the value buried in bookkeeping.
            "(bugzap)   managed: hash_map.HashMap(u32,u32,hash_map.AutoContext(u32),80) = .{ 3 -> 300 } (size 1)",
            // The fields are hidden, not removed.
            "(bugzap)   map.size: u32 = 2",
            "(bugzap)",
        },
    },
    .{
        // Two different wrong-name answers, and the difference is the point.
        // `matrix` exists — it is a parameter of this very function, and `locals`
        // lists it — but LLVM only describes its location while the ABI register
        // that carries its pointer is live, and that range ends before the
        // prologue-skipped entry. `matriz` does not exist at all.
        //
        // This used to answer UnknownIdentifier for both, which sends the user
        // hunting for a typo that is not there — and, worse, a *global* named
        // `matrix` would have been answered while the out-of-range local shadows
        // it: a plausible value for the wrong variable.
        .name = "print distinguishes a local out of range from a name that does not exist",
        .program = .debug,
        .script =
        \\break inspectTypes
        \\continue
        \\print matrix
        \\print matriz
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at main.zig:64 in inspectTypes",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:64 in inspectTypes",
            "     64 |     const empty_slice: []const u8 = \"\";",
            // With its direction: matrix's register ranges all *end* before this
            // pc (LLVM describes the ABI register only while it lives), so the
            // honest refusal also says the value existed above. A typo still
            // gets the other answer, which is the distinction this case pins.
            "(bugzap) could not print 'matrix': NoLongerAvailableHere",
            "(bugzap) could not print 'matriz': UnknownIdentifier",
            "(bugzap)",
        },
    },
    .{
        // Values, not a hex dump. The widths here are deliberate: `h` prints four
        // hex digits, and the harness only normalises six or more — so these are
        // real numbers being compared, where `x/4xw` would be four `0xADDR`s and
        // would assert nothing but the column count.
        .name = "x reads memory as typed units, and refuses a format it cannot read",
        .program = .debug,
        .script =
        \\x/4xh base
        \\x/8cb base
        \\x/s base+0x4e
        \\x/16z base
        \\x 0x1
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            // The PE's own header, which is the one region whose contents are the
            // same on every machine and every run: 0x5a4d is "MZ".
            "(bugzap)   0xADDR  0x5a4d 0x0078 0x0001 0x0000",
            "(bugzap)   0xADDR  M Z x . . . . .",
            // And the DOS stub, which is why `s` exists.
            "(bugzap)   0xADDR \"This program cannot be run in DOS mode.$\"",
            // An unknown format letter is refused by name. Defaulting would answer
            // a question nobody asked, with nothing to show a letter was dropped.
            "(bugzap) bad format '16z': expected a count and letters from xducs and bhwg",
            // And an address that is not mapped fails rather than inventing a row.
            "(bugzap) could not examine 0x1: ReadMemoryFailed",
            "(bugzap)",
        },
    },
    .{
        .name = "find sweeps a range and says when there is nothing there",
        .program = .debug,
        .script =
        \\find base 4096 "This program"
        \\find base 512 0xdeadbeefcafe
        \\find base 16777216 "This program cannot"
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            // One hit, in the DOS stub. The address is normalised away, so what this
            // pins is that exactly one line came back — a search that returned the
            // whole range, or nothing, would not look like this.
            "(bugzap)   0xADDR",
            // A pattern that is not there says so, with the range in the message:
            // "no match" against the wrong range reads exactly like "no match"
            // against the right one.
            "(bugzap) no match for 6 byte(s) in 0xADDR..0xADDR",
            // THE RULE THAT MATTERS, and it needs a range with a hole in it to be
            // exercised at all: sixteen megabytes from the image base runs off the
            // end of the mapped image, so most of what this sweeps cannot be read.
            // The hit still comes back. A search that gave up at the first unmapped
            // page would report nothing here and look exactly like "not found" —
            // and the ranges anyone actually wants to sweep, a whole module or a
            // heap, always have holes.
            "(bugzap)   0xADDR",
            "(bugzap)",
        },
    },
    .{
        .name = "optimized build: breakpoint on an inlined function never fires",
        .program = .release,
        .script =
        \\break add
        \\continue
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            // The out-of-line copy of `add` still has a symbol, so this reports
            // success...
            "(bugzap) breakpoint set at 0xADDR at main.zig:9 in add",
            // ...but every call site was inlined, so the copy never executes and
            // the program runs to completion. The user is told the breakpoint is
            // set and then silently never stops: worse than an error.
            "(bugzap)",
            "* process exited with code 0",
        },
        // Still a gap after Phase 8, and now for a *known* reason rather than a
        // missing capability: LLVM emitted no `S_INLINESITE` for this particular
        // function, so there is no inlined copy recorded anywhere to point a
        // breakpoint at. `inlines add` lists nothing, and the debugger cannot
        // invent a location the compiler never described. Functions that *do* get
        // inline records work — see the case above.
        .known_gap = "no S_INLINESITE is emitted for this function, so no location exists to break on",
    },
    .{
        // Phase 8's acceptance criterion, and the other half of the gap above.
        //
        // `inspectMe` is inlined into `main` in this build, so the name covers four
        // places: the copy the linker kept and three stretches of `main` that came
        // from it. A breakpoint on the name has to cover all of them — one address
        // is a breakpoint that reports success and never fires, which is exactly
        // what the case above pins.
        .name = "optimized build: a breakpoint on an inlined function fires, and bt shows the frame",
        .program = .release,
        .script =
        \\break inspectMe
        \\continue
        \\bt
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 4 locations",
            // The first is the out-of-line copy; the rest are inlined ranges, each
            // named with the line of `inspectMe` it came from — not the line of
            // `main` it physically sits at.
            "  0xADDR at main.zig:124 in main",
            "  0xADDR inspectMe inlined into main, line 105",
            "  0xADDR inspectMe inlined into main, line 104",
            "  0xADDR inspectMe inlined into main, line 104",
            // The debuggee's own output was cut from this line by the harness.
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:124 in main",
            "    124 |     try inspectMe(",
            // The inline frame, marked. It shares its address with the real frame
            // below — physically there is one frame, and the two source functions
            // are what the reader is following.
            "(bugzap) * #0  0xADDR in inspectMe [inlined] at main.zig:90",
            "  #1  0xADDR at main.zig:124 in main",
            "  #2  0xADDR in callMain [inlined] at start.zig:737",
            "  #3  0xADDR at start.zig:485 in WinStartup",
            "  #4  0xADDR",
            "  #5  0xADDR",
            "(bugzap)",
        },
    },
    .{
        // Phase 5. `print` used to be a name lookup and nothing else. Each line
        // here is a form that was simply unavailable before, and two of them are
        // refusals: reading past a slice's len, and unwrapping a null.
        .name = "expressions: fields, indexing, optionals, unions, arithmetic",
        .program = .debug,
        .script =
        // Line 101, not the print on 104: the harness cuts the debuggee's own
        // output at the `[testee]` marker, and line 104's *source text*
        // contains that marker, so echoing it would chop the transcript.
        \\break main.zig:101
        \\continue
        \\print origin.y
        \\print pointer.x + 1
        \\print slice[1]
        \\print slice.len
        \\print slice[2]
        \\print maybe.?.y
        \\print nothing.?
        \\print shape.circle
        \\print ratio > 0.3
        \\print message.len
        \\print origin_for_ptr.y
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at main.zig:101 in inspectMe",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:101 in inspectMe",
            "    101 |     const nothing_or: u32 = nothing orelse 0;",
            // Field access, and through a pointer without an explicit `.*`:
            // Zig passes aggregates by reference, so `pointer.x` is what a user
            // types.
            "(bugzap)   origin.y: i32 = -7",
            "(bugzap)   pointer.x + 1 = 4",
            // Indexing a slice, and its length.
            "(bugzap)   slice[1]: i32 = 30",
            "(bugzap)   slice.len: u64 = 2",
            // The bounds check the plan calls for. `slice` is numbers[1..3] of a
            // 4-element array, so element 2 exists in memory and is still out of
            // bounds — without the check this would print 40 and look right.
            "(bugzap) could not print 'slice[2]': IndexOutOfBounds",
            "(bugzap)   maybe.?.y: i32 = -7",
            // A null optional refuses instead of showing the stale payload.
            "(bugzap) could not print 'nothing.?': OptionalIsNull",
            // The active variant of a tagged union, through a pointer.
            "(bugzap)   shape.circle: f64 = 2.5",
            "(bugzap)   ratio > 0.3 = true",
            "(bugzap)   message.len: u64 = 23",
            // A module-level `var`: statics were not collected from the .pdb at
            // all before this phase.
            "(bugzap)   origin_for_ptr.y: i32 = 200",
            "(bugzap)",
        },
    },
    .{
        // FOUND BY FUZZING: a line longer than the 1 KiB input buffer left the
        // REPL spinning at 100% CPU printing "line too long" forever, with the
        // debuggee suspended — `takeDelimiter` consumes nothing when it fails,
        // so every pass hit the same wall. Reachable by pasting a long
        // expression, not just by fuzzing.
        .name = "an over-long input line is dropped and the REPL carries on",
        .program = .debug,
        .script =
        \\{LONGLINE}
        \\print 1+1
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) line too long (1024 bytes max); ignored",
            // The next command still runs: that is the whole point.
            "(bugzap)   1+1 = 2",
            "(bugzap)",
        },
    },
    .{
        // Phase 4.2. The loop runs five times; the condition picks one. The
        // hit count in `list` is what proves the other four hits were seen and
        // rejected, rather than the code never running.
        .name = "a conditional breakpoint stops only when the condition holds",
        .program = .debug,
        .script =
        \\break main.zig:161 if i == 3
        \\continue
        \\print i
        \\list
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR if i == 3 at main.zig:161 in main",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:161 in main",
            "    161 |         const r = add(i, 10);",
            "(bugzap)   i: i32 = 3",
            "(bugzap)   0xADDR if i == 3 [1 hit(s)] at main.zig:161 in main",
            "(bugzap)",
        },
        // The three earlier iterations ran to completion, which is the other
        // half of "stopped only once".
        .expect_program_output = &.{ "iteration 0: add = 10", "iteration 2: add = 12" },
    },
    .{
        // A condition that cannot be evaluated must stop and say so. Treating it
        // as false would leave the user waiting at a prompt that never comes,
        // concluding their code never runs.
        .name = "a condition that cannot be evaluated stops anyway and explains",
        .program = .debug,
        .script =
        \\break main.zig:161 if nonexistent > 1
        \\continue
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR if nonexistent > 1 at main.zig:161 in main",
            // The debuggee's first line of output was filtered out here, leaving
            // the prompt alone.
            "(bugzap)",
            "breakpoint at 0xADDR: condition 'nonexistent > 1' could not be evaluated (UnknownIdentifier); stopping anyway",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:161 in main",
            "    161 |         const r = add(i, 10);",
            "(bugzap)",
        },
    },
    .{
        .name = "logpoints print and keep running; ignore counts skip hits",
        .program = .debug,
        .script =
        \\logpoint main.zig:161 i={i} doubled={i * 2}
        \\continue
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) logpoint at 0xADDR: i={i} doubled={i * 2} at main.zig:161 in main",
            "(bugzap)",
            "logpoint 0xADDR: i=0 doubled=0",
            "logpoint 0xADDR: i=1 doubled=2",
            "logpoint 0xADDR: i=2 doubled=4",
            "logpoint 0xADDR: i=3 doubled=6",
            "logpoint 0xADDR: i=4 doubled=8",
            // Never stopped: the program ran to completion.
            "* process exited with code 0",
        },
    },
    .{
        // A breakpoint that does not fire is resumed from inside the event loop,
        // where the selected thread is still `main`. The single step has to be
        // armed on the thread that *hit* it — arming it on `main` would leave the
        // 0xCC un-patched with nothing stepping over it, and the breakpoint would
        // be dropped for the rest of the loop.
        //
        // `ticker` runs a bounded five iterations and is joined immediately, so
        // the condition is false exactly three times and then true. Nothing else
        // in the program races with it.
        .name = "a condition on another thread resumes that thread, not the selected one",
        .program = .threads,
        .script =
        \\break threads.zig:95 if i == 3
        \\continue
        \\print i
        \\print ticks
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR if i == 3 at threads.zig:95 in ticker",
            "(bugzap) * breakpoint hit at 0xADDR (thread TID) at threads.zig:95 in ticker",
            "     95 |         @atomicStore(u64, &ticks, i + 1, .monotonic);",
            // The condition was evaluated in the hitting thread's frame: `i` is a
            // local of `ticker`, and reading `main`'s frame would not find it.
            "(bugzap)   i: u64 = 3",
            // The store for this iteration has not run yet, so `ticks` still
            // holds what the previous one wrote.
            "(bugzap)   ticks: u64 = 3",
            "(bugzap)",
        },
    },
    .{
        .name = "an ignore count skips the first hits and then stops",
        .program = .debug,
        .script =
        \\break main.zig:161
        \\ignore main.zig:161 3
        \\continue
        \\print i
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at main.zig:161 in main",
            "(bugzap) breakpoint at 0xADDR will skip its next 3 hit(s) at main.zig:161 in main",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:161 in main",
            "    161 |         const r = add(i, 10);",
            // Hits 0, 1 and 2 were skipped, so this is the fourth.
            "(bugzap)   i: i32 = 3",
            "(bugzap)",
        },
    },
    .{
        // Phase 4.1. Watching a loop counter: the stop lands on the line that
        // did the write, one instruction past it, and the new value is already
        // in place — data breakpoints are traps, not faults.
        .name = "a watchpoint fires on the write that changes a variable",
        .program = .debug,
        .script =
        \\break main.zig:161
        \\continue
        \\watch i
        \\continue
        \\print i
        \\step
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at main.zig:161 in main",
            "(bugzap)",
            "* breakpoint hit at 0xADDR (thread TID) at main.zig:161 in main",
            "    161 |         const r = add(i, 10);",
            // 4 bytes because the size comes from the variable's type, not from
            // a guess: watching by name is the point of resolving the local.
            "(bugzap) watchpoint 1 on i at 0xADDR (4 bytes, write)",
            "(bugzap)",
            "* watchpoint 1 hit on i (0xADDR, 4 bytes) after the access at 0xADDR (thread TID) at main.zig:160 in main",
            "    160 |     while (i < 5) : (i += 1) {",
            "(bugzap)   i: i32 = 1",
            // Stepping after a hit must be an ordinary step. The CPU never
            // clears Dr6 by itself, so a debugger that forgets to sees the same
            // watchpoint "fire" on every instruction from then on.
            "(bugzap) * stepped to 0xADDR (thread TID) at main.zig:161 in main",
            "    161 |         const r = add(i, 10);",
            "(bugzap)",
        },
    },
    .{
        // The bug the plan singles out: debug registers are per thread, so a
        // watchpoint armed before a thread exists does not apply to it unless
        // the debugger copies it in on CREATE_THREAD. Here `cell` is a local of
        // `main` and the thread that writes it is spawned on the next line —
        // after the slot was programmed.
        .name = "a watchpoint reaches a thread created after it was set",
        .program = .threads,
        .script =
        \\break threads.zig:69
        \\continue
        \\watch cell
        \\continue
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at threads.zig:69 in main",
            "(bugzap) * breakpoint hit at 0xADDR (thread TID) at threads.zig:69 in main",
            "     69 |     const poker = try std.Thread.spawn(.{}, poke, .{&cell});",
            "(bugzap) watchpoint 1 on cell at 0xADDR (8 bytes, write)",
            // A different thread id from the one that stopped above: the write
            // happened on the thread that did not exist when we armed the slot.
            "(bugzap) * watchpoint 1 hit on cell (0xADDR, 8 bytes) after the access at 0xADDR (thread TID) at threads.zig:79 in poke",
            "     79 |     @atomicStore(u64, cell, 48879, .monotonic);",
            "(bugzap)",
        },
    },
    .{
        // Phase 3's acceptance criterion, and the reason the debuggee looks the
        // way it does. `first` and `second` read a counter a spinning worker
        // thread bumps as fast as it can, with one long single-stepped line
        // between them. A delta of exactly 0 means the worker was frozen for
        // the whole step. With the stop-the-world removed this case reports
        // nine million, so it is measuring what it claims to.
        .name = "stepping freezes the other threads",
        .program = .threads,
        .script =
        \\break threads.zig:39
        \\continue
        \\step
        \\step
        \\step
        \\step
        \\print delta
        \\continue
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at threads.zig:39 in observe",
            "(bugzap) * breakpoint hit at 0xADDR (thread TID) at threads.zig:39 in observe",
            "     39 |     const first = @atomicLoad(u64, &counter, .monotonic);",
            "(bugzap) * stepped to 0xADDR (thread TID) at threads.zig:40 in observe",
            "     40 |     var burn: u64 = 0; var k: u64 = 0; while (k < 2_000) : (k += 1) burn +%= k;",
            "(bugzap) * stepped to 0xADDR (thread TID) at threads.zig:41 in observe",
            "     41 |     const second = @atomicLoad(u64, &counter, .monotonic);",
            "(bugzap) * stepped to 0xADDR (thread TID) at threads.zig:42 in observe",
            "     42 |     const delta = second - first;",
            "(bugzap) * stepped to 0xADDR (thread TID) at threads.zig:48 in observe",
            "     48 |     return delta +% (burn & 0);",
            "(bugzap)   delta: u64 = 0",
            // Running to the end is not a formality: `main` joins the worker,
            // so if the step had left it suspended the program could never
            // exit. (This one fails by hanging rather than by mismatching —
            // the same trap noted in TESTING.md about missing caps.)
            "(bugzap)",
            "* process exited with code 0",
        },
        .expect_program_output = &.{"delta 0, cell 48879, ticks 5, done"},
    },
    .{
        // Selection has to *follow* the stop, not just be settable. A
        // breakpoint inside the worker stops a thread nobody selected by hand;
        // if the debugger kept answering for the previous thread, `locals`
        // would list `main`'s variables here instead of the worker's (none).
        .name = "a stop in another thread becomes the selected thread",
        .program = .threads,
        .script =
        \\break threads.zig:28
        \\continue
        \\locals
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at threads.zig:28 in worker",
            "(bugzap) * breakpoint hit at 0xADDR (thread TID) at threads.zig:28 in worker",
            "     28 |     while (!@atomicLoad(bool, &stop_flag, .monotonic)) { _ = @atomicRmw(u64, &counter, .Add, 1, .monotonic); }",
            "(bugzap)   (no locals in scope)",
            "(bugzap)",
        },
    },
    .{
        // The other half of Phase 3: a thread list that is not a fiction, and
        // a selection that the inspection commands actually follow. The worker's
        // loop body is a single source line, so wherever it happens to be
        // frozen it reports the same location.
        .name = "threads are listed and can be selected",
        .program = .threads,
        .script =
        \\break threads.zig:41
        \\continue
        \\threads
        \\thread 2
        \\locals
        \\threads
        \\quit
        \\
        ,
        .expect = &.{
            "Launched <EXE> (pid PID).",
            "Type 'help' for commands.",
            "* stopped at loader entry 0xADDR (thread TID)",
            "(bugzap) breakpoint set at 0xADDR at threads.zig:41 in observe",
            "(bugzap) * breakpoint hit at 0xADDR (thread TID) at threads.zig:41 in observe",
            "     41 |     const second = @atomicLoad(u64, &counter, .monotonic);",
            "(bugzap) * #1 thread TID 0xADDR at threads.zig:41 in observe",
            "  #2 thread TID 0xADDR at threads.zig:28 in worker",
            "(bugzap) now on thread #2 (thread TID) at threads.zig:28 in worker",
            // The worker has no locals — the point is that `locals` answered
            // for the *selected* thread instead of the one that stopped.
            "(bugzap)   (no locals in scope)",
            // Same order, moved marker: the numbering must not shuffle when the
            // selection changes, or `thread 2` would mean something new every
            // time it is typed.
            "(bugzap)   #1 thread TID 0xADDR at threads.zig:41 in observe",
            "* #2 thread TID 0xADDR at threads.zig:28 in worker",
            "(bugzap)",
        },
    },
};

/// Where the debuggee's own writes start. Everything from here to the end of
/// the line is program output.
///
/// These have to be precise, not merely suggestive: `iteration ` also occurs in
/// the *source text* the debugger echoes for line 162
/// (`std.debug.print("iteration {d}: add = {d}\n", ...)`), and a loose match
/// chopped that listing in half. The real output is followed by a digit, the
/// source by `{`.
fn programOutputStart(line: []const u8) ?usize {
    if (std.mem.indexOf(u8, line, "[testee]")) |at| return at;
    if (std.mem.indexOf(u8, line, "[threads]")) |at| return at;
    // The two-image debuggee. Prefixed rather than bracketed because the
    // brackets are what the module suffix in a backtrace uses.
    if (std.mem.indexOf(u8, line, "host: ")) |at| return at;
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, line, search, "iteration ")) |at| {
        const after = at + "iteration ".len;
        if (after < line.len and std.ascii.isDigit(line[after])) return at;
        search = after;
    }
    return null;
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 9) {
        std.debug.print(
            "usage: integration <bugzap> <testee> <testee-release> <testee-threads>" ++
                " <testee-host> <testee-plugin.dll> <testee-waiter>\n",
            .{},
        );
        return 2;
    }
    const waiter_path = args[7];
    const debugger_path = args[1];
    const programs = .{
        .debug = args[2],
        .release = args[3],
        .threads = args[4],
        .host = args[5],
        // The one that does not stop on its own: it sleeps in a loop for twelve
        // seconds. That is what makes it the only debuggee that can show a
        // resume being interrupted rather than arriving somewhere.
        .waiter = args[7],
    };

    // The two-image debuggee finds its DLL through the environment, because the
    // build puts every artifact in its own cache directory and a relative name
    // would only work out of `zig-out`. Set on *this* process: the debugger
    // inherits it, and the debuggee inherits it from the debugger.
    setPluginPath(arena, args[6]) catch |err| {
        std.debug.print("could not publish the plugin path: {t}\n", .{err});
        return 2;
    };

    var failures: u32 = 0;
    var gaps: u32 = 0;
    for (cases) |case| {
        const program = switch (case.program) {
            .debug => programs.debug,
            .release => programs.release,
            .threads => programs.threads,
            .host => programs.host,
            .waiter => programs.waiter,
        };
        const raw = runSession(gpa, init.io, debugger_path, program, case.script) catch |err| {
            std.debug.print("FAIL  {s}\n      could not run: {t}\n", .{ case.name, err });
            failures += 1;
            continue;
        };
        defer gpa.free(raw);

        const actual = try normalise(gpa, raw, program);
        defer freeLines(gpa, actual);

        if (compare(case, actual, raw)) {
            if (case.known_gap) |why| {
                gaps += 1;
                std.debug.print("GAP   {s}\n      {s}\n", .{ case.name, why });
            } else {
                std.debug.print("ok    {s}\n", .{case.name});
            }
        } else {
            failures += 1;
            reportMismatch(case, actual, raw);
        }
    }

    var skips: u32 = 0;
    var mcp_passed: u32 = 0;
    for (mcp_cases) |case| {
        if (case.requires_avx512 and
            !std.Target.x86.featureSetHas(builtin.cpu.features, .avx512f))
        {
            std.debug.print("SKIP  {s}\n      this host has no AVX-512, so the native-CPU testee has no EVEX to pin\n", .{case.name});
            skips += 1;
            continue;
        }
        const program = switch (case.program) {
            .debug => programs.debug,
            .release => programs.release,
            .threads => programs.threads,
            .host => programs.host,
            .waiter => programs.waiter,
            .crasher => args[8],
        };
        if (runMcpCase(gpa, init.io, debugger_path, program, waiter_path, case)) |ok| {
            if (ok) {
                mcp_passed += 1;
                std.debug.print("ok    {s}\n", .{case.name});
            } else {
                failures += 1;
            }
        } else |err| {
            std.debug.print("FAIL  {s}\n      could not run: {t}\n", .{ case.name, err });
            failures += 1;
        }
    }

    for (dump_cases) |case| {
        if (runDumpCase(gpa, init.io, debugger_path, args[8], case)) |ok| {
            if (ok) std.debug.print("ok    {s}\n", .{case.name}) else failures += 1;
        } else |err| {
            std.debug.print("FAIL  {s}\n      could not run: {t}\n", .{ case.name, err });
            failures += 1;
        }
    }

    for (attach_cases) |case| {
        if (runAttachCase(gpa, init.io, debugger_path, waiter_path, case)) |ok| {
            if (ok) std.debug.print("ok    {s}\n", .{case.name}) else failures += 1;
        } else |err| {
            std.debug.print("FAIL  {s}\n      could not run: {t}\n", .{ case.name, err });
            failures += 1;
        }
    }

    for (dap_cases) |case| {
        const program = switch (case.program) {
            .debug => programs.debug,
            .release => programs.release,
            .threads => programs.threads,
            .host => programs.host,
            .waiter => programs.waiter,
        };
        if (runDapCase(gpa, init.io, debugger_path, program, case)) |ok| {
            if (ok) std.debug.print("ok    {s}\n", .{case.name}) else failures += 1;
        } else |err| {
            std.debug.print("FAIL  {s}\n      could not run: {t}\n", .{ case.name, err });
            failures += 1;
        }
    }

    // Skips are named in the summary, never folded into "passed": a case that
    // did not run has proven nothing, and a green line that hides one is the
    // silent cap this suite exists to forbid.
    if (skips > 0) {
        std.debug.print("\n{d} passed, {d} known gaps, {d} skipped, {d} failed\n", .{
            cases.len + mcp_cases.len + dap_cases.len + attach_cases.len + dump_cases.len - failures - gaps - skips,
            gaps,
            skips,
            failures,
        });
    } else {
        std.debug.print("\n{d} passed, {d} known gaps, {d} failed\n", .{
            cases.len + mcp_cases.len + dap_cases.len + attach_cases.len + dump_cases.len - failures - gaps,
            gaps,
            failures,
        });
    }
    return if (failures == 0) 0 else 1;
}

/// Drive the DAP surface. Same checking as the MCP runner; the difference is the
/// `Content-Length` framing on the way in, and that one case supplies its own.
fn runDapCase(
    gpa: std.mem.Allocator,
    io: std.Io,
    debugger_path: []const u8,
    program: []const u8,
    case: DapCase,
) !bool {
    var child = try std.process.spawn(io, .{
        .argv = &.{ debugger_path, "--dap" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    errdefer child.kill(io);

    // Armed before the first request, not after the last one: a case that
    // captures blocks on a read *while* it is still writing, so this is the only
    // thing that can end a chain waiting for a value that never comes.
    var watchdog: Watchdog = .{ .io = io, .handle = child.id };
    const guard = try std.Thread.spawn(.{}, Watchdog.run, .{&watchdog});

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var buf: [4096]u8 = undefined;
    var stdout = child.stdout.?.reader(io, &buf);
    var chain: Chain = .{ .gpa = gpa, .io = io, .out = &out, .reader = &stdout.interface };

    for (case.requests) |request| {
        const body = try expandMarkers(gpa, request, .{ .program = program }, &chain);
        defer gpa.free(body);
        // In a raw case, anything that is not itself JSON is written verbatim —
        // it *is* the framing under test. A JSON entry still gets a correct
        // header, because hand-counting one is a way to write a test that fails
        // for its own reasons: a length one byte short truncates the body and the
        // parse error looks exactly like the defect being checked for.
        if (case.raw and !std.mem.startsWith(u8, body, "{")) {
            try child.stdin.?.writeStreamingAll(io, body);
        } else {
            var header: [64]u8 = undefined;
            const framing = try std.fmt.bufPrint(&header, "Content-Length: {d}\r\n\r\n", .{body.len});
            try child.stdin.?.writeStreamingAll(io, framing);
            try child.stdin.?.writeStreamingAll(io, body);
        }
    }
    child.stdin.?.close(io);
    child.stdin = null;

    stdout.interface.appendRemaining(gpa, &out, .limited(16 * 1024 * 1024)) catch {};

    const term = try child.wait(io);
    watchdog.finished.store(true, .release);
    guard.join();
    if (watchdog.fired.load(.acquire)) return error.CaseTimedOut;

    return checkOutput(gpa, case.name, out.items, term, .{ .program = program }, &chain, case.expect, case.forbid);
}

/// Shared by both protocol runners: a non-zero exit means the surface died
/// instead of answering, then the ordered substrings, then the forbidden ones.
fn checkOutput(
    gpa: std.mem.Allocator,
    name: []const u8,
    output: []const u8,
    term: std.process.Child.Term,
    subst: Subst,
    chain: *Chain,
    expect: []const []const u8,
    forbid: []const []const u8,
) bool {
    var ok = true;
    switch (term) {
        .exited => |code| if (code != 0) {
            std.debug.print("FAIL  {s}\n      the server exited with code {d}\n", .{ name, code });
            ok = false;
        },
        else => {
            std.debug.print("FAIL  {s}\n      the server did not exit normally\n", .{name});
            ok = false;
        },
    }

    // Expectations take markers too, so a case can assert a *relation* between
    // two answers: that the address a step landed on is the return address the
    // backtrace reported, and not merely some address.
    var cursor: usize = 0;
    for (expect) |raw| {
        const needle = expandMarkers(gpa, raw, subst, chain) catch |err| {
            std.debug.print("FAIL  {s}\n      could not expand {s}: {t}\n", .{ name, raw, err });
            ok = false;
            continue;
        };
        defer gpa.free(needle);
        const at = std.mem.indexOfPos(u8, output, cursor, needle) orelse {
            std.debug.print("FAIL  {s}\n      missing (or out of order): {s}\n", .{ name, needle });
            ok = false;
            continue;
        };
        cursor = at + needle.len;
    }
    // What the surface actually said, when something did not match.
    //
    // ADDED BECAUSE ITS ABSENCE COST TIME: these cases used to report only "missing:
    // <needle>", with no way to see what came back instead — so a failure told you that
    // an assertion was wrong without any of what you need to work out why. The CLI cases
    // print want/got; these printed nothing. Bounded, because one case deliberately
    // sends two megabytes.
    if (!ok) {
        const limit = 4000;
        const shown = if (output.len > limit) output[output.len - limit ..] else output;
        std.debug.print("      --- last {d} bytes of output ---\n{s}\n      ---\n", .{
            shown.len,
            shown,
        });
    }
    for (forbid) |raw| {
        const needle = expandMarkers(gpa, raw, subst, chain) catch |err| {
            std.debug.print("FAIL  {s}\n      could not expand {s}: {t}\n", .{ name, raw, err });
            ok = false;
            continue;
        };
        defer gpa.free(needle);
        if (std.mem.indexOf(u8, output, needle) != null) {
            std.debug.print("FAIL  {s}\n      present and should not be: {s}\n", .{ name, needle });
            ok = false;
        }
    }
    return ok;
}

/// Drive the MCP surface over stdin/stdout and check the ordered substrings.
fn runMcpCase(
    gpa: std.mem.Allocator,
    io: std.Io,
    debugger_path: []const u8,
    program: []const u8,
    waiter_path: []const u8,
    case: McpCase,
) !bool {
    // A different path from the CLI's, so the two dump cases cannot collide if the
    // suite is ever run in parallel — and so a leftover from one is not silently
    // read by the other, which would be a test passing on the wrong file.
    const dump_path = "bugzap-integration-mcp.dmp";
    if (case.dump) {
        std.Io.Dir.cwd().deleteFile(io, dump_path) catch {};
    }
    defer if (case.dump) {
        std.Io.Dir.cwd().deleteFile(io, dump_path) catch {};
    };

    // For an attaching case the debuggee has to exist before the server does.
    // Declared out here so the checks after the session can still reach it.
    var waiter: ?std.process.Child = null;
    var waiter_out: std.ArrayList(u8) = .empty;
    defer waiter_out.deinit(gpa);
    var waiter_buf: [4096]u8 = undefined;
    var waiter_reader: ?std.Io.File.Reader = null;
    var pid: ?u32 = null;
    var released = false;
    if (case.attach) {
        var started = try std.process.spawn(io, .{
            .argv = &.{waiter_path},
            .stdin = .ignore,
            .stdout = .pipe,
            // The debuggee prints through `std.debug.print`, which is stderr.
            .stderr = .pipe,
        });
        // A stray debuggee holding a pid poisons the next run of the suite.
        errdefer if (!released) started.kill(io);
        waiter_reader = started.stderr.?.reader(io, &waiter_buf);
        pid = try waiterPid(gpa, &waiter_reader.?.interface, &waiter_out);
        waiter = started;
    }
    errdefer if (waiter) |*w| if (!released) w.kill(io);

    const subst: Subst = .{
        .program = program,
        .pid = pid,
        .dump = if (case.dump) dump_path else null,
    };

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var chain: Chain = .{ .gpa = gpa, .io = io, .out = &out, .reader = undefined };
    // Both batches accumulate into one transcript, so the ordered expectations
    // read across the pair and a `{AFTER:}` capture from the first session is
    // still available to the second.
    var last_term: std.process.Child.Term = .{ .exited = 0 };

    for ([_][]const []const u8{ case.requests, case.second }) |batch| {
        if (batch.len == 0) continue;
        var child = try std.process.spawn(io, .{
            .argv = &.{ debugger_path, "--mcp" },
            .stdin = .pipe,
            .stdout = .pipe,
            // The protocol is on stdout here, so stderr can go its own way. It is
            // where a panic would land, and the exit code catches that.
            .stderr = .ignore,
        });
        errdefer child.kill(io);

        // See `runDapCase`: armed before the requests, because a capture reads
        // while the case is still writing.
        var watchdog: Watchdog = .{ .io = io, .handle = child.id };
        const guard = try std.Thread.spawn(.{}, Watchdog.run, .{&watchdog});

        var buf: [4096]u8 = undefined;
        var stdout = child.stdout.?.reader(io, &buf);
        chain.reader = &stdout.interface;
        chain.ended = false;

        for (batch) |request| {
            const line = try expandMarkers(gpa, request, subst, &chain);
            defer gpa.free(line);
            try child.stdin.?.writeStreamingAll(io, line);
            try child.stdin.?.writeStreamingAll(io, "\n");
        }
        child.stdin.?.close(io);
        child.stdin = null;

        stdout.interface.appendRemaining(gpa, &out, .limited(16 * 1024 * 1024)) catch {};

        // Waited on with the watchdog still armed — see the note in `runSession`.
        last_term = try child.wait(io);
        watchdog.finished.store(true, .release);
        guard.join();
        if (watchdog.fired.load(.acquire)) return error.CaseTimedOut;
        // The buffer this chain reads through dies with the loop iteration.
        chain.ended = true;
    }

    var ok = checkOutput(gpa, case.name, out.items, last_term, subst, &chain, case.expect, case.forbid);

    // The same assertion `runAttachCase` makes, and for the same reason: only the
    // debuggee finishing on its own proves the server did not kill what it
    // attached to. Reading to end-of-file is the wait.
    if (waiter) |*w| {
        released = true;
        waiter_reader.?.interface.appendRemaining(gpa, &waiter_out, .limited(1024 * 1024)) catch {};
        _ = w.wait(io) catch {};
        for (case.expect_after) |needle| {
            if (std.mem.indexOf(u8, waiter_out.items, needle) == null) {
                std.debug.print(
                    "FAIL  {s}\n      the debuggee never printed: {s}\n" ++
                        "      (it did not survive the MCP session)\n",
                    .{ case.name, needle },
                );
                ok = false;
            }
        }
    }
    return ok;
}

/// Reads a protocol surface incrementally so a later request can use a value
/// from an earlier response.
///
/// Everything that needs a *real* address or a *real* thread id was untestable
/// without this: the cases could only send values they made up, and the
/// interesting states are the ones reached with values only the debugger knows.
///
/// It reads on demand rather than after every request, and that is deliberate:
/// a notification gets no reply at all, so a runner that blocked for one
/// response per request would hang on the first one. Here the *capture* drives
/// the reading — bytes are pulled only while a marker is still unsatisfied.
const Chain = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Everything received so far. The runner keeps checking this after the
    /// requests are done, so captures and expectations read the same buffer.
    out: *std.ArrayList(u8),
    reader: *std.Io.Reader,
    ended: bool = false,
    /// A captured value is copied out, because appending to `out` moves it.
    scratch: [64]u8 = undefined,

    /// Pull whatever the surface has produced, blocking for at least one byte.
    /// False once the pipe is done, which is what stops `after` looping.
    fn more(self: *Chain) bool {
        if (self.ended) return false;
        const chunk = self.reader.peekGreedy(1) catch {
            self.ended = true;
            return false;
        };
        self.out.appendSlice(self.gpa, chunk) catch {
            self.ended = true;
            return false;
        };
        self.reader.toss(chunk.len);
        return true;
    }

    /// The token that follows the *last* occurrence of `literal` — the most
    /// recent response wins, which is what chaining means. Reads more input
    /// while the literal has not shown up yet.
    fn after(self: *Chain, literal: []const u8) ![]const u8 {
        const at = while (true) {
            if (std.mem.lastIndexOf(u8, self.out.items, literal)) |at| break at;
            if (!self.more()) return error.CaptureNotFound;
        };
        const rest = self.out.items[at + literal.len ..];
        var len: usize = 0;
        // Stops at anything that ends a value in either a JSON response or the
        // plain text inside one: the `\` catches an escaped newline, which is how
        // a line break arrives in a JSON string.
        while (len < rest.len and len < self.scratch.len) : (len += 1) {
            switch (rest[len]) {
                ' ', '\t', '\r', '\n', '"', ',', ')', '}', '\\', '|', ';' => break,
                else => {},
            }
        }
        if (len == 0) return error.CaptureEmpty;
        @memcpy(self.scratch[0..len], rest[0..len]);
        return self.scratch[0..len];
    }
};

/// `{PROGRAM}` becomes the artifact path with backslashes escaped for JSON, and
/// `{HUGE}` becomes two megabytes of filler — more than the server's read
/// buffer, which is the point of it.
///
/// With a `chain`, `{AFTER:literal}` becomes the token following the last
/// occurrence of `literal` in what the surface has answered so far — a real
/// address out of a backtrace, a real thread id out of a thread list.
///
/// `{PID}` and `{DUMP}` come from `Subst`, and are the two values a case cannot
/// write down: a pid only exists once the harness has started a process, and the
/// dump path belongs to the runner that has to delete it afterwards.
fn expandMarkers(
    gpa: std.mem.Allocator,
    text: []const u8,
    subst: Subst,
    chain: ?*Chain,
) ![]u8 {
    const program = subst.program;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var rest = text;
    while (rest.len > 0) {
        if (std.mem.startsWith(u8, rest, "{PROGRAM}")) {
            for (program) |c| {
                if (c == '\\') try out.append(gpa, '\\');
                try out.append(gpa, c);
            }
            rest = rest["{PROGRAM}".len..];
            continue;
        }
        // A pid the harness read out of a running debuggee, and the path the
        // runner will delete. A case that asks for one it was not given fails by
        // name: expanding to a plausible pid would attach to whatever happens to
        // own that number, which is the worst available outcome.
        if (std.mem.startsWith(u8, rest, "{PID}")) {
            const pid = subst.pid orelse return error.NoPidForCase;
            try out.print(gpa, "{d}", .{pid});
            rest = rest["{PID}".len..];
            continue;
        }
        if (std.mem.startsWith(u8, rest, "{DUMP}")) {
            const dump = subst.dump orelse return error.NoDumpPathForCase;
            for (dump) |c| {
                if (c == '\\') try out.append(gpa, '\\');
                try out.append(gpa, c);
            }
            rest = rest["{DUMP}".len..];
            continue;
        }
        if (std.mem.startsWith(u8, rest, "{HUGE}")) {
            try out.appendNTimes(gpa, 'x', 2 * 1024 * 1024);
            rest = rest["{HUGE}".len..];
            continue;
        }
        // The debuggee's source, which is what a DAP client puts in
        // `setBreakpoints`. Derived from the artifact's own name so it follows
        // the program the case selected.
        if (std.mem.startsWith(u8, rest, "{SOURCE}")) {
            const stem = std.fs.path.stem(std.fs.path.basename(program));
            const file = if (std.mem.eql(u8, stem, "testee-threads"))
                "threads.zig"
            else if (std.mem.eql(u8, stem, "testee-waiter"))
                "waiter.zig"
            else
                "main.zig";
            for ("testee/") |c| try out.append(gpa, c);
            for (file) |c| try out.append(gpa, c);
            rest = rest["{SOURCE}".len..];
            continue;
        }
        if (std.mem.startsWith(u8, rest, "{AFTER:")) {
            const end = std.mem.indexOfScalarPos(u8, rest, "{AFTER:".len, '}') orelse
                return error.UnterminatedCapture;
            const literal = rest["{AFTER:".len..end];
            const c = chain orelse return error.CaptureWithoutChain;
            try out.appendSlice(gpa, try c.after(literal));
            rest = rest[end + 1 ..];
            continue;
        }
        // Enough to overflow the CLI's 1 KiB line buffer without writing two
        // megabytes through a pipe for no reason.
        if (std.mem.startsWith(u8, rest, "{LONGLINE}")) {
            try out.appendNTimes(gpa, 'x', 5000);
            rest = rest["{LONGLINE}".len..];
            continue;
        }
        try out.append(gpa, rest[0]);
        rest = rest[1..];
    }
    return out.toOwnedSlice(gpa);
}

/// Start the debuggee, attach to it, and check that it outlives the session.
///
/// The pid comes from the debuggee's own first line rather than from the spawn
/// result, deliberately: it proves the process reached its own code before we
/// attached, which is the state this is about. Reading it also synchronises the
/// two — attaching to a process that has not started running yet would be testing
/// something else.
/// Block until the debuggee announces its own pid, and return it.
///
/// WHY ITS OWN LINE AND NOT THE SPAWN RESULT: the pid from the spawn exists
/// before the program does. Reading it out of the debuggee's own output proves it
/// reached its own code, which is the state an attach test is about — and it
/// synchronises the two processes, so nothing attaches to a program that has not
/// started running yet.
fn waiterPid(gpa: std.mem.Allocator, reader: *std.Io.Reader, out: *std.ArrayList(u8)) !u32 {
    while (true) {
        const chunk = reader.peekGreedy(1) catch return error.DebuggeeSaidNothing;
        try out.appendSlice(gpa, chunk);
        reader.toss(chunk.len);
        if (std.mem.indexOf(u8, out.items, "waiter: pid ")) |at| {
            const rest = out.items[at + "waiter: pid ".len ..];
            const end = std.mem.indexOfAny(u8, rest, " \r\n") orelse continue;
            return std.fmt.parseInt(u32, rest[0..end], 10);
        }
    }
}

fn runAttachCase(
    gpa: std.mem.Allocator,
    io: std.Io,
    debugger_path: []const u8,
    waiter_path: []const u8,
    case: AttachCase,
) !bool {
    var waiter = try std.process.spawn(io, .{
        .argv = &.{waiter_path},
        .stdin = .ignore,
        .stdout = .pipe,
        // The debuggee prints through `std.debug.print`, which is stderr.
        .stderr = .pipe,
    });
    // If anything below fails, the debuggee must not be left running: a stray
    // process holding a pid poisons the next run of the suite.
    var attached = false;
    errdefer if (!attached) waiter.kill(io);

    var guard: Watchdog = .{ .io = io, .handle = waiter.id };
    const guard_thread = try std.Thread.spawn(.{}, Watchdog.run, .{&guard});
    defer {
        guard.finished.store(true, .release);
        guard_thread.join();
    }

    var waiter_out: std.ArrayList(u8) = .empty;
    defer waiter_out.deinit(gpa);
    var waiter_buf: [4096]u8 = undefined;
    var waiter_reader = waiter.stderr.?.reader(io, &waiter_buf);

    // Wait for the announcement, then take the pid out of it.
    const pid = try waiterPid(gpa, &waiter_reader.interface, &waiter_out);

    var pid_text: [16]u8 = undefined;
    const pid_arg = try std.fmt.bufPrint(&pid_text, "{d}", .{pid});

    var session = try std.process.spawn(io, .{
        .argv = &.{ debugger_path, "--attach", pid_arg },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .pipe,
    });
    errdefer session.kill(io);

    var session_guard: Watchdog = .{ .io = io, .handle = session.id };
    const session_thread = try std.Thread.spawn(.{}, Watchdog.run, .{&session_guard});

    try session.stdin.?.writeStreamingAll(io, case.script);
    session.stdin.?.close(io);
    session.stdin = null;

    var transcript: std.ArrayList(u8) = .empty;
    defer transcript.deinit(gpa);
    var session_buf: [4096]u8 = undefined;
    var session_reader = session.stderr.?.reader(io, &session_buf);
    session_reader.interface.appendRemaining(gpa, &transcript, .limited(4 * 1024 * 1024)) catch {};

    const term = try session.wait(io);
    session_guard.finished.store(true, .release);
    session_thread.join();
    if (session_guard.fired.load(.acquire)) return error.CaseTimedOut;
    attached = true;

    var chain: Chain = .{
        .gpa = gpa,
        .io = io,
        .out = &transcript,
        .reader = &session_reader.interface,
        .ended = true,
    };
    var ok = checkOutput(gpa, case.name, transcript.items, term, .{ .program = waiter_path, .pid = pid }, &chain, case.expect, case.forbid);

    // Now the part no other case can check: what the debuggee does once nobody is
    // debugging it. Reading to end-of-file means waiting for it to exit on its
    // own, which is the assertion.
    waiter_reader.interface.appendRemaining(gpa, &waiter_out, .limited(1024 * 1024)) catch {};
    _ = waiter.wait(io) catch {};
    for (case.expect_after) |needle| {
        if (std.mem.indexOf(u8, waiter_out.items, needle) == null) {
            std.debug.print(
                "FAIL  {s}\n      the debuggee never printed: {s}\n" ++
                    "      (it did not survive the debug session)\n",
                .{ case.name, needle },
            );
            ok = false;
        }
    }
    return ok;
}

/// Crash a program into a dump, then open the dump.
///
/// The file is written next to wherever the suite runs and deleted afterwards. A
/// full-memory dump of a trivial program is some fifteen megabytes; leaving those
/// around would be a slow leak in a test suite.
fn runDumpCase(
    gpa: std.mem.Allocator,
    io: std.Io,
    debugger_path: []const u8,
    crasher_path: []const u8,
    case: DumpCase,
) !bool {
    const dump_path = "bugzap-integration.dmp";
    std.Io.Dir.cwd().deleteFile(io, dump_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, dump_path) catch {};

    const write_script = try replaceMarker(gpa, case.write_script, "{DUMP}", dump_path);
    defer gpa.free(write_script);

    const crash_transcript = try runSession(gpa, io, debugger_path, crasher_path, write_script);
    defer gpa.free(crash_transcript);

    var ok = true;
    var cursor: usize = 0;
    for (case.expect_write) |needle| {
        const at = std.mem.indexOfPos(u8, crash_transcript, cursor, needle) orelse {
            std.debug.print(
                "FAIL  {s}\n      the crashing session never said: {s}\n",
                .{ case.name, needle },
            );
            ok = false;
            continue;
        };
        cursor = at + needle.len;
    }

    // The second session gets the dump path where a program path would go, which
    // is the only difference between reading a corpse and debugging a process.
    var child = try std.process.spawn(io, .{
        .argv = &.{ debugger_path, "--open", dump_path },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .pipe,
    });
    errdefer child.kill(io);

    var watchdog: Watchdog = .{ .io = io, .handle = child.id };
    const guard = try std.Thread.spawn(.{}, Watchdog.run, .{&watchdog});

    try child.stdin.?.writeStreamingAll(io, case.read_script);
    child.stdin.?.close(io);
    child.stdin = null;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var buf: [4096]u8 = undefined;
    var reader = child.stderr.?.reader(io, &buf);
    reader.interface.appendRemaining(gpa, &out, .limited(4 * 1024 * 1024)) catch {};

    const term = try child.wait(io);
    watchdog.finished.store(true, .release);
    guard.join();
    if (watchdog.fired.load(.acquire)) return error.CaseTimedOut;

    var chain: Chain = .{
        .gpa = gpa,
        .io = io,
        .out = &out,
        .reader = &reader.interface,
        .ended = true,
    };
    if (!checkOutput(
        gpa,
        case.name,
        out.items,
        term,
        .{ .program = dump_path, .dump = dump_path },
        &chain,
        case.expect_read,
        case.forbid_read,
    )) ok = false;
    return ok;
}

fn replaceMarker(
    gpa: std.mem.Allocator,
    text: []const u8,
    marker: []const u8,
    with: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var rest = text;
    while (std.mem.indexOf(u8, rest, marker)) |at| {
        try out.appendSlice(gpa, rest[0..at]);
        try out.appendSlice(gpa, with);
        rest = rest[at + marker.len ..];
    }
    try out.appendSlice(gpa, rest);
    return out.toOwnedSlice(gpa);
}

/// Publish the DLL's path so the two-image debuggee can find it.
///
/// `SetEnvironmentVariableW` on our own process rather than a per-child
/// environment block: `CreateProcessW` inherits the parent environment when it is
/// passed null, which is what the debugger does, so one call covers the whole
/// chain — harness → debugger → debuggee.
fn setPluginPath(gpa: std.mem.Allocator, path: []const u8) !void {
    const name = std.unicode.wtf8ToWtf16LeStringLiteral("BUGZAP_PLUGIN");
    const value = try std.unicode.wtf8ToWtf16LeAllocZ(gpa, path);
    defer gpa.free(value);
    if (SetEnvironmentVariableW(name, value.ptr) == .FALSE) return error.SetEnvironmentFailed;
}

extern "kernel32" fn SetEnvironmentVariableW(
    lpName: [*:0]const u16,
    lpValue: ?[*:0]const u16,
) callconv(.winapi) std.os.windows.BOOL;

/// How long a single case may take before the harness gives up on it. Generous:
/// the threading case single-steps tens of thousands of instructions.
const case_timeout_ms: u64 = 120_000;

/// Kills the debugger if a case stops making progress.
///
/// This is not paranoia. Some of these cases fail by *hanging* rather than by
/// mismatching — leave a thread suspended after a step and the debuggee's
/// `join` never returns, so nothing is ever printed and the suite waits
/// forever. That has happened twice before in this project with other missing
/// caps. A hang that turns into a FAIL is a test; a hang that stays a hang is a
/// broken build server.
///
/// It terminates through a snapshot of the process handle rather than through
/// `Child.kill`, so it never touches state the main thread is using.
const Watchdog = struct {
    io: std.Io,
    handle: ?std.process.Child.Id,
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
        // Killing the debugger closes its end of the pipe, so the blocked read
        // in `runSession` sees end-of-file and the case reports a mismatch.
        if (self.handle) |handle| _ = TerminateProcess(handle, 1);
    }
};

extern "kernel32" fn TerminateProcess(
    hProcess: std.os.windows.HANDLE,
    uExitCode: std.os.windows.UINT,
) callconv(.winapi) std.os.windows.BOOL;

/// Feed `script` to the debugger on stdin and collect everything it prints.
fn runSession(
    gpa: std.mem.Allocator,
    io: std.Io,
    debugger_path: []const u8,
    program: []const u8,
    script: []const u8,
) ![]u8 {
    // ONE pipe on purpose. In CLI mode the debugger prints everything through
    // `std.debug.print`, which goes to stderr, and the debuggee inherits the
    // same handle. Piping both streams and draining them one after the other
    // would deadlock the moment the second one filled its buffer while we sat
    // blocked on the first.
    var child = try std.process.spawn(io, .{
        .argv = &.{ debugger_path, program },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .pipe,
    });
    errdefer child.kill(io);

    // The whole script goes in at once and stdin is closed: the REPL runs the
    // commands in order and exits at `quit`. Nothing here needs to interact.
    // No chain: the CLI script goes in as one block, so there is nothing to
    // capture from. The protocol runners are where `{AFTER:...}` works.
    const expanded = try expandMarkers(gpa, script, .{ .program = program }, null);
    defer gpa.free(expanded);
    try child.stdin.?.writeStreamingAll(io, expanded);
    child.stdin.?.close(io);
    child.stdin = null;

    var watchdog: Watchdog = .{ .io = io, .handle = child.id };
    const guard = try std.Thread.spawn(.{}, Watchdog.run, .{&watchdog});

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var buf: [4096]u8 = undefined;
    var reader = child.stderr.?.reader(io, &buf);
    reader.interface.appendRemaining(gpa, &out, .limited(4 * 1024 * 1024)) catch {};

    // The watchdog stays armed across `wait`, and that ordering is the whole
    // point of it.
    //
    // It used to be disarmed here, before waiting — which quietly gave back the
    // guarantee this exists for. A debuggee spinning and flooding stderr fills
    // the 4 MiB read limit in seconds, so `appendRemaining` gives up while the
    // child is still alive; with the watchdog already stopped, `wait` then
    // blocked forever and the suite hung with no timeout at all. Found the hard
    // way: two mutation runs died to it.
    _ = try child.wait(io);
    watchdog.finished.store(true, .release);
    guard.join();
    if (watchdog.fired.load(.acquire)) return error.CaseTimedOut;
    return out.toOwnedSlice(gpa);
}

fn freeLines(gpa: std.mem.Allocator, lines: [][]u8) void {
    for (lines) |line| gpa.free(line);
    gpa.free(lines);
}

/// Strip everything that legitimately varies between runs, and cut out the
/// debuggee's own writes.
fn normalise(gpa: std.mem.Allocator, raw: []const u8, program: []const u8) ![][]u8 {
    var lines: std.ArrayList([]u8) = .empty;
    errdefer {
        for (lines.items) |line| gpa.free(line);
        lines.deinit(gpa);
    }

    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |raw_line| {
        var line = std.mem.trimEnd(u8, raw_line, "\r");

        // Program output runs to the end of the line, wherever it starts.
        if (programOutputStart(line)) |at| line = line[0..at];
        line = std.mem.trimEnd(u8, line, " \t");
        if (line.len == 0) continue;

        var buffer: std.ArrayList(u8) = .empty;
        errdefer buffer.deinit(gpa);

        // The launch line carries an absolute path that differs per machine.
        if (std.mem.startsWith(u8, line, "Launched ") and
            std.mem.indexOf(u8, line, program) != null)
        {
            try buffer.appendSlice(gpa, "Launched <EXE> ");
            const paren = std.mem.indexOfScalar(u8, line, '(') orelse line.len;
            line = line[paren..];
        }

        var i: usize = 0;
        while (i < line.len) {
            if (matchHexAddress(line[i..])) |len| {
                try buffer.appendSlice(gpa, "0xADDR");
                i += len;
                continue;
            }
            if (matchLabelledNumber(line[i..], "thread ")) |len| {
                try buffer.appendSlice(gpa, "thread TID");
                i += len;
                continue;
            }
            if (matchLabelledNumber(line[i..], "pid ")) |len| {
                try buffer.appendSlice(gpa, "pid PID");
                i += len;
                continue;
            }
            // The compiler's counter for anonymous instantiations: it moves with
            // the number of generic instantiations in the *whole* compilation,
            // which differs across std versions and even CPUs (a machine without
            // AVX-512 instantiates different std code paths). The name before
            // the suffix stays — that part is the debugger's answer.
            if (matchLabelledNumber(line[i..], "__anon_")) |len| {
                try buffer.appendSlice(gpa, "__anon_N");
                i += len;
                continue;
            }
            try buffer.append(gpa, line[i]);
            i += 1;
        }
        try lines.append(gpa, try buffer.toOwnedSlice(gpa));
    }
    return lines.toOwnedSlice(gpa);
}

/// Length of a `0x`-prefixed run of at least 6 hex digits, or null. Six keeps
/// short literals that are part of the expected text (like `0x7`) intact, while
/// catching every real address.
fn matchHexAddress(text: []const u8) ?usize {
    if (!std.mem.startsWith(u8, text, "0x")) return null;
    var n: usize = 2;
    while (n < text.len and std.ascii.isHex(text[n])) n += 1;
    return if (n - 2 >= 6) n else null;
}

fn matchLabelledNumber(text: []const u8, label: []const u8) ?usize {
    if (!std.mem.startsWith(u8, text, label)) return null;
    var n: usize = label.len;
    while (n < text.len and std.ascii.isDigit(text[n])) n += 1;
    return if (n > label.len) n else null;
}

fn compare(case: Case, actual: [][]u8, raw: []const u8) bool {
    if (actual.len != case.expect.len) return false;
    for (case.expect, actual) |want, got| {
        if (!std.mem.eql(u8, want, got)) return false;
    }
    for (case.expect_program_output) |needle| {
        if (std.mem.indexOf(u8, raw, needle) == null) return false;
    }
    return true;
}

fn reportMismatch(case: Case, actual: [][]u8, raw: []const u8) void {
    std.debug.print("FAIL  {s}\n", .{case.name});
    if (case.known_gap) |why| {
        std.debug.print("      this case pins a known gap: {s}\n", .{why});
        std.debug.print("      if the behaviour improved, update the expectation deliberately.\n", .{});
    }
    const rows = @max(case.expect.len, actual.len);
    var i: usize = 0;
    while (i < rows) : (i += 1) {
        const want: ?[]const u8 = if (i < case.expect.len) case.expect[i] else null;
        const got: ?[]const u8 = if (i < actual.len) actual[i] else null;
        const same = want != null and got != null and std.mem.eql(u8, want.?, got.?);
        if (same) continue;
        std.debug.print("      line {d}\n        want: {s}\n        got:  {s}\n", .{
            i + 1,
            want orelse "<missing>",
            got orelse "<missing>",
        });
    }
    for (case.expect_program_output) |needle| {
        if (std.mem.indexOf(u8, raw, needle) == null)
            std.debug.print("      program output missing: {s}\n", .{needle});
    }
}
