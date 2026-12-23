import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

@MainActor
private final class PrefsTestDatalinkHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var sentFrames: [(seq: UInt16, frame: Duml.Frame)] = []
    var onSend: ((UInt16, Duml.Frame) -> Void)?
    private var nextSeq: UInt16 = 0xC000

    init(host: String) { self.host = host }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed else { return nil }
        let seq = nextSeq
        nextSeq &+= 1
        sentFrames.append((seq, frame))
        onSend?(seq, frame)
        return seq
    }

    func send(_ frame: Duml.Frame, admission: DJICommandAdmission) -> UInt16? {
        guard admission.admits(commandOwner) else { return nil }
        return send(frame)
    }

    func metricsSnapshot() -> DJIDatalinkMetrics { DJIDatalinkMetrics() }
    func keepalive() {}
    func close() { isClosed = true }
}

@MainActor
private final class PrefsTestTransport: DJIStationTransport {
    var handlesByHost: [String: PrefsTestDatalinkHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var autoReplySettings = false

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = PrefsTestDatalinkHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { [weak self] seq, frame in
            guard let self, self.autoReplySettings, frame.cmdSet == 0x02,
                  frame.cmdId == 0x18 || frame.cmdId == 0x42
            else { return }
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera,
                    receiver: Duml.senderApp,
                    seq: seq,
                    flags: 0xC0,
                    cmdSet: 0x02,
                    cmdId: frame.cmdId,
                    payload: [0x00]
                ))
            }
        }
        return handle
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

private final class FailingKitStore: ShowKitPersistence, @unchecked Sendable {
    struct SaveError: LocalizedError {
        var errorDescription: String? { "Disk full" }
    }

    var stored: ShowKit
    var failSaves = false

    init(initial: ShowKit = ShowKit()) {
        self.stored = initial
    }

    func load() throws -> ShowKit { stored }

    func save(_ kit: ShowKit) throws {
        if failSaves { throw SaveError() }
        stored = kit
    }
}

private func makeRecordingStatusFrame(recording: Bool) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    payload[57] = 0x01
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 1,
        flags: 0x00,
        cmdSet: 0x02,
        cmdId: 0x80,
        payload: payload
    )
}

@Suite("Preferences, Controls Layout, Custom Presets & Auditorium Dim Mode", .serialized)
struct PreferencesAndPresetsTests {
    @Test("Legacy ControllerPreferences JSON decodes backward-compatibly without auditoriumDimModeEnabled")
    func legacyPreferencesBackwardCompatibleDecoding() throws {
        let legacyJSON = """
        {
          "lowBatteryWarningPercent": 30,
          "lowBatteryCriticalPercent": 10,
          "lowBatteryHapticEnabled": false,
          "keepScreenAwake": true,
          "woodstockAsymmetricLayout": false,
          "showTitle": "Spring Recital",
          "locationTaggingEnabled": false,
          "allowMixedFrameRates": true
        }
        """
        let decoded = try JSONDecoder().decode(ControllerPreferences.self, from: Data(legacyJSON.utf8))
        #expect(decoded.lowBatteryWarningPercent == 30)
        #expect(decoded.lowBatteryCriticalPercent == 10)
        #expect(decoded.lowBatteryHapticEnabled == false)
        #expect(decoded.keepScreenAwake == true)
        #expect(decoded.woodstockAsymmetricLayout == false)
        #expect(decoded.controlsLayout == .list)
        #expect(decoded.showTitle == "Spring Recital")
        #expect(decoded.allowMixedFrameRates == true)
        #expect(decoded.auditoriumDimModeEnabled == false)

        // Updating controlsLayout writes the backward-compatible woodstockAsymmetricLayout JSON key.
        var updated = decoded
        updated.controlsLayout = .asymmetric
        updated.auditoriumDimModeEnabled = true
        let encoded = try JSONEncoder().encode(updated)
        let rawObject = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(rawObject["woodstockAsymmetricLayout"] as? Bool == true)
        #expect(rawObject["auditoriumDimModeEnabled"] as? Bool == true)

        let roundTripped = try JSONDecoder().decode(ControllerPreferences.self, from: encoded)
        #expect(roundTripped == updated)
        #expect(roundTripped.controlsLayout == .asymmetric)
        #expect(roundTripped.auditoriumDimModeEnabled == true)
    }

    @Test("Preset CRUD persists across JSONFileShowKitStore reloads")
    @MainActor
    func presetCRUDPersistenceRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-presets-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("show-kit.json")
        let persistence = JSONFileShowKitStore(fileURL: fileURL)

        let store = StageControllerStore(
            transport: PrefsTestTransport(),
            persistence: persistence,
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        let initialCount = store.kit.presets.count
        #expect(initialCount == CameraPreset.defaults.count)

        // Create a custom preset with surrounding whitespace and verify trimming + persistence.
        let customID = UUID()
        let created = CameraPreset(
            id: customID,
            name: "  Recital 4K24 HDR  ",
            resolution: .p4K,
            frameRate: .fps24,
            colorMode: .hdr
        )
        #expect(store.savePreset(created))
        #expect(store.lastError == nil)
        #expect(store.kit.presets.count == initialCount + 1)
        #expect(store.kit.presets.last?.name == "Recital 4K24 HDR")

        // Edit the preset in place (same ID, updated casing, resolution, FPS, color profile).
        let edited = CameraPreset(
            id: customID,
            name: "recital 4k24 hdr",
            resolution: .p1080,
            frameRate: .fps50,
            colorMode: .normal10
        )
        #expect(store.savePreset(edited))
        #expect(store.kit.presets.count == initialCount + 1)

        // Reload from disk in a fresh store and confirm edits persisted.
        let reloadedStore = StageControllerStore(
            transport: PrefsTestTransport(),
            persistence: JSONFileShowKitStore(fileURL: fileURL),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        let persisted = try #require(reloadedStore.kit.presets.first(where: { $0.id == customID }))
        #expect(persisted.name == "recital 4k24 hdr")
        #expect(persisted.resolution == .p1080)
        #expect(persisted.frameRate == .fps50)
        #expect(persisted.colorMode == .normal10)
        #expect(persisted.summary == "1080p · 50p · Normal 10-bit")

        // Delete the custom preset and verify deletion persists across reload.
        #expect(reloadedStore.deletePreset(customID))
        #expect(reloadedStore.lastError == nil)

        let afterDeleteStore = StageControllerStore(
            transport: PrefsTestTransport(),
            persistence: JSONFileShowKitStore(fileURL: fileURL),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        #expect(afterDeleteStore.kit.presets.count == initialCount)
        #expect(!afterDeleteStore.kit.presets.contains(where: { $0.id == customID }))
    }

    @Test("Preset validation rejects empty, duplicate, overlong names, unknown IDs, last preset deletion, and rolls back on save failure")
    @MainActor
    func presetValidationAndRollback() {
        let failingStore = FailingKitStore()
        let store = StageControllerStore(
            transport: PrefsTestTransport(),
            persistence: failingStore,
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        // Blank / whitespace-only name rejected.
        #expect(!store.savePreset(CameraPreset(name: "   \n  ", resolution: .p4K, frameRate: .fps30, colorMode: .normal)))
        #expect(store.lastError == "Preset name cannot be empty.")

        // Overlong name (> 60 chars) rejected.
        let longName = String(repeating: "A", count: 61)
        #expect(!store.savePreset(CameraPreset(name: longName, resolution: .p4K, frameRate: .fps30, colorMode: .normal)))
        #expect(store.lastError?.contains("60") == true)

        // validatePreset checks duplicates without polluting shared store.lastError.
        let existingFirst = store.kit.presets[0]
        let duplicate = CameraPreset(
            name: "  \(existingFirst.name.lowercased())  ",
            resolution: .p1080,
            frameRate: .fps24,
            colorMode: .dLogM
        )
        #expect(store.validatePreset(duplicate)?.contains("already exists") == true)
        #expect(store.lastError?.contains("60") == true)

        // Case-insensitive duplicate of existing preset with different ID rejected.
        #expect(!store.savePreset(duplicate))
        #expect(store.lastError?.contains("already exists") == true)

        // Unknown preset ID deletion rejected.
        #expect(!store.deletePreset(UUID()))
        #expect(store.lastError == "Preset not found.")

        // Persistence failure rolls back in-memory state on savePreset.
        let beforeFailedSave = store.kit.presets
        failingStore.failSaves = true
        #expect(!store.savePreset(CameraPreset(name: "Should Rollback", resolution: .p4K, frameRate: .fps30, colorMode: .normal)))
        #expect(store.kit.presets == beforeFailedSave)

        // Persistence failure rolls back in-memory state on deletePreset.
        #expect(!store.deletePreset(existingFirst.id))
        #expect(store.kit.presets == beforeFailedSave)

        // Deleting all presets down to one succeeds, then deleting the last preset is blocked.
        failingStore.failSaves = false
        for preset in store.kit.presets.dropFirst() {
            #expect(store.deletePreset(preset.id))
        }
        #expect(store.kit.presets.count == 1)
        let lastRemaining = store.kit.presets[0]
        #expect(!store.deletePreset(lastRemaining.id))
        #expect(store.lastError == "Keep at least one camera preset.")
        #expect(store.kit.presets == [lastRemaining])
    }

    @Test("Auditorium Dim Mode activates only when enabled and at least one camera is confirmed recording")
    @MainActor
    func auditoriumDimModeActivationAndPersistence() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-dim-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("show-kit.json")

        let camA = KitCamera(nickname: "Pocket 4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", lastKnownHost: "192.168.8.101")
        let camB = KitCamera(nickname: "Pocket 3", family: .djiStation, modelName: "Osmo Pocket 3", lastKnownHost: "192.168.8.102")
        let persistence = JSONFileShowKitStore(fileURL: fileURL)
        try persistence.save(ShowKit(showNetworkSSID: "SHOW", cameras: [camA, camB]))

        let transport = PrefsTestTransport()
        let store = StageControllerStore(
            transport: transport,
            persistence: persistence,
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        #expect(store.kit.preferences.auditoriumDimModeEnabled == false)
        #expect(store.isAuditoriumDimActive == false)

        let sessionA = try #require(store.sessions[camA.id])
        let sessionB = try #require(store.sessions[camB.id])
        await sessionA.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        await sessionB.connect(explicitHost: "192.168.8.102", allowBLEFallback: false)

        // Rolling while Dim Mode preference is off must NOT activate dimming.
        transport.onFrameByHost["192.168.8.101"]?(makeRecordingStatusFrame(recording: true))
        transport.onFrameByHost["192.168.8.102"]?(makeRecordingStatusFrame(recording: false))
        #expect(store.isAuditoriumDimActive == false)

        // Enabling Dim Mode while at least one camera rolls activates immediately and persists.
        #expect(store.updatePreferences { $0.auditoriumDimModeEnabled = true })
        #expect(store.isAuditoriumDimActive == true)

        // Stopping all cameras deactivates dimming automatically while keeping the preference on.
        transport.onFrameByHost["192.168.8.101"]?(makeRecordingStatusFrame(recording: false))
        #expect(store.isAuditoriumDimActive == false)
        #expect(store.kit.preferences.auditoriumDimModeEnabled == true)

        // Unknown recording state must NOT activate dimming.
        sessionA.disconnect()
        #expect(store.isAuditoriumDimActive == false)

        // Verify preference and controlsLayout persist across reload.
        #expect(store.updatePreferences { $0.controlsLayout = .list })
        let reloaded = StageControllerStore(
            transport: PrefsTestTransport(),
            persistence: JSONFileShowKitStore(fileURL: fileURL),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        #expect(reloaded.kit.preferences.auditoriumDimModeEnabled == true)
        #expect(reloaded.kit.preferences.controlsLayout == .list)
        #expect(reloaded.kit.preferences.woodstockAsymmetricLayout == false)

        sessionB.disconnect()
    }

    @Test("applyPreset rejects unsupported model color profiles before transmitting format or color commands")
    @MainActor
    func applyPresetGuardsUnsupportedColorProfilePerModel() async throws {
        let transport = PrefsTestTransport()
        transport.autoReplySettings = true

        let pocket3 = KitCamera(nickname: "Pocket 3", family: .djiStation, modelName: "Osmo Pocket 3", lastKnownHost: "192.168.8.101")
        let nano = KitCamera(nickname: "Osmo Nano", family: .djiStation, modelName: "Osmo Nano", lastKnownHost: "192.168.8.102")
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [pocket3, nano])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        let pocket3Session = try #require(store.sessions[pocket3.id])
        let nanoSession = try #require(store.sessions[nano.id])
        await pocket3Session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        await nanoSession.connect(explicitHost: "192.168.8.102", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.101"]?(makeRecordingStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.102"]?(makeRecordingStatusFrame(recording: false))
        let capBody: [UInt8] = [0x01, VideoResolution.p4K.rawValue, VideoFrameRate.fps30.rawValue, 0x00]
        let capLen = UInt16(capBody.count)
        let capValue: [UInt8] = [0x01, UInt8(capLen & 0xFF), UInt8(capLen >> 8)] + capBody
        let camcapFrame = Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp,
            seq: 202, flags: 0x00, cmdSet: 0x00, cmdId: 0x99,
            payload: SubscribePush.pack(name: CamCapVideoFormat.subscribeKey, value: capValue)
        )
        transport.onFrameByHost["192.168.8.101"]?(camcapFrame)
        transport.onFrameByHost["192.168.8.102"]?(camcapFrame)

        let pocket3Handle = try #require(transport.handlesByHost["192.168.8.101"])
        let sentBefore = pocket3Handle.sentFrames.filter { $0.frame.cmdSet == 0x02 }.count

        // Pocket 3 does not support Normal 10-bit (0x3D means D-Log M on Pocket 3); must refuse cleanly
        // without sending either format (0x02/0x18) or color (0x02/0x42).
        let normal10Preset = CameraPreset(name: "Nano 10-bit", resolution: .p4K, frameRate: .fps30, colorMode: .normal10)
        let pocket3Applied = await pocket3Session.applyPreset(normal10Preset)
        #expect(!pocket3Applied)
        #expect(pocket3Session.lastError?.contains("does not support Normal 10-bit") == true)
        let sentAfter = pocket3Handle.sentFrames.filter { $0.frame.cmdSet == 0x02 }.count
        #expect(sentAfter == sentBefore)

        // Osmo Nano supports Normal 10-bit and applies cleanly.
        let nanoApplied = await nanoSession.applyPreset(normal10Preset)
        #expect(nanoApplied)

        pocket3Session.disconnect()
        nanoSession.disconnect()
    }
}
