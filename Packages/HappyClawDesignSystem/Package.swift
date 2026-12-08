// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HappyClawDesignSystem",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(name: "HappyClawDesignTokens", targets: ["HappyClawDesignTokens"]),
        .library(name: "HappyClawDesignSystem", targets: ["HappyClawDesignSystem"]),
    ],
    dependencies: [
        .package(path: "../HappyClawCore"),
    ],
    targets: [
        .target(
            name: "HappyClawDesignTokens",
            dependencies: [],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .target(
            name: "HappyClawDesignSystem",
            dependencies: [
                "HappyClawDesignTokens",
                .product(name: "HappyClawCore", package: "HappyClawCore"),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "HappyClawDesignTokensTests",
            dependencies: ["HappyClawDesignTokens"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "HappyClawDesignSystemTests",
            dependencies: [
                "HappyClawDesignSystem",
                "HappyClawDesignTokens",
                .product(name: "HappyClawCore", package: "HappyClawCore"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
