# Gap-closing plan

Derived from the audit of the current state (4,528 lines, Windows x64, PDB/CodeView).
Goal: go from *correct educational prototype* to *Zig debugger usable daily*,
without losing the real advantage that already exists (Zig value rendering + MCP surface).

The phases are ordered by **return / cost**, not by difficulty. Each one is
deliverable separately and leaves the tree compiling.

## Status

| Phase | Status |
|---|---|
| 0.0 Test harness | ✅ done — it was broken, no test was running |
| 0.1 Unit tests for leaf functions | ✅ done — 22 tests, 7 bugs fixed (4 crashes) |
| 0.1b Extend `testee/` with hostile types | ✅ done |
| 0.1c·1 Tests for `Value.format` (+ `Types.forTesting`) | ✅ done — 15 tests |
| 0.1c·3 Tests for the lookups (+ `Symbols.forTesting`) | ✅ done — 11 tests, unblocks Phase 1 |
| 0.1c·2 `Types` with malformed TPI | ✅ done — 10 tests, 4 bugs (2 stack overflows) |
| 0.1c·4 `Type.size` per variant | ✅ done |
| 0.2 End-to-end integration test | ✅ done — `zig build integration`, 4 cases + 2 gaps pinned |
| 0.3 Concrete bugs from the audit | ✅ done — all 5, plus 2 found along the way |
| 1 Indexes: remove the O(n)s | ✅ done — ×15 in `functionForAddress`, ×385 in `addressForLine` |
| 2 Real unwinding via `.pdata` | ✅ done — `bt` and `finish` correct without frame pointer |
| 3 Multithreading | ✅ done — stop-the-world when stepping, selectable thread |
| 4.1 Hardware watchpoints | ✅ done — Dr0–Dr3, replicated per thread |
| 5 Expression evaluator | ✅ done — `Expr.zig`, and globals in the .pdb |
| 4.2 Conditions, hit counts, logpoints | ✅ done |
| 6 Multiple modules | ✅ done — image registry, DLL symbols, per-frame unwind |
| 7 Attach and detach | ✅ done — `--attach <pid>`, `detach`, and the debuggee survives |
| 7b Post-mortem (minidumps) | ✅ done — `--open`, and `Target` moves to runtime dispatch |
| 8 Inline frames | ✅ done — multi-location breakpoints and marked frames |
| 9a Linux: ptrace backend | ✅ done — launches, stops, inspects and writes; runs in WSL |
| 9b Linux: DWARF symbols | ✅ done — names, lines, `bt`, locals, types, `print` and **inline frames**; loclists are missing |

| Brute-force hardening | ✅ done — 13 defects, 11 in the machine surfaces |
| End-to-end coverage of MCP and DAP | ✅ done — 14 MCP cases, 5 DAP, and the harness chains responses |
| **Looking at a frame other than 0** | ✅ done — `frame <n>`, the DAP honors `frameId`, and an inlinee's locals are its own |
| **Interrupting a running program** | ✅ done — ^C in the CLI, `pause` in the DAP, and a timeout in the MCP |
| **Writing, not just reading** | ✅ done — variables, registers and raw memory, refusing rather than truncating |
| **The DAP stops being a thin slice** | ✅ done — expanding values, `attach`, `modules` |
| **Locals that live in a register** | ✅ done — the value, not `<held in a register>`; and conditions on them |
| Debugger-expert audit: 6 concrete defects | ✅ done — write-up in git history |

`zig build test` → green. `zig build integration` → green, with exactly one pinned
gap and 0 failures; the cases run through the CLI, MCP and DAP, and include one
attach and one post-mortem.
`zig build bench` → the Phase 1 measurement. `zig build check-linux` → the core compiles
without Windows.

And on Linux, actually running: `zig build linux` cross-builds the artifacts, and in WSL
`test-linux` → green and `integration` → green (1 gap). **Phases 0–9 complete**,
with one named hole in 9b: the location lists.

## What remains pending

This is the work list. Almost nothing here comes from the original plan: these are things
that appeared **while doing** the phases, which is why they are annotated with what makes
them matter and with what is needed to close them. Points 17–28 are the ones added by
the "what's missing to be state of the art" review, and those genuinely are capabilities
that were never planned.

The struck-through ones are closed and are kept with the pointer to where they are
explained, because the reasoning for why they mattered remains the best description of
what was fixed.

### The order: Windows to 100% first

**An explicit decision of this review, and it changes the previous order.** Before, the list
said "next up is point 10, Linux core files". Not anymore: Linux is the *secondary*
platform, and adding new capability to it while Windows has gaps leaves two
platforms half-done instead of one finished. Windows is where the complete symbols,
the inline frames, the register locals and the three surfaces are, so it is
the one that can truly be closed, and a finished platform is what can be shown,
used daily, and defended.

Rule while this lasts: **nothing that only benefits Linux goes in until W1–W4 are closed.**
What is common to both platforms (the evaluator, the formatters, the command
vocabulary, the DAP) counts as Windows and falls on the good side of the rule.

| Phase | Content | Points | Why in this order |
|---|---|---|---|
| **W0 ✅** | Verification debt | 4, 5 | It goes first by track record, not by preference: the brute-force session found **eleven** of thirteen defects precisely on the machine surfaces, and there are five MCP tools without a single case. Adding capability on top of unverified surface is how defects accumulate that later cost ten times more |
| **W1 ✅** | What a GDB user types by reflex | 17, 18 | `until`, `tbreak`, `up`/`down`, `advance`, `x/16xw`, `find`. Hours of work each, and they are the difference between "a debugger" and "the debugger I already know how to use". No design risk |
| **W2 ✅** | Zig type formatters | 19 | **The biggest perception improvement per line of code, and the product's differentiator.** An `ArrayList` that looks like a list and not like `{items, capacity}`. It is the only thing on this list that no generic debugger does well |
| **W3** | The named Windows gaps | ~~15~~ ✅, ~~16~~ ✅, 20, 21, 33 | ~~XMM and the FP state~~ done — see "W3: XMM". ~~The SSE/AVX mnemonics~~ done, and it turned out to include VEX and EVEX in full because this machine emits AVX-512 — see row 16. Remaining: exception catchpoints by code, following child processes, and TLS (33, split from 15 when it was closed) |
| **W4** | The DAP up to the editor's level | 22 | Data breakpoints, exception breakpoints, completions, `setInstructionBreakpoints`. VS Code already offers those buttons; today they do nothing |
| **W5** | Production, not `testee` | 23, 24 | A stripped PE with its `.pdb` next to it and a symbol server with cache; and measuring startup latency on a large binary before deferred loading becomes a redesign |
| — | *Here Windows is at 100%* | | Criterion below |
| **L1** | Linux parity | 12, 13, 14, 11 | Loclists and rnglists (same parser, they go together), `DW_AT_linkage_name`, and `DW_AT_decl_line`. 12 before 10: without loclists, `locals` in an optimized build shows almost nothing, and that gets proven in the first minute |
| **L2** | Post-mortem on Linux | 10 | A field crash on Linux. It remains the biggest absent product capability — but after Windows, not before |
| **X** | Strategic decisions, not increments | 25, 26, 27, 28 | Calling functions in the debuggee, ARM64, checkpoints/reverse, remote protocol. Each is a phase the size of phase 9. They are not started without deciding them |

| # | Pending | Why it matters | What is needed |
|---|---|---|---|
| ~~1~~ | ~~**Selecting a frame**~~ | ✅ done | |
| ~~2~~ | ~~**The DAP ignores `frameId`**~~ | ✅ done | |
| ~~3~~ | ~~**Locals of an inlined function**~~ | ✅ done | |
| ~~4~~ | ~~**Five MCP tools without any case**~~ | ✅ done — see "W0: the verification debt" | |
| ~~5~~ | ~~**`unload_dll` only has a unit test**~~ | ✅ done — see "W0: the verification debt" | |
| ~~6~~ | ~~**Epilogues in unwinding**~~ | ✅ done — it needed the length decoder, and it exists (write-up in git history) | |
| 7 | **`break add` in release is still in `known_gap`** (Windows) | And for a known reason: LLVM did not emit `S_INLINESITE` for that function, so no registered copy exists to point at. The debugger cannot invent a location the compiler never described | Nothing, on the debugger's side. It is a limitation of the debug information, and the case says so |
| ~~8~~ | ~~**The DAP does not expose modules or mark inline frames**~~ | ✅ done — see "The DAP stops being a thin slice" | |
| ~~9~~ | ~~**Resuming blocks without a limit**~~ | ✅ done — see "Interrupting a running program" | |
| 10 | **Reading Linux core files** | The equivalent of a minidump, and the biggest missing product capability: a field crash on Linux cannot be opened today. `Target` already dispatches at runtime, so it would be a fourth target type, not a special case | An ELF core parser (`NT_PRSTATUS` for registers, the `PT_LOAD`s for memory) |
| 11 | **An uninitialized local prints as if it had a value** | Stopping at `main.zig:123`, `locals` shows `list` with 87 elements of garbage. One half is closed — see "The range gaps" — and the other **is not fixable from a `.pdb`**: CodeView does not record the declaration line | On Windows, nothing. On Linux **it is already possible and not done**: DWARF carries `DW_AT_decl_line` and the DIE walk does not read it. This used to say "it closes itself when the phase 9 backend exists"; the phase exists and the point is still open, which is different |
| 12 | **DWARF location lists** | A variable whose `DW_AT_location` is a loclist is **omitted**. In an optimized build that is most of the locals, so on Linux `locals` shows considerably less than the file says. Omitting is honest, and it is less | Read `.debug_loclists` (DWARF 5) and `.debug_loc`, and keep the entry that covers the pc. The `Symbols.Local` model already has `valid_from`/`valid_to`, so there is somewhere to put it |
| 13 | **28% of Linux inline sites are omitted** | The ones that describe their extent with `DW_AT_ranges` instead of `low_pc`/`high_pc`. Measured: 3418 of 12398. They are counted in `Diagnostics.inline_sites_skipped` | Read `.debug_rnglists`, which is the same format work as point 12 and should be done at once |
| 14 | **`break add` is ambiguous on Linux** | Different from point 7: here the problem is that DWARF gives the **short** name, so it collides with compiler_rt's `add`. It is the *known gap* of the Linux suite, and a daily friction | `DW_AT_linkage_name` carries `main.add`, and `addressForFunction` already matches by suffix at a dot boundary — so `break main.add` would start working. **It does not close the gap**: `main.add` and `compiler_rt.add` still both end in `.add` |
| ~~15~~ | ~~**XMM is not reachable**~~ | ✅ done — see "W3: XMM". The bit was literal: `CONTEXT_FULL` requested `0x4` (SEGMENTS) where amd64 puts the FP state at `0x8`, so every XMM came back as zero — which renders as a perfectly believable `0.0`. Now `Registers.xmm` is `?[16]u128`, all three backends fill it (live, minidump with flag validation, Linux stays null and is an L pending item), and the per-frame trust decision was resolved with the null: `registersFrom` does **not** carry over the live thread's XMM, and `xmmBytes` refuses without a bank. Measured: `ratio: f64 = <not available>` → `ratio: f64 = 0.375`, with arithmetic (`ratio * 8.0 = 3`) and therefore breakpoint conditions. The case that "did not appear" did exist: two stops after the first, at the second location of `break inspectMe` | The **TLS variables** were mixed into this point and remain pending: they are another mechanism (TEB/`fs_base`, not the CONTEXT) — now point 33 |
| ~~16~~ | ~~**The disassembler does not name SSE/AVX**~~ | ✅ done, and it was more serious than the row said: **VEX was refused** (the listing stopped dead at the first `vmulsd` — the `ratio` computation in release is VEX) and **EVEX was measured as BOUND** (2 bytes) — the listing read a `dec` and a `jnp` from the middle of a `vcvtusi2sd` and desynchronized, in this machine's Debug build (Zig targets native and the CPU has AVX-512). Now: SSE table by mandatory prefix (none/66/F2/F3, with the scalar's memory widths honored — `movsd` reads `qword ptr`, not `xmmword`), 2- and 3-byte VEX sharing the tables (the `v` is added by a flag; the third operand vvvv is **one's-complemented**, and who uses it is decided by the opcode, not the value — xmm0 and "no operand" are the same fifteen bits), and EVEX with always-exact length and a name only when printing it does not lie: mask, zmm, register 16..31 or **compressed disp8** (the byte is scaled; unscaled prints `[rbp-0x8]` instead of `[rbp-0x40]`) suppress the name, never the measurement. Two traps measured with bytes from the binary: VEX `pp=10` is **F3** and `pp=11` is **F2** (reversed, it renames every double operation to its float cousin), and VEX's R/X/B arrive inverted. Unit test with the real bytes + MCP case that pins the three encodings in a row + red mutation of the pp swap | The `0f38`/`0f3a` maps are measured and not named; nobody is blocked by an unnamed `vpbroadcastb` |
| ~~17~~ | ~~**The execution vocabulary everyone types is missing**~~ ✅ done — see "W1": `until`, `tbreak`, `advance <line>`, `up`/`down`, `return` | A GDB or LLDB user types them by reflex and today gets "unknown command". `frame <n>` exists and does the job of `up`/`down`, but counting frames by hand. `until` is the normal way to exit a loop without placing a throwaway breakpoint | Almost everything is composed of what already exists: `until`/`advance` are "temporary breakpoint + continue" with the condition that the frame be the same or more outer — which is exactly what `finish` already knows how to check. `return` is the only one with risk: it forces an rsp/rip the program did not choose, so it refuses if the frame cannot be dismantled with confidence |
| ~~18~~ | ~~**Memory formats and search**~~ ✅ done — see "W1": `x/16xw` and `find` | `mem` prints a dump and nothing else. Chasing a lost pointer or finding who contains a value is `find`'s job, and there is no way to ask for "16 words in hexadecimal" nor to read a region as integers of a specific width | Parse the suffix (repetition, format, width) and lay it out; `Debugger.readMemory` already gives the bytes. For `find`, read in blocks and **skip the unreadable ranges instead of giving up** — a search that stops at the first hole has not searched |
| ~~19~~ | ~~**Per-type formatters (pretty-printers)**~~ ✅ done — `ArrayList`, `HashMap` and the managed wrappers; `MultiArrayList`/`ArrayHashMap` excluded with the reason written down | A `std.ArrayList` renders as `{items: [*]T, capacity: usize}`; a `HashMap` is unreadable; a `MultiArrayList` looks like nothing. **This is the product's differentiator**: a Zig-specific debugger that recognizes the stdlib's structures by their shape is something no generic debugger does, and it is the biggest perception improvement available | A registry of recognizers in `Value.zig` matching by type name **and** by shape (fields and their types), because the mangled name of a generic is not stable across builds. The file's rule, which matters here more than anywhere else: a recognizer that is not sure **does not format** and falls back to structural rendering — a misinterpreted `ArrayList` prints a list with an invented length, which is precisely the believable, false answer this project refuses to give |
| 20 | **There are no catchpoints**: stopping on an exception by code, on a signal, or on module load | Today you cannot say "stop when an access violation is thrown *from this DLL*". The event exists and is processed —Windows's `first_chance` is there— but it is not configurable: there is no `catch`, nor Linux's `handle SIGxxx nostop/noprint`, nor stopping on image load. Debugging a failure that occurs on the nth exception is impossible without this | A filter table consulted where the decision of whether an event stops is already made: exception code, `first_chance` yes/no, and origin module. The module-load breakpoint hangs off the `load_dll` event that is already broadcast |
| 21 | **Child processes are not followed** (`fork`/`exec`/`CreateProcess`) | Multithreading is solved and multi-process does not exist: a program that launches a child loses sight of it, and a build system or a test runner is exactly that. On Linux there is `PTRACE_O_TRACEFORK`; on Windows, `DEBUG_PROCESS` vs `DEBUG_ONLY_THIS_PROCESS` | The expensive part is not the flag: it is that `Debugger` assumes **one** process. Either decide "follow the child and release the parent" (cheap, covers the `exec` case) or the model becomes a list of processes (correct, and an entire phase). Start with the former, stated as what it is |
| 22 | **The DAP does not expose what the editor does offer**: data breakpoints, exception breakpoints, completions, `setInstructionBreakpoints` | Hardware watchpoints have existed since phase 4.1 and **cannot be set from the VS Code UI**; the exception buttons do nothing; the debug console does not autocomplete. And the disassembly view already has something to anchor to (`instructionPointerReference`) but does not accept breakpoints by address | Four protocol requests over capabilities that already exist in the core. It is layout, not new capability — which is why it is late in the list but not far away |
| 23 | **Production symbols**: stripped PE, symbol server, cache | The normal case in production is a symbol-less binary with its `.pdb` next to it or on a server. Today the `.pdb` is assumed next to the `.exe` with the name the PE says. Without this, the debugger works for what you compile and not for what you deploy | Read the signature and age from the PE's `CV`, look up by the canonical path (`name.pdb/GUID+age/name.pdb`), and a local cache. Same on the Linux side later: build-id, `.gnu_debuglink`, debuginfod, Split DWARF and compressed sections |
| 24 | **Startup latency is not measured** | All symbol loading is eager. Phase 1 measured the *lookups*, not the loading, and `zig build bench` runs against the `testee`. On a binary of hundreds of MB the state of the art indexes lazily; if startup here is thirty seconds, deferred loading is a redesign, and it is worth knowing before | Measure first, with a genuinely large binary, and **put the number in the bench**. Only afterwards decide what becomes lazy. Optimizing before measuring here would be guessing |
| 25 | **Calling functions in the debuggee** | `print add(2,3)`, or invoking the program's own `format` to print a value. The evaluator is purely read-only, and this is its biggest gap. It is also what makes point 19 not need to know every stdlib type | Build a frame, put the rip on the function, a return breakpoint, and restore the entire context. The hard part is not that: it is that the call can crash, hang, or hit a user breakpoint, and someone has to decide **what to do with the half-way process**. Its own phase |
| 26 | **x86-64 only** | State of the art today includes ARM64 (macOS Apple Silicon, Linux aarch64) and macOS. `Target.zig` isolates the OS and **not the architecture**: the disassembler, the length decoder, the unwinder and the register names are x86-64 everywhere | A decision, more than work: if this is going to be a product, abstracting the architecture *now* is much cheaper than later. It is worth deciding even if the answer is "no, and it is written down" |
| 27 | **There is no backwards execution or checkpoints** | `rr` and WinDbg's TTD moved the bar: the most expensive bug is the one that already happened. The profitable middle ground is **`fork`-based checkpoints** on Linux (`checkpoint`/`restart`), which give "try again from earlier" without building a replay engine | On Linux, `fork` the stopped debuggee and keep the frozen child. On Windows there is no direct equivalent, so this **breaks platform symmetry** — all the more reason not to start it before W5 |
| 28 | **There is no remote debugging** | Without a remote protocol (gdbserver's RSP or LLDB's) it stays closed to cross-target and embedded, and also to "debugging in a container from the editor outside" — which is how people work today | A server speaking the protocol on top of `Target`. The abstraction is already in the right place, which makes this more plausible than it sounds; the cost is the protocol, not the design |
| ~~29~~ | ~~**By-value aggregates passed as parameters are always reported `<not available>`**~~ | ✅ resolved **by measuring, and the reader was right**: the `.pdb` describes `nested`/`array`/`matrix` as `[R11/R10/R9 + 0]` —the ABI pointer— with ranges that **end early** (LLVM only describes the register while it lives and never records a stack slot). At the entry point with the prologue skipped, `nested` and `array` are readable; `matrix`'s range ends 28 bytes earlier and is not. It is a limitation of the debug information, honored correctly — the same verdict as point 7 | Nothing, on the debugger's side. The probe is reproducible: the measured ranges are in the commit |
| ~~30~~ | ~~**`print` of an out-of-range local says `UnknownIdentifier`**~~ | ✅ done: `variableLocation` distinguishes "no record with this name" from "all its ranges exclude this pc" (`NotAvailableHere`), decided **after** trying every record — `appendLiveRanges` produces several per variable and one being dead says nothing about the others. The resolver still tries the register path (the same variable can be dead in memory and alive in a register) and afterwards **does not fall back to globals**: a same-named global would be answered while the local shadows it. `print matrix` → `NotAvailableHere`; `print matriz` → `UnknownIdentifier`. Case + red mutation | |
| 31 | **An `i24` renders with the sign lost** | Measured to the bottom: the `.pdb` declares `odd_width` as **`type=0x74`, CodeView's primitive i32, plain and simple** — there is no trace of i24 anywhere in the format. The 4 bytes at `[rbp+124]` carry `0x00800000` (the store wrote 24 bits without sign-extending), so reading i32 gives `+8388608` and the program's value is `-8388608`. **Not fixable without inventing**: guessing "this was an i24" from a zero high byte would make any legitimate small i32 suspicious. Same verdict as the pointer/copy discrepancy: what the format says is honored, and the format lies here | Nothing the debugger can do honestly. If someday Zig emits the real width (a typedef, a name), `Symbols.registerPart` already knows how to mask |
| ~~34~~ | ~~**`<not available>` does not say which way to move**~~ | ✅ done. It came from a user genuinely debugging: they stepped line by line from the entry and `args` "never had a value" — the window the compiler declared (two stretches of ~61 bytes around the `toSlice` and the `for` preparation, measured in the `.pdb`) touches **no** line stop, and the bare `<not available>` reads as "the debugger lost it". Now the refusal carries direction: `<not yet available: assigned below>` if the pc is before the first range, `<no longer available: last use is above>` if it is after the last, and the bare one only for the gaps between ranges. In `locals`, `print` and the conditions (errors `NotYetAvailableHere`/`NoLongerAvailableHere` in the evaluator). The classification is decided over **all** the records of the name in scope, by the same rule as point 30: that one range has died says nothing about the others | Mutation verified: swapping not_yet/no_longer turns two cases red |
| 33 | **TLS variables are not resolved** | Split from point 15 when it was closed, because they are different mechanisms: XMM was a `CONTEXT` flag; a `threadlocal` variable lives relative to the thread's TEB and CodeView describes it with its own base register | Read the TLS pointer from the selected thread's TEB, and teach `localAddress` the base register CodeView uses for TLS. Before that: build a case in the `testee` with a `threadlocal var` and measure what LLVM actually emits |

### W0: the verification debt ✅ DONE

Points 4 and 5. Three new cases, 59 integration cases in total, and **four
mutations** — of which one did not turn out as expected, which is what made it worth
it.

Two things in the harness made this impossible before, and neither was the case itself: an
`McpCase` could only send values that were written in the file, and neither a pid
nor the path of a dump is. Now there are `{PID}` and `{DUMP}` (`Subst`), and **a
marker that asks for a value the case does not have fails by its name** instead of
expanding to something plausible: an invented pid would attach to whatever happens to
own that number, which is the worst available outcome.

- **`debug_attach` + `debug_detach`.** The harness starts the `waiter`, reads its pid from
  its own first line, and drives the MCP against it. The assertion that matters is
  `expect_after`: the debuggee has to print *"finished on its own"* when nobody is
  debugging it anymore. And after the detach, `debug_backtrace` fails with `Detached`
  — named, because it is a state **distinct** from `ProcessExited`: the program is
  alive and it is *this session* that has nothing to say about it.
- **`debug_write_dump` + `debug_open_dump`, in two servers.** The second has no
  process or handles, so nothing it answers can come from a live program
  — which is the only thing that makes the assertion worth anything. Hence the `second` field.
- **`debug_output`, and what was measured while writing it:** every stop description already
  drains the program's output, so the dedicated tool answers *"(no new
  output)"* whenever it is called after a stop. **It is not wrong, it is
  practically empty**: the case pins that answer, because an agent that saw the
  same line in the stop *and* in `debug_output` would count the program's output twice.
  It is written down as what it is: a tool that exists for a case the
  stops already cover.
- **And a refusal an agent is going to run into:** `debug_open_dump` in a session
  that has already launched something refuses with `AlreadyLaunched`. Pinned, because the
  tool's description does not say so, and because a server that accepted it would have a live
  process and a dump at the same time.

**`unload_dll` end-to-end** required touching the debuggee: the `FreeLibrary` was in a
`defer`, so **no instruction existed where the program was still running
and the DLL was already gone**. Now it is freed explicitly and there is an `afterUnload` where
to stop. Both assertions are positive on purpose: `plugin_measure` fails again
with `FunctionNotFound` —the same answer as before the `LoadLibrary`, for the same
reason— and the address where it was can no longer be read. "The name no longer shows in the
listing" cannot be checked with `forbid` here, because the same name legitimately shows
earlier, while the DLL is loaded.

| Mutation | Result |
|---|---|
| `debug_detach` does not call `session.detach()` | 🔴 and for both reasons: the `Detached` is missing, **and the debuggee never prints its last line** — it dies with the server. That is what has teeth |
| `MiniDumpWithFullMemory` → `MiniDumpNormal` | 🔴 the second session's `bt` loses `corrupt` and `main`, so it genuinely comes from the file's memory |
| `Modules.remove` does not forget the module | 🔴 the debugger resolves `plugin_measure` inside an unmapped image: the believable, false answer, exactly |
| `Debugger.ensureRunnable` disabled | 🟢 **not red**, and there is the finding |

**The finding.** The post-mortem refusal lives in **two** layers: `ensureRunnable` in
the core and `DumpTarget` one level below, with the same error name. Removing the outer
one changes nothing observable. It is not a defect —defense in depth is fine—
but `ensureRunnable`'s comment claimed that without it the symptom would be *"a
memory write failure from `setBreakpoint`"*, and that **was false**:
`DumpTarget.writeMemory` already answers `PostMortemDump`. The comment is corrected with
what was measured. To turn the case red, both layers had to be removed, and then
it did.

This is exactly what TESTING.md's rule was for: without the mutation, that
comment would have kept describing a justification that does not exist, and the case would have
seemed to cover a guard it does not actually touch.

### W1: the vocabulary everyone types

Points 17 and 18. None of this is hard; the reason it came first after
the verification debt is that it is the difference between *a* debugger and *the debugger
I already know how to use*, and it costs hours.

**Execution** (point 17), in the CLI and in the MCP:

- **`until`** with no argument is `next` that **does not return to an earlier address of
  the same frame**. The comparison is **by address and not by line number**, on
  purpose: a line number goes backwards in code that is not in a loop (the
  condition of a `while` emitted after the body) and forwards when entering an
  inlined body. And it is **bounded**: a loop whose body never passes the starting
  point returns the prompt instead of hanging the debugger.

  **And what it actually does, measured, because it is not what this document said before.**
  What I wrote first —"it is the way to exit a loop", one keystroke— is false
  in the `testee`, and the data should remain instead of the promise. In the loop of
  `main.zig:160`, the compiler emits the `while` header (the condition and the
  increment) at an address **greater** than the body. So:

  - `until` from the end of the body (line 162) stops at the **header** (line 160),
    because that address is indeed greater. Same as `next`.
  - `until` from the header **does** exit: it runs through the four remaining iterations
    without stopping, because all the loop's addresses are below — and keeps going,
    stopping only when the frame changes.

  That is two keystrokes, not one, and the second can overshoot the rest of the function. This
  is **exactly** GDB's behavior and its documented danger: `until` with no
  argument is counterintuitive precisely when the machine code order does not match
  the source order. The answer to "stop at that line" is `until <loc>`/`advance`. It is
  pinned in a case so that nobody "fixes" it with a heuristic that guesses the shape
  of the loop — which is how you get the opposite: overshooting code the
  user wanted to see.
- **`until <loc>` / `advance <loc>`** run until there **or until the function
  returns, whichever comes first**. Without that second destination, a line this call
  does not reach —a branch not taken, a loop that exits early— turns the command into
  "run until the end of the program", which is the only answer the user did not
  ask for and cannot undo. Hence `runToAddress` becomes `runToAddresses` and
  `internal_target` is now two slots: both destinations have to be exempt from
  a user condition on that line vetoing our arrival.
- **`tbreak`** is deleted when **it has stopped the program**, not when it is hit. A
  hit that the condition rejected, or that an ignore count swallowed, has not done the
  job it was placed for — deleting it there would make `tbreak ... if x > 5` a
  breakpoint that disappears the first time x is 3. And if the deletion fails, **it
  stays in place and says so**: a breakpoint whose `0xCC` is still in memory but that the
  debugger has forgotten blows up the program later with nobody to pick it up.
- **`up`/`down`** are relative movement over the same selection `frame <n>` sets.
- **`return`** pops the frame **without executing the rest of the function**, and is the only
  command here that changes what the program does instead of what the debugger looks at. It
  refuses if the caller's frame cannot be reconstructed with confidence —and specifically if the
  computed rsp does not go **upwards**, because an rsp going the wrong way means the
  unwind was wrong and setting it would give the program a stack pointer inside its
  own live frame—. And **it does not invent a return value**: `rax` stays as it is. A
  zero there would look like a function that returned zero, which is a lie the caller
  cannot distinguish from a real result.

  **And it refuses in two more cases, which came from measuring, not reasoning.** While looking for how
  to cover something else in the optimized build, this appeared: stopped in `inspectMe`, which there
  is an **inlined frame**, `return` dismantled the *physical* frame — that is, the user
  asked to return from `inspectMe` and the debugger returned from `main`, silently. An
  inlined body **has no return of its own**: there is no frame to pop, and the honest
  answer is to refuse by name (`CannotReturnFromInlinedFrame`). And the same with a
  selected frame that is not the innermost: GDB pops all frames up to the
  selected one, and doing *almost* that is worse than not doing it, so
  `SelectedFrameIsNotInnermost`. Both refusals are pinned in cases, because
  removing them would again produce a debugger that does something different from what it was asked
  and reports success.

  One thing you have to know when reading it: the preserved registers come from the
  unwinder's context **without `orelse`**, and adding it would be a mistake. The context starts as a copy of
  the current registers, so a register the unwind information says nothing
  about keeps its value — which is exactly the right answer for a
  callee-saved register, because "the callee did not save it" means "the callee did not touch it".

**Memory** (point 18), in the CLI and in the MCP:

- **`x[/NFU]`** reads memory as typed units. The suffix *parser* lives in the
  core (`ExamineSpec.parse`) so that all surfaces accept the same `16xw`;
  the layout belongs to each surface, just like disassembly. It accepts the
  letters **in any order** (`16xw`, `x16w`, `w16x`) because that is what muscle
  memory produces, and **an unknown letter is an error, not a default**:
  swallowing the `z` in `x/16z` answers a question nobody asked and the user has
  no way to see it was dropped. `i` is deliberately absent: `disas` resolves
  jump targets and symbolizes them, and accepting `x/i` would be a second, worse
  disassembler.
- **`find <start> <len> <pat>`**, and the rule that matters: **an unreadable page is skipped,
  not aborted on**. A search that stops at the first hole has not searched, and the ranges
  one wants to sweep —an entire module, a heap— always have holes. The blocks
  overlap by `len(pattern)-1` bytes, without which whether a match appears depends on
  where the reader cut, which is the class of failure that makes a tool unreliable
  rather than broken. And the truncated list **says so**: silently showing the first 256
  reads as "these are the matches".
- How a pattern is written is also in the core (`parseSearchPattern`), and the three
  forms mean different things on purpose: `0xdeadbeef` is **those bytes in the
  order written** —whoever writes it is looking at a hex dump, and reversing it
  would find nothing and look like the value is not there—, and a decimal number is
  **eight little-endian bytes**, because nobody reads pointers in decimal from a dump, so
  it can only come from a value. An odd number of hex digits is refused: `0xabc` has
  no reading that is not a guess.

**Two more things that came from measuring, not from writing:**

- **`x/16xw` was not recognized.** The REPL splits the line by spaces, and `x/16xw` has
  none — so comparing the whole token with `"x"` made **the form that
  everyone types** answer "unknown command". The command worked only as
  `x 16xw <addr>`, which is not the one anybody writes. It gets caught the moment you try it by hand and
  not by thinking about it.
- **An unknown `mode` in `debug_step`.** I was going to make it fail —"a spelling I
  do not recognize is an error, not a default", which is the rule of
  `ExamineSpec.parse`— and **an already-existing case stopped me**: the fallback to `over` was a
  deliberate decision, with its reason written in the case itself ("a typo should keep
  advancing"). Both stances were defensible, and there is a third that is better than
  both and is the pattern the project already uses for a resume that exhausts its deadline:
  **advance and say so**. Now an unknown mode steps *and* answers "'sideways' is
  not a step mode I know; stepped over instead". The silence was acceptable when the
  modes were four ways to step; with `until` among them, "untill" meaning
  `over` is the debugger answering another question and calling it success.

**Verification.** 67 cases (33 CLI, 25 MCP, 8 DAP, 1 attach, 1 post-mortem), 178 unit
tests, and **six mutations**, of which one did not turn out as expected:

| Mutation | Result |
|---|---|
| `until` without the address check | 🔴 the second `until` stops at 161 instead of exiting the loop |
| `advance` without the return destination | 🔴 and with the exact symptom that motivates the second destination: `process exited with code 0`. Red in the CLI and in the MCP |
| `tbreak` that does not get deleted | 🔴 `list` shows `0xADDR (temporary) [1 hit(s)]` where the case demands "no breakpoints". **First it did not compile** (`unused capture`), which is TESTING.md's trap: the mutation had to be fixed before red could be demanded of it |
| `x` reading the units big-endian | 🔴 `0x4d5a` instead of `0x5a4d` |
| `find` aborting on the first unreadable page | 🔴 — but only after **adding coverage for that rule**: the cases' ranges were fully mapped, so nothing touched `find`'s most important rule. The new line sweeps 16 MiB from the image base, which goes past the module |
| `return` that does not restore the caller's rsp | 🟢 **not red** |

**The finding, once again the one of a mutation that does not fall.** The restoration of `rsp` **is not
covered**, and not for lack of trying: in the `testee`, `add` is a leaf function and
`main` has a frame pointer, so neither the `bt` nor the caller's locals depend on
`rsp` — healthy and mutated give identical transcripts. It was also attempted from
`inspectMe` (large frame) and in the optimized build, and there the attempt turned into the defect of
the inline frames above. So it remains **noted and not faked**, like the
`freezeAll` timeout branch: the line is correct —a caller that continues with the callee's
`rsp` reads its locals from the wrong places as soon as there is no frame pointer— and there is no
case that demonstrates it with this debuggee.

**The DAP receives nothing, and it is measured, not forgotten.** The protocol has no request
for `until`/`advance` —an editor's "run to cursor" is a temporary breakpoint plus a
`continue`, which the client already knows how to assemble—, `setBreakpoints` has no temporary
flag, and `readMemory` returns base64 for the editor to lay out. So the
W1 capability has no DAP surface to fill. The "three surfaces" criterion exists so that a
new capability does not stay only in the REPL; not to invent
requests no editor sends.

### W2: the Zig type formatters ✅ DONE

Point 19, and the product's differentiator. Four things: the recognizer scaffolding,
`ArrayList`, `HashMap`, and the *managed* wrappers. And two exclusions with their reason written down,
which are part of the result and not a pending item.

**Before and after**, measured in the `testee`:

```
list: array_list.Aligned(u32,null) = .{ .items = .{ 11, 22 }, .capacity = 33 }
list: array_list.Aligned(u32,null) = .{ 11, 22 } (len 2, capacity 33)
```

It is not just cosmetic, and that is the part that is not visible: removing one level of nesting
**gives back one level of depth** to the elements. `max_depth` is 3, so in an
`ArrayList(Point)` the fields of each `Point` fell exactly at the limit and got truncated;
now they fit.

**The rule, which matters here more than anywhere else in the file:** a
recognizer that is not sure **does not format**, and falls back to structural rendering. An
`ArrayList` misread by one field prints a list with an invented length and invented
elements — with the perfect shape of a correct answer. So each recognizer
checks **the shape** (which fields, of which class) *and* **the name**:

- The name alone would rot: `@typeName(std.ArrayList(u32))` is today
  `array_list.Aligned(u32,null)` and was previously `ArrayList(u32)` and
  `ArrayListUnmanaged(u32)`. Both spellings are accepted.
- The shape alone is not enough: two fields named `items` and `capacity` are all too easily
  someone else's struct. And there have to be **exactly** two, because the fields are read by
  offset — a shape that is not fully recognized is one in which the
  offsets are a guess.
- And a sanity check that is not about types but about data: **`len > capacity` is not
  a list**. It is an uninitialized variable or the wrong struct, and without that
  guard `capacity` elements of stack garbage get printed.

The type name is left **exactly as the debug information writes it**.
`array_list.Aligned(u32,null)` is what `@typeName` gives in this compiler, so
prettifying it to `std.ArrayList(u32)` would be the debugger inventing a name the
program does not use.

The elements come from `formatSlice`, extracted from `formatZigType` precisely for this: an
`ArrayList` is a slice plus a capacity, and rendering the elements by a second path
would be a second set of truncation and string rules to keep in sync.

**Verification.** 180 unit tests (3 new, with the negative cases: the same
shape under another name, the list name with one extra field, and `len > capacity`), one
integration case —which **did not exist**: no case pinned the rendering of an
`ArrayList`, which is why the change that improved it broke nothing—, and three mutations, one
per guard, all three red:

| Mutation | What catches it |
|---|---|
| Without the shape check (name only) | The extra-field case: it renders as a list reading offsets that are no longer its own |
| Without the name check (shape only) | `Inventory`, which has `items` and `capacity` and is not a list |
| Without the `len <= capacity` sanity check | The impossible list prints as a list |

#### The `HashMap`, which was the half worth the most ✅

Measured in the `testee`, and it is the difference between a datum and a hieroglyph:

```
map: hash_map.HashMapUnmanaged(u32,u32,...) = .{ .metadata = 0x19dd62f0218 -> 0b00000000,
                                                 .size = 2, .available = 4,
                                                 .pointer_stability = .{ .state = .unlocked } }
map: hash_map.HashMapUnmanaged(u32,u32,...) = .{ 9 -> 900, 7 -> 700 } (size 2)
```

**A problem that had to be solved before the layout: the keys and values
have no type.** The struct has `metadata`, `size` and `available`, and **no member
whose type is the key** — the generic arguments only exist in the *name*:
`hash_map.HashMapUnmanaged(u32,u32,hash_map.AutoContext(u32),80)`. So they are extracted from
there (`genericArgs`, which has to be parenthesis-aware: the third argument is
another generic, and splitting by commas gives `hash_map.AutoContext(u32` as an argument) and are
resolved to type indices by two paths: primitives have fixed indices the
format reserves, and the rest comes from `Types.indexOfName`, which already existed as
`complete_by_name` and is now exposed. If either of the two does not resolve, **it is not
formatted**: a map whose values cannot be rendered is not a map this function
can describe honestly.

**The layout, read from `std/hash_map.zig` and not remembered:** `metadata` points to the
*middle* of a single allocation. Just before it there is a `Header { values: [*]V, keys: [*]K,
capacity: u32 }`, so the pointers to the two arrays and the real capacity are at
`metadata - 24`. Each metadata byte is a packed `{ fingerprint: u7, used: u1 }`,
so that bit 7 says whether the slot is alive.

**And why the guards matter more than the functionality:** each of those facts is
an assumption about someone else's data structure, and the stdlib can change it. A
wrong assumption here does not give an error: it gives **a map with plausible keys and values
that the program never contained**. So the layout is *validated* before printing
anything, and the strongest check is the last one: **the number of slots with the used bit
set has to equal the `size` the struct itself declares**. Those two numbers
come from completely different places —a field, and a pointer whose meaning this
function assumed—, so if the layout hypothesis is false they do not match.

The others: a null `metadata` is an empty map and is the **only** safe answer (there is no
allocation, so reading a header would be reading twenty-four bytes below a
null pointer); capacity a power of two, because `std` always grows by doubling; `size <=
capacity`; and non-null pointers.

The pairs come out **in slot order, not insertion order**, because that is what the structure
knows: ordering them "properly" would be inventing information it does not have.

**Verification.** 183 unit tests and 69 integration cases. Three mutations, all
three red, and the first is the one that counts:

| Mutation | What catches it |
|---|---|
| Without the `used == size` check | The hostile case: two entries declared, one used bit set — a one-entry map is printed, read from a layout that is not it |
| Without the null-`metadata` case | The `testee`'s empty map goes back to `.{ .metadata = null, .size = 0, ... }`. It degrades safely —the header at -24 cannot be read and it falls back to the struct— but the case pins the good answer |
| Without the power-of-two capacity | A capacity of 5 is accepted and slots that do not exist are read |

And two things about the `testee` that cost one measurement each, because the harness has rules
that are not visible:

- **A `const` of a compile-time-known value does not reach the debug
  information.** The empty map was first written as `const empty: ... = .empty` and
  `print empty` resolved to **an unrelated std global** (`Target.Cpu.Feature.Set`),
  which looks exactly like a value and is not one. Now it is a `var` with its address
  taken.
- **A breakpoint cannot go on a line whose text contains `[testee]`**: the harness
  cuts from that marker to the end of the line because that is how it separates the program's output,
  and the expectation becomes impossible to write. The stop point is a line without
  the marker, and it is stated there.

#### The *managed* containers, which were a gap ✅

Found by measuring, and it would have been embarrassing: the recognizers look at the fields of the
value they receive, and a `std.AutoHashMap(K,V)` —**the form most often written**— is
`{ unmanaged: HashMapUnmanaged(...), allocator, ctx }`. It matched none of them.

```
managed: hash_map.HashMap(u32,u32,...) = .{ .unmanaged = .{ 3 -> 300 } (size 1),
              .allocator = .{ .ptr = 0x7ff…, .vtable = 0x7ff… -> mem.Allocator.VTable{ … } } }
managed: hash_map.HashMap(u32,u32,...) = .{ 3 -> 300 } (size 1)
```

It is solved **by delegating**, not with a second recognizer: whatever is inside is rendered
by whoever knows how, and that stays correct when another container is added. The allocator and the
context are thrown away on purpose — they are bookkeeping, and an `Allocator` is a pointer to a vtable
that says nothing about the program's data. With its guard: more than three fields is not a
wrapper, and delegating there would hide the others without warning. (Mutated, red.)

An implementation detail that bites on the first attempt: the delegation makes
`formatStdContainer` and the wrapper **call each other**, and two inferred error
sets that depend on each other are a dependency loop the compiler rejects. The
wrapper declares `anyerror!bool`.

#### `MultiArrayList` and `ArrayHashMap`: **not formatted, and it is a decision**

A `MultiArrayList(T)` is `{ bytes: [*]u8, len, capacity }`: a single allocation with a
contiguous array **per field** of `T`. To read element `i` of field `f` you need
to know where `f`'s array starts, and that depends on the order they are laid out in — which
`std` computes **by sorting on alignment, descending**. Two independent things make
that order unreachable from here:

1. **`Types.Member` has no alignment**, because CodeView does not record it. One could
   *guess* it from the sizes, but an `align(N)` attribute is invisible in the debug
   information and would make the guess silently false.
2. **The sort is `std.mem.sort`, which is not stable.** Fields with the same
   alignment —the common case, `struct { a: u32, b: u32 }`— end up in an order that is
   deterministic for the algorithm and **not derivable from the type**. Reproducing it means
   reimplementing block sort against a specific version of `std`.

And unlike the map, **there is no redundant field to check the hypothesis against**:
a wrong order does not fail, it prints a table of real bytes read from the wrong
columns. Plausible values one by one, with the shape of an authoritative answer, and nothing
that betrays the error. `ArrayHashMap` stays out for the same reason: its entries **are** a
`MultiArrayList`.

The structural rendering of both is honest and less useful, which is the correct order of
those two properties. It is written in [Value.zig](src/core/Value.zig) exactly where someone
would go to add them.

**With that, W2 is closed**, with those two named as excluded and not forgotten.

### W3: XMM — a float in a register is readable ✅

Point 15, and the fix was smaller than its diagnosis: `CONTEXT_FULL` requested
`0x4`, which on amd64 is SEGMENTS; the FP state is `0x8`. Without that bit, `GetThreadContext`
returns the `FltSave` area **zeroed**, and sixteen zeros render as sixteen
`0.0` — the case's mutation shows it literally: `ratio: f64 = 0` with all the confidence
in the world. That is the why of the change's central rule: `Registers.xmm` is
`?[16]u128` and **null means "nobody answers for them"**, never zero.

What was decided and pinned:

- **Per-frame trust, resolved with the null.** `registersFrom` does not copy the live
  thread's XMM when reconstructing an outer frame — the unwinder does not follow `SAVE_XMM128` and the
  volatile half is not saved anywhere, so "per-frame XMMs" would be
  frame 0's under another name. `xmmBytes` refuses without a bank. Not observable
  end-to-end with the current testees (in ReleaseFast everything below a
  frame with floats is inlined), so it is pinned by unit test with a red
  mutation.
- **XMM's CV numbers go in their own table** (`Symbols.xmmPart`), not in
  `registerPart`: a 16-byte value does not fit in the u64 pipeline. Measured in the release
  `.pdb`: LLVM emits the **whole** register (`ratio` is reg 160, XMM6, not XMM6L).
  The numbering trap: XMM0..7 and XMM8..15 **are not adjacent** (154.. and 252..,
  with the dword/qword parts repeating the pattern in each block; 211 in the middle is
  MXCSR) — a single formula over both blocks lands on registers that are not it.
- All three readers share `registerLocalBytes`, so `locals`, `print` and the
  breakpoint conditions cannot disagree. The minidump validates `ContextFlags`
  before trusting its `FltSave` (a dump written without `0x8` carries the area present and
  zeroed). Linux stays null — reading it via `PTRACE_GETFPREGS` is an L pending item.
- `set_register xmm6` **refuses** (`NoSuchRegister`): a u64 covers half an XMM, and
  writing half while saying the whole thing was written is lying about the state.
- `regs` shows the bank as raw bits, not as floats: the register does not know whether
  it contains two f64 or four f32; `print` does, because it has the type.

Measured: `ratio: f64 = <not available>` → `0.375` (3/8 with count=3, exact in binary),
`ratio * 8.0 = 3`. Integration case anchored to the second location of
`break inspectMe` — without pinning RVAs — and a red mutation removing the CONTEXT bit.

### Windows at 100%: what it means exactly

A criterion, so that "complete" is not an opinion. Windows is at 100% when, over
a `testee-release` and over **a binary that is not the `testee`**:

1. The five verification gaps (points 4 and 5) have an end-to-end case, and each one
   verified by mutation as [TESTING.md](TESTING.md) mandates.
2. `until`, `tbreak`, `advance`, `up`/`down`, `x` with format and `find` exist in the CLI,
   and whatever is new core capability is on all three surfaces — not just the
   REPL, which is the mistake disassembly already made once and cost a phase
   to correct.
3. An `ArrayList`, a `HashMap` and an `error{...}!T` print as what they are, and a
   type the recognizer does not understand falls back to structural rendering without inventing anything.
4. `regs` shows XMM ✅, a float in a register prints ✅ (with the per-frame trust
   decision written down and pinned by test: `registersFrom` does **not** carry the live
   thread's XMM into an unwound frame), and a TLS variable resolves —
   this last one is still open as point 33.
5. It is possible to stop on a specific exception and only on it, and a child process does not
   disappear from the session without saying so.
6. VS Code can set a watchpoint, an exception breakpoint and a breakpoint by
   address from its UI.
7. A PE without symbols opens with its `.pdb` found by signature, and the startup time
   on a large binary **is a number in the bench**, not an impression.

Points 7 (`break add` in release) and 11-on-Windows (uninitialized local) **do not
count against this criterion**, and it should be said: they are not limitations of the
debugger but of what CodeView records. A debugger that cannot invent the declaration
line the compiler never wrote is complete; one that invents it is not.

### The first three, closed: looking at a frame that is not frame 0

They were a single problem with three faces, and were closed with a single change: **the
unwinder already computed each frame's registers and `backtrace` threw them away**.
Now `Debugger.Frame` keeps them, and from there comes `FrameView` — the frame, its
registers, the address with which to resolve symbols, and the inlinee's id if it
is one. All the inspection functions (`localsIn`, `variableLocation`,
`evaluateExpression`, `resolveWatchTarget`) receive a `FrameView` instead of a
`tid`, which was precisely what forced them to answer for frame 0: with a
thread id there are no registers to pass other than the live ones.

Three decisions that were not obvious:

- **The query address is the call site, not the return address.** The
  byte after a `call` can belong to the next line, or to none
  if the call was the last thing in the function. `bt` already subtracted one to print;
  the locals and their live ranges need the same or they resolve against the
  wrong scope.
- **The selection is cleared on every stop and on thread switch.** A frame
  number only means something against a stack. Keeping it after a `step` leaves
  `locals` answering for "frame 3" of a stack that may not have three, and
  switching threads would apply it to an unrelated stack.
- **`eflags` is copied from the live thread.** It cannot be recovered from `.pdata`, and it
  exists nowhere. Copying does not claim they belong to that frame — nobody reads them
  per frame — whereas a zero would be read as a measurement.

For the DAP, frame ids become indices into a `(thread, frame)` table
that is cleared on every stop, and the `variablesReference` returned by `scopes`
**is** the `frameId`. A `variables` request carries no `threadId` at all — reading it was
the origin of the bug —, so the only place the frame's identity can come
from is that reference.

For the inlined frame, `S_INLINESITE` carries the inlinee's item id and its
nested `S_LOCAL`s are tagged with it (`Local.inlinee_id`). Comparing it against
the frame's is finer than asking "is this frame inline?": a function that
inlines two different ones has both ranges overlapping in the parent, and only the id
says in which body each variable was written. The warning the CLI used to give —"these
locals belong to the surrounding real frame"— disappears because there is no longer a need to lie.

And a consequence worth stating: `watch <name>` and the conditions
also change meaning. `watch total` after `frame 2` watches frame 2's
`total`; a breakpoint condition, on the other hand, is always evaluated in the
frame 0 of the thread that stopped, because it belongs to where execution is and
not to whatever is being looked at afterwards.

**Verification.** Four new cases (1 CLI, 2 MCP, 1 DAP) and four mutations,
all four red — two of them only after fixing them so they
would compile, which is the trap TESTING.md already documents:

| Mutation | What catches it |
|---|---|
| The DAP's `variables` ignores the `variablesReference` | The `forbid` list: `add`'s locals cannot appear in `main`'s scope |
| `localsIn` goes back to reading the live registers | `count: u64 = 545496495552` instead of `3` — the plausible, false value that motivates all of this |
| An out-of-range frame is clamped to the last one | `frame 9` answers for #5 instead of saying it does not exist |
| Without the inline scope filter | `list`, which belongs to `main`, reappears under `inspectMe`'s frame |

The second one best summarizes the problem: the failure was not "it can't be done", it was
a believable number read from the wrong frame. The first and the fourth are caught
only by the `forbid` list; with a bare `expect` both would have passed.

### Interrupting a running program

It was the biggest remaining gap, and it was not in the plan: **a program that
does not stop on its own took the whole session with it**. The event wait was infinite and
the debugger was inside it, so there was no ^C to press and no request that
could be read. Debugging a server, a loop, or something waiting on stdin was
impossible by construction, not for lack of a command.

Three pieces, and each surface uses the one it can:

- **`Target.waitForEvent` takes a deadline** and returns `null` when it expires. The
  core's loop waits in 50 ms slices and looks around between one and the next. It is not
  a deadline on anything: it goes right back to waiting. A Windows `SEM_TIMEOUT`
  is distinguished from a real failure, because reporting "the wait failed"
  about a program that is simply still working would end the session over nothing.
- **`Target.interrupt`** (`DebugBreakProcess`) injects a thread that executes an
  `int 3`. Two consequences the core has to know: the stop arrives on a
  thread the program never created, and at an address where nobody put anything — so
  it is recognized only **by having asked for it**. Hence `interrupt_pending`, and hence
  that the thread selection does **not** move to that thread: leaving the user there
  would show them a backtrace with nothing of theirs in it.
- **An atomic flag**, not a direct call. Whoever interrupts is on another
  thread — the console handler, the DAP's stdin reader — and talking to the OS
  about a process the waiting thread is in the middle of a syscall on is how
  debuggers hang. The loop does it where it owns everything.

Per surface: the **CLI** captures ^C (`SetConsoleCtrlHandler`, at the boundary
with the OS like everything else), and returning TRUE is what stops the default
handler from taking the session. The **DAP** gains a reader thread: before, it read one
request, served it, and read the next — so while the program ran it did
not read stdin at all, and `pause` is exactly the request that gets sent
*because* it is not going to stop. The **MCP** cannot receive anything while its own
request is unanswered, so its tool is the clock: `timeout_ms` with a 30 s
default, and `0` to request the infinite wait on purpose instead of by
accident.

Two details that cost an attempt:

- **The DAP's flag cannot live in the debugger.** The reader can see a
  `pause` before the main thread finishes serving `launch`, and a
  flag that only exists when the debuggee exists loses it. The inbox owns it,
  which exists from the start; the core additionally checks an external flag. An
  early pause means "stop as soon as you start", which is its honest reading.
- **The reader thread stays detached and its memory comes from the arena.** There is no
  portable way to interrupt a blocked read, so joining it would be
  waiting without limit — exactly what this exists to remove. The arena prevents a
  `defer` that never runs from reading as a leak on exit.

**Verification.** Two cases (1 MCP, 1 DAP) and two mutations, both red:
returning to the infinite wait, and making the DAP reader enqueue the `pause` without
acting. The DAP case needed the harness's chaining: writing everything at
once, the flag is set before anything has run and the first resume consumes it —
correct, but proving nothing about pausing a *running* program. The
marker waits for the pid the debuggee itself prints.

### Writing, not just reading

The debugger was read-only, and not by design: there was simply nothing that
wrote. That is half a tool — half of debugging is asking "and if this
value were different?", and the answer was recompiling.

The rule for everything new is **refuse rather than approximate**, and it is what the
tests pin. Writing `99999999999` into an `i32` is not writing 99999999999: it is
writing `1215752191` and saying it went fine. The damage shows up later and somewhere
else, which is the most expensive failure there is here.

- `writeExpression` evaluates the target by its **address**, so anything
  the reader understands works: `count`, `nested.point.x`,
  `list.items[2]`, `ptr.*`.
- `encodeValue` produces exactly the type's width or fails by name.
  Integers with range checking, 4- and 8-byte floats (f16 and f80 no: the
  bit patterns differ and a wrong one is a plausible number), booleans,
  pointers and enums by their underlying integer. Structs, arrays and slices are
  **rejected**: a partial write leaves the program in a state no
  assignment in the language could produce.
- What is returned is **what the debuggee reads back**, not the text that was typed. It is
  the only proof the write landed, and it is what catches a memory store
  the OS accepted without effect.
- `writeMemoryRaw` respects breakpoints: a byte that falls on a `0xCC` is
  redirected to the saved copy, so the write survives and the trap stays armed.
  Without that, removing the breakpoint later undid the write.

Surface: CLI `set <lval> = <v>` and `set $reg = <v>`; MCP `debug_set_variable`,
`debug_set_register` and `debug_write_memory`; DAP `setVariable` and `setExpression`,
which is what makes the variables panel and the watch panel editable.

**Verification.** Three cases (1 CLI, 1 MCP, and the DAP's full flow extended)
and one mutation: removing the range check. Red on all three surfaces at
once, and with the exact symptom that motivates it — `origin.y = 1215752191`.

### The DAP stops being a thin slice

It was 18 commands, and what was missing was not exotic: the variables panel **could not
be expanded**. Every variable came back with `variablesReference: 0`, so a
struct was a terminated string and what the renderer truncated —"...55 more"—
was not reachable by any path.

- **`Value.children`** gives one level down: fields of a struct, elements of
  an array, and what a pointer points to. Names written as they would be written in
  Zig (`.x`, `[3]`, `.*`), so the name is at the same time the expression that gets
  there. With a cap of 512, because this is precisely the path that exists to get
  past truncation and a corrupt length must not become four billion
  rows.
- The DAP's references become a union: **a frame or an opened value**.
  The value carries its frame with it, because a stack address only means
  something against the frame in which it was computed, and a type index only against the
  module of that frame. They are not deduplicated like the frames: two variables can
  share an address (a union, a pointer to a field) and mean different things
  to whoever is looking.
- `expandable` is asked **per variable**, not deduced from the type name. A
  null pointer and a zero-length slice are composites with nothing inside, and an
  arrow that opens to an empty list is a small lie the panel repeats on
  every refresh.

Along the way, `attach` and `modules`: both had existed in the core since phases 7 and
6, and an editor could not request them. `modules` distinguishes **three** states, not two —
"not yet examined" is the normal case of a system DLL nobody has asked
about, and calling it "no symbols" would report a failure that did not occur.

**Verification.** The DAP's full-flow case is extended with the expansion and
with `modules`, and one mutation —`expandable` always false— turns it red. Two
attempts: the first two versions **did not compile**, which is the trap that
TESTING.md documents and that had already bitten earlier in this very session.

### The range gaps, and what an `S_DEFRANGE` really says

Going after point 11 —"an uninitialized local prints as if it had a
value"— the first thing was to measure instead of assume, and the assumption noted here
before **was false**. It is not that LLVM emits `FULL_SCOPE`: it emits ranges, and in `main`
they are these (rva, Debug build):

| local | range |
|---|---|
| `init` | 10f117–10f129 |
| `base`, `count`, `list`, `i` | 10f117–10f6ac (**the whole body**) |
| `args` | 10f241–10f29e, **with a gap at +0x2a of 26 bytes** |
| `r` | 10f640–10f67e |

Two things come out of that.

**An `S_DEFRANGE` is not a lifetime range, it is a *location* range.** It says
where the value is, not since when it makes sense. That `list` appears live from
the prologue is true in the sense CodeView gives it —that stack slot is its own
for the whole function— and says nothing about whether it has been written yet. The code's
comment claimed the opposite, and that wrong reading is exactly why the
hole had not been seen.

**And a real bug: the gaps were ignored.** Each record can be followed by a
list of `LocalVariableAddrGap` — sub-ranges where the location is **not**
valid, because the compiler moved the value or has not yet filled the slot. They were read as
padding and thrown away, so the debugger reported the variable as live inside
its own holes and rendered it from a place the debug information
says not to read. `args` has exactly one, and it starts at the address
of `main.zig:123`: there it printed `.{ "testee.exe" }` — **correct
by luck**, because the stack slot still contained it. It is the worst kind of
correct: it stops being so without warning.

Fixed by splitting the range at the gaps (`appendLiveRanges`), which keeps
`Local` a flat value and `isLiveAt` a comparison: a range with a hole becomes
two locals with the same name, and at most one contains a given pc.

And a presentation decision that matters as much as the fix: a variable
outside all its ranges **is reported**, not discarded. Before, it disappeared from the
list, and a variable that is there in the source and missing from the list leaves the
user guessing whether the debugger lost it, the optimizer removed it, or the scope was
misread. Now it appears as `<not available at this instruction>`.

#### The other half cannot be fixed here

`list`, `i` and `count` still show garbage at `main.zig:123`, and there is no way
to avoid it with a `.pdb`: **declaration lines** would be needed, and CodeView
does not store them for locals — `S_LOCAL` carries type, flags and name, and nothing else.
DWARF does (`DW_AT_decl_line`), which is why GDB and LLDB get it right where this
cannot. It stays documented, like the `i24` case, instead of papered over: when
the phase 9 backend exists it closes on its own.

**Verification.** One MCP case and one mutation —skipping the gap list
again— red. The assertion that pins it is not that the new text appears but
the `forbid` list with `testee.exe"`: the value the old code read from the
excluded range.

### And the measured limit of `check-linux`

The gate catches **OS-specific linkage and declarations** — an
`extern "kernel32"` in the core turns it red. It does not catch every mention of a
Windows type: `std.os.windows.HANDLE` is an alias of `*anyopaque` and compiles
anywhere. It is good for what it was made for (proving the separation exists), not
as an absolute guarantee.

---

---

The per-phase write-ups this plan accumulated while phases 0–9 were being closed —
what was built, the measurements, and the hardening session — were pruned once the
phases were done. They live in this file's git history; the lessons that still
bind are in [CLAUDE.md](CLAUDE.md) and in the pending list above.
