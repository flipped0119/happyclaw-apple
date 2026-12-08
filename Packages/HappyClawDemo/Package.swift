// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HappyClawDemo",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(name: "HappyClawDemo", targets: ["HappyClawDemo"]),
    ],
    dependencies: [
        .package(path: "../HappyClawKit"),
        .package(path: "../HappyClawCore"),
    ],
    targets: [
        .target(
            name: "HappyClawDemo",
            dependencies: [
                .product(name: "HappyClawKit", package: "HappyClawKit"),
                .product(name: "HappyClawCore", package: "HappyClawCore"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "HappyClawDemoTests",
            dependencies: [
                "HappyClawDemo",
                .product(name: "HappyClawKit", package: "HappyClawKit"),
                .product(name: "HappyClawCore", package: "HappyClawCore"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
