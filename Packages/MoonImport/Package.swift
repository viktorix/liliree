// swift-tools-version: 6.0
// MoonImport: Moon+ Reader progress parser and matcher.

import PackageDescription

let package = Package(
    name: "MoonImport",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "MoonImport", targets: ["MoonImport"]),
    ],
    dependencies: [
        .package(path: "../Core"),
    ],
    targets: [
        .target(name: "MoonImport", dependencies: [.product(name: "Core", package: "Core")]),
        .testTarget(
            name: "MoonImportTests",
            dependencies: ["MoonImport", .product(name: "CoreMocks", package: "Core")],
            resources: [.copy("Fixtures")]
        ),
    ]
)
