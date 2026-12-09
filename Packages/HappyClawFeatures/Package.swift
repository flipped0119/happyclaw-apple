// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HappyClawFeatures",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(name: "HappyClawFeatures", targets: ["HappyClawFeatures"]),
    ],
    dependencies: [
        .package(path: "../HappyClawKit"),
        .package(path: "../HappyClawCore"),
        .package(path: "../HappyClawDemo"),
        .package(path: "../HappyClawDiagnostics"),
        .package(path: "../HappyClawDesignSystem"),
        .package(path: "../HappyClawSession"),
        .package(path: "../HappyClawVoice"),
    ],
    targets: [
        .target(
            name: "HappyClawFeatures",
            dependencies: [
                .product(name: "HappyClawKit", package: "HappyClawKit"),
                .product(name: "HappyClawCore", package: "HappyClawCore"),
                .product(name: "HappyClawDemo", package: "HappyClawDemo"),
                .product(name: "HappyClawDiagnostics", package: "HappyClawDiagnostics"),
                .product(name: "HappyClawDesignTokens", package: "HappyClawDesignSystem"),
                .product(name: "HappyClawDesignSystem", package: "HappyClawDesignSystem"),
                .product(name: "HappyClawSession", package: "HappyClawSession"),
                .product(name: "HappyClawVoice", package: "HappyClawVoice"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "HappyClawFeaturesTests",
            dependencies: [
                "HappyClawFeatures",
                .product(name: "HappyClawCore", package: "HappyClawCore"),
                .product(name: "HappyClawDemo", package: "HappyClawDemo"),
                .product(name: "HappyClawDemoTesting", package: "HappyClawDemo"),
                .product(name: "HappyClawKit", package: "HappyClawKit"),
                .product(name: "HappyClawSession", package: "HappyClawSession"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
