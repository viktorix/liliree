// swift-tools-version: 6.0
// CloudClient: NextcloudKit wrapper: login, WebDAV listing, downloads.

import PackageDescription

let package = Package(
    name: "CloudClient",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "CloudClient", targets: ["CloudClient"]),
    ],
    dependencies: [
        .package(path: "../Core"),
        .package(url: "https://github.com/nextcloud/NextcloudKit.git", exact: "7.7.0"),
    ],
    targets: [
        .target(
            name: "CloudClient",
            dependencies: [
                .product(name: "Core", package: "Core"),
                .product(name: "NextcloudKit", package: "NextcloudKit"),
            ]
        ),
        .testTarget(
            name: "CloudClientTests",
            dependencies: [
                "CloudClient",
                .product(name: "Core", package: "Core"),
                .product(name: "NextcloudKit", package: "NextcloudKit"),
            ],
            resources: [.copy("Fixtures")]
        ),
    ]
)
