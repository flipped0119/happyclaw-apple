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
    dependencies: [
        .package(url: "https://github.com/k2-fsa/sherpa-onnx", exact: "2.0.3"),
    ],
    targets: [
        .target(
            name: "HappyClawKit",
            dependencies: [
                .product(name: "sherpa-onnx", package: "sherpa-onnx"),
            ],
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
