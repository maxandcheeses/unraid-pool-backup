# AGENTS.md

Guidance for AI coding agents working in this repo: **Pool Backup** (`pool-backup`), an Unraid plugin that
mirrors a share on a pool to a folder on an array disk, another pool or an array-only user share with rsync,
moving deleted and overwritten files into dated folders instead of removing them (or, per job, deleting them). See `README.md` for what it does for users.

## Layout

```
pool-backup.plg          plugin manifest: version, pkgURL, pkgMD5, CHANGES, install/remove scripts
build.sh                 packages source/pool-backup/ into pool-backup-<version>-noarch.txz
source/pool-backup/      files installed onto Unraid, mirroring their target paths
  usr/local/emhttp/plugins/pool-backup/
    PoolBackup.page      Settings -> User Utilities page (Menu="Utilities"); URL is /Settings/PoolBackup
    include/exec.php     JSON backend for the page
    scripts/pool-backup  the engine (bash); linked to /usr/local/sbin/pool-backup by the .plg
    README.md            description shown on Unraid's Plugins page
.claude/agents/release-manager.md   release workflow (version bump, build, tag, GitHub release)
```

Runtime files on the server (not in the repo):

| Path | What |
|---|---|
| `/boot/config/plugins/pool-backup/jobs/<job>.cfg` | one file per job |
| `/boot/config/plugins/pool-backup/state/<job>.state` | last run, written by the script after each run |
| `/boot/config/plugins/pool-backup/pool-backup.cfg` | global settings (notifications) |
| `/boot/config/plugins/pool-backup/pool-backup.cron` | written by `pool-backup apply-schedule`, merged by `update_cron` |
| `/var/run/pool-backup/<job>.lock` | `flock` lock: one run per job; the page reads it to show "running" |
| `/var/run/pool-backup/<job>.out` | output of the last run started from the page |
| `/var/log/pool-backup.log` | the plugin's log (RAM, last 2000 lines); also syslog, tag `pool-backup` |

## How a run works

`pool-backup run <job>`: take the job's lock, `preflight` (settings valid, both mounted, source exists and is
not empty), `make_plan` (rsync `-n --itemize-changes --stats`), stop if deletes + replacements exceed
`MAX_CHANGES` unless `--force`, then `rsync -aHX --delete --mkpath --backup --backup-dir=<deleted>/<date_time>`,
then `prune_runs` (retention), then write the state file and notify. The page starts runs in the background
with `setsid nohup` and polls `status` while any job holds its lock.

Linked jobs (`LINK_MODE`/`LINK_JOB`): right after taking its lock a run starts the jobs linked to it `with`,
and when it ends (ok or `fail_run`) those linked `after` (any result) or `after-ok` (ok only), via
`start_followers`. Each starts detached like a page run (own lock, `<job>.out`), with fd 9 closed so it can't
hold the starter's lock. `POOL_BACKUP_CHAIN` stops a job starting twice in one chain; `link_loop` (script) and
`link_loop()` (PHP) reject loops, and `delete-job` refuses while other jobs link to the job. `--no-chain` skips
all of it. Dry run never starts linked jobs.

## Rules

### Never risk the backup
- Every code path that runs rsync with `--delete` must go through `preflight` first. An empty or unmounted
  source mirrored with `--delete` would empty the backup.
- The deleted-files folder must never be inside the backup folder (rsync `--delete` would remove it), nor the
  other way round. Both writers reject this, and so does `job_problem`.
- Neither folder may start with the share's name (it would join the share; see README).
- A user-share destination (`DEST_DISK="user"`, the backup folder's first folder is the share) must use only the
  array (`shareUseCache="no"` in `/boot/config/shares/<share>.cfg`), checked on save and by `user_dest_problem`
  before every run, which also refuses while any array disk in `disks.ini` is unmounted or a pool has a folder
  with the share's name. Both folders stay in that one share. Restore and discard only need `/mnt/user` mounted.
- Only folders matching `RUN_GLOB` (`YYYY-MM-DD_HHMMSS`) are ever deleted by `prune` or `empty`, and `discard`
  (and the backend's `discard` action) only accepts paths inside such a folder. Untracked items are never deleted.
- Test destructive changes against a throwaway share, never a user's real data.

### Nothing site-specific is hardcoded
No pool, disk, share or path names in code, defaults, examples or CHANGES (README examples use generic
names). Pools come from `/boot/config/pools/*.cfg`; destinations are whatever is mounted under `/mnt`.

### Adding a job setting means touching all of these
1. `JOB_KEYS`, `job_defaults` and `job_problem` in `scripts/pool-backup`.
2. `JOB_DEFAULTS` and validation in the `save-job` action in `include/exec.php`.
3. The editor form and `openEditor()` defaults in `PoolBackup.page`.
4. The jobs table in `README.md`.

### Config file format
`KEY="value"`, one per line. Both the script (`parse_conf`) and PHP (`read_conf`) **parse** it with the same
regex, accepting only known keys. Never `source`/`.` it, and never `eval` it. Values must not contain `"` or
newlines (both writers reject them). Don't switch PHP to `parse_ini_file`. Name validation (`NAME_PART`,
job names, pool/disk names, cron, and run times: `valid_runs` and `RE_RUNS`) must stay identical in the script and
in PHP. `SCHEDULE` holds one or more cron expressions separated by `;` (or `disabled`); `apply-schedule` writes
one cron line per time.

### webGUI / PHP
- Any request that changes something must be a POST carrying `csrf_token` (`$var['csrf_token']`, injected into
  the page). Unraid's `local_prepend.php` rejects POSTs without it, before `exec.php` even runs.
- Keep all CSS scoped under `#pool-backup`, and JS inside the page's IIFE.
- The page has `Markdown="false"`. Keep it. Icon is `clone` (Font Awesome) in both the page and the .plg.

### The .plg must stay valid XML
`build.sh` checks this and fails if it isn't. Never write a literal `<` or `&` in CHANGES text. In inline
scripts, write `&&` as `&amp;&amp;`.

### MD5 and builds
A macOS build has a different MD5 from the release workflow's GNU tar build. For local testing put the local
build's MD5 in `pkgMD5`; for a release, leave `pkgMD5` to the workflow. The `.txz` is gitignored.

## Checks before finishing

```bash
tests/run.sh                     # everything below; needs Docker and node (--static: skip the container)
./build.sh                       # also validates the .plg XML
```

What `tests/run.sh` runs:
- Static: shellcheck (the script, `build.sh`, `tests/`), `php -l` if PHP is installed, the page JavaScript
  (`tests/page.test.js`: syntax, plus the schedule-to-text helpers), and the version check.
- `tests/container.sh` in a disposable privileged Debian container: it installs the plugin's files where
  Unraid has them, fakes a mounted pool and disk and Unraid's `notify`, then runs `tests/smoke.sh`, the
  container-only checks (per-job notifications against the global setting, the notification link, job files
  that try to run commands, run times in cron) and `tests/parity.sh`.
- `tests/parity.sh` feeds the same tricky inputs to the script's validators and PHP's and fails on any
  disagreement. Add cases there when you change a validator. PHP patterns that check a whole value end in
  `$/D`: without `D`, `$` also matches before a final newline.

When you add a feature, add checks to `tests/smoke.sh` (if it works on a real server) or `tests/container.sh`.

## Testing on a real Unraid server

`plugin install <file.plg>` uses a `.txz` already in `/boot/config/plugins/pool-backup/` if its MD5 matches,
so you can test without a release:

```bash
scp pool-backup-<ver>-noarch.txz root@<unraid>:/boot/config/plugins/pool-backup/
scp pool-backup.plg root@<unraid>:/tmp/ && ssh root@<unraid> plugin install /tmp/pool-backup.plg
```

To redeploy the same version: copy the new `.txz`, run
`upgradepkg --reinstall /boot/config/plugins/pool-backup/pool-backup-<ver>-noarch.txz`, and copy the `.plg`
to `/boot/config/plugins/pool-backup.plg` so the MD5 still matches at boot.

Safe checks: `pool-backup list`, `status <job>`, `check <job>`, `dry-run <job>` (changes nothing), and the
backend without a browser, from the plugin's `include/` dir:
`php -r '$_SERVER["REQUEST_METHOD"]="GET"; $_GET=["action"=>"status"]; include "exec.php";'`

`run` and `empty` change data. Use a throwaway test share, and ask before running them against real data.

`tests/smoke.sh <pool> <disk>` (as root on the server) tests the installed plugin end to end with throwaway
data only: `pbtest-*` folders on the pool and disk and `pbt-*` jobs with Notifications: None. It refuses to
start while a job runs or if old test data exists, never runs or edits the user's jobs, and removes everything
it created on exit. Ask the user before running it on their server.
`ssh root@<unraid> 'cat > /tmp/smoke.sh && bash /tmp/smoke.sh <pool> <disk>; rm -f /tmp/smoke.sh' < tests/smoke.sh`

## Git and releases

Dated versions (`YYYY.MM.DD`, then `.1`, `.2`). Follow `.claude/agents/release-manager.md`. Keep `version`
in the `.plg` and `VERSION` in `build.sh` in step; every bump needs a CHANGES entry. Never force-push or
rewrite tags. CI (`ci.yml`) runs `tests/run.sh` and the build; `release.yml` builds
the release `.txz` on a `v*` tag, sets `pkgMD5` on `main` and publishes the GitHub Release.
