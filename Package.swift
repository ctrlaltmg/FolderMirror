// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "FolderMirror",
    platforms: [.macOS(.v13)],
    targets: [
        // Sync logic: config, sandbox, rsync runner, file watching. No UI.
        .target(
            name: "FolderMirrorCore",
            linkerSettings: [.linkedFramework("CoreServices")]
        ),
        // The menu bar app.
        .executableTarget(
            name: "FolderMirror",
            dependencies: ["FolderMirrorCore"],
            linkerSettings: [.linkedFramework("AppKit")]
        ),
        // End-to-end checks against real folders and the real sandbox: `swift run FolderMirrorChecks`.
        // (A plain executable so it runs with just the Command Line Tools, which ship without XCTest.)
        .executableTarget(
            name: "FolderMirrorChecks",
            dependencies: ["FolderMirrorCore"]
        ),
        // Benchmarks: `swift run -c release FolderMirrorBench` (add --quick for a shorter run).
        .executableTarget(
            name: "FolderMirrorBench",
            dependencies: ["FolderMirrorCore"]
        ),
    ]
)
