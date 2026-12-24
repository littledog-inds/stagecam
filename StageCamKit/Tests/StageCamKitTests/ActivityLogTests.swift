import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

/// Deterministic sleep gate for testing `ActivityNotificationController` auto-dismiss timing
/// without wall-clock flakiness.
private actor SleepGate {
    private var waiters: [(id: Int, duration: Duration, continuation: CheckedContinuation<Void, Error>)] = []
    private var nextID = 0
    private var recordedDurations: [Duration] = []

    func sleep(for duration: Duration) async throws {
        recordedDurations.append(duration)
        let waiterID = nextID
        nextID += 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters.append((id: waiterID, duration: duration, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func cancelWaiter(id: Int) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let entry = waiters.remove(at: idx)
            entry.continuation.resume(throwing: CancellationError())
        }
    }

    func durations() -> [Duration] {
        recordedDurations
    }

    func registrationCount() -> Int {
        nextID
    }

    func pendingIDs() -> [Int] {
        waiters.map(\.id)
    }

    func release(id: Int) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let entry = waiters.remove(at: idx)
            entry.continuation.resume()
        }
    }

    func releaseNext() {
        guard !waiters.isEmpty else { return }
        let entry = waiters.removeFirst()
        entry.continuation.resume()
    }
}

@MainActor
private final class ActivityLogTestTransport: DJIStationTransport {
    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { false }
    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        throw DJIStationError.noLocalStationNetwork
    }
    func scanBLE() -> AsyncStream<DJIBLEScanEvent> { AsyncStream { $0.finish() } }
    func stopBLEScan() {}
    func commissionToStation(
        camera: DJIDiscoveredCamera,
        ssid: String,
        password: String,
        excludingHosts: Set<String>,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DJICommissionResult {
        DJICommissionResult(verifiedHost: nil, stationIdentity: Data())
    }
    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { true }
}

private func makeTempLogURL() -> (dir: URL, file: URL) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("stagecam-activity-log-\(UUID().uuidString)", isDirectory: true)
    return (dir, dir.appendingPathComponent("session.log"))
}

/// Runs `work` synchronously on a genuine background GCD thread while the calling `@MainActor`
/// remains occupied, guaranteeing all background appends enqueue onto `pendingMainDelivery`
/// before any `DispatchQueue.main.async` drain executes.
private func runSynchronouslyOnBackgroundThread(_ work: @escaping @Sendable () -> Void) {
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        work()
        done.signal()
    }
    done.wait()
}

@Suite("Activity Log & Notification Lifespan", .serialized)
struct ActivityLogTests {
    @Test("Severity inference distinguishes info, warning, critical, real command failures, and ignores zero-failure summaries")
    func severityClassificationAndInference() {
        #expect(
            ActivityLogSeverity.infer(
                category: "group",
                message: "startAll targets=3 confirmed=3 failed=0 skipped=0 summary=Started 3 cameras"
            ) == .info
        )
        #expect(
            ActivityLogSeverity.infer(
                category: "dji",
                message: "connected host=192.168.8.201 errors=0"
            ) == .info
        )
        #expect(
            ActivityLogSeverity.infer(
                category: "ltc",
                message: "AVAudioSession setup warning: route changed"
            ) == .warning
        )
        #expect(
            ActivityLogSeverity.infer(
                category: "marker",
                message: "added type=highlight label=Cue 1 persisted=false"
            ) == .warning
        )
        #expect(
            ActivityLogSeverity.infer(
                category: "phoneServer",
                message: "listener failed: Address already in use"
            ) == .warning
        )
        #expect(
            ActivityLogSeverity.infer(
                category: "offload",
                message: "download failed DJI_0012.MP4: connection reset"
            ) == .warning
        )
        #expect(
            ActivityLogSeverity.infer(
                category: "cam:Wide",
                message: "stopRecording -> outcomeUnknown (no ACK after 3 retries)"
            ) == .critical
        )
        #expect(
            ActivityLogSeverity.infer(
                category: "cam:Wide",
                message: "startRecording -> timedOut"
            ) == .critical
        )
        #expect(
            ActivityLogSeverity.infer(
                category: "phone:Stage",
                message: "stopRecording -> timeout (1500ms)"
            ) == .critical
        )
        #expect(
            ActivityLogSeverity.infer(
                category: "phone:Stage",
                message: "startRecording -> refused (40ms) busy"
            ) == .critical
        )
        #expect(
            ActivityLogSeverity.infer(
                category: "offload",
                message: "listed 4 clip(s) from Critical Wide"
            ) == .info
        )
        #expect(
            ActivityLogSeverity.infer(
                category: "group",
                message: "startAll targets=3 confirmed=2 failed=1 skipped=0 summary=2 started, 1 failed"
            ) == .critical
        )
        #expect(
            ActivityLogSeverity.infer(
                category: "dji",
                message: "Pocket 3 storage full — swap SD card"
            ) == .critical
        )
        #expect(
            ActivityLogSeverity.infer(
                category: "dji",
                message: "Wide camera disconnected while recording"
            ) == .critical
        )
        #expect(ActivityLogSeverity.info < ActivityLogSeverity.warning)
        #expect(ActivityLogSeverity.warning < ActivityLogSeverity.critical)
        #expect(!ActivityLogSeverity.info.isHighPriority)
        #expect(ActivityLogSeverity.warning.isHighPriority)
        #expect(ActivityLogSeverity.critical.isHighPriority)
    }

    @Test("Category classification maps all StageCam raw categories including session prefixes")
    func categoryClassification() {
        #expect(ActivityLogCategory.classify(rawCategory: "group") == .recording)
        #expect(ActivityLogCategory.classify(rawCategory: "marker") == .recording)
        #expect(ActivityLogCategory.classify(rawCategory: "dji") == .cameras)
        #expect(ActivityLogCategory.classify(rawCategory: "phoneServer") == .cameras)
        #expect(ActivityLogCategory.classify(rawCategory: "phone:Stage Left") == .cameras)
        #expect(ActivityLogCategory.classify(rawCategory: "insta360:Balcony") == .cameras)
        #expect(ActivityLogCategory.classify(rawCategory: "insta360-luna:Center") == .cameras)
        #expect(ActivityLogCategory.classify(rawCategory: "insta360-ble") == .cameras)
        #expect(ActivityLogCategory.classify(rawCategory: "insta360-luna") == .cameras)
        #expect(ActivityLogCategory.classify(rawCategory: "zoom-bta1") == .cameras)
        #expect(ActivityLogCategory.classify(rawCategory: "preset") == .cameras)
        #expect(ActivityLogCategory.classify(rawCategory: "fps") == .cameras)
        #expect(ActivityLogCategory.classify(rawCategory: "cam:Pocket 3") == .cameras)
        #expect(ActivityLogCategory.classify(rawCategory: "stealth") == .stealth)
        #expect(ActivityLogCategory.classify(rawCategory: "offload") == .offload)
        #expect(ActivityLogCategory.classify(rawCategory: "timecode") == .timecode)
        #expect(ActivityLogCategory.classify(rawCategory: "ltc") == .timecode)
        #expect(ActivityLogCategory.classify(rawCategory: "director") == .director)
        #expect(ActivityLogCategory.classify(rawCategory: "switcher") == .director)
        #expect(ActivityLogCategory.classify(rawCategory: "system") == .system)
        #expect(ActivityLogCategory.classify(rawCategory: "unknown-tag") == .system)
    }

    @Test("SessionLogStore redacts quoted/JSON secrets, category text, and legacy exports, and preserves explicit severity + bracketed categories on hydration")
    @MainActor
    func secretRedactionAndDiskHydration() throws {
        let (dir, logURL) = makeTempLogURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Pre-seed a legacy unredacted line on disk to confirm sanitizedExportText() never leaks it.
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let legacyRaw = "2026-01-01T00:00:00.000Z [dji] legacy Authorization: Basic dXNlcjpwYXNz password=stage secret 123 host=192.168.8.1 {\"latitude\":\"+37.7749\"} lat=+37.7749\n"
        try Data(legacyRaw.utf8).write(to: logURL)

        let store = SessionLogStore(fileURL: logURL, maxEntries: 50)
        let entry1 = store.append(
            "cam:Wide [Left] lat=+37.7749",
            "wifi password=\"stage secret 123\" {\"password\":\"jsonSecret\",\"longitude\":-122.4194} passcode=482910 auth_token=tok_secret99 Authorization: Basic bXlTZWNyZXQ="
        )
        let entry2 = store.append("group", "stopAll failed=1", severity: .critical)
        let entry3 = store.append("ltc", "explicit info despite warning text", severity: .info)
        store.flush()

        #expect(!entry1.rawCategory.contains("37.7749"))
        #expect(entry1.rawCategory.contains("Wide [Left]"))
        #expect(!entry1.message.contains("stage secret 123"))
        #expect(!entry1.message.contains("secret 123"))
        #expect(!entry1.message.contains("jsonSecret"))
        #expect(!entry1.message.contains("482910"))
        #expect(!entry1.message.contains("tok_secret99"))
        #expect(!entry1.message.contains("bXlTZWNyZXQ="))
        #expect(!entry1.message.contains("-122.4194"))
        #expect(entry1.message.contains("[REDACTED]"))
        #expect(entry2.severity == .critical)
        #expect(entry3.severity == .info)

        let diskText = try String(contentsOf: logURL, encoding: .utf8)
        let appendedDiskLines = diskText.split(separator: "\n").dropFirst().joined(separator: "\n")
        #expect(!appendedDiskLines.contains("stage secret 123"))
        #expect(!appendedDiskLines.contains("jsonSecret"))
        #expect(!appendedDiskLines.contains("482910"))
        #expect(!appendedDiskLines.contains("tok_secret99"))
        #expect(!appendedDiskLines.contains("bXlTZWNyZXQ="))
        #expect(!appendedDiskLines.contains("-122.4194"))
        #expect(!appendedDiskLines.contains("[REDACTED]]"))
        #expect(appendedDiskLines.contains("[CRITICAL]"))
        #expect(appendedDiskLines.contains("[INFO]"))

        // Export MUST sanitize even legacy pre-upgrade lines (including Basic auth, multi-word unquoted password, and +lat).
        let exportText = store.sanitizedExportText()
        #expect(!exportText.contains("dXNlcjpwYXNz"))
        #expect(!exportText.contains("stage secret 123"))
        #expect(!exportText.contains("secret 123"))
        #expect(!exportText.contains("37.7749"))
        #expect(!exportText.contains("jsonSecret"))
        #expect(exportText.contains("host=192.168.8.1"))

        // Disk hydration preserves bracketed camera names AND explicit `.info` severity!
        let hydratedStore = SessionLogStore(fileURL: logURL, maxEntries: 50, hydrateFromDisk: true)
        hydratedStore.flush()
        #expect(hydratedStore.entries.count == 4)
        #expect(hydratedStore.entries[0].message.contains("[REDACTED]"))
        #expect(hydratedStore.entries[1].category == .cameras)
        #expect(hydratedStore.entries[1].rawCategory.contains("Wide [Left]"))
        #expect(hydratedStore.entries[2].severity == .critical)
        #expect(hydratedStore.entries[3].category == .timecode)
        #expect(hydratedStore.entries[3].severity == .info)
        #expect(hydratedStore.entries[3].message == "explicit info despite warning text")
    }

    @Test("SessionLogStore ring buffer evicts oldest entries cleanly and background alert bursts never drop observer alerts")
    @MainActor
    func ringBufferEvictionAndBackgroundAlertDelivery() async {
        let (dir, logURL) = makeTempLogURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SessionLogStore(fileURL: logURL, maxEntries: 25)
        for index in 1...60 {
            store.append("dji", "event-\(index)", severity: .info)
        }
        store.flush()

        #expect(store.entryCount == 25)
        #expect(store.entries.count == 25)
        #expect(store.entries.first?.message == "event-36")
        #expect(store.entries.last?.message == "event-60")

        // Background burst exceeding small `maxEntries: 2` must NEVER drop a warning before observer sees it.
        let (dir2, logURL2) = makeTempLogURL()
        defer { try? FileManager.default.removeItem(at: dir2) }
        let smallStore = SessionLogStore(fileURL: logURL2, maxEntries: 2)
        let controller = ActivityNotificationController(logStore: smallStore, lifespan: .fiveSeconds)

        await Task.detached {
            smallStore.append("dji", "background warning", severity: .warning)
            smallStore.append("dji", "info-1", severity: .info)
            smallStore.append("dji", "info-2", severity: .info)
            smallStore.append("dji", "info-3", severity: .info)
        }.value

        for _ in 0..<50 where controller.unreadAlertCount == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.unreadAlertCount == 1)
        #expect(smallStore.entries.count == 2)
    }

    @Test("ActivityLogEntry filters accurately by severity, category, and keyword search")
    func filteringBySeverityCategoryAndSearch() {
        let entries = [
            ActivityLogEntry(category: .recording, rawCategory: "group", severity: .info, message: "Started 3 cameras"),
            ActivityLogEntry(category: .recording, rawCategory: "group", severity: .critical, message: "Pocket 3 failed to stop"),
            ActivityLogEntry(category: .cameras, rawCategory: "dji", severity: .warning, message: "Action 6 low battery 14%"),
            ActivityLogEntry(category: .stealth, rawCategory: "stealth", severity: .info, message: "Applied stealth to 2 cameras"),
            ActivityLogEntry(category: .offload, rawCategory: "offload", severity: .warning, message: "Proxy missing for clip DJI_0012.MP4"),
            ActivityLogEntry(category: .timecode, rawCategory: "ltc", severity: .info, message: "Chirp burst played at 24fps"),
        ]

        let warningsAndErrors = ActivityLogEntry.filter(entries, severity: .warningsAndErrors)
        #expect(warningsAndErrors.count == 3)
        let allHighPriority = warningsAndErrors.allSatisfy { $0.severity.isHighPriority }
        #expect(allHighPriority)

        let infoOnly = ActivityLogEntry.filter(entries, severity: .info)
        #expect(infoOnly.count == 3)

        let recordingWarnings = ActivityLogEntry.filter(
            entries,
            severity: .warningsAndErrors,
            category: .recording
        )
        #expect(recordingWarnings.count == 1)
        #expect(recordingWarnings.first?.message == "Pocket 3 failed to stop")

        let searchByMessage = ActivityLogEntry.filter(entries, searchText: "dji_0012")
        #expect(searchByMessage.count == 1)
        #expect(searchByMessage.first?.category == .offload)

        let searchByRawCategory = ActivityLogEntry.filter(entries, searchText: "ltc")
        #expect(searchByRawCategory.count == 1)
        #expect(searchByRawCategory.first?.category == .timecode)

        let searchCombinedMiss = ActivityLogEntry.filter(
            entries,
            severity: .warningsAndErrors,
            category: .stealth,
            searchText: "stealth"
        )
        #expect(searchCombinedMiss.isEmpty)
    }

    @Test("NotificationLifespan persists backward-compatibly in ControllerPreferences, ShowKit, and UserDefaults")
    @MainActor
    func lifespanPersistenceRoundTrip() throws {
        let legacyJSON = """
        {
          "lowBatteryWarningPercent": 25,
          "lowBatteryCriticalPercent": 15,
          "lowBatteryHapticEnabled": true,
          "keepScreenAwake": true,
          "woodstockAsymmetricLayout": true,
          "showTitle": "Spring Recital",
          "locationTaggingEnabled": false,
          "allowMixedFrameRates": false
        }
        """
        let decodedLegacy = try JSONDecoder().decode(ControllerPreferences.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.notificationLifespan == .off)

        for option in NotificationLifespan.allCases {
            var prefs = ControllerPreferences()
            prefs.notificationLifespan = option
            let data = try JSONEncoder().encode(prefs)
            let roundTripped = try JSONDecoder().decode(ControllerPreferences.self, from: data)
            #expect(roundTripped.notificationLifespan == option)
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-lifespan-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let kitURL = tempDir.appendingPathComponent("show-kit.json")
        let logURL = tempDir.appendingPathComponent("session.log")

        let store = StageControllerStore(
            transport: ActivityLogTestTransport(),
            persistence: JSONFileShowKitStore(fileURL: kitURL),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            activityLog: SessionLogStore(fileURL: logURL)
        )
        #expect(store.kit.preferences.notificationLifespan == .off)
        #expect(store.notifications.lifespan == .off)

        #expect(store.updatePreferences { $0.notificationLifespan = .tenSeconds })
        #expect(store.notifications.lifespan == .tenSeconds)

        let reloaded = StageControllerStore(
            transport: ActivityLogTestTransport(),
            persistence: JSONFileShowKitStore(fileURL: kitURL),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            activityLog: SessionLogStore(fileURL: logURL)
        )
        #expect(reloaded.kit.preferences.notificationLifespan == .tenSeconds)
        #expect(reloaded.notifications.lifespan == .tenSeconds)

        let suiteName = "com.littledoginds.stagecam.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        #expect(NotificationLifespanStore.load(defaults: defaults) == .off)
        NotificationLifespanStore.save(.off, defaults: defaults)
        #expect(NotificationLifespanStore.load(defaults: defaults) == .off)
    }

    @Test("Info toasts obey Off, 3s, 5s, 10s, and Stay while remaining in Activity Log")
    @MainActor
    func infoToastAutoDismissPolicies() async {
        let (dir, logURL) = makeTempLogURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let logStore = SessionLogStore(fileURL: logURL)
        let gate = SleepGate()
        let controller = ActivityNotificationController(
            logStore: logStore,
            lifespan: .off,
            sleep: { duration in try await gate.sleep(for: duration) }
        )

        // 1. Off (Log Only): never displays toast on main screen, still logs to Activity Log.
        controller.post(category: "group", message: "Started 3 cameras", severity: .info)
        #expect(controller.activeInfoToast == nil)
        #expect(logStore.entries.count == 1)
        #expect(logStore.entries.last?.message == "Started 3 cameras")

        // 2. Timed lifespans: 3s, 5s, 10s schedule exact durations and auto-dismiss cleanly.
        let timedCases: [(NotificationLifespan, Duration)] = [
            (.threeSeconds, .seconds(3)),
            (.fiveSeconds, .seconds(5)),
            (.tenSeconds, .seconds(10)),
        ]
        var expectedRegistrations = 0
        for (option, expectedDuration) in timedCases {
            controller.updateLifespan(option)
            expectedRegistrations += 1
            let posted = controller.post(
                category: "preset",
                message: "Applied preset for \(option.title)",
                severity: .info
            )
            #expect(controller.activeInfoToast?.id == posted.id)

            for _ in 0..<50 where await gate.registrationCount() < expectedRegistrations {
                await Task.yield()
            }
            let recorded = await gate.durations()
            #expect(recorded.last == expectedDuration)

            await gate.release(id: expectedRegistrations - 1)
            for _ in 0..<50 where controller.activeInfoToast != nil {
                await Task.yield()
            }
            #expect(controller.activeInfoToast == nil)
            let stillInLog = logStore.entries.contains { $0.id == posted.entryID }
            #expect(stillInLog)
        }

        // 3. Stay: shows toast with zero sleep timers scheduled until explicitly dismissed.
        let countBeforeStay = await gate.durations().count
        controller.updateLifespan(.stay)
        let sticky = controller.post(category: "stealth", message: "Auditorium Stealth active", severity: .info)
        await Task.yield()
        #expect(controller.activeInfoToast?.id == sticky.id)
        #expect(await gate.durations().count == countBeforeStay)
        controller.dismissInfoToast()
        #expect(controller.activeInfoToast == nil)
        let stickyInLog = logStore.entries.contains { $0.id == sticky.entryID }
        #expect(stickyInLog)

        // 4. Changing lifespan to .off while a toast is visible immediately dismisses it.
        controller.updateLifespan(.stay)
        controller.post(category: "woodstock", message: "Swapped Wide <-> Close-up", severity: .info)
        #expect(controller.activeInfoToast != nil)
        controller.updateLifespan(.off)
        #expect(controller.activeInfoToast == nil)
    }

    @Test("Rapid consecutive info toasts cancel earlier timers without dismissing the newest toast")
    @MainActor
    func rapidInfoToastsDoNotDismissNewest() async {
        let (dir, logURL) = makeTempLogURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let logStore = SessionLogStore(fileURL: logURL)
        let gate = SleepGate()
        let controller = ActivityNotificationController(
            logStore: logStore,
            lifespan: .fiveSeconds,
            sleep: { duration in try await gate.sleep(for: duration) }
        )

        let first = controller.post(category: "marker", message: "Marked Highlight 1", severity: .info)
        for _ in 0..<50 where await gate.registrationCount() < 1 {
            await Task.yield()
        }
        let second = controller.post(category: "marker", message: "Marked Highlight 2", severity: .info)
        #expect(controller.activeInfoToast?.id == second.id)
        #expect(controller.activeInfoToast?.id != first.id)

        // Wait explicitly for the second timer registration (ID 1) rather than pendingCount().
        for _ in 0..<50 where await gate.registrationCount() < 2 {
            await Task.yield()
        }
        #expect(controller.activeInfoToast?.id == second.id)

        await gate.release(id: 1)
        for _ in 0..<50 where controller.activeInfoToast != nil {
            await Task.yield()
        }
        #expect(controller.activeInfoToast == nil)
        #expect(logStore.entries.count == 2)
    }

    @Test("Only critical alerts pin at the top of the screen while warnings stay on the Activity Log page and drive the unread badge")
    @MainActor
    func warningsAndCriticalAlwaysPinnedAndUnreadBadgeClearsOnOpen() async {
        let (dir, logURL) = makeTempLogURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let logStore = SessionLogStore(fileURL: logURL)
        let gate = SleepGate()
        let controller = ActivityNotificationController(
            logStore: logStore,
            lifespan: .stay,
            sleep: { duration in try await gate.sleep(for: duration) }
        )

        // An active `.stay` info toast stays untouched by routine `.warning` entries, which stay
        // on the Activity Log page and increment the unread badge without pinning a top banner.
        controller.post(category: "group", message: "Started 3 cameras", severity: .info)
        #expect(controller.activeInfoToast != nil)

        _ = controller.post(
            category: "dji",
            message: "Pocket 3 battery at 12%",
            severity: .warning,
            dedupeKey: "battery-pocket3"
        )
        #expect(controller.pinnedAlerts.isEmpty)
        #expect(controller.visiblePinnedAlerts.isEmpty)
        #expect(controller.unreadAlertCount == 1)

        // A `.critical` alert clears any active `.stay` info toast and pins at the top of the page.
        let critical = controller.post(
            category: "group",
            message: "Wide camera failed to stop recording",
            severity: .critical
        )
        #expect(controller.activeInfoToast == nil)
        #expect(controller.pinnedAlerts.count == 1)
        #expect(controller.unreadAlertCount == 2)
        #expect(await gate.durations().isEmpty)

        // Switching to `.off` keeps critical alerts pinned and still allows new criticals to pin.
        controller.updateLifespan(.off)
        let existingWarning = logStore.append("marker", "Cue 1 persisted=false", severity: .warning)
        #expect(controller.unreadAlertCount == 3)
        #expect(controller.pinnedAlerts.count == 1)
        controller.routeExistingEntry(existingWarning, detail: "Disk full", dedupeKey: "marker-fail")
        #expect(controller.unreadAlertCount == 3)
        #expect(controller.pinnedAlerts.count == 1)

        // Subsystem-logged critical failure automatically pins in pinnedAlerts, and routeExistingEntry never double-counts.
        let existingCritical = logStore.append("cam:Wide", "stopRecording -> outcomeUnknown")
        #expect(controller.unreadAlertCount == 4)
        #expect(controller.pinnedAlerts.count == 2)
        let criticalStopPinned = controller.pinnedAlerts.contains { $0.message.contains("outcomeUnknown") }
        #expect(criticalStopPinned)
        controller.routeExistingEntry(existingCritical, detail: "No ACK", dedupeKey: "stop-unknown")
        #expect(controller.unreadAlertCount == 4)
        #expect(controller.pinnedAlerts.count == 2)

        // Posting 10 additional distinct warnings NEVER pins banners or evicts earlier critical alerts.
        for idx in 1...10 {
            controller.post(category: "offload", message: "Warning #\(idx)", severity: .warning)
        }
        #expect(controller.pinnedAlerts.count == 2)

        // Posting extra distinct critical alerts retains all unresolved criticals beyond the visible banner cap.
        let extraCritical = controller.post(category: "dji", message: "Pocket 3 storage full", severity: .critical)
        let originalCriticalStillRetained = controller.pinnedAlerts.contains { $0.id == critical.id }
        #expect(originalCriticalStillRetained)
        #expect(controller.pinnedAlerts.count == 3)
        #expect(controller.visiblePinnedAlerts.count == ActivityNotificationController.maxVisiblePinnedBanners)
        #expect(controller.hiddenPinnedAlertCount == controller.pinnedAlerts.count - ActivityNotificationController.maxVisiblePinnedBanners)
        let allVisibleCritical = controller.visiblePinnedAlerts.allSatisfy { $0.severity == .critical }
        #expect(allVisibleCritical)

        // Updating lifespan must NEVER dismiss pinned critical alerts.
        let countBeforeLifespanChange = controller.pinnedAlerts.count
        controller.updateLifespan(.threeSeconds)
        #expect(controller.pinnedAlerts.count == countBeforeLifespanChange)

        // Opening Activity Log clears unread badge while keeping pinned critical banners until acknowledged.
        controller.setActivityLogPresented(true)
        #expect(controller.unreadAlertCount == 0)
        #expect(controller.pinnedAlerts.count == countBeforeLifespanChange)

        // Warnings arriving while Activity Log is already open do not re-increment unread badge.
        logStore.append("offload", "Proxy missing for clip", severity: .warning)
        #expect(controller.unreadAlertCount == 0)

        controller.setActivityLogPresented(false)
        controller.dismissPinnedAlert(id: extraCritical.id)
        let extraCriticalRemoved = !controller.pinnedAlerts.contains { $0.id == extraCritical.id }
        #expect(extraCriticalRemoved)
        controller.dismissAllPinnedAlerts()
        #expect(controller.pinnedAlerts.isEmpty)
    }

    @Test("Reentrant observer appends never skip queued alerts or reorder delivery")
    @MainActor
    func reentrantObserverPreservesAllQueuedEntriesInOrder() async {
        let (dir, logURL) = makeTempLogURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SessionLogStore(fileURL: logURL, maxEntries: 50)
        var observed: [String] = []
        var triggeredReentrant = false
        let token = store.addObserver { entry in
            observed.append(entry.message)
            if !triggeredReentrant && entry.message == "first" {
                triggeredReentrant = true
                store.append("dji", "third-reentrant", severity: .warning)
            }
        }
        defer { store.removeObserver(token) }

        // Enqueue both background entries while @MainActor has not yielded so the first
        // DispatchQueue.main.async drain cannot interleave between "first" and "second-critical".
        runSynchronouslyOnBackgroundThread {
            store.append("dji", "first", severity: .info)
            store.append("dji", "second-critical", severity: .critical)
        }

        for _ in 0..<200 where observed.count < 3 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(observed == ["first", "second-critical", "third-reentrant"])
    }

    @Test("Nested main-actor reentrant observer appends drain strictly in FIFO order")
    @MainActor
    func nestedMainActorReentrantObserverPreservesFIFOOrder() {
        let (dir, logURL) = makeTempLogURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = SessionLogStore(fileURL: logURL, maxEntries: 50)
        var observed: [String] = []
        let token = store.addObserver { entry in
            observed.append(entry.message)
            if entry.message == "first" {
                store.append("dji", "second-a", severity: .info)
                store.append("dji", "second-b", severity: .critical)
            } else if entry.message == "second-a" {
                store.append("dji", "third-nested", severity: .warning)
            }
        }
        defer { store.removeObserver(token) }

        store.append("dji", "first", severity: .info)
        #expect(observed == ["first", "second-a", "second-b", "third-nested"])
    }
}
