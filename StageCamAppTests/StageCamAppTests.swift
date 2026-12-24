import Foundation
import StageCamKit
import Testing
@testable import StageCam

private final class FailingSecretStore: SecretStore, @unchecked Sendable {
    struct StubError: Error {}
    func readSecret(account: String) throws -> String? { throw StubError() }
    func writeSecret(_ value: String, account: String) throws { throw StubError() }
    func deleteSecret(account: String) throws { throw StubError() }
}

private final class AppTestInMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    func readSecret(account: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[account]
    }

    func writeSecret(_ value: String, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        values[account] = value
    }

    func deleteSecret(account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        values.removeValue(forKey: account)
    }
}

private func makeIsolatedDefaults() throws -> (suiteName: String, defaults: UserDefaults) {
    let suiteName = "com.littledoginds.stagecam.apptests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    return (suiteName, defaults)
}

@Suite("StageCam App Target Unit Tests", .serialized)
struct StageCamAppTests {
    @Test("PhoneCameraRecorder passcode storage trims, deletes on blank, and fails closed on Keychain error")
    @MainActor
    func phoneCameraRecorderPasscodeLifecycleAndFailClosed() throws {
        let (suiteName, defaults) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let memoryStore = AppTestInMemorySecretStore()
        let recorder = PhoneCameraRecorder(secretStore: memoryStore, userDefaults: defaults)

        // Empty Keychain returns `.success(nil)`.
        let emptyResult = recorder.loadPasscodeResult()
        switch emptyResult {
        case .success(let value):
            #expect(value == nil)
        case .failure(let error):
            Issue.record("Expected nil passcode, got error: \(error)")
        }

        // Saving trims whitespace and persists in SecretStore.
        try recorder.savePasscode("  show-pass-42  ")
        switch recorder.loadPasscodeResult() {
        case .success(let value):
            #expect(value == "show-pass-42")
        case .failure(let error):
            Issue.record("Expected saved passcode, got error: \(error)")
        }

        // Blank passcode deletes the stored credential.
        try recorder.savePasscode("   \n ")
        switch recorder.loadPasscodeResult() {
        case .success(let value):
            #expect(value == nil)
        case .failure(let error):
            Issue.record("Expected nil after delete, got error: \(error)")
        }

        // Keychain failure MUST propagate `.failure` so PhoneCameraServer fails closed.
        let failingRecorder = PhoneCameraRecorder(secretStore: FailingSecretStore(), userDefaults: defaults)
        switch failingRecorder.loadPasscodeResult() {
        case .success(let value):
            Issue.record("Expected failure on Keychain read error, got success(\(String(describing: value)))")
        case .failure:
            #expect(Bool(true))
        }
    }

    @Test("PhoneCameraRecorder clamps movieFragmentInterval, keeps storage telemetry opt-in, and erases isolated defaults cleanly")
    @MainActor
    func phoneCameraRecorderPreferencesStorageOptInAndErase() throws {
        let (suiteName, defaults) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let memoryStore = AppTestInMemorySecretStore()
        let recorder = PhoneCameraRecorder(secretStore: memoryStore, userDefaults: defaults)

        #expect(!recorder.shareStorageWithController)

        // Fragment interval clamps cleanly to [1.0, 30.0] seconds and guards non-finite values.
        recorder.setMovieFragmentInterval(seconds: 0.25)
        #expect(recorder.movieFragmentIntervalSeconds == 1.0)
        recorder.setMovieFragmentInterval(seconds: 90.0)
        #expect(recorder.movieFragmentIntervalSeconds == 30.0)
        recorder.setMovieFragmentInterval(seconds: .nan)
        #expect(recorder.movieFragmentIntervalSeconds == PhoneCameraProtocol.defaultFragmentIntervalSeconds)
        recorder.setMovieFragmentInterval(seconds: 4.0)
        #expect(recorder.movieFragmentIntervalSeconds == 4.0)

        // Apple 85F4.1 DiskSpace privacy compliance: storage capacity stays nil over LAN unless opted in.
        let statusOptedOut = recorder.currentStatus(serverPort: PhoneCameraProtocol.defaultPort)
        #expect(statusOptedOut.storageFreeMB == nil)
        #expect(statusOptedOut.storageTotalMB == nil)

        recorder.shareStorageWithController = true
        let statusOptedIn = recorder.currentStatus(serverPort: PhoneCameraProtocol.defaultPort)
        #expect(statusOptedIn.storageFreeMB == recorder.storageFreeMB)
        #expect(statusOptedIn.storageTotalMB == recorder.storageTotalMB)

        // Erase clears Keychain passcode and resets preferences while idle.
        try recorder.savePasscode("secret-node-pin")
        var customConsent = PhoneNodeLocalMetadataConsent.default
        customConsent.allowManualVenueLabel = true
        customConsent.allowCueChapters = false
        recorder.localMetadataConsent = customConsent
        #expect(PhoneNodeLocalMetadataConsent.load(from: defaults) == customConsent)

        try recorder.eraseLocalNodeData()
        #expect(!recorder.shareStorageWithController)
        #expect(recorder.localMetadataConsent == .default)
        #expect(PhoneNodeLocalMetadataConsent.load(from: defaults) == .default)
        #expect(recorder.movieFragmentIntervalSeconds == PhoneCameraProtocol.defaultFragmentIntervalSeconds)
        #expect(recorder.resolution == .p4K)
        #expect(recorder.frameRate == 30)
        switch recorder.loadPasscodeResult() {
        case .success(let value):
            #expect(value == nil)
        case .failure(let error):
            Issue.record("Unexpected error after erase: \(error)")
        }
    }

    @Test("PhoneCameraRecorder advertises metadata extension, journals idempotent cues, and respects local privacy defaults")
    @MainActor
    func phoneCameraRecorderMetadataExtensionAndCueJournaling() throws {
        let (suiteName, defaults) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempRecordings = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-app-recorder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRecordings, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRecordings) }

        let recorder = PhoneCameraRecorder(
            secretStore: AppTestInMemorySecretStore(),
            userDefaults: defaults,
            recordingsDirectory: tempRecordings
        )

        // Default local consent keeps sensitive opt-ins strictly off.
        #expect(recorder.localMetadataConsent.allowManualVenueLabel == false)
        #expect(recorder.localMetadataConsent.allowGPSInVideo == false)

        let status = recorder.currentStatus(serverPort: PhoneCameraProtocol.defaultPort)
        #expect(status.metadataExtensionVersion == PhoneCameraProtocol.metadataExtensionVersion)
        #expect(status.containerFormat == "mov")

        // Idle cue commands MUST be ignored so cues can never leak across take boundaries.
        let cueID = UUID()
        let cue = PhoneNodeCuePayload(id: cueID, cueType: .segment, label: "Opening", timestampUTC: Date())
        recorder.recordLiveCue(cue, expectedTakeID: nil)
        #expect(recorder.journaledCuesForActiveTake.isEmpty)
    }

    @Test("ControllerLayoutMetrics computes grid columns, asymmetric mosaic eligibility, network label, and fragment clamp")
    func controllerLayoutMetricsAndFragmentClamp() {
        #expect(
            ControllerLayoutMetrics.gridColumnCount(
                viewportWidth: 1200,
                isCompactWidth: false,
                isAccessibilitySize: false,
                layoutPreference: .asymmetric,
                sessionCount: 5
            ) == 3
        )
        #expect(
            ControllerLayoutMetrics.gridColumnCount(
                viewportWidth: 1024,
                isCompactWidth: false,
                isAccessibilitySize: false,
                layoutPreference: .asymmetric,
                sessionCount: 4
            ) == 2
        )
        #expect(
            ControllerLayoutMetrics.gridColumnCount(
                viewportWidth: 1200,
                isCompactWidth: false,
                isAccessibilitySize: true,
                layoutPreference: .asymmetric,
                sessionCount: 6
            ) == 1
        )
        #expect(
            ControllerLayoutMetrics.gridColumnCount(
                viewportWidth: 1200,
                isCompactWidth: false,
                isAccessibilitySize: false,
                layoutPreference: .list,
                sessionCount: 6
            ) == 1
        )

        #expect(
            ControllerLayoutMetrics.shouldUseAsymmetricMosaic(
                layoutPreference: .asymmetric,
                isAccessibilitySize: false,
                isCompactWidth: false,
                sessionCount: 3
            )
        )
        #expect(
            !ControllerLayoutMetrics.shouldUseAsymmetricMosaic(
                layoutPreference: .asymmetric,
                isAccessibilitySize: false,
                isCompactWidth: false,
                sessionCount: 2
            )
        )

        #expect(ControllerLayoutMetrics.displayNetworkName(rawSSID: "   ") == "Set Show Wi-Fi")
        #expect(ControllerLayoutMetrics.displayNetworkName(rawSSID: " SHOW_5G ") == "SHOW_5G")

        #expect(ControllerLayoutMetrics.clampedFragmentInterval(seconds: .nan) == PhoneCameraProtocol.defaultFragmentIntervalSeconds)
        #expect(ControllerLayoutMetrics.clampedFragmentInterval(seconds: 0.1) == 1.0)
        #expect(ControllerLayoutMetrics.clampedFragmentInterval(seconds: 45.0) == 30.0)
    }

    @Test("StageCamMetricKitSubscriber sums multi-sample histogram buckets and serializes start/stop")
    func metricKitSubscriberHistogramSummationAndLifecycle() {
        #expect(StageCamMetricKitSubscriber.totalSampleCount(bucketCounts: []) == 0)
        #expect(StageCamMetricKitSubscriber.totalSampleCount(bucketCounts: [4]) == 4)
        #expect(StageCamMetricKitSubscriber.totalSampleCount(bucketCounts: [3, 5, 0, -2, 2]) == 10)

        let subscriber = StageCamMetricKitSubscriber()
        #expect(!subscriber.isActive)

        subscriber.start()
        #expect(subscriber.isActive)
        subscriber.start()
        #expect(subscriber.isActive)

        subscriber.stop()
        #expect(!subscriber.isActive)
        subscriber.stop()
        #expect(!subscriber.isActive)
    }

    @Test("StoragePillPresentation honors storageAlertLevel including FULL and LOW identically for Phone and DJI cards (S5)")
    func storagePillPresentationParity() {
        let fullByBytes = CameraStoragePresentation(freeMB: 120, totalMB: 65536)
        let fullModel = StoragePillPresentation.resolve(from: fullByBytes)
        #expect(fullModel?.alertLevel == .full)
        #expect(fullModel?.iconName == "internaldrive.fill")
        #expect(fullModel?.badgeText == "FULL")
        #expect(fullModel?.badgeIsHeavy == true)

        let fullByRemaining = CameraStoragePresentation(freeMB: 2048, totalMB: 65536, recordRemainingSeconds: 0)
        let fullTimeModel = StoragePillPresentation.resolve(from: fullByRemaining)
        #expect(fullTimeModel?.alertLevel == .full)
        #expect(fullTimeModel?.badgeText == "FULL")

        let criticalStorage = CameraStoragePresentation(freeMB: 512, totalMB: 65536)
        let criticalModel = StoragePillPresentation.resolve(from: criticalStorage)
        #expect(criticalModel?.alertLevel == .critical)
        #expect(criticalModel?.iconName == "internaldrive")
        #expect(criticalModel?.badgeText == "LOW")
        #expect(criticalModel?.badgeIsHeavy == true)

        let warningStorage = CameraStoragePresentation(freeMB: 3072, totalMB: 65536)
        let warningModel = StoragePillPresentation.resolve(from: warningStorage)
        #expect(warningModel?.alertLevel == .warning)
        #expect(warningModel?.badgeText == "LOW")
        #expect(warningModel?.badgeIsHeavy == false)

        let normalStorage = CameraStoragePresentation(freeMB: 20480, totalMB: 65536)
        let normalModel = StoragePillPresentation.resolve(from: normalStorage)
        #expect(normalModel?.alertLevel == .normal)
        #expect(normalModel?.badgeText == nil)

        let emptyStorage = CameraStoragePresentation()
        #expect(StoragePillPresentation.resolve(from: emptyStorage) == nil)
    }

    @Test("BatteryPill formats percentage, voltage, ETA, and charging/level icons")
    func batteryPillFormattingAndIcons() {
        #expect(BatteryPill.iconName(percent: 10, isCharging: true) == "battery.100.bolt")
        #expect(BatteryPill.iconName(percent: 10, isCharging: false) == "battery.25")
        #expect(BatteryPill.iconName(percent: 45, isCharging: false) == "battery.50")
        #expect(BatteryPill.iconName(percent: 80, isCharging: false) == "battery.75")

        #expect(BatteryPill.formatSummary(percent: 72, milliVolts: nil, estimatedMinutes: nil) == "72%")
        #expect(BatteryPill.formatSummary(percent: 72, milliVolts: 7740, estimatedMinutes: 45) == "72% · 7.74V · ~45m")
        #expect(BatteryPill.formatSummary(percent: 90, milliVolts: nil, estimatedMinutes: 120) == "90% · ~2h")
        #expect(BatteryPill.formatSummary(percent: 90, milliVolts: nil, estimatedMinutes: 135) == "90% · ~2h15m")
    }
}
