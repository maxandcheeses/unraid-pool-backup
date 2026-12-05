#!/bin/bash
# shellcheck disable=SC2016  # $... in single quotes is PHP code and a test input, on purpose
# Validation parity: the engine (bash) and the page's backend (PHP) must accept and reject exactly the same
# job names, pool/disk names, destinations, share names, folders, schedules, run times, restore paths and mover wait
# hours (see AGENTS.md).
# This feeds both the same inputs, including tricky ones, and fails on any disagreement.
# Needs bash and php only; no root, no Unraid.
set -u
cd "$(dirname "$0")/.." || exit 2
P=source/pool-backup/usr/local/emhttp/plugins/pool-backup
SCRIPT=$P/scripts/pool-backup PHPFILE=$P/include/exec.php
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# The script's validators, taken from the script itself (it can't be sourced: it runs a command on load).
sed -n '/^NAME_PART=/,/^valid_runs()/p' "$SCRIPT" > "$TMP/v.sh"
sed -n '/^valid_restore_path()/,/^}/p' "$SCRIPT" >> "$TMP/v.sh"
if ! grep -q '^valid_runs()' "$TMP/v.sh" || ! grep -q '^valid_restore_path()' "$TMP/v.sh"; then echo "validators not found in $SCRIPT"; exit 2; fi

# kind<TAB>value, one per record, NUL-separated so values can hold newlines.
cases() {
  local k v
  for v in backup photos-2024 a_b a9 "" A abc- -abc "a b" a.b "abc"$'\n' $'\n'abc 12345678901234567890123456789012345678901 \
           1234567890123456789012345678901234567890; do printf 'job\t%s\0' "$v"; done
  for v in cache disk1 media-pool pool_2 user user0 disks rootshare "" "a b" ../x disk1$'\n' "disk 1" users; do printf 'dev\t%s\0' "$v"; done
  for v in disk1 cache user user0 User users "user " user$'\n' disks "" "a b"; do printf 'dest\t%s\0' "$v"; done
  for v in Media "TV Shows" "Bob's" "a(b)+c,d@e" .hidden ..  . "" -x "a/b" "Ünïcode" Media$'\n' "x"$'\t' "[1080p]"; do
    printf 'share\t%s\0' "$v"; done
  for v in backups backups/photos "backups/My Photos (2024)" /abs backups/ /backups a//b a/./b a/../b .. backups$'\n' "" \
           a/b/c/d/e "a/.git"; do printf 'rel\t%s\0' "$v"; done
  for v in disabled "0 3 * * *" "*/15 * * * *" "0 3 * * 1-5" "0 3,15 * * *" "0 3 * *" "0 3 * * * *" "@daily" "0 3 * * mon" \
           "0 3 * * *"$'\n' $'\t'"0 3 * * *" "0  3 * * *" Disabled "0 3 * * *;0 15 * * *" ""; do printf 'cron\t%s\0' "$v"; done
  for v in disabled "0 3 * * *" "0 3 * * *;0 15 * * *" "0 3 * * * ; 0 15 * * *" "0 3 * * *;" ";0 3 * * *" "0 3 * * *;;0 15 * * *" \
           "0 3 * * *;disabled" "disabled;0 3 * * *" "0 3 * * *;banana" "0 3 * * *;0 15 * *" "0 3 * * *"$'\n'"0 15 * * *" \
           "0 3 * * *;0 15 * * *"$'\n' "0 3 * * *|rm -rf /" '0 3 * * *;$(id)' ""; do printf 'runs\t%s\0' "$v"; done
  for v in Photos/a.jpg "Bob's [1080p]/x.mkv" a /etc/passwd ../x a/../b a/./b a//b a/ . .. "a"$'\n'"b" "a b/c d" "-rf"; do
    printf 'restore\t%s\0' "$v"; done
  for v in "" "*.tmp" "*.tmp;cache/" "re:\\.part$" "a b;/x/y/" "a"$'\t'"b" "a"$'\n'"b" "a"$'\r' "Ünï*;[ab]?" "re:(a|b)"; do
    printf 'excl\t%s\0' "$v"; done
  for v in 0 1 6 24 99 100 159 160 168 169 200 1000 00 06 -1 +6 1.5 " 6" "6 " 6$'\n' "" six 6h; do printf 'hours\t%s\0' "$v"; done
}
cases > "$TMP/cases"

# bash answers
(
  # shellcheck disable=SC1091
  . "$TMP/v.sh"
  while IFS= read -r -d '' rec; do
    k=${rec%%$'\t'*} v=${rec#*$'\t'}   # not read's field splitting: it would trim tabs from the value
    case $k in
      job) f=valid_job_name ;; dev) f=valid_dev ;; dest) f=valid_dest ;; share) f=valid_share ;; rel) f=valid_rel ;;
      cron) f=valid_sched ;; runs) f=valid_runs ;; restore) f=valid_restore_path ;; hours) f=valid_mover_hours ;; excl) f=valid_excludes ;;
    esac
    if $f "$v"; then echo 1; else echo 0; fi
  done < "$TMP/cases"
) > "$TMP/bash.out"

# PHP answers, using the backend's own constants and functions (taken from exec.php, which can't be included:
# it handles a request on load).
php -r '
$src = file_get_contents($argv[1]);
preg_match_all("~^(const (NAME_PART|RE_[A-Z]+|RESERVED|USER_DEST) *=.*;)\s*(//.*)?\$~m", $src, $m); eval(implode("\n", $m[1]));
foreach (["valid_rel", "valid_restore_path", "valid_dest"] as $fn) {
  preg_match("/^function $fn\(.*?}\$/ms", $src, $f) or exit("no $fn in exec.php\n"); eval($f[0]);
}
foreach (explode("\0", rtrim(file_get_contents($argv[2]), "\0")) as $rec) {
  [$k, $v] = explode("\t", $rec, 2);
  switch ($k) {
    case "job":     $ok = preg_match(RE_JOB, $v); break;
    case "dev":     $ok = preg_match(RE_DEV, $v) && !in_array($v, RESERVED, true); break;
    case "dest":    $ok = valid_dest($v); break;
    case "share":   $ok = preg_match("/^" . NAME_PART . "\$/D", $v); break;
    case "rel":     $ok = valid_rel($v); break;
    case "cron":    $ok = preg_match(RE_CRON, $v); break;
    case "runs":    $ok = preg_match(RE_RUNS, $v); break;
    case "excl":    $ok = preg_match(RE_EXCLUDE, $v); break;
    case "hours":   $ok = preg_match(RE_HOURS, $v); break;
    case "restore": $ok = $v !== "" && valid_restore_path($v); break;   // "" (top level) is a page-only choice
  }
  echo $ok ? 1 : 0, "\n";
}' "$PHPFILE" "$TMP/cases" > "$TMP/php.out" || { echo "PHP side failed"; exit 2; }

# compare
fail=0 n=0
while IFS= read -r -d '' rec && IFS= read -r b <&3 && IFS= read -r p <&4; do
  n=$((n+1)) k=${rec%%$'\t'*} v=${rec#*$'\t'}
  if [ "$b" != "$p" ]; then
    fail=$((fail+1)); printf '  DIFFER  %-8s %-40q  bash=%s php=%s\n' "$k" "$v" "$b" "$p"
  fi
done < "$TMP/cases" 3< "$TMP/bash.out" 4< "$TMP/php.out"
echo "parity: $n inputs, $fail disagreements"
[ "$fail" = 0 ]
