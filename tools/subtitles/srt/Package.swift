// swift-tools-version: 6.0
import PackageDescription

// Runs the app's own subtitle import on a Mac. Build it with `../seiun-srt.sh`, which links the shared core.
let package = Package(
    name: "seiun-srt",
    platforms: [.macOS(.v15)],
    dependencies: [.package(path: "../../../Libraries/ViewerCore")],
    targets: [.executableTarget(name: "seiun-srt", dependencies: ["ViewerCore"])]
)
