// swift-tools-version: 6.0
// LibraryUI: library grid, shelves, book details, metadata editor.

import PackageDescription

let package = Package(
    name: "LibraryUI",
    defaultLocalization: "en",
    platforms: [.iOS(.v18)],
    products: [
        .library(name: "LibraryUI", targets: ["LibraryUI"]),
    ],
    dependencies: [
        .package(path: "../Core"),
    ],
    targets: [
        .target(
            name: "LibraryUI",
            dependencies: [
                .product(name: "Core", package: "Core"),
                // For SwiftUI previews only.
                .product(name: "CoreMocks", package: "Core"),
            ],
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "LibraryUITests",
            dependencies: ["LibraryUI", .product(name: "CoreMocks", package: "Core")]
        ),
    ]
)
