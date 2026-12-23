// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "OpenDive",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DiveKit", targets: ["DiveKit"]),
        .executable(name: "OpenDive", targets: ["OpenDive"]),
    ],
    targets: [
        .target(name: "DiveKit", swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "OpenDive", dependencies: ["DiveKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "dive-bench", dependencies: ["DiveKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "DiveKitTests", dependencies: ["DiveKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "SetupTests", dependencies: ["OpenDive"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
