# FolderMirror: technical documentation

This document explains how FolderMirror works internally: its components, the life of a sync, the exact rsync command and sandbox profile, every safety guard, error recovery, configuration, and how it's built and tested. For a user-level overview see the [README](../README.md); for measured performance see [BENCHMARKS.md](BENCHMARKS.md).

---

## Contents

1. [Design goals](#1-design-goals)
2. [Repository layout](#2-repository-layout)
3. [Architecture](#3-architecture)
4. [Components](#4-components)
5. [Life of a sync](#5-life-of-a-sync)
6. [States](#6-states)
7. [Change planning](#7-change-planning)
8. [The rsync command](#8-the-rsync-command)
9. [The sandbox](#9-the-sandbox)
10. [Timestamp precision](#10-timestamp-precision)
11. [Safety guards](#11-safety-guards)
12. [Errors and recovery](#12-errors-and-recovery)
13. [Configuration](#13-configuration)
14. [Files on disk](#14-files-on-disk)
15. [Start at Login](#15-start-at-login)
16. [Threading](#16-threading)
17. [macOS permissions](#17-macos-permissions)
18. [Building, signing and CI](#18-building-signing-and-ci)
19. [Testing](#19-testing)
20. [Troubleshooting](#20-troubleshooting)
21. [Limitations and possible improvements](#21-limitations-and-possible-improvements)

---

## 1. Design goals

| Goal | How it's met |
|---|---|
| **A backup within a second of saving** | FSEvents with a 0.1 s stream latency, a 0.4 s debounce, and rsync limited to the folders that changed. |
| **Least privilege** | Every rsync run is wrapped in a deny-by-default sandbox that can read one folder and write one folder. The app never needs Full Disk Access. |
| **Never lose data by accident** | Dry run before mirroring starts, large-deletion hold, empty-source hold, refusal of risky destinations, no re-creation of missing destinations. |
| **Keep working unattended** | Retries with back-off, full re-checks after sleep, mount and every 10 minutes, restart after a crash. |
| **Small and auditable** | About 1,150 lines of Swift for the app and sync logic, no third-party Swift packages, one external tool (Homebrew rsync). |

## 2. Repository layout

```
FolderMirror/
├── Package.swift                     Swift package: 1 library + 3 executables
├── Sources/
│   ├── FolderMirrorCore/             Sync logic (no UI)
│   │   ├── Config.swift              SyncPair, ConfigStore, PairValidator, Paths
│   │   ├── ChangePlanner.swift       Events → minimal set of folders to sync
│   │   ├── Sandbox.swift             Rsync detection, sandbox profile, rsync command line
│   │   └── SyncEngine.swift          Watching, scheduling, running, retries, guards, Log
│   ├── FolderMirror/                 Menu bar app
│   │   ├── App.swift                 Status item, menus, dialogs, wake/mount handling
│   │   └── LoginItem.swift           Start at Login (LaunchAgent)
│   ├── FolderMirrorChecks/main.swift End-to-end checks
│   └── FolderMirrorBench/main.swift  Benchmarks
├── Resources/Info.plist              App bundle metadata
├── scripts/
│   ├── build.sh                      Builds and ad-hoc signs build/FolderMirror.app
│   ├── install.sh                    Builds, copies to ~/Applications, launches
│   └── make-icon.swift               Draws the app icon
├── docs/                             This document, benchmarks, icon
└── .github/workflows/build.yml       CI: checks + app build
```

## 3. Architecture

```mermaid
flowchart LR
    subgraph App["FolderMirror.app (menu bar)"]
        UI[AppDelegate<br/>status icon, menus, dialogs]
        CS[ConfigStore<br/>config.json]
        E1[SyncEngine<br/>pair 1]
        E2[SyncEngine<br/>pair 2]
    end
    FS[(Source folder)] -- FSEvents --> E1
    E1 -- ChangePlanner --> P{scope}
    P --> SB["sandbox-exec -p profile"]
    SB --> R[Homebrew rsync]
    FS -. read only .-> R
    R -- write --> D[(Destination folder)]
    UI <--> CS
    UI <--> E1
    UI <--> E2
    NW[NSWorkspace<br/>wake, mount] --> UI
```

There is one `SyncEngine` per folder pair. Engines are independent: a failing pair doesn't block the others.

## 4. Components

### AppDelegate (`App.swift`)
- Creates the menu bar `NSStatusItem` and rebuilds its menu every time it opens (`menuNeedsUpdate`), so it always shows live state.
- Starts one engine per saved pair and redraws the icon when any engine's state changes.
- Listens for `didWake`, `didMount` and `sessionDidBecomeActive`, and asks every engine for a full sync 3 s later.
- Enforces a single running instance (by bundle identifier), because two watchers on the same folders would race.
- Runs the add-pair flow (two `NSOpenPanel`s → validation → confirmation → dry run) and the mirror on/off, allow-deletions and remove flows.
- Runs as an accessory app (`LSUIElement`), so there's no Dock icon.

### ConfigStore and SyncPair (`Config.swift`)
- `SyncPair` is `Codable`. Missing keys decode to defaults, so older or hand-edited files keep working.
- `ConfigStore` loads `config.json` once and writes it atomically on every change. If the file can't be parsed it records `loadError`, shows it in the menu, and **refuses to save**, so a typo never makes your pairs disappear.

### PairValidator (`Config.swift`)
Checks a new pair before it's saved. See [section 11](#11-safety-guards).

### SyncEngine (`SyncEngine.swift`)
The core. It owns the FSEvents stream, the pending-change list, the debounce and retry timers, the running `Process`, and the state. It's described in sections 5–12.

### ChangePlanner (`ChangePlanner.swift`)
A pure function that turns event paths into a `SyncScope` (`.full` or `.folders([...])`), plus the exclude matcher used to drop events early. See [section 7](#7-change-planning).

### Sandbox and Rsync (`Sandbox.swift`)
- `Rsync.install` finds Homebrew rsync (`/opt/homebrew` on Apple silicon, `/usr/local` on Intel), resolves its real path and reads its version.
- `Rsync.problem` reports a missing rsync or one older than 3.4.3.
- `Sandbox.profile` and `Sandbox.command` build the exact command (sections 8–9).

### Log (`SyncEngine.swift`)
Appends timestamped lines to `~/Library/Logs/FolderMirror.log` on a serial queue and rotates it to `.log.1` above 1 MB.

### LoginItem (`LoginItem.swift`)
Writes or removes a per-user LaunchAgent. See [section 15](#15-start-at-login).

## 5. Life of a sync

```mermaid
sequenceDiagram
    participant FS as File system
    participant E as SyncEngine
    participant P as ChangePlanner
    participant R as sandbox-exec + rsync
    FS->>E: FSEvents batch (paths + flags), ≤0.1 s after the write
    E->>E: drop excluded paths, append to `changed`
    E->>E: (re)start 0.4 s debounce
    Note over E: more events → debounce restarts
    E->>E: guards: rsync OK? source & destination exist?
    E->>P: changed paths
    P-->>E: .folders(["a/b", "c"]) or .full
    E->>E: guard: empty source + mirror + full → hold
    E->>R: run (QoS userInitiated)
    R-->>E: exit status + stderr
    alt 0 or 24
        E->>E: idle (24 → follow-up full sync in 1 s)
    else 25
        E->>E: needsConfirmation (deletion limit)
    else other
        E->>E: requeue changes, failed, retry with back-off
    end
    E->>E: if more changes arrived meanwhile → schedule again
```

Key details:

- **Only one rsync per pair at a time.** Events that arrive during a run accumulate. When the run finishes, the engine schedules another pass if anything is pending.
- **Nothing is dropped on failure.** The batch that was being synced goes back into the queue, and the next attempt is a full sync.
- **Burst protection.** If more than 10,000 paths pile up (unzipping, `git checkout`), the list is discarded and replaced with a single full sync, which keeps memory bounded.

### What triggers a full sync

| Trigger | Why |
|---|---|
| Engine start (app launch, resume, new pair) | Catch up on changes made while not running |
| Every 10 minutes (`safetyInterval`) | Safety net in case an event was missed |
| Wake from sleep, drive mounted, user session reactivated (+3 s) | Changes or reconnections while asleep |
| FSEvents flags `MustScanSubDirs`, `UserDropped`, `KernelDropped`, `RootChanged`, `Mount`, `Unmount` | The event stream itself says it lost detail |
| A change directly in the top-level folder | Its "containing folder" is the root |
| More than 64 separate folders changed | One pass is simpler and about as fast |
| Retry after an error, Sync Now, mirror toggled, deletions allowed | Make sure the destination fully matches |
| rsync exit 24 (files vanished mid-copy) | Pick up the final version of files that were being saved |

## 6. States

```mermaid
stateDiagram-v2
    [*] --> idle
    idle --> syncing: changes / full sync
    syncing --> idle: exit 0 / 24
    syncing --> needsConfirmation: exit 25 or empty source
    syncing --> failed: other exit code
    failed --> syncing: retry (back-off)
    idle --> waiting: source or destination missing
    waiting --> syncing: retry / drive mounted
    needsConfirmation --> syncing: new changes (limit still applies)
    needsConfirmation --> idle: user allows, or mirror turned off
    idle --> paused: Pause
    paused --> idle: Resume
```

| State | Menu bar icon | Pair icon | Meaning |
|---|---|---|---|
| `idle` | ⟳ outline | ✓ | Up to date |
| `syncing` | ⟳ filled circle | ⟳ | rsync running |
| `paused` | ⏸ (when all pairs are paused) | ⏸ | Not watching |
| `waiting(msg)` | ⟳ outline | 🕒 | Source or destination unavailable; retrying |
| `needsConfirmation(msg)` | ⟳ with ! | ✋ | Deletions held back; everything else still syncs |
| `failed(msg)` | ⟳ with ! | ⚠ | rsync failed; retrying with back-off |

The menu bar icon is a template image (SF Symbols), so it follows light and dark menu bars.

## 7. Change planning

`ChangePlanner.scope(changedPaths:root:exists:)`:

1. For each changed path, take its **containing folder**. Syncing the container (recursively) covers creation, modification, deletion and rename of the item.
2. If that folder no longer exists (a whole tree was deleted), climb to the nearest parent that does. Syncing it with `--delete` removes the vanished subtree from the destination.
3. If any path is outside the root, or resolves to the root itself, return `.full`.
4. Sort the folders and drop any folder whose parent is already in the set.
5. Return `.full` if more than 64 folders remain, otherwise `.folders(list)`.

**Example.** Root `/r`, events for `/r/a/b/x.txt`, `/r/a/y.txt`, `/r/c/gone/z.txt`, where `/r/c/gone` was deleted:

| Event | Container | After climbing | Kept? |
|---|---|---|---|
| `/r/a/b/x.txt` | `a/b` | `a/b` | no, covered by `a` |
| `/r/a/y.txt` | `a` | `a` | yes |
| `/r/c/gone/z.txt` | `c/gone` | `c` | yes |

Result: `.folders(["a", "c"])`.

**Exclude matching.** Events inside excluded folders are dropped before they're queued, so a `cargo build` writing thousands of files to `target/` causes no syncs at all. Matching is by path component (`node_modules/` matches `/x/node_modules/y`, not `/x/node_modules2/y`). Patterns with `*` aren't used for event filtering but still apply in rsync.

## 8. The rsync command

The full-sync command for a pair (line breaks added):

```
/usr/bin/sandbox-exec -p '<profile>' /opt/homebrew/bin/rsync
    -a --omit-dir-times --no-motd
    --modify-window=-1
    --delete --max-delete=500
    --exclude .DS_Store --exclude node_modules/ --exclude target/
    --exclude __pycache__/ --exclude .venv/ --exclude .build/
    /Users/me/Projects/ /Users/me/Backup/Projects/
```

A folder-only sync replaces the last line with:

```
    --relative /Users/me/Projects/./app/src/ /Users/me/Projects/./docs/ /Users/me/Backup/Projects/
```

| Flag | Why |
|---|---|
| `-a` | Recursive; keeps permissions, modification times, symlinks (as links), owner/group where permitted. |
| `--omit-dir-times` | Cloud drives (File Provider) often rewrite folder dates. Skipping them avoids rewriting every folder on every pass. |
| `--no-motd` | Quiet output. |
| `--modify-window=-1` | Compare modification times to the nanosecond. Only added when the destination keeps nanoseconds ([section 10](#10-timestamp-precision)). |
| `--delete` | Mirror mode only: remove destination files that no longer exist in the source. Deletions only happen inside the folders being synced. |
| `--max-delete=N` | Mirror mode only: stop deleting after N items in one run (exit 25). Left off for dry runs and for a one-time run the user approved. |
| `--exclude …` | Per-pair excludes (rsync pattern syntax). |
| `--relative` + `src/./sub/` | Recreates `sub` under the destination and limits the transfer, and any deletions, to that subtree. |
| `--dry-run --itemize-changes` | Dry runs only: lines starting with `*deleting` are counted. |

Not used, deliberately:
- **`--inplace`**: rsync writes to a temp file and renames it, so an interrupted copy never leaves a half-written file in the backup.
- **`-z`**: compression only slows down local copies.
- **`--checksum`**: it would read every file on every pass. Size plus nanosecond time is reliable for local copies.

The working directory is the destination, which keeps rsync's `getcwd()` inside the sandbox.

## 9. The sandbox

Every rsync run is wrapped in `sandbox-exec -p <profile>`. The profile is generated for each pair from fully resolved paths (`realpath`, so `/tmp` becomes `/private/tmp` and symlinks are followed), because the sandbox matches on real paths.

Profile for `~/Projects → ~/Library/CloudStorage/Drive/Projects`:

```scheme
(version 1)
(deny default)                                   ; everything not listed is refused
(import "system.sb")                             ; Apple's baseline: dyld, system libraries, locale
(allow process-fork)                             ; rsync forks a sender and a receiver
(allow process-exec (literal "/opt/homebrew/bin/rsync")
                    (literal "/opt/homebrew/Cellar/rsync/3.5.2/bin/rsync"))
(allow file-read* (subpath "/opt/homebrew"))     ; rsync and its Homebrew libraries
(allow signal (target children) (target same-sandbox))
(allow system-info)                              ; e.g. free disk space
(allow file-read-metadata)                       ; stat() anywhere: sizes and dates, never contents
(allow file-read* (subpath "/Users/me/Projects"))                                   ; source: read
(allow file-read* file-write* (subpath "/Users/me/Library/CloudStorage/Drive/Projects")) ; destination
(allow file-read-data (literal "/"))             ; parent folders: list names only
(allow file-read-data (literal "/Users"))
(allow file-read-data (literal "/Users/me"))
(allow file-read-data (literal "/Users/me/Library"))
(allow file-read-data (literal "/Users/me/Library/CloudStorage"))
(allow file-read-data (literal "/Users/me/Library/CloudStorage/Drive"))
```

**Why the parent folders are listed.** Since the 3.4 security releases, rsync opens the path to the source and destination one folder at a time instead of in one go, so a symlink swapped in mid-transfer can't redirect it. Opening a folder needs read access to it. `literal` grants exactly that one folder, never what's inside it.

**What it blocks** (all covered by the checks):
- Reading anything outside the source, including through a symlink inside the source pointing elsewhere, even with `-L`.
- Writing anything outside the destination, including through a symlink planted in the destination, even with `-K`.
- Running any other program (`/bin/sh`, `/bin/zsh`, …).

**Quoting.** Paths are embedded as SBPL string literals with `\` and `"` escaped. The checks run against a folder named `weird "name" \ dir`.

**Relationship to macOS privacy controls (TCC).** The sandbox only *removes* access. macOS privacy prompts still apply to the app as a whole: the first write into a cloud-storage provider shows "FolderMirror would like to access files managed by …". macOS attributes the rsync child processes to the app, which is why FolderMirror needs that one prompt and never Full Disk Access.

## 10. Timestamp precision

rsync decides whether a file changed by size and modification time. By default it compares **whole seconds**, so saving a file twice within one second without changing its size (say, `v1` → `v2`) would be missed.

`--modify-window=-1` makes rsync compare nanoseconds. That's only safe when the destination stores nanoseconds: on FAT/exFAT and some network shares every file would look different on every pass and be recopied.

So after the first successful full sync, the engine samples up to 50 regular files that exist on both sides with the same size and second:
- **One exact nanosecond match** proves the destination keeps nanoseconds. The engine switches to `--modify-window=-1` and runs one more full pass, which also refreshes files that earlier tools copied with truncated times.
- **Only mismatches** means whole seconds are kept.
- **Nothing comparable yet** means it checks again after the next full sync.

The result is logged: `timestamp precision: nanoseconds`.

## 11. Safety guards

| Guard | Trigger | Behaviour | How to resolve |
|---|---|---|---|
| **Pair validation** | Adding a pair | Refuses pairs that are the same, nested, duplicate, overlap another pair's source, or have a protected destination: `/`, `/Users`, system folders, `/Volumes/*` roots, the home folder, Desktop, Documents, Downloads, Library, `~/Library/CloudStorage/*` roots, iCloud Drive root, Pictures, Movies, Music, Public | Pick or create a dedicated subfolder |
| **Deletion preview** | Adding a mirrored pair, or turning mirror on | A sandboxed dry run counts `*deleting` lines. If any, a critical alert shows the count and defaults to Cancel | Confirm or cancel |
| **Large-deletion hold** | One run would delete more than `maxDeletions` (default 500) | rsync stops deleting (exit 25), copies everything else, and the pair shows ✋. Later runs keep copying under the same limit | Menu → **Allow Deletions and Sync…** (shows a fresh count), or turn mirror off |
| **Empty-source hold** | Mirror on, full sync, source empty (ignoring `.DS_Store`/`.localized`) but destination not | Nothing runs, pair shows ✋ | Allow once, or wait for the drive or cloud folder to appear |
| **Missing source or destination** | Folder doesn't exist | Never created. The pair shows 🕒 and retries; a mount triggers an immediate retry | Reconnect the drive |
| **Broken settings** | `config.json` unparsable | Shown in the menu; saving and adding are disabled until fixed | Fix the JSON, reopen the app |
| **Single instance** | A second copy launches | It quits immediately | — |

## 12. Errors and recovery

**rsync exit codes**

| Code | Meaning | FolderMirror's reaction |
|---|---|---|
| 0 | Success | `idle` |
| 23 | Partial transfer (some files unreadable) | `failed`, requeue, retry |
| 24 | Source files vanished during the transfer | Success, plus a follow-up full sync after 1 s |
| 25 | `--max-delete` limit reached | `needsConfirmation` |
| other / signal | Error, or killed | `failed`, requeue, retry |

**Retry schedule** (failed and waiting): 3 s → 10 s → 30 s → 60 s → then every 5 minutes. A success resets it, and new file events can trigger an earlier attempt.

**Crash recovery.** With Start at Login on, launchd restarts the app if it exits abnormally (`KeepAlive.SuccessfulExit = false`). Choosing Quit exits normally, so it stays quit. On restart the engine does a full sync, so no change is lost.

**Interrupted copies.** rsync writes each file to a hidden temporary file and renames it when complete, so the destination never holds a half-written file. Quitting mid-sync sends SIGTERM to rsync.

**Error details.** The menu shows the last meaningful line of rsync's error output. The log has the full output.

## 13. Configuration

`~/Library/Application Support/FolderMirror/config.json` is an array of pairs:

```json
[
  {
    "destination" : "/Users/me/Library/CloudStorage/Drive/Projects",
    "excludes" : [".DS_Store", "node_modules/", "target/", "__pycache__/", ".venv/", ".build/"],
    "id" : "8F0C6C61-3C7E-4F57-9C63-0E2B7B8A1D10",
    "maxDeletions" : 500,
    "mirrorDeletions" : true,
    "paused" : false,
    "source" : "/Users/me/Projects"
  }
]
```

| Key | Type | Default | Notes |
|---|---|---|---|
| `source` | string | required | Folder to back up |
| `destination` | string | required | Where the copy goes |
| `mirrorDeletions` | bool | `true` | Also delete files removed from the source |
| `excludes` | [string] | see above | rsync `--exclude` patterns. A trailing `/` matches folders only |
| `maxDeletions` | int | `500` | Large-deletion hold threshold; `0` disables it |
| `paused` | bool | `false` | |
| `id` | UUID | generated | |

Edit it from the menu (**Edit Settings File…**), then quit and reopen the app.

## 14. Files on disk

| Path | Purpose |
|---|---|
| `~/Applications/FolderMirror.app` | The app (installed by `install.sh`) |
| `~/Library/Application Support/FolderMirror/config.json` | Folder pairs |
| `~/Library/Logs/FolderMirror.log` (+ `.log.1`) | Log, rotated at 1 MB |
| `~/Library/LaunchAgents/io.github.foldermirror.plist` | Only when Start at Login is on |

The app never writes anywhere else, except into destinations you chose.

**Example log:**
```
2026-11-12 21:32:26 FolderMirror 1.0.0 started (rsync 3.5.2)
2026-11-12 21:32:27 [Projects → Projects] synced (full, 0.09s)
2026-11-12 21:32:27 [Projects → Projects] timestamp precision: nanoseconds
2026-11-12 21:32:42 [Projects → Projects] synced (1 folder(s), 0.06s)
```

## 15. Start at Login

FolderMirror uses a per-user **LaunchAgent** rather than `SMAppService`, because `SMAppService` requires a properly signed app and FolderMirror ships as an ad-hoc signed build.

```xml
Label                   io.github.foldermirror
ProgramArguments        [<app>/Contents/MacOS/FolderMirror]
RunAtLoad               true
KeepAlive               { SuccessfulExit: false }   restart after crashes, not after Quit
LimitLoadToSessionType  Aqua                        only in a GUI login session
ProcessType             Interactive
```

The plist takes effect at the next login. If you move the app, toggle Start at Login off and on so the path is updated.

## 16. Threading

- **Main queue**: all engine state, FSEvents callbacks (`FSEventStreamSetDispatchQueue(.main)`), timers, debounce and retries, and all UI. Running everything on one queue avoids locks in the engine.
- **rsync** runs as a child process. Its stderr is collected by a pipe handler into a lock-protected, 64 KB-capped buffer. The termination handler hops back to the main queue.
- **Background queues**: dry runs (`deletionCount`) and the timestamp-precision sampling, with results delivered on main.
- **Log** writes go through their own serial queue.

## 17. macOS permissions

| Prompt | When | Needed? |
|---|---|---|
| "FolderMirror would like to access files managed by *Provider*" | First write into a cloud-storage folder | Yes, for that provider |
| Folder access (Desktop, Documents, Downloads, external volumes) | First sync involving those locations | Yes, if you pick them as a source |
| Full Disk Access | — | **Never** |

Grants are stored against the app's code signature. Rebuilding changes the ad-hoc signature, and macOS may ask again.

## 18. Building, signing and CI

- `swift build` builds everything. `scripts/build.sh` builds the `FolderMirror` product in release mode, assembles `build/FolderMirror.app`, draws the icon (`make-icon.swift` → `iconutil`), and signs it ad hoc with the hardened runtime (`codesign --sign - --options runtime`).
- The icon is drawn in code rather than with SF Symbols, whose licence doesn't allow them in app icons. The menu bar uses SF Symbols, which is permitted.
- **CI** (`.github/workflows/build.yml`, macOS 15 runner): installs Homebrew rsync, runs `FolderMirrorChecks`, builds the app and uploads it as an artifact.
- **Requirements**: macOS 13+, Swift 5.9+ toolchain, Homebrew rsync ≥ 3.4.3.

## 19. Testing

`swift run -c release FolderMirrorChecks` runs 57 end-to-end checks against temporary folders, using the real rsync, the real sandbox and real FSEvents:

| Area | What's verified |
|---|---|
| Change planner | Containing folder, climbing past deleted folders, collapsing nested folders, root and outside paths force a full sync, the 64-folder cap, exclude matching without false positives |
| Settings | Defaults for missing keys, round-trip, a broken file is reported and never overwritten |
| Validation | Normal and cloud-subfolder pairs accepted; same, nested, Documents, cloud root, home, overlapping, duplicate and missing folders rejected |
| Sandboxed rsync | Full copy with quotes and backslashes in paths, mirror deletes, copy-only keeps, excludes, folder-only sync stays in its folder, both symlink escape attempts blocked, the deletion limit (exit 25) and allowing it once |
| Timestamp detection | Exact match → nanoseconds, only truncated → seconds, nothing to compare → undecided |
| Dry run | Counts deletions and changes nothing |
| Live engine | Initial sync, nanosecond detection, new file, same-size edit, folder delete, rename, excluded folder ignored, mirror off and on, destination unplugged and back, empty-source hold and release |

The checks are a plain executable rather than XCTest, because the Command Line Tools ship without XCTest and Swift Testing. That way they run anywhere `swift` does.

Benchmarks: `swift run -c release FolderMirrorBench` ([BENCHMARKS.md](BENCHMARKS.md)).

## 20. Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| "Homebrew rsync not found" | rsync not installed | `brew install rsync`, reopen the app |
| Stuck on "Syncing…" at first run | macOS permission prompt waiting (possibly behind other windows) | Find the prompt and click Allow |
| "Operation not permitted" in the log | Permission denied, or the destination is on a volume macOS blocks | System Settings → Privacy & Security → Files and Folders → FolderMirror |
| ✋ "More than 500 items would be deleted" | A big delete or rename in the source | Check it was intentional → Allow Deletions and Sync… |
| ✋ "The source folder is empty" | Drive not mounted, cloud folder not downloaded | Reconnect, or allow if you really emptied it |
| 🕒 "Destination not available" | External drive unplugged | Plug it in; sync resumes automatically |
| Every file recopied on every pass | Destination doesn't keep timestamps at all (some network shares) | Use an APFS/HFS+ or cloud-drive destination |
| Changes to excludes don't apply | Settings are read at launch | Quit and reopen FolderMirror |

The log (**Show Log**) records every sync with its scope and duration, and the full rsync output for every failure.

## 21. Limitations and possible improvements

**Limitations**
- **One-way.** Edits made in the destination aren't copied back, and in mirror mode they're overwritten.
- **No versions.** FolderMirror keeps one copy. Use a destination with version history, or Time Machine.
- **Glob excludes** (patterns with `*`) are applied by rsync but don't suppress file events, so they can still trigger a (cheap) sync.
- **Sandbox runtime.** Apple marks `sandbox-exec` as deprecated, though it still ships with macOS. If it were ever removed, rsync couldn't be started and each pair would show an error. FolderMirror never falls back to running rsync unsandboxed.
- **Signing.** The app is ad-hoc signed; macOS permission grants may need re-approving after a rebuild.

**Possible improvements**
- A settings window for excludes and the deletion limit (today: the JSON file).
- Notifications for held deletions and repeated failures.
- Developer ID signing and notarization for downloadable releases.
- An option to keep deleted files in a dated archive folder instead of removing them (`--backup --backup-dir`).
