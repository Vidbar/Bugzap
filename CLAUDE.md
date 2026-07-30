# Bugzap

Native debugger for Zig binaries, written in Zig. The core knows nothing about the
OS and talks to the platform through `src/target/Target.zig` — proven by
`zig build check-linux`, which compiles everything for Linux. Windows x64 is
complete; Linux x64 is usable with values (missing: DWARF loclists, `DW_AT_ranges`
inline sites, core files — the pending list in [PLAN-GAPS.md](PLAN-GAPS.md) has the
details and the ordering: **Windows to 100% first**, nothing Linux-only until then).

Symbols are two formats, one set of tables: on Windows LLD emits a separate `.pdb`
(never `.debug_*` in the PE — the opposite premise is a frequent error), on Linux
DWARF in the ELF. [Dwarf.zig](src/symbols/Dwarf.zig) and
[DwarfInfo.zig](src/symbols/DwarfInfo.zig) fill the same `Symbols`/`Types`
structures as the CodeView reader, so lookups, the evaluator and the value renderer
exist once. A type index is an opaque u32; in DWARF it's the DIE offset (biased —
`DwarfInfo.type_index_bias`), so type references never need resolving.

Session modes: `bugzap <exe>` (launch), `--attach <pid>` (and leave it alive on
detach), `--open <file.dmp>` (post-mortem). A dump cannot be resumed: `Target` is a
`live`/`dump` tagged union and everything that would execute refuses by name.

## Before touching tests

Read **[TESTING.md](TESTING.md)**. The essentials:

1. **Two commands**: `zig build test` and `zig build integration` — run both before
   calling anything done. If you touch the core, also `zig build check-linux` (it's
   what keeps OS dependencies from leaking outside `src/target/`). If you touch
   Linux: `zig build linux`, then in WSL `./zig-out/linux/test-linux` and the
   `integration` next to it. WSL's `/tmp` doesn't survive between `wsl` invocations
   if the distro is stopped — it looks like a build failure and isn't.
2. **A test in a new file doesn't run** until added to [src/tests.zig](src/tests.zig)
   — and the build stays green anyway. Verify with an `expect(false)` canary.
3. **Verify every test by mutation**: break the production line, demand red,
   restore. "Doesn't compile" is not "red".
4. **Hostile values, not realistic ones**: `minInt`/`maxInt`, `u0`, `i24`, `u128`,
   impossible lengths, zero bytes.
5. **When data can't be interpreted, answer `null`/`.unknown`** — never a plausible
   made-up value. In a debugger, a believable false answer sends you chasing the
   wrong bug; it's the most expensive failure there is.

Operational: `zig build` to the default prefix fails with `AccessDenied` while a
`bugzap.exe` is running (the MCP server from [.mcp.json](.mcp.json), which Claude
Code starts on its own). Don't kill it — build with `zig build -p <temp_prefix>`.

## Status

[PLAN-GAPS.md](PLAN-GAPS.md) carries the status table and the pending list with
what it takes to close each item. Update it when you close something, and add what
you find along the way. The per-phase write-ups were pruned; they're in git history.

## Traps, by area

Everything below was learned the expensive way. Read the block for the area you're
about to touch.

**DWARF (`DwarfInfo.zig`, `Dwarf.zig`):**

- Walking DIEs means skipping attributes whose length you must know; one mismeasured
  form makes every later DIE read from the middle of the previous one — yielding
  names and types that are structurally valid and all false. An unknown form
  **abandons the compilation unit by name**; the count travels in `Diagnostics`.
- The walk is **two passes**: a variable in an inlined body has only
  `DW_AT_abstract_origin` (name and type live there), and the abstract instance
  isn't guaranteed to come earlier in the unit. One forward pass loses the rest
  silently. The first pass only records names/types by DIE offset.
- An array's `DW_AT_count` lives in the child `DW_TAG_subrange_type`, not the
  `array_type`. Asking the array gives length zero — which looks plausible.
- The frame base Zig emits is `DW_OP_reg6 (rbp)`, not `DW_OP_call_frame_cfa`, so a
  local is a (register, displacement) pair like the existing model. CFA would
  require running the CFI VM at the current pc plus a new `FrameView` field.
- `std.debug.Dwarf` puts `DW_TAG_inlined_subroutine` into `func_list` alongside real
  subprograms — right for naming an address, wrong for a function table (a backtrace
  named physical frames after their inlinees and `main` vanished). The filter is
  `dropContainedFunctions`: an inlined range lies strictly inside its caller; a
  physical function never does.
- Known format discrepancy, not a reader bug: for `pointer: *const Point`, CodeView
  describes the slot holding the pointer; this build's DWARF describes a slot
  holding a *copy of the struct* (confirmed in memory). Before chasing a "wrong
  pointer" on Linux, check `readelf` and the memory.

**CodeView locals (`Symbols.zig`):**

- The register number is the *subregister* the compiler used — an `i32` is `EAX`,
  not `RAX`, and they're different numbers (`Symbols.registerPart`). Without masking
  to the named width you render leftovers of the register's previous user as part of
  the value.
- An `S_DEFRANGE` is a **location** range, not a lifetime range. Its
  `LocalVariableAddrGap` lists are honored; a variable outside all its ranges is
  `<not available at this instruction>`, not omitted.
- XMM: `Registers.xmm` is `?[16]u128` and **null means "nobody vouches for them"** —
  `registersFrom` doesn't carry the live thread's XMM into an unwound frame (the
  unwinder doesn't follow `SAVE_XMM128`), and `Symbols.xmmBytes` refuses without a
  bank. CV numbers use their own table (`xmmPart`): XMM0..7 and XMM8..15 are **not
  adjacent** (154.. and 252.., 211=MXCSR in between), and LLVM emits the whole
  register for an f64. On the Windows side, `CONTEXT_FULL` alone doesn't include the
  FP state — the `0x8` bit does; without it every XMM reads as a believable `0.0`.

**Linux backend (`linux.zig`):**

- Four places where Linux is not Windows and the backend builds it by hand (a
  backend that merely compiled would answer plausibly and falsely): it traces
  *threads*, not processes (hence explicit stop-the-world); no process-creation
  event or loader breakpoint (synthesized from the `execve`'s single `SIGTRAP`); no
  `first_chance` (a fatal signal is reported immediately and delivered on the next
  resume); libraries arrive without an event (diffed from `/proc/<pid>/maps` at each
  stop). Explained in the header of [linux.zig](src/target/linux.zig).
- Write through `PTRACE_POKEDATA`, never `process_vm_writev` — the latter respects
  page protection, and every breakpoint is a byte in a read-only page: the other way
  round, breakpoints never fire.
- `si_code` is the only thing distinguishing an `int 3` from a single step from a
  watchpoint — it decides whether rip is rewound one byte.
- `stopTheWorld`/`freezeAll` must keep their `freeze_timeout_ms` (via
  `waitForThread`): waiting without a deadline on a thread in D state hangs the
  debugger with no diagnostic. A thread that doesn't stop in time is left running
  and recorded as running — `lockWorld` documents that as acceptable. The timeout
  branch has no test: a reliable D-state thread isn't portable.

**Disassembler and unwinder (`x86.zig`, `Unwind.zig`):**

- `x86.zig` is a leaf module with no dependencies because `core/` and `symbols/`
  both need it; moving it into either inverts the layers. Its rule: an instruction
  it can't measure returns `null`, never a guessed length — the caller walks
  forward, so one bad length corrupts every following instruction.
- Decoding lives in `Debugger.disassemble`, not the CLI: the core produces data,
  each surface lays it out. It reads via `Debugger.readMemory`, so listings never
  show the debugger's own `0xCC`.
- VEX/EVEX table traps: `pp=10` is **F3** and `pp=11` is **F2** (not numeric order —
  reversed, every double renames to its float cousin); vvvv is ones-complemented and
  **the opcode decides who uses it**, not the value; in EVEX, suppress the *name*
  (never the length) for masks, zmm, or compressed disp8 — the displacement byte is
  scaled, and unscaled prints `[rbp-0x8]` for `[rbp-0x40]`.
- `Unwind.epilogueStep` deliberately does **not** accept `jmp` as an epilogue
  terminator, so a tail call is still lost — accepting it would let any
  unconditional `jmp` mid-function pass as an epilogue, where the stack isn't torn
  down and `[rsp]` invents a caller.

**Value rendering (`Value.zig`):**

- The rule the stdlib recognizers are built on: **a recognizer that isn't sure
  doesn't format** — it falls back to structural rendering. A misread `ArrayList`
  prints an invented list with the exact shape of a correct answer. Each recognizer
  checks shape (exact fields and classes) and name (which changes across compiler
  versions), plus data sanity (`len > capacity` is not a list).
- `HashMap`: key/value types exist only in the type *name* (parsed by
  `genericArgs`); if they don't resolve, don't format. The layout (Header before the
  `metadata` pointer, bit 7 marks a live slot) is validated before printing — the
  strong check is that used slots equal the declared `size`, two numbers from
  different places.
- `MultiArrayList` and `ArrayHashMap` are excluded **on purpose**: their per-field
  arrays are sorted by descending alignment with a non-stable sort, so field order
  isn't derivable from the type, and CodeView doesn't record alignment. A wrong
  order doesn't fail — it prints real bytes from the wrong columns. The reasoning is
  written in [Value.zig](src/core/Value.zig) where someone would go to add them.
