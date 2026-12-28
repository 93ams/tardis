// Stands for `zig build test`: prints a report as TARDIS does.
'use strict';
const fs = require('node:fs');
const path = require('node:path');
const name = process.argv[2];
if (name === 'passes') process.exit(0);
const dir = process.env.TARDIS_TRACE_DIR;
fs.mkdirSync(dir, { recursive: true });
fs.writeFileSync(path.join(dir, 'ran.json'), JSON.stringify({ name, cwd: process.cwd(), replay: process.env.TARDIS_REPLAY ?? null }));
const page = process.env.TARDIS_PAGE ?? path.join(dir, 'a page.html');
fs.writeFileSync(page, '<!DOCTYPE html><title>t</title><p>the page</p>');
console.error(`tardis: FAILED  iteration 3/200  persona=linux_ext4  seed=0x0000000000000007
tardis: error.AssertionFailed
tardis: the shrunk run as a page: ${page}
tardis: replay the shrunk run with:  TARDIS_REPLAY=linux_ext4:0x0000000000000007:1f:1f=1 zig build test`);
if (process.env.TARDIS_SLOW) setInterval(() => {}, 1000);
else process.exit(1);
