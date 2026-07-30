# Bugzap for VS Code

Debug Zig programs with [Bugzap](https://github.com/Vidbar/Bugzap): breakpoints,
watchpoints, stepping, backtraces with inline frames, and values rendered with
Zig semantics — even in optimized builds.

**Setup**: put `bugzap` on your PATH (from the
[releases](https://github.com/Vidbar/Bugzap/releases), or `zig build`), or set
**Settings → `bugzap.path`**.

**Debug**: press F5.

```json
{
  "type": "bugzap",
  "request": "launch",
  "name": "Debug",
  "program": "${workspaceFolder}/zig-out/bin/my-program.exe"
}
```

`request: "attach"` with a `processId` also works.
