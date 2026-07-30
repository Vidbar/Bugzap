# Bugzap for VS Code

Debug Zig programs with [Bugzap](https://github.com/Vidbar/Bugzap): breakpoints,
watchpoints, stepping, backtraces with inline frames, and values rendered with
Zig semantics — even in optimized builds.

The debugger comes bundled — install and press F5. (To use your own build
instead, set **Settings → `bugzap.path`** or put `bugzap` on the PATH.)

```json
{
  "type": "bugzap",
  "request": "launch",
  "name": "Debug",
  "program": "${workspaceFolder}/zig-out/bin/my-program.exe"
}
```

`request: "attach"` with a `processId` also works.
