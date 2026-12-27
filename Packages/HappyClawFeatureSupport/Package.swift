// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HappyClawFeatureSupport",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(name: "HappyClawFeatureSupport", targets: ["HappyClawFeatureSupport"]),
    ],
    dependencies: [
        .package(path: "../HappyClawKit"),
        .package(path: "../HappyClawCore"),
        .package(path: "../HappyClawSession"),
        .package(path: "../HappyClawDesignSystem"),
    ],
    targets: [
        .target(
            name: "HappyClawFeatureSupport",
            dependencies: [
                .product(name: "HappyClawKit", package: "HappyClawKit"),
                .product(name: "HappyClawCore", package: "HappyClawCore"),
                .product(name: "HappyClawSession", package: "HappyClawSession"),
                .product(name: "HappyClawDesignTokens", package: "HappyClawDesignSystem"),
                .product(name: "HappyClawDesignSystem", package: "HappyClawDesignSystem"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "HappyClawFeatureSupportTests",
            dependencies: [
                "HappyClawFeatureSupport",
                .product(name: "HappyClawKit", package: "HappyClawKit"),
                .product(name: "HappyClawCore", package: "HappyClawCore"),
                .product(name: "HappyClawSession", package: "HappyClawSession"),
                .product(name: "HappyClawDesignTokens", package: "HappyClawDesignSystem"),
                .product(name: "HappyClawDesignSystem", package: "HappyClawDesignSystem"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
