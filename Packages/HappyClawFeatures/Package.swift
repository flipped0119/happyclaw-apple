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
        .package(path: "../HappyClawFeatureSupport"),
        .package(path: "../HappyClawChatUI"),
        .package(path: "../HappyClawSession"),
        .package(path: "../HappyClawVoice"),
        // Test-only: macOS layout screenshot baselines (#189). Pinned to an exact release.
        .package(url: "https://github.com/pointfreeco/swift-snapshot-testing", exact: "1.19.7"),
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
                .product(name: "HappyClawFeatureSupport", package: "HappyClawFeatureSupport"),
                .product(name: "HappyClawChatUI", package: "HappyClawChatUI"),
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
                .product(name: "HappyClawFeatureSupport", package: "HappyClawFeatureSupport"),
                .product(name: "HappyClawChatUI", package: "HappyClawChatUI"),
                .product(name: "HappyClawKit", package: "HappyClawKit"),
                .product(name: "HappyClawSession", package: "HappyClawSession"),
                .product(name: "SnapshotTesting", package: "swift-snapshot-testing"),
            ],
            exclude: ["__Snapshots__"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
