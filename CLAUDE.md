# Bugzap

Native debugger for Zig binaries, written in Zig. The core knows nothing about the OS and talks
to the platform through `src/target/Target.zig`. That separation is **proven**,
not just claimed: `zig build check-linux` compiles everything for Linux, and
when the ptrace backend was written, the core didn't need to be touched.

Two platforms, with different capabilities — worth knowing before anything else:

- **Windows x64: complete.** Symbols, lines, locals, backtraces, inline frames.
- **Linux x64: usable, with values.** ptrace backend + DWARF reader: `break
  file.zig:8`, `break function`, `step`/`next`/`finish`, real `bt` via
  `.eh_frame`, threads, watchpoints, attach, and **locals, types and `print`** —
  structs, arrays, slices, strings, optionals and unions render as on
  Windows, because the renderer scaffolding is the same. And **inline frames**, with
  each level's locals being its own. What's missing there are **location
  lists** (a variable whose `DW_AT_location` is a loclist is omitted instead
  of being followed) and inline sites whose extent is a `DW_AT_ranges` instead of a
  `low_pc`/`high_pc` — 28% of them, measured, and counted in `Diagnostics`.

Symbols: **two formats, a single set of tables.** On Windows LLD does not emit
`.debug_*` sections in the PE; it emits a separate `.pdb`, and the opposite premise is a
frequent error debunked in [PLAN.md](PLAN.md). On Linux it's DWARF. What there are **not**
is two readers: [Dwarf.zig](src/symbols/Dwarf.zig) and
[DwarfInfo.zig](src/symbols/DwarfInfo.zig) fill the same structures
(`Symbols`, `Types`) as the CodeView reader, so the indexes, the lookups,
the expression evaluator and the value renderer are **one** and are
tested once. A type index is an opaque u32, and in DWARF that u32 is the DIE's offset
(biased — see `DwarfInfo.type_index_bias`), which means a type reference
never needs resolving.

Three session modes, and the same rest-of-the-session in all three:

```
bugzap <exe> [args...]     launch
bugzap --attach <pid>      attach to something already running (and leave it alive)
bugzap --open <file.dmp>   post-mortem on a minidump
```

A dump **cannot be resumed**: `Target` is a tagged union (`live`/`dump`) and
everything that would execute something refuses by name, not silently.

## Before touching tests

Read **[TESTING.md](TESTING.md)**. It's not optional: it collects traps that already cost
time and a concrete procedure. The essentials:

1. **There are two commands.** `zig build test` and `zig build integration`. Run
   both before considering anything done. There is a third one that is fast and worthwhile if
   you touch the core: `zig build check-linux` compiles everything for Linux, and it's what
   keeps an OS dependency from sneaking outside `src/target/`. And if you touch
   Linux, two more, which are compiled here and **run in WSL**:
   `zig build linux` and then `wsl ./zig-out/linux/test-linux` and the `integration` next
   to it. Watch out for a trap that looks like a build failure: WSL's `/tmp` doesn't
   survive between `wsl` invocations if the distro is stopped.
2. **A test in a new file doesn't run** until it's added to
   [src/tests.zig](src/tests.zig) — and the build shows **green** anyway. Verify with
   an `expect(false)` canary the first time.
3. **Verify every test by mutation.** Break the production line, demand
   red, restore. Distinguish *doesn't compile* from *red*: counting the former as
   passing yields false "blind test" verdicts.
4. **Choose hostile values, not realistic ones.** `minInt`/`maxInt`, `u0`, `i24`,
   `u128`, impossible lengths, zero bytes. The first four crashes
   found were overflows that never show up with pretty values.
5. **When data can't be interpreted, answer `null`/`.unknown`.**
   Never a plausible made-up value. In a debugger, a believable but
   false answer sends you chasing the wrong bug; it's the most expensive failure there is.

## Status and next step

[PLAN-GAPS.md](PLAN-GAPS.md) carries the status table, what's done with its
reasoning, and **the pending list** with what it takes to close each
item. Update it when you close each phase, and add there whatever you find along the way:
almost everything on that list came out of *doing* something else, not planning it.

Phases 0–9 complete (indexes, unwinding via `.pdata`, multithreading, hardware
watchpoints, expression evaluator, conditions/logpoints, DLLs, attach,
post-mortem, inline frames, and all of Linux). Phase 9 came in two halves, and both
are in:

- **9a, the ptrace backend: done and running.** On Linux you can already launch a program,
  stop it wherever you say, read and write registers and memory, freeze the
  threads, have hardware watchpoints, get a `SIGSEGV` reported, and attach/detach leaves
  the process alive. `fork` + `PTRACE_TRACEME` + `waitpid`, and the core wasn't touched — which
  was `check-linux`'s prediction and it held.
- **9b, DWARF: done, including the values half.** The walk over the DIEs is
  in [DwarfInfo.zig](src/symbols/DwarfInfo.zig) and yields locals, globals and types.

  Two things that made the work much smaller than it looked from the outside, and
  worth knowing before touching it: the frame base Zig emits is
  `DW_OP_reg6 (rbp)` and **not** `DW_OP_call_frame_cfa`, so a local is a
  (register, displacement) pair exactly like the model that already existed — with the CFA
  it would have taken running the CFI VM at the current pc and adding a new field to
  `FrameView`. And a type reference isn't resolved: the DIE's offset *is* the
  index.

  The rule it's built on: walking a tree of DIEs consists of
  skipping attributes whose length you must know, and a single mismeasured form makes
  every subsequent DIE be read from the middle of the previous one — producing
  names, offsets and types that are structurally valid and all false. So an
  unknown form **abandons the compilation unit by name**, and the number
  of abandoned units travels in `Diagnostics`.

  A concrete warning that came out of measuring: an array's `DW_AT_count` lives in the child
  `DW_TAG_subrange_type`, not in the `array_type`. Looking for it on the array gives length
  zero, and an empty array is something perfectly plausible for a program to have.

  And **the walk is two passes**, not one: a variable inside an inlined body
  has no `DW_AT_name` or `DW_AT_type` — only `DW_AT_abstract_origin`, and both are
  there. The abstract instance usually comes earlier in the unit and isn't guaranteed
  to, so resolving those references in a single forward pass
  would work for most and silently lose the rest. The first pass only
  records names and types by DIE offset.

  Be careful with one thing when touching `Dwarf.load`: **`std.debug.Dwarf` puts
  `DW_TAG_inlined_subroutine` into `func_list`** alongside the real subprograms — its
  own `getSymbolName` walks the list backwards to prefer the inlinee, which is
  correct for naming an address and wrong for a table of functions. Without filtering,
  a backtrace named the *physical* frame after something inlined inside it, and `main` didn't
  appear. The filter is `dropContainedFunctions`: an inlined range lies strictly
  inside its caller, and a physical function is never inside another.

  And the half that was already there: [Dwarf.zig](src/symbols/Dwarf.zig) fills **the same
  tables** as the CodeView reader, and [EhFrame.zig](src/symbols/EhFrame.zig)
  unwinds via CFI using `std.debug.Dwarf`'s VM. That's where names,
  lines, breakpoints by `file:line`, stepping and `bt` come from.

  A real discrepancy between the two formats, measured and not assumed: in the
  `testee`, CodeView describes `pointer: *const Point` in the slot that contains the
  pointer, and this build's DWARF describes it in a slot that contains a *copy
  of the structure* — confirmed by reading the memory at that address. So
  Windows prints an address and Linux prints the structure's bytes read
  as a pointer. It isn't a reader bug: each format's statement is being
  honored. Before chasing it, check `readelf` and the memory.

Four places where Linux is **not** Windows and the backend builds it by hand, because
a backend that merely compiled would have given a plausible and false answer there: Linux
traces *threads*, not processes (hence the explicit stop-the-world); there's no process
creation event or loader breakpoint (they're synthesized from the single `SIGTRAP` of the
`execve`); there's no `first_chance` (a fatal signal is reported right away and delivered on the
next resume); and libraries arrive without an event (they're discovered by reading
`/proc/<pid>/maps` on each stop). They're explained in the header of
[linux.zig](src/target/linux.zig) and in [PLAN-GAPS.md](PLAN-GAPS.md).

And one thing that was fixed and shouldn't be reintroduced: `stopTheWorld` and
`freezeAll` waited **without a deadline** for a thread to confirm its `SIGSTOP`, so a
thread in D state hung the debugger with no diagnostic. They now use `waitForThread` with
`freeze_timeout_ms`; a thread that doesn't stop within two seconds is left running and is **recorded
as running**, which is what `lockWorld` already documents as acceptable. The timeout
branch isn't covered by a test: reliably setting up a thread in D state isn't
portable.

Two ptrace traps, in case it gets touched: **writing goes through `PTRACE_POKEDATA`, never through
`process_vm_writev`** —the latter respects page protection, and every breakpoint
is a byte in a read-only page, so done the other way breakpoints never
fire—, and **`si_code` is the only thing that distinguishes an `int 3` from a single step
from a watchpoint**, which is what decides whether rip must be rewound one byte.

What used to be "the debugger only knows how to look at frame 0" is **closed**: the
registers the unwinder computes per frame are preserved (`Debugger.FrameView`),
the CLI has `frame <n>`, the DAP honors the `frameId` the editor sends, and the
locals of an inlined function are its own and not the surrounding frame's.

**Interrupting a running program** is also closed, which was the biggest
gap and wasn't in the plan: ^C in the CLI, `pause` in the DAP (with a reader thread,
because stdin wasn't being read while the program ran), and `timeout_ms` in the
MCP, where the agent can't speak while waiting for its own response.

And **writing**: `set` in the CLI, `debug_set_variable`/`debug_set_register`/
`debug_write_memory` in MCP, `setVariable`/`setExpression` in DAP. The rule is
to refuse rather than approximate — a value the type can't hold is rejected,
not truncated — and what the debuggee reads back is always returned.

The DAP is no longer a thin slice: the variables panel expands
(`Value.children`), and there are `pause`, `attach` and `modules`.

And **a local living in a register is read**, which was the biggest gap
left on Windows: in `ReleaseFast` that's where most locals are, and the
debugger printed `<held in a register>` with the value two lookups away. Now
`locals`, `print` and **breakpoint conditions** work on them.
Careful if you touch it: the register number CodeView carries is that of the *subregister*
the compiler used — an `i32` is `EAX`, not `RAX`, and they're completely
different numbers (`Symbols.registerPart`). Without masking to the named width, an `i32` in
EAX renders the high half of RAX as part of its value: leftovers from whoever used the
register before, indistinguishable from a number the program computed.

Careful with one thing when touching locals: **an `S_DEFRANGE` is a location
range, not a lifetime range.** It says where the value is, not since when it makes
sense, and reading it as the latter is a mistake that was once written here. Its
`LocalVariableAddrGap` lists are honored now; a variable outside all
its ranges is reported as `<not available at this instruction>` instead of
disappearing.

There is a **disassembler** in [x86.zig](src/x86.zig), and it reaches the **three surfaces**:
`disas`/`u` in the CLI, `debug_disassemble` in the MCP, and the DAP's `disassemble`
request —with `instructionPointerReference` in every frame, without which the editor has
nowhere to anchor the view and the feature is advertised without being openable—. Decoding
lives in `Debugger.disassemble`, not in the CLI: the core produces the data and each
surface lays it out. Intel syntax, with the pc marked, a header when crossing into another
function, and jump targets and `[rip+disp]` references resolved to absolutes and
symbolized (`call 0x1025a50 <integerOverflow>`, `jne 0x1200a85 <add+0x35>`). It reads via
`Debugger.readMemory`, so it never shows the debugger's own `0xCC` as
program code. A bare number is a count (`disas 30`); an address carries
`0x`, or is `base`/`entry`.

Underneath there is a **length decoder** for x86-64 instructions:
a leaf module with no dependencies, because `core/` and `symbols/` both need it and living in
either of the two would invert the layers. It gives length plus the identities that are
needed (`call`, `ret`, `jmp`, `jcc`, `push`, `pop`, rsp adjustment, `int3`, `nop`). With
that, `next` now **asks** whether the instruction was a `call` instead of inferring it from
the stack's movement. The file's rule: an instruction it can't measure returns
`null`, never a guessed length — the caller walks forward, so a
mismeasured length makes every subsequent instruction be read from the
middle of the previous one.

The disassembler **names SSE, VEX and EVEX** (item 16, closed). It wasn't cosmetic:
Zig compiles to native, this machine has AVX-512, and the `ratio` computation is an
EVEX `vcvtusi2sd` followed by VEX — before, the listing stopped at the first VEX and **measured
EVEX as BOUND** (2 bytes), reading instructions from the middle of another. The rules that
matter when touching it: the SSE table goes by mandatory prefix and in VEX `pp=10` is
**F3** and `pp=11` is **F2** (not numeric order — the other way around renames every double to its
float cousin, measured with real bytes); vvvv is ones-complemented and **who uses it
is decided by the opcode, not the value**; and in EVEX the name is suppressed (never the length)
in the face of masks, zmm or compressed disp8 — the displacement byte is scaled and, unscaled,
prints `[rbp-0x8]` instead of `[rbp-0x40]`.

And with that **the epilogue bug is closed** (`Unwind.epilogueStep`): stopped
at a function's `ret`, `bt` gave **a single frame** —not a wrong
frame: the entire stack vanished, because `pop rbp` had already restored the caller's
rbp, the prologue reconstruction anchored on it and `looksLikeCode`
rejected the result. A deliberate and written-down limitation: a `jmp` is **not** accepted
as an epilogue terminator, so a tail call is still lost — accepting it
would let any unconditional `jmp` in the middle of a function pass as an epilogue, where
the stack isn't torn down.

What remains, with the detail and the "what it takes" in the pending list of
[PLAN-GAPS.md](PLAN-GAPS.md) — which is now ordered with an explicit decision:
**Windows to 100% first**, and nothing that only benefits Linux gets in until it's closed. The
criterion for what counts as "complete" is written there, so it isn't an opinion.

**W0 and W1 are closed.** W0 was verification debt: the five MCP tools with no
test case and the end-to-end `unload_dll`. W1 was the vocabulary everyone types, and
it exists in the CLI and in the MCP: `until` (and `advance`, which runs to a line **or to the
function's return, whichever happens first** — without that second destination, a line that is
never reached turns the command into "run to the end of the program"), `tbreak` —which is
deleted when the program has **stopped**, not when it's hit—, `up`/`down`, `return`
—which pops the frame without executing the rest, doesn't invent a return value, and **refuses**
on an inlined frame or one that isn't the innermost—, `x[/NFU]` with the letters in
any order, and `find`, which **skips unreadable pages** instead of aborting.

**W2 is done**: there are recognizers for stdlib types in
[Value.zig](src/core/Value.zig). An `ArrayList` shows as `.{ 11, 22 } (len 2, capacity
33)` instead of as `{ .items, .capacity }`; a `HashMap` as `.{ 9 -> 900, 7 -> 700 }
(size 2)` instead of as a pointer and two counters; and the *managed* wrappers delegate to
their `unmanaged` field, because `std.AutoHashMap(K,V)` —the form people write most— is
`{ unmanaged, allocator, ctx }` and matched nothing.

**`MultiArrayList` and `ArrayHashMap` are excluded on purpose**, and the reason is written
in the file exactly where someone would go to add them: their per-field arrays are sorted **by
descending alignment** with `std.mem.sort`, which is not stable — so the order of
fields with equal alignment is not derivable from the type, and `Types.Member` has no alignment
because CodeView doesn't record it. Without a redundant field to validate against, a wrong
order doesn't fail: it prints a table of real bytes read from the wrong columns.

The rule they're built on, which matters more than the functionality: **a
recognizer that isn't sure doesn't format** and falls back to structural rendering — a
misread `ArrayList` prints a list with an invented length and elements, with the exact
shape of a correct answer. Each one checks the **shape** (which fields, of what
class, and that they're exactly those) and the **name** (which changes across compiler
versions: today `array_list.Aligned(u32,null)`), plus data sanity: `len > capacity`
is not a list.

Two things about the `HashMap` worth knowing before touching it. **The keys and values have
no type in the struct** — the generic arguments are only in the *name*, so they
come from there (`genericArgs`, parenthesis-aware) and are resolved through `Types.indexOfName`
or the primitives table; if they don't resolve, it doesn't format. And the layout —the
`Header` with the pointers to keys and values lives **before** the `metadata` pointer, and
bit 7 of each metadata byte marks the live slot— is **validated before printing**,
because a wrong assumption doesn't give an error but a map with keys the program
never had. The strong check: **the slots with the used bit set must be
as many as the `size` the struct declares**, and those two numbers come from different
places.

Next, in order: the rest of W3 —exception catchpoints, child processes,
TLS—, then the DAP up to the editor's level (W4) and production symbols (W5). W2 and,
from W3, XMM and the vector mnemonics are already in.

What already had a name here, and still does — now behind that:

- **DWARF location lists aren't read.** A variable whose
  `DW_AT_location` is a loclist is omitted, and in an optimized build that's most
  of the locals. Omitting is honest and it's less than what the file says. Same format
  work as the `DW_AT_ranges` of the next item: worth doing them together.
- **28% of Linux inline sites are skipped**, the ones that describe their extent with
  `DW_AT_ranges`. Measured: 3418 of 12398, and counted in
  `Diagnostics.inline_sites_skipped`.
- **There's no post-mortem on Linux.** `--open` reads minidumps; the equivalent is a core
  file and would be a fourth target class. It's the biggest absent product capability —
  but it's Linux's, so it waits behind Windows.
- **`break add` is ambiguous on Linux**, because DWARF gives the short name and it collides with
  compiler_rt's. `DW_AT_linkage_name` carries `main.add` and isn't used.
- **XMM is closed** (it was W3's first gap): the bit was literal — `CONTEXT_FULL`
  requested `0x4` (SEGMENTS) where amd64 puts the FP state at `0x8`, and without it every XMM
  comes back as a believable `0.0`. `Registers.xmm` is `?[16]u128` and **null means
  "nobody vouches for them"**: `registersFrom` doesn't carry the live thread's XMM into an
  unwound frame (the unwinder doesn't follow `SAVE_XMM128`), and `Symbols.xmmBytes`
  refuses without a bank. The CV numbers go in their own table (`xmmPart`): XMM0..7 and XMM8..15
  **are not adjacent** (154.. and 252.., with 211=MXCSR in between), and LLVM emits the
  whole register for an f64 (`ratio` = reg 160, XMM6). Measured: `ratio: f64 =
  0.375` in release, with arithmetic and conditions. The **TLS variables** that were
  mixed in here are a separate mechanism (TEB, not CONTEXT) and remain pending.
- **An uninitialized local prints garbage.** On Windows it isn't fixable:
  CodeView doesn't store the declaration line. On Linux **it's already possible and not done** —
  DWARF carries `DW_AT_decl_line` and the DIE walk doesn't read it.

## Operational note

`zig build` to the default prefix fails with `AccessDenied` if there is a
`bugzap.exe` running (the MCP server from [.mcp.json](.mcp.json), which Claude
Code starts on its own). Don't kill it: `zig build -p <temp_prefix>`.
