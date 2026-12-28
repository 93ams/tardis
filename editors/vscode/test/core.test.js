'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const core = require('../core');

test('tests are found by name and line, and nothing else is', () => {
  const text = [
    'const std = @import("std");',
    'test "a \\"quoted\\" name \\u{e9} {x}" {',
    '}',
    '    test "indented" {',
    'test ident {',
    'test @"odd name" {',
    'test {',
    'test "" {',
    '    \\\\test "in a string" {',
    '// test "in a comment" {',
    'fn testing() void {}',
    'test "crlf" {\r',
  ].join('\n');
  assert.deepEqual(core.findTests(text), [
    { name: 'a "quoted" name é {x}', line: 1 },
    { name: 'indented', line: 3 },
    { name: 'ident', line: 4 },
    { name: 'odd name', line: 5 },
    { name: 'crlf', line: 11 },
  ]);
});

test('the test at a line is the last that begins at or before it', () => {
  const tests = [{ name: 'a', line: 3 }, { name: 'b', line: 9 }];
  assert.equal(core.testAt(tests, 2), null);
  assert.equal(core.testAt(tests, 3).name, 'a');
  assert.equal(core.testAt(tests, 8).name, 'a');
  assert.equal(core.testAt(tests, 99).name, 'b');
});

test('a name is one argument, whatever is in it', () => {
  assert.deepEqual(core.commandFor(['zig', '-Df={name}', '{name}'], 'a "b" & $& {name}'), ['zig', '-Df=a "b" & $& {name}', 'a "b" & $& {name}']);
});

const report = `
tardis: FAILED  iteration 3/200  persona=linux_ext4  seed=0x953a6cfbe1642f7f
tardis: error.AssertionFailed
tardis: last 16 events (virtual time, task, event):
  0.000000000s  t0   write 1 2 3  x
tardis: the failing run as a page: traces\\a b.html
tardis: replay with:  TARDIS_SEED=0x953a6cfbe1642f7f TARDIS_PERSONA=linux_ext4 zig build test

tardis: shrunk 28 -> 2 decisions and lowered 1 values in 101 runs
tardis: the shrunk run as a page: traces\\a b.html
tardis: replay the shrunk run with:  TARDIS_REPLAY=linux_ext4:0x953a6cfbe1642f7f:34d0.3aea:34d0=1 zig build test

tardis: FAILED  replay token  persona=windows_ntfs  seed=0x0000000000000001
tardis: error.Other
`;

test('a report gives the failure, the shrunk token and the page', () => {
  const colour = report.replace('tardis: FAILED', '\x1b[31mtardis: FAILED').replace(/\n/g, '\r\n');
  for (const text of [report, colour]) {
    const [a, b, ...more] = core.failures(text);
    assert.equal(more.length, 0);
    assert.deepEqual(a, {
      error: 'AssertionFailed', crashed: '', persona: 'linux_ext4', seed: '0x953a6cfbe1642f7f', iteration: 3,
      token: 'linux_ext4:0x953a6cfbe1642f7f:34d0.3aea:34d0=1', page: 'traces\\a b.html',
    });
    assert.deepEqual(core.replayEnvironment(a), { TARDIS_REPLAY: a.token });
    assert.equal(b.error, 'Other');
    assert.equal(b.iteration, null);
    assert.deepEqual(core.replayEnvironment(b), { TARDIS_SEED: '0x0000000000000001', TARDIS_PERSONA: 'windows_ntfs' });
  }
  assert.deepEqual(core.failures('TARDIS_REPLAY=x\ntardis: error.X\n'), []);
});

test('a result that was kept is told from a run', () => {
  // Lines of a `zig build test --summary all` of Zig 0.17.
  const kept = '|  +- run test \x1b[32mcached\x1b[0m\n|  |  +- compile test debug native cached 1s MaxRSS:51M\n+- compile exe demo debug native success 25s MaxRSS:822M\n+- run exe demo cached\n';
  const ran = '+- run test success 280ms MaxRSS:4M\n|  +- compile test debug native cached 8s MaxRSS:311M\n';
  assert.ok(core.wasCached(kept));
  assert.ok(!core.wasCached(ran));
  assert.ok(!core.wasCached(kept + ran));
  assert.ok(!core.wasCached(''));
});

test('tokens', () => {
  assert.ok(core.isToken('linux_ext4:0x953a6cfbe1642f7f:34d0.3aea:34d0=1'));
  assert.ok(core.isToken('linux_ext4:0x1:*:'));
  for (const s of ['', 'linux_ext4', 'a b:0x1:', 'x:1:2:3']) assert.ok(!core.isToken(s), s);
});

test('an environment has no other run in it', () => {
  const env = core.environment({ Path: 'p', tardis_replay: 'old', TARDIS_SEED: '1' }, { A: '1' }, { TARDIS_REPLAY: 'new' });
  assert.deepEqual(env, { Path: 'p', A: '1', TARDIS_REPLAY: 'new' });
});

test('a byte of a name is a byte', () => {
  assert.equal(core.findTests('test "caf\\xc3\\xa9 \\\\ \\t😀" {')[0].name, 'café \\ \t😀');
});

test('a run that ended the process is a failure with a replay', () => {
  const crash = '\ntardis: crashed (exception 0xc0000005) in iteration 12  persona=linux_xfs  seed=0x0000000000000009\ntardis: replay with:  TARDIS_SEED=0x0000000000000009 TARDIS_PERSONA=linux_xfs zig build test\n';
  const [a, ...none] = core.failures(crash);
  assert.equal(none.length, 0);
  assert.equal(core.title(a), 'crashed (exception 0xc0000005)');
  assert.equal(a.iteration, 12);
  assert.deepEqual(core.replayEnvironment(a), { TARDIS_SEED: '0x0000000000000009', TARDIS_PERSONA: 'linux_xfs' });
  // While a failure was shrunk: the token is the crash's.
  const later = 'tardis: panicked in a run that is not a campaign iteration (shrinking, a replay, the kept corpus, setup)  persona=linux_ext4  seed=0x0000000000000007\ntardis: it ran with decisions the seed alone does not give; replay with:  TARDIS_REPLAY=linux_ext4:0x7:1:1=2 zig build test\n';
  const [b, c] = core.failures(report.split('tardis: shrunk')[0] + later);
  assert.equal(b.token, '');
  assert.equal(core.title(c), 'panicked');
  assert.equal(c.token, 'linux_ext4:0x7:1:1=2');
  // Said of a worker, whose run goes on elsewhere.
  assert.deepEqual(core.failures('tardis: a worker process was ended by signal 9 in iteration 3, which now runs in this one  persona=x  seed=0x1\n'), []);
});

test('a replay whose decisions had moved has its new token', () => {
  const [a] = core.failures('tardis: FAILED  replay token, with 1 of its 2 decisions moved by 3 draws (the code draws differently than when the token was made)\ntardis: error.AssertionFailed\ntardis: the token for this code:  TARDIS_REPLAY=linux_ext4:0x7:1:1=2 zig build test\n');
  assert.deepEqual(core.replayEnvironment(a), { TARDIS_REPLAY: 'linux_ext4:0x7:1:1=2' });
  assert.equal(core.replayEnvironment({ ...a, token: '' }), null);
});

test('a long line is no trouble', () => {
  const before = Date.now();
  for (const c of [' ', 'a', ' in ', ' persona=', ' in iteration 1 ', ' iteration 1']) {
    core.failures(`tardis: FAILED ${c.repeat(100000)}\ntardis: x${c.repeat(100000)}`);
    core.counts(c.repeat(100000));
  }
  assert.ok(Date.now() - before < 2000);
});

test('whether any test ran', () => {
  // Zig 0.17's own words.
  assert.deepEqual(core.counts('test success\n+- run test 1 pass, 2 skip (3 total) 103ms MaxRSS:4M\n'), { passed: 1, skipped: 2 });
  assert.deepEqual(core.counts('+- run test 0 pass, 1 skip (1 total) 101ms\n'), { passed: 0, skipped: 1 });
  assert.deepEqual(core.counts('Build Summary: 3/3 steps succeeded\n+- run test success 103ms MaxRSS:4M\n'), { passed: 0, skipped: 0 });
  assert.deepEqual(core.counts('1 passed; 1 skipped; 0 failed.\n'), { passed: 1, skipped: 1 });
  assert.deepEqual(core.counts('All 2 tests passed.\n'), { passed: 2, skipped: 0 });
  assert.equal(core.counts('a program of my own\n'), null);
});

test('only a page where the pages are is one', () => {
  const folder = path.resolve('project');
  const traces = path.join(folder, 'traces');
  assert.equal(core.pagePath(path.join('traces', 'a.html'), folder, traces), path.join(traces, 'a.html'));
  assert.equal(core.pagePath(path.join('traces', 'a.html'), folder, 'traces'), path.join(traces, 'a.html'));
  for (const bad of ['', 'a.html', path.join('traces', 'win.ini'), path.join('traces', '..', 'a.html'), path.resolve('a.html')]) assert.equal(core.pagePath(bad, folder, traces), '', bad);
  assert.match(core.sealed('<!DOCTYPE html>\n<html><head><title>'), /<head><meta http-equiv="Content-Security-Policy" content="default-src 'none'[^>]*><title>/);
  assert.match(core.sealed('x'), /^<meta .*>x$/);
});

test('where the pages go can be said', () => {
  assert.equal(core.environment({}, {}, {}, { TARDIS_TRACE_DIR: 'usual' }).TARDIS_TRACE_DIR, 'usual');
  assert.equal(core.environment({}, { TARDIS_TRACE_DIR: 'own' }, {}, { TARDIS_TRACE_DIR: 'usual' }).TARDIS_TRACE_DIR, 'own');
});
