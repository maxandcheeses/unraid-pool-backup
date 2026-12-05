#!/bin/bash
# shellcheck disable=SC2016  # $... in single quotes is PHP code, on purpose
# Runs inside a disposable Debian container (tests/run.sh starts it): installs the plugin's files from the repo
# where Unraid has them, fakes the parts of Unraid the plugin uses (pool config, mounted pool and disk, the
# notify script), then runs tests/smoke.sh and the container-only checks below. Refuses to run anywhere else.
set -u
[ -f /.dockerenv ] || [ "${POOL_BACKUP_TEST_CONTAINER:-}" = 1 ] || { echo "only for the test container: use tests/run.sh" >&2; exit 2; }
REPO=${1:-/repo}
P=/usr/local/emhttp/plugins/pool-backup
CFG=/boot/config/plugins/pool-backup
PB=$P/scripts/pool-backup

echo "== setting up a fake Unraid"
if ! { apt-get -qq update >/dev/null && apt-get -qq install -y php-cli rsync util-linux procps >/dev/null 2>&1; }; then echo "apt failed"; exit 2; fi
mkdir -p /usr/local/emhttp/plugins /boot/config/pools $CFG/jobs /mnt/testpool /mnt/disk1 /var/run/pool-backup
cp -a "$REPO/source/pool-backup/usr/local/emhttp/plugins/pool-backup" /usr/local/emhttp/plugins/
touch /boot/config/pools/testpool.cfg
if ! { mount -t tmpfs testpool /mnt/testpool && mount -t tmpfs disk1 /mnt/disk1; }; then echo "mount failed (needs --privileged)"; exit 2; fi
# Unraid's notify, faked: records its arguments, one line per notification.
mkdir -p /usr/local/emhttp/webGui/scripts
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> /tmp/notify.log\n' > /usr/local/emhttp/webGui/scripts/notify
chmod +x /usr/local/emhttp/webGui/scripts/notify
printf 'NOTIFY="errors"\nREMIND_LEVEL="alert"\nJOB_ORDER=""\n' > $CFG/pool-backup.cfg

status=0
echo; echo "######## smoke test (same as on a real server)"
bash "$REPO/tests/smoke.sh" testpool disk1 || status=1

echo; echo "######## container-only checks"
PASS=0 FAIL=0
check() { local name=$1; shift; if "$@" >/dev/null 2>&1; then PASS=$((PASS+1)); printf '  PASS  %s\n' "$name"; else FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$name"; fi; }
job()  { printf 'SRC_POOL="testpool"\nSRC_SHARE="%s"\nDEST_DISK="disk1"\nJOB_NOTIFY="%s"\nSCHEDULE="disabled"\nREMIND_SCHEDULE="disabled"\n' "$2" "$3" > "$CFG/jobs/$1.cfg"; }
glob() { sed -i "s/^NOTIFY=.*/NOTIFY=\"$1\"/" $CFG/pool-backup.cfg; }
sent() { : > /tmp/notify.log; "$PB" "$@" >/dev/null 2>&1; sleep 0.5; cat /tmp/notify.log; }   # notify runs detached
mkdir -p /mnt/testpool/ct; echo x > /mnt/testpool/ct/f

echo "== notifications: per-job setting over the global one"
check "global errors, job default: ok run sends nothing"   test -z "$(glob errors; job ct ct default; sent run ct)"
check "global errors, job all: ok run sends 'complete'"    grep -q -- '-i normal -s Pool Backup: ct complete' <<<"$(glob errors; job ct ct all; sent run ct)"
check "global all, job errors: ok run sends nothing"       test -z "$(glob all; job ct ct errors; sent run ct)"
check "global all, job none: failed run sends nothing"     test -z "$(glob all; job ct nosuch none; sent run ct)"
check "global none, job errors: failed run sends alert"    grep -q -- '-i alert -s Pool Backup: ct failed' <<<"$(glob none; job ct nosuch errors; sent run ct)"
check "global none, job default: failed run sends nothing" test -z "$(glob none; job ct nosuch default; sent run ct)"
check "notifications link to the plugin page"              grep -q -- '-l /Settings/PoolBackup$' <<<"$(glob errors; job ct nosuch default; sent run ct)"
mkdir -p /mnt/disk1/backups/ct-deleted/2026-01-01_000000; echo x > /mnt/disk1/backups/ct-deleted/2026-01-01_000000/f
check "reminder, global none, job errors: sent"            grep -q 'deleted files' <<<"$(glob none; job ct ct errors; sent remind ct)"
check "reminder, global errors, job none: not sent"        test -z "$(glob errors; job ct ct none; sent remind ct)"
glob errors

echo "== config files are read as data, never run"
cat > $CFG/jobs/ct.cfg <<'EOF'
SRC_POOL="testpool"
SRC_SHARE="$(touch /tmp/pwned-1)"
DEST_DISK=`touch /tmp/pwned-2`
SCHEDULE="0 3 * * *;$(touch /tmp/pwned-3)"
touch /tmp/pwned-4
EOF
"$PB" check ct >/dev/null 2>&1; "$PB" status ct >/dev/null 2>&1; "$PB" apply-schedule >/dev/null 2>&1; "$PB" run ct >/dev/null 2>&1
(cd $P/include && php -r '$_SERVER["REQUEST_METHOD"]="GET"; $_GET=["action"=>"status"]; include "exec.php";' >/dev/null 2>&1)
check "nothing in a job file was executed"                 bash -c '! ls /tmp/pwned-* 2>/dev/null | grep -q .'
check "a broken job file is reported, not run"             bash -c "$PB check ct 2>&1 | grep -q invalid"
check "a broken job file is left out of cron"              bash -c "! grep -q ' ct' $CFG/pool-backup.cron 2>/dev/null"

echo "== run times"
job ct ct default; sed -i 's/^SCHEDULE=.*/SCHEDULE="0 3 * * *;30 14 * * 1-5"/' $CFG/jobs/ct.cfg; "$PB" apply-schedule >/dev/null
check "one cron line per run time"                         test "$(grep -c ' run ct ' $CFG/pool-backup.cron)" = 2
check "weekday time written as given"                      grep -q '^30 14 \* \* 1-5 .* run ct ' $CFG/pool-backup.cron
rm -f $CFG/jobs/ct.cfg $CFG/state/ct.state; rm -rf /mnt/testpool/ct /mnt/disk1/backups/ct*; "$PB" apply-schedule >/dev/null

echo "== user share destination"
# Fakes: /mnt/user as its own mount, Unraid's share settings (pbbk uses only the array, pbcached uses the pool)
# and disks.ini with one data disk (disk1, mounted) and an empty slot.
mkdir -p /boot/config/shares /var/local/emhttp /mnt/user
mount -t tmpfs user /mnt/user
SH=/boot/config/shares
printf 'shareUseCache="no"\nshareCachePool=""\n' > $SH/pbbk.cfg
printf 'shareUseCache="yes"\nshareCachePool="testpool"\n' > $SH/pbcached.cfg
disks_ini() {  # name:type:status ...
  local d; for d in "$@"; do IFS=: read -r n t st <<<"$d"; printf '["%s"]\nname="%s"\ntype="%s"\nstatus="%s"\n' "$n" "$n" "$t" "$st"; done \
    > /var/local/emhttp/disks.ini
}
DISKS=(disk1:Data:DISK_OK disk2:Data:DISK_NP testpool:Cache:DISK_OK)
disks_ini "${DISKS[@]}"
php_post() { (cd $P/include && php -r '$_SERVER["REQUEST_METHOD"]="POST"; $_POST=json_decode($argv[1],true); include "exec.php";' "$1"); }
php_get()  { (cd $P/include && php -r '$_SERVER["REQUEST_METHOD"]="GET"; $_GET=json_decode($argv[1],true); include "exec.php";' "$1"); }
usave() {  # new dest_path deleted_path
  php_post "{\"action\":\"save-job\",\"NEW\":\"$1\",\"JOB\":\"ct\",\"ENABLED\":\"yes\",\"SRC_POOL\":\"testpool\",\"SRC_SHARE\":\"ct\",\"DEST_DISK\":\"user\",\"DEST_PATH\":\"$2\",\"DELETED_PATH\":\"$3\",\"SCHEDULE\":\"disabled\",\"RETENTION_DAYS\":\"0\",\"REMIND_SCHEDULE\":\"disabled\",\"MAX_CHANGES\":\"0\",\"LINK_MODE\":\"none\",\"LINK_JOB\":\"\",\"JOB_NOTIFY\":\"none\"}"
}
# shellcheck disable=SC2329  # called through check
ufails() { "$PB" run ct >/dev/null 2>&1; grep -q 'LAST_RESULT="failed"' "$CFG/state/ct.state" && grep -q -- "$1" "$CFG/state/ct.state"; }
setkey() { sed -i "s|^$1=.*|$1=\"$2\"|" $CFG/jobs/ct.cfg; }
mkdir -p /mnt/testpool/ct/Docs; echo one > /mnt/testpool/ct/Docs/a.txt; echo two > /mnt/testpool/ct/Docs/b.txt
check "save: share itself as the backup folder refused"    grep -q 'must be a folder inside the share' <<<"$(usave 1 pbbk '')"
check "save: share that uses a pool refused"              grep -q "pbcached isn't one" <<<"$(usave 1 pbcached/ct '')"
check "save: share that doesn't exist refused"            grep -q 'create it under Shares' <<<"$(usave 1 nosuch/ct '')"
check "save: deleted-files folder in another share refused" grep -q 'same user share' <<<"$(usave 1 pbbk/ct pbcached/ct-deleted)"
check "save: array-only share accepted"                   grep -q '"saved":"ct"' <<<"$(usave 1 pbbk/ct '')"
check "status lists only array-only shares"               grep -q '"arrayShares":\["pbbk"\]' <<<"$(php_get '{"action":"status"}')"
check "check ok"                                          "$PB" check ct
"$PB" run ct >/dev/null 2>&1
check "run writes into the user share"                    test -f /mnt/user/pbbk/ct/Docs/a.txt -a -f /mnt/user/pbbk/ct/Docs/b.txt
rm /mnt/testpool/ct/Docs/b.txt; "$PB" run ct >/dev/null 2>&1
URUN=$(find /mnt/user/pbbk/ct-deleted -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null | head -1)
check "deleted file moved to a run in the same share"     test -n "$URUN" -a -f "/mnt/user/pbbk/ct-deleted/$URUN/Docs/b.txt"
"$PB" restore ct "$URUN" Docs/b.txt >/dev/null 2>&1
check "restore from the user share"                       test -f /mnt/testpool/ct/Docs/b.txt
setkey DEST_PATH pbbk
check "script: share itself as the backup folder refused" bash -c "$PB check ct 2>&1 | grep -q 'must be a folder inside the share'"
setkey DEST_PATH pbbk/ct; setkey DELETED_PATH other/ct-deleted
check "script: deleted-files folder in another share refused" bash -c "$PB check ct 2>&1 | grep -q 'same user share'"
setkey DELETED_PATH ""
echo three > /mnt/testpool/ct/Docs/c.txt   # every refused run below must leave the backup without it
sed -i 's/^shareUseCache=.*/shareUseCache="yes"/' $SH/pbbk.cfg
check "run refused: share now uses a pool"                ufails "use only the array"
check "page warns: share now uses a pool"                 grep -q '"destWarning":"The pbbk share' <<<"$(php_get '{"action":"status"}')"
sed -i 's/^shareUseCache=.*/shareUseCache="no"/' $SH/pbbk.cfg
mv $SH/pbbk.cfg $SH/pbbk.off
check "run refused: share settings missing"               ufails "there is no pbbk share"
mv $SH/pbbk.off $SH/pbbk.cfg
mkdir /mnt/testpool/pbbk
check "run refused: share also has a folder on a pool"    ufails "folder on the pool testpool"
rmdir /mnt/testpool/pbbk
disks_ini "${DISKS[@]}" disk3:Data:DISK_NP_DSBL
check "run refused: an array disk is not mounted"         ufails "array disk disk3 is not mounted"
disks_ini "${DISKS[@]}"
check "refused runs wrote nothing"                        test ! -e /mnt/user/pbbk/ct/Docs/c.txt
umount /mnt/user
check "run refused: user shares not mounted"              ufails "user shares are not mounted"
check "nothing written while unmounted"                   test ! -e /mnt/user/pbbk
mount -t tmpfs user /mnt/user
"$PB" run ct >/dev/null 2>&1
check "run ok again once everything is back"              test -f /mnt/user/pbbk/ct/Docs/c.txt
rm -f $CFG/jobs/ct.cfg $CFG/state/ct.state $SH/pbbk.cfg $SH/pbcached.cfg; rm -rf /mnt/testpool/ct; umount /mnt/user
"$PB" apply-schedule >/dev/null

echo "== the mover"
# A fake mover: a process whose command line ends in /mover, with its pid in Unraid's pid file.
mkdir -p /tmp/fakemover; printf 'sleep "$1"\n' > /tmp/fakemover/mover
mover_start() { bash /tmp/fakemover/mover "$1" & echo $! > /var/run/mover.pid; }
mover_stop()  { kill "$(cat /var/run/mover.pid)" 2>/dev/null; rm -f /var/run/mover.pid; wait 2>/dev/null; }
mkdir -p /mnt/testpool/ct; echo x > /mnt/testpool/ct/f
job ct ct none
mover_start 3
check "run waits for the mover, then runs"                 bash -c "POOL_BACKUP_MOVER_POLL=1 POOL_BACKUP_MOVER_WAIT=30 $PB run ct && test -f /mnt/disk1/backups/ct/f"
check "the wait is logged"                                 grep -q 'the mover is running: waiting' /var/log/pool-backup.log
check "the end of the wait is logged"                      grep -q 'the mover has finished' /var/log/pool-backup.log
mover_stop
echo y > /mnt/testpool/ct/g
mover_start 60
( POOL_BACKUP_MOVER_POLL=1 POOL_BACKUP_MOVER_WAIT=4 "$PB" run ct >/dev/null 2>&1 ) & sleep 1.5
check "page shows the job waiting for the mover"           grep -q '"waiting":true' <<<"$(php_get '{"action":"status"}')"
check "page shows the mover running"                       grep -q '"moverRunning":true' <<<"$(php_get '{"action":"status"}')"
check "status says the mover runs"                         bash -c "$PB status ct | grep -q 'mover:    running'"
wait $!
check "gives up when the mover runs too long"              grep -q 'mover was still running' $CFG/state/ct.state
check "nothing copied while waiting"                       test ! -e /mnt/disk1/backups/ct/g
check "wait flag removed"                                  test ! -e /var/run/pool-backup/ct.mover-wait
check "cancel refuses a job that isn't running"            bash -c "$PB cancel ct 2>&1 | grep -q 'not running'"
( POOL_BACKUP_MOVER_POLL=1 POOL_BACKUP_MOVER_WAIT=60 "$PB" run ct >/dev/null 2>&1 ) & cpid=$!; sleep 1.5
check "page says a run can be cancelled"                   grep -q '"doing":"run"' <<<"$(php_get '{"action":"status"}')"
# shellcheck disable=SC2329  # called through check
cancel_job() { php_post '{"action":"cancel","JOB":"ct"}' | grep -q '"ok":true'; }
SECONDS=0
check "cancel from the page"                               cancel_job
wait $cpid
check "the run stopped at once"                            test "$SECONDS" -lt 8
check "cancelled run marked failed"                        grep -q 'LAST_SUMMARY="cancelled by the user"' $CFG/state/ct.state
check "the cancel is logged"                               grep -q 'cancelled: run stopped by the user' /var/log/pool-backup.log
check "lock free after cancel"                             flock -n /var/run/pool-backup/ct.lock true
check "no wait flag or pid file left"                      test ! -e /var/run/pool-backup/ct.mover-wait -a ! -e /var/run/pool-backup/ct.pid
mover_stop
sed -i '/^MOVER_WAIT_/d' $CFG/pool-backup.cfg
mover_start 60
printf 'MOVER_WAIT_ON="yes"\nMOVER_WAIT_HOURS="0"\n' >> $CFG/pool-backup.cfg
echo z > /mnt/testpool/ct/h
check "wait 0 hours: run doesn't start while the mover runs" bash -c "! $PB run ct"
check "wait 0 hours: says it is set not to wait"           grep -q 'set not to wait' $CFG/state/ct.state
check "wait 0 hours: nothing copied"                       test ! -e /mnt/disk1/backups/ct/h
check "wait 0 hours: no wait flag left"                    test ! -e /var/run/pool-backup/ct.mover-wait
check "wait 0 hours: status says so"                       bash -c "$PB status ct | grep -q 'does not start'"
sed -i 's/^MOVER_WAIT_ON=.*/MOVER_WAIT_ON="no"/' $CFG/pool-backup.cfg
check "waiting off: runs while the mover runs"             bash -c "$PB run ct && test -f /mnt/disk1/backups/ct/h"
check "waiting off: status says runs ignore the mover"     bash -c "$PB status ct | grep -q 'ignore the mover'"
sed -i 's/^MOVER_WAIT_ON=.*/MOVER_WAIT_ON="yes"/; s/^MOVER_WAIT_HOURS=.*/MOVER_WAIT_HOURS="banana"/' $CFG/pool-backup.cfg
check "invalid hours fall back to 6"                       bash -c "$PB status ct | grep -q 'at most 6 hours'"
mover_stop
sed -i '/^MOVER_WAIT_/d' $CFG/pool-backup.cfg
# shellcheck disable=SC2329  # called through check
mover_saved() {
  php_post '{"action":"save-global","NOTIFY":"errors","REMIND_LEVEL":"alert","MOVER_WAIT_ON":"no","MOVER_WAIT_HOURS":"12"}' >/dev/null
  grep -qx 'MOVER_WAIT_ON="no"' "$CFG/pool-backup.cfg" && grep -qx 'MOVER_WAIT_HOURS="12"' "$CFG/pool-backup.cfg"
}
# shellcheck disable=SC2329
mover_rejected() { php_post '{"action":"save-global","MOVER_WAIT_HOURS":"169"}' | grep -q 'whole hours' && grep -qx 'MOVER_WAIT_HOURS="12"' "$CFG/pool-backup.cfg"; }
check "page saves the mover setting"                       mover_saved
check "page rejects invalid mover hours"                   mover_rejected
sed -i '/^MOVER_WAIT_/d' $CFG/pool-backup.cfg
php_post '{"action":"enable-job","JOB":"ct","ENABLED":"no"}' >/dev/null
check "page disables a job (Disable in the menu)"          grep -qx 'ENABLED="no"' $CFG/jobs/ct.cfg
r=$(php_post '{"action":"start","JOB":"ct","MODE":"run"}'); check "page won't run a disabled job" grep -q 'ct is disabled' <<<"$r"
php_post '{"action":"enable-job","JOB":"ct","ENABLED":"yes"}' >/dev/null
check "page enables a job (Enable in the menu)"             grep -qx 'ENABLED="yes"' $CFG/jobs/ct.cfg
r=$(php_post '{"action":"order-jobs","ORDER":"ct nosuch"}'); check "page refuses an order with an unknown job" grep -q 'No such job: nosuch' <<<"$r"
php_post '{"action":"order-jobs","ORDER":"ct"}' >/dev/null
check "page saves the order of dragged cards"              grep -qx 'JOB_ORDER="ct"' $CFG/pool-backup.cfg
sleep 30 & echo $! > /var/run/mover.pid   # a stale pid file: the process isn't a mover
check "a stale pid file doesn't make a run wait"           bash -c "POOL_BACKUP_MOVER_WAIT=1 $PB run ct && test -f /mnt/disk1/backups/ct/g"
kill %% 2>/dev/null; rm -f /var/run/mover.pid; wait 2>/dev/null
SH=/boot/config/shares
printf 'shareUseCache="yes"\nshareCachePool="testpool"\nshareCachePool2=""\n' > $SH/ct.cfg
check "share moved off the pool: check warns"              bash -c "$PB check ct | grep -q '^warning: the mover moves the ct share.s files from testpool to the array'"
check "share moved off the pool: page warns"               grep -q '"warnings":\["the mover moves the ct share' <<<"$(php_get '{"action":"status"}')"
check "share moved off the pool: run still runs (kept)"    "$PB" run ct
sed -i 's/^KEEP_DELETED=.*//' $CFG/jobs/ct.cfg; echo 'KEEP_DELETED="no"' >> $CFG/jobs/ct.cfg
check "share moved off the pool: delete immediately refused" bash -c "! $PB run ct && grep -q 'removed from the backup for good' $CFG/state/ct.state"
check "share moved off the pool: dry run refused too"      bash -c "$PB dry-run ct 2>&1 | grep -q 'cannot run'"
printf 'shareUseCache="prefer"\nshareCachePool="otherpool"\nshareCachePool2="testpool"\n' > $SH/ct.cfg
check "prefer from this pool as secondary: refused"        bash -c "! $PB run ct && grep -q 'from testpool to otherpool' $CFG/state/ct.state"
printf 'shareUseCache="yes"\nshareCachePool="otherpool"\n' > $SH/ct.cfg
check "mover uses another pool: no warning, runs"          bash -c "$PB run ct && ! $PB check ct | grep -q warning"
printf 'shareUseCache="prefer"\nshareCachePool="testpool"\nshareCachePool2=""\n' > $SH/ct.cfg
check "mover moves files onto the pool: runs"              "$PB" run ct
rm -f $SH/ct.cfg
printf 'shareUserEmptying="disk3,disk1"\n' > /boot/config/share.cfg
check "destination disk being emptied: refused"            bash -c "! $PB run ct && grep -q 'set to empty disk1' $CFG/state/ct.state"
printf 'shareUserEmptying="disk11"\n' > /boot/config/share.cfg
check "another disk being emptied: runs"                   "$PB" run ct
rm -f /boot/config/share.cfg $CFG/jobs/ct.cfg $CFG/state/ct.state; rm -rf /mnt/testpool/ct /mnt/disk1/backups/ct*; "$PB" apply-schedule >/dev/null

echo "== leaving files out"
B=/mnt/disk1/backups/ct
mkdir -p /mnt/testpool/ct/keep /mnt/testpool/ct/cache /mnt/testpool/ct/sub/cache /mnt/testpool/ct/.hid
for f in keep/a.txt x.tmp cache/c sub/cache/d sub/e.part .hid/h .dot 'w[1].part' 'w[1].txt' 'sp ace.txt'; do echo "$f" > "/mnt/testpool/ct/$f"; done
job ct ct none
printf 'EXCLUDE="*.tmp; cache/ ;re:\\.part$"\nEXCLUDE_HIDDEN="yes"\n' >> $CFG/jobs/ct.cfg
check "check accepts the patterns"                         "$PB" check ct
check "dry run names what is left out"                     bash -c "$PB dry-run ct | grep -q '^  leave out: hidden files and folders, \*.tmp, cache/, re:'"
"$PB" run ct >/dev/null 2>&1
check "files not matching are copied"                      test -f $B/keep/a.txt -a -f "$B/w[1].txt" -a -f "$B/sp ace.txt"
check "wildcard *.tmp left out"                            test ! -e $B/x.tmp
check "folder pattern cache/ left out at any depth"        test ! -e $B/cache -a ! -e $B/sub/cache
check "regex left out"                                     test ! -e $B/sub/e.part
check "regex match with [ ] in its name left out"          test ! -e "$B/w[1].part"
check "hidden files and folders left out"                  test ! -e $B/.hid -a ! -e $B/.dot
echo old > $B/old.tmp; echo old > $B/only-here.part
"$PB" run ct >/dev/null 2>&1
check "excluded files already in the backup stay"          test -f $B/old.tmp -a -f $B/only-here.part
check "and are not moved to the deleted-files folder"      test -z "$(find /mnt/disk1/backups/ct-deleted -name old.tmp 2>/dev/null)"
check "status shows the patterns"                          bash -c "$PB status ct | grep -q 'leaves out: hidden files and folders'"
check "no filter file left behind"                         test ! -e /var/run/pool-backup/ct.filter
sed -i 's/^EXCLUDE=.*/EXCLUDE="re:("/' $CFG/jobs/ct.cfg
check "invalid regex: check fails"                         bash -c "! $PB check ct"
check "invalid regex: run refused"                         bash -c "! $PB run ct"
r=$(php_post '{"action":"save-job","JOB":"ct","EXCLUDE":"re:("}'); check "page rejects an invalid regex" grep -q 'invalid regular expression' <<<"$r"
r=$(php_post '{"action":"save-job","JOB":"ct","EXCLUDE":" *.tmp ; ;cache/;*.tmp","EXCLUDE_HIDDEN":"no","KEEP_IN_SHARE":"no"}')
check "page saves patterns tidied"                         grep -qx 'EXCLUDE="\*.tmp;cache/"' $CFG/jobs/ct.cfg
r=$(php_post '{"action":"save-job","JOB":"ct","EXCLUDE_HIDDEN":"maybe"}'); check "page rejects a bad hidden setting" grep -q 'Invalid setting for hidden' <<<"$r"
rm -f $CFG/jobs/ct.cfg $CFG/state/ct.state; rm -rf /mnt/testpool/ct /mnt/disk1/backups/ct*

echo "== keeping files still in the share"
mkdir -p /mnt/user /mnt/testpool/ct; mount -t tmpfs user /mnt/user; mkdir -p /mnt/user/ct
echo 1 > /mnt/testpool/ct/moved; echo 2 > /mnt/testpool/ct/gone; echo 3 > /mnt/testpool/ct/stays
job ct ct none; echo 'KEEP_IN_SHARE="yes"' >> $CFG/jobs/ct.cfg
"$PB" run ct >/dev/null 2>&1
mv /mnt/testpool/ct/moved /mnt/user/ct/moved; rm /mnt/testpool/ct/gone   # "moved" now lives elsewhere in the share
check "dry run counts the kept file"                       bash -c "$PB dry-run ct | grep -q '^  remove: *1 item'"
check "dry run lists the kept file"                        bash -c "$PB dry-run ct | grep -A1 '^Gone from the pool but still in the share, kept in the backup (1):' | grep -qx '  moved'"
check "dry run lists the removed file"                     bash -c "$PB dry-run ct | grep -A1 '^Gone from the pool, removed from the backup' | grep -qx '  gone'"
"$PB" run ct >/dev/null 2>&1
check "file still in the share stays in the backup"        test -f $B/moved
check "file gone from the share leaves the backup"         test ! -e $B/gone
check "summary counts it as kept"                          grep -q '1 kept (still in the share)' $CFG/state/ct.state
printf 'shareUseCache="yes"\nshareCachePool="testpool"\nshareCachePool2=""\n' > /boot/config/shares/ct.cfg
sed -i 's/^KEEP_DELETED=.*//' $CFG/jobs/ct.cfg; echo 'KEEP_DELETED="no"' >> $CFG/jobs/ct.cfg
check "delete immediately + mover moves files: allowed when kept" "$PB" run ct
check "and no mover warning"                               bash -c "! $PB check ct | grep -q warning"
check "restore --to the backup via user shares refused"    bash -c "$PB restore ct backup --to user/backups/ct/x 2>&1 | grep -q 'inside the job.s backup'"
check "restore --to a user share folder works"             bash -c "$PB restore ct backup --to user/ct/restored stays && test -f /mnt/user/ct/restored/stays"
mkdir -p $B/many; for i in $(seq 1 150); do echo "$i" > "$B/many/f$i"; done
check "restore of over 100 files finishes and logs"         bash -c "$PB restore ct backup --to user/ct/restored many > /tmp/pb-many && grep -qx '... and 50 more' /tmp/pb-many && tail -n 1 /var/log/pool-backup.log | grep -q 'restored 150 of 150'"
umount /mnt/user
check "refused while user shares are not mounted"          bash -c "! $PB run ct && grep -q 'user shares are not mounted' $CFG/state/ct.state"
rm -f /boot/config/shares/ct.cfg $CFG/jobs/ct.cfg $CFG/state/ct.state; rm -rf /mnt/testpool/ct /mnt/disk1/backups/ct* /mnt/user

echo "== restore progress"
# rsync_progress, taken from the script, fed rsync --info=progress2 --itemize-changes output (split on \r).
eval "$(sed -n '/^progress_bytes() {/,/^}/p; /^rsync_progress() {/,/^}/p' $PB)"
pf=/tmp/pb-progress
printf '>f+++++++++ a.txt\r     1,048,576  25%%   10.00MB/s    0:00:03 (xfr#1, to-chk=3/4)\r     4,194,304 100%%   12.50MB/s    0:00:00 (xfr#4, to-chk=0/4)\n>f+++++++++ b c.txt\n' \
  | tr '\r' '\n' | rsync_progress $pf restore 4194304 4 > /tmp/pb-items
check "progress: last line written"                        test "$(head -n 1 $pf)" = 'restore 100 4194304 4194304 12.50MB/s - 4 4'
check "progress: the item it is on"                        test "$(sed -n 2p $pf)" = 'b c.txt'
check "progress: restore file lines pass through"          test "$(grep -c '^>f' /tmp/pb-items)" = 2
check "progress: progress lines don't"                     bash -c "! grep -q 'MB/s' /tmp/pb-items"
printf '>f+++++++++ a.txt\n  1,000  1%%  1.00MB/s  0:09:00 (xfr#1, to-chk=9/10)\n*deleting   old.txt\n' | rsync_progress $pf backup 100000 10 > /tmp/pb-items
check "progress: percent of what the plan copies"          test "$(head -n 1 $pf | cut -d' ' -f1-4)" = 'backup 1 1000 100000'
check "progress: backup item lines stay out of the output" test ! -s /tmp/pb-items
check "progress: a removal is named"                       test "$(sed -n 2p $pf)" = 'removing old.txt'
# rsync 3.5 adds B to the byte count (seen on Unraid 7); -h prints units
printf ' 20,057,539,326B   0%%    188MB/s    0:01:46 (xfr#113, to-chk=4880/5177)\n' | rsync_progress $pf backup 40115078652 3401 > /tmp/pb-items
check "progress: byte count with a B"                      test "$(head -n 1 $pf | cut -d' ' -f1-4,7,8)" = 'backup 50 20057539326 40115078652 113 3401'
check "progress: such lines stay out of the output"        test ! -s /tmp/pb-items
printf '          1.50G  10%%   10.00MB/s    0:00:03\n' | rsync_progress $pf backup 3000000000 2 > /tmp/pb-items
check "progress: human-readable byte count"                test "$(head -n 1 $pf | cut -d' ' -f2,3)" = '50 1500000000'
printf 'restore 40 400 1000 1.00MB/s 0:01:05 2 5\nsub/a file.txt\n' > $pf
check "page reads the progress file"                       bash -c "cp $pf /var/run/pool-backup/pbprog.progress; cd $P/include && php -r '\$s=file_get_contents(\"exec.php\"); preg_match(\"/^function job_progress.*?^}/ms\", \$s, \$m); define(\"RUN_DIR\",\"/var/run/pool-backup\"); eval(\$m[0]); \$p=job_progress(\"pbprog\"); exit(\$p[\"pct\"]===40 && \$p[\"totalBytes\"]===1000 && \$p[\"eta\"]===\"0:01:05\" && \$p[\"current\"]===\"sub/a file.txt\" ? 0 : 1);'"
rm -f $pf /tmp/pb-items /var/run/pool-backup/pbprog.progress

echo "== dry run lists every change"
mkdir -p /mnt/testpool/ct; for i in $(seq 1 120); do echo "$i" > "/mnt/testpool/ct/file$i"; done
job ct ct none
check "dry run lists 50 new files"                         test "$("$PB" dry-run ct | grep -c '^  file[0-9]*$')" = 50
check "dry run says how many more"                         bash -c "$PB dry-run ct | grep -qx '  ... and 70 more'"
check "dry run counts new files"                           bash -c "$PB dry-run ct | grep -q '^  back up: *120 new file'"
"$PB" dry-run ct --all > /var/run/pool-backup/ct.out 2>&1
check "dry run --all lists all 120 new files"              test "$(grep -c '^  file[0-9]*$' /var/run/pool-backup/ct.out)" = 120
check "dry run titles the list with its count"             grep -qx 'New files to back up (120):' /var/run/pool-backup/ct.out
check "dry run refuses unknown options"                    bash -c "! $PB dry-run ct --bogus"
outj() { php_get '{"action":"status"}' | php -r '$d=json_decode(stream_get_contents(STDIN),true); foreach($d["jobs"] as $j) if($j["name"]==="ct") echo json_encode([$j["outputMore"], substr_count($j["output"], "\n")]);'; }
check "status sends only the end of the output"            test "$(outj)" = '[true,79]'
# shellcheck disable=SC2329  # called through check
fullout() { php_get '{"action":"output","JOB":"ct"}' | php -r '$d=json_decode(stream_get_contents(STDIN),true); exit(preg_match_all("/^  file[0-9]+$/m", $d["output"]) === 120 && !$d["truncated"] ? 0 : 1);'; }
check "output action returns all of it"                    fullout
check "output action refuses a bad job name"               bash -c "php_get() { :; }; cd $P/include && php -r '\$_SERVER[\"REQUEST_METHOD\"]=\"GET\"; \$_GET=[\"action\"=>\"output\",\"JOB\"=>\"../x\"]; include \"exec.php\";' | grep -q 'No such job'"
rm -f $CFG/jobs/ct.cfg /var/run/pool-backup/ct.out; rm -rf /mnt/testpool/ct

echo; echo "container-only: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ] || status=1

echo; echo "######## validation parity"
bash "$REPO/tests/parity.sh" || status=1
exit $status
