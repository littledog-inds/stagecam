import Foundation
import Testing
@testable import StageCamKit

@Suite("Privacy Manifest, Compliance & Local Data Erasure")
struct PrivacyComplianceTests {
    @Test("StageCamKit bundles PrivacyInfo.xcprivacy with all 4 Required Reason API categories")
    func bundledPrivacyManifestDeclaresRequiredAPIs() throws {
        let url = try #require(
            Bundle.module.url(forResource: "PrivacyInfo", withExtension: "xcprivacy")
        )
        let data = try Data(contentsOf: url)
        let plist = try #require(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )

        #expect((plist["NSPrivacyTracking"] as? Bool) == false)

        let apiTypes = try #require(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        var reasonsByCategory: [String: Set<String>] = [:]
        for entry in apiTypes {
            if let type = entry["NSPrivacyAccessedAPIType"] as? String,
               let reasons = entry["NSPrivacyAccessedAPITypeReasons"] as? [String]
            {
                reasonsByCategory[type] = Set(reasons)
            }
        }

        let diskReasons = reasonsByCategory["NSPrivacyAccessedAPICategoryDiskSpace"] ?? []
        #expect(diskReasons.contains("E174.1"))
        #expect(diskReasons.contains("85F4.1"))

        let defaultsReasons = reasonsByCategory["NSPrivacyAccessedAPICategoryUserDefaults"] ?? []
        #expect(defaultsReasons.contains("CA92.1"))

        let timestampReasons = reasonsByCategory["NSPrivacyAccessedAPICategoryFileTimestamp"] ?? []
        #expect(timestampReasons.contains("C617.1"))

        let bootReasons = reasonsByCategory["NSPrivacyAccessedAPICategorySystemBootTime"] ?? []
        #expect(bootReasons.contains("35F9.1"))
    }

    @Test("StageCamAboutInfo exposes a valid HTTPS Privacy Policy URL")
    func aboutInfoPrivacyPolicyURL() {
        let info = StageCamAboutInfo(
            marketingVersion: "0.5.0",
            buildNumber: "5",
            bundleIdentifier: "com.littledoginds.stagecam",
            firmwareCatalogDate: "2026-12-22"
        )
        #expect(info.privacyPolicyURL.scheme == "https")
        #expect(info.privacyPolicyURL.host == "github.com")
        #expect(info.privacyPolicyURL.path.hasSuffix("PRIVACY.md"))
    }

    @Test("StageCamDataEraser removes local sandbox files and StageCam UserDefaults keys cleanly")
    func dataEraserRemovesLocalFilesAndUserDefaults() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("StageCamDataEraserTests-\(UUID().uuidString)", isDirectory: true)
        let appSupport = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
        let tempDir = tempRoot.appendingPathComponent("Temp", isDirectory: true)
        let takesDir = appSupport.appendingPathComponent("Takes", isDirectory: true)
        let offloadDir = tempDir.appendingPathComponent("StageCamOffload", isDirectory: true)
        try FileManager.default.createDirectory(at: takesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: offloadDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        try Data("{}".utf8).write(to: appSupport.appendingPathComponent("show-kit.json"))
        try Data("{}".utf8).write(to: appSupport.appendingPathComponent("gear-inventory.json"))
        try Data("log".utf8).write(to: appSupport.appendingPathComponent("session.log"))
        try Data("take".utf8).write(to: takesDir.appendingPathComponent("show-take.json"))
        try Data("clip".utf8).write(to: offloadDir.appendingPathComponent("clip.mp4"))

        let suiteName = "com.littledoginds.stagecam.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("controller", forKey: DeviceRoleOverrideStore.defaultsKey)
        defaults.set("off", forKey: NotificationLifespanStore.defaultsKey)

        let report = StageCamDataEraser.eraseAllLocalData(
            appSupportDirectory: appSupport,
            temporaryDirectory: tempDir,
            userDefaults: defaults,
            eraseKeychain: false
        )

        #expect(report.succeeded)
        #expect(report.removedFiles.contains("show-kit.json"))
        #expect(report.removedFiles.contains("gear-inventory.json"))
        #expect(report.removedFiles.contains("session.log"))
        #expect(report.removedFiles.contains("Takes"))
        #expect(report.removedFiles.contains("StageCamOffload"))
        #expect(report.clearedUserDefaultsKeys.contains(DeviceRoleOverrideStore.defaultsKey))
        #expect(report.clearedUserDefaultsKeys.contains(NotificationLifespanStore.defaultsKey))
        #expect(!FileManager.default.fileExists(atPath: appSupport.appendingPathComponent("show-kit.json").path))
        #expect(!FileManager.default.fileExists(atPath: takesDir.path))
        #expect(defaults.object(forKey: DeviceRoleOverrideStore.defaultsKey) == nil)
    }
}
