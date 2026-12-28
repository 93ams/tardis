// What the extension knows of Zig tests and of TARDIS's reports. No editor
// here, so `node --test` can test it.
'use strict';
const path = require('node:path');

/**
 * The tests of a Zig file: `{ name, line }`, lines from 0. `name` is what a
 * test filter finds. Not a parser: a line that begins, after spaces, with
 * `test "..."` or `test name` and is not inside a multiline string.
 */
function findTests(text) {
  const tests = [];
  text.split('\n').forEach((source, line) => {
    const quoted = /^\s*test\s*"((?:[^"\\]|\\.)*)"\s*\{/.exec(source);
    if (quoted) {
      const name = unescape(quoted[1]);
      if (name !== '') tests.push({ name, line });
      return;
    }
    const named = /^\s*test\s+(?:@"((?:[^"\\]|\\.)*)"|([A-Za-z_]\w*))\s*\{/.exec(source);
    if (named) tests.push({ name: named[2] ?? unescape(named[1]), line });
  });
  return tests;
}

/** A Zig string literal's text. `\xNN` is a byte, of UTF-8 as a rule. */
function unescape(s) {
  const bytes = [];
  const add = (text) => bytes.push(Buffer.from(text, 'utf8'));
  for (const [all, hex, point, c, plain] of s.matchAll(/\\(?:x([0-9a-fA-F]{2})|u\{([0-9a-fA-F]+)\}|(.))|([^\\]+)/gsu)) {
    if (hex !== undefined) {
      bytes.push(Buffer.from([parseInt(hex, 16)]));
    } else if (point !== undefined) {
      const n = parseInt(point, 16);
      add(n <= 0x10ffff ? String.fromCodePoint(n) : all);
    } else {
      add(plain ?? { n: '\n', r: '\r', t: '\t' }[c] ?? c);
    }
  }
  return Buffer.concat(bytes).toString('utf8');
}

/** The test at `line`: the last that begins at or before it. */
function testAt(tests, line) {
  let found = null;
  for (const t of tests) if (t.line <= line) found = t;
  return found;
}

/** The program and arguments for one test. No shell sees them. */
function commandFor(command, name) {
  return command.map((word) => word.split('{name}').join(name));
}

/** Without colours, and without the carriage returns of a console. */
function plainText(output) {
  return output.replace(/\x1b\[[0-9;?]*[A-Za-z]/g, '').replace(/\r/g, '');
}

/**
 * The failures in a test's output, in order: `{ error, crashed, persona,
 * seed, iteration, token, page }`. `token` is the shrunk run's when it was
 * shrunk, and empty when the seed and the persona say it all. A run that
 * ended the process has no error: `crashed` says how it ended.
 */
function failures(output) {
  const found = [];
  let last = null;
  for (const line of plainText(output).split('\n')) {
    let m;
    const at = line.indexOf('tardis: ');
    const rest = at < 0 ? '' : line.slice(at + 'tardis: '.length);
    const failed = rest.startsWith('FAILED ');
    const crashed = failed ? null : /^(.{1,200}?) in (?:iteration \d+ |a run that is not a campaign iteration).{0,200}? persona=/.exec(rest);
    if (failed || crashed) {
      const run = / persona=(\w{1,40}) {1,4}seed=(0x[0-9a-fA-F]{1,16})/.exec(rest);
      const number = / iteration (\d{1,20})/.exec(rest);
      last = {
        error: '', crashed: crashed ? crashed[1] : '', persona: run ? run[1] : '', seed: run ? run[2] : '',
        iteration: number ? Number(number[1]) : null, token: '', page: '',
      };
      found.push(last);
    } else if (!last) {
      continue;
    } else if (!last.error && !last.crashed && (m = /^error\.(\S+)/.exec(rest))) {
      last.error = m[1];
    } else if ((m = /TARDIS_REPLAY=(\S+)/.exec(line))) {
      last.token = m[1];
    } else if ((m = /^the (?:shrunk|failing) run as a page: (.+)$/.exec(rest))) {
      last.page = m[1].trim();
    }
  }
  return found;
}

/** What a failure is called. */
function title(failure) {
  return failure.crashed || `error.${failure.error}`;
}

/**
 * How many tests ran and were skipped, by the build's summary or the test
 * runner's; null when the output says nothing of it.
 */
function counts(output) {
  const text = plainText(output);
  let known = false;
  const sum = { passed: 0, skipped: 0 };
  for (const line of text.split('\n')) {
    let m;
    if (/^\W*run (?:exe |test)/.test(line)) {
      known = true;
      if ((m = /\b(\d+) pass\b/.exec(line))) sum.passed += Number(m[1]);
      if ((m = /\b(\d+) skip\b/.exec(line))) sum.skipped += Number(m[1]);
    } else if ((m = /^(\d+) passed; (\d+) skipped; \d+ failed\.$/.exec(line))) {
      known = true;
      sum.passed += Number(m[1]);
      sum.skipped += Number(m[2]);
    } else if ((m = /^All (\d+) tests passed\.$/.exec(line))) {
      known = true;
      sum.passed += Number(m[1]);
    }
  }
  return known ? sum : null;
}

/** The variables that run a failure again, or null when it told none. */
function replayEnvironment(failure) {
  if (failure.token) return { TARDIS_REPLAY: failure.token };
  if (!failure.seed) return null;
  return { TARDIS_SEED: failure.seed, TARDIS_PERSONA: failure.persona };
}

/**
 * Whether the build gave the test's last result instead of running it:
 * it does for a test that passed, when nothing it was built from has
 * changed, and does not see that the environment has (`--summary all`).
 */
function wasCached(output) {
  const runs = plainText(output).split('\n').filter((line) => /^\W*run (?:exe |test)/.test(line));
  return runs.length > 0 && runs.every((line) => /\bcached\b/.test(line));
}

/** Whether `s` looks like a replay token: `persona:seed:keys:forced`. */
function isToken(s) {
  return /^\w+:0x[0-9a-fA-F]+(:[^\s:]*){1,2}$/.test(s);
}

/**
 * The environment of a run: the user's own, without a replay of another
 * run, then the settings', then what this run needs. `usual` is for what
 * none of them says.
 */
function environment(own, settings, needed, usual = {}) {
  const env = { ...own };
  for (const name of Object.keys(env)) {
    // Windows does not tell cases apart.
    if (['TARDIS_REPLAY', 'TARDIS_SEED', 'TARDIS_PERSONA'].includes(name.toUpperCase())) delete env[name];
  }
  return { ...usual, ...env, ...settings, ...needed };
}

/**
 * The file a report names as its page, if it is one: a page in the folder
 * they are written to. What a test prints can name any file.
 */
function pagePath(page, folder, traces) {
  if (!page || !page.endsWith('.html')) return '';
  const file = path.resolve(folder, page);
  const inside = path.relative(path.resolve(folder, traces), file);
  return inside && !inside.startsWith('..') && !path.isAbsolute(inside) ? file : '';
}

/** The page with a rule that it may load nothing, whatever is in it. */
function sealed(html) {
  const rule = '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; style-src \'unsafe-inline\'">';
  const at = html.indexOf('<head>');
  return at < 0 ? rule + html : html.slice(0, at + 6) + rule + html.slice(at + 6);
}

module.exports = { findTests, testAt, commandFor, failures, title, counts, replayEnvironment, isToken, wasCached, environment, pagePath, sealed };
