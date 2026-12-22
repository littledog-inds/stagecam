import Foundation
import Testing
@testable import StageCamKit

@Suite("About StageCam metadata")
struct AboutInfoTests {
    @Test("Version display and empty fallbacks stay well-formed")
    func versionDisplayAndFallbacks() {
        let info = StageCamAboutInfo(
            marketingVersion: "0.2.0",
            buildNumber: "42",
            bundleIdentifier: "com.littledoginds.stagecam",
            firmwareCatalogDate: "2026-12-21"
        )
        #expect(info.versionDisplay == "v0.2.0 (42)")
        #expect(info.openCineRevision == OpenCinePin.revision)
        #expect(info.openCineShortRevision == OpenCinePin.shortRevision)
        #expect(OpenCinePin.isFullCommitSHA)

        let fallback = StageCamAboutInfo(
            marketingVersion: "   ",
            buildNumber: "",
            bundleIdentifier: " ",
            firmwareCatalogDate: "2026-12-21"
        )
        #expect(fallback.marketingVersion == "0.1.0")
        #expect(fallback.buildNumber == "1")
        #expect(fallback.bundleIdentifier == "com.littledoginds.stagecam")
        #expect(fallback.versionDisplay == "v0.1.0 (1)")
    }

    @Test("Third-party notices include pinned OpenCine Apache 2.0 attribution")
    func thirdPartyNoticesIncludeOpenCine() {
        let info = StageCamAboutInfo.current(firmwareCatalogDate: "2026-12-21")
        let openCine = info.thirdPartyNotices.first { $0.id == "opencine" }
        #expect(openCine != nil)
        #expect(openCine?.license == "Apache License 2.0")
        #expect(openCine?.revision == OpenCinePin.revision)
        #expect(
            Set(openCine?.linkedModules ?? []) == Set([
                "OpenCineCore",
                "OpenCineMedia",
                "OpenCineCameraVocabulary",
                "OpenCineMulticam",
                "OpenCineDJI",
                "OpenCineDJIApple",
                "OpenCineMotion",
                "Insta360Protocol",
                "Insta360Apple",
                "CKcp",
            ])
        )
        let ckcp = info.thirdPartyNotices.first { $0.id == "ckcp" }
        #expect(ckcp != nil)
        #expect(ckcp?.license == "MIT License")
        #expect(ckcp?.licenseText.contains("Lin Wei") == true)
        #expect(info.safetyGuarantees.count == 4)
        #expect(info.trademarkNotice.contains("independent open-source project"))
    }

    @Test("Diagnostic summary formats version and pin without private fields")
    func diagnosticSummaryFormatting() {
        let info = StageCamAboutInfo(
            marketingVersion: "0.2.0",
            buildNumber: "17",
            bundleIdentifier: "com.littledoginds.stagecam",
            firmwareCatalogDate: "2026-12-21"
        )
        let summary = info.diagnosticSummary(deviceModel: "iPad mini", osVersion: "iPadOS 26.0")
        #expect(summary.contains("StageCam v0.2.0 (17)"))
        #expect(summary.contains("Bundle: com.littledoginds.stagecam"))
        #expect(summary.contains("OpenCine: \(OpenCinePin.shortRevision) (\(OpenCinePin.revision))"))
        #expect(summary.contains("Firmware Catalog: 2026-12-21"))
        #expect(summary.contains("Device: iPad mini · iPadOS 26.0"))

        let minimal = info.diagnosticSummary(deviceModel: " ", osVersion: "")
        #expect(!minimal.contains("Device:"))
    }
}
