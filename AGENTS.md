## Core Objective
Windows `robocopy`snapshots backups script
Replicate rsync-time-backup on Windows with zero external dependecies (pure PowerShell 5.1 / 7+ and built-in robocopy.exe)

## Supported Topologies
- Local / External USB:
    Direct local paths (C:\Source --> D:\Backups).
- Lan Pull:
    Executed on the backup host pulling from remote SMB share (\\SourcePC\Share --> D:\Backups)
- LAN push (via ssh/WinRM PowerShell Remoting):
    Invoked remotely from the source PC to trigger the script on the destination host.

## CLI Interface and Parameters
To stay faithfull to rsync-time-backup the script accepts positional arguments and familiar flags:

```powershell
.\robo-time-backup.ps1 -Source <Path> -Destination <Path> [Options]
```


| Parameter | Type | Default | Equivalent in rsync-time-backup and Purpose |
| :--- | :---: | :--- | :--- |
| `-Source` | string | *(Required)* | Source directory (`C:\Users\Name` or `\\Host\Share`). |
| -Destination` | string | *Required* | Backup root directory on an NTFS volume (`E:\Backups`). |
| `-EcludeFrom` | string | $null | Path to an exclusion file (maps to robocopy `/XF` and /`XD`). |
| `-Strategy` | string | `"1:1 30:7 365:30"` | Retentions schedule *(DaysOld:IntervalInDays)*. |
| `-NoAutoExpire` | Switch | $false| Disables automatic pruning of old backups when space is full. | 
| -RobocopyFlags | string[] | `@('/R:3'`, `'/W:5'`, `'/MT:8')` | Custom `robocopy` flags (retries, wait, times, multi-threading)
| `-DryRun` | switch | $false | Simulates -hard-linking, `robocopy` (`-L`), and pruning without changes. |
| `-LogPath` | string | `$Destination\logs` | Directory for rotated execution and `robocopy` logs. |

## Snapshot Layout and Marker Files
Inside `-Destination`, the script maintains the exact structure  of `rsync-time-backup`:
```ASCII
E:\Backups\
├── backup.marker              # Safety file; script aborts if missing (prevents backing up to unmounted drive)
├── backup.lock                # PID lockfile; prevents overlapping scheduled runs
├── latest -> 2026-12-26-195500  # NTFS Directory Junction pointing to last completed snapshot
├── 2026-12-25-080000\         # Completed snapshot
├── 2026-12-26-195500\         # Completed snapshot
└── 2026-12-26-203000.inprogress\ # Active/interrupted backup folder (renamed upon success)
```

## Rules:
- The use of short-form options (e.g., `-s`) is not permitted within the script itself.
- Any references to Robocopy  options usage or documentation brief description of option meaning shoud follow.

## Core Execution Pipeline (6 Phases)

### Phase 1: Pre-Flight Validation
1.- Marker Check: Verify `backup.marker` exists in `-Destination`. (Include a `--init` or `-Initialize` switch to create it on first run).

2.- Filesystem Check: Verify -Destination is formatted as **NTFS** (or ReFS) via [System.IO.DriveInfo], ensuring hard-link support.

3.- Lock Check: Check `backup.lock`. If a PID exists and is still running, abort cleanly. If the PID is dead, clean up the stale lock.

4.- Resume Detection: If an `.inprogress` folder exists from an interrupted run, reuse it instead of starting from scratch.

### Phase 2: Safe Hard-Link Scaffolding

Because `robocopy` modifies destination files in-place, hard-linking a file that `robocopy` later decides to update would write through the link and silently corrupt the previous snapshot. Therefore the script **must only hard-link files that `robocopy` is guaranteed to skip.**

**Locate the latest snapshot.** Resolve the real target of the `latest` junction; never scaffold through the junction path itself. If the junction is missing, broken, or points outside the destination root, treat this as a first run: skip scaffolding entirely and let `robocopy` copy everything.

**Decide "unchanged" strictly.** A file may be hard-linked only if it exists in both source and latest snapshot with identical size and identical last-write timestamp, compared at full NTFS precision. This test must be equal to or stricter than the comparison `robocopy` will apply in Phase 3, never looser. Account for timestamp granularity and DST shifts on non-NTFS sources: any file whose timestamps differ by less than the filesystem's resolution is *changed*, not unchanged.

**When in doubt, do not link.** If a file cannot be proven unchanged, leave it absent from `.inprogress` and let `robocopy` copy it in full. An unnecessary copy costs disk space; an unnecessary link costs the previous snapshot.

**Never write through a link.** Scaffolding creates links only. It must never open a linked file for writing, truncate it, or update its timestamps. Deleting a link is safe and does not affect the previous snapshot; modifying the file behind it is not.

**Respect the link limit.** NTFS allows at most 1023 hard links per file. Before linking, check the existing link count and skip files approaching the limit, leaving them for `robocopy` to copy.

If `latest` exists, traverse `-Source` using fast .NET enumeration (`[System.IO.DirectoryInfo]::EnumerateFiles()`):

- Replicate empty directories in the `.inprogress` folder.

- For each file in `-Source`, check if it exists in latest with the **exact same Length (size) and `LastWriteTimeUtc`**.

- If unchanged: Create an NTFS hard link in `.inprogress` pointing to the file in `latest` using Win32 `CreateHardLinkW` (via `Add-Type` P/Invoke for maximum speed).

- 1,024 Link Guard: Check link count (`GetFileInformationByHandle`). If a file already has ≥ 1,020 hard links, skip linking so `robocopy` writes a fresh copy.

- If modified or new: Do **not** link it; leave it absent from .inprogress so `robocopy` copies it fresh.

### Phase 3: Delta Sync with `robocopy`
Run `robocopy` from `-Source` to `.inprogress`:

- Flags: `/E /COPY:DAT /DCOPY:T /XC /XN /XO` (copies only files missing from `.inprogress`, skipping all pre-linked unchanged files).

- Exclusions: Parse `-ExcludeFrom` into `/XF` (files) and `/XD` (directories).

- Exit Code Handling: Treat `robocopy` exit codes `0–7` as success; `8+` as failure (do not promote `.inprogress` to `latest` on failure).

### Phase 4: Atomic Promotion

1.- Rename <timestamp>.inprogress to <timestamp>.

2.- Update the `latest` NTFS Junction (`cmd /c mklink /J` or PowerShell `New-Item -ItemType Junction -Force)` to point to <timestamp>.

3.- Remove backup.lock.

## Phase 5: Out-of-Space Recovery (Optional Auto-Expire)
If `robocopy` fails due to `ERROR_DISK_FULL` (`112`) and `-NoAutoExpire` is not set:

- Delete the oldest snapshot (excluding `latest`), verify freed space, and retry Phase 3.

### Phase 6: Smart Retention Pruning
Parse -Strategy (default "1:1 30:7 365:30"):

- Keep **all** backups newer than 1 day (24 hours).
- Keep **1 backup per day** for backups between 1 and 30 days old.
- Keep **1 backup per 7 days** for backups between 30 and 365 days old.
- Keep **1 backup per 30 days** for backups older than 365 days.
- Never delete the `latest` snapshot.

## rsync-time-backup's interrupted-backup resume behavior
In `laurent22/rsync-time-backup`, when a backup is interrupted, the script leaves the partial folder with an   `.inprogress` suffix (e.g., `2026-12-26-213000.inprogress`). On the next run, instead of deleting that folder and starting over, it **reuses** it so files already copied over the network or USB don't have to be transferred again.

robo-time-backup must be able to implement Safe Resume from laurent22/rsync-time-backup in this fork/port.

To make resume work reliably without corrupting previous snapshots, this script needs a *3-step resume check* whenever an `.inprogress` folder is detected at startup:

1.- Detect and Reuse the `.inprogress` Folder:
Look for any directory matching `*.inprogress` inside `-Destination`. If found, set it as your active target directory instead of creating a new timestamped folder.

2.- Scrub Partially Copied or Modified Files (Critical Step):
Because the previous run was interrupted mid-transfer, the `.inprogress` folder may contain:

- A **half-written** file that was cut off when the network dropped or the script was killed.

- A **hard-linked** file from latest whose source file has since been edited before you resumed the backup.

Before running `robocopy`, walk the `.inprogress` folder and compare every file inside it against `-Source`:

- If the file no longer exists in **`-Source`**: Delete it from `.inprogress`.

- If the file's `Length` (size) or `LastWriteTimeUtc` does not match `-Source`: Delete it from `.inprogress`. *(Note: `robocopy` creates stub files with the full target size and a `1980-01-01` timestamp while transferring; checking `LastWriteTimeUtc` automatically catches interrupted `robocopy` files and deletes them so they get re-copied cleanly.)*

3.- Fill Missing Hard Links & Resume robocopy:
- Run your hard-link scaffolding pass over any remaining files in `-Source` that aren't in .`inprogress` yet (linking unchanged files from `latest`).

- Run robocopy with `/XC /XN /XO` (exclude changed, newer, and older files). Because valid completed files and valid hard links are already sitting in `.inprogress`, `robocopy` instantly skips them and **only transfers the remaining uncopied files**.

### Why robocopy Makes Resume Easy
When `robocopy` starts copying a large file over SMB or USB, it immediately allocates the full file size on disk and sets its **Last Modified timestamp to 1980-01-01 00:00:00** until the final byte finishes writing.

If your transfer drops at 80% of a 10 GB ISO file:

- On `resume`, `robo-time-machine` sees that the timestamp in `.inprogress (1980-01-01)` doesn't match `-Source`.

- `robo-time-machine` deletes that incomplete 10 GB file, and robocopy re-copies only that file and the remaining queue—skipping the gigabytes of files that already finished before the drop.

### Edge Case to Handle: Interrupted latest Promotion
What if the backup finished copying 100%, renamed .inprogress to <timestamp>, and crashed right before updating the `latest` junction?

- At startup, check if the newest completed <timestamp> folder is newer than the target of `latest`.

If it is, simply point `latest` to that newest completed folder before starting the next run.


