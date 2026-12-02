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

echo; echo "container-only: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ] || status=1

echo; echo "######## validation parity"
bash "$REPO/tests/parity.sh" || status=1
exit $status
