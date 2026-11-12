# FolderMirror benchmarks

All numbers come from the included benchmark program, which uses the same sandboxed rsync command and sync engine as the app:

```bash
swift run -c release FolderMirrorBench          # full run, about 3 minutes
swift run -c release FolderMirrorBench --quick  # smaller trees, about 30 seconds
```

It builds synthetic folder trees in a temporary directory, times them, prints Markdown tables, and deletes everything afterwards.

## Test machine

| | |
|---|---|
| Mac | Apple M4, 16 GB RAM |
| macOS | 27.0.1 |
| rsync | 3.5.2 (Homebrew) |
| Disk | Internal SSD (APFS). Source and destination on the same disk |
| Date | 12 November 2026 |

## Summary

| Question | Answer |
|---|---|
| How long from saving a file to its copy existing? | **462 ms median, 466 ms 95th percentile.** 400 ms of that is the deliberate debounce |
| Does a quick, same-size edit within one second get copied? | **Yes, in 463 ms**, thanks to nanosecond comparison |
| How long does a delete take to reach the copy? | **460 ms** |
| How much does the sandbox cost? | **Nothing measurable** up to 50,000 files; about 60 ms on a 100,000-file full scan |
| How fast are large files copied? | **873 MB/s** (1 GB of random data) |
| Cost of a change in a huge tree? | **About 130 ms** per targeted sync, whether the tree has 10,000 or 100,000 files |
| The app's own footprint? | **About 23 MB of memory, 0% CPU when idle.** App bundle 664 KB |

## 1. Sync time by folder size

Trees of 4 KB files, 100 files per folder.

| Files | Data | First copy | Nothing changed (full scan) | One folder changed (targeted) | Full scan without sandbox |
|---:|---:|---:|---:|---:|---:|
| 1,000 | 4 MB | 259 ms | 68 ms | 67 ms | 66 ms |
| 10,000 | 39 MB | 2.30 s | 130 ms | 130 ms | 130 ms |
| 50,000 | 195 MB | 10.07 s | 196 ms | 129 ms | 197 ms |
| 100,000 | 391 MB | 20.36 s | 390 ms | 132 ms | 330 ms |

*Medians of 5 runs, except "First copy" (one run).*

**Reading the table:**
- **First copy** grows linearly at roughly 5,000 small files per second. Creating files is the bottleneck here, not reading or comparing them. It only happens once per pair.
- **Full scan** is the cost of the start-up check, the 10-minute safety pass, and recovery passes. It stays under half a second even at 100,000 files.
- **Targeted** syncs are what nearly every save triggers. Their cost is flat at about 130 ms, mostly fixed process start-up (sandbox-exec, then rsync's sender and receiver), so a single change costs the same regardless of tree size. From about 50,000 files they're clearly cheaper than a full scan.
- **Sandbox overhead** is within measurement noise up to 50,000 files. At 100,000 files it adds about 60 ms to a full scan, a small price for confining every copy to two folders.

## 2. Large-file throughput

| File | Time | Throughput |
|---:|---:|---:|
| 1,024 MB of random data | 1.17 s | 873 MB/s |

This is a single sandboxed rsync copy between two folders on the internal SSD. Expect the destination's speed to dominate for external drives (typically 100–1,000 MB/s) and for network shares.

## 3. Save-to-copy latency

The real `SyncEngine`, watching a 10,000-file tree, measured from the write returning to the change being visible in the destination. 30 runs each.

| Change | Median | 95th percentile |
|---|---:|---:|
| New file | 462 ms | 466 ms |
| Same-size edit within the same second | 463 ms | 466 ms |
| Delete | 460 ms | 463 ms |
| Burst of 5,000 new files at once | 2.13 s until all were copied | |

**Where the time goes** (about 460 ms in total):
1. FSEvents delivers the event: up to about 100 ms (stream latency 0.1 s).
2. Debounce: 400 ms after the last event. This groups the several writes most editors make for a single save, such as a temp file, a rename and attribute updates, into one sync.
3. Targeted rsync of the changed folder: about 60 ms for a small folder.

The debounce is the main cost and is deliberate: a shorter one would often sync half-saved files and then sync again. The tight spread between median and 95th percentile shows the timing is predictable.

The 5,000-file burst (like unzipping an archive or switching git branches) took just over 2 seconds end to end, and most of that is writing 5,000 files into the destination.

## 4. Real-world: Proton Drive destination

Measured by hand on the same Mac, mirroring `~/Projects` into a Proton Drive folder (`~/Library/CloudStorage/ProtonDrive-…/Projects`):

| Change | Visible in the Proton Drive folder after |
|---|---:|
| New file (in a new subfolder) | 0.65 s |
| Same-size edit within one second | 0.51 s |
| Deleted folder | 0.54 s |

The cloud provider then uploads the file in the background on its own schedule. FolderMirror's job ends when the file is in the local Proton Drive folder.

## 5. App footprint

Measured on the running app while idle, mirroring one pair:

| Metric | Value |
|---|---:|
| Memory (physical footprint) | 23 MB |
| CPU when idle | 0.0% |
| App bundle on disk | 664 KB (390 KB executable) |

## Notes and caveats

- Synthetic trees have uniform 4 KB files. Real projects mix tiny and large files, so times will differ, but the shape of the curves holds.
- Source and destination share one SSD. A slower destination raises the first-copy and throughput numbers, but barely affects latency for small edits.
- The file-system cache was warm (realistic for repeated syncs). A cold first scan after reboot is slower.
- Below about 10,000 files every rsync run costs a fixed 60–130 ms to start up, and where in that range it lands varies from run to run. A repeat run measured the 1,000-file full scan at 132 ms instead of 68 ms.
- Your numbers will vary. Run `FolderMirrorBench` and compare on your own hardware.
