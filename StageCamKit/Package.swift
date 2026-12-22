// swift-tools-version: 6.0
import PackageDescription

// StageCamKit: all app logic for the StageCam controller/camera app. The Xcode app target is a
// thin shell over this package, so the logic builds and tests headless with `swift test`.
//
// The OpenCine pin. This line is the single source of truth: OpenCinePin.revision (Swift) and
// every Package.resolved must match it, which scripts/check-pin.sh enforces. Upgrade only
// between shows, to a commit that a shipping OpenPocketCine build has run on hardware
// (see docs/plans/phase1-chunk1-skeleton.md).
let openCineRevision = "936570cc38416701be5669f7d33c838b574d478f"

let package = Package(
    name: "StageCamKit",
    // iOS 26 is the app's target (iPad mini 5's last release). macOS is listed only so that
    // `swift test` can run on the Mac; no macOS app ships.
    platforms: [.iOS("26.0"), .macOS(.v14)],
    products: [
        .library(name: "StageCamKit", targets: ["StageCamKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/erik-sutton95/OpenCine.git", revision: openCineRevision),
    ],
    targets: [
        .target(
            name: "StageCamKit",
            dependencies: [
                .product(name: "OpenCineCore", package: "OpenCine"),
                .product(name: "OpenCineMedia", package: "OpenCine"),
                .product(name: "OpenCineCameraVocabulary", package: "OpenCine"),
                .product(name: "OpenCineMulticam", package: "OpenCine"),
                .product(name: "OpenCineDJI", package: "OpenCine"),
                .product(name: "Insta360Protocol", package: "OpenCine"),
                .product(name: "Insta360Apple", package: "OpenCine"),
                // Bluetooth / Wi-Fi / datalink transport; only meaningful on iOS.
                .product(name: "OpenCineDJIApple", package: "OpenCine", condition: .when(platforms: [.iOS])),
            ],
            resources: [
                .process("Resources"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "StageCamKitTests",
            dependencies: ["StageCamKit"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
