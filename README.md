<p align="center"><img src="docs/icon.png" width="128" alt="FolderMirror icon"></p>

<h1 align="center">FolderMirror</h1>

<p align="center">A tiny macOS menu bar app that mirrors a folder to another location within a second of every save,<br>with every copy locked inside a macOS sandbox.</p>

---

Point FolderMirror at a folder (say, `~/Projects`) and a destination (a Proton Drive, iCloud Drive, Dropbox or Google Drive folder, an external disk, a NAS share…). It watches for changes and keeps the destination an exact copy.

It's a personal project, built because I wanted my projects backed up the moment I save them, without giving any sync tool access to my whole disk.

## Features

- **Instant**: syncs about half a second after a save, and only the folders that changed, so large trees stay fast.
- **Mirror or copy-only**: mirroring (the default) also removes files you delete. Switch it off per folder pair from the menu and the copy keeps everything.
- **Sandboxed**: every copy runs `rsync` in a macOS sandbox that can *only* read the source and *only* write the destination. No Full Disk Access.
- **Safe by default**:
  - A dry run shows how many files a new mirror would delete before anything happens.
  - Large deletions (over 500 items in one go) are held back until you approve them.
  - An empty source (an unplugged drive or a cloud folder that hasn't downloaded) never wipes the backup.
  - Risky destinations (home folder, Documents, Desktop, the root of a cloud drive or volume) are refused.
- **Self-healing**:
  - Failed syncs retry with back-off.
  - Unplugged destinations are waited for, then resynced when they reappear.
  - A full re-check runs after sleep and every 10 minutes in case an event was missed.
- **Menu bar status**: one icon shows up to date, syncing, paused, waiting or needs attention. Each pair has Sync Now, Pause, Mirror Deletions and Remove.
- **Lightweight**: no network access, no telemetry and no dependencies besides rsync. Skips build clutter by default: `.DS_Store`, `node_modules/`, `target/`, `__pycache__/`, `.venv/`, `.build/`.

## Requirements

- macOS 13 Ventura or later
- Xcode or the Command Line Tools (`xcode-select --install`)
- Homebrew rsync 3.4.3 or newer: `brew install rsync`

> The `rsync` that ships with macOS is a separate implementation (openrsync) with known security issues, so FolderMirror always uses Homebrew's.

## Install

```bash
git clone https://github.com/ctrlaltmg/FolderMirror.git
cd FolderMirror
./scripts/install.sh
```

This builds the app, copies it to `~/Applications/FolderMirror.app` and starts it. Then:

1. Click the sync icon in the menu bar → **Add Folder Pair…**
2. Choose the folder to back up, then where the copy should go.
3. Turn on **Start at Login** in the same menu.

The first time FolderMirror writes to a cloud drive or another protected location, macOS asks for permission. Click **Allow**.

## Using it

| Menu item | What it does |
|---|---|
| *Pair* → **Mirror Deletions** | On: deleting a file here deletes it from the copy. Off: the copy keeps it. Turning it on shows what would be deleted first. |
| *Pair* → **Allow Deletions and Sync…** | Appears when a large deletion was held back. Shows the count and asks before deleting. |
| *Pair* → **Sync Now / Pause / Remove…** | Removing a pair never deletes any files. |
| **Sync All Now**, **Pause All** | All pairs at once. |
| **Edit Settings File…** | Change `excludes` or `maxDeletions` (0 turns the large-deletion guard off) per pair, then reopen the app. |
| **Show Log** | `~/Library/Logs/FolderMirror.log` (rotates at 1 MB). |

Settings live in `~/Library/Application Support/FolderMirror/config.json`.

## How it works

1. **FSEvents** reports changed paths. They're collected for 0.4 s, then reduced to the smallest set of folders that covers every change.
2. **rsync** copies just those folders (`--relative`), or the whole tree for a full pass. It compares timestamps to the nanosecond when the destination keeps them, so quick same-size edits aren't missed.
3. **sandbox-exec** wraps every rsync run in a deny-by-default profile generated for that pair. See [SECURITY.md](SECURITY.md) for exactly what it allows.

| File | Role |
|---|---|
| `Sources/FolderMirrorCore/SyncEngine.swift` | Watching, scheduling, retries, safety holds |
| `Sources/FolderMirrorCore/ChangePlanner.swift` | Turns events into the minimal set of folders to sync |
| `Sources/FolderMirrorCore/Sandbox.swift` | rsync detection and the sandbox profile |
| `Sources/FolderMirrorCore/Config.swift` | Folder pairs, settings file, validation |
| `Sources/FolderMirror/` | Menu bar app and Start at Login |
| `Sources/FolderMirrorChecks/` | End-to-end checks |

## Development

```bash
swift build                        # build everything
swift run FolderMirrorChecks       # 54 end-to-end checks against real folders, rsync, the sandbox and FSEvents
./scripts/build.sh                 # build/FolderMirror.app (ad-hoc signed)
```

The checks are a plain executable rather than XCTest, so they run with just the Command Line Tools.

## Limitations

- **One-way**: changes made in the destination aren't copied back. In mirror mode they're overwritten.
- **Not versioned**: it keeps one copy, not history. Use a destination that keeps file versions (most cloud drives do) or pair it with Time Machine.
- **Unsigned**: the build is ad-hoc signed and not notarized, so build it from source as shown above.

## Similar tools

If FolderMirror isn't the right fit, these are mature alternatives:

| Tool | Notes |
|---|---|
| [ChronoSync](https://www.econtechnologies.com/) (ChronoSync Express on the Mac App Store) | Paid. One- and two-way sync with real-time triggers, scheduling and archiving. |
| [Carbon Copy Cloner](https://bombich.com/) | Paid. Scheduled backups and clones with snapshots. Not instant. |
| [FreeFileSync](https://freefilesync.org/) + RealTimeSync | Free and open source. Mirror or two-way sync. RealTimeSync re-runs a job when files change. |
| [Syncthing](https://syncthing.net/) | Free and open source. Continuous peer-to-peer sync between devices, not into a cloud-drive folder. |
| [rclone](https://rclone.org/) | Free and open source. Syncs straight to 70+ cloud APIs from the command line. Scheduled rather than instant. |
| [Unison](https://github.com/bcpierce00/unison) | Free and open source. Two-way sync with conflict handling. |
| [lsyncd](https://github.com/lsyncd/lsyncd) | Free and open source. A Lua daemon that watches folders and runs rsync. Linux-focused. |
| Time Machine | Built in. Versioned backups to a disk, about hourly. |

## Uninstall

Quit FolderMirror from its menu, then:

```bash
rm -rf ~/Applications/FolderMirror.app ~/Library/LaunchAgents/io.github.foldermirror.plist "$HOME/Library/Application Support/FolderMirror" ~/Library/Logs/FolderMirror.log*
```

## License

[MIT](LICENSE). Use it, change it, share it.
