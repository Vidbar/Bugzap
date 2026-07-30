// All the work is done by `bugzap --dap`. This extension only exists because
// VS Code does not accept a raw adapter command in launch.json: the debugger
// type has to be registered from an extension. The only thing it contributes is
// saying which process to start.
const vscode = require('vscode');

function activate(context) {
  const factory = {
    createDebugAdapterDescriptor() {
      const exe = vscode.workspace
        .getConfiguration('bugzap')
        .get('path', 'bugzap');
      // No `options.cwd`: the adapter inherits VS Code's own, which is what
      // makes the relative paths in launch.json mean what the user expects.
      return new vscode.DebugAdapterExecutable(exe, ['--dap']);
    },
  };

  context.subscriptions.push(
    vscode.debug.registerDebugAdapterDescriptorFactory('bugzap', factory),
  );
}

function deactivate() {}

module.exports = { activate, deactivate };
