// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HappyClawVoice",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "HappyClawVoice", targets: ["HappyClawVoice"])],
    dependencies: [.package(path: "../HappyClawKit")],
    targets: [
        .target(
            name: "HappyClawVoice",
            dependencies: [.product(name: "HappyClawKit", package: "HappyClawKit")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "HappyClawVoiceTests",
            dependencies: ["HappyClawVoice"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
