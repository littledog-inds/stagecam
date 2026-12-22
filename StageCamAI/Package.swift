// swift-tools-version: 6.0
import PackageDescription

// StageCamAI: 100% local on-device macOS AI post-production editor for StageCam.
// Uses only native Apple Silicon frameworks (Vision, SoundAnalysis, AVFoundation, Accelerate,
// Foundation XMLDocument) with zero external dependencies and zero outbound network calls.
let package = Package(
    name: "StageCamAI",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "StageCamAICore", targets: ["StageCamAICore"]),
        .executable(name: "stagecam-edit", targets: ["stagecam-edit"]),
    ],
    targets: [
        .target(
            name: "StageCamAICore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "stagecam-edit",
            dependencies: ["StageCamAICore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "StageCamAICoreTests",
            dependencies: ["StageCamAICore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
