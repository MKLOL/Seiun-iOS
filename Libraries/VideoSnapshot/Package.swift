// swift-tools-version: 6.0
import PackageDescription

// A separate image keeps Objective-C exception handling out of the executable.
// Swift, C++ and Rust already use all three of its compact unwind personality slots.
let package = Package(
    name: "VideoSnapshot",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "VideoSnapshot", type: .dynamic, targets: ["VideoSnapshot"])],
    dependencies: [.package(url: "https://github.com/videolan/vlckit.git", exact: "4.0.0-a28")],
    targets: [
        .target(name: "VideoSnapshot", dependencies: [.product(name: "VLCKit", package: "vlckit")])
    ]
)
