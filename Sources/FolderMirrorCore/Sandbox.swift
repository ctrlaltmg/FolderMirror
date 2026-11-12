import Foundation

/// Finds Homebrew rsync. The built-in /usr/bin/rsync (openrsync) is not used.
public enum Rsync {
    public struct Install { public let path, realPath, prefix, version: String }

    public static let minimumVersion = [3, 4, 3]

    public static let install: Install? = {
        for prefix in ["/opt/homebrew", "/usr/local"] {
            let path = prefix + "/bin/rsync"
            guard FileManager.default.isExecutableFile(atPath: path) else { continue }
            return Install(path: path, realPath: Paths.real(path), prefix: prefix, version: version(of: path) ?? "unknown")
        }
        return nil
    }()

    public static var problem: String? {
        guard let i = install else { return "Homebrew rsync not found. Install it with: brew install rsync" }
        let parts = i.version.split(separator: ".").compactMap { Int($0) }
        if parts.isEmpty || parts.lexicographicallyPrecedes(minimumVersion) {
            return "rsync \(i.version) is too old. Update it with: brew upgrade rsync"
        }
        return nil
    }

    private static func version(of path: String) -> String? {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["--version"]
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        // "rsync  version 3.5.2  protocol version 33"
        let words = out.split(whereSeparator: { $0 == " " || $0 == "\n" })
        guard let i = words.firstIndex(of: "version"), i + 1 < words.count else { return nil }
        return String(words[i + 1])
    }

    /// rsync exit codes FolderMirror treats specially.
    public enum Exit {
        public static let partial: Int32 = 23        // some files couldn't be copied
        public static let vanished: Int32 = 24       // files disappeared mid-copy (normal while saving)
        public static let maxDeleteHit: Int32 = 25   // --max-delete stopped deletions
    }
}

/// What a single rsync run covers.
public enum SyncScope: Equatable {
    /// The whole source folder.
    case full
    /// Only these folders (relative to the source, recursively). Much faster for large trees.
    case folders([String])
}

public enum Sandbox {
    /// A profile that denies everything except reading `source` and writing `destination`.
    /// rsync also needs to open each parent directory on the way to the two folders
    /// (names only — never the files in them) and to read its own Homebrew install.
    public static func profile(source: String, destination: String, rsync: Rsync.Install) -> String {
        let src = Paths.real(source), dst = Paths.real(destination)
        var ancestors = Set<String>()
        for path in [src, dst] {
            var p = path
            while p != "/" && !p.isEmpty {
                p = (p as NSString).deletingLastPathComponent
                ancestors.insert(p)
            }
        }
        var lines = [
            "(version 1)",
            "(deny default)",
            "(import \"system.sb\")",
            "(allow process-fork)",
            "(allow process-exec (literal \(q(rsync.path))) (literal \(q(rsync.realPath))))",
            "(allow file-read* (subpath \(q(rsync.prefix))))",
            "(allow signal (target children) (target same-sandbox))",
            "(allow system-info)",
            "(allow file-read-metadata)",
            "(allow file-read* (subpath \(q(src))))",
            "(allow file-read* file-write* (subpath \(q(dst))))",
        ]
        lines += ancestors.sorted().map { "(allow file-read-data (literal \(q($0))))" }
        return lines.joined(separator: "\n")
    }

    /// Quotes a path as an SBPL string literal.
    static func q(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// The command line for one sandboxed rsync run.
    public static func command(for pair: SyncPair, rsync: Rsync.Install, scope: SyncScope = .full,
                               dryRun: Bool = false, enforceDeleteLimit: Bool = true,
                               nanosecondTimes: Bool = false) -> [String] {
        let src = Paths.real(pair.source), dst = Paths.real(pair.destination)
        var args = ["/usr/bin/sandbox-exec", "-p", profile(source: src, destination: dst, rsync: rsync),
                    rsync.path,
                    "-a",               // recursive, keep permissions, times, symlinks
                    "--omit-dir-times", // cloud drives rewrite folder dates; skipping them avoids needless work
                    "--no-motd"]
        // Compare modification times to the nanosecond when the destination keeps them, so a quick
        // same-size edit within one second is still copied. (Whole seconds otherwise, or every file
        // would look changed on drives like exFAT.)
        if nanosecondTimes { args.append("--modify-window=-1") }
        if pair.mirrorDeletions {
            args.append("--delete")
            if enforceDeleteLimit && pair.maxDeletions > 0 && !dryRun {
                args.append("--max-delete=\(pair.maxDeletions)")
            }
        }
        if dryRun { args += ["--dry-run", "--itemize-changes"] }
        args += pair.excludes.flatMap { ["--exclude", $0] }

        switch scope {
        case .full:
            // Trailing slashes: copy the contents of source into destination.
            args += [src + "/", dst + "/"]
        case .folders(let rels):
            // "src/./a/b/" with --relative recreates a/b under the destination and only touches that subtree.
            args.append("--relative")
            args += rels.map { src + "/./" + $0 + "/" }
            args.append(dst + "/")
        }
        return args
    }
}
