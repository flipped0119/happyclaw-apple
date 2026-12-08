// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "HappyClawDiagnostics",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "HappyClawDiagnostics",
            targets: ["HappyClawDiagnostics"]
        ),
    ],
    dependencies: [
        .package(path: "../HappyClawKit"),
    ],
    targets: [
        .target(
            name: "HappyClawDiagnostics",
            dependencies: [
                .product(name: "HappyClawKit", package: "HappyClawKit"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "HappyClawDiagnosticsTests",
            dependencies: [
                "HappyClawDiagnostics",
                .product(name: "HappyClawKit", package: "HappyClawKit"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
