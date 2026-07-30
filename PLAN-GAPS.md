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
| Debugger-expert audit: 6 concrete defects | ✅ done — see below |

`zig build test` → 184/184 green. `zig build integration` → 71 cases: 70 ok, 1 gap,
0 failures (35 CLI, 25 MCP, 8 DAP, 1 attach, 1 post-mortem).
`zig build bench` → the Phase 1 measurement. `zig build check-linux` → the core compiles
without Windows.

And on Linux, actually running: `zig build linux` cross-builds the artifacts, and in WSL
`test-linux` → 160/160 green and `integration` → 12/12 (1 gap). **Phases 0–9 complete**,
with one named hole in 9b: the location lists.

### Inline frames on Linux ✅ DONE

The last thing 9b was missing. Measured on the Linux `testee-release`, four levels
of inlining where before there were none:

```
* #0  0x101e6df in printIntAny__anon_9958 [inlined] at Writer.zig:1533
  #1  0x101e6df in printInt [inlined] at Writer.zig:1533
  #2  0x101e6df in printValue__anon_9820 [inlined] at Writer.zig:1533
  #3  0x101e6df in print__anon_26739 [inlined] at Writer.zig:612
  #4  0x101e6df at Writer.zig:1533 in main
```

And each level's locals are its own: `frame 3` shows `print`'s `w`, `frame 0`
shows `w` and `buf`. In an optimized Linux build, with
`w: *Io.Writer = 0x1083bc8 -> .{ ... }` rendered in full.

**The first thing that had to be done wasn't code:** `build.zig` didn't build any
optimized ELF, so **no Linux case ran against optimized code**. Inlining,
epilogues and register-held locals only exist once the optimizer has run,
so there was no binary against which to look at any of that. A function that
nobody can aim a test at is a function nobody can assert.

**Two passes over the DIE tree, and this is what was learned by measuring:** a
variable inside an inlined body has neither `DW_AT_name` **nor** `DW_AT_type` — only
`DW_AT_abstract_origin`, and both are there. Without following it, those variables
dropped out entirely (they weren't misattributed: they were lost), and with the name
but without the type they came out as `? = <unknown type 0x0>`. The abstract instance
is not guaranteed to come earlier in the unit, so the first pass only records names
and types by DIE offset.

**A bug this work made visible, and which was already in the previous commit:**
`std.debug.Dwarf` puts `DW_TAG_inlined_subroutine` into `func_list` alongside the
real subprograms — its own `getSymbolName` walks the list backwards on purpose,
to prefer the inlinee. Correct for naming an address, wrong for a function
table. The result was a backtrace that named the **physical** frame with something
inlined inside it (`#4 in printIntAny` where the machine frame is `main`), and
`main` appeared nowhere. `dropContainedFunctions` filters it by the property
that the `std` comment describes: an inlined range is strictly inside its
caller and a physical function is never inside another. Along the way it fixed `#5`, which said
`callMain` when `callMain` was inlined into `posixCallMainAndExit`.

**And a use-after-free, caught by a segfault on the first attempt.** The
names of the inline sites pointed into the file buffer, which `Symbols.load` frees
on exit — exactly the failure the header of `Dwarf.zig` already had written down:
"renders as perfectly ordinary function names until it doesn't". `resolvedName`
now guarantees arena memory.

**What's missing, by name:** the sites whose extent is a `DW_AT_ranges` instead of a
`low_pc`/`high_pc`. They are 28% —measured, 3418 of 12398— and travel counted in
`Diagnostics.inline_sites_skipped`, so that a backtrace with fewer source links than
the program has gets a reason and not a shrug.

**One thing I didn't clear up:** with the mutant that disables range emission, besides
the new case, a Debug-build case that shouldn't depend on it also failed. The clean build
passes 12/12 twice in a row, so it's not a regression, but I don't know why it failed and I
haven't chased it.

### Disassembly on the three surfaces ✅ DONE

`disas` was born in the CLI only, and that's a feature two thirds of the product
didn't have: the CLI is the surface that gets used the **least** in a final product — the DAP is
how a person uses it and the MCP how an agent uses it, and for an agent the
disassembly is precisely what makes optimized code tractable when the
source information runs out.

The decoding moved to `Debugger.disassemble`, so the core produces the data and
each surface lays it out. The CLI stayed byte-for-byte the same, which its own
integration case proves.

**What made the feature unreachable, and it wasn't the disassembler.** VS Code anchors the
view on the frame's `instructionPointerReference`, and we weren't emitting it — so announcing
`supportsDisassembleRequest` would have offered a view no editor can open. The
capability and the reference are one change, not two.

**Disassembling backwards**, which is what an editor asks for (negative
`instructionOffset`). You can't subtract bytes: x86 instructions are variable-length, and
starting a few bytes earlier lands in the middle of an instruction and decodes plausible
garbage that resynchronizes on its own further ahead. It's solved by anchoring at a point that **is** an
instruction boundary —the start of the function containing the address— and walking
forward. With no function to anchor to, the answer starts from the requested address: less
context, never invented context.

And the DAP's `startFrame`/`levels`, which were being ignored: a client asking for one frame received
all of them, and `totalFrames` said the page size instead of the stack depth.

**Two tests that turned out to be blind, and how it was seen.** The backwards-context one passed
with the anchoring logic disabled: with 24 instructions the listing runs into the
next function, whose prologue also has `push rbp`. With the window reduced to 8
—`add` has a dozen instructions after the pc, so going forward it doesn't reach
another prologue— the mutant dies. And one expectation was in the wrong order
(`"instruction"` comes before `"location"` within an entry), which is what took so long
to see because **the harness dumped nothing** for the substring cases: it said "X missing"
without showing what arrived. Now it dumps the last 4 KB, bounded because one case sends two
megabytes on purpose.

### Disassembler and `disas` ✅ DONE

Three pieces, in three commits, each stable on its own: the length
decoder, the mnemonics and operands, and the command.

**The command.** `disas [address] [n]` and `u`, both spellings, because the users
of this come from gdb/lldb and from WinDbg. By default it starts at the pc of the **selected
frame** and not the thread's: `frame 1` and then `disas` must show the caller,
which is the reason frame selection exists. It reads via `Debugger.readMemory`, which
is what makes a listing never show the debugger's own `0xCC` as
program code.

A detail that came out of **using it**: `disas 6` means six instructions, not
address 6. The CLI's address parser accepts bare digits as *hex* —a
deliberate convenience in `mem 1000`— and here that's the wrong reading. A bare number
on its own is a count; an address carries `0x`, or is `base`/`entry`.

**Validation, and it's the part that matters.** The complete listing of `main.add` on Linux
comes out **byte-for-byte identical** to `objdump -d`'s: all twenty instructions, and the two
computed targets (`0x1200a85`, `0x1025a50`, the latter with a negative rel32). That
listing is the proof, not the unit tests — which pin the same thing piece by piece.

**What has no integration test, and why.** The listing itself. The bytes column
isn't normalized, so an exact-transcription test would pin the *compiler's
codegen* and would break on every Zig update for reasons unrelated to this code.
What is pinned is what belongs to the debugger and doesn't depend on codegen: that an
unreadable address is refused instead of printing an invented line. The text of the
instructions is covered by the unit tests against `objdump`.

**What's missing and is deliberate:** SSE/AVX are measured and not named (`(unknown)`).
Length and name are separate answers precisely for this: the listing stays aligned and
all following instructions stay right, which is strictly more useful than
refusing to print the line. Naming one wrongly is what poisons the page.

### x86-64 length decoder ✅ DONE, and with it the epilogue bug

[x86.zig](src/x86.zig): leaf module, no dependencies beyond `std`, because it's
needed by `core/Debugger.zig` (was this a `call`?) and `symbols/Unwind.zig` (are we
in an epilogue?) — and living in either of the two would invert the layers.

**Length and a few identities, not a disassembler.** Everything that was
blocked on "we don't know how to decode instructions" was blocked on *length* and a
handful of opcodes, not on printing operands. The mnemonics are separate work
(a `disas` command) and nothing above waits for them.

Validated three ways, and the third is the one that matters: six tests of hand-written
cases; **a walk of the entire `main.add` compared against `objdump`**, which is
the only one that can catch a consistently wrong decoder — if any
length is wrong, the walk falls into the middle of an instruction and the test fails on the
total, no matter which one was misread; and mutation at the two silent points
(`mod=0/rm=5` is `[rip+disp32]` and not "no displacement"; REX.W beats `0x66`), each
one caught by two tests.

Already wired into `stepLine`: `next` **asks** whether the instruction was a `call` instead
of inferring it from rsp having dropped 8. Verified by mutation —changing `.call` to
`.push` turns "stepping over a call stays in the caller" red— so the
decoder is on the live path and not just compiled.

**Correction of what I said when planning it, kept because it explains the order:**
I claimed the lengths would close both bugs. They closed the `next` one directly;
the epilogue one needed a second pass, because *simulating* an epilogue asks for
values the decoder didn't give — which register a `pop` pops, which register the
`mov rsp, reg` comes from, and the base and displacement of a `lea rsp, [reg+disp]`. All of that
is there now, and with it `Unwind.epilogueStep`.

**A latent bug that came out while extending it**, and which was in the already-committed
version: the "is this rsp?" checks were `rm == 4` and `reg == 4` without looking at the REX bit. With
REX.B set, `rm == 4` is **r12** — so `add r12, 8` was reported as a stack
adjustment and `lea r12, [..]` as a frame restoration. Narrow, and exactly of the
plausible-and-false class: an epilogue walker would have dismantled a frame over an
instruction that doesn't touch the stack.

**The epilogue (`Unwind.epilogueStep`).** `.pdata` describes the *prologue* and the
unwind replays it in reverse; inside an epilogue the program has already undone
part of it, so replaying it whole on top anchors on a register that's no longer valid.

The symptom was **not** a wrong frame, and this is what it took measuring to
find it: stopped at a function's `ret`, `bt` gave **a single frame**. The entire
stack disappeared, because `pop rbp` had already restored the caller's rbp, the
reconstruction anchored on it, an absurd address came out and `looksLikeCode`
rejected it — which is the safety net doing its job and hiding the cause.
Measured on the `testee`, before and after, and pinned as an integration case.

It's recognized **forward**, because an epilogue is only identifiable by what
*follows* the rip: at most one stack restoration, then only `pop`, then `ret`.

And a deliberate limitation: **a `jmp` is not accepted as a terminator.** A tail
call does end an epilogue, but accepting it would let any unconditional `jmp`
in the middle of a function pass as an epilogue —a loop edge, a jump to a common
exit block— where the stack is *not* dismantled; and treating one of those as an epilogue reads
`[rsp]` as a return address and invents a caller. Losing tail-call
epilogues is the cheaper mistake of the two.

A note about the tests, so nobody reads them as more than they are: the
`mov rsp, rbp` case **does not distinguish** the new path from the old — stopped at the *first*
instruction of the epilogue nothing has been undone yet, so replaying the prologue happens
to be right by accident. What distinguishes them is the mid-epilogue case. Verified by
mutation: disabling `epilogueStep` leaves the first one green and turns the second red, plus
the integration case.

### Phase 9b — the DIE walk ✅ DONE

[DwarfInfo.zig](src/symbols/DwarfInfo.zig): abbreviation table, traversal of the
DIE tree, locals, globals and types. What was needed for Linux to stop being
an addresses-only tool. Measured on the real `testee`:

```
before:  no locals available: NoSymbols
after:   a: i32 = 0    b: i32 = 10    result: i32 = 0
         numbers: [4]i32 = .{ 10, 20, 30, 40 }
         slice: []const i32 = .{ 20, 30 }
         origin: Point = .{ .x = 3, .y = -7 }
         message: []const u8 = "hello from the debuggee"
```

**Two things made the work much smaller than it looked**, and both were
verified with `readelf` before writing a single line, because both were
architectural blockers if they came out the other way:

1. The frame base Zig emits is `DW_OP_reg6 (rbp)`, not `DW_OP_call_frame_cfa`, and
   the locals use `DW_OP_breg7 (rsp): 16` directly. That is, a (register,
   displacement) pair — exactly the model `Symbols.Local` already had. With the CFA
   it would have taken running the CFI VM at the current pc and carrying a new field through
   all of `FrameView`.
2. A type reference doesn't need resolving: a type index in `Symbols` is an
   opaque u32 and a DWARF reference is a DIE offset, so the offset *is* the
   index (biased by `type_index_bias`, because below 0x1000 lies CodeView's
   simple-type space and `Types.resolve` answers from there without consulting anything).
   That eliminates forward references as a problem and leaves the traversal in a
   single pass.

**The rule the file is built on.** Walking a DIE tree is
skipping attributes whose length you have to know. A single mismeasured form makes
all subsequent DIEs be read from the middle of the previous one, producing names,
offsets and types that are structurally valid and all false. So an unknown
form doesn't get a guessed length: **it abandons the compilation unit by
its name**, and the number of abandoned units travels in `Diagnostics` so that
"locals are missing" isn't confused with "the program doesn't have any".

What was reused instead of duplicated: `Types` (with `forTesting` renamed to
`fromEntries`, because a production path calling something named `forTesting`
invites someone to "clean it up"), the expression evaluator, and the entire value
renderer. `numbers[2]`, `origin.x` and the Zig formatting of slices and optionals
work on Linux without a single new line in `Value.zig`.

**Two bugs this work found, one of them mine:**

- An array's `DW_AT_count` lives in the `DW_TAG_subrange_type` child, not in the
  `array_type`. Looking for it in the array, every array came out `.{  }` — and an empty array
  is something perfectly plausible for a program to have. Verified by
  mutation: removing `array_type` from `collectsChildren` turns the test red.
- The LEB128 shift counter was a `u6`, the exact width of a
  u64 shift. `shift + 7` overflows as soon as it reaches 57, and
  `@min(shift + 7, 63)` saves nothing because the addition happens first. A burst of
  continuation bytes is a corrupt section, not a rarity, and this blew up
  before it could return `Truncated`. It was caught by this same file's hostile test.

**What's missing, by name:** location lists — a variable whose `DW_AT_location`
is a loclist is omitted instead of followed; omitting is honest and it's less than what the
file says. (Inline frames were also missing when this was written, and they're in now:
see "Inline frames on Linux".) `DW_FORM_strx*` is rejected on purpose: resolving it
needs the unit's `DW_AT_str_offsets_base`, and a wrong base returns *a
different real name* from the pool, which is the most misleading answer available.

**A discrepancy between formats, measured and not assumed.** In the `testee`, CodeView
describes `pointer: *const Point` in the slot containing the pointer and this build's
DWARF describes it in a slot containing a copy of the structure —
confirmed by reading the memory at that address with `mem`. Windows prints an
address; Linux prints the structure's bytes read as a pointer. It's not a
reader bug: each side honors what its format says.

And the unbounded wait in `stopTheWorld`/`freezeAll` is closed
(`waitForThread` + `freeze_timeout_ms`): a thread that doesn't stop within two seconds is left
running and noted as running, which is what `lockWorld` already documents as
acceptable. **Not covered by test**: building a thread in D state reliably is not
portable, so the timeout branch isn't exercised.

And the XMM limit is **closed** (it was point 15, first piece of W3): the case that
"didn't show up" sweeping the optimized build did exist — `ratio` lives in XMM6 two
stops after the first one, at the second location of `break inspectMe`. The
per-frame trust decision was resolved with a null: `Registers.xmm` is
`?[16]u128`, `registersFrom` does **not** carry it into unwound frames, and
`xmmBytes` refuses without a bank — so an outer frame says "not available" instead
of serving the live thread's XMM under another frame's name.

### Debugger-expert audit — what came out and what was done

Six concrete defects, each with its mutation-verified test, and one functional
gap that was the largest remaining on Windows.

1. **Register-held locals were never read** (`Debugger.localsIn`, `Symbols.registerBytes`).
   The CodeView register was in the `Local` and the frame's registers in
   `FrameView.regs`, and `<held in a register>` was printed anyway. In
   `ReleaseFast` with `omit_frame_pointer` —the build this debugger exists to
   handle— that's where most locals live, so `locals` was a list of
   names. Now it renders through the same path as everything else (a `Context`
   that serves the register's bytes), and the name resolver returns the value,
   so `print count`, arithmetic and **breakpoint conditions** on those
   variables work. Measured: `count: u64 = <held in a register>` → `count: u64 = 3`.
   Includes the subregister table (`AL`, `EAX`, `R9D`…), without which the common case
   —an `i32`, which is recorded as `EAX` and not as `RAX`— still didn't resolve.
2. **Overflow panic when writing memory** (`Debugger.overlapOffset`).
   `address + bytes.len` in u64: `debug_write_memory` near 2^64 killed the
   debugger before reaching the target.
3. **Quadratic DWARF load** (`Dwarf.boundLineRows`). It scanned every function
   for each line row, eagerly at startup: ~10⁹ comparisons in a realistic
   binary. Now it's a linear two-pointer walk with a running maximum
   of `rva_end`, which additionally takes the *outer* end when there are nested ranges.
4. **`resolveImagePath` failed silently** (`linux.zig`). It was the only silent
   degradation left, and it didn't look like a path problem from anywhere
   else: unknown image base, the executable registered *twice* (the second
   entry winning the address lookups) and a session without a single symbol without
   a word of warning. Now it refuses by name, and `mainImageBase` too, instead
   of returning 0 —which is an address.
5. **Double `close` of descriptors in the Linux launch.** The `errdefer` closed
   both ends of the pipe after ownership of each had passed
   elsewhere. Ownership is now transferred explicitly.
6. **`next` could mistake a `push` for a `call`**
   (`Debugger.looksLikeReturnAddressFor`). `same_func` is false when *either* of
   the two sides has no symbols, so in undebugged code the check
   reduced to "rsp dropped 8" — and the pushed value was read as a return
   address, a breakpoint was planted on it and the program was resumed toward it. Without a disassembler
   there's no way to distinguish the two instructions, but there **is** a way to check the
   value: a `call` pushes the address right after itself, so it has to
   fall within the 15 bytes following the pc. That needs no decoding at all.
7. **`DW_CFA_undefined` in column 16 didn't end the unwind**
   (`EhFrame.stackEndsHere`). It's how CFI says "the stack ends here" and every
   thread entry point emits it; it was treated as "the register keeps its value", which
   led to reading `[cfa-8]` as a return address. **Honesty about this: I don't
   have an observable reproducer.** In the `testee` the backtrace is identical before and
   after, because `looksLikeCode` cuts the walk right afterwards. The fix is
   correct per the specification and removes the dependence on that safety net
   —whose result depends on what garbage sits above the outermost frame— but
   nobody has seen the invented frame.

Minor, from the same sweep: `@intCast(address - base)` to compute an RVA panicked
for an image over 4 GiB; it's now `moduleRva`, which refuses.

What the audit did **not** change, and W3 did: `CONTEXT_FULL` in `windows.zig` used
`CONTEXT_SEGMENTS` (`0x4`) where amd64 puts `CONTEXT_FLOATING_POINT` at `0x8` — every
XMM came back as zero, which renders as a believable `0.0`. Closed as point 15; the
TLS variables that were mixed in there are a separate mechanism and now point 33.

(The other thing this audit left open —`stopTheWorld`/`freezeAll` waiting without a timeout,
which hung the debugger without diagnosis on a thread in D state— is closed:
`waitForThread` + `freeze_timeout_ms`.)

Three session modes: `bugzap <exe>`, `bugzap --attach <pid>` and
`bugzap --open <dump>`.

---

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
| ~~6~~ | ~~**Epilogues in unwinding**~~ | ✅ done — it needed the decoder, and it exists: see "Disassembler and `disas`" | |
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

## Hardening: brute-force session against the surfaces

Phases 0–5 were verified by mutation, but only from the inside: the tests
enter through the functions, not through the protocol. A session driving the binary
over MCP and DAP with hostile input produced **eight defects** — six on the
machine surfaces, which is exactly where the harness did not reach, and one in the
harness itself.

| Severity | Defect | Why it mattered |
|---|---|---|
| **Crash** | `debug_read_memory` with `length: -5`: `@intCast` from i64 to usize panics and **takes the whole session down** | The trap TESTING.md already documented, in the only place where a number arrives from outside unchecked |
| **Hang** | A line longer than 1 KiB left the REPL **spinning at 100% CPU** forever, with the debuggee suspended | `takeDelimiter` consumes nothing when it fails, so every pass hits the same thing. Reachable by pasting a long expression |
| **False answer** | After the process ended, `bt`, `regs`, `threads` and `watch` **kept answering** | The handles outlive the process, so Windows served registers and the unwinder walked a stack. Indistinguishable from a live answer: this project's most expensive failure |
| **Crash + DoS** | Four malformed-header variants killed the DAP adapter, and `Content-Length: 999999999999` tried to reserve **1 TB** | A length from outside driving an allocation. A bad frame is not a reason to end a session |
| **Silent death** | An MCP request bigger than the buffer ended the server **without saying anything** | For an agent, the debugger disappears without explanation |
| Lies | `debug_set_breakpoint` promised hex addresses in its description; the core resolved them as function names → `FunctionNotFound` | A surface that documents what it does not do is worse than one that documents less |
| Robustness | `mem 0x0 999999999` allocated a gigabyte on request, and with more it failed by **printing nothing** | "Nothing" reads as "that memory is empty" |
| **Hang (in the harness)** | The watchdog was disarmed **before** `child.wait`, so a child that does not finish hung the suite with no timeout | The guarantee the watchdog existed to give. It was uncovered by the REPL hang's own mutation: two dead runs before seeing it |

And a ninth, while writing the complete coverage: **evaluating a local after the
process ends said `UnknownIdentifier`**. The resolver failed silently,
fell back to searching globals and then function names, and answered "that
variable does not exist" when the truth was "that process does not exist". It costs losing
post-mortem arithmetic (`1 + 1` no longer answers with the process dead); a
fair price for not saying that.

### What this changed in the harness

The integration tests gain a second case type, `mcp_cases`, which speaks
JSON-RPC against the binary. Without it none of these defects was pinnable: the REPL
**exits its loop** when the debuggee ends, so the state "live session,
dead process" only exists in MCP and DAP.

Two details of those cases' design:

- Substrings are compared **in order**, not the whole transcript: the responses
  carry addresses and pids inside.
- There is a `forbid` list. It is the one that pins the false-answers defect: the
  assertion is not "it says ProcessExited", it is **"no register dump
  appears"**. A bare `expect` would not have caught the mutation.

And the DAP's framing parser gets a real unit test: the header is fed to it
through an in-memory `Reader.fixed`, with no process.

### The coverage, now complete

**Nine initial MCP cases for the then-fourteen tools.** What is covered and why that
choice:

- **Real values, not just absence of crash.** The inspection case demands
  `slice: []const i32 = .{ 20, 30 }`, `origin: main.Point = .{ .x = 3, .y = -7 }`
  and the pointer to a tagged union followed to `.{ .circle = 2.5 }`. On this
  surface a wrong number is the expensive failure, not the crash. And a `forbid`
  list with `<unavailable>`, `<unknown type` and `<unreadable>`: a degraded
  rendering is the silent loss of the very thing the project exists for.
- The **four stepping modes**, with the `location:` of each landing.
- **Conditions, ignore counts and logpoints**, which Phase 4.2 had not tested
  here at all. The logpoint carries `forbid` with `Stopped at breakpoint`: the
  assertion is that it did **not** stop.
- The **four watchpoint slots** with sizes taken from the type (4 for an
  `i32`, 8 for an `f64`, 1 for a `bool`), the fifth rejected, the 16-byte one
  rejected, and the freed slot reused.
- The **thread list** in creation order, and `select`/`thread_id` with a
  nonexistent id. The happy path of those two came later, when the harness learned
  to chain responses.
- The **protocol level**: unknown method, unknown tool, unreadable JSON,
  and a notification without an `id` that must **not** receive a response.

Verified that they are not empty: breaking slice detection in `Value.zig` fails the
inspection case, and removing the new guard fails the post-exit case. The cases that
pin values are precisely the ones that turn decorative without warning.

### The DAP, and three more protocol defects

Five `dap_cases` cover an editor's complete flow. Writing them produced
three defects, all of form and all invisible to a tolerant client:

| Defect | What the editor saw |
|---|---|
| `stackTrace` responded `success: true` with **`"stackFrames":""`** — an empty string where the protocol requires an array (`&[_]u8{}` is a `[]const u8`, and that serializes as a string) | The stack panel **blank**, which reads as "this thread has no stack" and not as "the request failed". Now it is an error with its reason |
| `"body":[]` in every response without a body | `.{}` in Zig is an empty tuple and serializes as an array. The protocol says object |
| Same in the `initialized` and `terminated` events | idem |

The first is the usual one in another disguise: a response with `success: true`
that says nothing, instead of a failure that does.

And `finish` reported **`Stopped at breakpoint`**: it reaches its destination by planting a
temporary breakpoint, and calling that "hit a breakpoint" attributes the stop to
an address the debugger chose. For an agent it read as one of its own
breakpoints firing. Now it is a `.step`; a user breakpoint *inside*
the callee is still a breakpoint.

### A veto that should not exist

Looking for that, something worse came out. `finish` and `next` plant their breakpoint at the
return address, and if the user has a breakpoint there **with a false
condition**, `shouldStop` vetoed it: execution ran right past the place we were
going to. `finish` kept going until some later stop and `next` kept
single-stepping until it exhausted its budget. Closed with `internal_target`: the
user's policy governs their breakpoint, but it cannot veto our arrival.

It remained **without an automated test** due to a harness limitation: a user breakpoint
is needed at *exactly* a return address. Lines do not work
— `addressForLine` gives the first address of the line, and the return one
is in the middle—, and a raw address depends on ASLR. **It is now covered**: see
the next section.

### The harness chains responses

Three holes had the same cause: the cases could only send values they
made up, and the interesting states are reached with values that **only the
debuggee knows** — a return address, a tid the OS hands out.

`{AFTER:<literal>}` in a request is substituted with the token following the
**last** occurrence of `<literal>` in what the surface has answered up to
that moment. The runner no longer writes everything at once: it reads **on
demand**, and only while a marker remains unsatisfied. That is deliberate — a
notification receives no response, so a runner that expected one response per
request would hang on the first one. And the watchdog is now armed **before** the first
request, because a chaining case blocks reading *while* it is still writing.

The expectations also accept markers, and that is what makes them
interesting: a case can pin a **relationship between two responses** instead of
the mere presence of something. `address: 0x{AFTER:#1 0x}` says "it landed at the
address the backtrace called frame #1", not "it landed at some address".

Three new cases with that:

| Case | What it pins |
|---|---|
| The veto above | User breakpoint at the return address the backtrace gave, with condition `1 == 2`, and then `step out`. It arrives, reports it as `Stepped.`, and at that same address |
| Happy `debug_read_memory` | Dump at the `rip` that `debug_registers` gave, labeled with the address that was requested |
| `select` by real tid | Selects the worker by the id the list just printed, and the following backtrace is **the worker's** — the selection moves what the other tools report, or it is decoration |

And a small defect came out of the three: **a zero-byte read failed with
`ReadMemoryFailed`**. `ReadProcessMemory` returns an error for zero length, and
passing that upward says "this address is unreadable" about an address that
may be perfectly fine — a false diagnosis about memory, which is exactly
the kind of answer that sends someone chasing the wrong bug. A request for zero
bytes is already satisfied.

Four mutations, four red: bringing the veto back, bringing the zero-length
failure back, making `selectThread` accept without moving the selection, and labeling
the dump with the address **shifted by one byte** — this last one is what proves
that the relationship is being checked and not just the presence of a hexdump.

### Verification

114 tests (a battery of 8 assertions on `readMessage` and one on
`parseHexAddress`) and **36 integration cases**: 18 CLI (one of them a known
gap), 12 MCP and 5 DAP.

A process lesson, not a code one: while mutating `main.zig` I restored with
`git checkout --`, which also took **two uncommitted fixes** in the same
file. Restore from the copy the script itself makes, never from git,
while there is uncommitted work.

---

## Phase 0 — Safety net and cheap bugs

Without this, every subsequent phase risks invisible regressions.

### 0.0 The test harness was broken ✅ DONE

`build.zig` rooted `addTest` at `src/main.zig`. Zig **only collects the `test`
blocks of the root file** of the compilation: the tests of any file reached via
`@import` are silently ignored and the build reports success. Verified with a
canary: an `expect(false)` in `Symbols.zig` came out green.

Fixed with `src/tests.zig` as root, which explicitly references every module
under test. **Every file with tests must be listed there or its tests don't run.**

### 0.1 Unit tests without a live process ✅ DONE (22 tests)

They cover `fileMatches`, `sectionRva`/`sectionRvaSlice`, `Local.isLiveAt`,
`localAddress`, `decodeBasePointer`, `readUnsigned`/`readSigned`,
`readUnsigned128`/`readSigned128`, `isErrorSet` and `simpleType`.

Every assertion was verified by **mutation**: the code was broken on purpose and
it was confirmed the test goes red. 16 mutations applied, 16 red, none blind.
Two initial "greens" turned out to be failures of my own mutation script
(mutations that didn't compile, counted as passing), not blind tests.

#### Real bugs found and fixed

| Severity | Bug | Where |
|---|---|---|
| **Crash** | `readSigned` declared `bits: u6`, which cannot represent 64: **every 8-byte value** — any `i64`/`isize` of the debuggee — panicked. The `if (bits == 64)` branch was unreachable dead code. | [Value.zig](src/core/Value.zig) |
| **Crash** | `readUnsigned`/`readSigned` with 16 bytes (`u128`/`i128`) panicked in the `@intCast` of the shift. Reachable: the `.integer` branch uses a `[16]u8` buffer and only rejects `> 16`. | [Value.zig](src/core/Value.zig) |
| **Crash** | `readSigned` with 0 bytes (`u0`/`i0`) overflowed in `bits - 1`. | [Value.zig](src/core/Value.zig) |
| **Crash** | `sectionRva`/`sectionRvaSlice` overflowed `u32` when adding base + offset. A corrupt `.pdb` took down the entire session instead of discarding one symbol. | [Symbols.zig](src/symbols/Symbols.zig) |
| Correctness | `u128`/`i128` were not mapped in `simpleType` (`T_OCT` 0x14 / `T_UOCT` 0x24): they rendered as `<unknown type 0x14>`. The 128-bit path was dead code until it was fixed. | [Types.zig](src/symbols/Types.zig) |
| Correctness | Any type index with mode bits 7–15 was interpreted as a pointer, fabricating a plausible `*anyopaque` instead of admitting ignorance. | [Types.zig](src/symbols/Types.zig) |
| Correctness | `fileMatches("", "")` returned `true`: an empty query matched. | [Symbols.zig](src/symbols/Symbols.zig) |

Note on the fix for the crashes: the first attempt introduced a new bug.
`@min(bytes.len, 8)` does **not** return `usize` — Zig narrows the result type
to the range of possible values (`u4` here), so `n * 8` overflowed in `u4` for
any `n > 1`. The tests themselves caught it; hence the explicit `const n: usize`.

#### Limit discovered, not fixable at this layer

Non-standard-width integers lose their width in CodeView: `i24` arrives as the
primitive `i32` (0x74) and `u3` as `u8`. With `minInt(i24)` the debugger prints
`8388608` instead of `-8388608`, because the sign bit is at bit 23 and the
information to locate it no longer exists in the `.pdb`. There is nothing to
recover without better debug info; it stays documented rather than papered over.

### 0.1b Expansion of `testee/` ✅ DONE

The test program's types were all "reasonable" (`i32` at most), which is exactly
why the `i64` crash sat there undetected. Added `i64`, `u64`, `u128`, `i128` and
`i24` with extreme values (`minInt`/`maxInt`), chosen to break the reader, not
to be realistic.

### 0.1c Remaining unit tests ✅ DONE

Ordered by value. All of this is tested without launching a process.

**1. `Value.format` with a fake memory reader.** ✅ DONE — 15 tests.

`Types.forTesting(gpa, entries)` builds the type table from literals, and a
`FakeMemory` over a fixed `[]const u8` acts as the address space. Covered:
slices (text vs list, null `ptr`, `len` 0, absurd `len`), optionals, tagged
unions (active variant and tag out of range), error unions in both directions,
normal structs, arrays, pointers, cyclic type against `max_depth`, string
escapes and truncation, unmapped memory, and unknown type index.

One production change was necessary: `resolve` checked the bounds of `offsets`
**before** consulting `cache`, so an instance without records returned null.
Now the cache goes first — which is also the hot path (every member of every
rendered struct passes through there). Verified end-to-end that the real
rendering did not change.

7 mutations applied on the render paths (ignore the `some` flag, pin union
variant 0, prefer payload over error, treat `[]const u8` as a list, remove the
length guard, not distinguishing a null pointer, `max_depth` effectively
infinite): 7 red.

**2. `Types` with malformed TPI streams.** ✅ DONE — 10 tests.

A helper builds TPI streams byte by byte (24-byte header + length-prefixed
records). The existing checks withstood the impossible headers and the
truncated records, but there were four real holes:

| Severity | Bug | Fix |
|---|---|---|
| **Stack overflow** | An `LF_MODIFIER` (or `LF_POINTER`) whose target type is itself recurses to death. The cache doesn't break the cycle because `resolve` writes it **after** `parseRecord` returns. | `resolve_depth` capped at 32 |
| **Stack overflow** | The same with an A→B→A cycle, which a single-step self-reference check would not catch. | ditto |
| **Panic** | `@intCast(bytes)` from u64 to u32 in the size of arrays and structs: a corrupt numeric leaf (large `LF_UQUADWORD`) took down the session. | `castSize` → `.unknown` if it doesn't fit |
| **DoS** | The header declares the index range, and a corrupt one can request 4·10⁹ records: `ensureTotalCapacity` attempted ~17 GB. When mutating the fix to check it, the test **hung two minutes** instead of failing. | clamp by `stream_bytes.len / 4` |

Second blind test of the series, and of a different kind than the previous one:
a **tautology**. The overflowed-size test asserted `size <= maxInt(u32)` on a
field that **is** u32, so it also passed with the truncated value. Now it
demands that the record report itself `.unknown`. (The previous blind one,
`addressForFunction`, was not tautological: it got it right by fixture order.)

**4. `Type.size` for each `Kind` variant.** ✅ DONE — including `enumeration`
with unresolvable `underlying` (falls back to 4) and `unknown` (0).

**3. The `Symbols` lookups.** ✅ DONE — 11 tests. **Phase 1 is now unblocked.**

`Symbols.forTesting(gpa, base, files, rows, functions)` builds the table from
literals, sorting `lines` by rva just like `load`. They cover `lineForAddress`
(exact row, between rows, below the base, RVA out of u32 range),
`addressForLine` (path suffix, lowest RVA of the line, jump to the next line
with code, nonexistent line, unknown file), `functionForAddress` (half-open
range, gaps), `addressForFunction` (exact beats suffix), `skipPrologue`
(second distinct line, and single-line function) and `findFunctions`.

8 mutations, 8 red — but two took a second attempt and the reason matters:

- One didn't compile (`u32 < 0`), and my detector counted it as passing. Same
  script failure as in Phase 0.1; the detector now distinguishes the three
  states.
- **`addressForFunction` came out genuinely blind.** The suffix loop keeps the
  *last* match, and in my fixture the exact name was listed after the qualified
  one, so it returned the right thing by accident even with the exact-match
  preference disabled. Fixed by listing `helper` **before** `util.helper`.
  General lesson: when a function has two paths that give the same result, the
  fixture must be ordered so that only the correct path gets it right.

#### Finding: `lineForAddress` had no upper bound ✅ CLOSED in Phase 1

The line table stored no end address, so **any** address above the last row was
attributed to that row. Real consequence beyond the line number:
`Debugger.looksLikeCode` uses `lineForAddress(addr) != null` to decide whether a
candidate return address is plausible code; without a bound, that returned true
for any value above the image base, and weakened the backtrace's guard against
garbage frames.

Closed with `LineRow.end_rva`, populated from `LineFragmentHeader.code_size`.
The `KNOWN GAP` test is inverted and extended: it now also covers the gap
*between* functions, not just the tail of the table.

### 0.2 End-to-end integration test ✅ DONE

`zig build integration` brings up the real debugger against the compiled
programs and compares a normalized transcript. It's the regression gate that was
missing: verified that it catches real breakage (breaking `skipPrologue` takes
down two cases).

Five cases in [tests/integration.zig](tests/integration.zig): breakpoint by
function + `bt` + `locals`, integer widths (`i64`/`u128`/`i128`, the one that
crashed), `next` over a call, and two on the optimized build.

**The artifact paths are passed in by the build**, not resolved from
`zig-out/`. That incidentally dodges the lock on the installed `bugzap.exe`
when the MCP server is running (see 0.2b).

#### Three things that cost more than expected

- **Filtering the debuggee's output.** In CLI mode the debugged program shares
  the descriptor, so its writes land at points that depend on the flush —
  sometimes glued to the middle of a prompt line. They are trimmed by marker
  up to end of line, and checked separately by content, not by position.
  The marker has to be **precise**: `iteration ` also appears in the *source
  code* the debugger prints for line 162
  (`std.debug.print("iteration {d}: ...")`), and a lax match split that listing
  in two. The real output has a digit after it, the source has `{`.
- **A single pipe, on purpose.** The debugger prints everything with
  `std.debug.print`, which goes to **stderr**, and the debuggee inherits the
  same handle; nothing comes out on stdout in CLI mode. Piping both and
  draining them in sequence would block as soon as the second filled its buffer
  while we wait on the first. `stdout = .ignore` and a single pipe eliminates
  the problem at the root.
- **Normalize only what varies.** Absolute addresses (ASLR), pid and tid. The
  **RVAs** are left intact because they are indeed stable and are exactly what
  you want to compare.

#### The two gaps are pinned, not ignored

A case marked `known_gap` **still requires an exact match**. It's reported as
`GAP` instead of `FAIL` so the build doesn't stay red, but if the behavior
improves the case fails and forces updating the expectation deliberately,
instead of silently blessing whatever comes out. Verified by simulating the
Phase 2 fix — and afterwards **for real**, when doing it: the case failed with
the explanatory message instead of blessing the improvement.

| Gap | What it does today |
|---|---|
| ~~**Phase 2**~~ | ✅ closed. It was: in `ReleaseFast` without frame pointer, `bt` returned **a single frame**. |
| **Phase 8** | `break add` on the optimized build **reports success and never fires**. The out-of-line copy of `add` keeps its symbol, but all the call sites are inlined, so that copy never executes and the program runs to the end. |

The second is worse than the audit anticipated. It's not "frames missing from
the backtrace": it's that the user sets a breakpoint, is told it was set, and it
never stops. A silent failure is worse than an error. It deserves a priority
bump relative to the slot Phase 8 has now; at minimum, detect the case and warn.

#### Bug found while writing the test

`printStop` showed the source line at the breakpoint, at the exception and at
the entry, but **not on `step`/`next`** — exactly when it's most needed, because
you've just landed on a new line. Fixed; one line.

### 0.2b Operational notes (so as not to trip again)

- **`zig build` to the default prefix fails with `AccessDenied`** when a
  `bugzap.exe` is running — typically the MCP server registered in
  [.mcp.json](.mcp.json), which Claude Code starts when opening the project. No
  need to kill it: `zig build -p <other_prefix>` and run from there.
- **A new test in a new file doesn't run** until it's added to
  [src/tests.zig](src/tests.zig). Without that the build is green anyway (see
  0.0).
- **Verify every test by mutation**, not just that it passes. The procedure
  that worked: break the production line by line number with `awk`, run, and
  demand red. Two learned cares: (a) confirm that the mutation was applied by
  comparing the line before/after, because a `grep` for the new text matches
  other lines in the file; (b) distinguish **doesn't compile** from **red** — a
  mutation that leaves an unused variable is a compile error, not a blind test,
  and counting it as passing gives a false "blind test".
- **`@min` narrows the result type.** `@min(x.len, 8)` is `u4`, not `usize`.
  Any subsequent arithmetic overflows in that narrow type. Annotate the type
  explicitly when storing the result.

### 0.3 Concrete bugs from the audit ✅ DONE

| Bug | Fix |
|---|---|
| `TerminateProcess` on an `undefined` `process_handle` if `deinit` runs before the first `CREATE_PROCESS_DEBUG_EVENT` | `?HANDLE` initialized to `null`. The handle arrives with the first event, so any failure between the launch and that moment passed through here. Detaching still applies: it only needs the pid. `readMemory`/`writeMemory` now fail with `error.ProcessNotStarted` instead of reaching the OS with a null handle. |
| argv joined with spaces without quoting | `buildCommandLine`, with the inverse rules of `CommandLineToArgvW`. 6 tests. |
| `same_func` compared by **name** | compares `rva_start`. Names are not unique: two `deinit`s from different modules, or a generic instantiated twice, share one, and confusing them made the stepping believe it never left the function. |
| `catch {}` swallowed `.pdb` parse errors | `Symbols.Diagnostics` counts modules and failures by category; the REPL warns once at startup. A half-read `.pdb` is no longer indistinguishable from a complete one. |
| `OUTPUT_DEBUG_STRING` discarded | It's read (A and W) and queued with the rest of the debuggee's output, so DAP and MCP receive it through the path they were already draining. |

#### The argv quoting: argv[0] doesn't play by the same rules

The test that uncovered it doesn't compare strings: it does a **round-trip
against `CommandLineToArgvW`**, Windows' real parser. That surfaced something an
equality test would not have seen: argv[0] does **not** get backslash escaping.
A `C:\dir with space\` quoted with the normal rules doubled the trailing slash
and the child received `C:\dir with space\\`. Windows paths cannot contain `"`,
so for the program it's enough to quote it.

#### Two more bugs, found along the way

- **`unload_dll` was translated to `module_loaded`.** Added `module_unloaded`
  to the `Target` contract. Today nobody consumes the event, but it would have
  poisoned the Phase 6 module registry just when it started being used.
- **In CLI mode the `OutputDebugString` was captured and not shown.** The REPL
  exits the loop when the process terminates, so draining at the start of the
  next command never reached the program's last words. The draining now lives
  in `printStop`, through which all stops pass, including `.exited`.

#### The test harness didn't compile the program

The `OutputDebugString` alignment error (`[]align(1) u16` doesn't match
`[]const u16`) passed `zig build test` green and blew up in `zig build`: the
test root didn't import `main.zig`, so nothing type-checked the CLI or the
DAP/MCP servers. Added to [src/tests.zig](src/tests.zig) — not for their tests,
which they don't have, but so that they get compiled.

---

## Phase 1 — Indexes: removing the O(n) ✅ DONE

The cheapest of all and the most noticeable in use. `stepLine` called
`functionAt` **per instruction**, and each call swept the full tables.

Everything is now built in `buildIndexes`, through which both `load` and
`forTesting` pass: that way the two tables cannot disagree on the order the
lookups take for granted.

- [`functionForAddress`](src/symbols/Symbols.zig#L849): `functions` sorted by
  `rva_start` + binary search. CodeView ranges **do** overlap (identical code
  folding, inlined copies), so after the binary search it walks backwards; the
  cutoff is given by `function_max_end[i]`, the maximum `rva_end` of the
  prefix, which bounds the backtracking to the actual overlap instead of the
  whole table.
- [`addressForLine`](src/symbols/Symbols.zig#L780): `by_file_line`, the same
  rows sorted by `(file, line, rva)`, plus `file_slices` to bound each file.
  The first row `>= requested line` is at once the earliest line with code and
  its lowest address, so the "next line with code" fallback comes for free from
  the same binary search. Only the file **names** are scanned linearly: they
  are a few hundred versus tens of thousands of rows.
- [`skipPrologue`](src/symbols/Symbols.zig#L905): binary search to the
  function's first row and cutoff at `rva_end`.
- [`addressForFunction`](src/symbols/Symbols.zig#L878): `function_by_name`, a
  map by exact name. The suffix match stays linear on purpose: it's
  interactive, not in the stepping loop. `findFunctions` likewise.

Also closed along the way: `LineRow.end_rva` (see above), and `TestRow` becomes
a named type so the benchmark can build tables.

### Measurement — the acceptance criterion

There's no 10k loop in the testee and adding one would shift the line numbers
the integration expectations pin, so the measurement is direct on the lookups,
which is exactly what the phase changed. `zig build bench`
([bench/lookups.zig](bench/lookups.zig)), ReleaseFast, 4000 functions / 60000
rows / 200 files:

| | linear | indexed | |
|---|---|---|---|
| `functionForAddress` ×200000 | 186 ms | 12.2 ms | **×15** |
| `addressForLine` ×2000 | 178 ms | 0.46 ms | **×385** |
| `skipPrologue` ×2000 | 7.2 ms | 0.12 ms | **×59** |

`functionForAddress` is the one that weighs in `stepLine` (one call per
instruction); `addressForLine` is the one that gains the most asymptotically
and is felt when setting breakpoints in a large binary. The linear versions
live in the benchmark, copied verbatim, so the comparison stays honest as the
code moves forward.

### Verification

69 tests (11 new or extended) and 17 mutations, all red except one deliberate:
disabling the `function_max_end` cutoff only worsens performance, not the
result. Five real holes the original fixture didn't cover, each closed with a
test before declaring the mutation dead:

- **Overlapping** function ranges and an **unsorted** table — the fixture came
  sorted, so neither the `sort` nor the backtracking were needed to pass.
- Files **interleaved** in the address space (what inlining produces): without
  grouping by file, a per-file search wanders into another file's lines.
- Two files matching the **same suffix** (`util.zig` in two directories): the
  tiebreak must be by line/address, not by interning order.
- Row with a **nonexistent file index** (truncated checksum table).
- `skipPrologue` on a single-line function **followed by another function**:
  without cutting at `rva_end` it returned an address outside the function.

And a repeated process trap from earlier phases: the first mutation attempt
used `python`, which isn't installed. The five initial "survivals" were
mutations **never applied**. The script now verifies the replacement happened
exactly once before believing the result.

---

## Phase 2 — Real unwinding via `.pdata` ✅ DONE

Unblocks `ReleaseSafe`/`ReleaseFast` builds, which is where you actually debug.
`backtrace` walked the RBP chain and `finish` assumed `push rbp; mov rbp,rsp`.

### 2.1 Reading the tables — [src/symbols/Unwind.zig](src/symbols/Unwind.zig)

Everything is read **from the image mapped in the process**, not from the file
on disk: the loader already applied relocations, the same path will serve for a
DLL once there's a module registry, and the whole module remains testable
against a synthetic image in a buffer without bringing up any process. Memory
access goes through a `Reader` (function pointer + context), which is what
makes that second point possible.

- PE exception directory (entry 3) → `RUNTIME_FUNCTION`s, sorted at load and
  looked up by binary search. The spec says they already come sorted; a binary
  search that misbehaves silently on a malformed image isn't worth that saving.
- Implemented codes: `PUSH_NONVOL`, `ALLOC_LARGE` (both variants),
  `ALLOC_SMALL`, `SET_FPREG`, `SAVE_NONVOL`, `SAVE_NONVOL_FAR`,
  `PUSH_MACHFRAME`. The `SAVE_XMM*` codes and the epilogue markers move neither
  RSP nor any integer register, but they **do** consume nodes: the count lives
  in a single `nodeCount` table because getting it wrong desynchronizes
  everything that comes after.
- `UNW_FLAG_CHAININFO` followed, with a depth cap.

### 2.2 The three rules that weren't obvious

- **The codes go from the end of the prologue backwards.** `SET_FPREG` is the
  last thing the prologue executes and therefore the **first** code; undoing it
  first is what recovers the frame base. The other way around, it clobbers the
  rsp the earlier codes had just computed. (My first fixture had it inverted
  and the test caught it.)
- **`count_of_codes` counts nodes, not operations.** `ALLOC_LARGE` takes two or
  three. (Second error of the same fixture.)
- **Inside the prologue, the frame register isn't valid yet.** Compilers spill
  registers right after the stack reservation and only afterwards establish
  rbp, so there's a window in which the slots exist but rbp still holds the
  *caller's* value. Using it there reads from another function's frame — and
  reads *something*, which is worse than failing. `framePointerEstablished`
  looks for the `SET_FPREG` and compares its offset with where we stopped.

### 2.3 The consumers

- `backtrace` iterates `Unwind.step`. The ad-hoc "stopped at the first
  instruction" patch disappears (it's now a normal case: the codes say what has
  run) and so does the `caller_rbp <= rbp` heuristic.
- `finish` gets the return address **and** the caller's rsp from a single
  unwind step. `error.NoFramePointer` disappears.
- `looksLikeCode` stops being the stopping criterion and remains as a sanity
  check for when the tables and the real stack contradict each other.
- Without `.pdata`, `backtrace` returns only frame 0 and the CLI says so at
  startup. Inventing frames from the rbp chain would be worse than saying
  nothing.

### Acceptance criterion ✅

Correct `bt` on `testee-release` (`ReleaseFast` + `--omit-frame-pointer`).
Before: **one** frame. Now it reaches `WinStartup`. The integration case that
pinned the gap is inverted, and there's a new one for `finish`: it breaks at
the **first instruction** of `main`, where the prologue hasn't run yet and rbp
is still the caller's — exactly where `[rbp+8]` returned garbage.

As a bonus, the **Debug** build's backtrace also gains a frame: `main`'s caller
doesn't save a frame pointer, so the rbp chain stopped short even there. The
two integration cases that "failed" at the end of the phase were improvements,
and the harness did well not to let them pass silently.

### Verification

86 tests (14 new) and 22 mutations, all red. Six coverage holes that only
appeared when mutating, each closed with a test:

- The wide variant of `ALLOC_LARGE` (3 nodes, byte count **unscaled**).
- `SAVE_NONVOL` with the frame register established and rsp displaced below
  the base — the case frame registers exist for.
- Stop in the prologue after the spill but **before** `SET_FPREG`.
- Chain that points to itself (same kind of hostile input as the `Types.zig`
  cycles).
- Code array truncated relative to what the opcode declares.
- Frame that moves the stack backwards: the address it produces is plausible,
  only the stack address gives it away, and without that check the backtrace
  never terminates.

That last mutant **hung** the suite for two minutes instead of failing it, just
like the one in Phase 0.1c·2. Worth remembering: a missing cap does not
manifest as a red test.

### The epilogues ✅ closed later, with the decoder

Stopping **inside the prologue** was solved here. Stopping inside an
**epilogue** stayed open until [x86.zig](src/x86.zig) existed — see "x86-64
length decoder" above, which is where the detail lives.

The original description is preserved because the symptom it predicted was
**the wrong one**: it said "a wrong caller frame", and what actually happened
was that the entire stack disappeared — `bt` gave a single frame, because the
absurd result was rejected by `looksLikeCode`. A wrong frame gets noticed; a
stack that gets cut short looks like a debugger limitation. It's a good
reminder that an assumed symptom and a measured one are not the same thing.

---

## Phase 3 — Multithreading ✅ DONE

The entire core operated on `target.last_event_tid`, and `setSingleStep`
flagged **one** thread while the rest ran free.

### 3.1 Explicit thread model ✅

- [Target.zig](src/target/Target.zig) contract extended with `threads()`,
  `suspendThread(tid)` and `resumeThread(tid)`.
- `Debugger.selected_tid`, distinct from `last_event_tid`. It follows the
  thread of each stop — which is why the single-threaded case behaves exactly
  as before — and stops following it as soon as the user picks another.
  `registers`, `localsAt`, `backtrace`, `printVariable` and the stepping itself
  receive it explicitly instead of reading the thread of the last event.

Two design decisions in the backend worth more than their size:

- **`threads()` returns creation order**, not hash order or id order. The id is
  handed out arbitrarily by the OS, so `thread 2` would mean a different thread
  on every run. `forgetThread` uses `orderedRemove` for the same reason: a
  thread terminating cannot renumber the others mid-session.
- **Suspend and resume are idempotent.** Windows' suspension counter nests: two
  `SuspendThread`s need two `ResumeThread`s, and the imbalance manifests as a
  thread frozen forever long after the cause. And conversely, an unconditional
  `ResumeThread` would decrement someone else's counter: `resumeThread` only
  undoes what we ourselves suspended.

### 3.2 Stop-the-world during stepping ✅

`lockWorld(keep)` / `unlockWorld()` with depth, not a flag: `stepLine` holds it
across all its `stepInstruction`s, which thus become a nested no-op instead of
unfreezing the world between one instruction and the next.

Three details that weren't obvious:

- **The lock is released to run a whole callee.** In `next` over a call,
  `runToAddress` executes arbitrary code that may wait on a lock held by
  another thread: with the world frozen, a normal `next` would become a hang. A
  single instruction cannot wait on anyone, so there the lock is indeed safe.
  `finish` runs without the lock for the same reason.
- **A thread born while the world is stopped must be frozen too.** It arrives
  stopped by the debug event itself, so suspending it in `waitForStop` before
  continuing suffices: it never gets to run.
- **On release, the list is re-enumerated** instead of remembering whom we
  suspended. That picks up for free the threads born during the freeze and
  doesn't choke on the ones that died.

### 3.3 Surface ✅

- CLI: `threads` and `thread <n>`. **The index, not the tid**: tids change on
  every run, so they aren't an identifier anyone can type or pin in a test.
- DAP: real thread list (it returned a single fixed one called "main"), real
  `threadId` in every `stopped`, and it honors the `threadId` carried by
  `stackTrace`, `variables` and the step requests — ignoring it always answered
  for the thread that stopped last, which is the wrong one as soon as the user
  clicks another row.
- MCP: `debug_threads` (with `select`), and optional `thread_id` in
  `debug_locals` / `debug_backtrace`.

### Acceptance criterion ✅

[testee/threads.zig](testee/threads.zig) has a worker that increments a counter
at full speed; `observe` reads it on two lines separated by a third with an
integer loop. It steps between the two reads and the difference must be
**exactly 0**. With stop-the-world disabled it gives nine million.

### What it cost: a short step proves nothing

The first version of the case put the two reads on normal consecutive lines,
and it gave `delta = 0` **even with suspension disabled**. It's not that the
fix wasn't needed: it's that between `ContinueDebugEvent` and the trap one
instruction later, the worker doesn't even get scheduled onto a core. The
observable window is microseconds and the other thread, even unfrozen, doesn't
run.

Hence the `burn` line: a loop of 2,000 iterations on **a single source line**,
which forces the debugger to single-step tens of thousands of instructions.
With milliseconds in between, the difference between frozen and not frozen
stops being subtle (0 versus 9.3 million).

It's the third blind test of the series and of a new kind: it wasn't a
tautology or a fixture that got it right by accident, but **a measurement
window too short for the phenomenon**. It only appeared when mutating.

### Verification

90 tests (4 new) and 8 mutations. Seven red; the eighth — never resuming what
was suspended — **hung** the suite instead of failing it, just like the ones in
phases 0.1c·2 and 2. This time the harness was fixed instead of noting it down:
the integration cases run under a 120 s watchdog that kills the debugger and
reports `CaseTimedOut`. With it, the mutation goes cleanly red.

Two coverage holes that only appeared when mutating:

- The thread-order fixture had **three** entries and the middle one was
  deleted: `swapRemove` produces exactly the same list as `orderedRemove` in
  that case, so the mutation survived. With four entries they are
  distinguishable.
- The two suspension tests need a **real** thread that can be observed. It's
  created with `std.Thread`, opened with `OpenThread`, and a counter is
  watched to see whether it keeps moving: asking the OS for the suspension
  counter would not have proven that the thread actually runs.

### What remains

The `cont()` that steps over a breakpoint still uncovers the `0xCC`, steps one
instruction and puts it back **with the other threads running**. If another
thread passes through that address in exactly that window, it doesn't stop.
Closing it requires the same lock, but there a deadlock really is possible: if
the patched instruction is a `syscall` waiting on another thread, freezing the
world blocks it forever. It stays documented in `lockWorld` instead of
half-fixed.

---

## Phase 4 — Breakpoints that do more than stop

### 4.1 Hardware watchpoints (DR0–DR3) ✅ DONE

The most requested thing when chasing memory corruption.

The four traps the plan anticipated, and how they turned out:

- **`CONTEXT_FULL` does not include `CONTEXT_DEBUG_REGISTERS`** (`CONTEXT_AMD64
  | 0x10`). Without requesting it, `Dr0..Dr7` come back zero — indistinguishable
  from "no watchpoints". `fetchDebugContext` requests it separately;
  `fetchContext` stays with `CONTEXT_FULL`, and since it doesn't name the DRs,
  a `setRegisters` doesn't clobber them.
- **The DRs are per thread.** Each slot is programmed into every live thread
  and, in `waitForStop`, into every thread that is born. It's the classic
  mistake: works perfectly in a single-threaded program and never fires in any
  other.
- **The hit arrives as `EXCEPTION_SINGLE_STEP`**, not as a breakpoint. The only
  way to distinguish it from our own stepping is `Dr6`. It's consulted only if
  some watchpoint is armed: that's two syscalls on a path that runs once per
  instruction.
- **`Dr6` is not cleared by the CPU.** If it isn't cleared when handled, every
  subsequent single-step looks like the same watchpoint firing again.

Two decisions of our own:

- **Round the length up.** The hardware watches 1, 2, 4 or 8 aligned bytes. A
  3-byte variable is watched with 4: covering one byte too many can give a
  spurious stop, which the user sees and can explain; covering too few silently
  skips exactly the write they asked to catch. In a debugger that trade-off
  isn't in conflict.
- **Fail rather than approximate.** Four slots and eight bytes: asking for the
  fifth, or watching a whole struct, errors naming the limit. Nothing is worse
  than reporting "watchpoint set" on something that isn't being watched — it's
  the same silent failure Phase 8 has pinned as a gap.

`LEN` has an asymmetry worth naming: **4 bytes is `0b11` and 8 is `0b10`**, not
in numeric order. Swapping them watches the wrong span and it shows nowhere
else; a test pins it.

Surface: CLI `watch` / `rwatch` / `unwatch <n>` (and they show up in `list`),
DAP `dataBreakpointInfo` + `setDataBreakpoints`, MCP `debug_set_watchpoint` and
`debug_clear_watchpoint`.

`watch <name>` resolves a local of the frame and **takes the size from its
type**, which is exactly the advantage of watching by name and not by address.
A local that lives in a register has no address to watch: that is said, instead
of watching the register-value-as-address and stopping in someone else's
memory.

### Verification

95 tests (5 new, all on the `Dr7` encoding, which is the pure part and the one
that goes wrong silently) and 2 integration cases. 8 mutations, 8 red after
correcting one that didn't compile:

| Mutation | What catches it |
|---|---|
| `LEN` of 4 and 8 swapped | unit |
| No upper size bound | unit |
| Alignment unchecked | unit |
| `write` encoded as `read_write` | unit |
| Not replicated to new threads | integration: the `poke` that writes from a thread created *afterwards* |
| Not reading `Dr6` | integration: the hit would be reported as a normal `step` |
| Not clearing `Dr6` | integration: the `step` after the hit would report the watchpoint again |

The replication case required the debuggee to pass a pointer to a local of
`main` to a thread launched on the following line: it's the only way for the
write to happen in a thread that didn't exist when the slot was armed.

### What remains

Stopping **after** the access is what the hardware does (they are traps, not
faults), so the value seen is the new one and the line is the next one. It's
stated in the output of the three surfaces instead of letting the opposite be
assumed.

### 4.2 Conditions, hit counts and logpoints ✅ DONE

`Breakpoint` gains `condition`, `hit_count`, `ignore_count` and `log_message`.
The decision is made in `shouldStop`, with the debuggee stopped and rip already
rewound: the condition has to see the frame **as it is at the breakpoint**, not
one instruction beyond.

The order is GDB's and it isn't arbitrary: the condition decides whether the
hit **counts**, then the ignore count consumes counted hits, and at the end a
logpoint prints and continues. Counting the hits the condition rejected would
make `ignore 3` mean something different depending on how many times the
condition failed.

### The three decisions that matter

- **A condition that can't be evaluated stops and says so.** Treating it as
  false is the worst available outcome: the user waits at a prompt that never
  comes and concludes their code doesn't execute. The concrete error is
  reported (`UnknownIdentifier`) and it stops anyway.
- **The ignore count counts down**, it's not a threshold against the total.
  That way "skip the next three" means the same set before launch or
  mid-session.
- **Updates are partial.** `ignore main.zig:42 3` cannot erase the condition
  that was already there: the user would see the ignore count take effect and
  wouldn't find out their condition disappeared. Hence `updateBreakpoint`, one
  facet per call, instead of rewriting the whole record.

### A multithreading bug Phase 3 left open

A breakpoint that does **not** fire is resumed from inside the event loop,
where the selection still points at the previous thread. Arming the single-step
there left the `0xCC` uncovered with nobody to step over it: the breakpoint was
lost for the rest of the loop. `stepOverBreakpoint` now receives the tid
explicitly.

And the condition is evaluated **in the frame of the thread that hit**, not the
selected one. The integration case pins it with a condition on a local of
`ticker`, which doesn't exist in `main`'s frame.

### Logpoints

`{expr}` is evaluated and substituted. Only the value, without echoing the
expression: `"i={i}"` gives `i=3` and not `i=i: i32 = 3`. An unclosed brace is
literal text — a logpoint exists to print, and printing nothing would be worse.

The debugger's output goes to a buffer **separate** from the debuggee's output.
They have different authors, and mixing them up would make a logpoint look like
something the program printed. The DAP sends it as `console` instead of
`stdout` for the same reason, and the MCP labels it "Debugger log".

### Surface

- CLI: `break <loc> if <expr>`, `ignore <loc> <n>`, `logpoint <loc> <msg>`, and
  `list` shows condition, ignore count, message and **hit count** — which is
  what distinguishes "the condition is never true" from "that code doesn't
  execute".
- DAP: `condition`, `hitCondition` and `logMessage` from `setBreakpoints`,
  which VS Code has been sending for years and were being ignored — a
  conditional breakpoint stopped unconditionally. Announced in `initialize`.
- MCP: `condition`, `ignore_count` and `log_message` in `debug_set_breakpoint`.

The DAP's `hitCondition` is an expression; VS Code's UI produces a bare number
("stop on hit N"), which maps to skipping N-1. The richer forms (`>5`, `%3`)
are **ignored** rather than half-interpreted: stopping on every hit gets
noticed, stopping on the wrong hit doesn't.

### Verification

112 tests (2 new, on the two pure functions: the `if` as a whole word and the
`hitCondition` conversion) and 5 new integration cases. 5 mutations, 5 red —
the "false condition keeps running" one is caught by two different cases.

One parsing detail that deserved a test: in `break <loc> if <expr>` the `if`
has to be a whole word on both sides. Without that, `break iffy.zig:3` reads as
a condition.

---

## Phase 5 — Expression evaluator ✅ DONE

`print` was a name lookup: you could see `nested`, not `nested.point.x`.

[src/core/Expr.zig](src/core/Expr.zig): lexer + precedence parser +
evaluator, **read-only**. No calling functions in the debuggee and no
assigning: both are legitimate and both change the program's behavior
while you're trying to understand it. A debugger that alters what it observes is worse than
one that observes less.

```
comparison  := additive (( == != < <= > >= ) additive)?     -- non-associative
additive    := multiplicative (( + - ) multiplicative)*
multiplic.  := unary (( * / % ) unary)*
unary       := ( - ! * & )? postfix
postfix     := primary ( "." name | "[" expr "]" | ".*" | ".?" )*
primary     := identifier | number | "(" expr ")"
```

`.len` and `.ptr` need no special case: **a slice is already a struct with those
members** after Zig's lowering. Same with `.?`, which only has to
read a flag. The lowering that Value.zig already exploited for rendering serves just as
well for navigating.

**It knows nothing of the OS, the symbol format, or the debugger.** Memory comes in
through a function pointer and identifiers resolve via callback, so
the entire module is tested against a byte array and a literal type
table — 15 tests with no process and no `.pdb`.

### What it returns, and why it matters

An `lvalue` still lives in the debuggee, so it gets passed to `Value.format`:
`nested.point` comes out as `.{ .x = 1, .y = 2 }`, not as a hex dump. **The
rendering advantage applies to expressions for free.** A computed value
has no type in the debug info and prints as a number, with its hex form
alongside, because half of what gets computed in a debugger is an address.

The output puts the expression up front: for a bare name it reproduces the
usual `name: type = value`, and for an expression it is the only thing that says
which of several `print`s a number belongs to.

### The four things it refuses to do

All for the same reason: a plausible, false value sends you chasing the wrong
bug. Each one has its mutation in red.

| Asked for | Responds | Otherwise |
|---|---|---|
| `slice[2]` with `len == 2` | `IndexOutOfBounds` | The element **exists in memory** (the slice points into an array of 4) and it would print `40` as if it were its own |
| `nothing.?` with the flag at zero | `OptionalIsNull` | The old payload is still there and looks like a real value |
| `shape.square` with the tag on `point` | `InactiveVariant` | The same bytes are a perfectly valid `square` |
| `arr[ratio]`, `1/0`, `maxInt(i128)+1` | `NotANumber`, `DivisionByZero`, `ArithmeticOverflow` | Truncate, blow up, or wrap — and a wrapped answer to a question about the program is a lie |

### Two conveniences that are in fact correct

- **A single pointer is followed automatically.** Zig passes aggregates by reference, so a
  parameter written `?Point` arrives as `*?Point`; demanding `.*` there would be
  a pebble in the shoe on almost every struct parameter. Applies to field
  access, to `.?`, and to indexing.
- **Indexing a `*[4]i32` dereferences first.** Advancing by the size of the
  *array* instead of the element gives a wrong address that **reads fine**:
  the symptomless failure.

### Globals: they weren't collected at all

`collectFunctions` only looked at `S_LPROC32`/`S_GPROC32`, so no
module-level `var` existed for the debugger. Now it also collects `S_GDATA32` and
`S_LDATA32` (both are `DATASYM32`) and there is a `globalByName`.

The suffix match is **anchored on a `.`**: Zig qualifies names
(`testee.main.counter`) and nobody types that whole thing, but a bare `endsWith`
would match `count` against `total_count` and answer about a different variable under the
name that was asked for. It has its own test, with the empty query among the cases.

### And as a bonus: `watch` accepts expressions

`resolveWatchTarget` goes through the evaluator, so `watch nested.point.x`
works and it watches with **the size of what is being watched**, not with a guess.
The same holds for the DAP's `dataBreakpointInfo`.

### Verification

110 tests (16 new) and one integration case with twelve expressions, two of
them negative. 14 mutations, 14 in red after reformulating two that didn't
compile.

A harness detail that bit again, and which is now in TESTING.md: the case
breaks at `main.zig:101` and not on the line 104 it wanted, because the *source
text* of line 104 contains the `[testee]` marker the harness uses to trim the
debuggee's output. Third time that marker has split a transcript.

---

## Phase 6 — Multiple modules ✅ DONE

Symbols were loaded once for the exe and `load_dll` events were
discarded: zero DLL symbols. [Modules.zig](src/core/Modules.zig) now keeps
the image registry — `{ base, size, path, symbols, unwind }` — and all
address lookups go through it.

### The half that wasn't visible

What was missing (names, lines, and locals inside a DLL) was the obvious part. The
other part was worse: **unwinding used the tables of a single image**, and
`Unwind.step` treats an address it has no record for as a leaf
function — it reads `[rsp]` and calls that the return address. For a DLL frame with
its perfectly good `.pdata` in *its* image, that produced **an invented
caller**: a backtrace that looked completely normal and was wrong. Choosing the
image per frame is the fix, and it needs the registry to be possible.

### The decisions

- **Lazy loading, and the failure is remembered.** A trivial process maps thirty-odd
  system DLLs and none of them comes with a `.pdb`; parsing them at load would be paying
  milliseconds for information nobody asked for. `attempted` gets set even if
  both loads fail, or every `bt` that goes through kernel32 would retry the same
  file that doesn't exist.
- **`size == 0` claims nothing.** If the image's PE headers can't be read,
  the module is registered anyway (the base and the path are real) but no
  address is attributed to it. A guessed range puts the name of a function from
  another image with all the confidence in the world.
- **The type universe is the frame's module.** A type index is an index
  into *one* TPI stream. Rendering a DLL local against the exe's table
  would name a different type and produce a good-looking value. That's why the name
  resolver only takes globals from that module; function **addresses** do
  search across all of them, since they carry no type index. When the frame's module has
  no symbols (the loader breakpoint is in ntdll) it falls back to the exe's
  table, and it's safe: with no symbols there is no local or global to resolve, so
  nothing carrying a type index can be produced — the fallback exists only so that
  `print 1 + 1` keeps answering.
- **`looksLikeCode` changed its criterion.** It was "do we have symbols for this?", which
  reported a stack that ended where our debug information ends.
  Now it is "is it inside some mapped image?". Visible consequence: backtraces
  reach two frames further — kernel32's `BaseThreadInitThunk` and
  ntdll's `RtlUserThreadStart`, unnamed because there is no `.pdb` for those on
  any machine. They are on the stack; trimming them was a different claim.
  Four existing expectations were updated for this, deliberately.
- The `unload_dll` that was translated as `module_loaded` was already fixed; now
  it also **unloads**. Answering about a range that is no longer mapped is the same
  lie as answering from a process that has exited, and Windows reuses those
  addresses.

### The debuggee: two real images

[testee/host.zig](testee/host.zig) loads [testee/plugin.zig](testee/plugin.zig)
with `LoadLibrary` **at runtime**, not linked. It's the case the
debugger has to *learn*: the DLL isn't in the import table, its base is only
known at run time, and its symbols only exist if the event was followed. The path
arrives via `BUGZAP_PLUGIN` because the build leaves each artifact in its own
cache directory. `callPlugin` puts an exe frame between `main` and the DLL, so
the boundary is in the middle of the backtrace and not at its edge.

### Acceptance criterion ✅

A breakpoint on `plugin_measure` (a name that only resolves by searching across all
modules), and there: `plugin.zig:23`, the locals with `plugin.Reading` rendered from
the DLL's TPI, and the full backtrace `plugin_measure → callPlugin → main →
WinStartup → two system frames`. `finish` crosses the boundary back.

Surface: `modules` in the CLI, `debug_modules` in MCP (15 tools), and the
`[image]` suffix on frames that aren't the exe's — only on those, or every line of
every backtrace gains noise.

### Verification

118 unit tests (4 new in `Modules.zig`, including a `size` that overflows
`u64` when adding: `+|` instead of `+`, which in Debug blew up and in release wrapped
around and claimed low addresses) and 37 integration cases. Six mutations,
six in red: discarding `load_dll`, using a single unwind table for all
frames, searching names only in the exe, computing RVAs against the exe's base, putting
the suffix on all frames, and not forgetting the module on unload.

**Unloading only has a unit test.** Provoking an `unload_dll` and afterwards asking
about an address in that range requires the debuggee to do `FreeLibrary`
at a point where it can be stopped; the end-to-end case isn't there.

---

## Phase 7 — Attach and detach ✅ DONE (post-mortem separate, below)

`bugzap --attach <pid>`, the `detach` command, and `debug_attach`/`debug_detach` in
MCP.

### Nothing has to be enumerated

The plan called for synthesizing the state with `EnumProcessModules` and `Thread32First`. **Not
needed**: `DebugActiveProcess` makes the kernel *replay* the existence
of the process in the event queue — a `CREATE_PROCESS_DEBUG_EVENT`, a
`LOAD_DLL_DEBUG_EVENT` for each already-mapped image, a
`CREATE_THREAD_DEBUG_EVENT` for each existing thread, and at the end a breakpoint in
a thread the kernel injects for that purpose. Enumerating by hand would have been a second,
worse source of information that already arrives — and one that could contradict it. The first
`cont` comes back with the module list and the thread list complete.

With no command line there is no exe path, so that one is asked of the loader
(`GetModuleFileNameEx` with a null `hModule`). Only in the attach case: the path the
user typed rules when it exists, and replacing it with whatever idea the
OS has would silently change which `.pdb` is read.

### The defect the test found

`DebugSetProcessKillOnExit(false)` is what makes attach non-destructive —
the **default is to kill** the debuggee when the debugger exits. But with that fixed
the process kept dying, and this is what made it hard to find:

**Detaching with a pending exception delivers that exception to the process.**
Normally we're stopped at the trap of our own breakpoint, so a
detach that doesn't account for it looks squeaky clean and the debuggee dies of an
unhandled breakpoint as soon as you let it go — the program disappears seconds
later and nothing points at the debugging session that ended fine. That the `0xCC` has
already been removed changes nothing: the exception had already been raised and was awaiting our
verdict. It has to be reported handled *before* ceasing to debug.

The other two that needed care: the `0xCC`s out before letting go (a trap with no
debugger to catch it kills the process when that byte executes) and the **trap flag**, which
is per-thread and also survives — a thread with single-step armed raises an
exception nobody handles. `deinit` does the same when the process isn't ours:
quitting the debugger is no reason to kill a program the user already had
running.

And a detail of honesty: after a detach, `ensureAlive` answers `Detached`, not
`ProcessExited`. The program is still alive; saying it exited would be a false
claim about another process, the kind that sends someone looking for a crash that never happened. For
the same reason, the first stop of an attach isn't announced as "loader entry": that
program had been running for a while.

### Verification

A new case type, `attach_cases`: the harness starts
[testee/waiter.zig](testee/waiter.zig), pulls the pid out of its own first line
(which additionally proves it reached its code before we attached),
runs a session against that pid, and then checks **what the debuggee prints
afterwards**. That last line is the real assertion: any other property of the
attach can be simulated by a debugger that kills what it attaches to; only the process
finishing on its own proves it didn't.

Four mutations, four in red: not reporting the exception handled, leaving the
breakpoints in place, leaving the kill-on-exit default, and announcing "loader entry"
on an attach. The first two go red exactly on the survival
line.

38 integration cases.

## Phase 7b — Post-mortem: minidumps ✅ DONE

`dump <path>` writes one, `bugzap --open <file.dmp>` reads it, and
`debug_write_dump`/`debug_open_dump` in MCP.

### The dispatch had to stop being comptime

`Target` was the OS backend, chosen at comptime. A dump breaks that: **which
backend to use is a property of what the user opened, not of the machine the
debugger was compiled for**. Now `Target` is a tagged union
(`live` / `dump`) with hand-written forwarding — not a vtable, on purpose: it keeps the
set of types closed and visible, keeps the calls direct, and each method
is a place where a type that can't do something says so **by name**. The
comptime contract check now applies to both, so a backend that
simply lacks the function doesn't compile.

### The dump is replayed as events

Instead of inventing a second way for the core to learn about modules and threads, the
dump **is replayed as a stream of events**: create-process, one module-loaded
per image, one thread-created per thread, and at the end the exception that
killed it. It's exactly the sequence the kernel produces on attach, so the module
registry, the symbol loading, and the thread list work without knowing we're
in post-mortem.

### What decided the parser's design

- **Pure parser over a buffer**, no files and no OS calls. That's what
  allows testing it against a dump **built by hand in the test**, which is the
  only practical way to feed it the hostile inputs that matter: a stream whose
  size runs past the file, a thread counter that overflows on multiply, a
  memory descriptor pointing outside. The tests build the dump byte by byte,
  which additionally documents the format.
- **And it found two offset bugs of mine** before touching a real dump: the `Teb` at
  +16 in `MINIDUMP_THREAD` shifted everything else by eight bytes, and the module
  name's rva is at +20, not +16. Both gave numbers that looked exactly like
  addresses, because they were.
- **Memory that wasn't saved is an error, not zeros.** A minidump is partial by
  definition — that's the "mini" — so "this isn't in the dump" is a normal
  answer; filling with zeros would disguise it as a real memory page.
- **A dump from another architecture is rejected**, not decoded. Every `CONTEXT`
  field would land on other bytes and every register would be a plausible number.
- **The implicit offset of `MEMORY64_LIST`** accumulates with `+|`: a hostile size
  must not wrap around and serve the contents of one range as another's.
- **The `0xCC`s come out of the snapshot.** The breakpoints are ours, not the program's:
  a dump written with them in place would show a program whose code doesn't match
  its source, and whoever reads it later would be looking at our edits.
- `MiniDumpWithFullMemory`, not the small default: the small one saves the stacks
  and little else, and "the value isn't in the dump" for nearly the whole heap turns the
  post-mortem session into a worse version of itself.

### Verification

125 unit tests (7 new on the parser, all with hand-made dumps) and
39 integration cases. A new case type, `dump_cases`, makes the full
round trip: crashes [testee/crasher.zig](testee/crasher.zig) with a real access
violation, writes the dump, and **opens the file in a second session**
that has no process and no handles. That it's two sessions is part of the test: that way the
second one can't be answering from a live process, which is the failure that would
render this worthless.

Four mutations, four in red: shifting the `CONTEXT` offsets, returning
zeros for absent memory, saying a dump can be resumed, and not replaying the
module list.

### What was noticeably missing here — closed later

**Selecting a frame.** Written when `locals` and `print` always worked on
frame 0: in a live session it hardly shows, but in a dump of a Zig crash frame 0
is the segfault handler and what one wants to see is three frames up. It was
closed exactly as this paragraph predicted — preserving the register context the
unwinder produces per frame instead of discarding it, because resolving a stack slot
needs *that* frame's rbp/rsp. See "Looking at a frame other than 0".

## Phase 8 — Inline frames ✅ DONE

CodeView emits `S_INLINESITE` with a *binary annotation stream* that encodes the
line/offset deltas. Without reading it, in an optimized build there are frames that
simply don't appear in `bt`, and a breakpoint by name on an inlined
function is accepted and never fires.

`std.debug.Pdb` already decodes the annotation stream — including the
awkward part, where a range's length is implied by the *next* one — and exposes
`getInlinees`, `findInlineeName`, and `getInlineeSourceLines`. What this phase adds
is collecting it at load time (the `Pdb` is closed afterwards), converting it to absolute rvas, and
the three decisions below.

### One range per entry, not one site per entry

A single inlined call routinely splits into several disjoint chunks of the
caller. Collapsing them into a span from the first byte to the last would claim the code in
the gaps — which belongs to the caller — as the inlinee's.

### Breakpoints with several locations

A name can have several, and this is what closes the gap pinned since
Phase 0: in an optimized build a small function usually has **an out-of-line
copy nobody calls** plus the inlined ranges, which are what actually executes. The
breakpoint went to the copy, reported success, and the program ran to the end. Accepting
a breakpoint that cannot fire is the worst of the available options:
nothing at all was said.

Now `break inspectMe` in the release build sets **4 locations** and stops. In
MCP, `debug_set_breakpoint` says how many and why.

### And the feature's first outing found its own bug

`break add` in the **Debug** build started giving **ten** locations: nine were
inlined copies of compiler-rt's `add` inside `fma` and `add_and_denorm`. Short
names collide, and planting breakpoints in someone else's soft-float code because
it shares a name with the user's function is worse than having no inline support.

The fix is filtering by the **inlinee's own file**, which comes from the
"inlinee lines" subsection and not from the line table — the latter describes the
*caller*. With that, Debug goes back to one location and release keeps its
four.

### The frames, marked

`bt` inserts the inline frames before the real frame, from the inside out, sharing
its address. They are **marked** (`[inlined]`), and it's not decoration: there is no frame
on the machine stack, so there is no return address of its own and no separate set of
locals, and reading it as a real frame sends someone looking for both. For the
same reason `locals` warns when the pc is in inlined code: the values it shows
belong to the real frame surrounding it.

Honest side effect: four backtraces in the suite gained frames that were previously
missing (`callMain`, `wrapMain`, `print__anon_2977`). They were on the stack at
source level the whole time.

### What is still missing here

- The inlinee's locals were missing when this phase closed, and **they're in now**: they were
  point 3 of the pending list — see "The first three, closed".
- The `break add` gap in release **is still a gap**, now for a known
  reason: LLVM didn't emit `S_INLINESITE` for that function, so there is no
  registered copy to point at. `inlines add` lists nothing, and the debugger
  can't invent a location the compiler never described. The case's expectation
  says exactly that.

### Verification

125 unit tests and 41 integration cases (one new CLI and one MCP).
Five mutations, five in red: removing the inline frames from the backtrace, resolving
only the first location, removing the file filter, reporting the caller's
line on an inline frame, and removing the `[inlined]` mark.

---

## Phase 9 — Linux ✅ DONE, both halves

The phase was split in two because they are two different jobs: the `ptrace` backend and the
DWARF reader. Both are in.

The paragraph that went here is kept because it is the best description of why the second
half mattered: *"on Linux the debugger already runs programs, stops them, inspects them and
modifies them — and doesn't know the name of a single function."* Today it knows names, lines,
types, locals, globals, and inline frames. What remains are points 12, 13, and 14 of the
pending list.

### 9.0 What was already there: testing the central claim instead of repeating it

The whole design rests on the fact that **the core knows nothing of the OS** and only touches it
through [Target.zig](src/target/Target.zig). That was verified before writing
anything: **`zig build check-linux`** compiles the complete debugger —core, symbol
reader, evaluator, formatter, CLI, DAP, and MCP— for `x86_64-linux`. It compiled without
a single error, and it remains a permanent gate.

Verified that the gate isn't decorative: an `extern "kernel32"` in `Debugger.zig`
turns it red while the Windows build stays green. **And its limit, also
measured**: a `std.os.windows.HANDLE` in the core does **not** turn it red, because that type
is an alias of `*anyopaque`. It catches OS links and declarations, not aliases.

The dividend arrived when writing the real backend, and **the prediction held**:
`src/target/linux.zig` was rewritten whole without touching a line of the core, the symbol
reader, or the three surfaces. The only changes outside the backend were
three *pre-existing* defects that Linux uncovered, listed below.

### 9a The ptrace backend — [src/target/linux.zig](src/target/linux.zig)

`fork` + `PTRACE_TRACEME` + `waitpid`, behind the same contract as `windows.zig`.
It works, and is verified in WSL: launch and run to the end, breakpoints by
address (set, stop, rewind rip, step over, and re-arm), `stepi`,
per-thread registers, reading and writing memory, multithreading with stop-the-world,
hardware watchpoints, reporting a `SIGSEGV`, non-destructive attach with real detach, and
^C on a running program.

**The four differences from Windows that aren't details**, each one a place where
a backend that merely compiled would have given a plausible, false answer:

1. **Linux traces threads, not processes.** There is no handle to the program: each thread is
   attached separately, `waitpid` reports per thread, and `PTRACE_CONT` resumes exactly
   one. The core is written against the Windows model, where a stop freezes the
   world — so the backend *builds* that model: `stopTheWorld` sends `SIGSTOP`
   to the other threads and waits for them, and `resumeExecution` starts them all. With less
   than that, a `step` would have other threads running inside it. **Verified by
   measuring**: with the debuggee stopped, three reads of the counter that the worker
   thread increments at full speed give the same value.
2. **There is no process-creation event and no loader breakpoint.** Windows sends
   a `CREATE_PROCESS_DEBUG_EVENT` and then an `int 3`; Linux gives a single `SIGTRAP` at
   the `execve`. Instead of teaching the core a second way to start, both
   events are **synthesized** from that stop — hence the `pending` queue, and hence why
   `resumeExecution` does nothing while it has entries.
3. **There is no `first_chance`.** Windows offers a fatal exception twice; a
   signal-delivery-stop is offered once. Passing the `SIGSEGV` through when the program has no
   handler means it dies and the debugger never says what happened. So it is reported
   right away (`first_chance = false`) and the signal is **remembered** to be delivered on the
   next resume. The program still dies if you continue — just *after*
   you've been told, rather than instead of being told.
4. **Shared libraries arrive without an event.** The equivalent of `load_dll` is
   a breakpoint on the loader's rendezvous structure. Here,
   `/proc/<pid>/maps` is read at each stop and the difference is reported. Coarser —a
   library is noticed at the next stop, not the instant it loads— and it's stated as such.

And two ptrace details that are the biting kind of trap:

- **Writing goes through `PTRACE_POKEDATA`, never through `process_vm_writev`.** It's not a
  fallback: `process_vm_writev` respects page protection, and every breakpoint is
  a byte written into a read-only text page. The other way around you get a debugger
  whose breakpoints simply never fire.
- **`si_code` is the only thing that distinguishes an `int 3` from a single step from a
  watchpoint**, and that difference decides whether rip has to be rewound one byte. Guessing it
  from context leaves the reported address off by one: a breakpoint on the
  instruction next door.

**Three things found by breaking it on purpose** (the procedure in
[TESTING.md](TESTING.md)), which no reading of the code had seen:

- **A stop absorbed internally hung the debugger, always.** The world was
  frozen *before* deciding whether the stop was reportable; a `PTRACE_EVENT_EXIT` is a
  stop like any other and has to be continued or the thread doesn't die. The thread was
  left parked, no further event arrived, and `waitForEvent` polled forever
  a program that had already finished. From the outside: the debuggee printed everything
  it was going to print and the prompt never came back. Now the event is decided first and
  only then is the world frozen.
- **The Linux harness had no watchdog.** That same mutation produced not a FAIL but
  a *hang of the entire suite without one line of output*. The note was already written
  in the Windows harness and had to be learned again: a hang that turns
  into a FAIL is a test; a hang that stays a hang is a broken build
  server.
- **`detach` failed, and forgiving the error would have made it invisible.** The core calls
  `resumeExecution` just before `detach` on purpose (on Windows, an unacknowledged
  exception is delivered to the *process*, which dies of a breakpoint seconds after
  a session that ended cleanly). That resume leaves the threads running, and
  `PTRACE_DETACH` on a running tracee gives ESRCH. The instructive part is the second
  half: treating ESRCH as success meant that **removing the fix changed nothing that
  any test could see** — a tracer that exits detaches its tracees on its own, so
  the debuggee survived anyway and the only evidence was a message that forgiving the
  error also erased. Now `detach` freezes again and ESRCH is a failure.

**Three pre-existing defects that Linux uncovered**, all three outside the backend:

- **`Symbols.load` killed the debugger on an ELF.** `std.coff.Coff.init` accepts an ELF
  —it doesn't verify the signature— and `getPdbPath` blows up in an `assert` inside std. It died on
  the first `continue` against any Linux program, with a stack that says
  nothing about the real cause. Now the PE signature is checked first and it refuses by
  name: without symbols the debugger still runs a program, sets breakpoints by
  address, and reads memory; with a panic it does none of that.
- **`break base+0x...` was promised and didn't exist.** The `base+rva` form was
  implemented only in the CLI, for `mem`. So `mem base+0x200a50` worked and
  `break base+0x200a50` answered `FunctionNotFound`, while the CLI's own usage
  line offers `<address>` and the test program prints its RVAs with a
  comment saying to pass them exactly like that. It went unnoticed on Windows
  because with symbols `break add` is the obvious thing; on Linux an RVA is **the only** way
  to name a location. Now it lives in `Debugger`, so the MCP and the DAP have it
  too.
- **A module's name was cut with the *host's* separator.** `Module.name`
  used `std.fs.path.basename`, which on Linux doesn't split on `\` — and a Windows
  minidump can be opened on Linux, where `kernel32.dll` came out printed as
  `C:\Windows\System32\kernel32.dll` in full.

### 9b DWARF: the first half — names and lines

(The second half, values and inline frames, is above: "Phase 9b — the
walk over the DIEs" and "Inline frames on Linux".)

**The design decision that came out the opposite of what was planned, and for the better.** The plan
said "a second implementation of `symbols/` with the same public API". Upon reading the
file with the intent to duplicate it, that turned out to be the wrong shape: almost nothing in
`Symbols.zig` is CodeView. It is a set of sorted tables plus the lookups over
them —binary by rva, binary by (file, line), the walk-back that tolerates overlaps,
the by-name maps—, and all of that is neutral and already tested. The only CodeView-specific
parts are `load` and `localsOf`.

So [Dwarf.zig](src/symbols/Dwarf.zig) is a second **loader**, not a second
reader: it fills the same tables and shares every index and every lookup. A
parallel implementation would have meant a parallel set of bugs in the binary
searches.

And **what `std.debug.Dwarf` does was not rewritten**: it already walks
`.debug_abbrev`/`.debug_info` looking for subprograms, and it already runs the state machine
of `.debug_line`, which is a bytecode interpreter and the part of DWARF most
likely to be subtly wrong if written by hand. Same with CFI: the
`.eh_frame` VM is std's, and [EhFrame.zig](src/symbols/EhFrame.zig) only does what std
can't do for us because std unwinds *itself* and we
unwind another process — applying the rules by reading foreign memory, translating
DWARF's register numbering, and moving addresses between the link space and the
execution space.

It works: `break main.zig:8`, `break inspectMe`, `step`/`next`/`finish`, and a `bt` of
four frames via CFI.

**What's missing: walking the DIE tree.** `Die.getAttr` is private in std and the children
aren't preserved, so this does have to be written:

1. Locals: `DW_TAG_variable` and `DW_TAG_formal_parameter` inside each
   `DW_TAG_subprogram`, with `DW_AT_location` (usually `DW_OP_fbreg` + offset) and the
   parent's `DW_AT_frame_base` (usually `DW_OP_call_frame_cfa`, which forces
   preserving the CFA per frame in addition to the registers).
2. Types: `DW_TAG_base_type`, `pointer_type`, `array_type` + `subrange`,
   `structure_type`/`union_type` with `data_member_location`, `enumeration_type` with its
   enumerators, and `typedef`/`const_type` as transparent.

The good news, measured and not assumed: **`Types.Kind` is already a neutral IR**
(`integer`, `pointer`, `structure`, `enumeration`…) and `Value.zig` only uses
`resolve`/`Kind`/`name`/`size`. The DIE offset serves directly as the type index.
So the Zig value renderer —the project's real advantage— wouldn't need to be
touched: it plugs in whole as soon as the table exists.

**Three defects this work uncovered, none in the DWARF reader.**

- **The module size was 0 for every ELF**, because `imageSize` only knew how to read
  PE headers. And `Module.contains` claims nothing when the size is zero — on
  purpose, so a guessed range doesn't attribute an address to the wrong
  image. Consequence: the DWARF tables were complete and correct and the
  debugger kept printing `#0 0x11eb54e` with no function or line, because nothing could
  decide which module that address belonged to. The symptom pointed at the symbol
  reader; the cause was in the core.
- **A leak of the entire executable on every launch**, because the file's bytes
  shared the arena that the returned `Symbols` keeps, and the ELF branch returns early.
- **And a subtler leak, worth remembering**: inside a struct literal,
  `.arena = arena` copies the arena's state, and Zig evaluates the fields **in order**, so
  a `dupe` done in a *later* field lands in the local's buffer list,
  after the copy. The returned `Symbols` owned an arena that didn't know about that
  block. It leaked the entire `.eh_frame` section, and the `DebugAllocator`'s report
  points at the `dupe`, not at the field order.

**A known gap, pinned in the harness**: `break add` hooks the `add` in
`std.Io.Threaded` and not the program's. `DW_AT_name` is the short name for
both, the by-name map keeps one, and the breakpoint reports success and never
fires — which is the worst of the three options, and that's why it's pinned as `known_gap`
instead of hidden. CodeView disambiguates with the inline sites; here there is no equivalent
yet. `funcs add` lists all the candidates and `break main.zig:8` works.

Point 11 of the pending list (an uninitialized local printing garbage)
said here "closes when DWARF locals exist". They exist, and the point
**remains open**: `DW_AT_decl_line` is in the file and the DIE walk doesn't
read it. It goes into **L1**, not Windows, because from a `.pdb` it isn't fixable.

### How it runs

It is compiled on Windows and **executed** in WSL, on purpose: WSL's Zig is a different
version, and compiling there would give two possible causes for every "only fails on Linux".

```bash
zig build linux
wsl ./zig-out/linux/test-linux
wsl bash -c "cd zig-out/linux && ./integration ./bugzap ./testee ./testee-threads ./testee-crasher ./testee-waiter"
```

128/128 unit tests and 9/9 end-to-end cases (one of them a known gap). The Linux harness pins **ordered
substrings** instead of an exact transcript: without DWARF, every line of names, files,
and locals would be a `?`, and sharing the file with the Windows one would force softening
the expectations there.

The multithreaded case is deliberately **coarse**, and it's worth knowing why: pinning that
all threads are *listed and frozen* requires stopping mid-execution,
and without symbols there is no stable way to name a location from the harness — a
function's RVA moves with any edit, unlike the line numbers the
Windows suite pins. That property is verified on Windows and by hand on Linux.

---

## The order of phases 0–9, in retrospect

This is history: phases 0–9 are all closed. **The current order is
W0–W5 → L1–L2 → X**, in "What remains pending". This section is kept for the
only thing about it that is still useful — the two predictions that didn't hold.

It was planned as `0 → 1 → 2 → 3 → 5 → 4.2`, with 4.1 hanging off 3, and it was followed exactly
like that; then 6 (DLLs), 7 (attach), 7b (post-mortem), 8 (inline frames), and 9 (Linux).
The three criteria that ordered it held up: the lookup tests
were the scaffold against which Phase 1 was rewritten, the watchpoints needed
the thread model to avoid replicating badly, and the conditions needed the evaluator.
Phase 2's was confirmed from an unexpected direction: the **Debug** build's backtrace
was also one frame short.

The two predictions that didn't hold, and it's worth leaving on record why:

- **7 was not "attach and post-mortem" in parallel with 6.** Post-mortem forced
  `Target` to stop being chosen at comptime, and that touches every call in the
  core: it's a structural change, not a third backend hung off to the side. And it
  rests on 6, because a dump replays its module list as events.
- **8 was not "the phase with the highest cost per unit of value".** It came out cheaper than
  expected because `std.debug.Pdb` already decodes the binary annotation stream,
  which was the hard part. What cost effort was what the plan didn't mention: that a
  short name collides across compilation units, and that a name has
  **several** locations.

After 0–8, the defensible claim stops being "the best Zig value
renderer" and becomes "the most capable Zig debugger on Windows": DLL
symbols, exact per-image unwinding, multithreading with stop-the-world, hardware
watchpoints, expression evaluator, non-destructive attach, post-mortem, and inline
frames. Frame depth —seeing the frame one selects— is also
closed; it was point 1 of the pending list.

With 9a, **"on Windows" fell short and remained true at the same time**, and
it deserved to be said precisely instead of with a headline. On Linux you could already run a
program, stop it wherever you say, look at its registers and memory, freeze its threads,
and attach to something already running. What you couldn't do was ask **by
name**: not a function, not a line, not a local — the Linux debugger was a
tool of addresses, not of source code.

That was 9b, and **it's done**. The paragraph is kept because it describes exactly what
was gained, and because the phrase "a tool of addresses, not of source code" is the
one that made it obvious that 9b was the next thing by value.
