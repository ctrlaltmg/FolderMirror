// End-to-end checks for FolderMirrorCore, run against temporary folders with the real rsync,
// the real macOS sandbox and real FSEvents.   Usage: swift run FolderMirrorChecks
import FolderMirrorCore
import Foundation

let fm = FileManager.default
let root = Paths.real(NSTemporaryDirectory()) + "/FolderMirrorChecks-\(getpid())"
try? fm.removeItem(atPath: root)
try! fm.createDirectory(atPath: root, withIntermediateDirectories: true)
Log.url = URL(fileURLWithPath: root + "/checks.log")
defer { try? fm.removeItem(atPath: root) }

var passed = 0, failed = 0
func check(_ name: String, _ ok: @autoclosure () -> Bool) {
    if ok() { passed += 1; print("  ✓ \(name)") } else { failed += 1; print("  ✗ \(name)") }
}
func section(_ name: String) { print("\n\(name)") }

func mkdir(_ p: String) { try! fm.createDirectory(atPath: p, withIntermediateDirectories: true) }
func write(_ p: String, _ s: String = "x") {
    mkdir((p as NSString).deletingLastPathComponent)
    try! s.write(toFile: p, atomically: false, encoding: .utf8)
}
func exists(_ p: String) -> Bool { fm.fileExists(atPath: p) }
func read(_ p: String) -> String? { try? String(contentsOfFile: p, encoding: .utf8) }
func fresh(_ name: String) -> (String, String) {
    let base = root + "/" + name
    mkdir(base + "/src"); mkdir(base + "/dst")
    return (base + "/src", base + "/dst")
}

/// Runs rsync in the sandbox exactly as the app does. Returns the exit status.
@discardableResult
func rsync(_ pair: SyncPair, _ scope: SyncScope = .full, extra: [String] = [], limit: Bool = true) -> Int32 {
    var args = Sandbox.command(for: pair, rsync: Rsync.install!, scope: scope, enforceDeleteLimit: limit)
    if !extra.isEmpty { args.insert(contentsOf: extra, at: 5) }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: args[0])
    p.arguments = Array(args.dropFirst())
    p.currentDirectoryURL = URL(fileURLWithPath: Paths.real(pair.destination))
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try! p.run()
    p.waitUntilExit()
    return p.terminationStatus
}

/// Spins the main run loop until `cond` holds or the timeout passes.
@discardableResult
func waitUntil(_ timeout: TimeInterval, _ cond: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if cond() { return true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
    return cond()
}

// MARK: -

section("rsync")
if let problem = Rsync.problem {
    print("  ✗ \(problem)")
    exit(1)
}
print("  using \(Rsync.install!.path) \(Rsync.install!.version)")

section("Change planner")
do {
    let r = "/r"
    let has: (String) -> Bool = { ["/r/a", "/r/a/b", "/r/c"].contains($0) }
    check("file change syncs its folder", ChangePlanner.scope(changedPaths: ["/r/a/b/f.txt"], root: r, exists: has) == .folders(["a/b"]))
    check("change at the top level syncs everything", ChangePlanner.scope(changedPaths: ["/r/f.txt"], root: r, exists: has) == .full)
    check("deleted folder climbs to nearest existing parent", ChangePlanner.scope(changedPaths: ["/r/a/gone/x/f"], root: r, exists: has) == .folders(["a"]))
    check("nested folders collapse into the parent", ChangePlanner.scope(changedPaths: ["/r/a/f", "/r/a/b/g", "/r/c/h"], root: r, exists: has) == .folders(["a", "c"]))
    check("path outside the source forces a full sync", ChangePlanner.scope(changedPaths: ["/other/f"], root: r, exists: has) == .full)
    check("similar prefix is not treated as inside", ChangePlanner.scope(changedPaths: ["/rr/a/f"], root: r, exists: has) == .full)
    let many = (0..<100).map { "/r/d\($0)/f" }
    check("very many folders fall back to full", ChangePlanner.scope(changedPaths: many, root: r, exists: { _ in true }) == .full)
    let ex = SyncPair.defaultExcludes
    check("excluded folder is ignored", ChangePlanner.isExcluded("/r/app/node_modules/x/y.js", excludes: ex))
    check("excluded file name is ignored", ChangePlanner.isExcluded("/r/a/.DS_Store", excludes: ex))
    check("similar names are not excluded", !ChangePlanner.isExcluded("/r/targets/x", excludes: ex))
}

section("Settings file")
do {
    let json = #"[{"source":"/a","destination":"/b"}]"#.data(using: .utf8)!
    let pairs = try? JSONDecoder().decode([SyncPair].self, from: json)
    check("missing fields get defaults (mirror on)", pairs?.first?.mirrorDeletions == true && pairs?.first?.maxDeletions == SyncPair.defaultMaxDeletions)
    let dir = URL(fileURLWithPath: root + "/cfg")
    let store = ConfigStore(directory: dir)
    store.add(SyncPair(source: "/a", destination: "/b"))
    check("settings round-trip", ConfigStore(directory: dir).pairs.count == 1)
    write(dir.path + "/config.json", "{ broken")
    let broken = ConfigStore(directory: dir)
    check("broken file is reported, not overwritten", broken.loadError != nil && !broken.save() && read(dir.path + "/config.json") == "{ broken")
}

section("Pair validation")
do {
    let home = root + "/home"
    for d in ["Documents", "Desktop", "Library/CloudStorage/Drive-x/Backups", "Projects/app/sub", "Backup"] { mkdir(home + "/" + d) }
    func ok(_ s: String, _ d: String, _ existing: [SyncPair] = []) -> Bool {
        (try? PairValidator.validate(source: home + "/" + s, destination: home + "/" + d, existing: existing, home: home)) != nil
    }
    check("normal pair accepted", ok("Projects", "Backup"))
    check("cloud subfolder accepted", ok("Projects", "Library/CloudStorage/Drive-x/Backups"))
    check("same folder rejected", !ok("Projects", "Projects"))
    check("nested rejected", !ok("Projects", "Projects/app") && !ok("Projects/app", "Projects"))
    check("Documents rejected", !ok("Projects", "Documents"))
    check("cloud drive root rejected", !ok("Projects", "Library/CloudStorage/Drive-x"))
    check("home folder rejected", (try? PairValidator.validate(source: home + "/Projects", destination: home, existing: [], home: home)) == nil)
    let other = SyncPair(source: home + "/Backup", destination: home + "/Desktop")
    check("destination over another pair's source rejected", !ok("Projects", "Backup", [other]))
    check("duplicate rejected", !ok("Projects", "Backup", [SyncPair(source: home + "/Projects", destination: home + "/Backup")]))
    check("missing folder rejected", !ok("Projects", "Nope"))
}

section("Sandboxed rsync")
do {
    let (src, dst) = fresh("weird \"name\" \\ dir")
    write(src + "/a.txt", "hello"); write(src + "/sub/b.txt"); write(src + "/.DS_Store"); write(src + "/node_modules/m/x.js")
    write(dst + "/stale.txt")
    var pair = SyncPair(source: src, destination: dst)
    check("full sync succeeds (quotes and backslashes in path)", rsync(pair) == 0)
    check("files copied", read(dst + "/a.txt") == "hello" && exists(dst + "/sub/b.txt"))
    check("mirror removes extra files", !exists(dst + "/stale.txt"))
    check("excluded items skipped", !exists(dst + "/.DS_Store") && !exists(dst + "/node_modules"))

    pair.mirrorDeletions = false
    write(dst + "/keep.txt")
    rsync(pair)
    check("copy-only keeps extra files", exists(dst + "/keep.txt"))
    pair.mirrorDeletions = true

    // Targeted sync only touches the folders it's given.
    write(src + "/sub/new.txt"); write(src + "/other/o.txt"); write(dst + "/sub/old.txt"); write(dst + "/elsewhere.txt")
    check("folder-only sync succeeds", rsync(pair, .folders(["sub"])) == 0)
    check("folder-only sync copies inside the folder", exists(dst + "/sub/new.txt"))
    check("folder-only sync deletes inside the folder", !exists(dst + "/sub/old.txt"))
    check("folder-only sync leaves other folders alone", !exists(dst + "/other/o.txt") && exists(dst + "/elsewhere.txt"))

    // Escape attempts.
    let outside = root + "/outside"; mkdir(outside); write(outside + "/secret.txt", "secret")
    try! fm.createSymbolicLink(atPath: src + "/link", withDestinationPath: outside)
    rsync(pair, extra: ["-L"])  // follow symlinks: would read outside the source
    check("can't read through a symlink out of the source", !exists(dst + "/link/secret.txt"))
    try! fm.removeItem(atPath: src + "/link")
    rsync(pair)
    try! fm.createSymbolicLink(atPath: dst + "/evil", withDestinationPath: outside)
    write(src + "/evil/pwn.txt")
    rsync(pair, extra: ["-K"])  // keep dirlinks: would write through the destination symlink
    check("can't write through a symlink out of the destination", !exists(outside + "/pwn.txt"))

    // Large-deletion guard.
    let (s2, d2) = fresh("guard")
    for i in 0..<20 { write(d2 + "/old\(i)") }
    write(s2 + "/keep")
    var g = SyncPair(source: s2, destination: d2); g.maxDeletions = 5
    check("deletion limit stops a big delete (exit 25)", rsync(g) == Rsync.Exit.maxDeleteHit)
    check("deletion limit still copies new files", exists(d2 + "/keep"))
    check("allowing once deletes them", rsync(g, limit: false) == 0 && !exists(d2 + "/old19"))
}

section("Timestamp precision")
do {
    func setTime(_ p: String, _ sec: Int, _ nsec: Int) {
        var t = [timespec(tv_sec: sec, tv_nsec: nsec), timespec(tv_sec: sec, tv_nsec: nsec)]
        _ = utimensat(AT_FDCWD, p, &t, 0)
    }
    let (src, dst) = fresh("precision")
    for n in ["a", "b"] { write(src + "/" + n); write(dst + "/" + n) }
    setTime(src + "/a", 1_700_000_000, 123_456_789); setTime(dst + "/a", 1_700_000_000, 0)
    setTime(src + "/b", 1_700_000_000, 987_654_321); setTime(dst + "/b", 1_700_000_000, 987_654_321)
    check("one exact match means nanoseconds are kept", SyncEngine.destinationKeepsNanoseconds(source: src, destination: dst, excludes: []) == true)
    setTime(dst + "/b", 1_700_000_000, 0)
    check("only truncated copies means whole seconds", SyncEngine.destinationKeepsNanoseconds(source: src, destination: dst, excludes: []) == false)
    let (s2, d2) = fresh("precision-empty")
    check("nothing to compare yet", SyncEngine.destinationKeepsNanoseconds(source: s2, destination: d2, excludes: []) == nil)
}

section("Dry run")
do {
    let (src, dst) = fresh("dry")
    write(src + "/a"); write(dst + "/x"); write(dst + "/y")
    var count: Int?? = .none
    SyncEngine.deletionCount(for: SyncPair(source: src, destination: dst)) { count = .some($0) }
    waitUntil(20) { count != nil }
    check("dry run counts deletions", count == .some(2))
    check("dry run changes nothing", exists(dst + "/x") && !exists(dst + "/a"))
}

section("Live engine (FSEvents)")
do {
    let (src, dst) = fresh("live")
    write(src + "/start.txt")
    let engine = SyncEngine(pair: SyncPair(source: src, destination: dst))
    engine.start()
    check("initial full sync", waitUntil(20) { exists(dst + "/start.txt") && engine.state == .idle })
    check("nanosecond timestamps detected (APFS)", waitUntil(5) { engine.nanosecondTimes })
    _ = waitUntil(2) { engine.state == .idle && !engine.isBusy }

    var t = Date()
    write(src + "/deep/er/saved.txt", "v1")
    check("new file copied", waitUntil(10) { read(dst + "/deep/er/saved.txt") == "v1" })
    print(String(format: "    (save → copy: %.2fs)", Date().timeIntervalSince(t)))

    write(src + "/deep/er/saved.txt", "v2")
    check("edit copied", waitUntil(10) { read(dst + "/deep/er/saved.txt") == "v2" })

    t = Date()
    try! fm.removeItem(atPath: src + "/deep")
    check("deleted folder removed", waitUntil(10) { !exists(dst + "/deep") })
    print(String(format: "    (delete → removed: %.2fs)", Date().timeIntervalSince(t)))

    try! fm.moveItem(atPath: src + "/start.txt", toPath: src + "/renamed.txt")
    check("rename mirrored", waitUntil(10) { exists(dst + "/renamed.txt") && !exists(dst + "/start.txt") })

    write(src + "/node_modules/pkg/big.js")
    _ = waitUntil(2) { false }
    check("excluded folder not copied", !exists(dst + "/node_modules"))

    engine.setMirrorDeletions(false)
    _ = waitUntil(5) { engine.state == .idle }
    try! fm.removeItem(atPath: src + "/renamed.txt")
    write(src + "/marker.txt")
    _ = waitUntil(10) { exists(dst + "/marker.txt") }
    _ = waitUntil(1) { false }
    check("mirror off: deletions are not copied", exists(dst + "/renamed.txt"))
    engine.setMirrorDeletions(true)
    check("mirror back on: destination matches again", waitUntil(10) { !exists(dst + "/renamed.txt") })

    // Destination disappears (drive unplugged) and comes back.
    let moved = dst + "-away"
    try! fm.moveItem(atPath: dst, toPath: moved)
    write(src + "/while-away.txt")
    check("missing destination → waiting", waitUntil(10) { if case .waiting = engine.state { return true }; return false })
    check("nothing recreated at the old path", !exists(dst))
    try! fm.moveItem(atPath: moved, toPath: dst)
    check("recovers when it's back", waitUntil(20) { exists(dst + "/while-away.txt") && engine.state == .idle })

    // Source emptied (e.g. cloud folder not downloaded yet) must not wipe the backup.
    for f in try! fm.contentsOfDirectory(atPath: src) { try! fm.removeItem(atPath: src + "/" + f) }
    engine.requestFullSync()
    check("empty source is held, not mirrored", waitUntil(10) { if case .needsConfirmation = engine.state { return true }; return false })
    check("backup still intact", exists(dst + "/while-away.txt"))
    engine.allowDeletionsAndSync()
    check("after allowing, it mirrors", waitUntil(10) { !exists(dst + "/while-away.txt") })

    engine.stop()
}

print("\n\(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
