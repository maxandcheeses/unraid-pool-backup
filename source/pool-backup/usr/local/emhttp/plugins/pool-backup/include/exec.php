<?php
/* pool-backup webGUI backend.
 *   GET  action=status               global settings, every job (settings, last result, running, deleted files), pools,
 *                                    destinations, user shares that use only the array, whether the mover runs, log
 *   GET  action=shares&pool=<pool>   top-level folders on a pool (the shares a job can back up)
 *   GET  action=sources&JOB=<job>    what a job can restore from: the backup and each deleted-files run
 *   GET  action=tree&JOB=&SRC=       everything in a restore source, as a nested tree (capped at TREE_MAX items)
 *   GET  action=deleted-tree&JOB=    the whole deleted-files folder as a tree: one node per run, then untracked items
 *   GET  action=output&JOB=          the whole output of the job's last run started from the page (status has only its end)
 *   POST action=save-global          NOTIFY, REMIND_LEVEL, MOVER_WAIT_ON, MOVER_WAIT_HOURS
 *   POST action=save-job             create or update a job (NEW=1 to create), then re-apply the schedule
 *   POST action=delete-job           remove a job's settings (the backup and deleted files stay on disk);
 *                                    refused while other jobs are linked to it
 *   POST action=start                start a job in the background: MODE=run|force|dry-run
 *   POST action=empty                delete all of a job's deleted-file runs
 *   POST action=discard              permanently delete PATHS (JSON list of RUN, RUN/path or an untracked item's name) from
 *                                    the deleted-files folder
 *   POST action=remind               send a job's reminder now (only if its deleted-files folder has content)
 *   POST action=restore              restore PATHS (JSON list; empty = everything) from SRC to the pool, OVERWRITE=yes|no;
 *                                    TO_DISK + TO_PATH = restore into /mnt/<TO_DISK>/<TO_PATH> instead
 *   POST action=restore-plan         the same fields: estimate it (files to copy, bytes, files skipped), changing nothing
 *   POST action=enable-job           enable or disable a job: ENABLED=yes|no (changes nothing else); a disabled job
 *                                    isn't started by its schedule, linked jobs or action=start (except a dry run)
 *   POST action=order-jobs           the order jobs are shown in: ORDER = job names separated by spaces (stored as JOB_ORDER)
 *   POST action=clear-log            empty the plugin's log file (syslog is not touched)
 * POSTs need csrf_token (checked by Unraid's local_prepend.php before this file runs). */
header('Content-Type: application/json');

const CFG_DIR   = '/boot/config/plugins/pool-backup';
const JOB_DIR   = CFG_DIR . '/jobs';
const STATE_DIR = CFG_DIR . '/state';
const GLOBAL_CONF = CFG_DIR . '/pool-backup.cfg';
const POOLS_DIR = '/boot/config/pools';
const SHARES_DIR = '/boot/config/shares';   // Unraid's user share settings, one <share>.cfg each
const SCRIPT    = '/usr/local/emhttp/plugins/pool-backup/scripts/pool-backup';
const RUN_DIR   = '/var/run/pool-backup';
const LOG       = '/var/log/pool-backup.log';
const OUTPUT_TAIL = 80;               // lines of a run's output in status (polled while jobs run)
const OUTPUT_MAX  = 32 * 1024 * 1024; // bytes of output action=output returns (the rest stays in the file)
const MOVER_PIDFILE = '/var/run/mover.pid';
const RUN_GLOB  = '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9]';
const RESERVED  = ['user', 'user0', 'disks', 'remotes', 'addons', 'rootshare'];
const USER_DEST = 'user';   // DEST_DISK for a user share: /mnt/user/<share>/..., <share> = the backup folder's first folder

// JOB_ORDER: job names, space-separated. MOVER_WAIT_ON: yes = runs wait while the mover runs, for at most
// MOVER_WAIT_HOURS (0 = don't wait: the run doesn't start); no = runs ignore the mover. Same as the script.
const GLOBAL_DEFAULTS = ['NOTIFY' => 'errors', 'REMIND_LEVEL' => 'alert', 'JOB_ORDER' => '',
                         'MOVER_WAIT_ON' => 'yes', 'MOVER_WAIT_HOURS' => '6'];
const JOB_DEFAULTS = [
    'ENABLED' => 'yes', 'SRC_POOL' => '', 'SRC_SHARE' => '', 'DEST_DISK' => '', 'DEST_PATH' => '', 'DELETED_PATH' => '',
    'KEEP_DELETED' => 'yes',   // yes = deleted and overwritten files go to a dated run folder; no = deleted at once
    'SCHEDULE' => 'disabled', 'RETENTION_DAYS' => '0', 'REMIND_SCHEDULE' => 'disabled', 'MAX_CHANGES' => '200',
    'LINK_MODE' => 'none', 'LINK_JOB' => '',
    'JOB_NOTIFY' => 'default',   // default = the global NOTIFY setting; none | errors | all override it for this job   // also run with (parallel) or after (sequence) another job
    // Left out: patterns separated by ";" (rsync wildcards, or "re:" + an extended regex), hidden files (yes|no).
    'EXCLUDE' => '', 'EXCLUDE_HIDDEN' => 'no',
    'KEEP_IN_SHARE' => 'no',   // yes = a file gone from the pool but still in the user share isn't treated as deleted
];
const LINK_MODES = ['none', 'after', 'after-ok', 'with'];
const STATE_DEFAULTS = ['LAST_RUN' => '', 'LAST_RESULT' => '', 'LAST_SUMMARY' => '', 'LAST_OK' => ''];

const NAME_PART = '[A-Za-z0-9][A-Za-z0-9._ ()+,@-]*';   // same as the script's NAME_PART
// Patterns that check a whole value end in $/D: without D, $ also matches before a final newline, which bash's =~ doesn't.
const RE_JOB  = '/^[a-z0-9][a-z0-9_-]{0,39}$/D';
const RE_DEV  = '/^[A-Za-z0-9_-]+$/D';
const RE_CRON = '/^(disabled|[0-9*\/,-]+(\s+[0-9*\/,-]+){4})$/D';
const RE_EXCLUDE = '/^[^\n\r\t]*$/D';   // exclude patterns: the format only, same as valid_excludes
const RE_HOURS = '/^([0-9]|[1-9][0-9]|1[0-5][0-9]|16[0-8])$/D';   // mover wait, 0-168 hours, same as valid_mover_hours
const RE_RUNS = '/^(disabled|[0-9*\/,-]+(\s+[0-9*\/,-]+){4}(\s*;\s*[0-9*\/,-]+(\s+[0-9*\/,-]+){4})*)$/D';   // run times, same as valid_runs
const MAX_RUNS = 24;

function fail($msg, $code = 400) { http_response_code($code); echo json_encode(['error' => $msg]); exit; }

/* Same format the script reads: KEY="value" per line, parsed (never sourced/eval'd). */
function read_conf($file, $defaults) {
    $c = $defaults;
    foreach (@file($file, FILE_IGNORE_NEW_LINES) ?: [] as $line) {
        if (!preg_match('/^\s*([A-Z_]+)=(.*)$/', $line, $m) || !array_key_exists($m[1], $defaults)) continue;
        $v = $m[2];
        if (preg_match('/^"(.*)"$/', $v, $q) || preg_match("/^'(.*)'$/", $v, $q)) $v = $q[1];
        $c[$m[1]] = $v;
    }
    return $c;
}

function write_conf($file, $c, $defaults) {
    @mkdir(dirname($file), 0755, true);
    $out = '';
    foreach ($defaults as $k => $_) {
        if (preg_match('/["\n\r]/', $c[$k])) fail("Invalid character in $k");
        $out .= $k . '="' . $c[$k] . "\"\n";
    }
    $tmp = $file . '.tmp';
    if (file_put_contents($tmp, $out) === false || !rename($tmp, $file)) fail('could not write ' . $file, 500);
}

function script($args) {
    exec(escapeshellarg(SCRIPT) . ' ' . implode(' ', array_map('escapeshellarg', $args)) . ' 2>&1', $out, $rc);
    return ['ok' => $rc === 0, 'output' => implode("\n", $out)];
}

function is_mounted($name) {
    static $mounts = null;
    if ($mounts === null) {
        $mounts = [];
        foreach (@file('/proc/mounts', FILE_IGNORE_NEW_LINES) ?: [] as $l) $mounts[explode(' ', $l)[1] ?? ''] = true;
    }
    return isset($mounts["/mnt/$name"]);
}

/* A disk or pool name, or USER_DEST. Same as the script's valid_dest. */
function valid_dest($d) { return $d === USER_DEST || (preg_match(RE_DEV, $d) && !in_array($d, RESERVED, true)); }

/* User shares that use only the array (Primary storage: Array, no secondary): the ones a backup may go to.
 * Their settings use camelCase keys, so they are read here rather than with read_conf. */
function array_shares() {
    $s = [];
    foreach (glob(SHARES_DIR . '/*.cfg') ?: [] as $f) {
        $n = basename($f, '.cfg');
        if (!preg_match('/^' . NAME_PART . '$/D', $n)) continue;
        $use = '';
        foreach (@file($f, FILE_IGNORE_NEW_LINES) ?: [] as $l) if (preg_match('/^shareUseCache="(.*)"\s*$/D', $l, $m)) $use = $m[1];
        if ($use === 'no') $s[] = $n;
    }
    natcasesort($s);
    return array_values($s);
}

/* Unraid's mover is running: the same test as the script's mover_running (and the mover's own). */
function mover_running() {
    $pid = trim((string)@file_get_contents(MOVER_PIDFILE));
    if (!preg_match('/^[1-9][0-9]*$/D', $pid)) return false;
    $cmd = @file_get_contents("/proc/$pid/cmdline");
    return $cmd !== false && (bool)preg_match('#(^|\s)(\S*/)?mover(\s|$)#', str_replace("\0", ' ', $cmd));
}

function pools() {   // configured pools, mounted or not
    $p = [];
    foreach (glob(POOLS_DIR . '/*.cfg') ?: [] as $f) $p[] = basename($f, '.cfg');
    sort($p);
    return $p;
}

function destinations() {   // mounted array disks and pools
    $d = [];
    foreach (glob('/mnt/*', GLOB_ONLYDIR) ?: [] as $dir) {
        $n = basename($dir);
        if (preg_match(RE_DEV, $n) && !in_array($n, RESERVED, true) && is_mounted($n)) $d[] = $n;
    }
    natsort($d);
    return array_values($d);
}

function shares($pool) {
    if (!preg_match(RE_DEV, $pool) || !is_dir("/mnt/$pool")) return [];
    $s = [];
    foreach (glob("/mnt/$pool/*", GLOB_ONLYDIR) ?: [] as $dir) {
        $n = basename($dir);
        if (preg_match('/^' . NAME_PART . '$/D', $n)) $s[] = $n;
    }
    natcasesort($s);
    return array_values($s);
}

function job_names() {
    $j = [];
    foreach (glob(JOB_DIR . '/*.cfg') ?: [] as $f) {
        $n = basename($f, '.cfg');
        if (preg_match(RE_JOB, $n)) $j[] = $n;
    }
    sort($j);
    // The order set by dragging the cards first; jobs not in it (new ones) follow alphabetically. Same as the script.
    $order = preg_split('/\s+/', read_conf(GLOBAL_CONF, GLOBAL_DEFAULTS)['JOB_ORDER'], -1, PREG_SPLIT_NO_EMPTY);
    $first = array_values(array_unique(array_intersect($order, $j)));
    return array_merge($first, array_values(array_diff($j, $first)));
}

function load_job($name) {
    $c = read_conf(JOB_DIR . "/$name.cfg", JOB_DEFAULTS);
    $c['DEST_PATH_EFF'] = $c['DEST_PATH'] !== '' ? $c['DEST_PATH'] : 'backups/' . $c['SRC_SHARE'];
    $c['DELETED_PATH_EFF'] = $c['DELETED_PATH'] !== '' ? $c['DELETED_PATH'] : $c['DEST_PATH_EFF'] . '-deleted';
    return $c;
}

/* Linked jobs: LINK_JOB of a job, '' if it isn't linked. */
function link_of($name) {
    $c = read_conf(JOB_DIR . "/$name.cfg", JOB_DEFAULTS);
    return $c['LINK_MODE'] !== 'none' ? $c['LINK_JOB'] : '';
}

/* Jobs linked to $name (they start when it runs). */
function linked_to($name) {
    return array_values(array_filter(job_names(), fn($j) => $j !== $name && link_of($j) === $name));
}

/* Would linking $name to $target make a loop? Returns the loop as "a -> b -> a", or ''. Same as the script's link_loop. */
function link_loop($name, $target) {
    $path = $name;
    for ($cur = $target, $n = 0; $cur !== '' && $n < 100; $n++) {
        $path .= " -> $cur";
        if ($cur === $name) return $path;
        if (!is_file(JOB_DIR . "/$cur.cfg")) return '';
        $cur = link_of($cur);
    }
    return '';
}

function is_running($name) {
    $f = @fopen(RUN_DIR . "/$name.lock", 'r');
    if (!$f) return false;
    $busy = !flock($f, LOCK_EX | LOCK_NB);
    if (!$busy) flock($f, LOCK_UN);
    fclose($f);
    return $busy;
}

function total_size($paths) {   // bytes in these folders (du -c total line)
    if (!$paths) return 0;
    $out = @shell_exec('du -scb ' . implode(' ', array_map('escapeshellarg', $paths)) . ' 2>/dev/null | tail -n 1');
    return (int)($out ? explode("\t", $out)[0] : 0);
}

/* Run folders (managed: Empty and auto-delete remove them) and everything else in the deleted-files folder
 * ("untracked": Empty and auto-delete leave it alone, so the page warns about it; it can be deleted by name). */
function deleted_info($dir) {
    $paths = glob($dir . '/' . RUN_GLOB, GLOB_ONLYDIR) ?: [];
    sort($paths);
    $runs = array_map('basename', $paths);
    $untracked = [];
    foreach (is_dir($dir) ? (scandir($dir) ?: []) : [] as $n) {
        if ($n === '.' || $n === '..') continue;
        if (preg_match('/^\d{4}-\d{2}-\d{2}_\d{6}$/D', $n) && is_dir("$dir/$n")) continue;
        $untracked[] = $n;
    }
    return ['runs' => count($runs), 'oldest' => $runs[0] ?? '', 'newest' => end($runs) ?: '',
            'bytes' => total_size($paths),
            'untracked' => ['count' => count($untracked), 'names' => array_slice($untracked, 0, 5),
                            'bytes' => total_size(array_map(fn($n) => "$dir/$n", $untracked))]];
}

function other_copies($c) {
    $o = [];
    if ($c['SRC_SHARE'] === '') return $o;
    foreach (destinations() as $d) if ($d !== $c['SRC_POOL'] && file_exists("/mnt/$d/" . $c['SRC_SHARE'])) $o[] = $d;
    return $o;
}

/* The end of a job's output, without reading the whole file (a dry run lists every change, so it can be long):
 * [text, more lines before it?, key that changes when the file does]. */
function output_tail($name) {
    $f = RUN_DIR . "/$name.out";
    if (!is_file($f)) return ['', false, ''];
    clearstatcache(true, $f);
    $lines = explode("\n", rtrim((string)shell_exec('tail -n ' . (OUTPUT_TAIL + 1) . ' ' . escapeshellarg($f) . ' 2>/dev/null'), "\n"));
    $more = count($lines) > OUTPUT_TAIL;
    if ($more) array_shift($lines);
    return [implode("\n", $lines), $more, filemtime($f) . '-' . filesize($f)];
}

/* A running run's or restore's progress (the script's <job>.progress: rsync_progress), or null. */
function job_progress($name) {
    $l = explode("\n", (string)@file_get_contents(RUN_DIR . "/$name.progress"), 3);
    if (!preg_match('/^(backup|restore) (\d+) (\d+) (\d+) (\S+) (\S+) (\d+) (\d+)$/D', $l[0], $m)) return null;
    return ['kind' => $m[1], 'pct' => (int)$m[2], 'bytes' => (int)$m[3], 'totalBytes' => (int)$m[4],
            'speed' => $m[5] === '-' ? '' : $m[5], 'eta' => $m[6] === '-' ? '' : $m[6],
            'done' => (int)$m[7], 'total' => (int)$m[8], 'current' => $l[1] ?? ''];
}

/* What a running job is doing, if it can be cancelled (the script's <job>.pid: "pid what"), or ''. */
function job_doing($name) {
    $l = trim((string)@file_get_contents(RUN_DIR . "/$name.pid"));
    return preg_match('/^\d+ (run|dry run|restore)$/D', $l, $m) ? $m[1] : '';
}

function output_full($name) {   // the whole output, up to OUTPUT_MAX bytes
    $f = RUN_DIR . "/$name.out";
    if (!is_file($f)) return ['output' => '', 'truncated' => false, 'file' => $f];
    clearstatcache(true, $f);
    $text = (string)@file_get_contents($f, false, null, 0, OUTPUT_MAX);
    return ['output' => rtrim($text, "\n"), 'truncated' => filesize($f) > OUTPUT_MAX, 'file' => $f,
            'key' => filemtime($f) . '-' . filesize($f)];
}

function job_status($name) {
    $c = load_job($name);
    $del = '/mnt/' . $c['DEST_DISK'] . '/' . $c['DELETED_PATH_EFF'];
    $chk = script(['check', $name]);
    // A user-share destination whose share stopped using only the array: runs will refuse, so say so now.
    $share = explode('/', $c['DEST_PATH_EFF'])[0];
    $warn = $c['DEST_DISK'] === USER_DEST && $chk['ok'] && !in_array($share, array_shares(), true)
        ? "The $share share doesn't exist or doesn't use only the array, so runs will refuse to start" : '';
    $tail = output_tail($name);
    return [
        'name'    => $name,
        'config'  => $c,
        'state'   => read_conf(STATE_DIR . "/$name.state", STATE_DEFAULTS),
        'running' => is_running($name),
        'paths'   => ['src' => '/mnt/' . $c['SRC_POOL'] . '/' . $c['SRC_SHARE'],
                      'dst' => '/mnt/' . $c['DEST_DISK'] . '/' . $c['DEST_PATH_EFF'], 'del' => $del],
        'deleted' => deleted_info($del),
        'problem' => $chk['ok'] ? '' : $chk['output'],
        // check prints "ok", then a "warning: ..." line per warning
        'warnings' => $chk['ok'] ? array_values(array_map(fn($l) => substr($l, 9),
                          array_filter(explode("\n", $chk['output']), fn($l) => strpos($l, 'warning: ') === 0))) : [],
        'waiting' => is_running($name) && is_file(RUN_DIR . "/$name.mover-wait"),   // waiting for the mover
        'destWarning' => $warn,
        'others'  => other_copies($c),
        'mounted' => ['src' => is_mounted($c['SRC_POOL']), 'dst' => is_mounted($c['DEST_DISK'])],
        'output'  => $tail[0],
        'outputMore' => $tail[1],   // only the end is here: the page loads the rest with action=output
        'outputKey' => $tail[2],
        'progress' => is_running($name) ? job_progress($name) : null,
        'doing' => is_running($name) ? job_doing($name) : '',   // set: Cancel can stop it
    ];
}

function recent_log($n = 150) {
    $lines = @file(LOG, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) ?: [];
    return array_slice($lines, -$n);
}

function status() {
    return [
        'global' => read_conf(GLOBAL_CONF, GLOBAL_DEFAULTS),
        'jobs'   => array_map('job_status', job_names()),
        'pools'  => pools(),
        'dests'  => destinations(),
        'arrayShares' => array_shares(),
        'moverRunning' => mover_running(),
        'log'    => recent_log(),
    ];
}

function post_job() {
    $name = trim($_POST['JOB'] ?? '');
    if (!preg_match(RE_JOB, $name)) fail('Invalid job name (lowercase letters, digits, - and _, up to 40)');
    return $name;
}

function existing_job() {
    $name = post_job();
    if (!is_file(JOB_DIR . "/$name.cfg")) fail("No such job: $name", 404);
    return $name;
}

/* Where a restore may go instead of the pool share; same rules as the script's restore_target_problem. */
function restore_target_problem($c, $dev, $rel) {
    if (!valid_dest($dev)) return "invalid disk or pool '$dev'";
    if (!valid_rel($rel)) return "invalid folder '$rel' (folder names separated by /)";
    if (!is_mounted($dev)) return "/mnt/$dev is not mounted";
    if ($dev === $c['DEST_DISK'] || $dev === USER_DEST || $c['DEST_DISK'] === USER_DEST) {
        foreach ([$c['DEST_PATH_EFF'], $c['DELETED_PATH_EFF']] as $b) {
            if (strpos("$rel/", "$b/") === 0) return "/mnt/$dev/$rel is inside the job's backup or deleted-files folder";
            if (strpos("$b/", "$rel/") === 0) return "/mnt/$dev/$rel contains the job's backup or deleted-files folder";
        }
    }
    return '';
}

function clean_rel($v) { return trim(preg_replace('#/+#', '/', trim($v)), '/'); }
function valid_rel($v) { return (bool)preg_match('#^' . NAME_PART . '(/' . NAME_PART . ')*$#D', $v); }

/* ---------- restore ---------- */

/* A path inside a share, as chosen in the restore browser. Any file name is allowed (shares hold names like
 * "Bob's [1080p]"), but it must be relative, without empty, . or .. parts. Same rule as the script's
 * valid_restore_path. '' = the share's top level. */
function valid_restore_path($p) {
    if ($p === '') return true;
    if ($p[0] === '/' || preg_match('/[\x00\n\r]/', $p)) return false;
    foreach (explode('/', $p) as $part) if ($part === '' || $part === '.' || $part === '..') return false;
    return true;
}

function restore_root($c, $source) {   // folder a source restores from, or null
    $dst = '/mnt/' . $c['DEST_DISK'] . '/' . $c['DEST_PATH_EFF'];
    if ($source === 'backup') return $dst;
    if (preg_match('/^\d{4}-\d{2}-\d{2}_\d{6}$/D', $source)) return '/mnt/' . $c['DEST_DISK'] . '/' . $c['DELETED_PATH_EFF'] . '/' . $source;
    return null;
}

function restore_sources($name) {
    $c = load_job($name);
    $dst = restore_root($c, 'backup');
    $out = [['id' => 'backup', 'path' => $dst, 'exists' => is_dir($dst)]];
    $runs = glob('/mnt/' . $c['DEST_DISK'] . '/' . $c['DELETED_PATH_EFF'] . '/' . RUN_GLOB, GLOB_ONLYDIR) ?: [];
    rsort($runs);   // newest first
    foreach ($runs as $r) $out[] = ['id' => basename($r), 'path' => $r, 'exists' => true, 'bytes' => total_size([$r])];
    return $out;
}

const TREE_MAX = 20000;   // items sent to the restore tree; beyond that, select a parent folder to restore the rest
const TREE_SECONDS = 20;  // stop listing after this long (slow or busy disks), so the request can't time out

/* Everything in a restore source as a nested tree, folders first, natural order. Each node:
 * name, path (relative to the share), dir, bytes (files), mtime (epoch), onPool, children (folders),
 * complete (false if the item cap cut this folder's listing short). Symlinks are listed as files. */
function tree_nodes($root, $rel, $pool, &$count, $deadline, $skip = 0) {
    $dir = $rel === '' ? $root : "$root/$rel";
    $names = array_values(array_diff(scandir($dir) ?: [], ['.', '..']));
    natcasesort($names);
    $dirs = $files = [];
    foreach ($names as $n) { $full = "$dir/$n"; if (is_dir($full) && !is_link($full)) $dirs[] = $n; else $files[] = $n; }
    $nodes = [];
    foreach (array_merge($dirs, $files) as $n) {
        if ($count >= TREE_MAX || microtime(true) > $deadline) return [$nodes, false];
        $count++;
        $full = "$dir/$n";
        $path = $rel === '' ? $n : "$rel/$n";
        $isDir = is_dir($full) && !is_link($full);
        $node = ['name' => $n, 'path' => $path, 'dir' => $isDir, 'mtime' => @lstat($full)['mtime'] ?? 0,
                 'onPool' => file_exists("$pool/" . substr($path, $skip)) || is_link("$pool/" . substr($path, $skip))];
        if ($isDir) {
            [$node['children'], $node['complete']] = tree_nodes($root, $path, $pool, $count, $deadline, $skip);
        } else {
            $node['bytes'] = @lstat($full)['size'] ?? 0;
        }
        $nodes[] = $node;
    }
    return [$nodes, true];
}

function tree($name, $source) {
    $c = load_job($name);
    $root = restore_root($c, $source);
    if ($root === null) fail('Unknown restore source');
    if (!is_dir($root) || is_link($root)) fail("Nothing to restore: $root does not exist", 404);
    $pool = '/mnt/' . $c['SRC_POOL'] . '/' . $c['SRC_SHARE'];
    $count = 0;
    $deadline = microtime(true) + TREE_SECONDS;
    [$nodes, $complete] = tree_nodes($root, '', $pool, $count, $deadline);
    return ['source' => $source, 'root' => $root, 'pool' => $pool, 'tree' => $nodes,
            'count' => $count, 'truncated' => !$complete, 'timedOut' => microtime(true) > $deadline];
}

/* The deleted-files folder as one tree: a node per run (newest first, path = the run's name, children with
 * paths "RUN/..."), then each untracked item as a leaf (untracked: true; deleted only when selected by name). */
function deleted_tree($name) {
    $c = load_job($name);
    $del = '/mnt/' . $c['DEST_DISK'] . '/' . $c['DELETED_PATH_EFF'];
    $pool = '/mnt/' . $c['SRC_POOL'] . '/' . $c['SRC_SHARE'];
    $out = ['root' => $del, 'pool' => $pool, 'tree' => [], 'count' => 0, 'truncated' => false, 'timedOut' => false];
    if (!is_dir($del)) return $out;
    $count = 0; $complete = true;
    $deadline = microtime(true) + TREE_SECONDS;
    $names = array_values(array_diff(scandir($del) ?: [], ['.', '..']));
    $runs = array_values(array_filter($names, fn($n) => preg_match('/^\d{4}-\d{2}-\d{2}_\d{6}$/D', $n) && is_dir("$del/$n") && !is_link("$del/$n")));
    rsort($runs);
    foreach ($runs as $r) {
        $node = ['name' => $r, 'path' => $r, 'dir' => true, 'run' => true, 'mtime' => @lstat("$del/$r")['mtime'] ?? 0];
        [$node['children'], $node['complete']] = tree_nodes($del, $r, $pool, $count, $deadline, strlen($r) + 1);
        $complete = $complete && $node['complete'];
        $out['tree'][] = $node;
    }
    $other = array_values(array_diff($names, $runs));
    natcasesort($other);
    foreach ($other as $n) {
        $out['tree'][] = ['name' => $n, 'path' => $n, 'dir' => false, 'untracked' => true, 'isDir' => is_dir("$del/$n"),
                          'mtime' => @lstat("$del/$n")['mtime'] ?? 0, 'bytes' => total_size(["$del/$n"]), 'onPool' => true];
    }
    $out['count'] = $count;
    $out['truncated'] = !$complete;
    $out['timedOut'] = microtime(true) > $deadline;
    return $out;
}

$action = $_GET['action'] ?? $_POST['action'] ?? 'status';
$post = $_SERVER['REQUEST_METHOD'] === 'POST';

if ($action === 'status') { echo json_encode(status()); exit; }
if ($action === 'shares') { echo json_encode(['shares' => shares($_GET['pool'] ?? '')]); exit; }
if ($action === 'sources' || $action === 'tree' || $action === 'deleted-tree' || $action === 'output') {
    $name = $_GET['JOB'] ?? '';
    if (!preg_match(RE_JOB, $name) || !is_file(JOB_DIR . "/$name.cfg")) fail('No such job', 404);
    if ($action === 'output') {
        $o = output_full($name);
        // invalid UTF-8 (odd file names) would make json_encode fail: substitute it
        echo json_encode($o, JSON_INVALID_UTF8_SUBSTITUTE);
        exit;
    }
    echo json_encode($action === 'sources' ? ['sources' => restore_sources($name)]
                   : ($action === 'tree' ? tree($name, $_GET['SRC'] ?? '') : deleted_tree($name)));
    exit;
}
if (!$post) fail('POST required', 405);

if ($action === 'save-global') {
    $g = read_conf(GLOBAL_CONF, GLOBAL_DEFAULTS);
    $g['NOTIFY'] = $_POST['NOTIFY'] ?? $g['NOTIFY'];
    $g['REMIND_LEVEL'] = $_POST['REMIND_LEVEL'] ?? $g['REMIND_LEVEL'];
    if (!in_array($g['NOTIFY'], ['none', 'errors', 'all'], true)) fail('Invalid notification setting');
    if (!in_array($g['REMIND_LEVEL'], ['normal', 'warning', 'alert'], true)) fail('Invalid reminder importance');
    $g['MOVER_WAIT_ON'] = $_POST['MOVER_WAIT_ON'] ?? $g['MOVER_WAIT_ON'];
    $g['MOVER_WAIT_HOURS'] = trim($_POST['MOVER_WAIT_HOURS'] ?? $g['MOVER_WAIT_HOURS']);
    if (!in_array($g['MOVER_WAIT_ON'], ['yes', 'no'], true)) fail('Invalid mover setting');
    if (!preg_match(RE_HOURS, $g['MOVER_WAIT_HOURS'])) fail('Wait for the mover: enter whole hours from 0 to 168');
    write_conf(GLOBAL_CONF, $g, GLOBAL_DEFAULTS);
    echo json_encode(['saved' => true] + status());
    exit;
}

if ($action === 'save-job') {
    $name = post_job();
    $file = JOB_DIR . "/$name.cfg";
    $new = ($_POST['NEW'] ?? '') === '1';
    if ($new && is_file($file)) fail("A job named $name already exists");
    if (!$new && !is_file($file)) fail("No such job: $name", 404);
    if (is_running($name)) fail("$name is running - wait for it to finish before changing it");

    $c = read_conf($file, JOB_DEFAULTS);
    foreach (JOB_DEFAULTS as $k => $_) if (isset($_POST[$k])) $c[$k] = trim($_POST[$k]);
    $c['DEST_PATH'] = clean_rel($c['DEST_PATH']);
    $c['DELETED_PATH'] = clean_rel($c['DELETED_PATH']);
    // Run times: "cron;cron;...", tidied and without duplicates; none left = disabled.
    $runs = array_values(array_unique(array_filter(array_map(fn($t) => trim(preg_replace('/\s+/', ' ', $t)),
                                                              explode(';', $c['SCHEDULE'])), fn($t) => $t !== '' && $t !== 'disabled')));
    if (count($runs) > MAX_RUNS) fail('At most ' . MAX_RUNS . ' run times');
    $c['SCHEDULE'] = $runs ? implode(';', $runs) : 'disabled';
    $c['REMIND_SCHEDULE'] = preg_replace('/\s+/', ' ', $c['REMIND_SCHEDULE']);

    if (!in_array($c['ENABLED'], ['yes', 'no'], true)) fail('Invalid enabled value');
    if (!in_array($c['KEEP_DELETED'], ['yes', 'no'], true)) fail('Invalid setting for deleted files');
    if (!in_array($c['SRC_POOL'], pools(), true)) fail('Choose a source pool');
    if (!preg_match('/^' . NAME_PART . '$/D', $c['SRC_SHARE'])) fail('Choose a share');
    if (!is_dir('/mnt/' . $c['SRC_POOL'] . '/' . $c['SRC_SHARE']) && is_mounted($c['SRC_POOL']))
        fail('/mnt/' . $c['SRC_POOL'] . '/' . $c['SRC_SHARE'] . ' does not exist');
    if (!valid_dest($c['DEST_DISK'])) fail('Choose where to back up to');
    if ($c['DEST_DISK'] === $c['SRC_POOL']) fail('The destination must be a different disk or pool than the source');
    $dest = $c['DEST_PATH'] !== '' ? $c['DEST_PATH'] : 'backups/' . $c['SRC_SHARE'];
    $del = $c['DELETED_PATH'] !== '' ? $c['DELETED_PATH'] : $dest . '-deleted';
    foreach (['backup folder' => $dest, 'deleted-files folder' => $del] as $label => $p) {
        if (!valid_rel($p)) fail("Invalid $label: use folder names (letters, digits, space . _ - ( ) + , @) separated by /");
        if (explode('/', $p)[0] === $c['SRC_SHARE'])
            fail("The $label can't start with " . $c['SRC_SHARE'] . '/: that folder would become part of the ' .
                 $c['SRC_SHARE'] . ' share. Use something like backups/' . $c['SRC_SHARE']);
    }
    if ($c['DEST_DISK'] === USER_DEST) {   // same rules as the script's job_problem, plus the share must use only the array
        $share = explode('/', $dest)[0];
        if (strpos($dest, '/') === false)
            fail("With a user share the backup folder must be a folder inside the share, for example $dest/" . $c['SRC_SHARE']);
        if (explode('/', $del)[0] !== $share) fail("The deleted-files folder must be in the same user share as the backup ($share)");
        if (!in_array($share, array_shares(), true))
            fail("The backup folder's first folder must be a user share that uses only the array (Primary storage: Array, no " .
                 "secondary storage). $share isn't one" . (is_file(SHARES_DIR . "/$share.cfg") ? '' : ': create it under Shares first') . '.');
    }
    if (strpos("$del/", "$dest/") === 0) fail("The deleted-files folder can't be inside the backup folder");
    if (strpos("$dest/", "$del/") === 0) fail("The backup folder can't be inside the deleted-files folder");
    if (!preg_match(RE_RUNS, $c['SCHEDULE'])) fail('Invalid run time: use the time pickers or a 5-field cron expression');
    if (!preg_match(RE_CRON, $c['REMIND_SCHEDULE'])) fail('Invalid reminder schedule');
    if (!preg_match('/^\d{1,4}$/D', $c['RETENTION_DAYS'])) fail('Auto-delete days must be a whole number (0 = never)');
    if (!preg_match('/^\d{1,7}$/D', $c['MAX_CHANGES'])) fail('Change limit must be a whole number (0 = no limit)');
    if (!in_array($c['JOB_NOTIFY'], ['default', 'none', 'errors', 'all'], true)) fail('Invalid notification setting');
    if (!in_array($c['LINK_MODE'], LINK_MODES, true)) fail('Invalid link setting');
    if (!in_array($c['EXCLUDE_HIDDEN'], ['yes', 'no'], true)) fail('Invalid setting for hidden files');
    if (!in_array($c['KEEP_IN_SHARE'], ['yes', 'no'], true)) fail('Invalid setting for files still in the share');
    if (!preg_match(RE_EXCLUDE, $c['EXCLUDE'])) fail('Leave out: no tabs in patterns');
    // One pattern per entry, trimmed, empty ones and repeats dropped; each regex must compile for grep -E (the script's check).
    $ex = array_values(array_unique(array_filter(array_map('trim', explode(';', $c['EXCLUDE'])), fn($x) => $x !== '')));
    foreach ($ex as $x) {
        if (strpos($x, 're:') !== 0) continue;
        $re = substr($x, 3);
        exec('grep -E -e ' . escapeshellarg($re) . ' </dev/null >/dev/null 2>&1', $_o, $rc);
        if ($re === '' || $rc === 2) fail("Leave out: invalid regular expression: $re");
    }
    $c['EXCLUDE'] = implode(';', $ex);
    if ($c['LINK_MODE'] === 'none') {
        $c['LINK_JOB'] = '';
    } else {
        if (!preg_match(RE_JOB, $c['LINK_JOB']) || !is_file(JOB_DIR . '/' . $c['LINK_JOB'] . '.cfg')) fail('Choose the job to link to');
        if ($c['LINK_JOB'] === $name) fail("A job can't be linked to itself");
        if (($loop = link_loop($name, $c['LINK_JOB'])) !== '')
            fail("Linking $name to " . $c['LINK_JOB'] . " would make a loop ($loop): the jobs would keep starting each other");
    }

    write_conf($file, $c, JOB_DEFAULTS);
    $r = script(['apply-schedule']);
    echo json_encode(['saved' => $name, 'schedule' => $r] + status());
    exit;
}

if ($action === 'delete-job') {
    $name = existing_job();
    if (is_running($name)) fail("$name is running - wait for it to finish");
    if ($l = linked_to($name)) fail(implode(', ', $l) . (count($l) > 1 ? ' are' : ' is') . " linked to $name. Edit " .
                                    (count($l) > 1 ? 'them' : 'it') . " to remove the link first.");
    @unlink(JOB_DIR . "/$name.cfg");
    @unlink(STATE_DIR . "/$name.state");
    @unlink(RUN_DIR . "/$name.out");
    script(['apply-schedule']);
    echo json_encode(['deleted' => $name] + status());
    exit;
}

if ($action === 'start') {
    $name = existing_job();
    $mode = $_POST['MODE'] ?? '';
    $args = ['run' => ['run', $name], 'force' => ['run', $name, '--force'], 'dry-run' => ['dry-run', $name, '--all']][$mode] ?? null;   // the page folds the list
    if (!$args) fail('Invalid mode');
    if ($mode !== 'dry-run' && read_conf(JOB_DIR . "/$name.cfg", JOB_DEFAULTS)['ENABLED'] === 'no')
        fail("$name is disabled: enable it first");
    if (is_running($name)) fail("$name is already running");
    @mkdir(RUN_DIR, 0755, true);
    $out = escapeshellarg(RUN_DIR . "/$name.out");
    $cmd = escapeshellarg(SCRIPT) . ' ' . implode(' ', array_map('escapeshellarg', $args));
    // The shell writes the start line so it uses the system time zone (PHP's may differ).
    exec('{ echo "$(date "+%Y-%m-%d %H:%M:%S") started: pool-backup ' . implode(' ', $args) . '"; } > ' . $out .
         '; setsid nohup ' . $cmd . ' >> ' . $out . ' 2>&1 < /dev/null &');
    usleep(500000);   // let the job take its lock, so the status below shows it running
    echo json_encode(['started' => $name] + status());
    exit;
}

if ($action === 'restore' || $action === 'restore-plan') {
    $plan = $action === 'restore-plan';
    $name = existing_job();
    if (is_running($name)) fail("$name is busy - wait for it to finish");
    $c = load_job($name);
    $source = $_POST['SRC'] ?? '';
    $root = restore_root($c, $source);
    if ($root === null || !is_dir($root)) fail('Unknown restore source');
    $paths = json_decode($_POST['PATHS'] ?? '[]', true);
    if (!is_array($paths)) fail('Invalid selection');
    $paths = array_values(array_unique(array_map(fn($p) => rtrim((string)$p, '/'), $paths)));
    foreach ($paths as $p) {
        if ($p === '' || !valid_restore_path($p)) fail("Invalid path: $p");
        if (!file_exists("$root/$p") && !is_link("$root/$p")) fail("Not found in $source: $p");
    }
    $overwrite = ($_POST['OVERWRITE'] ?? 'no') === 'yes';
    $remove = ($_POST['REMOVE'] ?? 'no') === 'yes';
    if ($remove && $source === 'backup') fail('Removing restored files works only when restoring from a deleted-files run');
    $toDisk = trim($_POST['TO_DISK'] ?? ''); $toPath = clean_rel($_POST['TO_PATH'] ?? '');
    if ($toDisk !== '' && ($p = restore_target_problem($c, $toDisk, $toPath)) !== '') fail("Can't restore there: $p");
    @mkdir(RUN_DIR, 0755, true);
    $args = ['restore', $name, $source];
    if ($overwrite) $args[] = '--overwrite';
    if ($remove) $args[] = '--remove-restored';
    if ($toDisk !== '') array_push($args, '--to', "$toDisk/$toPath");
    if ($paths) {   // "restore everything" sends an empty list
        $list = RUN_DIR . "/$name.restore-list";
        if (file_put_contents($list, implode("\n", $paths) . "\n") === false) fail('could not write the selection', 500);
        array_push($args, '--from-file', $list);
    }
    if ($plan) {   // runs here and now: a dry run of the same restore
        $args[] = '--plan';
        $r = script($args);
        if ($paths) @unlink($list);
        if (!$r['ok'] || !preg_match('/^plan: files=(\d+) bytes=(\d+) skip=(\d+) total=(\d+)$/m', $r['output'], $m))
            fail($r['output'] ?: 'could not estimate the restore', 500);
        echo json_encode(['files' => (int)$m[1], 'bytes' => (int)$m[2], 'skip' => (int)$m[3], 'total' => (int)$m[4]]);
        exit;
    }
    $out = escapeshellarg(RUN_DIR . "/$name.out");
    $cmd = escapeshellarg(SCRIPT) . ' ' . implode(' ', array_map('escapeshellarg', $args));
    $what = $paths ? count($paths) . ' item(s)' : 'everything';   // $source is validated: backup or a run name
    exec('{ echo "$(date "+%Y-%m-%d %H:%M:%S") started: restore ' . "$what from $source" .
         ($toDisk !== '' ? " to /mnt/$toDisk/" . str_replace(['\\', '"', '$', '`'], '', $toPath) : '') . '"; } > ' . $out .
         '; setsid nohup ' . $cmd . ' >> ' . $out . ' 2>&1 < /dev/null &');
    usleep(500000);
    echo json_encode(['started' => $name] + status());
    exit;
}

if ($action === 'cancel') {
    $name = existing_job();
    $r = script(['cancel', $name]);
    if (!$r['ok']) fail(trim($r['output']) ?: "could not cancel $name");
    echo json_encode($r + status());
    exit;
}

if ($action === 'empty' || $action === 'remind') {
    $name = existing_job();
    $r = script([$action, $name]);
    echo json_encode($r + status());
    exit;
}

if ($action === 'discard') {
    $name = existing_job();
    if (is_running($name)) fail("$name is busy - wait for it to finish");
    $c = load_job($name);
    $del = '/mnt/' . $c['DEST_DISK'] . '/' . $c['DELETED_PATH_EFF'];
    $paths = json_decode($_POST['PATHS'] ?? '[]', true);
    if (!is_array($paths) || !$paths) fail('Nothing selected');
    $paths = array_values(array_unique(array_map(fn($p) => rtrim((string)$p, '/'), $paths)));
    foreach ($paths as $p) {   // RUN, RUN/path or an untracked item (one name at the top); the script checks the same again
        $run = explode('/', $p, 2)[0];
        if (!preg_match('/^\d{4}-\d{2}-\d{2}_\d{6}$/D', $run) && $run !== $p)
            fail("Only runs, items inside them and untracked items can be deleted here: $p");
        if (!valid_restore_path($p)) fail("Invalid path: $p");
        if (!file_exists("$del/$p") && !is_link("$del/$p")) fail("Not found: $p");
    }
    @mkdir(RUN_DIR, 0755, true);
    $list = RUN_DIR . "/$name.discard-list";
    if (file_put_contents($list, implode("\n", $paths) . "\n") === false) fail('could not write the selection', 500);
    $r = script(['discard', $name, '--from-file', $list]);
    @unlink($list);
    if (!$r['ok']) fail($r['output'] ?: 'delete failed', 500);
    echo json_encode($r + status());
    exit;
}

if ($action === 'enable-job') {
    $name = existing_job();
    $on = $_POST['ENABLED'] ?? '';
    if ($on !== 'yes' && $on !== 'no') fail('Invalid enabled value');
    $file = JOB_DIR . "/$name.cfg";
    $c = read_conf($file, JOB_DEFAULTS);
    $c['ENABLED'] = $on;
    write_conf($file, $c, JOB_DEFAULTS);
    echo json_encode(status());
    exit;
}

if ($action === 'order-jobs') {
    // Every name must be a job; jobs left out (one added meanwhile) follow, as in job_names().
    $order = preg_split('/\s+/', trim($_POST['ORDER'] ?? ''), -1, PREG_SPLIT_NO_EMPTY);
    $jobs = job_names();
    foreach ($order as $n) if (!in_array($n, $jobs, true)) fail("No such job: $n", 404);
    $g = read_conf(GLOBAL_CONF, GLOBAL_DEFAULTS);
    $g['JOB_ORDER'] = implode(' ', array_values(array_unique($order)));
    write_conf(GLOBAL_CONF, $g, GLOBAL_DEFAULTS);
    echo json_encode(status());
    exit;
}

if ($action === 'clear-log') {
    if (is_file(LOG) && file_put_contents(LOG, '') === false) fail('could not clear ' . LOG, 500);
    echo json_encode(status());
    exit;
}

fail('unknown action');
