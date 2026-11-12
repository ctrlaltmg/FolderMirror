# Security

FolderMirror copies and deletes files, so bugs can cost data. If you find a security problem, please report it privately through a [security advisory](../../security/advisories/new) rather than a public issue.

## What a sync can touch

Every copy runs Homebrew `rsync` inside a macOS sandbox profile generated for that folder pair (`Sources/FolderMirrorCore/Sandbox.swift`). Everything is denied except:

| Allowed | Why |
|---|---|
| Read the source folder | to copy it |
| Read and write the destination folder | to update the copy |
| Open each parent folder of those two (names only, never the files inside) | rsync 3.5 walks the path one folder at a time to block symlink tricks |
| Read file metadata (size, dates) | needed by the system loader and rsync |
| Read rsync's own Homebrew install | to run it |

The end-to-end checks confirm that symlinks can't be used to read outside the source or write outside the destination.

The app itself never asks for Full Disk Access. macOS may ask once before it can write to a cloud drive.

## Guards against losing data

- **Before mirroring starts** (or is switched on), a sandboxed dry run counts what would be deleted in the destination and asks.
- **Large deletions** (more than `maxDeletions`, default 500, in one run) are held back until you approve them in the menu. Everything else is still copied.
- **An empty source** never wipes a non-empty destination. That usually means a drive isn't mounted or a cloud folder hasn't downloaded yet.
- **A missing destination** is never recreated. FolderMirror waits for it to come back, so it doesn't fill your internal disk when an external drive is unplugged.
- **Folder pairs are refused** when they're the same, nested, overlap another pair, or point at the home folder, Documents, Desktop, system folders, or the root of a cloud drive or volume.
- **A broken settings file** is reported and never overwritten.

## Dependencies

Only Homebrew rsync (3.4.3 or newer, for the 2025–2026 CVE fixes) and its Homebrew libraries. Keep them current with `brew upgrade rsync`.
