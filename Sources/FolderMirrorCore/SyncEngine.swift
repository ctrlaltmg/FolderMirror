import CoreServices
import Foundation

/// Watches one source folder and runs a sandboxed rsync shortly after anything changes.
///
/// Speed: only the folders that changed are synced; a full pass runs at start, after errors,
/// after sleep and every few minutes as a safety net.
/// Robustness: failed runs retry with back-off, missing drives are waited for, and mirrors
/// that would delete many files or would empty the destination stop and ask first.
///
/// All state is touched on the main queue only.
public final class SyncEngine {
    public enum State: Equatable {
        case idle
        case syncing
        case paused
        /// Source or destination isn't there (e.g. an external drive is unplugged). Retries automatically.
        case waiting(String)
        /// A mirror would delete a lot. Nothing more is deleted until the user allows it.
        case needsConfirmation(String)
        case failed(String)
    }

    public private(set) var pair: SyncPair
    public private(set) var state: State = .idle { didSet { if state != oldValue { onChange() } } }
    public private(set) var lastSync: Date?
    public var onChange: () -> Void = {}

    /// Debounce after the last event before syncing.
    public var debounceInterval: TimeInterval = 0.4
    /// Full pass interval while running, in case an event was missed.
    public var safetyInterval: TimeInterval = 10 * 60
    static let retryDelays: [TimeInterval] = [3, 10, 30, 60, 300]

    private var stream: FSEventStreamRef?
    private var debounce: DispatchWorkItem?
    private var retryWork: DispatchWorkItem?
    private var safetyTimer: Timer?
    private var process: Process?
    private var changed: [String] = []
    private var needsFull = true
    private var failures = 0
    private var allowDeletionsOnce = false
    /// Why deletions are being held back, until a clean full sync or the user allows them.
    private var hold: String?
    /// Whether the destination keeps nanosecond timestamps; checked after the first full sync.
    public private(set) var nanosecondTimes = false
    private var precisionChecked = false

    public init(pair: SyncPair) {
        self.pair = pair
        if pair.paused { state = .paused }
    }

    deinit { stop() }

    // MARK: - Control

    public func start() {
        guard !pair.paused else { state = .paused; return }
        startWatching()
        safetyTimer?.invalidate()
        safetyTimer = Timer.scheduledTimer(withTimeInterval: safetyInterval, repeats: true) { [weak self] _ in
            self?.requestFullSync()
        }
        requestFullSync(delay: 0)
    }

    public func stop() {
        stopWatching()
        debounce?.cancel()
        retryWork?.cancel()
        safetyTimer?.invalidate()
        safetyTimer = nil
        process?.terminate()
    }

    public func setPaused(_ paused: Bool) {
        pair.paused = paused
        ConfigStore.shared.update(pair)
        if paused {
            stop()
            state = .paused
        } else {
            state = .idle
            failures = 0
            start()
        }
    }

    /// Updates mirror mode, then runs a full sync so the destination matches the new setting.
    public func setMirrorDeletions(_ on: Bool) {
        pair.mirrorDeletions = on
        ConfigStore.shared.update(pair)
        Log.write("[\(pair.displayName)] mirror deletions \(on ? "on" : "off")")
        if !on { hold = nil; if case .needsConfirmation = state { state = .idle } }
        requestFullSync(delay: 0)
    }

    /// Runs one full sync without the large-deletion limit.
    public func allowDeletionsAndSync() {
        allowDeletionsOnce = true
        hold = nil
        Log.write("[\(pair.displayName)] large deletion allowed by user")
        requestFullSync(delay: 0)
    }

    public func requestFullSync(delay: TimeInterval = 0) {
        needsFull = true
        schedule(after: delay)
    }

    public var isBusy: Bool { process != nil }

    // MARK: - Running rsync

    private func schedule(after delay: TimeInterval? = nil) {
        guard !pair.paused else { return }
        debounce?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.runIfNeeded() }
        debounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (delay ?? debounceInterval), execute: work)
    }

    private func runIfNeeded() {
        guard !pair.paused, process == nil else { return }  // a running sync re-checks when it finishes
        guard needsFull || !changed.isEmpty else { return }

        guard let rsync = Rsync.install, Rsync.problem == nil else {
            state = .failed(Rsync.problem ?? "rsync unavailable"); return
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: pair.source) else {
            return wait("Source folder not found: \(Paths.abbreviated(pair.source))")
        }
        guard fm.fileExists(atPath: pair.destination) else {
            return wait("Destination not available: \(Paths.abbreviated(pair.destination))")
        }

        let src = Paths.real(pair.source)
        let scope: SyncScope = needsFull ? .full : ChangePlanner.scope(changedPaths: changed, root: src) { fm.fileExists(atPath: $0) }

        // An empty source with a non-empty destination usually means a drive or cloud folder isn't
        // mounted/downloaded yet. Mirroring would wipe the backup, so ask instead.
        if pair.mirrorDeletions, scope == .full, !allowDeletionsOnce,
           Self.isEmptyDir(src), !Self.isEmptyDir(Paths.real(pair.destination)) {
            hold = "The source folder is empty, so mirroring would delete everything in the destination."
            state = .needsConfirmation(hold!)
            Log.write("[\(pair.displayName)] held: source is empty")
            return
        }

        let unlimited = allowDeletionsOnce
        allowDeletionsOnce = false
        let batch = changed
        changed.removeAll()
        needsFull = false

        let args = Sandbox.command(for: pair, rsync: rsync, scope: scope, enforceDeleteLimit: !unlimited,
                                  nanosecondTimes: nanosecondTimes)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: args[0])
        p.arguments = Array(args.dropFirst())
        p.currentDirectoryURL = URL(fileURLWithPath: Paths.real(pair.destination))
        p.qualityOfService = .userInitiated
        let errPipe = Pipe()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = errPipe
        let collector = OutputCollector()
        errPipe.fileHandleForReading.readabilityHandler = { collector.append($0.availableData) }
        let started = Date()
        p.terminationHandler = { [weak self] proc in
            errPipe.fileHandleForReading.readabilityHandler = nil
            collector.append(errPipe.fileHandleForReading.readDataToEndOfFile())
            let status = proc.terminationStatus, reason = proc.terminationReason, err = collector.text
            DispatchQueue.main.async {
                self?.finished(status: status, reason: reason, stderr: err, scope: scope, batch: batch, started: started)
            }
        }
        do {
            try p.run()
            process = p
            state = .syncing
        } catch {
            changed = batch + changed
            needsFull = true
            fail("Could not start rsync: \(error.localizedDescription)")
        }
    }

    private func finished(status: Int32, reason: Process.TerminationReason, stderr: String,
                          scope: SyncScope, batch: [String], started: Date) {
        process = nil
        if pair.paused { state = .paused; return }
        let seconds = String(format: "%.2fs", Date().timeIntervalSince(started))
        let what: String = { if case .folders(let f) = scope { return "\(f.count) folder(s)" }; return "full" }()

        switch status {
        case 0, Rsync.Exit.vanished:
            lastSync = Date()
            failures = 0
            retryWork?.cancel()
            if scope == .full && status == 0 { hold = nil }
            if scope == .full && !precisionChecked { checkTimePrecision() }
            state = hold.map { .needsConfirmation($0) } ?? .idle
            Log.write("[\(pair.displayName)] synced (\(what), \(seconds))")
            // Files that vanished mid-copy were probably being saved; a follow-up pass catches the final version.
            if status == Rsync.Exit.vanished { requestFullSync(delay: 1) }
        case Rsync.Exit.maxDeleteHit:
            lastSync = Date()
            failures = 0
            hold = "More than \(pair.maxDeletions) items would be deleted from the destination. Everything else was copied."
            state = .needsConfirmation(hold!)
            Log.write("[\(pair.displayName)] held: deletion limit (\(pair.maxDeletions)) reached")
        default:
            if reason == .uncaughtSignal && pair.paused { state = .paused; return }
            // Nothing is lost: the changes from this run go back in the queue for a full retry.
            changed = batch + changed
            needsFull = true
            let line = stderr.split(separator: "\n").last(where: { !$0.hasPrefix("rsync error:") && !$0.hasPrefix("rsync warning:") })
            let message = line.map { String($0.prefix(300)) } ?? "rsync exited with code \(status)"
            Log.write("[\(pair.displayName)] rsync failed (\(status), \(what)): \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
            fail(message)
            return
        }
        if needsFull || !changed.isEmpty { schedule() }
    }

    private func fail(_ message: String) {
        state = .failed(message)
        retryLater()
    }

    private func wait(_ message: String) {
        state = .waiting(message)
        retryLater()
    }

    private func retryLater() {
        let delay = Self.retryDelays[min(failures, Self.retryDelays.count - 1)]
        failures += 1
        retryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.requestFullSync() }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Samples files present on both sides: if the copies kept their nanoseconds, use nanosecond comparisons.
    private func checkTimePrecision() {
        precisionChecked = true
        let src = Paths.real(pair.source), dst = Paths.real(pair.destination), excludes = pair.excludes
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Self.destinationKeepsNanoseconds(source: src, destination: dst, excludes: excludes)
            DispatchQueue.main.async {
                guard let self else { return }
                if let result {
                    self.nanosecondTimes = result
                    Log.write("[\(self.pair.displayName)] timestamp precision: \(result ? "nanoseconds" : "seconds")")
                    // A rescan with the finer comparison catches edits that whole seconds might have missed.
                    if result { self.requestFullSync(delay: 0.5) }
                } else {
                    self.precisionChecked = false  // nothing to sample yet; try after the next full sync
                }
            }
        }
    }

    /// nil when there are no comparable files yet.
    public static func destinationKeepsNanoseconds(source: String, destination: String, excludes: [String]) -> Bool? {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: URL(fileURLWithPath: source),
                                         includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey]) else { return nil }
        var compared = 0
        for case let url as URL in walker {
            if ChangePlanner.isExcluded(url.path, excludes: excludes) { walker.skipDescendants(); continue }
            var a = stat(), b = stat()
            guard stat(url.path, &a) == 0, (a.st_mode & S_IFMT) == S_IFREG, a.st_mtimespec.tv_nsec != 0 else { continue }
            let rel = String(url.path.dropFirst(source.count))
            guard stat(destination + rel, &b) == 0, a.st_size == b.st_size,
                  a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec else { continue }
            // One exact match proves the destination stores nanoseconds. (Mismatches can come from
            // files copied earlier by a tool that dropped them; a nanosecond pass refreshes those once.)
            if a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec { return true }
            compared += 1
            if compared >= 50 { break }
        }
        return compared > 0 ? false : nil
    }

    private static func isEmptyDir(_ path: String) -> Bool {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: path) else { return false }
        return items.allSatisfy { $0 == ".DS_Store" || $0 == ".localized" }
    }

    // MARK: - Dry run

    /// Runs a sandboxed dry run off the main thread and reports how many destination items would be deleted
    /// (nil if the dry run failed).
    public static func deletionCount(for pair: SyncPair, completion: @escaping (Int?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var result: Int? = nil
            if let rsync = Rsync.install {
                var p2 = pair
                p2.mirrorDeletions = true
                let args = Sandbox.command(for: p2, rsync: rsync, dryRun: true)
                let p = Process(), out = Pipe()
                p.executableURL = URL(fileURLWithPath: args[0])
                p.arguments = Array(args.dropFirst())
                p.currentDirectoryURL = URL(fileURLWithPath: Paths.real(pair.destination))
                p.standardOutput = out
                p.standardError = FileHandle.nullDevice
                if (try? p.run()) != nil {
                    let data = out.fileHandleForReading.readDataToEndOfFile()
                    p.waitUntilExit()
                    if p.terminationStatus == 0 {
                        result = String(decoding: data, as: UTF8.self).split(separator: "\n").filter { $0.hasPrefix("*deleting") }.count
                    }
                }
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    // MARK: - File watching

    private func handle(events: [(path: String, flags: FSEventStreamEventFlags)]) {
        var relevant = false
        for e in events {
            let f = Int(e.flags)
            // The kernel or FSEvents dropped events, or the watched folder itself moved: rescan everything.
            if f & (kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped |
                    kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged |
                    kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount) != 0 {
                needsFull = true
                relevant = true
                continue
            }
            if ChangePlanner.isExcluded(e.path, excludes: pair.excludes) { continue }
            changed.append(e.path)
            relevant = true
        }
        // Keep memory bounded during huge bursts (e.g. unzipping); a full pass covers everything.
        if changed.count > 10_000 { changed.removeAll(); needsFull = true }
        if relevant { schedule() }
    }

    private func startWatching() {
        guard stream == nil else { return }
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let engine = Unmanaged<SyncEngine>.fromOpaque(info).takeUnretainedValue()
            let list = (unsafeBitCast(paths, to: NSArray.self) as? [String]) ?? []
            let events = (0..<min(count, list.count)).map { (path: list[$0], flags: flags[$0]) }
            engine.handle(events: events)
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes |
                                             kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)
        // Watch the resolved path: FSEvents reports resolved paths, which the planner compares against.
        guard let s = FSEventStreamCreate(nil, callback, &ctx, [Paths.real(pair.source)] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.1, flags) else {
            fail("Could not watch \(Paths.abbreviated(pair.source))")
            return
        }
        FSEventStreamSetDispatchQueue(s, .main)
        if !FSEventStreamStart(s) {
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
            fail("Could not watch \(Paths.abbreviated(pair.source))")
            return
        }
        stream = s
    }

    private func stopWatching() {
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        stream = nil
    }
}

/// Thread-safe, size-capped buffer for rsync's error output.
private final class OutputCollector {
    private var data = Data()
    private let lock = NSLock()
    func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        if data.count < 64_000 { data.append(chunk) }
    }
    var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

public enum Log {
    public static var url = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/FolderMirror.log")
    static let maxSize = 1_000_000
    private static let queue = DispatchQueue(label: "FolderMirror.log")
    private static let formatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f
    }()

    /// Appends a line; rotates to FolderMirror.log.1 above 1 MB.
    public static func write(_ message: String) {
        let line = "\(formatter.string(from: Date())) \(message)\n"
        queue.async {
            let fm = FileManager.default
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > maxSize {
                let old = url.appendingPathExtension("1")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: url, to: old)
            }
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
            } else {
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(line.utf8).write(to: url)
            }
        }
    }
}
