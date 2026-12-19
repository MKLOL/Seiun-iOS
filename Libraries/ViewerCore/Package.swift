// swift-tools-version: 6.0
import PackageDescription

// The portable part of the video player: subtitle parsing, furigana, picture geometry, seek
// coordination, per-video state and its merge rules, and the playback event log. It came from
// Hoshi Video's ViewerCore package and has no dependencies, so `swift test` runs it on a Mac.
let package = Package(
    name: "ViewerCore",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "ViewerCore", targets: ["ViewerCore"])],
    targets: [
        .target(name: "ViewerCore"),
        .testTarget(name: "ViewerCoreTests", dependencies: ["ViewerCore"]),
    ]
)
