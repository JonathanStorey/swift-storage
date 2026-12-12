// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "swift-storage",
    // Minimums for `Synchronization.Mutex`; Swift Testing ships with the 6.0 toolchain.
    platforms: [.macOS(.v15), .iOS(.v18), .tvOS(.v18), .watchOS(.v11), .visionOS(.v2)],
    products: [
        .library(name: "Storage", targets: ["Storage"]),
    ],
    targets: [
        .target(name: "Storage"),
        .testTarget(name: "StorageTests", dependencies: ["Storage"]),
    ]
)
