# Robo Time Backup

Time Machine-style snapshot backups for Windows using PowerShell and the built-in
`robocopy.exe` command. `robo-time-backup.ps1` is inspired by
[rsync-time-backup](https://github.com/laurent22/rsync-time-backup), but uses
native Windows paths, NTFS directory junctions, and NTFS hard links.

The script creates ordinary, browsable directories for every successful backup.
You can restore files with File Explorer, PowerShell, or any other Windows tool;
no special restore application is required.

## Requirements

- Windows PowerShell 5.1 or PowerShell 7+.
- The built-in `robocopy.exe` command.
- An NTFS destination volume. NTFS hard links are required for incremental
  snapshots; ReFS is intentionally rejected until its hard-link behavior is
  tested across supported Windows versions.
- Read access to the source and write access to the destination.

No PowerShell modules, .NET packages, WSL, Cygwin, rsync, or other external
dependencies are required.

## Installation

Copy [robo-time-backup.ps1](./robo-time-backup.ps1) to the Windows machine that
will perform the backup. The destination must be a local path or a path visible
to that machine, such as an external USB volume or a mounted network location.

```powershell
Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned
```

The script can also be called with an explicit PowerShell executable when used
from Task Scheduler:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
    -File C:\Tools\robo-time-backup.ps1 `
    -Source C:\Users\Alice `
    -Destination E:\Backups\Alice
```

## Usage

```text
robo-time-backup.ps1 -Source <Path> -Destination <Path> [Options]
```

The script intentionally uses descriptive long-form parameter names. Short-form
aliases are not supported.

### Parameters

| Parameter | Type | Default | Description |
| --- | --- | --- | --- |
| `-Source` | `string` | Required | Source directory, such as `C:\Users\Alice` or `\\SourcePC\Share`. |
| `-Destination` | `string` | Required | Snapshot root on an NTFS volume. |
| `-ExcludeFrom` | `string` | None | Path to an exclusion file. Entries become Robocopy `/XF` or `/XD` arguments. |
| `-Strategy` | `string` | `1:1 30:7 365:30` | Retention rules in `ageDays:intervalDays` form. |
| `-NoAutoExpire` | switch | Off | Do not delete an old snapshot when Robocopy reports that the disk is full. |
| `-RobocopyFlags` | `string[]` | `/R:3 /W:5 /MT:8` | Additional Robocopy flags. |
| `-DryRun` | switch | Off | Run Robocopy with `/L`, record the complete file list, and do not copy or promote snapshots. A dry-run log is still written. |
| `-Initialize` | switch | Off | Create the destination and `backup.marker` on the first run. |
| `-LogPath` | `string` | `<Destination>\logs` | Directory for Robocopy log files. |

`-WhatIf` is provided by PowerShell's standard `SupportsShouldProcess` behavior
and never starts Robocopy or promotes a snapshot. Use `-DryRun` when you want
Robocopy's `/L` list-only simulation together with previews of hard links,
directories, promotion, and pruning.

## First backup

Use `-Initialize` once for a new destination. It creates the destination folder
and the safety marker that identifies the folder as a backup destination:

```powershell
.\robo-time-backup.ps1 `
    -Source 'C:\Users\Alice' `
    -Destination 'E:\Backups\Alice' `
    -Initialize
```

After initialization, omit `-Initialize` for subsequent runs:

```powershell
.\robo-time-backup.ps1 `
    -Source 'C:\Users\Alice' `
    -Destination 'E:\Backups\Alice'
```

If `backup.marker` is missing, the script stops instead of risking a backup to
the wrong or unmounted destination. This marker check is deliberately separate
from ordinary directory existence checks.

## Features

- Each successful backup is stored in its own timestamped directory.
- `latest` is an NTFS directory junction to the most recent successful backup.
- Files unchanged from the latest snapshot are hard-linked to save space.
- Hard links are created only when file size and full `LastWriteTimeUtc` match.
- Files approaching the NTFS hard-link limit are copied instead of linked.
- Interrupted `.inprogress` directories are resumed instead of discarded.
- Resumed files are scrubbed when they are missing from the source or have a
  different size or timestamp.
- Files and directories listed in `-ExcludeFrom` are excluded from scaffolding,
  resume scrubbing, and the Robocopy transfer.
- Source junctions, symlinks, and other reparse points are skipped.
- Source and destination trees may not overlap in either direction.
- A PID lock prevents overlapping backup runs.
- Stale locks are removed when the recorded process no longer exists.
- Robocopy exit codes `0` through `7` are successful; `8` and higher fail the
  backup and preserve the `.inprogress` directory.
- Optional low-space recovery removes the oldest eligible snapshot and retries.
- Retention pruning removes snapshots according to `-Strategy`.
- Every run has a mandatory Unicode Robocopy log with a script header and footer.

## Logging

Logging is part of the backup transaction. The default log directory is
`<Destination>\logs` (or the directory supplied with `-LogPath`). The directory
is created during pre-flight, and a unique log is reserved and header-verified
before scaffolding or copying starts. If either operation fails, the run aborts
without copying source files.

Logs are named after the snapshot: `<yyyy-MM-dd-HHmmss>.log`. Dry runs use
`<yyyy-MM-dd-HHmmss>.dryrun.log`; if a name already exists, the process ID is
appended. The header records the script version, ISO 8601 start time, host,
user, source, destination, snapshot, mode, and final Robocopy flags.

Robocopy output is appended with Unicode `/UNILOG+`, and `/NP` is always forced.
Real runs also force `/NFL /NDL`, keeping the log focused on the header, errors,
and summary. Dry runs force `/L` but retain the individual file list. User flags
that could suppress or redirect logging (`/LOG`, `/UNILOG`, `/TEE`, `/NJH`,
`/NJS`, `/NFL`, `/NDL`, `/NP`, or `/L`, including `+` variants) are rejected.

After Robocopy exits, the script verifies that the log contains Robocopy output
and a summary separator. Inline lines matching the Robocopy `ERROR <number>
(0x...)` form, together with their following path line, are written to a
`<snapshot>.errors.log` sidecar. Such errors, or exit-code bits 8 or 16, prevent
promotion. Real runs print the raw summary block to the console; dry runs print
only the verdict and log path. The footer records end time, duration, decoded
exit bits, promotion status, retention actions, and `SUCCESS`, `SUCCESS WITH
WARNINGS`, or `FAILED`.

Logs are pruned with the same retention strategy as snapshots, only after a
successful run. The latest snapshot's log and logs belonging to `.inprogress`
snapshots are retained. Error sidecars are never deleted before they are 90
days old, and log-pruning failures are warnings rather than backup failures.

## Snapshot layout

After a few successful runs, the destination resembles:

```text
E:\Backups\Alice\
├── backup.marker
├── backup.lock                         # Present only while a run is active
├── latest                              # NTFS directory junction
├── logs\
│   └── 2026-12-26-231650.robocopy.log
├── 2026-12-25-080000\
├── 2026-12-26-195500\
└── 2026-12-26-203000.inprogress\      # Interrupted or active run
```

The `.inprogress` directory is promoted to its timestamp without the suffix
only after Robocopy succeeds. `latest` is updated after promotion, so a failed
run never becomes the latest completed snapshot.

## Dry-run testing

Use `-DryRun` before a first real backup to inspect the resolved commands and
Robocopy file list:

```powershell
.\robo-time-backup.ps1 `
    -Source 'C:\Users\Alice' `
    -Destination 'E:\Backups\Alice' `
    -DryRun
```

For a new destination, include `-Initialize` so the marker and destination
creation are previewed as well:

```powershell
.\robo-time-backup.ps1 `
    -Source 'C:\Users\Alice' `
    -Destination 'E:\Backups\Alice' `
    -Initialize `
    -DryRun
```

## Examples

### Back up a local user profile to an external drive

```powershell
.\robo-time-backup.ps1 `
    -Source 'C:\Users\Alice' `
    -Destination 'E:\Backups\Alice'
```

### Pull a shared folder from another computer

Run this on the backup computer:

```powershell
.\robo-time-backup.ps1 `
    -Source '\\SourcePC\Users\Alice' `
    -Destination 'E:\Backups\Alice'
```

### Use a custom retention schedule

The following keeps all snapshots for the first day, then keeps one per day
after one day, one per week after 30 days, and one per month after 365 days:

```powershell
.\robo-time-backup.ps1 `
    -Source 'C:\Users\Alice' `
    -Destination 'E:\Backups\Alice' `
    -Strategy '1:1 30:7 365:30'
```

### Disable automatic low-space expiration

```powershell
.\robo-time-backup.ps1 `
    -Source 'C:\Users\Alice' `
    -Destination 'E:\Backups\Alice' `
    -NoAutoExpire
```

### Tune Robocopy retries and concurrency

The built-in defaults are `/R:3`, `/W:5`, and `/MT:8`. Additional flags are
appended to the script's required snapshot flags:

```powershell
.\robo-time-backup.ps1 `
    -Source 'C:\Users\Alice' `
    -Destination 'E:\Backups\Alice' `
    -RobocopyFlags @('/R:5', '/W:10', '/MT:16', '/Z')
```

Robocopy flags used by the snapshot engine are:

| Flag | Meaning |
| --- | --- |
| `/E` | Copy all subdirectories, including empty directories. |
| `/COPY:DAT` | Copy file data, attributes, and timestamps. |
| `/DCOPY:T` | Preserve directory timestamps. |
| `/XC` | Exclude files whose timestamps differ when a destination file already exists. |
| `/XN` | Exclude source files newer than an existing destination file. |
| `/XO` | Exclude source files older than an existing destination file. |
| `/R:n` | Retry failed copies `n` times. |
| `/W:n` | Wait `n` seconds between retries. |
| `/MT:n` | Use `n` concurrent copy threads. |
| `/UNILOG+:path` | Append Unicode Robocopy output to the mandatory run log. |
| `/NP` | Omit per-file percentage progress from the log. |
| `/NFL` | Omit file names from real-run logs. |
| `/NDL` | Omit directory names from real-run logs. |
| `/L` | List files only; used automatically by `-DryRun`. |
| `/Z` | Copy files in restartable mode. |

The script rejects `/MOV`, `/MOVE`, `/PURGE`, and `/MIR` because they can move
or delete source/destination data. It also rejects user logging/suppression
flags because the script owns the log. Paths containing spaces in exclusion files
are quoted once when the Robocopy command is built. A trailing backslash in a
quoted Windows argument must be doubled before the closing quote: for example,
`C:\data\` is emitted as `"C:\data\\"`. This is required by the Windows
command-line parser; otherwise the final backslash escapes the quote and
Robocopy receives a malformed path. The script follows this standard Robocopy
invocation behavior, so source, destination, exclusion, and log paths may
normally be supplied with a trailing backslash.

The script adds `/XC`, `/XN`, and `/XO` because unchanged files have already
been safely hard-linked into the active snapshot. Changed files are left absent
so Robocopy copies them as new files rather than writing through a link.

## Exclusion file

`-ExcludeFrom` accepts one entry per line. Blank lines and lines beginning with
`#` are ignored.

```text
# Exclude a file name or pattern with Robocopy /XF
*.tmp
Thumbs.db

# Exclude directories with Robocopy /XD
DIR: node_modules
DIR: .git

# FILE: is optional and documents that the entry is a file pattern
FILE: *.iso
```

Entries without a prefix, and entries prefixed with `FILE:`, are passed to
Robocopy `/XF`. Entries prefixed with `DIR:` are passed to `/XD`.

Use it with:

```powershell
.\robo-time-backup.ps1 `
    -Source 'C:\Users\Alice' `
    -Destination 'E:\Backups\Alice' `
    -ExcludeFrom 'C:\Tools\backup-excludes.txt'
```

## Backup expiration logic

The expiration strategy is a sequence of `ageDays:intervalDays` rules. The
default is `1:1 30:7 365:30`:

- Newer than 1 day: keep every snapshot.
- At least 1 day old: keep snapshots at least 1 day apart.
- At least 30 days old: keep snapshots at least 7 days apart.
- At least 365 days old: keep snapshots at least 30 days apart.

The `latest` target is never deleted. If Robocopy reports a disk-full condition
and `-NoAutoExpire` is not supplied, the oldest non-latest snapshot is removed
and the copy is retried. If there is no eligible snapshot to remove, the run
fails and leaves the `.inprogress` directory for resume.

## Interrupted backups and resume

If a run is interrupted, its `.inprogress` directory remains in place. The next
run:

1. Reuses the existing `.inprogress` directory.
2. Deletes files that no longer exist in the source.
3. Deletes files whose size or UTC timestamp does not match the source. This
   catches Robocopy's incomplete transfer files.
4. Adds safe hard links for unchanged files that are still missing.
5. Repeats the scrub after scaffolding, protecting against a source content
   change observed between setup and the Robocopy invocation.
6. Runs Robocopy for the remaining files.

This allows a large backup interrupted during a network or USB transfer to
continue without retransferring already completed files.

If copying completed but updating `latest` was interrupted, the next run
detects the newest completed timestamp directory and repairs the junction before
starting the next snapshot.

## Locking

Only one run may operate on a destination at a time. An active run creates
`backup.lock` containing the process ID and its UTC start time. A second run
stops only when both values still identify the same process instance. The lock
file is also held open with exclusive sharing for the duration of the run, and
stale or legacy/unverifiable locks are removed automatically.

## Paths and file metadata

Drive roots are preserved as roots (`D:\`, not `D:`), including when a caller
provides a trailing separator. The scaffolding traversal uses Windows extended
paths (`\\?\`) so long source and snapshot paths are handled by the .NET
enumeration and hard-link operations. Robocopy itself receives the normal paths
and remains responsible for its own path support.

Before creating a hard link, the script compares size, full UTC timestamp, file
attributes, and the file ACL SDDL. If any value cannot be proven equal, it
leaves the file absent and Robocopy copies a fresh file. This avoids sharing
pre-existing attribute or permission differences with an older snapshot. As
with any filesystem snapshot made while the source is changing, a metadata
change made after the comparison can only be observed on a later run; NTFS
hard links intentionally share the file record and cannot provide copy-on-write
isolation for a concurrent attribute or ACL change.

## Restore files

Snapshots are regular directories. To restore a single file, copy it from
`latest` or from a timestamped snapshot:

```powershell
Copy-Item `
    -LiteralPath 'E:\Backups\Alice\latest\Documents\report.docx' `
    -Destination 'C:\Users\Alice\Documents\report.docx'
```

To restore an entire snapshot:

```powershell
robocopy.exe `
    'E:\Backups\Alice\latest' `
    'C:\Restore\Alice' `
    /E /COPY:DAT /DCOPY:T
```

Review the source and destination carefully before adding destructive Robocopy
options such as `/MIR` or `/PURGE`.

## Scheduling

The script is suitable for Windows Task Scheduler. A typical scheduled action
uses:

```text
Program/script: powershell.exe
Arguments: -NoProfile -ExecutionPolicy Bypass -File C:\Tools\robo-time-backup.ps1 -Source C:\Users\Alice -Destination E:\Backups\Alice
```

For a network share, configure the scheduled task to run under an account that
has access to the source and destination paths. When the destination is an
external disk, a wrapper or task condition can check that the expected drive is
present before invoking the script.

## Limitations

- The destination volume must be NTFS; ReFS, FAT, and exFAT destinations are
  not supported for hard-link snapshots.
- The destination must be accessible from the computer running the script.
- The script does not provide encryption, compression, deduplication across
  different source trees, or cloud upload.
- Network credentials and drive mounting are outside the script's scope.

## License

robo-time-backup is licensed under the [GNU General Public License, version 3](LICENSE)
(`GPL-3.0-only`).

The backup workflow was inspired by Laurent Cozic’s MIT-licensed
[rsync-time-backup](https://github.com/laurent22/rsync-time-backup#license).
