#!/bin/bash
# shellcheck disable=SC2086,SC2012,SC2016  # names are checked below (no spaces); ls only counts; PHP code is single-quoted on purpose
# Pool Backup smoke test: exercises the installed plugin end to end (engine and the page's backend).
#
#   tests/smoke.sh <pool> <disk>       e.g. tests/smoke.sh cache disk1
#
# Run as root on an Unraid server with the plugin installed, or in the test container (tests/run.sh does that).
# It only touches throwaway data: folders pbtest-* on <pool>, backups/pbtest-* on <disk>, and jobs pbt-*.
# Test jobs use Notifications: None, so nothing is sent. Everything it creates is removed on exit, even on failure.
# It never runs or edits your own jobs. Exit status: 0 = all passed.
set -u
[ $# -eq 2 ] || { echo "usage: $0 <pool> <disk>   (the test writes pbtest-* folders on both)" >&2; exit 2; }
POOL=$1 DISK=$2
for n in "$POOL" "$DISK"; do [[ $n =~ ^[A-Za-z0-9_-]+$ ]] || { echo "invalid pool or disk name: $n" >&2; exit 2; }; done
PB=/usr/local/emhttp/plugins/pool-backup/scripts/pool-backup
INC=/usr/local/emhttp/plugins/pool-backup/include
CFG=/boot/config/plugins/pool-backup
RUN=/var/run/pool-backup
PASS=0 FAIL=0
ok()   { PASS=$((PASS+1)); printf '  PASS  %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL  %s%s\n' "$1" "${2:+  -- $2}"; }
check() { local name=$1; shift; if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi; }
php_post() { (cd $INC && php -r '$_SERVER["REQUEST_METHOD"]="POST"; $_POST=json_decode($argv[1],true); include "exec.php";' "$1"); }
php_get()  { (cd $INC && php -r '$_SERVER["REQUEST_METHOD"]="GET"; $_GET=json_decode($argv[1],true); include "exec.php";' "$1"); }
idle() { local j; for j in "$@"; do for _ in $(seq 1 60); do ( exec 8>$RUN/$j.lock; flock -n 8 ) && break; sleep 0.5; done; done; }
state() { sed -n 's/^LAST_RESULT="\(.*\)"/\1/p' $CFG/state/$1.state 2>/dev/null; }
save() {  # name share schedule link_mode link_job [max_changes]
  php_post "{\"action\":\"save-job\",\"NEW\":\"$6\",\"JOB\":\"$1\",\"ENABLED\":\"yes\",\"SRC_POOL\":\"$POOL\",\"SRC_SHARE\":\"$2\",\"DEST_DISK\":\"$DISK\",\"DEST_PATH\":\"\",\"DELETED_PATH\":\"\",\"SCHEDULE\":\"$3\",\"RETENTION_DAYS\":\"0\",\"REMIND_SCHEDULE\":\"disabled\",\"MAX_CHANGES\":\"3\",\"LINK_MODE\":\"$4\",\"LINK_JOB\":\"$5\",\"JOB_NOTIFY\":\"none\"}"
}

[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 2; }
[ -x "$PB" ] || { echo "Pool Backup is not installed ($PB)" >&2; exit 2; }
for d in "/mnt/$POOL" "/mnt/$DISK"; do mountpoint -q "$d" || { echo "$d is not mounted" >&2; exit 2; }; done
if ls -d /mnt/"$POOL"/pbtest* /mnt/"$DISK"/backups/pbtest* $CFG/jobs/pbt-*.cfg >/dev/null 2>&1; then
  echo "test data from an earlier run exists (pbtest-* / pbt-*): remove it first" >&2; exit 2
fi
for f in "$CFG"/jobs/*.cfg; do   # don't run beside a job that is running
  [ -e "$f" ] || continue; j=$(basename "$f" .cfg)
  ( exec 8>"$RUN/$j.lock"; flock -n 8 ) 2>/dev/null || { echo "job $j is running: try again when it has finished" >&2; exit 2; }
done
mkdir -p $RUN; touch $CFG/pool-backup.cfg

GLOBAL_BACKUP=$(mktemp); cp $CFG/pool-backup.cfg "$GLOBAL_BACKUP"   # the test reorders jobs; put it back after
other_cron() { grep -v ' pbt-' $CFG/pool-backup.cron 2>/dev/null | grep -c ' run \| remind '; }
OTHER_CRON_BEFORE=$(other_cron)
NOTIF_BEFORE=$(ls /tmp/notifications/unread 2>/dev/null | wc -l)

cleanup() {
  echo "== cleanup"
  for j in pbt-b pbt-c pbt-a pbt-e; do php_post "{\"action\":\"delete-job\",\"JOB\":\"$j\"}" >/dev/null 2>&1; done
  rm -f $CFG/jobs/pbt-*.cfg $CFG/state/pbt-*.state $RUN/pbt-*
  rm -rf -- /mnt/$POOL/pbtest-a /mnt/$POOL/pbtest-b /mnt/$POOL/pbtest-c /mnt/$POOL/pbtest-empty /mnt/$POOL/pbtest-restore \
            /mnt/$DISK/backups/pbtest-a* /mnt/$DISK/backups/pbtest-b* /mnt/$DISK/backups/pbtest-c* /mnt/$DISK/backups/pbtest-empty*
  cp "$GLOBAL_BACKUP" $CFG/pool-backup.cfg; rm -f "$GLOBAL_BACKUP"
  $PB apply-schedule >/dev/null
  echo "  left: jobs=[$(ls $CFG/jobs | tr '\n' ' ')] pbtest folders=$(find "/mnt/$POOL" "/mnt/$DISK/backups" -maxdepth 1 -name 'pbtest*' 2>/dev/null | wc -l)"
  echo "  cron lines of your own jobs: $(other_cron) (was $OTHER_CRON_BEFORE)"
  echo "  notifications sent during test: $(( $(ls /tmp/notifications/unread 2>/dev/null | wc -l) - NOTIF_BEFORE ))"
  echo; echo "RESULT: $PASS passed, $FAIL failed"
  exit $(( FAIL > 0 ))
}
trap cleanup EXIT

echo "== setup: throwaway shares"
for s in a b c; do
  d=/mnt/$POOL/pbtest-$s; mkdir -p "$d/Photos" "$d/Docs"
  for i in 1 2 3 4 5 6; do head -c 64K /dev/urandom > "$d/Photos/img$i.jpg"; done
  echo "notes $s" > "$d/Docs/notes.txt"; echo "readme" > "$d/Docs/readme.txt"
done
mkdir -p /mnt/$POOL/pbtest-empty

echo "== jobs and validation (backend)"
r=$(save pbt-a pbtest-a "0 4 * * *;0 16 * * *;0 4 * * *" none "" 1); check "create job with 3 run times (1 duplicate)" grep -q '"saved":"pbt-a"' <<<"$r"
check "duplicate run time merged"        grep -q 'SCHEDULE="0 4 \* \* \*;0 16 \* \* \*"' $CFG/jobs/pbt-a.cfg
r=$(save pbt-b pbtest-b disabled after-ok pbt-a 1); check "create job linked after-ok" grep -q '"saved":"pbt-b"' <<<"$r"
r=$(save pbt-c pbtest-c disabled with pbt-a 1);     check "create job linked with (parallel)" grep -q '"saved":"pbt-c"' <<<"$r"
check "cron: one line per run time"      test "$(grep -c 'run pbt-a' $CFG/pool-backup.cron)" = 2
check "cron: other jobs' lines kept"    test "$(other_cron)" = "$OTHER_CRON_BEFORE"
r=$(save pbt-a pbtest-a "0 4 * * *;banana" none "" ""); check "reject bad run time" grep -q 'Invalid run time' <<<"$r"
r=$(save pbt-a pbtest-a disabled after pbt-b "");   check "reject link loop"     grep -q 'loop' <<<"$r"
r=$(save pbt-a pbtest-a disabled with pbt-a "");    check "reject self link"     grep -q 'itself' <<<"$r"
r=$(php_post '{"action":"save-job","JOB":"pbt-a","JOB_NOTIFY":"sometimes"}'); check "reject bad notification value" grep -q 'Invalid notification' <<<"$r"
r=$(php_post "{\"action\":\"save-job\",\"NEW\":\"1\",\"JOB\":\"pbt-x\",\"SRC_POOL\":\"$POOL\",\"SRC_SHARE\":\"pbtest-a\",\"DEST_DISK\":\"$DISK\",\"DEST_PATH\":\"pbtest-a/bk\"}"); check "reject backup folder inside the share" grep -q "can't start with" <<<"$r"
check "pool-backup check"                $PB check pbt-a
check "status shows per-job notify"      bash -c "$PB status pbt-a | grep -q 'notify:   none (this job'"
check "status lists linked jobs"         bash -c "$PB status pbt-a | grep -q 'starts:   pbt-b pbt-c'"
check "list shows test jobs"             bash -c "$PB list | grep -q pbt-a"

echo "== dry run and first run (with linked jobs)"
check "dry run plans 8 new files"        bash -c "$PB dry-run pbt-a | grep -q '^  back up: *8 new file'"
check "dry run copied nothing"           test ! -e /mnt/$DISK/backups/pbtest-a
out=$($PB run pbt-a 2>&1); idle pbt-a pbt-b pbt-c; sleep 1; idle pbt-b pbt-c
check "run a: ok"                        test "$(state pbt-a)" = ok
check "run a: backup has all 8 files"    test "$(find /mnt/$DISK/backups/pbtest-a -type f | wc -l)" = 8
check "linked 'with' job c ran"          test "$(state pbt-c)" = ok
check "linked 'after-ok' job b ran"      test "$(state pbt-b)" = ok
check "lock released after run"          bash -c "( exec 8>$RUN/pbt-a.lock; flock -n 8 )"
check "run a: no progress file left"     test ! -e $RUN/pbt-a.progress
check "run a: file list not in the output" bash -c "! grep -q '^>f' <<<\"\$1\"" _ "$out"

echo "== change limit, force, deleted-files runs"
rm -f /mnt/$POOL/pbtest-a/Photos/img{1,2,3,4,5}.jpg
: > $RUN/pbt-b.out; bstate_before=$(stat -c %Y $CFG/state/pbt-b.state)
$PB run pbt-a >/dev/null 2>&1; idle pbt-a pbt-b pbt-c; sleep 1
check "limit hit: run failed"            test "$(state pbt-a)" = failed
check "limit hit: reason recorded"       grep -q 'more than the limit of 3' $CFG/state/pbt-a.state
check "limit hit: backup untouched"      test "$(find /mnt/$DISK/backups/pbtest-a -type f | wc -l)" = 8
check "limit hit: after-ok job not run"  test "$(stat -c %Y $CFG/state/pbt-b.state)" = "$bstate_before"
$PB run pbt-a --force --no-chain >/dev/null 2>&1; idle pbt-a
check "force: run ok"                    test "$(state pbt-a)" = ok
check "force: backup now 3 files"        test "$(find /mnt/$DISK/backups/pbtest-a -type f | wc -l)" = 3
RUN1=$(ls /mnt/$DISK/backups/pbtest-a-deleted | head -1)
check "force: 5 files kept in dated run" test "$(find /mnt/$DISK/backups/pbtest-a-deleted/$RUN1 -type f | wc -l)" = 5
check "--no-chain: linked jobs not started" test ! -s $RUN/pbt-b.out

echo "== restore"
check "sources lists backup and the run" bash -c "$PB sources pbt-a | grep -q '^backup' && $PB sources pbt-a | grep -q $RUN1"
$PB restore pbt-a $RUN1 --remove-restored Photos/img1.jpg Photos/img2.jpg >/dev/null 2>&1
check "restore from run: files back on pool" test -f /mnt/$POOL/pbtest-a/Photos/img1.jpg -a -f /mnt/$POOL/pbtest-a/Photos/img2.jpg
check "restore from run: removed from run"   test "$(find /mnt/$DISK/backups/pbtest-a-deleted/$RUN1 -type f | wc -l)" = 3
echo changed > /mnt/$POOL/pbtest-a/Docs/notes.txt
out=$($PB restore pbt-a backup Docs/notes.txt 2>&1)
check "restore without overwrite skips existing" bash -c "grep -q changed /mnt/$POOL/pbtest-a/Docs/notes.txt && grep -q 'already on the pool' <<<'$out'"
check "restore plan: existing file skipped"  bash -c "$PB restore pbt-a backup --plan Docs/notes.txt | grep -qx 'plan: files=0 bytes=0 skip=1 total=1'"
check "restore plan: overwrite copies it"     bash -c "$PB restore pbt-a backup --plan --overwrite Docs/notes.txt | grep -q '^plan: files=1 bytes=[1-9][0-9]* skip=0 total=1$'"
check "restore plan changes nothing"          grep -q changed /mnt/$POOL/pbtest-a/Docs/notes.txt
r=$(php_post '{"action":"restore-plan","JOB":"pbt-a","SRC":"backup","PATHS":"[\"Docs/notes.txt\"]","OVERWRITE":"yes"}')
check "page estimate"                         grep -q '"files":1,"bytes":[1-9][0-9]*,"skip":0,"total":1' <<<"$r"
$PB restore pbt-a backup --overwrite Docs/notes.txt >/dev/null 2>&1
check "no progress file left after a restore" test ! -e $RUN/pbt-a.progress -a ! -e $RUN/pbt-a.restore-items
check "restore with overwrite replaces"  grep -q 'notes a' /mnt/$POOL/pbtest-a/Docs/notes.txt
check "restore never touches the backup" test "$(find /mnt/$DISK/backups/pbtest-a -type f | wc -l)" = 3
check "reject restore path with .."      bash -c "! $PB restore pbt-a backup ../../etc"
$PB restore pbt-a backup --to "$POOL/pbtest-restore/here" Docs/notes.txt >/dev/null 2>&1
check "restore --to another folder"      grep -q 'notes a' "/mnt/$POOL/pbtest-restore/here/Docs/notes.txt"
check "restore --to leaves the pool share alone" test "$(find /mnt/$POOL/pbtest-a -type f | wc -l)" -gt 0
check "restore --to refuses the backup folder"   bash -c "! $PB restore pbt-a backup --to $DISK/backups/pbtest-a/x Docs/notes.txt"
check "restore --to refuses a parent of it"      bash -c "! $PB restore pbt-a backup --to $DISK/backups Docs/notes.txt"
check "restore --to refuses the deleted folder"  bash -c "! $PB restore pbt-a backup --to $DISK/backups/pbtest-a-deleted Docs/notes.txt"
check "restore --to refuses it via user shares"  bash -c "! $PB restore pbt-a backup --to user/backups/pbtest-a Docs/notes.txt"
check "restore --to refuses .."                  bash -c "! $PB restore pbt-a backup --to $POOL/../etc Docs/notes.txt"
check "restore --to refuses a bare disk"         bash -c "! $PB restore pbt-a backup --to $POOL Docs/notes.txt"
r=$(php_post "{\"action\":\"restore\",\"JOB\":\"pbt-a\",\"SRC\":\"backup\",\"PATHS\":\"[]\",\"TO_DISK\":\"$DISK\",\"TO_PATH\":\"backups/pbtest-a-deleted/x\"}")
check "page refuses restoring into the deleted folder" grep -q "Can't restore there" <<<"$r"

echo "== deleted files: discard, prune, empty, untracked items, reminder"
$PB discard pbt-a "$RUN1/Photos/img3.jpg" >/dev/null 2>&1
check "discard one file from a run"      test ! -e /mnt/$DISK/backups/pbtest-a-deleted/$RUN1/Photos/img3.jpg
check "discard refuses paths inside non-runs" bash -c "! $PB discard pbt-a notarun/x"
check "discard refuses .. "               bash -c "! $PB discard pbt-a .."
check "discard refuses absolute paths"    bash -c "! $PB discard pbt-a /etc"
mkdir -p /mnt/$DISK/backups/pbtest-a-deleted/2020-01-01_000000; echo old > /mnt/$DISK/backups/pbtest-a-deleted/2020-01-01_000000/f
echo mine > /mnt/$DISK/backups/pbtest-a-deleted/my-notes.txt
sed -i 's/^RETENTION_DAYS=.*/RETENTION_DAYS="30"/' $CFG/jobs/pbt-a.cfg
$PB prune pbt-a >/dev/null 2>&1
check "prune removes runs older than retention" test ! -e /mnt/$DISK/backups/pbtest-a-deleted/2020-01-01_000000
check "prune keeps recent runs"          test -d /mnt/$DISK/backups/pbtest-a-deleted/$RUN1
check "status warns about untracked item" bash -c "$PB status pbt-a | grep -q 'not run folders'"
n0=$(ls /tmp/notifications/unread 2>/dev/null | wc -l)
check "reminder text lists the run"      bash -c "$PB remind pbt-a | grep -q 'from 1 runs'"
check "reminder: job notify none sends nothing" test "$(ls /tmp/notifications/unread 2>/dev/null | wc -l)" = "$n0"
$PB empty pbt-a >/dev/null 2>&1
check "empty removes run folders"        test ! -e /mnt/$DISK/backups/pbtest-a-deleted/$RUN1
check "empty keeps untracked items"      test -f /mnt/$DISK/backups/pbtest-a-deleted/my-notes.txt
mkdir -p /mnt/$DISK/backups/pbtest-a-deleted/old-stuff/sub; echo x > /mnt/$DISK/backups/pbtest-a-deleted/old-stuff/sub/f
$PB discard pbt-a my-notes.txt >/dev/null 2>&1
check "discard deletes an untracked file" test ! -e /mnt/$DISK/backups/pbtest-a-deleted/my-notes.txt
check "discard refuses inside untracked"  bash -c "! $PB discard pbt-a old-stuff/sub"
check "deleted-files folder still there"  test -d /mnt/$DISK/backups/pbtest-a-deleted/old-stuff

echo "== delete immediately"
r=$(php_post '{"action":"save-job","JOB":"pbt-c","KEEP_DELETED":"maybe"}'); check "reject bad keep-deleted value" grep -q 'Invalid setting for deleted files' <<<"$r"
check "default keeps deleted files"      grep -q '^KEEP_DELETED="yes"' $CFG/jobs/pbt-c.cfg
r=$(php_post '{"action":"save-job","JOB":"pbt-c","KEEP_DELETED":"no"}'); check "save delete immediately" grep -q '"saved":"pbt-c"' <<<"$r"
check "status says deleted immediately"  bash -c "$PB status pbt-c | grep -q 'deleted immediately'"
rm -f /mnt/$POOL/pbtest-c/Photos/img1.jpg; echo edited > /mnt/$POOL/pbtest-c/Docs/notes.txt
check "dry run says deleted for good"    bash -c "$PB dry-run pbt-c | grep -q 'deleted for good'"
$PB run pbt-c --no-chain >/dev/null 2>&1; idle pbt-c
check "run ok"                           test "$(state pbt-c)" = ok
check "deleted file gone from backup"    test ! -e /mnt/$DISK/backups/pbtest-c/Photos/img1.jpg
check "edited file updated in backup"    grep -q edited /mnt/$DISK/backups/pbtest-c/Docs/notes.txt
check "nothing kept in deleted-files"    test ! -e /mnt/$DISK/backups/pbtest-c-deleted
check "summary says not kept"            grep -q 'old versions not kept' $CFG/state/pbt-c.state

echo "== safety checks"
r=$(php_post "{\"action\":\"save-job\",\"NEW\":\"1\",\"JOB\":\"pbt-e\",\"SRC_POOL\":\"$POOL\",\"SRC_SHARE\":\"pbtest-empty\",\"DEST_DISK\":\"$DISK\",\"SCHEDULE\":\"disabled\",\"JOB_NOTIFY\":\"none\"}")
$PB run pbt-e >/dev/null 2>&1
check "empty source refused"             grep -q 'is empty - refusing' $CFG/state/pbt-e.state
check "empty source: nothing written"    test ! -e /mnt/$DISK/backups/pbtest-empty
( exec 9>$RUN/pbt-a.lock; flock 9; sleep 3 ) & sleep 0.5
check "second run while running refused" bash -c "! $PB run pbt-a"
check "skipped run is logged"            bash -c "tail -3 /var/log/pool-backup.log | grep -q 'not started: pbt-a is already running'"
wait

echo "== backend (page) actions"
j=$(php_get '{"action":"status"}')
check "status JSON lists test jobs"      bash -c "php -r '\$d=json_decode(stream_get_contents(STDIN),true); exit(in_array(\"pbt-a\", array_column(\$d[\"jobs\"],\"name\"))?0:1);' <<<'$j'"
check "shares lists pool folders"        bash -c "php_get() { :; }; cd $INC && php -r '\$_SERVER[\"REQUEST_METHOD\"]=\"GET\"; \$_GET=[\"action\"=>\"shares\",\"pool\"=>\"$POOL\"]; include \"exec.php\";' | grep -q pbtest-a"
check "tree lists the backup"            bash -c "cd $INC && php -r '\$_SERVER[\"REQUEST_METHOD\"]=\"GET\"; \$_GET=[\"action\"=>\"tree\",\"JOB\"=>\"pbt-a\",\"SRC\"=>\"backup\"]; include \"exec.php\";' | grep -q notes.txt"
check "deleted-tree shows untracked"     bash -c "cd $INC && php -r '\$_SERVER[\"REQUEST_METHOD\"]=\"GET\"; \$_GET=[\"action\"=>\"deleted-tree\",\"JOB\"=>\"pbt-a\"]; include \"exec.php\";' | grep -q '\"untracked\":true'"
r=$(php_post '{"action":"discard","JOB":"pbt-a","PATHS":"[\"old-stuff/sub\"]"}'); check "backend refuses paths inside untracked" grep -q 'Only runs' <<<"$r"
r=$(php_post '{"action":"discard","JOB":"pbt-a","PATHS":"[\"old-stuff\"]"}')
check "backend deletes an untracked folder" test ! -e /mnt/$DISK/backups/pbtest-a-deleted/old-stuff
# Drag to reorder: swap pbt-b and pbt-c, leaving every other job where it is.
order=$(php_get '{"action":"status"}' | php -r '$n=array_column(json_decode(stream_get_contents(STDIN),true)["jobs"],"name"); $b=array_search("pbt-b",$n); $c=array_search("pbt-c",$n); [$n[$b],$n[$c]]=[$n[$c],$n[$b]]; echo implode(" ",$n);')
php_post "{\"action\":\"order-jobs\",\"ORDER\":\"$order\"}" >/dev/null
check "order-jobs changes the order"     bash -c "test \$($PB list | awk '{print \$1}' | grep -n -x pbt-c | cut -d: -f1) -lt \$($PB list | awk '{print \$1}' | grep -n -x pbt-b | cut -d: -f1)"
r=$(php_post '{"action":"order-jobs","ORDER":"pbt-a nosuchjob"}'); check "order-jobs refuses unknown jobs" grep -q 'No such job' <<<"$r"
php_post '{"action":"enable-job","JOB":"pbt-c","ENABLED":"no"}' >/dev/null
check "enable-job disables a job"         grep -qx 'ENABLED="no"' $CFG/jobs/pbt-c.cfg
check "enable-job changes nothing else"  grep -q '^LINK_JOB="pbt-a"' $CFG/jobs/pbt-c.cfg
php_post '{"action":"enable-job","JOB":"pbt-c","ENABLED":"yes"}' >/dev/null
check "enable-job enables a job"          grep -qx 'ENABLED="yes"' $CFG/jobs/pbt-c.cfg
r=$(php_post '{"action":"enable-job","JOB":"pbt-c","ENABLED":"maybe"}'); check "enable-job refuses bad values" grep -q 'Invalid enabled' <<<"$r"
r=$(php_post '{"action":"delete-job","JOB":"pbt-a"}'); check "delete refused while jobs link to it" grep -q 'linked to pbt-a' <<<"$r"
r=$(php_post '{"action":"start","JOB":"pbt-a","MODE":"dry-run"}'); idle pbt-a
check "page start (dry run) runs and writes output" grep -q 'Dry run for pbt-a' $RUN/pbt-a.out
