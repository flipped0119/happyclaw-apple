// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "HappyClawSession",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "HappyClawSession",
            targets: ["HappyClawSession"]
        ),
    ],
    dependencies: [
        .package(path: "../HappyClawKit"),
        .package(path: "../HappyClawCore"),
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.12.1"),
    ],
    targets: [
        .target(
            name: "HappyClawSession",
            dependencies: [
                .product(name: "HappyClawKit", package: "HappyClawKit"),
                .product(name: "HappyClawCore", package: "HappyClawCore"),
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "HappyClawSessionTests",
            dependencies: [
                "HappyClawSession",
                .product(name: "HappyClawKit", package: "HappyClawKit"),
                .product(name: "HappyClawCore", package: "HappyClawCore"),
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
