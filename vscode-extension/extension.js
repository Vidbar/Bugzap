// All the work is done by `bugzap --dap`. This extension only exists because
// VS Code does not accept a raw adapter command in launch.json: the debugger
// type has to be registered from an extension. The only thing it contributes is
// saying which process to start.
const vscode = require('vscode');
const path = require('path');
const fs = require('fs');

// Where the debugger lives, in order of who knows best:
//  1. an explicit `bugzap.path` setting — the user said so;
//  2. the binary bundled inside this extension — the Marketplace VSIX is
//     platform-specific and carries it, so a plain Install works;
//  3. `bugzap` on the PATH — a from-source build, or the repo checkout.
function debuggerPath(context) {
  const configured = vscode.workspace.getConfiguration('bugzap').get('path', '');
  if (configured) return configured;

  const name = process.platform === 'win32' ? 'bugzap.exe' : 'bugzap';
  const bundled = path.join(context.extensionPath, 'bin', name);
  if (fs.existsSync(bundled)) return bundled;

  return 'bugzap';
}

function activate(context) {
  const factory = {
    createDebugAdapterDescriptor() {
      // No `options.cwd`: the adapter inherits VS Code's own, which is what
      // makes the relative paths in launch.json mean what the user expects.
      return new vscode.DebugAdapterExecutable(debuggerPath(context), ['--dap']);
    },
  };

  context.subscriptions.push(
    vscode.debug.registerDebugAdapterDescriptorFactory('bugzap', factory),
  );
}

function deactivate() {}

module.exports = { activate, deactivate };
