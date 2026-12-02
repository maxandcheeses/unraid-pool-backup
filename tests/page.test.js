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
vm.runInNewContext(consts + grab('schedText') + grab('runsText') + ';this.schedText = schedText; this.runsText = runsText;', ctx);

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
console.log('page JS: syntax ok, ' + n + ' helper checks passed');
