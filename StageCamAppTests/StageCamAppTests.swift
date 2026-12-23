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
        try recorder.eraseLocalNodeData()
        #expect(!recorder.shareStorageWithController)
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

    @Test("ControllerLayoutMetrics computes grid columns, asymmetric mosaic eligibility, and storage banners")
    func controllerLayoutMetricsAndStorageBanners() {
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

        #expect(ControllerLayoutMetrics.criticalStorageBannerMessage(from: []) == nil)
        let lowMsg = ControllerLayoutMetrics.criticalStorageBannerMessage(from: [
            (nickname: "Pocket 3", alertLevel: .critical, compactSummary: "8m"),
        ])
        #expect(lowMsg == "Low camera storage: Pocket 3 (8m).")

        let fullMsg = ControllerLayoutMetrics.criticalStorageBannerMessage(from: [
            (nickname: "Wide", alertLevel: .critical, compactSummary: "5m"),
            (nickname: "Action 6", alertLevel: .full, compactSummary: "0m"),
        ])
        #expect(fullMsg == "Action 6: storage full — swap SD card or free space before recording.")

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
}
