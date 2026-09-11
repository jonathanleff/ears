// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Ears",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "EarsCore", targets: ["EarsCore"]),
        .executable(name: "Ears", targets: ["Ears"]),
    ],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.15.5"),
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", exact: "1.1.0"),
        .package(url: "https://github.com/google/GoogleSignIn-iOS.git", exact: "9.0.0"),
    ],
    targets: [
        .target(name: "EarsCore"),
        // Speaker-analysis backends shared by the app and the DiarizeBackfill tool.
        .target(
            name: "EarsDiarization",
            dependencies: [
                "EarsCore",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            swiftSettings: [.enableUpcomingFeature("StrictConcurrency")]
        ),
        .executableTarget(
            name: "Ears",
            dependencies: [
                "EarsCore",
                "EarsDiarization",
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "WhisperKit", package: "WhisperKit"),
                .product(name: "GoogleSignIn", package: "GoogleSignIn-iOS"),
            ],
            swiftSettings: [.enableUpcomingFeature("StrictConcurrency")]
        ),
        .executableTarget(
            name: "DiarizeBackfill",
            dependencies: [
                "EarsCore",
                "EarsDiarization",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ]
        ),
        .testTarget(name: "EarsTests", dependencies: ["Ears", "EarsDiarization"], exclude: ["Fixtures"]),
        .testTarget(name: "EarsCoreTests", dependencies: ["EarsCore"]),
        .testTarget(name: "EarsAppTests", dependencies: ["Ears", "EarsDiarization"]),
    ]
)
