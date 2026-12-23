// swift-tools-version: 6.0
import PackageDescription

// The portable part of the video player: subtitle files, furigana, picture geometry, seek
// coordination, per-video state and its merge rules, and the playback event log. It came from
// Hoshi Video's ViewerCore package. The rules for subtitle files are those of the shared core, so
// run its tests on a Mac with `tools/test-viewer-core.sh`, which builds and links that library.
let package = Package(
    name: "ViewerCore",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "ViewerCore", targets: ["ViewerCore"])],
    targets: [
        .systemLibrary(name: "CHoshiCore"),
        .target(name: "ViewerCore", dependencies: ["CHoshiCore"]),
        .testTarget(name: "ViewerCoreTests", dependencies: ["ViewerCore"]),
    ]
)
