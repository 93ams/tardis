// Runs inside VS Code (`run.js` starts one for it).
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vscode = require('vscode');

async function until(what, f) {
  for (let i = 0; i < 200; i += 1) {
    const x = await f();
    if (x) return x;
    await new Promise((r) => setTimeout(r, 50));
  }
  throw new Error(`waited in vain: ${what}`);
}

exports.run = async function run() {
  const folder = vscode.workspace.workspaceFolders[0].uri.fsPath;
  const uri = vscode.Uri.file(path.join(folder, 'some.zig'));
  const settings = vscode.workspace.getConfiguration('tardis', uri);
  const node = process.env.TARDIS_NODE;
  await settings.update('command', [node, 'report.js', '{name}'], vscode.ConfigurationTarget.Global);

  const editor = await vscode.window.showTextDocument(await vscode.workspace.openTextDocument(uri));
  const extension = await vscode.extensions.getExtension('local.tardis').activate();
  const lenses = async () => (await vscode.commands.executeCommand('vscode.executeCodeLensProvider', uri, 20)).map((l) => `${l.range.start.line} ${l.command.title}`);
  assert.deepEqual(await lenses(), ['2 Run', '6 Run']);

  // The test at the cursor fails: a problem at its line, and two lenses more.
  editor.selection = new vscode.Selection(3, 0, 3, 0);
  await vscode.commands.executeCommand('tardis.run');
  const ran = () => JSON.parse(fs.readFileSync(path.join(folder, '.zig-cache', 'tardis', 'ran.json'), 'utf8'));
  assert.equal(ran().name, 'fails until it is mended');
  assert.equal(ran().replay, null);
  assert.equal(fs.realpathSync(ran().cwd), fs.realpathSync(folder));
  const [problem] = vscode.languages.getDiagnostics(uri);
  assert.equal(problem.range.start.line, 2);
  assert.match(problem.message, /error\.AssertionFailed .*0x0000000000000007/);
  assert.deepEqual((await lenses()).sort(), ['2 Replay the failure', '2 Run', '2 Show it', '6 Run']);

  // Replayed by its token.
  await vscode.commands.executeCommand('tardis.replay');
  assert.equal(ran().replay, 'linux_ext4:0x0000000000000007:1f:1f=1');

  // Its page, in a tab.
  const panel = await vscode.commands.executeCommand('tardis.page');
  assert.match(panel.webview.html, /the page/);
  assert.match(panel.webview.html, /Content-Security-Policy/);
  assert.equal(panel.webview.options.enableScripts, false);
  panel.dispose();

  // Another test passes: the failure is still the first one's.
  await vscode.commands.executeCommand('tardis.run', uri, 'passes', 6);
  assert.equal(extension.last().name, 'fails until it is mended');

  // A run can be stopped, and one runs at a time.
  await settings.update('environment', { TARDIS_SLOW: '1' }, vscode.ConfigurationTarget.Global);
  const slow = vscode.commands.executeCommand('tardis.run', uri, 'fails until it is mended', 2);
  await until('it runs', () => extension.busy());
  assert.equal(await vscode.commands.executeCommand('tardis.run', uri, 'passes', 6), null);
  await vscode.commands.executeCommand('tardis.stop');
  await slow;
  assert.ok(!extension.busy());

  // Stopped, it is no failure, and the last one is still there.
  assert.equal(extension.last().failure.token, 'linux_ext4:0x0000000000000007:1f:1f=1');

  // A click too many, on a file that has to be saved first.
  await settings.update('environment', {}, vscode.ConfigurationTarget.Global);
  await editor.edit((e) => e.insert(new vscode.Position(0, 0), '// one line more\n'));
  const both = await Promise.all([1, 2].map(() => vscode.commands.executeCommand('tardis.run', uri, 'fails until it is mended', 3)));
  assert.equal(both.filter((x) => x === null).length, 1);
  // The problem is where the test is now, and stays when another passes.
  await vscode.commands.executeCommand('tardis.run', uri, 'passes', 7);
  assert.deepEqual(vscode.languages.getDiagnostics(uri).map((d) => d.range.start.line), [3]);

  // A page anywhere else is not opened.
  await settings.update('environment', { TARDIS_PAGE: path.join(folder, 'elsewhere.html') }, vscode.ConfigurationTarget.Global);
  await vscode.commands.executeCommand('tardis.replay');
  assert.equal(extension.last().failure.page, '');
  await settings.update('environment', {}, vscode.ConfigurationTarget.Global);

  // A program that is not there.
  await settings.update('command', ['no-such-program-of-tardis'], vscode.ConfigurationTarget.Global);
  assert.equal(await vscode.commands.executeCommand('tardis.run', uri, 'passes', 6), null);
  assert.ok(!extension.busy());
};
