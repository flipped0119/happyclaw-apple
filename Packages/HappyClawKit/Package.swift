// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "HappyClawKit",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "HappyClawKit",
            targets: ["HappyClawKit"]
        ),
    ],
    targets: [
        .target(
            name: "HappyClawKit",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "HappyClawKitTests",
            dependencies: ["HappyClawKit"],
            // Server contract fixtures are read from disk via #filePath, not bundled.
            exclude: ["Fixtures"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
