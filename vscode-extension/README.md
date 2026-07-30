# VS Code extension for Bugzap

VS Code does not let you point at an arbitrary DAP adapter from `launch.json` —
unlike nvim-dap, Zed or Helix, which do. An extension is needed to register the
debugger type. This is that extension and it does nothing else:
`extension.js` just returns the `bugzap --dap` command.

## Install

It needs no `npm install` (it has no dependencies) and no build step. Just
copy it where VS Code looks for extensions (from the repo checkout path):

```powershell
Copy-Item -Recurse -Force `
  <repo>\vscode-extension `
  "$env:USERPROFILE\.vscode\extensions\bugzap-0.1.0"
```

And reload the window (`Ctrl+Shift+P` → *Developer: Reload Window*).

To distribute it as a `.vsix`:

```powershell
npm install -g @vscode/vsce
vsce package        # inside this folder
code --install-extension bugzap-0.1.0.vsix
```

## Use

`bugzap.exe` has to be on the `PATH`, or otherwise set its path in
*Settings* → `bugzap.path`. Then, `F5` with a `launch.json` like this:

```json
{
  "type": "bugzap",
  "request": "launch",
  "name": "Debug",
  "program": "${workspaceFolder}/zig-out/bin/my-program.exe",
  "args": []
}
```

`request: "attach"` with `processId` works too.
