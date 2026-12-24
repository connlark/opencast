// swift-tools-version: 6.4

import PackageDescription

let swift63Settings: [SwiftSetting] = [
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault")
]

let package = Package(
    name: "OpenCastPlayback",
    platforms: [
        .iOS(.v27),
        .macOS(.v15)
    ],
    products: [
        .library(name: "OpenCastPlayback", targets: ["OpenCastPlayback"])
    ],
    dependencies: [
        .package(path: "../OpenCastCore"),
        .package(path: "../OpenCastVoiceBoost")
    ],
    targets: [
        .target(
            name: "OpenCastPlayback",
            dependencies: [
                "OpenCastPauseShortening",
                .product(name: "OpenCastCore", package: "OpenCastCore"),
                .product(name: "OpenCastVoiceBoost", package: "OpenCastVoiceBoost")
            ],
            swiftSettings: [
                .defaultIsolation(MainActor.self)
            ] + swift63Settings
        ),
        .target(
            name: "OpenCastPauseShortening",
            swiftSettings: swift63Settings,
            linkerSettings: [
                .linkedFramework("Accelerate")
            ]
        ),
        .executableTarget(
            name: "PauseShorteningLab",
            dependencies: ["OpenCastPauseShortening"],
            swiftSettings: swift63Settings
        ),
        .testTarget(
            name: "OpenCastPlaybackTests",
            dependencies: [
                "OpenCastPlayback",
                .product(name: "OpenCastCore", package: "OpenCastCore"),
                .product(name: "OpenCastVoiceBoost", package: "OpenCastVoiceBoost")
            ],
            // Fixtures load via #filePath; a test resource bundle would shadow
            // the main module's `Bundle.module`.
            exclude: ["Fixtures"],
            swiftSettings: swift63Settings
        ),
        .testTarget(
            name: "OpenCastPauseShorteningTests",
            dependencies: ["OpenCastPauseShortening"],
            swiftSettings: swift63Settings
        )
    ],
    swiftLanguageModes: [.v6]
)
