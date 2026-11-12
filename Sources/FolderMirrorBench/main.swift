// Reproducible benchmarks for FolderMirrorCore.   Usage: swift run -c release FolderMirrorBench [--quick]
//
// Everything runs in a temporary folder on the internal disk with the same sandboxed rsync
// command the app uses. Results are printed as Markdown tables.
import FolderMirrorCore
import Foundation

let quick = CommandLine.arguments.contains("--quick")
let fm = FileManager.default
let root = Paths.real(NSTemporaryDirectory()) + "/FolderMirrorBench-\(getpid())"
try? fm.removeItem(atPath: root)
try! fm.createDirectory(atPath: root, withIntermediateDirectories: true)
Log.url = URL(fileURLWithPath: root + "/bench.log")
defer { try? fm.removeItem(atPath: root) }

guard Rsync.problem == nil, let rsync = Rsync.install else {
    print(Rsync.problem ?? "rsync missing"); exit(1)
}

// MARK: - Helpers

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
func median(_ xs: [Double]) -> Double { let s = xs.sorted(); return s[s.count / 2] }
func p95(_ xs: [Double]) -> Double { let s = xs.sorted(); return s[min(s.count - 1, Int(Double(s.count) * 0.95))] }
func ms(_ s: Double) -> String { s < 1 ? String(format: "%.0f ms", s * 1000) : String(format: "%.2f s", s) }

func sh(_ cmd: String) -> String {
    let p = Process(), o = Pipe()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", cmd]
    p.standardOutput = o
    try! p.run(); p.waitUntilExit()
    return String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Creates `files` files of `size` bytes, 100 per folder, two folder levels deep.
func makeTree(_ path: String, files: Int, size: Int) {
    let data = Data(repeating: 0x61, count: size)
    for i in 0..<files {
        let dir = "\(path)/d\(i / 1000)/e\(i / 100 % 10)"
        if i % 100 == 0 { try! fm.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        fm.createFile(atPath: "\(dir)/f\(i).txt", contents: data)
    }
}

/// Times one rsync run (median of `runs`). `sandboxed: false` runs the same rsync without sandbox-exec.
func timeRsync(_ pair: SyncPair, scope: SyncScope = .full, sandboxed: Bool = true, runs: Int = 1) -> Double {
    var times: [Double] = []
    for _ in 0..<runs {
        var args = Sandbox.command(for: pair, rsync: rsync, scope: scope, nanosecondTimes: true)
        if !sandboxed { args.removeFirst(3) }  // drop "sandbox-exec -p <profile>"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: args[0])
        p.arguments = Array(args.dropFirst())
        p.currentDirectoryURL = URL(fileURLWithPath: Paths.real(pair.destination))
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let t = now()
        try! p.run(); p.waitUntilExit()
        times.append(now() - t)
        precondition(p.terminationStatus == 0, "rsync failed with \(p.terminationStatus)")
    }
    return median(times)
}

func waitUntil(_ timeout: Double, _ cond: () -> Bool) -> Bool {
    let end = now() + timeout
    while now() < end {
        if cond() { return true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.002))
    }
    return cond()
}

// MARK: - Machine

let chip = sh("sysctl -n machdep.cpu.brand_string")
let ram = (Int(sh("sysctl -n hw.memsize")) ?? 0) / 1_073_741_824
print("## Machine\n")
print("- \(chip), \(ram) GB RAM, macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
print("- rsync \(rsync.version), internal SSD (APFS), source and destination on the same disk")
print("- \(quick ? "quick run" : "full run"), \(Date())\n")

// MARK: - 1. Tree sizes

print("## 1. Sync time by folder size\n")
print("| Files | Data | First copy | Nothing changed (full scan) | One folder changed (targeted) | Full scan without sandbox |")
print("|---:|---:|---:|---:|---:|---:|")
for files in quick ? [1_000, 10_000] : [1_000, 10_000, 50_000, 100_000] {
    let base = root + "/tree\(files)"
    let src = base + "/src", dst = base + "/dst"
    try! fm.createDirectory(atPath: dst, withIntermediateDirectories: true)
    makeTree(src, files: files, size: 4096)
    let pair = SyncPair(source: src, destination: dst)

    let first = timeRsync(pair)
    let noop = timeRsync(pair, runs: 5)
    let bare = timeRsync(pair, sandboxed: false, runs: 5)
    fm.createFile(atPath: src + "/d0/e0/changed.txt", contents: Data("x".utf8))
    let targeted = timeRsync(pair, scope: .folders(["d0/e0"]), runs: 5)
    let mb = Double(files * 4096) / 1_048_576
    print("| \(files.formatted(.number.locale(Locale(identifier: "en_US")))) | \(String(format: "%.0f MB", mb)) | \(ms(first)) | \(ms(noop)) | \(ms(targeted)) | \(ms(bare)) |")
    try? fm.removeItem(atPath: base)
}

// MARK: - 2. Throughput

print("\n## 2. Large-file throughput\n")
do {
    let base = root + "/big", src = base + "/src", dst = base + "/dst"
    try! fm.createDirectory(atPath: src, withIntermediateDirectories: true)
    try! fm.createDirectory(atPath: dst, withIntermediateDirectories: true)
    let sizeMB = quick ? 256 : 1024
    _ = sh("head -c \(sizeMB * 1_048_576) /dev/urandom > '\(src)/big.bin'")
    let t = timeRsync(SyncPair(source: src, destination: dst))
    print("| File | Time | Throughput |\n|---:|---:|---:|")
    print("| \(sizeMB) MB (random data) | \(ms(t)) | \(String(format: "%.0f MB/s", Double(sizeMB) / t)) |")
    try? fm.removeItem(atPath: base)
}

// MARK: - 3. End-to-end latency with the real engine

print("\n## 3. Save-to-copy latency (real engine, FSEvents → sandboxed rsync)\n")
do {
    let base = root + "/live", src = base + "/src", dst = base + "/dst"
    try! fm.createDirectory(atPath: dst, withIntermediateDirectories: true)
    makeTree(src, files: 10_000, size: 4096)
    let engine = SyncEngine(pair: SyncPair(source: src, destination: dst))
    engine.start()
    _ = waitUntil(120) { engine.state == .idle && engine.nanosecondTimes && !engine.isBusy }
    _ = waitUntil(2) { false }

    let n = quick ? 10 : 30
    var saves: [Double] = [], edits: [Double] = [], deletes: [Double] = []
    for i in 0..<n {
        let rel = "/d\(i % 10)/e\(i % 10)/live\(i).txt"
        var t = now()
        try! "v1".write(toFile: src + rel, atomically: true, encoding: .utf8)
        _ = waitUntil(10) { fm.fileExists(atPath: dst + rel) }
        saves.append(now() - t)
        _ = waitUntil(1) { !engine.isBusy }

        t = now()
        try! "v2".write(toFile: src + rel, atomically: false, encoding: .utf8)  // same size, same second
        _ = waitUntil(10) { (try? String(contentsOfFile: dst + rel, encoding: .utf8)) == "v2" }
        edits.append(now() - t)
        _ = waitUntil(1) { !engine.isBusy }

        t = now()
        try! fm.removeItem(atPath: src + rel)
        _ = waitUntil(10) { !fm.fileExists(atPath: dst + rel) }
        deletes.append(now() - t)
        _ = waitUntil(1) { !engine.isBusy }
    }
    print("Tree of 10,000 files. \(n) runs each. Includes the \(Int(engine.debounceInterval * 1000)) ms debounce.\n")
    print("| Change | Median | 95th percentile |\n|---|---:|---:|")
    print("| New file | \(ms(median(saves))) | \(ms(p95(saves))) |")
    print("| Same-size edit within one second | \(ms(median(edits))) | \(ms(p95(edits))) |")
    print("| Delete | \(ms(median(deletes))) | \(ms(p95(deletes))) |")

    // Burst: many files at once, as when unzipping or switching git branches.
    let burst = quick ? 1_000 : 5_000
    let t = now()
    for i in 0..<burst {
        let dir = src + "/burst/b\(i / 100)"
        if i % 100 == 0 { try! fm.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        fm.createFile(atPath: "\(dir)/f\(i)", contents: Data("x".utf8))
    }
    let last = dst + "/burst/b\((burst - 1) / 100)/f\(burst - 1)"
    _ = waitUntil(120) {
        fm.fileExists(atPath: last) && ((try? fm.subpathsOfDirectory(atPath: dst + "/burst"))?.count ?? 0) >= burst + burst / 100
    }
    print("| Burst of \(burst.formatted(.number.locale(Locale(identifier: "en_US")))) new files | \(ms(now() - t)) (until all copied) | |")
    engine.stop()
    try? fm.removeItem(atPath: base)
}

print("\nDone.")
