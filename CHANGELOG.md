# Changelog

## 1.0.0 — 2026-11-12

First public release.

- Menu bar app with a status icon and per-pair menus.
- Add folder pairs graphically; mirror deletions on by default, switchable per pair.
- Every rsync run is sandboxed to the pair's source (read) and destination (write).
- Folder-level incremental syncs, nanosecond timestamp comparison where supported.
- Safety: deletion dry run before mirroring, large-deletion hold (default 500), empty-source hold, risky destinations refused.
- Recovery: retries with back-off, waits for unplugged destinations, full re-check after sleep, drive mount and every 10 minutes.
- Start at Login, log rotation, end-to-end checks (`swift run FolderMirrorChecks`).
- Benchmarks (`swift run -c release FolderMirrorBench`), technical documentation and benchmark notes in `docs/`.
