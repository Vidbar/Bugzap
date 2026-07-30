# Bugzap for VS Code

Debug Zig programs with [Bugzap](https://github.com/Vidbar/Bugzap), a native
debugger for Zig binaries — breakpoints by file:line or function name,
watchpoints, stepping, backtraces with inline frames, and values rendered with
Zig semantics (slices as content, tagged unions as their active variant, an
`ArrayList` as a list).

The extension registers the `bugzap` debug type and hands VS Code the
`bugzap --dap` command; the debugger itself does everything else.

## Requirements

The `bugzap` executable, on your PATH or pointed at via **Settings →
`bugzap.path`**. Grab it from the project's
[releases](https://github.com/Vidbar/Bugzap/releases), or build it from source
with `zig build`.

Windows x64 is the complete platform; Linux x64 works with some named gaps —
the project README lists them.

## Use

Press F5 with a `launch.json` like this:

```json
{
  "type": "bugzap",
  "request": "launch",
  "name": "Debug",
  "program": "${workspaceFolder}/zig-out/bin/my-program.exe",
  "args": []
}
```

`request: "attach"` with a `processId` works too, and detaching leaves the
program running.

> Editors that let you configure a raw DAP adapter (Neovim's nvim-dap, Zed,
> Helix) don't need this extension at all: point them at `bugzap --dap`.
