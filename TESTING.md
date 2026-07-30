# How this project is tested

A debugger fails in a particularly expensive way: it doesn't give a noticeably
incorrect result, but a plausible answer about the state of another process. A
wrong line number or a badly rendered value sends whoever is debugging off
chasing the wrong bug. That's why a passing test isn't enough here: you have to
prove that it **can fail**.

This document records the procedure and the traps that already cost time.
If you're going to add tests, read it first.

## The two commands (and a third that is cheap)

```bash
zig build test          # unit tests, fast, launches no processes
zig build integration   # end-to-end, runs the debugger against real programs
zig build check-linux   # compiles everything for Linux: the OS boundary
```

**The first two are mandatory** before considering anything done. They have
failed independently more than once.

The third takes seconds and runs nothing: it compiles the full debugger for
`x86_64-linux`. It's what keeps an OS dependency from leaking outside
`src/target/` — the whole design rests on that separation and until this gate
existed nobody had actually verified it. **Run it if you touch the core.**

Its limit, measured: it catches OS-specific linkage and declarations (an
`extern "kernel32"` in `Debugger.zig` turns it red), but **not** every mention of a
Windows type — `std.os.windows.HANDLE` is an alias of `*anyopaque` and compiles
anywhere.

---

## And on Linux: two more commands, and they run in WSL

The ptrace backend **actually executes**, so compiling is no longer enough.

```bash
zig build linux         # cross-compiles the debugger, its unit tests and its debuggees to zig-out/linux
wsl ./zig-out/linux/test-linux
wsl bash -c 'cd zig-out/linux && ./integration ./bugzap ./testee ./testee-threads ./testee-crasher ./testee-waiter ./testee-release'
```

The last argument, `testee-release`, is the optimized build, and it's recent: until
it existed, **no Linux case ran against optimized code**, so inlining, epilogues
and register locals had nowhere to be tested there. The harness accepts it as
optional so an old invocation still starts instead of reporting that every case
fails — but without it, the inline frames case doesn't run.

Four things that aren't obvious and cost time if discovered alone:

1. **It compiles on Windows and only *runs* in WSL.** WSL's Zig is a different
   version; if it were compiled there, an "only fails on Linux" would have two
   possible causes instead of one. The only Zig involved is the one that already
   compiles the Windows debugger.

2. **WSL's `/tmp` doesn't survive between `wsl` invocations.** If the distro is
   stopped, each `wsl -e ...` starts a new instance and what you copied to `/tmp`
   is gone — a `cp` in one command and the `./binary` in the next fails with
   "No such file or directory" and looks like a build problem. Run from
   `/mnt/c/...` directly, or do the copy and the execution in the **same** command.

3. **The unit tests in `linux.zig` only run in `test-linux`.** `zig build test`
   compiles for Windows, where that file doesn't even get compiled. Rule 0
   below applies just the same: it's listed in [src/tests.zig](src/tests.zig) under
   `builtin.os.tag == .linux`, and if it's forgotten, the Linux binary comes out
   green without having run any of them.

4. **A case that needs optimized code needs `.program = .release`.** With
   `.debug` there is no inlining, no register locals and no epilogues to
   recognize — so a case written against the Debug build can pass without any
   of that working. It's exactly how the inline frames gap on Linux stayed
   undetected for so long: there was no binary to look at it against.

And a real difference from the Windows harness: `tests/integration_linux.zig` pins
**ordered substrings**, not an exact transcript. The original reason — that without
a DWARF reader every name and every local would be a `?` — no longer applies: there
is a reader, and the Linux cases pin concrete values. What still applies is that
addresses are **not** normalized here, so an exact transcript would pin absolute
addresses; and that sharing the file would force every expectation to hold for both
symbol formats at once.

---

## Rule 0: a test that doesn't run is worse than no test

`zig build test` **only collects the `test` blocks of the root file** of the
compilation. Tests in any file reached via `@import` are silently ignored
**and the build reports success**.

This already happened: `addTest` was rooted at `src/main.zig` and the entire
project had zero tests executing while the build came out green.

That's why [src/tests.zig](src/tests.zig) exists, which explicitly references
each module. **Every file with tests must be listed there.** That file also
imports `main.zig`, the DAP/MCP servers and `Debugger.zig` even though they have
no tests: without that, `zig build test` came out green with a compilation error
in the real program.

**And that `_ = @import(...)` type-checks less than it seems.** Zig analyzes
function bodies **lazily**: a new `pub fn` that no surface calls yet **doesn't
compile** even if its file is imported there. Measured in this session:
`Debugger.returnFromFrame` had a type error (`orelse` on something that wasn't
optional), `zig build test` passed green, and `zig build check-linux` — which
compiles `main.zig` for real — caught it as soon as the CLI called it.

Hence a practical consequence: **when adding a function to the core, `zig build
test` is not enough**. Run `check-linux` too, which is also the fastest of the
three.

**When adding the first test of a file, verify with a canary:**

```zig
test "CANARY" { try std.testing.expect(false); }
```

If it doesn't go red, the test isn't running. Delete it once you confirm.

---

## Rule 1: verify every test by mutation

Writing the test and seeing it pass proves nothing. You have to break the
production code on purpose and demand that the test goes **red**.

Procedure that works:

```bash
F=src/path/File.zig; BAK="$TEMP/bak.zig"; cp $F "$BAK"
LN=$(grep -n "the line to break" $F | cut -d: -f1)
awk -v n="$LN" -v r='    broken version;' 'NR==n{print r; next}{print}' "$BAK" > $F
zig build test 2>&1 | grep -cE "^error: '"   # >0 = red, good
cp "$BAK" $F                                  # ALWAYS restore
```

### Three states, not two

When automating this you must distinguish:

| State | How it's detected | What it means |
|---|---|---|
| **RED** | `^error: '` in the output, or `crash` | The test does its job |
| **DOESN'T COMPILE** | `compilation errors` | The mutation is not valid — it is **not** a blind test |
| **BLIND** | neither of the two | The test doesn't check what it claims |

Counting "doesn't compile" as approved produces false "blind test" reports and
time gets wasted chasing them. It happened twice. Typical causes: the mutation
leaves an unused variable, or compares a `u32` with `< 0`.

### Confirm that the mutation was applied

Compare the line before and after. A `grep` of the new text isn't enough:
`return true;` matches other lines of the file and looks applied without being
so.

The cheapest thing is to require that the text to be replaced appears **exactly
once** and abort otherwise. On this machine **there is no `python`**, so the
script goes in PowerShell; a `python -c ...` fails silently with "Python was not
found" and all the mutants "survive" without ever having been applied:

```powershell
function Mut($a,$b){
  $p='src/path/File.zig'
  $s=[IO.File]::ReadAllText($p)
  if(([regex]::Matches($s,[regex]::Escape($a))).Count -ne 1){ "  !! NOT applied"; return }
  [IO.File]::WriteAllText($p,$s.Replace($a,$b))
  zig build test --summary all 2>&1 | Select-String 'tests passed|error' | Select-Object -First 1
  Copy-Item $env:TEMP/bak.zig $p -Force
}
```

Two environment details: the sandbox rejects the command if the text contains
`[i] <=` or `var i: usize` (it parses it as a path `i:`), so those strings have
to be built with `.Replace()`; and the whole batch needs a generous `timeout`
because a mutant can hang.

### Watch out for the timeout

A mutation can **hang** instead of failing (removing a reservation clamp made
the allocator ask for ~17 GB and the suite stalled for two minutes). That's also
a sign the fix was needed — but the timeout leaves the file mutated.
**Restore and re-verify.**

It has happened three times, so in integration it's no longer tolerated: each
case runs under a 120 s watchdog that kills the debugger and reports it as
`could not run: CaseTimedOut`. The mutation that left threads suspended forever
— the debuggee stays in `join`, prints nothing and nobody terminates — went from
hanging the suite to failing cleanly. Unit tests do **not** have that net: there,
the above still applies.

**Order matters, and it cost me two runs to discover it.** The watchdog has to
stay armed *during* `child.wait`. Disarming it right after reading the output
brings the guarantee back to zero: a debuggee spinning while flooding stderr
exhausts the 4 MiB read limit in seconds, so `appendRemaining` gives up with the
child still alive, and `wait` blocks forever with nobody to kill anybody. The
suite hung with no timeout of any kind, which is precisely what the watchdog
existed to prevent.

---

## The three blind-test modes that have appeared

They're worth knowing because you can't see them by reading the test.

### 1. The tautology

```zig
try testing.expect(ty.kind.array.size <= std.math.maxInt(u32));  // size IS u32
```

Always true. It passed just the same with the truncated value it was supposed to
detect. The right thing was to demand that the corrupt record be reported
`.unknown`.

**Warning sign:** an assertion about a type's range, or any comparison the type
system already guarantees.

### 2. The fixture that gets it right by accident

`addressForFunction` prefers the exact match over the suffix match. The fixture
listed `helper` **after** `util.helper`, and since the suffix loop keeps the
last hit, it returned the right thing even with the exact-match preference
disabled.

**General rule:** when a function has two paths that can give the same result,
order the fixture so that **only the correct path gets it right**. Real data (a
PDB) doesn't come with a useful order, so the logic can't depend on one.

A cheap variant of the same mistake: the thread-order fixture had three entries
and deleted the middle one, where `swapRemove` and `orderedRemove` give exactly
the same list. It takes **four** to tell them apart.

### 3. The measurement window that is too short

The case checking that stepping freezes the other threads placed the two counter
reads on normal consecutive lines. It gave `delta = 0` **even with freezing
disabled**: between `ContinueDebugEvent` and the trap one instruction later, the
other thread doesn't even get scheduled. The observable window was microseconds.

It was fixed by inserting between the two reads a line with a 2,000-iteration
loop — a single source line, tens of thousands of single-stepped instructions.
With milliseconds in between, the signal goes from 0 to nine million.

**Warning sign:** a test that measures a race effect where the phenomenon needs
time to manifest. If the mutant gives the same number as the good code, suspect
the scale before the test.

---

## Rule 2: hostile values, not realistic ones

The test program's types were all reasonable — `i32` at most — and that's why a
crash with **any `i64`** sat there undetected. The `if (bits == 64)` branch that
was supposed to handle it was dead code: the `@intCast` panicked before reaching
it.

When adding a case, choose the value **to break the reader**, not to resemble a
real program:

- `minInt`/`maxInt` of every width, including `u128`/`i128`
- odd widths that Zig allows: `u0`, `u3`, `i24`
- impossible lengths (a slice with a `len` of 2⁴⁸)
- zero-byte inputs
- indices and offsets that overflow when added

Four of the first seven bugs were overflow crashes in width arithmetic. None of
them shows up with pretty values.

## Rule 3: input from disk is hostile

A `.pdb` can arrive truncated, stale or corrupt. **A bad record must cost that
record, not the session.** The tests build TPI streams byte by byte to verify
it, and that's how two stack overflows (type cycles), a panic and an attempt to
reserve 17 GB came out.

When something can't be interpreted, the honest answer is `.unknown` or `null`.
Never a plausible made-up value: that's exactly the expensive failure described
above.

---

## Unit tests without a live process

Two constructors exist **only** for this and don't touch the production path:

- `Types.forTesting(gpa, entries)` — a type table from literals, without
  synthesizing CodeView records.
- `Symbols.forTesting(gpa, base, files, rows, functions)` — line and function
  tables put together by hand, sorted the same way as `load`.

With them and a `FakeMemory` (a `[]const u8` behind the function pointer of
`Value.Context.read`), value rendering and symbol lookups are tested without
compiling or launching anything.

[Expr.zig](src/core/Expr.zig) takes the idea one step further: identifier
resolution also goes through a callback, so the evaluator is tested in its
entirety against a 160-position byte array documented in the file itself. When
adding a case, look at that map before inventing an offset — the fixture is set
up so that mistakes hurt: the slice has `len` 3 over an array of 4 (so the
out-of-range element **exists**), and the tagged union holds bytes that are
valid for both variants.

---

## The integration test

`zig build integration` starts the real debugger against the compiled programs
and compares a normalized transcript. The cases are in
[tests/integration.zig](tests/integration.zig).

Three things to respect when touching it:

**Normalize only what varies.** Absolute addresses (ASLR), pid and tid. The
**RVAs** are left intact: they are stable and are exactly what's interesting to
compare.

**The marker that separates the debuggee's output has to be precise.** In CLI
mode the debugged program shares the descriptor, so its writes land at points
that depend on flushing, sometimes glued to the middle of a prompt line. They
are trimmed by marker — but `iteration ` also appears in the *source code* the
debugger prints, and a lax match split that listing in two. Real output has a
digit after it; the source has `{`.

**A single pipe.** The debugger prints everything through `std.debug.print`,
which goes to stderr, and the debuggee inherits the same handle; nothing comes
out of stdout in CLI mode. Piping both and draining them in sequence blocks as
soon as the second fills its buffer.

**If you change `testee/main.zig`, watch the line numbers.** The expectations
pin them. Add at the end of the file, not the beginning. That's why the
multithreaded debuggee lives in [testee/threads.zig](testee/threads.zig)
separately, and not as a few more lines in `main.zig`.

**Watch out for markers inside the source itself.** The filter cuts the
debuggee's output by looking for `[testee]` / `[threads]`. A
`std.debug.print("[threads] ...")` puts that marker into the **source code** the
debugger prints when stopping at that line, and splits the listing in two. It
has happened three times. Two rules that avoid it:

- In `threads.zig` the `print` lives in `main`, not in the function where the
  stop happens.
- In `testee/main.zig` you can't stop at line 104 (its source contains the
  marker), so the expressions case breaks at 101. If you need to stop at a line,
  first check that its text carries no marker.

**Backtraces reach all the way to the system, and that moves expectations.**
Since Phase 6, the criterion for "this is real code" is *being inside a mapped
image*, not *having symbols*. So every `bt` ends with two nameless frames —
`BaseThreadInitThunk` from kernel32 and `RtlUserThreadStart` from ntdll — and
since Phase 8 it also carries the inline frames marked. When adding a case with
`bt`, take the expectation from the real output: writing it from memory means
four lines short.

### The five case types

| Type | What it drives | How it compares |
|---|---|---|
| `Case` | the CLI's REPL | **exact** transcript, normalized |
| `McpCase` | the binary with `--mcp` | substrings **in order**, plus a `forbid` list |
| `DapCase` | the binary with `--dap` | same, with the `Content-Length` framing supplied by the runner |
| `AttachCase` | a process the harness starts **before** the debugger | substrings, plus what the debuggee prints **after** the session |
| `DumpCase` | two sessions: one that crashes and writes a dump, another that opens it | substrings in each one |

The last two have a different shape because the assertion lies outside the
session:

- **`AttachCase`**: the pid is taken from the **first line the debuggee prints**,
  not from the spawn result. That synchronizes the two things and also proves
  the program reached its own code before we attached. And what decides the case
  is `expect_after`: what the debuggee prints when nobody is debugging it
  anymore. Any other property of the attach can be faked by a debugger that
  kills what it attaches to; **only the process terminating on its own proves
  that it didn't**.
- **`DumpCase`**: two sessions on purpose. If they were one, the second half
  could be answering from the live process, and the test would be worthless.
  `{DUMP}` in the script is substituted with the path of the file, which is
  deleted at the end — a full-memory dump of a trivial program is about fifteen
  megabytes.

**If you start a process from the harness, don't leave it alive.** An `errdefer
child.kill(io)` on every failure path: a hung process with a reserved pid
poisons the next run of the suite.

### Cases against the MCP and the DAP, not just against the CLI

`mcp_cases` starts the binary with `--mcp` and feeds it JSON-RPC lines. It
exists because a brute-force session against the machine surfaces found **six
defects that no CLI transcript could catch**: the REPL exits its loop when the
debuggee terminates, so the "session alive, process dead" states are only
reachable via MCP or DAP.

**Substrings in order** are compared, not the exact transcript: the responses
are JSON with addresses and pids inside, and pinning every byte would make the
case fail for reasons that have nothing to do with what it tests. There is also
a `forbid` list of substrings that must **not** appear — that's how "doesn't
answer from a corpse" is pinned: the absence of a register dump *is* the
assertion.

Fourteen cases today cover **fourteen of the nineteen** tools: inspection with
**real values** (not just absence of crash), the four stepping modes,
conditions, ignore counts, logpoints, the four watchpoint slots with the fifth
rejected, the thread list with `select` by real id, the module list, the inline
frames, and the protocol level.

**The five that are missing, named**, because coverage that believes itself
complete without being so is worse than an acknowledged incomplete one:
`debug_attach`, `debug_detach`, `debug_open_dump`, `debug_write_dump` and
`debug_output`. The first four are only tested through the CLI, and the machine
surface is exactly where the brute-force session found eleven defects.

Three things to respect when adding one:

- **The order of the expectations is the order of the output.** Locals come out
  in declaration order, and putting `slice` before `shape` makes the case fail
  because of the order, not the value. It costs a minute and confuses for five.
- **No `"` in the substrings.** The response goes inside JSON, so a quote in the
  text arrives escaped. Cut the fragment before the quote.
- **Not a single expectation line may cross a newline**, for the same reason:
  the `\n` in the text are two characters in the JSON.

#### Chaining: `{AFTER:<literal>}`

A case can use in one request a value that came out of a previous response.
`{AFTER:#1 0x}` is substituted with the token following the **last** occurrence
of `#1 0x` in what has been answered so far — the return address the backtrace
gave. Same with `{AFTER:rip 0x}` or `{AFTER:#2 thread }`.

It exists because without it the cases could only send made-up values, and there
are states reachable only with the ones **the system hands out**: a return
address (a line can't name one, `addressForLine` gives the first address of the
line), a tid, an address that really exists.

Two things worth knowing:

- **The expectations also accept markers**, and that's where the good part is:
  they let you pin a **relationship between two responses** instead of the
  presence of something. `address: 0x{AFTER:#1 0x}` asserts that we landed at
  the address the backtrace called frame #1, not at *some* address. Mutate the
  producer so it gives a value shifted by one byte: if the case doesn't go red,
  it isn't checking the relationship.
- The runner **reads on demand**, only while a marker remains unsatisfied, and
  never one response per request: a notification receives no response and that
  would hang the case. If the literal never shows up, what cuts it off is the
  watchdog — which is why it's armed before the first request.

And you have to **demand red from these cases too**. The ones that pin values
are the ones that go empty without warning: breaking slice detection in
`Value.zig` has to bring down the inspection case. If it doesn't, the case isn't
looking at anything.

`dap_cases` is the same with the `Content-Length` framing supplied by the
runner. Five cases: the complete flow of an editor (initialize → launch →
setBreakpoints → configurationDone → stopped → stackTrace → scopes → variables →
evaluate → continue → exited → terminated), the malformed frames, the conditions
and logpoints VS Code sends, the data breakpoints, and the requests before
launching.

Two particularities:

- **`raw = true`** makes entries that don't start with `{` be written as-is:
  they *are* the framing under test. Those that are JSON get framed by the
  runner with the correct length — counting one by hand is a way of writing a
  test that fails on its own: one byte short truncates the body and the parse
  error looks exactly like the defect you're hunting.
- **The `forbid` list watches the shape, not just the content.** `"body":[]` and
  `"stackFrames":""` are protocol violations a tolerant client lets pass in
  silence, and `"threadId":1,` was the fixed id from before Phase 3.

The markers expanded in the scripts: `{PROGRAM}` with the artifact's path,
`{SOURCE}` with the debuggee's source path (what a DAP client sends in
`setBreakpoints`), `{HUGE}` with two megabytes of padding (above the server's
buffer), `{LONGLINE}` with 5000 characters (above the CLI's), `{DUMP}` with the
minidump path in a `DumpCase`, and `{AFTER:...}` which is the chaining above.

### Brute force: how it was done and what it found

The machine surfaces are driven through their own protocol, with a timeout and
watching three things: a panic on stderr, a **non-zero exit code** and a hang.
The exit code matters more than it seems — the MCP server answers tool failures
with `isError`, so a panic is the only thing that kills it, and it's invisible
if you only look at the protocol's stdout.

What came out, in case it serves as a guide of where to look again:

| Class | Example |
|---|---|
| `@intCast` on a number from outside | `length: -5` in `debug_read_memory` → panic, whole session |
| Untrusted length driving a reservation | `Content-Length: 999999999999` → attempt to reserve 1 TB |
| Framing error treated as fatal | four malformed headers killed the DAP adapter |
| Input longer than the buffer | a >1 KiB line in the CLI: **infinite loop** at 100% CPU |
| Dead state that keeps answering | `bt`/`regs`/`threads`/`watch` after the process terminates |
| The surface promises what it doesn't do | the description of `debug_set_breakpoint` accepted hex addresses; the core didn't |

The **first in the list and the second-to-last** are the ones to look for first
in any new code: an `@intCast` of external data, and a response that keeps being
given when the subject no longer exists.

### Known gaps: pinned, not ignored

A case marked `known_gap` **still demands exact matching**. It's reported as
`GAP` instead of `FAIL` so as not to leave the build red, but if the behavior
improves the case fails and forces updating the expectation deliberately,
instead of silently blessing whatever comes out.

It's the way to document a known defect without it becoming the reference.
**One** remains: `break add` in the release build, and now for a reason that
isn't the debugger's — LLVM did not emit `S_INLINESITE` for that function, so
there is no registered inlined copy to point at. Phase 8 closed the other one
(breakpoints on inlined functions *that do have* a site), and that's why there
is a case next to it that does stop: `break inspectMe`.

If a `known_gap` outlives the phase that was supposed to close it, **change its
text to the real reason**. "Phase 8 missing" and "the compiler didn't emit the
record" send you to different places.

---

## Zig traps that already bit

**`@min` narrows the result type.** `@min(x.len, 8)` is `u4`, not `usize`, so
`n * 8` overflows. Annotate the type explicitly:
`const n: usize = @min(...)`.

**`@intCast` panics, it doesn't truncate.** In any conversion of a value that
comes from external data, use `std.math.cast` and handle the `null`.

**Shifts have a type.** The shift amount of a `u64` is `u6`, which cannot
represent 64. A `bits: u6 = @intCast(len * 8)` with `len = 8` panics, and the
`if (bits == 64)` branch on the next line is never reached.

**argv[0] doesn't play by the other arguments' rules.** Windows doesn't apply
backslash escaping to the program name. The test that uncovered it didn't
compare strings: it did a round-trip against `CommandLineToArgvW`, the real
parser. When a reference parser exists, use it instead of a hand-written
expectation.

**`base + size` overflows.** A hostile size taken from a file — a PE's
`SizeOfImage`, that of a minidump range — makes a normal `+` panic in Debug and
**wrap around** in release, claiming low addresses. `+|` on any sum of two
numbers that come from outside.

**A parameter used only inside an `if` disappears when mutated.** Several
mutations failed to compile with "unused local constant" instead of going red,
and *that doesn't count as approved*. Rephrase: `_ = x;` to keep the use, or
mutate the condition instead of the body.

---

## Traps of the harness itself

**Background processes don't survive the command.** A debuggee started with `&`
from the tool's shell dies when the command ends, which makes an attach test
look like it fails (the process "didn't survive the detach") when what happened
is that the shell killed it. To test attach by hand, start the debuggee in a
**separate**, decoupled invocation.

**A `git checkout --` during a mutation takes the uncommitted work with it.**
It happened: it destroyed two fixes in the same file. **Always** restore from
the copy the script itself makes, with `try/finally`, never from git while there
is uncommitted work.

**Mutation anchors are LF.** The files in the tree use LF; a multi-line anchor
written with CRLF finds nothing and the script reports `NOT APPLIED` — which is
correct, but reads as if the mutation had passed. Always check the match
counter.

**`$args` in PowerShell is an automatic variable.** A parameter named that way
in a function is silently ignored.

---

## Operational note

`zig build` to the default prefix fails with `AccessDenied` when a
`bugzap.exe` is running — typically the MCP server from [.mcp.json](.mcp.json),
which Claude Code starts when opening the project. There's no need to kill it:

```bash
zig build -p /tmp/prefix   # and run from there
```

`zig build integration` doesn't suffer from this: it receives the artifact
paths from the build instead of resolving them in `zig-out/`.
