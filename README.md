<p align="center"><img src="docs/icon.png" width="128" alt="FolderMirror icon"></p>

<h1 align="center">FolderMirror</h1>

<p align="center">
A tiny macOS menu bar app that mirrors folders to another location within half a second of every save,<br>
with every copy locked inside a macOS sandbox.
</p>

<p align="center">
<a href="LICENSE"><img alt="MIT License" src="https://img.shields.io/badge/license-MIT-blue.svg"></a>
<img alt="macOS 13+" src="https://img.shields.io/badge/macOS-13%2B-lightgrey.svg">
<img alt="Swift 5.9+" src="https://img.shields.io/badge/Swift-5.9%2B-orange.svg">
<a href="https://github.com/ctrlaltmg/FolderMirror/actions/workflows/build.yml"><img alt="Build" src="https://github.com/ctrlaltmg/FolderMirror/actions/workflows/build.yml/badge.svg"></a>
</p>

---

Point FolderMirror at a folder, for example `~/Projects`, and a destination: a Proton Drive, iCloud Drive, Dropbox or Google Drive folder, an external disk or a NAS share. From then on, every save, edit, rename and delete shows up in the destination in about half a second.

It's a personal project. I wanted my code backed up the moment I hit save, without handing a sync tool access to my whole disk.

## Contents

- [Capabilities](#capabilities)
- [Requirements](#requirements)
- [Install](#install)
- [Using FolderMirror](#using-foldermirror)
- [How it works](#how-it-works)
- [Security model](#security-model)
- [Benchmarks](#benchmarks)
- [Configuration](#configuration)
- [Development](#development)
- [Limitations](#limitations)
- [Similar tools](#similar-tools)
- [Uninstall](#uninstall) · [License](#license)

## Capabilities

### Real-time, incremental sync
- **About half a second from save to copy.** FSEvents reports the change, FolderMirror waits 0.4 s for related writes to settle, then copies. Measured median: **462 ms** (see [Benchmarks](#benchmarks)).
- **Only what changed.** Changes are reduced to the smallest set of folders that covers them, and only those folders are synced. A change in a 100,000-file tree costs about 130 ms, the same as in a 10,000-file tree.
- **Precise change detection.** When the destination keeps nanosecond timestamps (APFS and most cloud drives do), FolderMirror compares them, so even a same-size edit saved twice within one second is copied. On drives that only keep whole seconds, it stays at seconds so files aren't recopied needlessly.
- **Handles bursts.** Unzipping an archive or switching git branches collapses into one efficient pass: 5,000 new files were copied in about 2 seconds.
- **Skips the noise.** Events inside excluded folders (`node_modules/`, `target/`, `.build/`, …) never trigger a sync, so builds don't cause backup churn.

### Mirror or copy-only, per pair
- **Mirror (default):** the destination becomes an exact copy, and files you delete are deleted there too.
- **Copy-only:** the destination keeps everything, even files you delete from the source.
- Switch any time from the pair's menu. Turning mirroring on first shows how many files would be deleted.

### Built-in data-loss protection
- **Preview before mirroring.** Adding a mirrored pair, or turning mirroring on, runs a sandboxed dry run and shows how many destination files would be removed.
- **Large-deletion hold.** A sync that would delete more than 500 items stops deleting and asks you. Everything else keeps syncing in the meantime. The limit is configurable.
- **Empty-source protection.** If the source is suddenly empty (an unplugged drive, or a cloud folder that hasn't downloaded), the backup is never wiped.
- **Safe destinations only.** FolderMirror refuses to mirror into your home folder, Desktop, Documents, Downloads, system folders, or the root of a cloud drive or disk, and refuses folders nested inside each other or overlapping another pair.
- **Never recreates a missing destination**, so an unplugged external drive doesn't silently fill your internal disk.
- **Atomic file writes.** Each file is written to a temporary name and renamed when complete, so a backup never contains half-written files.

### Least-privilege security
- **Every copy runs in a macOS sandbox** generated for that pair: it can read only the source and write only the destination. It can't read other files, follow symlinks out, or start other programs.
- **No Full Disk Access, ever.** macOS asks once for each cloud provider you write to.
- **No network access, no telemetry, no accounts.** The only dependency is Homebrew rsync 3.4.3 or newer, which carries the 2025–26 security fixes. macOS's built-in openrsync is never used.

### Self-healing
- **Retries automatically** after errors: 3 s, 10 s, 30 s, 1 min, then every 5 minutes.
- **Waits for unplugged drives** and resumes as soon as they're mounted.
- **Catches up after sleep**, and re-checks everything every 10 minutes in case an event was missed.
- **Restarts after a crash** (with Start at Login on), with a full catch-up sync.
- **A broken settings file** is reported and never overwritten.

### Lightweight menu bar app
- **One icon** shows the overall state: up to date, syncing, paused, or needs attention.
- **Per-pair menu**: status and last sync time, open either folder in Finder, Mirror Deletions, Sync Now, Pause/Resume, Remove.
- **Start at Login**, a rotating log, and no Dock icon.
- **Tiny footprint:** about 23 MB of memory, 0% CPU when idle, a 664 KB app.

## Requirements

| | |
|---|---|
| macOS | 13 Ventura or later (Apple silicon or Intel) |
| Build tools | Xcode, or just the Command Line Tools: `xcode-select --install` |
| rsync | Homebrew rsync 3.4.3 or newer: `brew install rsync` |

## Install

```bash
git clone https://github.com/ctrlaltmg/FolderMirror.git
cd FolderMirror
./scripts/install.sh
```

The script builds the app, copies it to `~/Applications/FolderMirror.app` and starts it. A sync icon appears in the menu bar.

> The app is built on your own Mac from source, so you can read every line before running it.

## Using FolderMirror

1. **Add a pair.** Click the menu bar icon → **Add Folder Pair…**, choose the folder to back up, then choose where the copy should go. A new, empty folder is best.
2. **Confirm.** Choose whether to mirror deletions (on by default). If the destination already holds files that mirroring would remove, you'll see how many first.
3. **Allow access if asked.** The first write into a cloud drive shows a macOS prompt. Click **Allow**.
4. **Turn on Start at Login** from the same menu.

### The menu

| Item | What it does |
|---|---|
| *Pair* → status line | Up to date (with time), Syncing…, Paused, Waiting, Held or Error, with the reason |
| *Pair* → **From / To** | Opens that folder in Finder |
| *Pair* → **Mirror Deletions** ✓ | On: deletions are copied. Off: the copy keeps everything |
| *Pair* → **Allow Deletions and Sync…** | Shown only when deletions are held. Shows a fresh count and asks |
| *Pair* → **Sync Now** / **Pause** / **Remove…** | Removing a pair never deletes any files |
| **Add Folder Pair…** (⌘N) | Choose a folder and a destination |
| **Sync All Now** (⌘S) / **Pause All** | All pairs at once |
| **Start at Login** | Starts FolderMirror when you log in |
| **Show Log** | Every sync with its scope and duration, and full error output |
| **Edit Settings File…** | Excludes and deletion limit per pair |

### Status icons

| Menu bar | Meaning |
|---|---|
| ⟳ | Everything up to date |
| ⟳ (filled) | Syncing |
| ⟳ with **!** | Needs attention: an error, or deletions held for your approval |
| ⏸ | All pairs paused |

## How it works

```mermaid
flowchart LR
    A[You save a file] --> B[FSEvents]
    B --> C[0.4 s debounce]
    C --> D[Change planner:<br/>minimal folders]
    D --> E[Safety checks]
    E --> F["sandbox-exec<br/>+ rsync"]
    F --> G[(Destination)]
```

1. **Watch.** One FSEvents stream per pair reports changed paths (excluded folders are filtered out).
2. **Settle.** After 0.4 s without new events, the batch is planned.
3. **Plan.** Each change maps to its containing folder; nested folders collapse into their parent; deleted folders climb to the nearest existing one. Root-level changes, more than 64 folders, or lost events trigger a full pass.
4. **Check.** Source and destination must exist; an empty source never wipes a mirror.
5. **Copy.** Homebrew rsync runs inside a per-pair sandbox, with `--delete --max-delete=500` when mirroring and nanosecond time comparison when the destination supports it.
6. **Recover.** Errors requeue the changes and retry with back-off; vanished files trigger a follow-up pass.

All the details (the exact rsync flags, the generated sandbox profile, the state machine, every guard, the config schema and troubleshooting) are in **[docs/TECHNICAL.md](docs/TECHNICAL.md)**.

## Security model

| Allowed inside the sandbox | Denied |
|---|---|
| Read the source folder | Reading any other file |
| Read and write the destination folder | Writing anywhere else |
| List the names in the parent folders of those two | Reading files in those parent folders |
| Read file sizes and dates (metadata) | Following symlinks out of either folder |
| Run Homebrew rsync | Running any other program, including shells |

Both symlink escape attempts are part of the automated checks. See [SECURITY.md](SECURITY.md) for the full model and how to report a vulnerability.

## Benchmarks

Apple M4, 16 GB, internal SSD, rsync 3.5.2, measured with the included `swift run -c release FolderMirrorBench`. Full results, method and caveats: **[docs/BENCHMARKS.md](docs/BENCHMARKS.md)**.

**Save-to-copy latency** (real engine, 10,000-file tree, 30 runs):

| Change | Median | 95th percentile |
|---|---:|---:|
| New file | 462 ms | 466 ms |
| Same-size edit within one second | 463 ms | 466 ms |
| Delete | 460 ms | 463 ms |

400 ms of this is the deliberate debounce that groups the several writes an editor makes for one save.

**Sync cost by tree size:**

| Files | First copy | Full re-check, nothing changed | One folder changed |
|---:|---:|---:|---:|
| 1,000 | 0.26 s | 68 ms | 67 ms |
| 10,000 | 2.30 s | 130 ms | 130 ms |
| 100,000 | 20.4 s | 390 ms | 132 ms |

- **Large files:** 873 MB/s (1 GB).
- **Sandbox overhead:** none measurable up to 50,000 files; about 60 ms on a 100,000-file full scan.
- **Burst:** 5,000 new files copied in 2.1 s.
- **Real Proton Drive folder:** new file 0.65 s, edit 0.51 s, delete 0.54 s.
- **App when idle:** about 23 MB of memory, 0% CPU.

## Configuration

Settings are stored in `~/Library/Application Support/FolderMirror/config.json` (**Edit Settings File…**, then reopen the app):

```json
[
  {
    "source": "/Users/me/Projects",
    "destination": "/Users/me/Library/CloudStorage/Drive/Projects",
    "mirrorDeletions": true,
    "maxDeletions": 500,
    "excludes": [".DS_Store", "node_modules/", "target/", "__pycache__/", ".venv/", ".build/"],
    "paused": false
  }
]
```

| Key | Default | Meaning |
|---|---|---|
| `mirrorDeletions` | `true` | Copy deletions to the destination |
| `maxDeletions` | `500` | Hold any single sync that would delete more than this; `0` disables the hold |
| `excludes` | build and cache folders | rsync exclude patterns; a trailing `/` matches folders only |

## Development

```bash
swift build                                # build everything (debug)
swift run -c release FolderMirrorChecks    # 57 end-to-end checks: real rsync, sandbox and FSEvents
swift run -c release FolderMirrorBench     # benchmarks (add --quick for a short run)
./scripts/build.sh                         # build/FolderMirror.app
./scripts/install.sh                       # build, install to ~/Applications, launch
```

| Path | Contents |
|---|---|
| `Sources/FolderMirrorCore/` | Sync logic: engine, change planner, sandbox, config. No UI |
| `Sources/FolderMirror/` | Menu bar app and Start at Login |
| `Sources/FolderMirrorChecks/` | End-to-end checks (a plain executable, so it runs with just the Command Line Tools) |
| `Sources/FolderMirrorBench/` | Benchmarks |
| `docs/` | [Technical documentation](docs/TECHNICAL.md), [benchmarks](docs/BENCHMARKS.md) |

On every push, CI installs rsync, runs the checks and builds the app.

## Limitations

- **One-way.** Changes made in the destination aren't copied back, and in mirror mode they're overwritten.
- **One copy, no history.** Use a destination that keeps file versions (most cloud drives do) or Time Machine alongside it.
- **Settings by file.** Excludes and the deletion limit are edited in JSON; there's no settings window yet.
- **Not notarized.** You build it yourself from source.

## Similar tools

FolderMirror does one thing: instant, sandboxed, one-way mirroring from the menu bar. If you need something else, these are good options:

| Tool | Type | Good at |
|---|---|---|
| [ChronoSync](https://www.econtechnologies.com/) / ChronoSync Express | Paid | One- and two-way sync, real-time triggers, scheduling, archiving |
| [Carbon Copy Cloner](https://bombich.com/) | Paid | Scheduled backups and bootable clones with snapshots |
| [FreeFileSync](https://freefilesync.org/) + RealTimeSync | Free, open source | Visual compare, mirror or two-way sync; RealTimeSync re-runs jobs on change |
| [Syncthing](https://syncthing.net/) | Free, open source | Continuous peer-to-peer sync between your devices |
| [rclone](https://rclone.org/) | Free, open source | Direct sync to 70+ cloud storage APIs |
| [Unison](https://github.com/bcpierce00/unison) | Free, open source | Two-way sync with conflict handling |
| Time Machine | Built in | Versioned, hourly backups to a disk |

## Uninstall

Quit FolderMirror from its menu, then:

```bash
rm -rf ~/Applications/FolderMirror.app ~/Library/LaunchAgents/io.github.foldermirror.plist "$HOME/Library/Application Support/FolderMirror" ~/Library/Logs/FolderMirror.log*
```

Your folders and their copies are not touched.

## License

[MIT](LICENSE). Free to use, modify and share.
