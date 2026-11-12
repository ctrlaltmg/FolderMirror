import Foundation

/// Turns a batch of file-system events into the smallest rsync scope that still covers every change.
public enum ChangePlanner {
    /// Above this many separate folders a full sync is simpler and about as fast.
    public static let maxFolders = 64

    /// - Parameters:
    ///   - changedPaths: absolute paths reported by FSEvents (files or folders).
    ///   - root: the resolved source folder.
    ///   - exists: whether a path currently exists (injected for testing).
    public static func scope(changedPaths: [String], root: String, exists: (String) -> Bool) -> SyncScope {
        var folders = Set<String>()
        for path in changedPaths {
            guard Paths.isInside(path, root) else { return .full }
            // Sync the folder that *contains* the change, so additions, deletions and renames
            // of the item itself are all picked up.
            var rel = String(path.dropFirst(root.count + 1))
            rel = (rel as NSString).deletingLastPathComponent
            // If that folder was removed too, climb to the nearest one that still exists.
            while !rel.isEmpty && !exists(root + "/" + rel) {
                rel = (rel as NSString).deletingLastPathComponent
            }
            if rel.isEmpty { return .full }
            folders.insert(rel)
        }
        if folders.isEmpty { return .full }

        // Drop folders already covered by a parent in the set.
        let sorted = folders.sorted()
        var minimal: [String] = []
        for f in sorted where !minimal.contains(where: { f == $0 || f.hasPrefix($0 + "/") }) {
            minimal.append(f)
        }
        return minimal.count > maxFolders ? .full : .folders(minimal)
    }

    /// Whether a path is inside an excluded folder or is an excluded file name.
    public static func isExcluded(_ path: String, excludes: [String]) -> Bool {
        let wrapped = "/" + path + "/"
        return excludes.contains { ex in
            let name = ex.hasSuffix("/") ? String(ex.dropLast()) : ex
            guard !name.isEmpty, !name.contains("*") else { return false }
            return wrapped.contains("/" + name + "/")
        }
    }
}
