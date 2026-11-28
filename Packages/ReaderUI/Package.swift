// swift-tools-version: 6.0
// ReaderUI: reader screen, typography, marker, look up. Built on Readium.

import PackageDescription

let package = Package(
    name: "ReaderUI",
    defaultLocalization: "en",
    platforms: [.iOS(.v18)],
    products: [
        .library(name: "ReaderUI", targets: ["ReaderUI"]),
    ],
    dependencies: [
        .package(path: "../Core"),
        .package(url: "https://github.com/readium/swift-toolkit.git", from: "3.11.1"),
    ],
    targets: [
        .target(
            name: "ReaderUI",
            dependencies: [
                .product(name: "Core", package: "Core"),
                .product(name: "ReadiumShared", package: "swift-toolkit"),
                .product(name: "ReadiumStreamer", package: "swift-toolkit"),
                .product(name: "ReadiumNavigator", package: "swift-toolkit"),
            ],
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "ReaderUITests",
            dependencies: ["ReaderUI", .product(name: "CoreMocks", package: "Core")]
        ),
    ]
)
