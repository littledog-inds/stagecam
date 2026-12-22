// swift-tools-version: 6.0
import PackageDescription

// StageCamSync: 100% local macOS post-production sync engine and Final Cut Pro multicam FCPXML
// exporter. Intentionally independent of StageCamKit iOS UI and external packages so it builds
// and tests offline on macOS with zero impact on iOS builds or OpenCine pinning.
let package = Package(
    name: "StageCamSync",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "StageCamSyncCore", targets: ["StageCamSyncCore"]),
        .executable(name: "stagecam-sync", targets: ["stagecam-sync"]),
    ],
    targets: [
        .target(
            name: "StageCamSyncCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "stagecam-sync",
            dependencies: ["StageCamSyncCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "StageCamSyncTests",
            dependencies: ["StageCamSyncCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
