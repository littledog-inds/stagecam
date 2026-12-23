import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

@MainActor
private final class AlertTestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false

    init(host: String) { self.host = host }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? { isClosed ? nil : 1 }

    func send(_ frame: Duml.Frame, admission: DJICommandAdmission) -> UInt16? {
        guard admission.admits(commandOwner) else { return nil }
        return send(frame)
    }

    func metricsSnapshot() -> DJIDatalinkMetrics { DJIDatalinkMetrics() }
    func keepalive() {}
    func close() { isClosed = true }
}

@MainActor
private final class AlertTestTransport: DJIStationTransport {
    var reachableHosts: Set<String> = []
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { reachableHosts.contains(host) }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        guard reachableHosts.contains(host) else {
            throw DJIStationError.cameraNotFoundOnNetwork
        }
        onFrameByHost[host] = onFrame
        return AlertTestHandle(host: host)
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

private final class AlertInMemoryKitStore: ShowKitPersistence, @unchecked Sendable {
    var stored: ShowKit
    init(_ kit: ShowKit) { self.stored = kit }
    func load() throws -> ShowKit { stored }
    func save(_ kit: ShowKit) throws { stored = kit }
}

private func makeAlertBatteryFrame(percent: UInt8, chargingByte: UInt8 = 0) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 34)
    let mv: UInt16 = 3850
    payload[1] = UInt8(mv & 0xFF)
    payload[2] = UInt8(mv >> 8)
    payload[20] = percent
    payload[32] = chargingByte
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 1,
        flags: 0x40,
        cmdSet: 0x0D,
        cmdId: 0x02,
        payload: payload
    )
}

private func makeAlertStorageFrame(
    totalMB: UInt32 = 64_000,
    freeMB: UInt32,
    remainingSec: UInt32
) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = 0x01
    func putU32(_ offset: Int, _ value: UInt32) {
        payload[offset] = UInt8(value & 0xFF)
        payload[offset + 1] = UInt8((value >> 8) & 0xFF)
        payload[offset + 2] = UInt8((value >> 16) & 0xFF)
        payload[offset + 3] = UInt8((value >> 24) & 0xFF)
    }
    putU32(5, totalMB)
    putU32(9, freeMB)
    putU32(17, remainingSec)
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 2,
        flags: 0x00,
        cmdSet: 0x02,
        cmdId: 0x80,
        payload: payload
    )
}

@Suite("Named camera battery & storage alert formatting")
struct CameraAlertSummaryFormatterTests {
    private let defaultPrefs = ControllerPreferences(
        lowBatteryWarningPercent: 25,
        lowBatteryCriticalPercent: 15
    )

    @Test("Single-camera battery chip formats camera nickname, percent, severity, and VoiceOver")
    func singleCameraBatteryChip() {
        let camID = UUID()
        let snapshots = [
            CameraAlertSnapshot(
                cameraID: camID,
                nickname: "Pocket 3",
                role: "Wide",
                isConnected: true,
                telemetry: CameraTelemetry(
                    recording: .stopped,
                    batteryPercent: 18,
                    isCharging: false,
                    batteryEstimatedMinutesRemaining: 22
                ),
                preferences: defaultPrefs
            ),
            // Charging suppresses low-battery alert even at 10%.
            CameraAlertSnapshot(
                cameraID: UUID(),
                nickname: "Action 6",
                isConnected: true,
                telemetry: CameraTelemetry(recording: .stopped, batteryPercent: 10, isCharging: true),
                preferences: defaultPrefs
            ),
            // Disconnected camera is ignored even with stale low battery.
            CameraAlertSnapshot(
                cameraID: UUID(),
                nickname: "Nano",
                isConnected: false,
                telemetry: CameraTelemetry(recording: .stopped, batteryPercent: 6, isCharging: false),
                preferences: defaultPrefs
            ),
        ]

        let items = CameraAlertSummaryFormatter.batteryAlertItems(from: snapshots)
        #expect(items.count == 1)
        #expect(items[0].cameraID == camID)
        #expect(items[0].level == .warning)

        let chip = CameraAlertSummaryFormatter.formatBatteryChip(items)
        #expect(chip?.chipLabel == "Pocket 3 18%")
        #expect(chip?.severity == .warning)
        #expect(chip?.itemCount == 1)
        #expect(chip?.detailSummary == "Pocket 3 18% (~22m)")
        #expect(chip?.accessibilityLabel == "Low Battery on Pocket 3: 18% (~22m)")
    }

    @Test("Multi-camera battery chip sorts worst-severity-first, preserves camera order, and truncates with +N")
    func multiCameraBatteryChipSortingAndTruncation() {
        let warnFirstID = UUID()
        let critFirstID = UUID()
        let critSecondID = UUID()
        let warnSecondID = UUID()

        let snapshots = [
            CameraAlertSnapshot(
                cameraID: warnFirstID,
                nickname: "Action 6",
                isConnected: true,
                telemetry: CameraTelemetry(batteryPercent: 20, isCharging: false),
                preferences: defaultPrefs
            ),
            CameraAlertSnapshot(
                cameraID: critFirstID,
                nickname: "Pocket 3",
                isConnected: true,
                telemetry: CameraTelemetry(batteryPercent: 12, isCharging: false),
                preferences: defaultPrefs
            ),
            CameraAlertSnapshot(
                cameraID: critSecondID,
                nickname: "Nano",
                isConnected: true,
                telemetry: CameraTelemetry(batteryPercent: 14, isCharging: false),
                preferences: defaultPrefs
            ),
            CameraAlertSnapshot(
                cameraID: warnSecondID,
                nickname: "Stage Left",
                isConnected: true,
                telemetry: CameraTelemetry(batteryPercent: 22, isCharging: false),
                preferences: defaultPrefs
            ),
        ]

        let items = CameraAlertSummaryFormatter.batteryAlertItems(from: snapshots)
        #expect(items.map(\.cameraID) == [critFirstID, critSecondID, warnFirstID, warnSecondID])

        // 2 cameras: no +N suffix.
        let twoChip = CameraAlertSummaryFormatter.formatBatteryChip(Array(items.prefix(2)))
        #expect(twoChip?.chipLabel == "2 low batt: Pocket 3, Nano")
        #expect(twoChip?.severity == .critical)

        // 4 cameras: truncates after 2 visible names with +2 while VoiceOver names all 4.
        let fourChip = CameraAlertSummaryFormatter.formatBatteryChip(items)
        #expect(fourChip?.chipLabel == "4 low batt: Pocket 3, Nano +2")
        #expect(fourChip?.severity == .critical)
        #expect(fourChip?.itemCount == 4)
        let voiceOver = fourChip?.accessibilityLabel ?? ""
        #expect(voiceOver.contains("Pocket 3 12% (critical)"))
        #expect(voiceOver.contains("Nano 14% (critical)"))
        #expect(voiceOver.contains("Action 6 20% (warning)"))
        #expect(voiceOver.contains("Stage Left 22% (warning)"))
    }

    @Test("Single and multi-camera storage chips format remaining time, FULL, severity ordering, and truncation")
    func storageChipFormatting() {
        let lowID = UUID()
        let critID = UUID()
        let fullID = UUID()

        // Single warning with remaining minutes.
        let singleLowSnap = [
            CameraAlertSnapshot(
                cameraID: lowID,
                nickname: "Action 6",
                isConnected: true,
                telemetry: CameraTelemetry(storageFreeMB: 3_072, recordRemainingSeconds: 540),
                preferences: defaultPrefs
            ),
        ]
        let singleLowItems = CameraAlertSummaryFormatter.storageAlertItems(from: singleLowSnap)
        let singleLowChip = CameraAlertSummaryFormatter.formatStorageChip(singleLowItems)
        #expect(singleLowChip?.chipLabel == "Action 6 9m")
        #expect(singleLowChip?.severity == .warning)
        #expect(singleLowChip?.hasFullStorage == false)

        // Single FULL card.
        let singleFullSnap = [
            CameraAlertSnapshot(
                cameraID: fullID,
                nickname: "Action 6",
                isConnected: true,
                telemetry: CameraTelemetry(storageFreeMB: 0, recordRemainingSeconds: 0),
                preferences: defaultPrefs
            ),
        ]
        let singleFullItems = CameraAlertSummaryFormatter.storageAlertItems(from: singleFullSnap)
        let singleFullChip = CameraAlertSummaryFormatter.formatStorageChip(singleFullItems)
        #expect(singleFullChip?.chipLabel == "Action 6 FULL")
        #expect(singleFullChip?.severity == .critical)
        #expect(singleFullChip?.hasFullStorage == true)
        #expect(singleFullChip?.accessibilityLabel == "SD Card Full on Action 6: SD Card Full")

        // Mixed 3 cameras: full > critical > warning, truncating 3rd with +1.
        let mixedSnaps = [
            CameraAlertSnapshot(
                cameraID: lowID,
                nickname: "Wide",
                isConnected: true,
                telemetry: CameraTelemetry(storageFreeMB: 4_096, recordRemainingSeconds: 720),
                preferences: defaultPrefs
            ),
            CameraAlertSnapshot(
                cameraID: critID,
                nickname: "Pocket 3",
                isConnected: true,
                telemetry: CameraTelemetry(storageFreeMB: 600, recordRemainingSeconds: 240),
                preferences: defaultPrefs
            ),
            CameraAlertSnapshot(
                cameraID: fullID,
                nickname: "Action 6",
                isConnected: true,
                telemetry: CameraTelemetry(storageFreeMB: 100, recordRemainingSeconds: 0),
                preferences: defaultPrefs
            ),
        ]
        let mixedItems = CameraAlertSummaryFormatter.storageAlertItems(from: mixedSnaps)
        #expect(mixedItems.map(\.cameraID) == [fullID, critID, lowID])

        let mixedChip = CameraAlertSummaryFormatter.formatStorageChip(mixedItems)
        #expect(mixedChip?.chipLabel == "3 card alerts: Action 6, Pocket 3 +1")
        #expect(mixedChip?.severity == .critical)
        #expect(mixedChip?.hasFullStorage == true)
        let mixedVO = mixedChip?.accessibilityLabel ?? ""
        #expect(mixedVO.contains("Action 6"))
        #expect(mixedVO.contains("Pocket 3"))
        #expect(mixedVO.contains("Wide"))

        // All full (2 cameras) uses "cards full" prefix.
        let allFullItems = [
            CameraStorageAlertItem(cameraID: fullID, nickname: "Action 6", level: .full, storageFreeMB: 0, recordRemainingSeconds: 0),
            CameraStorageAlertItem(cameraID: UUID(), nickname: "Nano", level: .full, storageFreeMB: 0, recordRemainingSeconds: 0),
        ]
        let allFullChip = CameraAlertSummaryFormatter.formatStorageChip(allFullItems)
        #expect(allFullChip?.chipLabel == "2 cards full: Action 6, Nano")
        #expect(allFullChip?.hasFullStorage == true)

        // All low (2 cameras, none full) uses "low card" prefix.
        let allLowItems = [
            CameraStorageAlertItem(cameraID: lowID, nickname: "Action 6", level: .warning, storageFreeMB: 3_000, recordRemainingSeconds: 600),
            CameraStorageAlertItem(cameraID: critID, nickname: "Pocket 3", level: .critical, storageFreeMB: 700, recordRemainingSeconds: 180),
        ]
        let allLowChip = CameraAlertSummaryFormatter.formatStorageChip(allLowItems)
        #expect(allLowChip?.chipLabel == "2 low card: Pocket 3, Action 6")
        #expect(allLowChip?.severity == .critical)
        #expect(allLowChip?.hasFullStorage == false)
    }

    @Test("Critical battery and storage banners name affected cameras and omit warning-only cameras")
    func criticalBannerMessages() {
        let warnOnlyBattery = [
            CameraBatteryAlertItem(cameraID: UUID(), nickname: "Pocket 3", level: .warning, batteryPercent: 20),
        ]
        #expect(CameraAlertSummaryFormatter.criticalBatteryBannerMessage(from: warnOnlyBattery) == nil)

        let mixedBattery = [
            CameraBatteryAlertItem(cameraID: UUID(), nickname: "Pocket 3", level: .critical, batteryPercent: 8),
            CameraBatteryAlertItem(cameraID: UUID(), nickname: "Nano", level: .critical, batteryPercent: 12),
            CameraBatteryAlertItem(cameraID: UUID(), nickname: "Action 6", level: .warning, batteryPercent: 21),
        ]
        #expect(
            CameraAlertSummaryFormatter.criticalBatteryBannerMessage(from: mixedBattery)
                == "Critical camera battery: Pocket 3 (8%), Nano (12%)."
        )

        // Storage banner: warning-only -> nil.
        let warnOnlyStorage = [
            CameraStorageAlertItem(cameraID: UUID(), nickname: "Wide", level: .warning, storageFreeMB: 3_000, recordRemainingSeconds: 600, formattedStorageCompact: "2.9 GB · 10m"),
        ]
        #expect(CameraAlertSummaryFormatter.criticalStorageBannerMessage(from: warnOnlyStorage) == nil)

        // Storage banner: combined full + critical names BOTH cameras.
        let combinedStorage = [
            CameraStorageAlertItem(cameraID: UUID(), nickname: "Action 6", level: .full, storageFreeMB: 0, recordRemainingSeconds: 0, formattedStorageCompact: "0 MB · 0s"),
            CameraStorageAlertItem(cameraID: UUID(), nickname: "Pocket 3", level: .critical, storageFreeMB: 512, recordRemainingSeconds: 240, formattedStorageCompact: "512 MB · 4m"),
        ]
        let banner = CameraAlertSummaryFormatter.criticalStorageBannerMessage(from: combinedStorage)
        #expect(
            banner == "Action 6: storage full — swap SD card or free space before recording. Critical camera storage: Pocket 3 (512 MB · 4m)."
        )

        // Internal storage (iPhone Camera Node) uses device-storage wording rather than SD card wording.
        let phoneFullItem = CameraStorageAlertItem(
            cameraID: UUID(),
            nickname: "iPhone Wide",
            level: .full,
            storageFreeMB: 120,
            recordRemainingSeconds: 0,
            formattedStorageCompact: "120 MB",
            storageMedium: .internalStorage
        )
        #expect(phoneFullItem.severityTitle == "Storage Full")
        #expect(phoneFullItem.detailReadingLabel == "Storage Full (120 MB)")
        #expect(
            CameraAlertSummaryFormatter.criticalStorageBannerMessage(from: [phoneFullItem])
                == "iPhone Wide: storage full — free device storage before recording."
        )
        #expect(
            CameraAlertSummaryFormatter.formatStorageLogMessage(for: phoneFullItem)
                == "Storage full on iPhone Wide — free device storage before recording."
        )
        let phoneCardSummary = CameraAlertSummaryFormatter.cardAlertSummary(
            cameraID: UUID(),
            nickname: "iPhone Wide",
            isConnected: true,
            telemetry: CameraTelemetry(storageFreeMB: 120, recordRemainingSeconds: 0),
            preferences: defaultPrefs,
            storageMedium: .internalStorage
        )
        #expect(phoneCardSummary.entries.first?.title == "Storage Full")
        #expect(phoneCardSummary.accessibilityLabel.contains("Storage Full"))
        #expect(!phoneCardSummary.accessibilityLabel.contains("SD Card"))
    }

    @Test("Per-camera card alert summary drives the clickable ! badge with critical-first ordering and VoiceOver")
    func perCameraCardAlertSummary() {
        let id = UUID()

        // Disconnected or normal -> no alerts.
        let offline = CameraAlertSummaryFormatter.cardAlertSummary(
            cameraID: id,
            nickname: "Pocket 3",
            isConnected: false,
            telemetry: CameraTelemetry(batteryPercent: 5, storageFreeMB: 0),
            preferences: defaultPrefs
        )
        #expect(!offline.hasAlerts)

        // Warning-only uses amber warning triangle symbol.
        let warningOnly = CameraAlertSummaryFormatter.cardAlertSummary(
            cameraID: id,
            nickname: "Pocket 3",
            isConnected: true,
            telemetry: CameraTelemetry(batteryPercent: 20, isCharging: false),
            preferences: defaultPrefs
        )
        #expect(warningOnly.hasAlerts)
        #expect(warningOnly.worstSeverity == .warning)
        #expect(warningOnly.badgeSymbolName == "exclamationmark.triangle.fill")
        #expect(warningOnly.entries.count == 1)
        #expect(warningOnly.entries[0].title == "Low Battery")
        #expect(warningOnly.entries[0].reading == "20%")

        // Dual alert: warning battery + full storage -> critical storage sorts first, circle badge.
        let dual = CameraAlertSummaryFormatter.cardAlertSummary(
            cameraID: id,
            nickname: "Pocket 3",
            role: "Center",
            isConnected: true,
            telemetry: CameraTelemetry(
                batteryPercent: 18,
                isCharging: false,
                storageFreeMB: 0,
                recordRemainingSeconds: 0
            ),
            preferences: defaultPrefs
        )
        #expect(dual.entries.count == 2)
        #expect(dual.worstSeverity == .critical)
        #expect(dual.badgeSymbolName == "exclamationmark.circle.fill")
        #expect(dual.entries[0].kind == .storage)
        #expect(dual.entries[1].kind == .battery)
        #expect(dual.accessibilityLabel.contains("Pocket 3"))
        #expect(dual.accessibilityLabel.contains("SD Card Full"))
        #expect(dual.accessibilityLabel.contains("18%"))
    }

    @Test("Card border state strictly enforces recording > storageCritical > batteryAlert > unknown > charging > neutral")
    func cardBorderStatePriorityHierarchy() {
        let connected = CameraLinkStatus.connected(host: "192.168.8.101")

        // 1. Offline always beats stale charging or low telemetry.
        #expect(
            CameraCardBorderState.resolve(
                linkStatus: .disconnected,
                telemetry: CameraTelemetry(recording: .recording(elapsedSeconds: 10), batteryPercent: 5, isCharging: true, storageFreeMB: 0),
                preferences: defaultPrefs
            ) == .offline
        )

        // 2. Recording ALWAYS wins over full storage, critical battery, and charging.
        #expect(
            CameraCardBorderState.resolve(
                linkStatus: connected,
                telemetry: CameraTelemetry(recording: .recording(elapsedSeconds: 12), batteryPercent: 8, isCharging: true, storageFreeMB: 0),
                preferences: defaultPrefs
            ) == .recording
        )

        // 3. Critical/full storage wins over critical battery and charging when stopped.
        #expect(
            CameraCardBorderState.resolve(
                linkStatus: connected,
                telemetry: CameraTelemetry(recording: .stopped, batteryPercent: 8, isCharging: false, storageFreeMB: 100),
                preferences: defaultPrefs
            ) == .storageCritical
        )
        #expect(
            CameraCardBorderState.resolve(
                linkStatus: connected,
                telemetry: CameraTelemetry(recording: .stopped, batteryPercent: 80, isCharging: true, storageFreeMB: 500),
                preferences: defaultPrefs
            ) == .storageCritical
        )

        // 4. Critical/warning battery wins over unknown recording and neutral when NOT charging.
        #expect(
            CameraCardBorderState.resolve(
                linkStatus: connected,
                telemetry: CameraTelemetry(recording: .unknown, batteryPercent: 10, isCharging: false, storageFreeMB: 20_000),
                preferences: defaultPrefs
            ) == .batteryCritical
        )
        #expect(
            CameraCardBorderState.resolve(
                linkStatus: connected,
                telemetry: CameraTelemetry(recording: .stopped, batteryPercent: 20, isCharging: false, storageFreeMB: 20_000),
                preferences: defaultPrefs
            ) == .batteryWarning
        )

        // 5. Unknown recording state beats charging when battery/storage are normal.
        #expect(
            CameraCardBorderState.resolve(
                linkStatus: connected,
                telemetry: CameraTelemetry(recording: .unknown, batteryPercent: 75, isCharging: true, storageFreeMB: 20_000),
                preferences: defaultPrefs
            ) == .unknownRecording
        )

        // 6. Connected + stopped + charging -> emerald green charging border (even if battery % is low, because charging suppresses battery alert!).
        #expect(
            CameraCardBorderState.resolve(
                linkStatus: connected,
                telemetry: CameraTelemetry(recording: .stopped, batteryPercent: 12, isCharging: true, storageFreeMB: 20_000),
                preferences: defaultPrefs
            ) == .charging
        )
        #expect(
            CameraCardBorderState.resolve(
                linkStatus: connected,
                telemetry: CameraTelemetry(recording: .stopped, batteryPercent: 88, isCharging: true, storageFreeMB: 20_000),
                preferences: defaultPrefs
            ) == .charging
        )

        // 7. Connected + stopped + normal + not charging -> neutral.
        #expect(
            CameraCardBorderState.resolve(
                linkStatus: connected,
                telemetry: CameraTelemetry(recording: .stopped, batteryPercent: 88, isCharging: false, storageFreeMB: 20_000),
                preferences: defaultPrefs
            ) == .neutral
        )
    }

    @Test("Transition tracker deduplicates steady ticks, prevents 1%-wobble flap, and resets cleanly on recovery")
    func transitionTrackerDeduplicationAndRecovery() {
        let camID = UUID()
        var tracker = CameraAlertTransitionTracker()

        func snap(connected: Bool = true, battery: Int? = 80, charging: Bool = false, freeMB: Int? = 20_000, remSec: Int? = 3_600) -> [CameraAlertSnapshot] {
            [
                CameraAlertSnapshot(
                    cameraID: camID,
                    nickname: "Pocket 3",
                    isConnected: connected,
                    telemetry: CameraTelemetry(
                        recording: .stopped,
                        batteryPercent: battery,
                        isCharging: charging,
                        storageFreeMB: freeMB,
                        recordRemainingSeconds: remSec
                    ),
                    preferences: defaultPrefs
                ),
            ]
        }

        // Normal telemetry emits nothing.
        let r0 = tracker.update(snapshots: snap(battery: 80, freeMB: 20_000, remSec: 3_600))
        #expect(r0.events.isEmpty)
        #expect(r0.worstNewBatteryAlert == .normal)
        #expect(r0.worstNewStorageAlert == .normal)

        // Escalate into battery warning (20%).
        let r1 = tracker.update(snapshots: snap(battery: 20))
        #expect(r1.events.count == 1)
        #expect(r1.events[0].severity == .warning)
        #expect(r1.events[0].rawCategory == "cam:Pocket 3")
        #expect(r1.events[0].message == "Low battery on Pocket 3 (20%).")
        #expect(r1.worstNewBatteryAlert == .warning)

        // Steady warning ticks (19%, 18%) never spam.
        let r2 = tracker.update(snapshots: snap(battery: 19))
        #expect(r2.events.isEmpty)
        let r3 = tracker.update(snapshots: snap(battery: 18))
        #expect(r3.events.isEmpty)

        // Escalate into battery critical (12%).
        let r4 = tracker.update(snapshots: snap(battery: 12))
        #expect(r4.events.count == 1)
        #expect(r4.events[0].severity == .critical)
        #expect(r4.events[0].message == "Critical battery on Pocket 3 (12%).")
        #expect(r4.worstNewBatteryAlert == .critical)

        // 1% bounce above critical (16% warning) and back to 14% critical does NOT spam!
        let r5 = tracker.update(snapshots: snap(battery: 16))
        #expect(r5.events.isEmpty)
        let r6 = tracker.update(snapshots: snap(battery: 14))
        #expect(r6.events.isEmpty)

        // Plugging in USB-C charger recovers to `.normal` and resets state cleanly.
        let r7 = tracker.update(snapshots: snap(battery: 14, charging: true))
        #expect(r7.events.isEmpty)
        #expect(r7.recoveredBatteryCameraIDs == [camID])

        // Unplugging charger while still at 20% re-fires warning cleanly after recovery.
        let r8 = tracker.update(snapshots: snap(battery: 20, charging: false))
        #expect(r8.events.count == 1)
        #expect(r8.events[0].severity == .warning)

        // Boundary hysteresis: bouncing 25% -> 26% -> 25% at the warning threshold MUST NOT spam!
        var boundaryTracker = CameraAlertTransitionTracker()
        let b1 = boundaryTracker.update(snapshots: snap(battery: 25))
        #expect(b1.events.count == 1)
        let b2 = boundaryTracker.update(snapshots: snap(battery: 26))
        #expect(b2.events.isEmpty)
        #expect(b2.recoveredBatteryCameraIDs.isEmpty)
        let b3 = boundaryTracker.update(snapshots: snap(battery: 25))
        #expect(b3.events.isEmpty)
        // Recovering past warning + 3% hysteresis (28%) clears the latch cleanly.
        let b4 = boundaryTracker.update(snapshots: snap(battery: 28))
        #expect(b4.recoveredBatteryCameraIDs == [camID])
        let b5 = boundaryTracker.update(snapshots: snap(battery: 25))
        #expect(b5.events.count == 1)

        // Storage warning boundary hysteresis: bitrate wobble 895s -> 910s -> 895s MUST NOT spam!
        var storageBoundaryTracker = CameraAlertTransitionTracker()
        let sb1 = storageBoundaryTracker.update(snapshots: snap(battery: 80, freeMB: 6_000, remSec: 895))
        #expect(sb1.events.count == 1)
        let sb2 = storageBoundaryTracker.update(snapshots: snap(battery: 80, freeMB: 6_000, remSec: 910))
        #expect(sb2.events.isEmpty)
        #expect(sb2.recoveredStorageCameraIDs.isEmpty)
        let sb3 = storageBoundaryTracker.update(snapshots: snap(battery: 80, freeMB: 6_000, remSec: 895))
        #expect(sb3.events.isEmpty)

        // Storage transitions: warning -> critical -> full -> recovery -> warning again.
        let s1 = tracker.update(snapshots: snap(battery: 80, freeMB: 3_000, remSec: 600))
        #expect(s1.events.count == 1)
        #expect(s1.events[0].kind == .storage)
        #expect(s1.events[0].severity == .warning)
        #expect(s1.events[0].message.contains("Pocket 3"))
        #expect(s1.worstNewStorageAlert == .warning)

        // Steady storage warning does not spam.
        let s2 = tracker.update(snapshots: snap(battery: 80, freeMB: 2_800, remSec: 540))
        #expect(s2.events.isEmpty)

        // Escalate to critical storage.
        let s3 = tracker.update(snapshots: snap(battery: 80, freeMB: 800, remSec: 240))
        #expect(s3.events.count == 1)
        #expect(s3.events[0].severity == .critical)
        #expect(s3.worstNewStorageAlert == .critical)

        // Escalate to full storage.
        let s4 = tracker.update(snapshots: snap(battery: 80, freeMB: 0, remSec: 0))
        #expect(s4.events.count == 1)
        #expect(s4.events[0].severity == .critical)
        #expect(s4.events[0].message.contains("Storage full on Pocket 3"))
        #expect(s4.worstNewStorageAlert == .full)

        // Swap SD card -> normal resets storage tracking cleanly.
        let s5 = tracker.update(snapshots: snap(battery: 80, freeMB: 60_000, remSec: 7_200))
        #expect(s5.events.isEmpty)
        #expect(s5.recoveredStorageCameraIDs == [camID])

        // Missing/stale nil telemetry while still connected MUST NOT clear an active alert latch!
        var staleTracker = CameraAlertTransitionTracker()
        let st1 = staleTracker.update(snapshots: snap(battery: 10, freeMB: 0, remSec: 0))
        #expect(st1.events.count == 2)
        // Telemetry temporarily drops to nil while camera remains connected.
        let st2 = staleTracker.update(snapshots: snap(battery: nil, freeMB: nil, remSec: nil))
        #expect(st2.events.isEmpty)
        #expect(st2.recoveredBatteryCameraIDs.isEmpty)
        #expect(st2.recoveredStorageCameraIDs.isEmpty)
        // Same critical readings return -> MUST NOT emit duplicate log entries or haptics!
        let st3 = staleTracker.update(snapshots: snap(battery: 10, freeMB: 0, remSec: 0))
        #expect(st3.events.isEmpty)

        // Independent expiry: 6000 MB free + 180s remaining triggers critical storage from remaining time.
        // If only remaining time expires to nil while 6000 MB stays fresh, the latch MUST NOT clear!
        var splitExpiryTracker = CameraAlertTransitionTracker()
        let sp1 = splitExpiryTracker.update(snapshots: snap(battery: 80, freeMB: 6_000, remSec: 180))
        #expect(sp1.events.count == 1)
        #expect(sp1.events[0].severity == .critical)
        let sp2 = splitExpiryTracker.update(snapshots: snap(battery: 80, freeMB: 6_000, remSec: nil))
        #expect(sp2.events.isEmpty)
        #expect(sp2.recoveredStorageCameraIDs.isEmpty)
        let sp3 = splitExpiryTracker.update(snapshots: snap(battery: 80, freeMB: 6_000, remSec: 180))
        #expect(sp3.events.isEmpty)
        // Fresh remaining time >= 1020s clears the latch cleanly.
        let sp4 = splitExpiryTracker.update(snapshots: snap(battery: 80, freeMB: 6_000, remSec: 1_800))
        #expect(sp4.recoveredStorageCameraIDs == [camID])

        // Capacity-only recovery after 0 MB / 0s full card (e.g. 0x02/0xDC after SD swap with nil time)
        // MUST clear the full latch so future storage alerts still fire!
        var capOnlyTracker = CameraAlertTransitionTracker()
        let co1 = capOnlyTracker.update(snapshots: snap(battery: 80, freeMB: 0, remSec: 0))
        #expect(co1.events.count == 1)
        #expect(co1.worstNewStorageAlert == .full)
        let co2 = capOnlyTracker.update(snapshots: snap(battery: 80, freeMB: 60_000, remSec: nil))
        #expect(co2.recoveredStorageCameraIDs == [camID])
        let co3 = capOnlyTracker.update(snapshots: snap(battery: 80, freeMB: 3_000, remSec: nil))
        #expect(co3.events.count == 1)
        #expect(co3.worstNewStorageAlert == .warning)

        // Rebasing battery thresholds downward allows a camera to re-fire at the new critical threshold.
        var rebaseTracker = CameraAlertTransitionTracker()
        let rb1 = rebaseTracker.update(snapshots: snap(battery: 14))
        #expect(rb1.worstNewBatteryAlert == .critical)
        let loweredPrefs = ControllerPreferences(lowBatteryWarningPercent: 25, lowBatteryCriticalPercent: 5)
        let loweredSnap14 = [
            CameraAlertSnapshot(
                cameraID: camID,
                nickname: "Pocket 3",
                isConnected: true,
                telemetry: CameraTelemetry(recording: .stopped, batteryPercent: 14, isCharging: false),
                preferences: loweredPrefs
            ),
        ]
        rebaseTracker.rebaseBatteryLevels(snapshots: loweredSnap14)
        let rbNoDup = rebaseTracker.update(snapshots: loweredSnap14)
        #expect(rbNoDup.events.isEmpty)
        let loweredSnap5 = [
            CameraAlertSnapshot(
                cameraID: camID,
                nickname: "Pocket 3",
                isConnected: true,
                telemetry: CameraTelemetry(recording: .stopped, batteryPercent: 5, isCharging: false),
                preferences: loweredPrefs
            ),
        ]
        let rb2 = rebaseTracker.update(snapshots: loweredSnap5)
        #expect(rb2.events.count == 1)
        #expect(rb2.worstNewBatteryAlert == .critical)

        // Disconnect while critical resets cleanly too.
        _ = tracker.update(snapshots: snap(battery: 10, freeMB: 0, remSec: 0))
        let s6 = tracker.update(snapshots: snap(connected: false, battery: 10, freeMB: 0, remSec: 0))
        #expect(s6.events.isEmpty)
        #expect(s6.recoveredBatteryCameraIDs == [camID])
        #expect(s6.recoveredStorageCameraIDs == [camID])
    }

    @Test("StageControllerStore logs deduplicated named alert transitions and increments unread badge")
    @MainActor
    func storeLogsNamedTransitionsWithoutDuplicatePinnedBanners() async {
        let host = "192.168.8.151"
        let cam = KitCamera(
            nickname: "Pocket 3",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0013,
            lastKnownHost: host
        )
        let kit = ShowKit(
            showNetworkSSID: "SHOW",
            cameras: [cam],
            preferences: defaultPrefs
        )
        let transport = AlertTestTransport()
        transport.reachableHosts = [host]
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-alert-test-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: logURL) }
        let logStore = SessionLogStore(fileURL: logURL, hydrateFromDisk: false)

        let store = StageControllerStore(
            transport: transport,
            persistence: AlertInMemoryKitStore(kit),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            activityLog: logStore
        )

        await store.connectCamera(cam.id)
        // Store automatically evaluates transitions directly on telemetry arrival (independent of SwiftUI redraws!).
        transport.onFrameByHost[host]?(makeAlertBatteryFrame(percent: 18))
        #expect(store.latestCameraAlertHapticEvent?.sequence == 1)
        #expect(store.latestCameraAlertHapticEvent?.isCritical == false)

        // Repeated steady 18% tick does not emit duplicate log entries or bump haptic sequence.
        transport.onFrameByHost[host]?(makeAlertBatteryFrame(percent: 18))
        #expect(store.latestCameraAlertHapticEvent?.sequence == 1)
        let manualSteady = store.evaluateCameraAlertTransitions()
        #expect(manualSteady.events.isEmpty)

        // Escalate to critical battery (9%) and full storage (0 MB) automatically via frames.
        transport.onFrameByHost[host]?(makeAlertBatteryFrame(percent: 9))
        #expect(store.latestCameraAlertHapticEvent?.sequence == 2)
        #expect(store.latestCameraAlertHapticEvent?.isCritical == true)
        transport.onFrameByHost[host]?(makeAlertStorageFrame(freeMB: 0, remainingSec: 0))
        #expect(store.latestCameraAlertHapticEvent?.sequence == 3)
        #expect(store.latestCameraAlertHapticEvent?.isCritical == true)

        // Unconsumed critical haptic is preserved even if another camera subsequently emits a warning.
        let consumed = store.consumePendingCameraAlertHapticEvent()
        #expect(consumed?.isCritical == true)
        #expect(store.latestCameraAlertHapticEvent == nil)

        let entries = logStore.currentEntries()
        let hasLowBatteryLog = entries.contains(where: { $0.severity == .warning && $0.message.contains("Pocket 3") && $0.message.contains("18%") })
        let hasCriticalBatteryLog = entries.contains(where: { $0.severity == .critical && $0.message.contains("Pocket 3") && $0.message.contains("9%") })
        let hasFullStorageLog = entries.contains(where: { $0.severity == .critical && $0.message.contains("Pocket 3") && $0.message.contains("Storage full") })
        #expect(hasLowBatteryLog)
        #expect(hasCriticalBatteryLog)
        #expect(hasFullStorageLog)

        // Unread alert badge incremented for all 3 transitions, while critical entries were marked
        // handled by dedicated banners so Controls does not stack duplicate pinned banners.
        #expect(store.notifications.unreadAlertCount >= 3)
        #expect(store.notifications.visiblePinnedAlerts.isEmpty)

        store.disconnectCamera(cam.id)
    }
}
