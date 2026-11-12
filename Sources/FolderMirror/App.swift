import AppKit
import FolderMirrorCore

@main
enum FolderMirrorMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)  // menu bar only, no Dock icon
        withExtendedLifetime(delegate) { app.run() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var engines: [UUID: SyncEngine] = [:]
    private var store: ConfigStore { .shared }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Only one copy may run, otherwise two watchers would fight over the same folders.
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 {
            NSApp.terminate(nil)
            return
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        Log.write("FolderMirror \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "") started (rsync \(Rsync.install?.version ?? "missing"))")
        for pair in store.pairs { startEngine(for: pair) }

        // Catch up after sleep and when drives appear (an unplugged destination becomes available again).
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.didMountNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            ws.addObserver(self, selector: #selector(catchUp(_:)), name: name, object: nil)
        }
        refreshIcon()
    }

    func applicationWillTerminate(_ notification: Notification) {
        engines.values.forEach { $0.stop() }
    }

    @objc private func catchUp(_ note: Notification) {
        // Give the system a moment to finish mounting and reconnecting.
        engines.values.forEach { $0.requestFullSync(delay: 3) }
    }

    // MARK: - Engines

    private func startEngine(for pair: SyncPair) {
        let engine = SyncEngine(pair: pair)
        engine.onChange = { [weak self] in self?.refreshIcon() }
        engines[pair.id] = engine
        engine.start()
    }

    private var orderedEngines: [SyncEngine] { store.pairs.compactMap { engines[$0.id] } }

    // MARK: - Menu bar icon

    private func refreshIcon() {
        guard let button = statusItem?.button else { return }
        let states = orderedEngines.map(\.state)
        let symbol: String, tip: String
        if Rsync.problem != nil || store.loadError != nil || states.contains(where: \.needsAttention) {
            symbol = "exclamationmark.arrow.triangle.2.circlepath"; tip = "FolderMirror: needs attention"
        } else if states.contains(.syncing) {
            symbol = "arrow.triangle.2.circlepath.circle.fill"; tip = "FolderMirror: syncing…"
        } else if !states.isEmpty && states.allSatisfy({ $0 == .paused }) {
            symbol = "pause.circle"; tip = "FolderMirror: paused"
        } else {
            symbol = "arrow.triangle.2.circlepath"; tip = "FolderMirror: up to date"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        image?.isTemplate = true
        button.image = image
        button.toolTip = tip
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        for problem in [Rsync.problem, store.loadError].compactMap({ $0 }) {
            menu.addItem(disabled("⚠︎ " + problem))
        }
        if menu.numberOfItems > 0 { menu.addItem(.separator()) }

        let engines = orderedEngines
        if engines.isEmpty { menu.addItem(disabled("No folders are being synced")) }
        for engine in engines {
            let item = NSMenuItem(title: engine.pair.displayName, action: nil, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: icon(for: engine.state), accessibilityDescription: nil)
            item.submenu = pairMenu(for: engine)
            menu.addItem(item)
        }

        menu.addItem(.separator())
        menu.addItem(action("Add Folder Pair…", #selector(addPair), key: "n", enabled: store.loadError == nil))
        let anyActive = engines.contains { !$0.pair.paused }
        menu.addItem(action("Sync All Now", #selector(syncAll), key: "s", enabled: anyActive))
        if !engines.isEmpty {
            menu.addItem(action(anyActive ? "Pause All" : "Resume All", #selector(togglePauseAll)))
        }
        menu.addItem(.separator())
        let login = action("Start at Login", #selector(toggleLogin))
        login.state = LoginItem.isEnabled ? .on : .off
        menu.addItem(login)
        menu.addItem(action("Show Log", #selector(showLog)))
        menu.addItem(action("Edit Settings File…", #selector(openConfig)))
        menu.addItem(.separator())
        menu.addItem(action("Quit FolderMirror", #selector(NSApplication.terminate(_:)), key: "q", target: NSApp))
    }

    private func pairMenu(for engine: SyncEngine) -> NSMenu {
        let m = NSMenu()
        let pair = engine.pair
        m.addItem(disabled(status(of: engine)))
        if case .needsConfirmation = engine.state {
            m.addItem(action("Allow Deletions and Sync…", #selector(allowDeletions(_:)), id: pair.id))
        }
        m.addItem(.separator())
        m.addItem(reveal("From: " + Paths.abbreviated(pair.source), path: pair.source))
        m.addItem(reveal("To: " + Paths.abbreviated(pair.destination), path: pair.destination))
        m.addItem(.separator())
        let mirror = action("Mirror Deletions", #selector(toggleMirror(_:)), id: pair.id)
        mirror.state = pair.mirrorDeletions ? .on : .off
        mirror.toolTip = "On: files deleted here are deleted from the copy too. Off: the copy keeps everything."
        m.addItem(mirror)
        m.addItem(action("Sync Now", #selector(syncOne(_:)), id: pair.id, enabled: !pair.paused))
        m.addItem(action(pair.paused ? "Resume" : "Pause", #selector(togglePause(_:)), id: pair.id))
        m.addItem(action("Remove…", #selector(removePair(_:)), id: pair.id))
        return m
    }

    private func status(of engine: SyncEngine) -> String {
        switch engine.state {
        case .syncing: return "Syncing…"
        case .paused: return "Paused"
        case .waiting(let msg): return "Waiting: " + msg
        case .needsConfirmation(let msg): return "Held: " + msg
        case .failed(let msg): return "Error (retrying): " + msg
        case .idle:
            guard let d = engine.lastSync else { return "Waiting for changes" }
            return "Up to date · last sync " + DateFormatter.localizedString(from: d, dateStyle: .none, timeStyle: .medium)
        }
    }

    private func icon(for state: SyncEngine.State) -> String {
        switch state {
        case .idle: return "checkmark.circle"
        case .syncing: return "arrow.triangle.2.circlepath"
        case .paused: return "pause.circle"
        case .waiting: return "clock"
        case .needsConfirmation: return "hand.raised"
        case .failed: return "exclamationmark.triangle"
        }
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    private func action(_ title: String, _ sel: Selector, key: String = "", id: UUID? = nil,
                        enabled: Bool = true, target: AnyObject? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: enabled ? sel : nil, keyEquivalent: key)
        i.target = target ?? self
        i.representedObject = id
        return i
    }

    private func reveal(_ title: String, path: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: #selector(revealInFinder(_:)), keyEquivalent: "")
        i.target = self
        i.representedObject = path
        i.toolTip = "Show in Finder"
        return i
    }

    // MARK: - Actions

    @objc private func syncAll() { orderedEngines.forEach { $0.requestFullSync() } }

    @objc private func togglePauseAll() {
        let pause = orderedEngines.contains { !$0.pair.paused }
        orderedEngines.forEach { $0.setPaused(pause) }
    }

    @objc private func syncOne(_ sender: NSMenuItem) { engine(sender)?.requestFullSync() }

    @objc private func togglePause(_ sender: NSMenuItem) {
        guard let e = engine(sender) else { return }
        e.setPaused(!e.pair.paused)
    }

    @objc private func revealInFinder(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
    }

    @objc private func toggleMirror(_ sender: NSMenuItem) {
        guard let e = engine(sender) else { return }
        if e.pair.mirrorDeletions {
            e.setMirrorDeletions(false)
            return
        }
        // Turning mirroring on can delete files in the destination: show how many first.
        confirmDeletions(for: e.pair, intro: "Turn on mirroring?") { ok in
            if ok { e.setMirrorDeletions(true) }
        }
    }

    @objc private func allowDeletions(_ sender: NSMenuItem) {
        guard let e = engine(sender) else { return }
        confirmDeletions(for: e.pair, intro: "Allow the deletions?", alwaysAsk: true) { ok in
            if ok { e.allowDeletionsAndSync() }
        }
    }

    @objc private func removePair(_ sender: NSMenuItem) {
        guard let e = engine(sender) else { return }
        let alert = NSAlert()
        alert.messageText = "Stop syncing \(e.pair.displayName)?"
        alert.informativeText = "Files that were already copied stay where they are. Nothing is deleted."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        guard runModal(alert) == .alertFirstButtonReturn else { return }
        e.stop()
        engines[e.pair.id] = nil
        store.remove(id: e.pair.id)
        Log.write("[\(e.pair.displayName)] removed")
        refreshIcon()
    }

    @objc private func addPair() {
        guard let source = chooseFolder(message: "Choose the folder you want to back up", prompt: "Back Up This Folder"),
              let destination = chooseFolder(message: "Choose where the copy should go (an empty or dedicated folder)", prompt: "Copy Here")
        else { return }

        do {
            try PairValidator.validate(source: source, destination: destination, existing: store.pairs)
        } catch {
            showError("Can't sync these folders", error.localizedDescription)
            return
        }

        let confirm = NSAlert()
        confirm.messageText = "Keep this folder backed up?"
        confirm.informativeText = "From: \(Paths.abbreviated(source))\nTo: \(Paths.abbreviated(destination))\n\n"
            + "Changes are copied within about a second of being saved. Each copy runs in a macOS sandbox that can only read the first folder and write the second."
        let mirror = NSButton(checkboxWithTitle: "Mirror deletions (files deleted here are deleted from the copy too)", target: nil, action: nil)
        mirror.state = .on
        confirm.accessoryView = mirror
        confirm.addButton(withTitle: "Continue")
        confirm.addButton(withTitle: "Cancel")
        guard runModal(confirm) == .alertFirstButtonReturn else { return }

        let pair = SyncPair(source: source, destination: destination, mirrorDeletions: mirror.state == .on)
        let begin = { [weak self] in
            guard let self else { return }
            self.store.add(pair)
            Log.write("[\(pair.displayName)] added: \(pair.source) -> \(pair.destination) mirror=\(pair.mirrorDeletions)")
            self.startEngine(for: pair)
            self.refreshIcon()
        }
        if pair.mirrorDeletions {
            confirmDeletions(for: pair, intro: "Start mirroring?") { ok in if ok { begin() } }
        } else {
            begin()
        }
    }

    /// Dry-runs the pair in the sandbox; asks only if something would be deleted (or always, if `alwaysAsk`).
    private func confirmDeletions(for pair: SyncPair, intro: String, alwaysAsk: Bool = false, then done: @escaping (Bool) -> Void) {
        SyncEngine.deletionCount(for: pair) { [weak self] count in
            guard let self else { return }
            guard let count else {
                self.showError("Couldn't check the destination folder",
                               "The test run failed, so nothing was changed. macOS may have blocked access; see Show Log for details.")
                return done(false)
            }
            if count == 0 && !alwaysAsk { return done(true) }
            let warn = NSAlert()
            warn.alertStyle = count > 0 ? .critical : .informational
            warn.messageText = count == 0 ? intro : "\(count) item\(count == 1 ? "" : "s") in the destination will be deleted"
            warn.informativeText = count == 0
                ? "Nothing in the destination needs to be deleted."
                : "They're in \(Paths.abbreviated(pair.destination)) but not in \(Paths.abbreviated(pair.source)). Mirroring removes them so both folders match."
            warn.addButton(withTitle: "Cancel")
            warn.addButton(withTitle: count == 0 ? "Sync" : "Delete and Sync")
            done(self.runModal(warn) == .alertSecondButtonReturn)
        }
    }

    @objc private func toggleLogin() {
        do { try LoginItem.setEnabled(!LoginItem.isEnabled) } catch { showError("Couldn't change Start at Login", error.localizedDescription) }
    }

    @objc private func showLog() {
        if !FileManager.default.fileExists(atPath: Log.url.path) {
            try? FileManager.default.createDirectory(at: Log.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: Log.url.path, contents: nil)
        }
        NSWorkspace.shared.open(Log.url)
    }

    @objc private func openConfig() {
        if !FileManager.default.fileExists(atPath: store.fileURL.path) { store.save() }
        let alert = NSAlert()
        alert.messageText = "Edit the settings file?"
        alert.informativeText = "You can change excluded folders and the large-deletion limit (maxDeletions) there. Quit and reopen FolderMirror afterwards to apply the changes."
        alert.addButton(withTitle: "Open in TextEdit")
        alert.addButton(withTitle: "Cancel")
        guard runModal(alert) == .alertFirstButtonReturn else { return }
        NSWorkspace.shared.open([store.fileURL], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: - Helpers

    private func engine(_ sender: NSMenuItem) -> SyncEngine? {
        (sender.representedObject as? UUID).flatMap { engines[$0] }
    }

    private func chooseFolder(message: String, prompt: String) -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = message
        panel.prompt = prompt
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    private func runModal(_ alert: NSAlert) -> NSApplication.ModalResponse {
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal()
    }

    private func showError(_ title: String, _ text: String) {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = title
        a.informativeText = text
        _ = runModal(a)
    }
}

private extension SyncEngine.State {
    var needsAttention: Bool {
        switch self {
        case .failed, .needsConfirmation: return true
        default: return false
        }
    }
}
