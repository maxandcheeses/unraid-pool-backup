# Pool Backup for Unraid

Back up a share that lives on a pool (an SSD or NVMe pool, say) to a folder on an array disk, where parity
protects it, to another pool, or to a user share that uses only the array, so a large backup can span several
disks. Each job runs on a schedule and makes the backup an exact copy of the share.

Files deleted or overwritten on the pool are not removed from the backup. They are moved into a dated folder,
`<deleted-files folder>/YYYY-MM-DD_HHMMSS/`, so an accidental delete can be undone. Those run folders can be
deleted automatically after a number of days, and a reminder can be sent while there is anything to review.
A job can instead delete them immediately, for a plain mirror.

## Install

Plugins → Install Plugin, and paste:

```
https://raw.githubusercontent.com/maxandcheeses/unraid-pool-backup/main/pool-backup.plg
```

Then open **Settings → User Utilities → Pool Backup** and add a job.

## Jobs

One job backs up one share. A pool with three shares needs three jobs, and each can go to a different disk.
Drag a job by its grip (☰), or focus the grip and press Up or Down, to change the order jobs are listed in
(`pool-backup list` uses it too). The ⋮ menu on a job has Dry run, Edit, Duplicate, Disable / Enable, Show output,
Empty deleted files and Delete job. Edit opens the settings right under the job's card; Save stays off until
something changes. Less used settings (change limit, files moved off the pool, notifications) are under
**Advanced**, which opens by itself when one of them isn't the default.

| Setting | Default | What it does |
|---|---|---|
| Job name | (none) | Lowercase letters, digits, `-` and `_`. Fixed once created. |
| Enabled | Yes | No disables the job: its schedule and linked jobs don't start it, and Run now is off. Dry run and Restore still work, and so does `pool-backup run` on the command line. |
| Source pool / Share | (none) | The share to back up: a top-level folder of the pool, `/mnt/<pool>/<share>`. |
| Back up to | (none) | A mounted array disk, another pool, or **User share (array only)**. See [Backing up to a user share](#backing-up-to-a-user-share). |
| Backup folder | `backups/<share>` | Relative to the destination: `/mnt/<disk>/backups/<share>`. For a user share, the first folder is the share: `/mnt/user/backups/<share>`. |
| Deleted and overwritten files | Move to the deleted-files folder | **Delete immediately** makes the job a plain mirror: what is deleted or overwritten on the pool is removed from the backup for good at the next run, and can't be restored. The change limit is then the only brake on a mass delete. Runs already kept stay until emptied or auto-deleted. |
| Deleted-files folder | `<backup folder>-deleted` | Where deleted and overwritten files are moved, one dated folder per run. |
| Leave out | (nothing) | Files and folders not to back up, one pattern per line. See [Leaving files out](#leaving-files-out). **Hidden files and folders** leaves out every name starting with `.`. |
| Files moved off the pool | Off | **Keep files still in the share**: a file that is gone from the pool but still in the user share (the mover moved it to the array, or it is on another disk) stays in the backup instead of counting as deleted. Needs the array started. |
| Run | Daily 03:00 | Disabled, or one or more times: daily, weekly or a cron expression each. **Add another time** adds a row. A time that comes round while the previous run is still going is skipped (and logged). |
| Also run | Only on its own schedule | Link the job to another job: run it after that job finishes, after it succeeds (in sequence), or at the same time (in parallel). See [Linked jobs](#linked-jobs). |
| Change limit | 200 | A run that would delete or replace more files than this stops and notifies you. 0 = no limit. |
| Auto-delete after | 0 (never) | Run folders older than this many days are removed after each run. |
| Reminder | Monthly, day 1, 09:00 | Notifies you while the deleted-files folder has anything in it. |
| Notifications | Use the global setting | This job's own choice of errors only, errors and completed runs, or none. Covers its runs, restores and reminders. |

## Leaving files out

Each line of **Leave out** is one pattern, matched against paths inside the share:

| Pattern | Leaves out |
|---|---|
| `*.tmp` | every file or folder whose name ends in `.tmp`, at any depth |
| `cache/` | every folder named `cache` (a trailing `/` matches folders only) |
| `/Downloads/incomplete` | only that path, from the top of the share (a leading `/` anchors it) |
| `Photos/**/thumbs` | `thumbs` anywhere below `Photos` (`**` matches across folders, `*` within one name, `?` one character, `[abc]` one of them) |
| `re:\.(part\|crdownload)$` | `re:` then a regular expression (extended, like `grep -E`) matched against the whole path inside the share, e.g. `Movies/a.part` |

Patterns can't contain `;`. Files left out that are already in the backup stay there: they are never deleted
or moved to the deleted-files folder because of a pattern. A dry run lists what a run would do with the
patterns applied, and `pool-backup status <job>` shows them.

With **Keep files still in the share** on, a run checks each file it would remove from the backup: if
`/mnt/user/<share>/<path>` still exists (on the array or another pool), it is kept and the run's summary counts
it as kept. This also lets a **Delete immediately** job back up a share whose files the mover moves off the pool.

## Dry run

**Dry run** changes nothing. It shows what a run would do, first as counts and then as lists of paths:

- **New files to back up**: on the pool, not yet in the backup.
- **Changed files to update**: in both places but different. The old version is moved to the deleted-files folder
  (or deleted, if the job deletes immediately).
- **Gone from the pool, removed from the backup**: in the backup, no longer on the pool. They are moved to the
  deleted-files folder (or deleted).
- **Gone from the pool but still in the share, kept in the backup**: only with *Keep files still in the share*.

The page shows the first 50 items of each list; **Show all** shows the rest.

## Linked jobs

Jobs on their own schedules run independently: two jobs set for the same time run in parallel. To control
the order instead, set **Also run** on a job to link it to another one:

| Also run | The job starts |
|---|---|
| After another job finishes | when the other job's run ends, whether it succeeded or failed (in sequence) |
| After another job succeeds | when the other job's run ends, only if it succeeded (in sequence) |
| At the same time as another job | when the other job starts, and runs alongside it (in parallel) |

The link applies whenever the other job runs: from its schedule, Run now or Run with Force (not Dry run).
The linked job's own schedule still applies too; set its **Run** to Disabled to run it only through the link.
Links can be chained (`b` after `a`, `c` after `b`), and several jobs can be linked to one. A linked job
that is disabled (Enabled = No) or already running is skipped, and the log says so. Each job keeps its own
safety checks, change limit, result and notifications. Links can't form a loop, and a job can't be deleted
while others are linked to it. `pool-backup run <job> --no-chain` runs a job without starting its linked jobs.

The backup and deleted-files folders can't start with the share's own name: a top-level folder called
`animation` on the destination disk would become part of the `animation` share, and files deleted from the
pool would keep showing up in it.

## Backing up to a user share

Choose **User share (array only)** under **Back up to** to let a backup span several array disks: the share's
own settings (included disks, allocation method, split level) decide which disk each file goes on. The first
folder of the backup folder names the share, so the default `backups/<share>` goes into the `backups` share.

- The share must already exist and use only the array: **Primary storage: Array**, no secondary storage. A
  share that uses a pool could put the backup on that pool, or on the very pool it backs up, so the job can't
  be saved, and a run stops if the share's settings change later.
- The backup folder must be a folder inside the share (`backups/<share>`, not just `backups`), and the
  deleted-files folder must be in the same share.
- A run also stops if any array disk is not mounted, or if a pool has a folder with the share's name. With a
  disk missing, its files would look deleted from the backup and be copied again onto the other disks.
  Restoring still works while a disk is missing.

## Safety checks

Before each run:

- the pool and the destination are mounted (for a user share, also the checks above);
- the share exists on the pool and is not empty (an empty or missing share would otherwise empty the backup);
- a dry run counts what would be deleted or replaced, and the run stops if that is over the job's limit.
  **Run with Force** on the settings page (or `pool-backup run <job> --force`) runs once without the limit.

### Unraid's mover

- If the mover is running when a run starts, the run waits for it to finish (the page shows **waiting for
  the mover**), checking every minute for up to 6 hours, then gives up with a notification. It checks again
  just before copying. A mover that starts while files are already being copied is not detected.
  **Wait for the mover** (Settings, Mover) sets how long: 0 hours means a run doesn't wait and doesn't
  start while the mover runs; No means runs ignore the mover and copy while it moves files.
- If the share's settings make the mover move its files off the pool (secondary storage, with the pool as
  primary and mover action from it), each moved file looks deleted to the next run. The page warns about it,
  and a job set to **Delete immediately** refuses to run, since it would remove those files from the backup.
- A run to an array disk refuses while the mover is set to empty that disk, since it would move the backup off it.

The page also warns when the share has a folder on another disk besides the pool, and when a job's
deleted-files folder holds anything other than its dated run folders. Empty deleted and auto-delete only ever
remove run folders, so such untracked items stay until you delete them from **Browse deleted files** (or by
hand); the reminder mentions them too.

## Progress and stopping

While a backup or restore copies, its card shows the percent done, a bar, how much is copied and the time left.
Percent and time left are worked out from the plan made before copying (only what actually needs copying,
at the average speed so far), so they stay steady even when most files are already in the backup.

Hover over the running status next to the job's name for the details: the amount copied and speed, files
copied out of how many, time left, the file it is on now, and a **Stop** button (also in the ⋮ menu). Stop
stops a run, dry run or restore straight away, including one started by the schedule or waiting for the mover:

- A stopped backup is marked as failed ("cancelled by the user") and sends no notification. Files already
  copied stay in the backup and the next run copies the rest. Jobs linked to start after it don't start.
- A stopped restore leaves the files it already copied; starting it again copies the rest.

## Restoring

**Restore** on a job opens a file browser. Pick what to restore from:

- **a deleted-files run**: the files that run removed or replaced in the backup (newest run is picked first,
  which is the usual "undo a delete"), or
- **the current backup**: for example to rebuild a share after replacing a failed pool device.

The source opens as a collapsed folder tree (**Expand all** / **Collapse all**), with file counts, sizes and how
many files are missing from the pool now. Tick files or folders (a folder restores everything inside it), use
**Select missing** to tick everything that is no longer on the pool, or **Restore everything**. Items go back
to the same path in the share on the pool. Files already on the pool are skipped unless you choose to
overwrite them, and the result says how many were skipped. A restore never deletes anything on the pool.

Before you confirm, the page estimates the restore (a dry run with the same options): how many files it copies,
their size, and how many are skipped because they are already there. While it runs, the job shows how far it is
(see [Progress and stopping](#progress-and-stopping)). The restore carries on if you close the page; open it
again to see the progress, and **⋮ → Show output** for the result.

**Restore to: Another folder** sends the items somewhere else instead: a folder on any mounted pool or array
disk, or on the user shares (`user`, i.e. `/mnt/user/...`). It starts as `<share>/restored` on the source pool.
Items keep their paths inside that folder, which is created if needed. A folder inside (or containing) the
job's backup or deleted-files folder is refused, since restoring there would change the backup.

When restoring from a deleted-files run, **Remove restored files from the deleted-files folder** is the default:
each file is deleted from the run only after it is safely on the pool, folders left empty are removed (the run
folder too, once nothing is left), and files skipped because they are already on the pool stay in the run.
Choose **Keep the files in the deleted-files folder** to leave the run untouched. Restoring from the current
backup never removes anything from it.

## Browsing deleted files

**Browse deleted files** on a job opens the whole deleted-files folder as one tree: a
folder per run, labelled with its date, plus any untracked items. Each file shows its size and date, and
**on pool** when a file with that path is on the pool now (which may be a newer version; files without it exist
only in the deleted-files folder). From there you can:

- **Delete selected permanently**: whole runs, folders, single files or untracked items. Folders and runs left
  empty are removed.
  The confirmation says how many of the selected files are not on the pool, since that copy is their only one.
- **Restore selected...**: open the selection in the restore popup (items from one run at a time).
- **Empty all runs**: the same as Empty deleted files.

In both file lists, a click anywhere on a row ticks it, and right-click (or press and hold on a phone) opens a
menu for that one item: restore it, tick it, or (in deleted files) delete it permanently. Their restore and
delete prompts answer to Y and N, so you can work through a list from the keyboard.

Untracked items (anything in the deleted-files folder that isn't a dated run folder) are deleted only when you
select them; Empty and auto-delete never touch them.

## Settings

Under **Settings** at the bottom of the page (folded away until you open it). Each section has its own **Apply**
and **Reset**, which turn on only while something differs from what is saved.

### Notifications

Unraid notifications, so they go wherever Settings → Notifications sends them:

| Setting | Default | |
|---|---|---|
| Backup results | Errors only | Errors only, errors and completed runs, or none. Errors are sent as alerts. Jobs set to their own **Notifications** ignore this. |
| Reminder importance | Alert | Pick the level your notification agents (email, Discord and so on) are set to forward. |

### Mover

| Setting | Default | |
|---|---|---|
| Wait for the mover | Yes, at most 6 hours | How long a run that starts while Unraid's mover runs waits for it (0 to 168 hours) before giving up. 0: the run doesn't start. No: runs don't wait for the mover. |

Clicking a Pool Backup notification in the web UI opens the plugin's page; emails and agents get the link too.

## Command line

```
pool-backup list                     all jobs with their schedule and last result
pool-backup status <job>             one job in detail
pool-backup check <job>              validate a job's settings
pool-backup run <job> [--force] [--no-chain]
                                     sync now; --force ignores the change limit;
                                     --no-chain doesn't start the jobs linked to it
pool-backup dry-run <job> [--all]    show what a run would back up, update and remove (the first 50
                                     of each list; --all lists every one)
pool-backup remind <job>             send the reminder now, if there is anything to review
pool-backup prune <job>              delete run folders older than the job's auto-delete setting
pool-backup empty <job>              delete all of the job's run folders
pool-backup discard <job> <run>[/path]|<item>...
                                     permanently delete whole runs, items inside them, or untracked items
pool-backup sources <job>            list what can be restored from (the backup and each run)
pool-backup cancel <job>             stop the job's running run, dry run or restore
pool-backup restore <job> <backup|YYYY-MM-DD_HHMMSS> [--overwrite] [--remove-restored] [--to <disk>/<folder>] [path...]
                                     copy items back to the pool share; no paths = everything;
                                     --remove-restored deletes them from the run once restored;
                                     --to restores into /mnt/<disk>/<folder> instead (a pool, disk or user)
                                     --plan only estimates it: files to copy, bytes, files skipped
pool-backup apply-schedule           rewrite the cron entries from the jobs
```

## Files

| Path | What |
|---|---|
| `/boot/config/plugins/pool-backup/jobs/<job>.cfg` | job settings |
| `/boot/config/plugins/pool-backup/state/<job>.state` | last run time, result and summary |
| `/boot/config/plugins/pool-backup/pool-backup.cfg` | notification settings and the job order |
| `/boot/config/plugins/pool-backup/pool-backup.cron` | generated schedule |
| `/var/log/pool-backup.log` | log (RAM, last 2000 lines); also in syslog with the tag `pool-backup` |

Uninstalling keeps the job settings, and never touches backups or deleted files on disk.

## Development

`tests/run.sh` runs the checks and a full test in a throwaway Linux container (needs Docker); CI runs it on
every push. `tests/smoke.sh <pool> <disk>` tests an installed copy on a real server using throwaway
`pbtest-*` folders and `pbt-*` jobs, and removes them afterwards. See `AGENTS.md`.
