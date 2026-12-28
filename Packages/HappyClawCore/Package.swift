// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HappyClawCore",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(name: "HappyClawCore", targets: ["HappyClawCore"]),
    ],
    dependencies: [
        .package(path: "../HappyClawKit"),
    ],
    targets: [
        .target(
            name: "HappyClawCore",
            dependencies: [
                .product(name: "HappyClawKit", package: "HappyClawKit"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "HappyClawCoreTests",
            dependencies: [
                "HappyClawCore",
                .product(name: "HappyClawKit", package: "HappyClawKit"),
            ],
            resources: [
                .copy("Fixtures"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
