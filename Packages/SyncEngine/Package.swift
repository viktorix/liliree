// swift-tools-version: 6.0
// SyncEngine: Progress, marker, and metadata sync via the sync folder.

import PackageDescription

let package = Package(
    name: "SyncEngine",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "SyncEngine", targets: ["SyncEngine"]),
    ],
    dependencies: [
        .package(path: "../Core"),
    ],
    targets: [
        .target(name: "SyncEngine", dependencies: [.product(name: "Core", package: "Core")]),
        .testTarget(
            name: "SyncEngineTests",
            dependencies: ["SyncEngine", .product(name: "CoreMocks", package: "Core")]
        ),
    ]
)
