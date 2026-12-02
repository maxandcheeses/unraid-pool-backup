// The settings page's JavaScript: syntax check, plus the pure helpers that turn schedules into card text.
// Run: node tests/page.test.js
const fs = require('fs'), path = require('path'), vm = require('vm'), assert = require('assert');
const page = fs.readFileSync(path.join(__dirname, '../source/pool-backup/usr/local/emhttp/plugins/pool-backup/PoolBackup.page'), 'utf8');
const m = page.match(/^<script>\n([\s\S]*?)^<\/script>/m);
assert(m, 'no <script> block in PoolBackup.page');
const js = m[1].replace(/<\?=[\s\S]*?\?>/g, '""');   // PHP echoes, e.g. the CSRF token
new vm.Script(js, {filename: 'PoolBackup.page'});    // throws on a syntax error

// Pull single helpers out by name, so they can be tested without a browser or jQuery.
function grab(name) {
  const i = js.indexOf('  function ' + name + '(');
  assert(i >= 0, 'function ' + name + ' not found');
  return js.slice(i, js.indexOf('\n  }\n', i) + 4);
}
const consts = (js.match(/^ {2}var DAYS = .*$/m) || [''])[0];
const ctx = {};
const esc = 'function esc(s) { return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/"/g, "&quot;"); }\n';   // the page's uses jQuery
vm.runInNewContext(consts + esc + grab('schedText') + grab('runsText') + grab('destName') + grab('destOptions') + grab('human') + grab('keepLeft') +
  ';this.schedText = schedText; this.runsText = runsText; this.destName = destName; this.destOptions = destOptions; this.keepLeft = keepLeft;', ctx);

let n = 0;
const eq = (fn, input, want) => { assert.strictEqual(ctx[fn](input), want, fn + '(' + JSON.stringify(input) + ')'); n++; };
eq('runsText', 'disabled', 'off');
eq('runsText', '', 'off');
eq('runsText', '0 3 * * *', 'daily 03:00');
eq('runsText', '0 3 * * *;0 15 * * *', 'daily 03:00, 15:00');
eq('runsText', '0 3 * * *;0 15 * * 0', 'daily 03:00; Sundays 15:00');
eq('runsText', '0 15 * * 0;0 3 * * *', 'daily 03:00; Sundays 15:00');
eq('runsText', '*/30 * * * *', '*/30 * * * *');
eq('schedText', '0 9 1 * *', 'monthly, day 1 09:00');
assert.strictEqual(ctx.destName('disk3', 'backups/tv'), 'disk3'); n++;
assert.strictEqual(ctx.destName('user', 'backups/tv'), 'the backups user share'); n++;
// Back up to list: user share, then disks, then pools; a saved destination that isn't mounted is kept.
const groups = h => [...h.matchAll(/<optgroup label="([^"]+)">(.*?)<\/optgroup>/g)].map(m => m[1] + ': ' + [...m[2].matchAll(/value="([^"]*)"/g)].map(v => v[1]).join(' '));
assert.deepStrictEqual(groups(ctx.destOptions(['disk1', 'disk2', 'fast', 'cache'], ['cache', 'fast', 'offline'], 'disk1')),
  ['User share: user', 'Array disks: disk1 disk2', 'Pools: fast cache']); n++;
assert.deepStrictEqual(groups(ctx.destOptions(['disk1'], [], 'disk9')),
  ['User share: user', 'Array disks: disk1', 'Not mounted: disk9']); n++;
assert.deepStrictEqual(groups(ctx.destOptions([], ['cache'], 'user')), ['User share: user']); n++;
// What is left in the deleted-files folder: '' hides the folder, auto-delete and reminder rows under "delete immediately".
eq('keepLeft', null, '');
eq('keepLeft', {deleted: {runs: 0, bytes: 0, untracked: {count: 0}}}, '');
eq('keepLeft', {deleted: {runs: 3, bytes: 1536, untracked: {count: 0}}}, '3 runs (1.5 KB)');
eq('keepLeft', {deleted: {runs: 1, bytes: 0, untracked: {count: 2}}}, '1 run (0 B) and 2 other items');
eq('keepLeft', {deleted: {runs: 0, bytes: 0, untracked: {count: 1}}}, '1 other item');
console.log('page JS: syntax ok, ' + n + ' helper checks passed');
