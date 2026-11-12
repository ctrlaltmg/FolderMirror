import Foundation

/// One source → destination backup.
public struct SyncPair: Codable, Identifiable, Equatable {
    public var id: UUID
    public var source: String
    public var destination: String
    /// When true (the default), files removed from the source are also removed from the destination.
    public var mirrorDeletions: Bool
    public var excludes: [String]
    public var paused: Bool
    /// A single sync that would delete more than this many items stops and asks first. 0 turns the guard off.
    public var maxDeletions: Int

    public static let defaultExcludes = [".DS_Store", "node_modules/", "target/", "__pycache__/", ".venv/", ".build/"]
    public static let defaultMaxDeletions = 500

    public init(id: UUID = UUID(), source: String, destination: String, mirrorDeletions: Bool = true,
                excludes: [String] = SyncPair.defaultExcludes, paused: Bool = false,
                maxDeletions: Int = SyncPair.defaultMaxDeletions) {
        self.id = id
        self.source = source
        self.destination = destination
        self.mirrorDeletions = mirrorDeletions
        self.excludes = excludes
        self.paused = paused
        self.maxDeletions = maxDeletions
    }

    // Missing keys fall back to defaults, so older or hand-edited settings files still load.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        source = try c.decode(String.self, forKey: .source)
        destination = try c.decode(String.self, forKey: .destination)
        mirrorDeletions = try c.decodeIfPresent(Bool.self, forKey: .mirrorDeletions) ?? true
        excludes = try c.decodeIfPresent([String].self, forKey: .excludes) ?? SyncPair.defaultExcludes
        paused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? false
        maxDeletions = max(0, try c.decodeIfPresent(Int.self, forKey: .maxDeletions) ?? SyncPair.defaultMaxDeletions)
    }

    public var displayName: String {
        "\(URL(fileURLWithPath: source).lastPathComponent) → \(URL(fileURLWithPath: destination).lastPathComponent)"
    }
}

/// Reads and writes ~/Library/Application Support/FolderMirror/config.json.
public final class ConfigStore {
    public static let shared = ConfigStore(directory: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("FolderMirror", isDirectory: true))

    public let directory: URL
    public var fileURL: URL { directory.appendingPathComponent("config.json") }
    public private(set) var pairs: [SyncPair] = []
    /// Set when the file exists but couldn't be parsed. Saving is then refused so the file isn't overwritten.
    public private(set) var loadError: String?

    public init(directory: URL) {
        self.directory = directory
        load()
    }

    public func load() {
        loadError = nil
        guard let data = try? Data(contentsOf: fileURL) else { pairs = []; return }
        do {
            pairs = try JSONDecoder().decode([SyncPair].self, from: data)
        } catch {
            loadError = "The settings file couldn't be read: \(error.localizedDescription)"
            Log.write(loadError!)
            pairs = []
        }
    }

    @discardableResult
    public func save() -> Bool {
        guard loadError == nil else { return false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try enc.encode(pairs).write(to: fileURL, options: .atomic)
            return true
        } catch {
            Log.write("The settings file couldn't be saved: \(error.localizedDescription)")
            return false
        }
    }

    public func add(_ pair: SyncPair) { pairs.append(pair); save() }
    public func remove(id: UUID) { pairs.removeAll { $0.id == id }; save() }
    public func update(_ pair: SyncPair) {
        if let i = pairs.firstIndex(where: { $0.id == pair.id }) { pairs[i] = pair; save() }
    }
}

public enum PairValidationError: LocalizedError, Equatable {
    case same, nested, protectedDestination(String), notADirectory(String), duplicate, overlapsOtherPair

    public var errorDescription: String? {
        switch self {
        case .overlapsOtherPair: return "The destination overlaps a folder that another pair backs up."
        case .same: return "The source and destination are the same folder."
        case .nested: return "One folder is inside the other. Pick two separate folders."
        case .protectedDestination(let p): return "\(Paths.abbreviated(p)) can't be used as a destination. Pick or create a dedicated folder inside it."
        case .notADirectory(let p): return "\(Paths.abbreviated(p)) is not a folder."
        case .duplicate: return "This folder pair already exists."
        }
    }
}

public enum PairValidator {
    /// Rejects pairs that could overwrite or delete something unexpected.
    public static func validate(source: String, destination: String, existing: [SyncPair], home: String = NSHomeDirectory()) throws {
        let fm = FileManager.default
        for p in [source, destination] {
            var isDir: ObjCBool = false
            if !(fm.fileExists(atPath: p, isDirectory: &isDir) && isDir.boolValue) { throw PairValidationError.notADirectory(p) }
        }
        let s = Paths.real(source), d = Paths.real(destination)
        if s == d { throw PairValidationError.same }
        if Paths.isInside(d, s) || Paths.isInside(s, d) { throw PairValidationError.nested }

        let h = Paths.real(home)
        var protected: Set<String> = ["/", "/Users", "/System", "/Library", "/Applications", "/Volumes", "/private",
                                      "/usr", "/bin", "/sbin", "/opt", "/etc", "/var", "/tmp", "/private/tmp", h]
        for sub in ["Desktop", "Documents", "Downloads", "Library", "Library/CloudStorage", "Library/Mobile Documents",
                    "Library/Mobile Documents/com~apple~CloudDocs", "Pictures", "Movies", "Music", "Applications", "Public"] {
            protected.insert(Paths.real(h + "/" + sub))
        }
        // The root of any cloud-storage provider or mounted volume.
        let parent = (d as NSString).deletingLastPathComponent
        if protected.contains(d) || parent == "/Volumes" || parent == Paths.real(h + "/Library/CloudStorage") {
            throw PairValidationError.protectedDestination(d)
        }
        for p in existing {
            let ps = Paths.real(p.source), pd = Paths.real(p.destination)
            if ps == s && pd == d { throw PairValidationError.duplicate }
            // The destination must not overlap another pair's source: a mirror would delete files there,
            // and writing inside a watched folder would trigger endless re-syncs.
            if ps == d || Paths.isInside(ps, d) || Paths.isInside(d, ps) { throw PairValidationError.overlapsOtherPair }
        }
    }
}

public enum Paths {
    /// Fully resolved path (follows symlinks, e.g. /tmp → /private/tmp). The sandbox matches on these.
    public static func real(_ path: String) -> String {
        guard let r = realpath(path, nil) else { return (path as NSString).standardizingPath }
        defer { free(r) }
        return String(cString: r)
    }

    public static func isInside(_ child: String, _ parent: String) -> Bool {
        let p = parent.hasSuffix("/") ? parent : parent + "/"
        return child.hasPrefix(p)
    }

    public static func abbreviated(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
}
