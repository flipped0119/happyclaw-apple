// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HappyClawChatUI",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(name: "HappyClawChatUI", targets: ["HappyClawChatUI"]),
    ],
    dependencies: [
        .package(path: "../HappyClawKit"),
        .package(path: "../HappyClawCore"),
        .package(path: "../HappyClawSession"),
        .package(path: "../HappyClawDesignSystem"),
        .package(path: "../HappyClawFeatureSupport"),
    ],
    targets: [
        .target(
            name: "HappyClawChatUI",
            dependencies: [
                .product(name: "HappyClawKit", package: "HappyClawKit"),
                .product(name: "HappyClawCore", package: "HappyClawCore"),
                .product(name: "HappyClawSession", package: "HappyClawSession"),
                .product(name: "HappyClawDesignTokens", package: "HappyClawDesignSystem"),
                .product(name: "HappyClawDesignSystem", package: "HappyClawDesignSystem"),
                .product(name: "HappyClawFeatureSupport", package: "HappyClawFeatureSupport"),
            ],
            resources: [
                .copy("Resources/Mermaid"),
                .copy("Resources/KaTeX"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "HappyClawChatUITests",
            dependencies: [
                "HappyClawChatUI",
                .product(name: "HappyClawKit", package: "HappyClawKit"),
                .product(name: "HappyClawCore", package: "HappyClawCore"),
                .product(name: "HappyClawSession", package: "HappyClawSession"),
                .product(name: "HappyClawDesignTokens", package: "HappyClawDesignSystem"),
                .product(name: "HappyClawDesignSystem", package: "HappyClawDesignSystem"),
                .product(name: "HappyClawFeatureSupport", package: "HappyClawFeatureSupport"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
