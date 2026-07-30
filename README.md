# Bugzap

> This project was vibe-coded: built end to end in conversation with an AI agent
> (Claude), including its tests and these documents.

Native debugger for Zig binaries, written in Zig. The core knows nothing about the OS
and talks to the platform through a narrow boundary, and that is **verified, not just
claimed**: `zig build check-linux` compiles the entire debugger against a non-Windows
backend, and when the `ptrace` backend was written, the core didn't need touching.

It works on **Windows x64 and Linux x64**, with nearly equal capabilities. The
remaining differences are at the end, in [Limitations](#current-limitations), and they
are concrete.

## Usage

Requires **Zig 0.16.0** or newer. Windows is the build host; the Linux binaries
come out of cross-compilation (and run natively, or under WSL).

```powershell
zig build
.\zig-out\bin\bugzap.exe <program.exe> [program args...]
.\zig-out\bin\bugzap.exe --attach <pid>       # something already running
.\zig-out\bin\bugzap.exe --open <file.dmp>    # post-mortem on a minidump
```

On Linux, `zig build linux` cross-compiles the binaries to `zig-out/linux` and they
are used the same way.

When **launching**, the debugger stops at the *loader entry* — the point where the
image and its DLLs are already mapped, so it's the first moment breakpoints can be
placed on real addresses.

When **attaching**, it stops wherever the program happened to be; and when you leave
(`detach`, or simply exiting) **the program keeps running**. That includes removing
the `0xCC` bytes before letting go: a trap with no debugger to catch it kills the
process the moment that byte executes.

When **opening a dump**, inspection works the same and everything that would execute
anything refuses by name. There is nothing to run in a corpse, and saying so is
better than a silent no-op.

### Commands

| Command | What it does |
|---|---|
| `continue`, `c` | Resumes until the next breakpoint or until it finishes. Ctrl+C drops back in instead of killing the debugger |
| `step`, `s` | Advances **one line**, stepping into calls |
| `next`, `n` | Advances **one line**, stepping over calls |
| `finish`, `fin` | Runs until the current function returns |
| `stepi`, `si` | A single machine instruction |
| `until [loc]`, `advance <loc>` | Runs to a location — or to the function's return, whichever comes first. Bare `until` is "next, but don't go round the loop again" |
| `return` | Pops the innermost frame without executing the rest of it |
| `backtrace`, `bt` | Call stack, with inline frames marked. `*` marks the selected frame |
| `frame <n>`, `f` | Looks at frame n instead of the innermost one, with the registers the unwinder recovered for it |
| `up` / `down` | Moves the frame selection one caller up or down |
| `break <loc>`, `b` | Sets a breakpoint. `break <loc> if <expr>` for a conditional one |
| `tbreak <loc>` | A breakpoint that removes itself once it has stopped the program |
| `ignore <loc> <n>` | Skips the next n hits of that breakpoint |
| `logpoint <loc> <msg>` | Prints and **keeps going** instead of stopping; `{expr}` is evaluated |
| `delete <addr>`, `d` | Removes a breakpoint |
| `list`, `l` | Lists breakpoints and watchpoints, with condition and hit counts |
| `watch <name\|addr>` | Stops when those bytes are **written** (hardware, 4 maximum) |
| `rwatch <name\|addr>` | Same, also on reads |
| `unwatch <n>` | Removes watchpoint n |
| `locals`, `v` | Variables and parameters of the **selected** frame, with their values |
| `print <expr>`, `p` | Evaluates an expression: `a.b.c`, `arr[i]`, `*p`, `x.?`, `&x`, arithmetic |
| `set <lval> = <v>` | Changes a variable, field, or element. `set $rip = 0x...` for registers |
| `threads` | Lists the threads; `*` marks the selected one |
| `thread <n>` | Selects a thread; everything else applies to it from then on |
| `modules` | The loaded images (exe and DLLs), their range and whether they have symbols |
| `inlines [text]` | Code the optimizer inlined and where it came from |
| `funcs [text]` | Searches functions by substring |
| `regs` | x86-64 register dump |
| `mem <addr> [len]` | Memory hexdump (64 bytes by default) |
| `x[/NFU] <addr>` | Examine memory, GDB style: count, format and unit letters in any order |
| `find <what>` | Searches memory for bytes or text, skipping unreadable pages |
| `disas [addr] [n]`, `u` | Disassembles, Intel syntax, with the pc marked and targets symbolized |
| `base` / `entry` | Load address / entry point |
| `dump <path>` | Writes a minidump of the program (full memory; Windows only) |
| `detach` | Stops debugging and **leaves the program running** |
| `help`, `h` / `quit`, `q` | Help / exit |

Two notes that save time:

- **`inlines`** is the answer to *"why doesn't my breakpoint fire?"*. In an optimized
  build a small function usually has an out-of-line copy that nobody calls, plus the
  inlined chunks, which are what actually executes.
- **In `disas`, a bare number is a count** (`disas 30`), not an address. An address
  carries `0x`, or is `base`/`entry`. The rest of the CLI accepts bare digits as hex
  (`mem 1000` reads 0x1000); in `disas`, a count is the reading you actually want.

### Locations

`<loc>` accepts, in this order of preference:

- **`main.zig:42`** — file and line (the file matches by suffix, no need for the
  full path). If that line has no code, the next one that does is used.
- **`add`** — function name; the breakpoint is placed *after the prologue*,
  where the arguments are already readable. If the function was **inlined**, the name
  covers **several locations** — the out-of-line copy and each inlined chunk —
  and the breakpoint is placed on all of them. A single address would be a breakpoint
  that reports success and never fires.
- A name is searched in **all images**, not just the exe: a function in one of
  your own DLLs is as legitimate a target as one in the program.
- `0x7ff6218b0610` — absolute hex address.
- `entry`, `base`, or sums: `base+0x110610`.

The last one is useful when there are no symbols: absolute addresses change on
every run because of ASLR, but **RVAs** (offset from the base) are stable.

## Symbols: two formats, a single set of tables

On Windows, Zig generates a **`.pdb`** file next to the executable (not DWARF inside
the PE, contrary to a common assumption). The debugger locates it via the path
recorded in the PE and **validates GUID and age**: if the `.pdb` is from another
build, it prefers giving no symbols over giving wrong ones. On Linux it's **DWARF**,
inside the ELF itself.

What there is **not** is two readers. The DWARF reader fills the same structures as
the CodeView one, so the indices, the lookups, the expression evaluator, and the
value renderer are **one** and tested once. A `[]const u8` looks the same on both
platforms because the code that draws it is the same.

If there is no debug information, everything keeps working with raw addresses; only
name and line resolution is lost.

**Each image has its own.** The exe and each library are registered with their range,
and their symbols are loaded the first time an address inside is asked about —
a trivial process maps thirty-odd system DLLs and none of them comes with a `.pdb`.
`modules` says which have been looked at and which haven't, which are two distinct
facts.

This is also what makes the unwinding correct: the tables are chosen **per frame**,
according to the image where the rip lives. With those of a single image, a DLL frame
came out with an **invented** caller — an address with no record was treated as a
leaf function, `[rsp]` was read, and that was called the return address.

## Three ways to use it

The same binary serves three frontends over the same core:

| Mode | Command | For whom |
|---|---|---|
| REPL | `bugzap <exe>` | You, in the terminal |
| DAP | `bugzap --dap` | Editors: VS Code, Neovim (nvim-dap), Zed, Helix |
| MCP | `bugzap --mcp` | AI agents (Claude Code) |

In DAP and MCP modes, **stdout carries the protocol**: the debugged program's output
is captured through a pipe and forwarded as events (DAP) or in the tool responses
(MCP), instead of mixing with the console.

The rule followed with all three: **a feature that only reaches one surface is a
feature two thirds of the product doesn't have.** The CLI is the least-used surface
in practice; the DAP is how a person uses it and the MCP is how an agent does.

### MCP mode: let Claude debug for you

[.mcp.json](.mcp.json) already leaves the server registered for this project.
Twenty-seven tools:

| Group | Tools |
|---|---|
| Session | `debug_launch`, `debug_attach`, `debug_open_dump`, `debug_write_dump`, `debug_detach` |
| Execution | `debug_continue`, `debug_step`, `debug_run_to`, `debug_return` |
| Breakpoints | `debug_set_breakpoint` (condition, ignore count, logpoint), `debug_clear_breakpoint`, `debug_set_watchpoint`, `debug_clear_watchpoint` |
| Inspection | `debug_locals`, `debug_backtrace`, `debug_evaluate`, `debug_registers`, `debug_read_memory`, `debug_examine_memory`, `debug_find_memory`, `debug_disassemble`, `debug_threads`, `debug_modules`, `debug_output` |
| Writing | `debug_set_variable`, `debug_set_register`, `debug_write_memory` |

Each tool responds with text that is already interpretable: `debug_continue` returns
in a single response the program's output, where it stopped, the function, the
file:line and the source code of that line — no second call needed to figure out
where it is.

And some things are stated **because an agent would misread them otherwise**: an
inlined frame is marked `[inlined]` (it isn't on the machine stack, so it has no
return address of its own); a frame from a library carries `[image]`; a logpoint's
output goes under `Debugger log:` and not mixed with the program's; and a
`step out` reports a *step*, not a breakpoint, because the temporary breakpoint it
uses to get there was chosen by the debugger, not the agent.

`debug_disassemble` is the tool to fall back on **when the source view runs out**: an
optimized build where a local isn't available, a crash in a function with no lines,
or a step that landed somewhere unexpected.

Trying it by hand:

```powershell
'{"jsonrpc":"2.0","id":1,"method":"tools/list"}' | bugzap.exe --mcp
```

### DAP mode

Verified against a client that simulates VS Code: `initialize`, `launch`,
`setBreakpoints` (with verification and line relocation), `configurationDone`,
`stackTrace` (with pagination and `instructionPointerReference`), `scopes`, `variables`,
`evaluate`, `continue`, `next`, `stepIn`, `stepOut`, `disassemble`, plus events
`stopped`, `output`, `exited` and `terminated`.

Also `pause`, `attach`, `modules`, `setVariable`/`setExpression`,
`setDataBreakpoints` and expansion of the variables panel.

In editors that allow configuring the adapter command directly
(nvim-dap, Zed, Helix) it works by pointing at `bugzap --dap`, nothing more. VS
Code doesn't allow that: it needs an extension that registers the debugger type —
install [`vidbar.bugzap`](https://marketplace.visualstudio.com/items?itemName=vidbar.bugzap)
from the Marketplace (its source is [vscode-extension/](vscode-extension/), and
copying that folder into `~/.vscode/extensions` works too, compiling nothing).

## Using it from VS Code (terminal mode)

An alternative to the extension, if you prefer the CLI in a terminal: the
integration goes through **tasks**.

If `zig-out\bin` is on your PATH, `bugzap` can be invoked by name from any
project (restart VS Code so it inherits the updated PATH).

**In this project** there are ready-made tasks in [.vscode/tasks.json](.vscode/tasks.json):
`Ctrl+Shift+P` → *Run Task* → `debug testee`.

**In another project of yours**, create its `.vscode/tasks.json` with:

```json
{
  "version": "2.0.0",
  "tasks": [{
    "label": "bugzap",
    "type": "shell",
    "command": "zig build && bugzap.exe ${workspaceFolder}/zig-out/bin/myapp.exe",
    "problemMatcher": [],
    "presentation": { "reveal": "always", "focus": true, "panel": "dedicated", "clear": true }
  }]
}
```

`"focus": true` matters: the REPL reads from stdin, so the panel must have keyboard
focus. It's worth binding a shortcut to *Run Task* if you're going to use it a lot.

## Example session

```
> bugzap.exe .\zig-out\bin\testee.exe
* stopped at loader entry 0x7ffa407bd7bd (thread 8460)
(bugzap) break add
breakpoint set at 0x7ff6cba127f5 at main.zig:8 in add
(bugzap) continue
* breakpoint hit at 0x7ff6cba127f5 (thread 8460) at main.zig:8 in add
      8 |     const result = a + b; // <- good spot for a breakpoint
(bugzap) bt
* #0  0x7ff6cba127f5 at main.zig:8 in add
  #1  0x7ff6cb9ff651 at main.zig:161 in main
  #2  0x7ff6cb9ffa40 in callMain [inlined] at start.zig:737
  #3  0x7ff6cb9ffa40 at start.zig:485 in WinStartup
  #4  0x7ffa3f23e957
  #5  0x7ffa4074ad6c
(bugzap) next
* stepped to 0x7ff6cba12811 (thread 8460) at main.zig:9 in add
      9 |     return result;
(bugzap) print a + b
  a + b = 10 (0xa)
(bugzap) finish
* stepped to 0x7ff6cb9ff651 (thread 8460) at main.zig:161 in main
    161 |         const r = add(i, 10);
```

Three details of that dump that are not accidental:

- **`#2` and `#3` share an address.** `callMain` was inlined into `WinStartup`:
  there's one frame on the machine stack and two functions in the source, and marking
  which is which is the difference between that and an invented stack.
- **`#4` and `#5` have no name**, and they appear anyway. They are
  `BaseThreadInitThunk` and `RtlUserThreadStart`, which come with no `.pdb` on any
  machine. They are on the stack; trimming there would be reporting a stack that ends
  where our debug information ends, which is a different claim.
- **`finish` says *stepped*, not *breakpoint*.** It gets there by planting a
  temporary breakpoint at the return address, and calling that "a breakpoint was hit"
  would attribute the stop to an address the debugger chose.

### Disassembly

```
(bugzap) disas
add:
->0x00007ff7d9c427f5  44 01 c2        add edx, r8d
  0x00007ff7d9c427f8  89 55 f0        mov dword ptr [rbp - 0x10], edx
  0x00007ff7d9c427fb  0f 90 c0        seto al
  0x00007ff7d9c427fe  70 02           jo 0x7ff7d9c42802 <add+0x22>
  0x00007ff7d9c42806  e8 45 0a ee ff  call 0x7ff7d9b23250 <integerOverflow>
  0x00007ff7d9c42811  48 83 c4 40     add rsp, 0x40
  0x00007ff7d9c42815  5d              pop rbp
  0x00007ff7d9c42816  c3              ret
```

Intel syntax, the pc marked with `->`, a header when crossing into another function,
and jump targets and `[rip+disp]` references resolved to absolute addresses and
symbolized. It starts at the pc of the **selected frame**, so `frame 1` and then
`disas` shows the caller. And it reads memory through the same path as everything
else, which is what keeps a listing from ever showing the debugger's own `0xCC`
bytes as program code.

SSE, VEX and EVEX instructions are named — Zig compiles to native, so optimized
float code is full of them. An instruction the decoder can **measure** but not
**name** (an EVEX form with masks, zmm registers or compressed displacement) comes
out as `(unknown)` with its bytes. The two are separate answers on purpose: the
listing stays aligned and all following instructions stay right, which is strictly
more useful than refusing to print the line. Naming one wrong poisons the whole page.

## Variables: rendering with Zig semantics

Here is the difference versus GDB/LLDB, which look at Zig through C glasses. The
same frame looks like this:

```
(bugzap) locals
  color: main.Color = .green
  flags: main.Flags = 0b00000001
  err: anyerror = error.InvalidInput
  err_union: error{InvalidInput,OutOfMemory}!u32 = 42
  nested: main.Nested = .{ .label = "nested label", .point = .{ .x = 1, .y = 2 }, .color = .blue }
  array: [4]i32 = .{ 5, 6, 7, 8 }
  sentinel: [:0]const u8 = "sentinel string"
  many: *u8 = 0x7ff63022e0fc "many pointer"
  maybe: ?main.Point = .{ .x = 3, .y = -7 }
  nothing: ?u32 = null
  shape: main.Shape = .{ .circle = 2.5 }
  message: []const u8 = "hello from the debuggee"
  list: *ArrayList(u32) = .{ 11, 22 } (len 2, capacity 33)
```

- **Enums** by name: `.green`, not `1`.
- **Errors** by name: `error.InvalidInput`, not `142`.
- **Error unions** show the value if there's no error, or the error if there is.
- **Slices** show their content, not `{ ptr, len }`; byte slices (including
  sentinel-terminated ones, `[:0]const u8`) as quoted text.
- **Optionals** show the value or `null`, not `{ payload, some }`.
- **Tagged unions** show **only the active variant** (`.circle = 2.5`).
- **Structs and arrays** in Zig syntax: `.{ .x = 3, .y = -7 }`, `.{ 5, 6, 7, 8 }`.
- **Pointers** are followed one level (`-> value`), because Zig passes many
  arguments by reference and you'd see only an address; byte pointers are shown
  as a string.
- **Stdlib containers** render as what they mean, not as their implementation: an
  `ArrayList` as a list with `len` and `capacity`, a `HashMap` as `.{ 9 -> 900,
  7 -> 700 } (size 2)`. A recognizer that isn't sure **doesn't format** and falls
  back to the structural rendering — a wrong guess would print a plausible list
  the program never had.

And all of that works **in an optimized build**, which is where it matters:

- A local that lives **in a register** is read. In `ReleaseFast` that's where most of
  them are, and they all used to come out as `<held in a register>` with the value two
  lookups away. Careful if this gets touched: the register number CodeView carries is
  that of the *subregister* the compiler used — an `i32` is `EAX`, not `RAX`, and they
  are different numbers.
- The locals of an **inline frame** are its own, not the surrounding frame's, on both
  platforms.
- A variable outside all the ranges the compiler gave for it is reported as
  `<not available at this instruction>` instead of disappearing or reading the slot
  anyway. It's a different claim from "doesn't exist".

### What the debug format doesn't allow

These aren't debugger bugs, but limits of the information the compiler generates:

- **`u3`, `i7` and other arbitrary-width integers** show as the rounded-up type
  (`u8`): what's stored is the size in bytes, not the declared width.
- **The fields of a `packed struct` are lost**: Zig lowers it to an integer, so
  we show the bits (`0b00000001`) instead of inventing names.
- A constant the compiler can fold (`const x = 3;`) **doesn't reach the
  binary**, and a parameter that is only discarded with `_ = x;` isn't emitted either.
- Values of **anonymous or casted enums** that match no declared name are shown
  as a number.
- **On Windows, an uninitialized local prints garbage.** CodeView doesn't record the
  declaration line, so there is no way to know the slot isn't valid yet.
  DWARF does record it.

## Code structure

| File | Role |
|---|---|
| [src/main.zig](src/main.zig) | REPL: command parsing and presentation |
| [src/x86.zig](src/x86.zig) | x86-64 decoder and disassembler. Leaf module with no dependencies, because `core/` and `symbols/` both need it |
| [src/core/Debugger.zig](src/core/Debugger.zig) | OS-agnostic core: breakpoints, stepping, event loop policy |
| [src/core/Modules.zig](src/core/Modules.zig) | The loaded images, with their ranges and lazily loaded symbols |
| [src/core/Expr.zig](src/core/Expr.zig) | Expression evaluator, read-only and unaware of OS or symbol format |
| [src/core/Value.zig](src/core/Value.zig) | Value rendering with Zig semantics |
| [src/target/Target.zig](src/target/Target.zig) | The boundary: the `live`/`dump` union, `DebugEvent`/`Registers`, and the contract verified at comptime |
| [src/target/windows.zig](src/target/windows.zig) | Win32 backend: `CreateProcessW`, Debug API, `CONTEXT`, memory, debug registers |
| [src/target/linux.zig](src/target/linux.zig) | ptrace backend: `fork` + `PTRACE_TRACEME`, the hand-built all-stop model, watchpoints via `POKEUSER` |
| [src/target/Minidump.zig](src/target/Minidump.zig) | Minidump parser: pure over a buffer, no files or OS calls |
| [src/target/DumpTarget.zig](src/target/DumpTarget.zig) | A dump as if it were a target: it replays itself as a stream of events |
| [src/symbols/Symbols.zig](src/symbols/Symbols.zig) | The tables and lookups, shared by both formats; and the CodeView reader |
| [src/symbols/Types.zig](src/symbols/Types.zig) | TPI stream parser: CodeView types (structs, pointers, arrays, forward refs) |
| [src/symbols/Elf.zig](src/symbols/Elf.zig) | ELF reader: sections and image base, validating every bound |
| [src/symbols/Dwarf.zig](src/symbols/Dwarf.zig) | Loads DWARF: lines and functions into the **same** tables as CodeView |
| [src/symbols/DwarfInfo.zig](src/symbols/DwarfInfo.zig) | The walk over the DIE tree: locals, globals, types and inline sites |
| [src/symbols/Unwind.zig](src/symbols/Unwind.zig) | Unwinding via `.pdata`/`.xdata`, and epilogue recognition |
| [src/symbols/EhFrame.zig](src/symbols/EhFrame.zig) | Unwinding via `.eh_frame` in ELF, on top of `std`'s CFI VM |
| [src/session/Session.zig](src/session/Session.zig) | The session DAP and MCP share: results as data, output captured |
| [src/dap/Server.zig](src/dap/Server.zig) | DAP adapter, with a reader thread so `pause` can get through |
| [src/mcp/Server.zig](src/mcp/Server.zig) | MCP server: the 27 tools |
| [testee/](testee/) | The test programs: hostile types, threads, a DLL loaded at runtime, one that blows up, one that waits for an attach |

Recommended reading in that order: `Target.zig` (the contract), `windows.zig`
(how Windows fulfills it), `Debugger.zig` (the interesting logic: the dance of
restore byte → single-step → re-arm `0xCC`).

## How a breakpoint works (summary)

1. Save the original byte at the address and write `0xCC` (`int3`).
2. When executed, the CPU raises an exception; the OS delivers it to us and freezes
   the process. RIP ended up *past* the byte, so it's rewound 1 byte.
3. To continue: restore the real byte, enable single-step, execute that one
   instruction, put the `0xCC` back and keep going.

Step 3 is the reason `Debugger.zig` has the `stepping_over` and `internal_step`
fields: there's an internal single-step the user must never see.

## How it's tested

```powershell
zig build test          # unit tests, no processes launched
zig build integration   # end-to-end cases against the real debugger (1 is a pinned gap)
zig build check-linux   # compiles everything for Linux: the OS boundary
zig build linux         # cross-compiles the debugger and its debuggees to zig-out/linux
```

The end-to-end tests drive the real binary: **through the REPL** comparing exact
transcripts, **through MCP and DAP** comparing substrings in order, **one that
starts a process, attaches, and checks it's still alive afterwards**, and **one
that crashes a program**, writes a minidump and opens it in a second session with
no process or handles.

And on Linux, actually running in WSL: the unit suite and its own end-to-end cases,
one of them against an optimized binary. The details are in
[TESTING.md](TESTING.md), which collects the traps that already cost time.

Two project rules that explain the shape of almost all the code:

- **Every test is verified by mutation**: break the production line, demand red,
  restore. A test that doesn't go red isn't looking at anything, and "doesn't
  compile" doesn't count as passing. Two recently written tests passed with the
  logic they claimed to test disabled, and that's how they were found.
- **When data can't be interpreted, `null`.** Never a plausible invented value. In a
  debugger a credible but false answer sends you chasing the wrong bug, and that's
  the most expensive failure there is. Almost every defect fixed here was of that
  family, not crashes.

## Current limitations

Ordered by how much they show. The full list, with what it takes to close each one,
is in [PLAN-GAPS.md](PLAN-GAPS.md).

- **On Linux, DWARF location lists are not read.** A variable whose
  `DW_AT_location` is a loclist is omitted instead of followed. In an optimized build
  that's most of the locals, so there `locals` shows less than what the file says.
  Omitting is honest — but it is still less.
- **On Linux, 28% of inline sites are omitted** — those describing their extent
  with `DW_AT_ranges` instead of `low_pc`/`high_pc`. Measured: 3418 of 12398. They
  are counted in the diagnostics, so a backtrace with fewer source links than the
  program has comes with a reason and not a shrug.
- **On Linux, `break add` is ambiguous.** DWARF gives the short name, so it collides
  with compiler_rt's `add`; in CodeView this is disambiguated via the inline sites and
  there's no equivalent here yet. `funcs add` lists the candidates and `break main.zig:8`
  works. It's the only pinned *known gap* in the Linux suite.
- **No post-mortem on Linux.** `--open` reads Windows minidumps; the equivalent is
  a core file, and reading it would be a fourth class of target rather than a variant
  of this one. A field crash on Linux can't be opened today.
- **Variables in TLS are unreachable on Windows.** They live behind the TEB, which
  is a separate mechanism from the register context, and it isn't followed yet.
- **A tail call isn't recognized as an epilogue.** `ret` is accepted as terminator
  and `jmp` isn't, on purpose: accepting it would let any unconditional `jmp` in the
  middle of a function pass as an epilogue, where the stack isn't torn down — and
  there, reading `[rsp]` as a return address invents a caller.
- **The disassembler suppresses the name — never the length — of EVEX forms it
  can't render faithfully**: masks, zmm registers, compressed displacement. Those
  print as `(unknown)` with their bytes, and the listing stays aligned.
- The debug information can simply **not describe** something: if LLVM didn't emit
  `S_INLINESITE` for an inlined function, there's no registered copy to point a
  breakpoint at, and the debugger can't invent one.

## License

MIT — see [LICENSE](LICENSE).
