// swift-tools-version: 6.2

import PackageDescription

// Swift 6 language mode (full data-race checking) is the default for these tools.
// The upcoming features below opt in to what later language modes will require.
let swiftSettings: [SwiftSetting] = [
    // Existential types must be written `any P`.
    .enableUpcomingFeature("ExistentialAny"),
    // Imports are `internal` unless marked `public import`, so dependencies never leak into the public API by accident.
    .enableUpcomingFeature("InternalImportsByDefault"),
    // Members are only visible from modules this file actually imports.
    .enableUpcomingFeature("MemberImportVisibility"),
    // Nonisolated async functions run on the caller's actor instead of hopping to the global executor.
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    // Protocol conformances of actor-isolated types are inferred to be isolated to that actor.
    .enableUpcomingFeature("InferIsolatedConformances"),
]

let package = Package(
    name: "swift-storage",
    // Minimums for `Synchronization.Mutex`. Tools 6.2 is required for `isolated deinit` and the upcoming features below.
    platforms: [.macOS(.v15), .iOS(.v18), .tvOS(.v18), .watchOS(.v11), .visionOS(.v2)],
    products: [
        .library(name: "Storage", targets: ["Storage"]),
    ],
    dependencies: [
        .package(url: "https://github.com/JonathanStorey/swift-versioning", branch: "main"),
    ],
    targets: [
        .target(
            name: "Storage",
            dependencies: [.product(name: "Versioning", package: "swift-versioning")],
            exclude: ["FileStorage/README.md", "PublicStorage/README.md", "RefreshableBinding/README.md", "UserStorage/README.md"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "StorageTests",
            dependencies: ["Storage", .product(name: "Versioning", package: "swift-versioning")],
            swiftSettings: swiftSettings
        ),
    ]
)
