// swift-tools-version: 6.0
// Core: models, protocols and shared types. The contract between modules.

import PackageDescription

let package = Package(
    name: "Core",
    defaultLocalization: "en",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "Core", targets: ["Core"]),
        // In-memory implementations of the Core protocols, for previews and tests.
        // Never link from the shipping app's production code paths.
        .library(name: "CoreMocks", targets: ["CoreMocks"]),
    ],
    targets: [
        .target(name: "Core", resources: [.process("Resources")]),
        .target(
            name: "CoreMocks",
            dependencies: ["Core"],
            resources: [.copy("SampleBooks")]
        ),
        .testTarget(name: "CoreTests", dependencies: ["Core", "CoreMocks"]),
    ]
)
