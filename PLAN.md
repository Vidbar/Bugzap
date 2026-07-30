# Bugzap — Project plan

Native debugger for Zig binaries, written in Zig. MVP on Windows, designed from day 1 to extend to Linux. Educational project: the goal is to understand every piece, not to get there fast.

> **This document is the original design plan and its milestone log.** For the
> current state and the pending list, go to
> [PLAN-GAPS.md](PLAN-GAPS.md) — the plan that continued from here. What follows
> is kept because the reasoning and the pitfalls are still valid (in
> particular the PDB-versus-DWARF premise, which was wrong in the initial
> version and is debunked below).

## Design principles

1. **The core does not know the OS.** Everything platform-specific lives behind an interface (`src/target/`). The core (breakpoints, stepping, symbols) only talks to that interface.
2. **Symbols: PDB on Windows, DWARF on Linux.** ⚠️ *The original premise of this plan was
   "DWARF only" — it is false.* Verified on Zig 0.16: LLD does **not** emit `.debug_*`
   sections in the PE (not even with the `-gnu` ABI); it emits a separate `.pdb` file with CodeView. So
   `symbols/` has one implementation per format, unified behind the same API
   (`lineForAddress`, `addressForLine`, `functionForAddress`). Consequence for
   Milestone 4: Zig's rich types will require parsing CodeView types on Windows, which is
   considerably more work than reading DWARF.
3. **CLI first, DAP later.** A simple REPL validates the core; the DAP server (VS Code) comes when the core is solid.

## Architecture

```
┌─────────────────────────────────────┐
│  Frontends: CLI (REPL)  │  DAP*     │   * futuro
├─────────────────────────────────────┤
│  core/: Debugger, Breakpoints,      │
│  Stepping, Frames, Variables        │
├──────────────────┬──────────────────┤
│  symbols/: DWARF │  target/:        │
│  (compartido     │  windows.zig     │
│   Win + Linux)   │  linux.zig*      │
└──────────────────┴──────────────────┘
```

### The platform interface (`target/Target.zig`)

Minimal contract each OS implements:

| Operation | Windows | Linux (future) |
|---|---|---|
| `launch(path, args)` | `CreateProcessW(DEBUG_ONLY_THIS_PROCESS)` | `fork` + `PTRACE_TRACEME` + `execve` |
| `waitForEvent()` | `WaitForDebugEvent` | `waitpid` + decode signal |
| `resume(...)` | `ContinueDebugEvent` | `PTRACE_CONT` |
| `readMemory` / `writeMemory` | `ReadProcessMemory` / `WriteProcessMemory` | `process_vm_readv` / `PTRACE_POKEDATA` |
| `getRegisters` / `setRegisters` | `GetThreadContext` / `SetThreadContext` | `PTRACE_GETREGSET` |
| `singleStep()` | TF flag in EFlags + continue | `PTRACE_SINGLESTEP` |

Events normalized to our own `DebugEvent` (union): `process_created`, `breakpoint_hit`, `single_step`, `exception`, `thread_created/exited`, `module_loaded`, `process_exited`, `output_string`.

Backend selection at comptime: `switch (builtin.os.tag)`.

## Roadmap (milestones)

### Milestone 1 — Windows MVP: process control ✅ COMPLETED
- [x] Launch a child process with `CreateProcessW` + `DEBUG_ONLY_THIS_PROCESS`
- [x] Event loop: `WaitForDebugEventEx` / `ContinueDebugEvent`, translated to `DebugEvent`
- [x] Read/write process memory (+ mask our own `0xCC` bytes when reading)
- [x] Read/write a thread's registers (`CONTEXT`, x86-64, read-modify-write)
- [x] Breakpoint by address: write `0xCC`, on hit restore the byte and rewind RIP
- [x] Continue after breakpoint: single-step over the original instruction and re-arm the `0xCC`
- [x] REPL: `continue`, `step`, `break`, `delete`, `list`, `regs`, `mem`, `base`, `entry`, `help`, `quit`
- [x] `base+0x...` (RVA) addresses to survive ASLR without symbols

### Milestone 2 — Symbols ✅ COMPLETED
- [x] Locate and validate the `.pdb` from the PE (`std.coff`: path, GUID and age to
      detect a stale PDB)
- [x] Line table in **both directions** from the `DEBUG_S_LINES` subsections
      (the stdlib only resolves address→line; we build the inverse ourselves)
- [x] Function table from the `S_GPROC32`/`S_LPROC32` symbols
- [x] RVAs + actual load base to survive ASLR
- [x] `break file.zig:42`, `break function` (skipping the prologue), `funcs <substring>`
- [x] Show `file:line in function` and the source line when stopping
- [x] Clean degradation without symbols (everything keeps working with addresses)

### Milestone 3 — Stepping and stack ✅ COMPLETED
- [x] `step` (steps into calls) and `next` (steps over them) at **line** level
- [x] `stepi` (instruction) and `finish` (until the function returns)
- [x] Temporary breakpoints with an `rsp` guard (correct with recursion)
- [x] Backtrace with frame pointers, including the case of stopping in the prologue
- [ ] **Pending and important**: real unwinding from `.pdata`/`UNWIND_INFO`.
      The frame-pointer chain fails even in Debug: Zig uses
      `lea rbp,[rsp+N]` in functions with a large frame, so `[rbp+8]` is not
      the return address. Today this is detected and the error is reported instead of
      guessing, but `finish` does not work in those functions.

### Milestone 4 — Variables ✅ COMPLETED (baseline)
- [x] Our own parser for the TPI stream (CodeView types) — the stdlib doesn't have one
- [x] Resolution of *forward references* (pointers point at empty stubs;
      the full definition must be looked up by name)
- [x] Locals from `S_LOCAL` + `S_DEFRANGE_FRAMEPOINTER_REL`, with the base register
      read from `S_FRAMEPROC` and **filtered by PC range** (a variable that isn't
      live yet is not shown, instead of displaying stack garbage)
- [x] Rendering with Zig semantics: slices with contents, strings as text,
      structs in `.{ .field = value }` syntax, optionals as value or `null`,
      tagged unions showing **only the active variant**
- [x] Auto-dereference of pointers (Zig passes many arguments by reference)
- [x] Enum names (`.green`) and error names (`error.InvalidInput`) by reading
      `LF_ENUMERATE` from the field list, following the `LF_INDEX` continuations
- [x] Locals in `S_DEFRANGE_REGISTER_REL` (Zig uses them for aggregates passed
      by reference: structs and arrays, which didn't show up before) and detection of
      the ones that live in a register
- [x] Sentinel-terminated slices (`[:0]const u8`) detected by the `{ptr,len}` shape
      instead of by the type name; pointers to bytes as strings
- [ ] Pending: expressions (`p.x`, `arr[2]`, explicit deref)

### Milestone 5 — Session layer + DAP + MCP ✅ COMPLETED
- [x] Capture of the debuggee's stdout/stderr through a pipe (`PeekNamedPipe`, non-blocking)
- [x] `session/Session.zig`: structured results, shared by both adapters
- [x] **DAP** (`bugzap --dap`): Content-Length framing, verified breakpoints,
      stackTrace, scopes/variables, evaluate, stepping and
      `stopped`/`output`/`exited` events. Verified with a client that simulates VS Code.
- [x] **MCP** (`bugzap --mcp`): line-delimited JSON-RPC, 11 tools; each
      response already carries the context (output + location + source line)
- [ ] Pending for VS Code: minimal extension that registers the `bugzap` type
- [ ] **Pending**: timeout on resume. Today `waitForEvent` uses `INFINITE`, so
      a program that doesn't stop leaves the DAP/MCP client hanging. We need
      to pass a deadline through `Target.waitForEvent` and return a "running" state.

### Milestone 6 — Linux backend
- [ ] Implement `target/linux.zig` with ptrace; core, session, DAP and MCP don't change
- [ ] Symbols: DWARF implementation with the same API as `symbols/Symbols.zig`
- [x] The claim that "the core doesn't change" **is verified**:
      `zig build check-linux` compiles everything for Linux against a stub backend, and
      fails naming the file if someone puts an OS dependency in the core

## What came after the milestones

Milestones 1–5 closed the prototype. From there the work moved to
[PLAN-GAPS.md](PLAN-GAPS.md), which goes by phases and tracks the real state:
indexes in the lookups, unwinding via `.pdata` (the "pending and important" item of
Milestone 3), multithreading with a selectable thread, hardware watchpoints, an expression
evaluator (the pending item of Milestone 4), conditions/hit counts/logpoints, DLL
symbols with per-image unwinding, non-destructive attach, post-mortem over minidumps
and inline frames.

Two pending items from this document remain open and are noted there with what's
needed: the **timeout on resume** from Milestone 5, and the **VS Code extension**.

## Known pitfalls

- **The loader's first breakpoint:** Windows delivers an initial breakpoint exception (from the loader) at startup — it must be ignored, it's not yours.
- **First vs second chance:** on `EXCEPTION_DEBUG_EVENT`, decide `DBG_CONTINUE` (you handled it) vs `DBG_EXCEPTION_NOT_HANDLED` (pass it to the program).
- **RIP after int3:** on hitting `0xCC`, RIP points at the *next* instruction; you must rewind 1 byte.
- **Re-arming breakpoints:** restore byte → single-step → write `0xCC` again, or two threads can slip through.
- **Unicode:** use the Win32 `W` APIs and convert UTF-8 ↔ UTF-16 (`std.unicode`).

## References

- Tim Misiak — *Writing a Debugger From Scratch* (series, Windows/x64): https://www.timdbg.com
- Sy Brand — *Writing a Linux Debugger* (ptrace + DWARF)
- The `std.debug` code in the Zig stdlib (DWARF, PE, ELF parsing)
- DWARF 5 spec: https://dwarfstd.org
- Debug Adapter Protocol: https://microsoft.github.io/debug-adapter-protocol
