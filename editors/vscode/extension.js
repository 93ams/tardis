'use strict';
const vscode = require('vscode');
const { spawn } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');
const core = require('./core');

let output;
let problems;
let status;
/** Fired when the lenses should be asked for again. */
let changed;
/** The run under way: `{ child, stopped }`, without a child until it has begun. One at a time. */
let running = null;
/** The last failure, with the test it is of: `{ failure, uri, name, line }`. */
let last = null;
/** The problems shown, by file and then by test. */
const shown = new Map();

function activate(context) {
  output = vscode.window.createOutputChannel('TARDIS');
  problems = vscode.languages.createDiagnosticCollection('tardis');
  status = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left);
  status.command = 'tardis.stop';
  changed = new vscode.EventEmitter();
  const onDidChangeCodeLenses = changed.event;
  const lenses = vscode.languages.registerCodeLensProvider({ language: 'zig', scheme: 'file' }, { onDidChangeCodeLenses, provideCodeLenses });
  const zigFiles = vscode.languages.registerCodeLensProvider({ pattern: '**/*.zig', scheme: 'file' }, {
    onDidChangeCodeLenses,
    // Without a Zig extension the files have no language.
    provideCodeLenses: (document) => (document.languageId === 'zig' ? [] : provideCodeLenses(document)),
  });
  const command = (name, f) => vscode.commands.registerCommand(name, f);
  context.subscriptions.push(
    output, problems, status, changed, lenses, zigFiles,
    command('tardis.run', (uri, name, line) => run(uri, name, line, {})),
    command('tardis.replay', replayLast),
    command('tardis.replayToken', replayToken),
    command('tardis.page', showPage),
    command('tardis.stop', stop),
    { dispose: stop },
  );
  // For the extension's own test.
  return { last: () => last, busy: () => running !== null };
}

function deactivate() {
  stop();
}

function provideCodeLenses(document) {
  const lenses = [];
  for (const t of core.findTests(document.getText())) {
    const range = new vscode.Range(t.line, 0, t.line, 0);
    lenses.push(new vscode.CodeLens(range, { title: 'Run', command: 'tardis.run', arguments: [document.uri, t.name, t.line] }));
    if (isLast({ name: t.name, uri: document.uri })) {
      lenses.push(new vscode.CodeLens(range, { title: 'Replay the failure', command: 'tardis.replay' }));
      if (last.failure.page) lenses.push(new vscode.CodeLens(range, { title: 'Show it', command: 'tardis.page' }));
    }
  }
  return lenses;
}

/** The test of the arguments, or the one at the cursor. */
function which(uri, name, line) {
  if (uri && name) return { uri, name, line };
  const editor = vscode.window.activeTextEditor;
  const test = editor && core.testAt(core.findTests(editor.document.getText()), editor.selection.active.line);
  return test ? { uri: editor.document.uri, name: test.name, line: test.line } : null;
}

function folderOf(uri) {
  const workspace = vscode.workspace.getWorkspaceFolder(uri);
  const top = workspace ? workspace.uri.fsPath : path.dirname(uri.fsPath);
  const set = vscode.workspace.getConfiguration('tardis', uri).get('folder');
  if (set) return path.resolve(top, set);
  let at = path.dirname(uri.fsPath);
  while (true) {
    if (fs.existsSync(path.join(at, 'build.zig'))) return at;
    const up = path.dirname(at);
    if (at === top || up === at) return top;
    at = up;
  }
}

/** Where the test is now: the file may have changed since. */
async function lineOf(test) {
  try {
    const document = await vscode.workspace.openTextDocument(test.uri);
    return core.findTests(document.getText()).find((t) => t.name === test.name)?.line ?? Math.min(test.line, document.lineCount - 1);
  } catch {
    return test.line;
  }
}

/** Shows a test's problem, or none, and leaves those of the file's others. */
function setProblem(test, problem) {
  const key = test.uri.toString();
  const ofFile = shown.get(key) ?? new Map();
  shown.set(key, ofFile);
  if (problem) ofFile.set(test.name, problem);
  else ofFile.delete(test.name);
  problems.set(test.uri, [...ofFile.values()]);
}

function isLast(test) {
  return last !== null && last.name === test.name && last.uri.toString() === test.uri.toString();
}

/** Resolves to the failures the output told of, or null when it did not run. */
async function run(uri, name, line, replay) {
  const test = which(uri, name, line);
  if (!test) {
    vscode.window.showInformationMessage('TARDIS: there is no test at the cursor.');
    return null;
  }
  if (running) {
    vscode.window.showInformationMessage('TARDIS: a test is running. Stop it first.');
    return null;
  }
  // Before anything is waited for, so that a second click finds it.
  const mine = { child: null, stopped: false };
  running = mine;
  try {
    return await runNow(test, replay, mine);
  } finally {
    if (running === mine) running = null;
  }
}

async function runNow(test, replay, mine) {
  // The build sees what is on the disk.
  const open = vscode.workspace.textDocuments.find((d) => d.uri.toString() === test.uri.toString());
  if (open && open.isDirty) await open.save();
  if (mine.stopped) return null;

  const settings = vscode.workspace.getConfiguration('tardis', test.uri);
  const [program, ...words] = core.commandFor(settings.get('command'), test.name);
  if (!program) {
    vscode.window.showErrorMessage('TARDIS: the setting tardis.command is empty.');
    return null;
  }
  const folder = folderOf(test.uri);
  const env = core.environment(process.env, settings.get('environment'), replay, {
    TARDIS_TRACE_DIR: path.join(folder, '.zig-cache', 'tardis'),
  });
  output.clear();
  output.show(true);
  for (const [k, v] of Object.entries(replay)) output.appendLine(`${k}=${v}`);
  output.appendLine(`${[program, ...words].join(' ')}   (in ${folder})\n`);
  setProblem(test, null);

  const { code, text } = await new Promise((resolve) => {
    let all = '';
    let child;
    const done = (exit) => {
      status.hide();
      resolve({ code: exit, text: all });
    };
    try {
      child = spawn(program, words, { cwd: folder, env, windowsHide: true, detached: process.platform !== 'win32' });
    } catch (e) {
      output.appendLine(`${e.message}`);
      return done(null);
    }
    mine.child = child;
    status.text = '$(sync~spin) TARDIS';
    status.tooltip = `${test.name}\nClick to stop`;
    status.show();
    const take = (data) => {
      all += data;
      output.append(data);
    };
    for (const s of [child.stdout, child.stderr]) {
      s.setEncoding('utf8');
      s.on('data', take);
    }
    child.on('error', (e) => {
      output.appendLine(`${program}: ${e.message}`);
      done(null);
    });
    child.on('close', done);
  });

  if (mine.stopped) {
    output.appendLine('\nstopped');
    changed.fire();
    return null;
  }
  const found = core.failures(text);
  // A test can print the reports of failures it expects, and pass.
  if (code === 0 || code === null) {
    if (code === 0) {
      const ran = core.counts(text);
      if (core.wasCached(text)) {
        output.appendLine('\nnot run: it passed before, and nothing it is built from has changed. (The build does not look at the environment. Change anything in the test to run it.)');
      } else if (ran && ran.passed === 0) {
        output.appendLine(ran.skipped > 0
          ? '\nskipped'
          : '\nno test ran: is this file in the build, and does tardis.command run its tests?');
      } else {
        output.appendLine('\npassed');
        if (isLast(test)) last = null;
      }
    }
    changed.fire();
    return code === 0 ? [] : null;
  }
  if (found.length > 0) {
    const failure = found[found.length - 1];
    failure.page = core.pagePath(failure.page, folder, env.TARDIS_TRACE_DIR);
    last = { failure, ...test, line: await lineOf(test) };
    const at = new vscode.Range(last.line, 0, last.line, 1000);
    const how = failure.seed ? ` (persona ${failure.persona}, seed ${failure.seed})` : '';
    const d = new vscode.Diagnostic(at, core.title(failure) + how, vscode.DiagnosticSeverity.Error);
    d.source = 'tardis';
    setProblem(test, d);
    offer(failure);
  } else {
    output.appendLine(`\nfailed (${code}), without a report of TARDIS's`);
  }
  changed.fire();
  return found;
}

/** Not waited for: a run is over when its report is read. */
async function offer(failure) {
  const choices = failure.page ? ['Show it', 'Replay'] : ['Replay'];
  const choice = await vscode.window.showErrorMessage(`TARDIS: ${core.title(failure)}`, ...choices);
  if (choice === 'Replay') await replayLast();
  if (choice === 'Show it') await showPage();
}

async function replayLast() {
  if (!last) {
    vscode.window.showInformationMessage('TARDIS: no failure to replay yet.');
    return null;
  }
  const replay = core.replayEnvironment(last.failure);
  if (!replay) {
    vscode.window.showInformationMessage('TARDIS: the report gives nothing to replay it by.');
    return null;
  }
  return run(last.uri, last.name, last.line, replay);
}

async function replayToken(given) {
  const test = which();
  if (!test) return vscode.window.showInformationMessage('TARDIS: put the cursor in the test the token is of.');
  const token = given ?? (await vscode.window.showInputBox({
    prompt: `Replay in "${test.name}"`,
    placeHolder: 'linux_ext4:0x953a…:…:…',
    validateInput: (s) => (core.isToken(s.trim().replace(/^TARDIS_REPLAY=/, '')) ? null : 'Not a replay token'),
  }));
  if (!token) return null;
  return run(test.uri, test.name, test.line, { TARDIS_REPLAY: token.trim().replace(/^TARDIS_REPLAY=/, '') });
}

async function showPage() {
  if (!last || !last.failure.page) {
    vscode.window.showInformationMessage('TARDIS: the last failure left no page.');
    return null;
  }
  let html;
  try {
    html = await fs.promises.readFile(last.failure.page, 'utf8');
  } catch (e) {
    vscode.window.showErrorMessage(`TARDIS: ${e.message}`);
    return null;
  }
  // The page has no scripts, and gets none.
  const panel = vscode.window.createWebviewPanel('tardis.page', core.title(last.failure), vscode.ViewColumn.Beside, { enableScripts: false, localResourceRoots: [] });
  panel.webview.html = core.sealed(html);
  return panel;
}

/** Stops the run under way, with the programs it started. */
function stop() {
  if (!running) return;
  running.stopped = true;
  const { child } = running;
  // It stops itself before it begins.
  if (!child) return;
  if (process.platform === 'win32') {
    spawn('taskkill', ['/pid', String(child.pid), '/t', '/f'], { windowsHide: true });
  } else {
    // A group of its own (`detached`): the build and the test it runs.
    try {
      process.kill(-child.pid, 'SIGTERM');
    } catch {
      child.kill('SIGTERM');
    }
  }
}

module.exports = { activate, deactivate };
