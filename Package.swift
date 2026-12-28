// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ICloudpdMenuBar",
    platforms: [.macOS(.v13)],
    targets: [
        // Photos trash detection and the safeguards around deleting from iCloud (no UI, testable from a terminal)
        .target(name: "MenuBarCore"),
        // `swift run candidates-cli` prints what the app would offer to delete
        .executableTarget(name: "candidates-cli", dependencies: ["MenuBarCore"]),
        // `swift run mirror-cli --listing FILE` prints what the app would do for a helper answer (read only, no Photos)
        .executableTarget(name: "mirror-cli", dependencies: ["MenuBarCore"]),
        .executableTarget(name: "MenuBarApp", dependencies: ["MenuBarCore"]),
        // `swift test` (Swift Testing, which the Command Line Tools include)
        .testTarget(name: "MenuBarCoreTests", dependencies: ["MenuBarCore"]),
    ]
)
