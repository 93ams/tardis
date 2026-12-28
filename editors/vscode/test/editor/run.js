// node run.js <VS Code's program>: the extension's test inside a VS Code of
// its own (another profile, no other extension), which opens a window.
'use strict';
const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const work = fs.mkdtempSync(path.join(os.tmpdir(), 'tardis-vscode-'));
try {
  const workspace = path.join(work, 'workspace');
  fs.cpSync(path.join(__dirname, 'workspace'), workspace, { recursive: true });
  const env = { ...process.env, TARDIS_NODE: process.execPath };
  // Set when this is started from VS Code's own terminal.
  delete env.ELECTRON_RUN_AS_NODE;
  const { status, error } = spawnSync(process.argv[2], [
    workspace,
    `--extensionDevelopmentPath=${path.resolve(__dirname, '..', '..')}`,
    `--extensionTestsPath=${path.join(__dirname, 'index.js')}`,
    `--user-data-dir=${path.join(work, 'user')}`,
    `--extensions-dir=${path.join(work, 'extensions')}`,
    '--disable-workspace-trust', '--skip-welcome', '--skip-release-notes', '--disable-updates', '--disable-telemetry',
  ], { env, stdio: 'inherit', timeout: 120_000 });
  if (error) console.error(error.message);
  console.log(status === 0 ? 'passed' : `failed (${status})`);
  process.exitCode = status === 0 ? 0 : 1;
} finally {
  fs.rmSync(work, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
}
