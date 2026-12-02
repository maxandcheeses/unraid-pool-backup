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

echo; echo "container-only: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ] || status=1

echo; echo "######## validation parity"
bash "$REPO/tests/parity.sh" || status=1
exit $status
