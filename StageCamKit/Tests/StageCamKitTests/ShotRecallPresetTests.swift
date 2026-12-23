import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

// MARK: - Test Doubles

@MainActor
private final class ShotRecallTestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var nextSeq: UInt16 = 0xD100
    var sentFrames: [(seq: UInt16, frame: Duml.Frame)] = []
    var onSend: ((UInt16, Duml.Frame) -> Void)?

    init(host: String) {
        self.host = host
    }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed, isFlowHealthy else { return nil }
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

    func hasSentFrame(cmdSet: UInt8, cmdId: UInt8) -> Bool {
        sentFrames.contains { $0.frame.cmdSet == cmdSet && $0.frame.cmdId == cmdId }
    }
}

@MainActor
private final class ShotRecallTestTransport: DJIStationTransport {
    var handlesByHost: [String: ShotRecallTestHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var customResponder: (@MainActor (UInt16, Duml.Frame, @escaping @MainActor (Duml.Frame) -> Void) -> Void)?
    var autoAck = true

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = ShotRecallTestHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { [weak self] seq, frame in
            guard let self else { return }
            if let custom = self.customResponder {
                custom(seq, frame, onFrame)
                return
            }
            guard self.autoAck, frame.flags == Duml.flagRequest else { return }
            guard frame.cmdSet == 0x02 || frame.cmdSet == 0x04 else { return }
            let replyFlags: UInt8 = frame.cmdSet == 0x04 ? Duml.flagAck80 : Duml.flagResponse
            let replySender: UInt8 = frame.cmdSet == 0x04 ? 0x04 : Duml.rxCamera
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: replySender,
                    receiver: Duml.senderApp,
                    seq: seq,
                    flags: replyFlags,
                    cmdSet: frame.cmdSet,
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

private final class MutableShotClock: @unchecked Sendable {
    private let lock = NSLock()
    private var milliseconds: Int64 = 10_000

    func now() -> MonotonicInstant { lock.withLock { MonotonicInstant(.milliseconds(milliseconds)) } }
    func advance(milliseconds delta: Int64) { lock.withLock { milliseconds += delta } }
}

private final class FailingKitPersistence: ShowKitPersistence, @unchecked Sendable {
    var kit: ShowKit
    var failSaves = false

    init(kit: ShowKit) {
        self.kit = kit
    }

    func load() throws -> ShowKit { kit }

    func save(_ kit: ShowKit) throws {
        if failSaves {
            throw NSError(domain: "ShotRecallTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "Disk full"])
        }
        self.kit = kit
    }
}

private final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private var storage: [String: String] = [:]
    func readSecret(account: String) throws -> String? { storage[account] }
    func writeSecret(_ secret: String, account: String) throws { storage[account] = secret }
    func deleteSecret(account: String) throws { storage.removeValue(forKey: account) }
}

private final class MemoryTakeStore: ShowTakeSidecarPersistence, @unchecked Sendable {
    func save(_ take: ShowTakeSidecar) throws -> URL { URL(fileURLWithPath: "/tmp/\(take.id.uuidString)") }
    func loadAll() throws -> [ShowTakeSidecar] { [] }
    func exportURLs(for take: ShowTakeSidecar) -> [URL] { [] }
    func delete(_ take: ShowTakeSidecar) throws {}
}

// MARK: - Frame Builders

private func makeRecordingFrame(recording: Bool, shootingMode: UInt8 = 0x01, inPlayback: Bool = false) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    if inPlayback {
        // Playback flag is bit 30 (`0x4000_0000`) at u32-LE offset 1..4 -> byte 4 bit 6 (`0x40`).
        payload[4] = 0x40
    }
    payload[57] = shootingMode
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

private func makeAttitudeFrame(
    yawTenthDeg: Int16,
    displayPitchTenthDeg: Int16,
    nativePitchTenthDeg: Int16,
    compact49Byte: Bool = false
) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: compact49Byte ? 49 : 50)
    let nativeBits = UInt16(bitPattern: nativePitchTenthDeg)
    payload[0] = UInt8(nativeBits & 0xFF)
    payload[1] = UInt8(nativeBits >> 8)

    let yawBits = UInt16(bitPattern: yawTenthDeg)
    payload[4] = UInt8(yawBits & 0xFF)
    payload[5] = UInt8(yawBits >> 8)

    if !compact49Byte {
        // 50-byte layout byte 6 >> 6 == 2 (Follow).
        payload[6] = 0x80
    }

    // `GimbalStick.pitchTenthDeg` negates raw @20 so look-up is positive.
    let rawPitchBits = UInt16(bitPattern: 0 &- displayPitchTenthDeg)
    payload[20] = UInt8(rawPitchBits & 0xFF)
    payload[21] = UInt8(rawPitchBits >> 8)

    return Duml.Frame(
        sender: 0x04,
        receiver: Duml.senderApp,
        seq: 5,
        flags: 0x00,
        cmdSet: 0x04,
        cmdId: 0x05,
        payload: payload
    )
}

private func makeSubscribePushFrame(key: String, value: [UInt8]) -> Duml.Frame {
    let payload = SubscribePush.pack(name: key, value: value)
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 9,
        flags: 0x00,
        cmdSet: 0x00,
        cmdId: 0x99,
        payload: payload
    )
}

private func makeColorModePushFrame(_ color: ColorMode, model: CameraModel) -> Duml.Frame {
    makeSubscribePushFrame(key: "cam_image_effect", value: [0x00, 0x00, color.wireByte(for: model)])
}

private func makeVideoFormatPushFrame(resolution: VideoResolution, fps: VideoFrameRate) -> Duml.Frame {
    makeSubscribePushFrame(key: "cam_video_param_v2", value: [resolution.rawValue, fps.rawValue])
}

@MainActor
private func makeConnectedDJISession(
    modelName: String,
    modelId: Int,
    host: String = "192.168.8.210",
    transport: ShotRecallTestTransport,
    recording: Bool = false,
    opticalLensProfileOverride: OpticalLensProfile? = nil,
    now: @escaping @Sendable () -> MonotonicInstant = MonotonicInstant.now
) async -> (DJIStationSession, ShotRecallTestHandle) {
    let camera = KitCamera(
        nickname: modelName,
        family: .djiStation,
        modelName: modelName,
        modelId: modelId,
        lastKnownHost: host
    )
    let session = DJIStationSession(
        camera: camera,
        transport: transport,
        timing: .init(
            readbackTimeout: .milliseconds(120),
            wireTimeout: .milliseconds(120),
            retransmitDelay: .zero,
            keepaliveInterval: .zero,
            staleLinkTimeout: .seconds(10),
            reconnectDelays: [],
            controlReplyTimeout: .milliseconds(80),
            gimbalNudgeDuration: .milliseconds(10)
        ),
        now: now,
        opticalLensProfileOverride: opticalLensProfileOverride
    )
    await session.connect(explicitHost: host, allowBLEFallback: false)
    let handle = transport.handlesByHost[host]!
    transport.onFrameByHost[host]?(makeRecordingFrame(recording: recording))
    handle.sentFrames.removeAll()
    return (session, handle)
}

// MARK: - Mock Phone Transport (for lens-only non-gimbal shot recall)

@MainActor
private final class ShotRecallMockPhoneConnection: PhoneCameraConnectionHandle {
    let resolvedHost = "192.168.8.240"
    let resolvedPort: UInt16 = 45678
    var isClosed = false
    var sentCommands: [PhoneCameraCommand] = []
    var onCommand: (@MainActor (PhoneCameraCommand) -> Void)?

    func send(_ data: Data) async throws {
        var decoder = PhoneCameraFrameDecoder()
        let frames = try decoder.append(data)
        for frame in frames {
            if case .controlJSON(let payload) = frame,
               let cmd = try? PhoneCameraFrameCodec.decodeCommand(payload)
            {
                sentCommands.append(cmd)
                onCommand?(cmd)
            }
        }
    }

    func close() { isClosed = true }
}

@MainActor
private final class ShotRecallMockPhoneTransport: PhoneCameraTransport {
    var connection = ShotRecallMockPhoneConnection()
    let nodeID = UUID()
    var isRecording: Bool
    var activeLens: PhoneCameraLens = .wide

    init(recording: Bool = false) {
        self.isRecording = recording
    }

    func currentStatus() -> PhoneCameraStatus {
        PhoneCameraStatus(
            nodeID: nodeID,
            deviceName: "Stage iPhone",
            modelName: "iPhone 16 Pro",
            osVersion: "26.0",
            isRecording: isRecording,
            activeLens: activeLens,
            availableLenses: [
                PhoneLensDescriptor(lens: .ultraWide, zoomFactor: 0.5, focalLengthEquivalentMm: 13),
                PhoneLensDescriptor(lens: .wide, zoomFactor: 1.0, focalLengthEquivalentMm: 24),
                PhoneLensDescriptor(lens: .superTelephoto, zoomFactor: 5.0, focalLengthEquivalentMm: 120),
            ],
            serverPort: 45678
        )
    }

    func browseBonjour() -> AsyncStream<PhoneCameraDiscoveryEvent> { AsyncStream { $0.finish() } }
    func stopBonjourBrowse() {}

    func connect(
        host: String,
        port: UInt16,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        let conn = connection
        conn.onCommand = { [weak self] cmd in
            guard let self else { return }
            switch cmd {
            case .hello:
                let welcome = PhoneCameraEvent.welcome(protocolVersion: 1, status: self.currentStatus())
                if let encoded = try? PhoneCameraFrameCodec.encodeEvent(welcome) {
                    Task { @MainActor in onData(encoded) }
                }
            case let .selectLens(requestID, lens):
                self.activeLens = lens
                let reply = PhoneCameraEvent.commandReply(
                    requestID: requestID,
                    command: "selectLens",
                    accepted: true,
                    errorCode: nil,
                    message: nil,
                    status: self.currentStatus()
                )
                if let encoded = try? PhoneCameraFrameCodec.encodeEvent(reply) {
                    Task { @MainActor in onData(encoded) }
                }
            default:
                break
            }
        }
        return conn
    }

    func connect(
        bonjourServiceName: String,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        try await connect(host: "192.168.8.240", port: 45678, onData: onData, onDisconnect: onDisconnect)
    }
}

// MARK: - Test Suite

@Suite("Shot Recall Presets (#65)")
struct ShotRecallPresetTests {
    @Test("show-kit.json round-trips shotPresets and decodes legacy kits without shotPresets cleanly")
    func showKitRoundTripAndLegacyDecoding() throws {
        // 1. Legacy JSON lacking `shotPresets` key decodes cleanly to `[]`.
        let legacyID = UUID()
        let legacyJSON = """
        {
          "showNetworkSSID": "SHOW-5G",
          "cameras": [
            {
              "id": "\(legacyID.uuidString)",
              "nickname": "Stage Left",
              "role": "Wide",
              "family": "djiStation",
              "modelName": "Osmo Pocket 4 Pro",
              "modelId": 34,
              "capabilities": []
            }
          ]
        }
        """.data(using: .utf8)!

        let decodedLegacy = try JSONDecoder().decode(ShowKit.self, from: legacyJSON)
        #expect(decodedLegacy.cameras.count == 1)
        #expect(decodedLegacy.cameras[0].id == legacyID)
        #expect(decodedLegacy.cameras[0].shotPresets.isEmpty)

        // 2. Full ShotRecallPreset round-trip through JSONFileShowKitStore.
        let presets: [ShotRecallPreset] = [
            ShotRecallPreset(
                name: "Wide",
                gimbalFraming: .recenter,
                opticalLensID: "wide-1x",
                zoomFactor: 1.0,
                transitionDurationSeconds: 0.8
            ),
            ShotRecallPreset(
                name: "Lead Vocal",
                gimbalFraming: ShotRecallGimbalFraming(yawDeg: 18.5, pitchDeg: 7.0, nativePitchDeg: 173.0),
                opticalLensID: "tele-3x",
                zoomFactor: 3.0,
                transitionDurationSeconds: 1.2
            ),
            ShotRecallPreset(
                name: "Audience",
                gimbalFraming: ShotRecallGimbalFraming(yawDeg: 195.0, pitchDeg: -10.0, nativePitchDeg: -170.0),
                opticalLensID: "wide-1x",
                zoomFactor: 1.0,
                transitionDurationSeconds: 1.6
            ),
        ]
        let camera = KitCamera(
            nickname: "Center Stage",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            shotPresets: presets
        )
        let original = ShowKit(showNetworkSSID: "SHOW-5G", cameras: [camera])
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("shot-recall-kit-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let store = JSONFileShowKitStore(fileURL: tempURL)
        try store.save(original)
        let reloaded = try store.load()
        #expect(reloaded.cameras.count == 1)
        #expect(reloaded.cameras[0].shotPresets == presets)

        // 3. Hand-edited JSON with >5 presets & out-of-range angles clamps cleanly to max 5 & GimbalReach.
        let oversized = (1...7).map { idx in
            ShotRecallPreset(
                name: "Shot \(idx)",
                gimbalFraming: ShotRecallGimbalFraming(yawDeg: 999, pitchDeg: -999),
                zoomFactor: 2.0,
                transitionDurationSeconds: 99.0
            )
        }
        let encodedOversized = try JSONEncoder().encode(KitCamera(
            nickname: "Pocket 3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            shotPresets: oversized
        ))
        let decodedClamped = try JSONDecoder().decode(KitCamera.self, from: encodedOversized)
        #expect(decodedClamped.shotPresets.count == ShotRecallPreset.maxPresetsPerCamera)
        #expect(decodedClamped.shotPresets[0].gimbalFraming?.yawDeg == ShotRecallGimbalFraming.panMaxDeg)
        #expect(decodedClamped.shotPresets[0].gimbalFraming?.pitchDeg == ShotRecallGimbalFraming.tiltMinDeg)
        #expect(decodedClamped.shotPresets[0].transitionDurationSeconds == ShotRecallPreset.maxTransitionDurationSeconds)
    }

    @Test("Store CRUD supports save, rename, reorder, delete, max-5 cap, and atomic rollback on write failure")
    @MainActor
    func storeCRUDReorderMaxFiveAndRollback() {
        let pocket4Pro = KitCamera(
            nickname: "Center Cam",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022
        )
        let persistence = FailingKitPersistence(kit: ShowKit(cameras: [pocket4Pro]))
        let store = StageControllerStore(
            transport: ShotRecallTestTransport(),
            persistence: persistence,
            secrets: MemorySecretStore(),
            takeSidecars: MemoryTakeStore()
        )

        let names = ["Wide", "Lead Vocal", "Keys", "Audience", "Drums"]
        var createdIDs: [UUID] = []
        for (idx, name) in names.enumerated() {
            let preset = ShotRecallPreset(
                name: name,
                gimbalFraming: ShotRecallGimbalFraming(yawDeg: Double(idx * 15), pitchDeg: 0),
                opticalLensID: idx.isMultiple(of: 2) ? "wide-1x" : "tele-3x",
                zoomFactor: idx.isMultiple(of: 2) ? 1.0 : 3.0
            )
            #expect(store.saveShotPreset(preset, for: pocket4Pro.id))
            createdIDs.append(preset.id)
        }
        #expect(store.shotPresets(for: pocket4Pro.id).count == 5)
        #expect(persistence.kit.cameras[0].shotPresets.map(\.name) == names)

        // 6th distinct preset is cleanly rejected by max-5 cap.
        let sixth = ShotRecallPreset(
            name: "Balcony",
            gimbalFraming: .recenter
        )
        #expect(!store.saveShotPreset(sixth, for: pocket4Pro.id))
        #expect(store.shotPresets(for: pocket4Pro.id).count == 5)

        // Updating an existing preset ID while at 5/5 succeeds.
        var editedFirst = store.shotPresets(for: pocket4Pro.id)[0]
        editedFirst.gimbalFraming = ShotRecallGimbalFraming(yawDeg: -10, pitchDeg: 5)
        #expect(store.saveShotPreset(editedFirst, for: pocket4Pro.id))
        #expect(store.shotPresets(for: pocket4Pro.id)[0].gimbalFraming?.yawDeg == -10)

        // Rename works and blank rename is rejected.
        #expect(!store.renameShotPreset(createdIDs[1], to: "   ", for: pocket4Pro.id))
        #expect(store.renameShotPreset(createdIDs[1], to: "Guitar Solo", for: pocket4Pro.id))
        #expect(store.shotPresets(for: pocket4Pro.id)[1].name == "Guitar Solo")

        // Reorder via move up/down and explicit order array.
        #expect(!store.moveShotPreset(createdIDs[0], offset: -1, for: pocket4Pro.id))
        #expect(store.moveShotPreset(createdIDs[1], offset: -1, for: pocket4Pro.id))
        #expect(store.shotPresets(for: pocket4Pro.id)[0].id == createdIDs[1])
        #expect(store.reorderShotPresets(for: pocket4Pro.id, orderedIDs: createdIDs.reversed()))
        let reorderedIDs = store.shotPresets(for: pocket4Pro.id).map(\.id)
        #expect(reorderedIDs == Array(createdIDs.reversed()))

        // Persistence failure rolls back in-memory state cleanly.
        persistence.failSaves = true
        let snapshotBeforeFailure = store.shotPresets(for: pocket4Pro.id)
        #expect(!store.deleteShotPreset(createdIDs[0], for: pocket4Pro.id))
        #expect(store.shotPresets(for: pocket4Pro.id) == snapshotBeforeFailure)

        // Re-enable persistence and delete succeeds.
        persistence.failSaves = false
        #expect(store.deleteShotPreset(createdIDs[0], for: pocket4Pro.id))
        #expect(store.shotPresets(for: pocket4Pro.id).count == 4)
        let deletedPresetStillPresent = store.shotPresets(for: pocket4Pro.id).contains { $0.id == createdIDs[0] }
        #expect(!deletedPresetStillPresent)
    }

    @Test("Per-model capability gating separates Pocket 4 Pro, Pocket 3, Action 6, Nano, iPhone, Insta360, and Zoom BTA-1")
    func perModelCapabilityGating() {
        let pocket4Pro = KitCamera(nickname: "P4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", modelId: 0x0022)
        let capP4P = ShotRecallCapability.make(for: pocket4Pro)
        #expect(capP4P.isSupported)
        #expect(capP4P.supportsGimbalFraming)
        #expect(capP4P.supportsOpticalLens)
        #expect(capP4P.supportsDigitalZoom)

        let pocket3 = KitCamera(nickname: "P3", family: .djiStation, modelName: "Osmo Pocket 3", modelId: 0x0020)
        let capP3 = ShotRecallCapability.make(for: pocket3)
        #expect(capP3.isSupported)
        #expect(capP3.supportsGimbalFraming)
        #expect(!capP3.supportsOpticalLens)
        #expect(capP3.supportsDigitalZoom)

        let action6 = KitCamera(nickname: "A6", family: .djiStation, modelName: "Osmo Action 6", modelId: 0x0018)
        let capA6 = ShotRecallCapability.make(for: action6)
        #expect(!capA6.supportsGimbalFraming)
        #expect(!capA6.supportsOpticalLens)
        #expect(!capA6.supportsDigitalZoom)
        #expect(!capA6.isSupported)

        let nano = KitCamera(nickname: "Nano", family: .djiStation, modelName: "Osmo Nano", modelId: 0x0019)
        let capNano = ShotRecallCapability.make(for: nano)
        #expect(!capNano.supportsGimbalFraming)
        #expect(!capNano.isSupported)

        let multiLensIPhone = KitCamera(
            nickname: "iPhone Pro",
            family: .iPhoneCamera,
            modelName: "iPhone 16 Pro",
            capabilities: [.switchLensOrZoom: .confirmed]
        )
        let capIPhone = ShotRecallCapability.make(for: multiLensIPhone)
        #expect(!capIPhone.supportsGimbalFraming)
        #expect(capIPhone.supportsOpticalLens)
        #expect(!capIPhone.supportsDigitalZoom)
        #expect(capIPhone.requiresStoppedForLensSwitch)
        #expect(capIPhone.isSupported)

        let zoomBTA1 = KitCamera(nickname: "Zoom H4", family: .zoomBTA1, modelName: "Zoom H4essential")
        let capZoom = ShotRecallCapability.make(for: zoomBTA1)
        #expect(!capZoom.isSupported)
        #expect(!capZoom.supportsGimbalFraming)

        let instaBLE = KitCamera(nickname: "GO 3S", family: .insta360Bluetooth, modelName: "Insta360 GO 3S")
        let capInsta = ShotRecallCapability.make(for: instaBLE)
        #expect(!capInsta.isSupported)
    }

    @Test("Pocket 4 Pro executes gimbal timed move + 3x optical lens ACK serially, updates activeShotPresetID, and clears on manual nudge")
    @MainActor
    func pocket4ProTimedMoveAndOpticalLensAck() async {
        let clock = MutableShotClock()
        let transport = ShotRecallTestTransport()
        let (session, handle) = await makeConnectedDJISession(
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            host: "192.168.8.211",
            transport: transport,
            recording: false,
            now: { clock.now() }
        )

        // Feed fresh 50-byte Pocket 4 Pro attitude (`0x04/0x05`).
        transport.onFrameByHost["192.168.8.211"]?(
            makeAttitudeFrame(yawTenthDeg: 0, displayPitchTenthDeg: 0, nativePitchTenthDeg: 1800, compact49Byte: false)
        )

        let preset = ShotRecallPreset(
            name: "Lead Vocal",
            gimbalFraming: ShotRecallGimbalFraming(yawDeg: 25.0, pitchDeg: 10.0, nativePitchDeg: 170.0),
            opticalLensID: "tele-3x",
            zoomFactor: 3.0,
            transitionDurationSeconds: 1.0
        )

        let result = await session.recallShotPreset(preset)
        #expect(result.isSuccess)
        #expect(result.outcome == .succeeded)
        // 0x00 ACK alone returns `.acceptedAwaitingReadback`, keeps requested zoom/lens separate from
        // camera-reported telemetry, and does NOT highlight `activeShotPresetID` until fresh readback!
        if case .acceptedAwaitingReadback = result.lensOrZoomStage {} else {
            Issue.record("Expected .acceptedAwaitingReadback before cam_lens_state, got \(result.lensOrZoomStage)")
        }
        #expect(session.activeShotPresetID == nil)
        #expect(session.pendingShotPresetID == nil)
        #expect(session.requestedControlState.zoomFactor == 3.0)
        #expect(session.requestedControlState.opticalLensID == "tele-3x")
        #expect(!session.hasReportedZoomFactor)
        #expect(session.activeOpticalLens == nil)

        let telePos = CamFov.lensPosition(for: 3.0)
        var lensState3x = [UInt8](repeating: 0, count: 16)
        lensState3x[14] = UInt8(telePos & 0xFF)
        lensState3x[15] = UInt8(telePos >> 8)
        transport.onFrameByHost["192.168.8.211"]?(
            makeSubscribePushFrame(key: "cam_lens_state", value: lensState3x)
        )
        #expect(session.activeShotPresetID == preset.id)
        #expect(abs(session.currentZoomFactor - 3.0) < 0.01)
        #expect(session.activeOpticalLens?.id == "tele-3x")
        #expect(session.camera.capabilities[.switchLensOrZoom] == .confirmed)
        #expect(session.requestedControlState.zoomFactor == nil)
        #expect(session.requestedControlState.opticalLensID == nil)

        // Verify exact wire order: Stage 1 `0x04/0x14` timed target -> Stage 2 `0x02/0xB8` zoom 3x (`651`).
        #expect(handle.sentFrames.count == 2)
        #expect(handle.sentFrames[0].frame.cmdSet == 0x04)
        #expect(handle.sentFrames[0].frame.cmdId == 0x14)
        #expect(handle.sentFrames[0].frame.flags == Duml.flagNotify)
        #expect(handle.sentFrames[1].frame.cmdSet == 0x02)
        #expect(handle.sentFrames[1].frame.cmdId == 0xB8)
        let expectedLensPos = CamFov.lensPosition(for: 3.0)
        let expectedZoomPayload: [UInt8] = [0x0A, 0x4E, UInt8(expectedLensPos & 0xFF), UInt8(expectedLensPos >> 8)]
        #expect(handle.sentFrames[1].frame.payload == expectedZoomPayload)

        // Never sent recordStop (0x02/0x02).
        #expect(!handle.hasSentFrame(cmdSet: 0x02, cmdId: 0x02))

        // Manual gimbal nudge clears activeShotPresetID.
        #expect(await session.controls.nudgeGimbal(direction: .right) == .sentNoAck)
        #expect(session.activeShotPresetID == nil)

        session.disconnect()
    }

    @Test("Pocket 3 compact 49-byte continuous pitch resolves derived pitch across +/-180 wrap and enforces 4K 2x zoom ceiling")
    @MainActor
    func pocket3ContinuousPitchAndResolutionCeiling() async {
        let clock = MutableShotClock()
        let transport = ShotRecallTestTransport()
        let (session, handle) = await makeConnectedDJISession(
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            host: "192.168.8.212",
            transport: transport,
            recording: true, // Active recording: live-safe!
            now: { clock.now() }
        )

        // Feed 49-byte compact Pocket 3 attitude near +179° native pitch (display pitch 1°),
        // plus 4K video format so Pocket 3's 2x digital zoom ceiling applies.
        transport.onFrameByHost["192.168.8.212"]?(
            makeAttitudeFrame(yawTenthDeg: -1350, displayPitchTenthDeg: 10, nativePitchTenthDeg: 1790, compact49Byte: true)
        )
        transport.onFrameByHost["192.168.8.212"]?(
            makeVideoFormatPushFrame(resolution: .p4K, fps: .fps30)
        )

        // Verify live pose capture unwraps -135° raw yaw past selfie to +225°!
        let captured = session.captureCurrentShotPreset(name: "Audience")
        #expect(captured != nil)
        #expect(captured?.gimbalFraming?.yawDeg == 225.0)
        #expect(captured?.gimbalFraming?.pitchDeg == 1.0)
        #expect(captured?.gimbalFraming?.nativePitchDeg == 179.0)
        #expect(captured?.opticalLensID == nil) // Pocket 3 is single optical lens
        #expect(captured?.zoomFactor == nil) // Zoom not yet reported — never invented!

        // Unsafe >180° pan arc (+225° -> +15° = 210° across mechanical stop) MUST be rejected with ZERO wire traffic!
        let preset2x = ShotRecallPreset(
            name: "Keys",
            gimbalFraming: ShotRecallGimbalFraming(yawDeg: 15.0, pitchDeg: -9.0, nativePitchDeg: nil),
            zoomFactor: 2.0,
            transitionDurationSeconds: 0.6
        )
        let unsafeArcResult = await session.recallShotPreset(preset2x)
        if case .failed = unsafeArcResult.outcome {} else {
            Issue.record("Expected unsafe >=180° pan arc (+225° -> +15°) to fail, got \(unsafeArcResult.outcome)")
        }
        #expect(handle.sentFrames.isEmpty)

        // Move live yaw to +90° (75° from +15°, safe arc) near +179° native pitch (display pitch +1°):
        // livePitch = +1°, liveNative = +179°, targetPitch = -9° -> continuous native = +189°!
        transport.onFrameByHost["192.168.8.212"]?(
            makeAttitudeFrame(yawTenthDeg: 900, displayPitchTenthDeg: 10, nativePitchTenthDeg: 1790, compact49Byte: true)
        )
        let okResult = await session.recallShotPreset(preset2x)
        #expect(okResult.isSuccess)
        #expect(session.activeShotPresetID == nil)
        let lens2xPos = CamFov.lensPosition(for: 2.0)
        var lensState2x = [UInt8](repeating: 0, count: 16)
        lensState2x[14] = UInt8(lens2xPos & 0xFF)
        lensState2x[15] = UInt8(lens2xPos >> 8)
        transport.onFrameByHost["192.168.8.212"]?(
            makeSubscribePushFrame(key: "cam_lens_state", value: lensState2x)
        )
        #expect(session.activeShotPresetID == preset2x.id)
        #expect(session.telemetry.recording.isConfirmedRecording)
        #expect(!handle.hasSentFrame(cmdSet: 0x02, cmdId: 0x02))

        // Inspect continuous native pitch encoded in 0x04/0x14 payload bytes @4..5: +189.0° = 1890 tenths.
        let timedFrame = handle.sentFrames.first(where: { $0.frame.cmdSet == 0x04 && $0.frame.cmdId == 0x14 })?.frame
        #expect(timedFrame != nil)
        if let p = timedFrame?.payload, p.count == 8 {
            let encodedPitchTenth = Int16(bitPattern: UInt16(p[4]) | (UInt16(p[5]) << 8))
            #expect(encodedPitchTenth == 1890)
        }

        // Preset requesting 4x zoom in 4K (exceeds Pocket 3 4K 2x ceiling):
        // gimbal moves, zero 0x02/0xB8 sent, returns .partialSuccess with honest ceiling explanation.
        handle.sentFrames.removeAll()
        let overCeiling = ShotRecallPreset(
            name: "Too Tight",
            gimbalFraming: ShotRecallGimbalFraming(yawDeg: 0, pitchDeg: 0),
            zoomFactor: 4.0
        )
        let cappedResult = await session.recallShotPreset(overCeiling)
        if case .partialSuccess = cappedResult.outcome {} else {
            Issue.record("Expected partialSuccess when 4x exceeds Pocket 3 4K 2x cap, got \(cappedResult.outcome)")
        }
        #expect(!handle.hasSentFrame(cmdSet: 0x02, cmdId: 0xB8))
        #expect(session.activeShotPresetID == nil)

        session.disconnect()
    }

    @Test("D-Log2 blocks zoom writes cleanly while gimbal moves, and recenter NACK aborts before zoom")
    @MainActor
    func dLog2BlockAndRecenterNack() async {
        let clock = MutableShotClock()
        let transport = ShotRecallTestTransport()
        let (session, handle) = await makeConnectedDJISession(
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            host: "192.168.8.213",
            transport: transport,
            recording: false,
            now: { clock.now() }
        )

        transport.onFrameByHost["192.168.8.213"]?(
            makeAttitudeFrame(yawTenthDeg: 0, displayPitchTenthDeg: 0, nativePitchTenthDeg: 1800, compact49Byte: false)
        )
        transport.onFrameByHost["192.168.8.213"]?(
            makeColorModePushFrame(.dLog2, model: session.resolvedModel)
        )

        // 1. D-Log2 locks zoom writes: gimbal moves, zero 0x02/0xB8 written, partialSuccess returned.
        let teleShot = ShotRecallPreset(
            name: "Tele Vocal",
            gimbalFraming: ShotRecallGimbalFraming(yawDeg: 20, pitchDeg: 5, nativePitchDeg: 175),
            opticalLensID: "tele-3x",
            zoomFactor: 3.0
        )
        let dLogResult = await session.recallShotPreset(teleShot)
        if case .partialSuccess = dLogResult.outcome {} else {
            Issue.record("Expected partialSuccess under D-Log2, got \(dLogResult.outcome)")
        }
        #expect(handle.sentFrames.count == 1)
        #expect(handle.sentFrames[0].frame.cmdSet == 0x04 && handle.sentFrames[0].frame.cmdId == 0x14)
        #expect(!handle.hasSentFrame(cmdSet: 0x02, cmdId: 0xB8))

        // 2. Switch back to Normal color; force NACK (0xE0) on 0x04/0x4C recenter -> must NOT send zoom.
        transport.onFrameByHost["192.168.8.213"]?(
            makeColorModePushFrame(.normal, model: session.resolvedModel)
        )
        transport.customResponder = { seq, frame, onFrame in
            guard frame.flags == Duml.flagRequest else { return }
            if frame.cmdSet == 0x04 && frame.cmdId == 0x4C {
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: 0x04,
                        receiver: Duml.senderApp,
                        seq: seq,
                        flags: Duml.flagAck80,
                        cmdSet: 0x04,
                        cmdId: 0x4C,
                        payload: [0xE0]
                    ))
                }
            }
        }
        handle.sentFrames.removeAll()
        let recenterShot = ShotRecallPreset(
            name: "Wide Home",
            gimbalFraming: .recenter,
            opticalLensID: "wide-1x",
            zoomFactor: 1.0
        )
        let nackResult = await session.recallShotPreset(recenterShot)
        if case .failed = nackResult.outcome {} else {
            Issue.record("Expected failed on recenter NACK, got \(nackResult.outcome)")
        }
        #expect(handle.sentFrames.count == 1)
        #expect(handle.sentFrames[0].frame.cmdSet == 0x04 && handle.sentFrames[0].frame.cmdId == 0x4C)
        #expect(!handle.hasSentFrame(cmdSet: 0x02, cmdId: 0xB8))
        #expect(session.activeShotPresetID == nil)

        session.disconnect()
    }

    @Test("Serial command gating blocks recall during active start/stop recording command and rejects stale attitude or disconnected links")
    @MainActor
    func serialCommandGatingAndStaleAttitude() async {
        let clock = MutableShotClock()
        let transport = ShotRecallTestTransport()
        let (session, handle) = await makeConnectedDJISession(
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            host: "192.168.8.214",
            transport: transport,
            recording: false,
            now: { clock.now() }
        )

        // 1. Stale attitude (>300ms) rejects timed move with zero wire frames.
        transport.onFrameByHost["192.168.8.214"]?(
            makeAttitudeFrame(yawTenthDeg: 0, displayPitchTenthDeg: 0, nativePitchTenthDeg: 1800)
        )
        clock.advance(milliseconds: 450)
        let timedPreset = ShotRecallPreset(
            name: "Stage Right",
            gimbalFraming: ShotRecallGimbalFraming(yawDeg: 30, pitchDeg: 0, nativePitchDeg: 180),
            opticalLensID: "wide-1x"
        )
        let staleResult = await session.recallShotPreset(timedPreset)
        if case .failed = staleResult.outcome {} else {
            Issue.record("Expected stale attitude failure, got \(staleResult.outcome)")
        }
        #expect(handle.sentFrames.isEmpty)

        // 2. While startRecording() is in flight (isCommandInFlight == true), recallShotPreset returns .blockedBusy with zero wire traffic.
        transport.onFrameByHost["192.168.8.214"]?(
            makeAttitudeFrame(yawTenthDeg: 0, displayPitchTenthDeg: 0, nativePitchTenthDeg: 1800)
        )
        transport.autoAck = false // Hold startRecording() open while awaiting ACK/readback.
        let startTask = Task { @MainActor in
            await session.startRecording()
        }
        // Let startRecording enter in-flight state and transmit 0x02/0x02.
        try? await Task.sleep(for: .milliseconds(25))
        #expect(session.isCommandInFlight)
        let framesBeforeRecall = handle.sentFrames.count

        let busyResult = await session.recallShotPreset(timedPreset)
        if case .blockedBusy = busyResult.outcome {} else {
            Issue.record("Expected blockedBusy during active startRecording, got \(busyResult.outcome)")
        }
        #expect(handle.sentFrames.count == framesBeforeRecall)

        // Confirm recording started, then recall succeeds cleanly while recording!
        if let recEntry = handle.sentFrames.first(where: { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02 }) {
            transport.onFrameByHost["192.168.8.214"]?(Duml.Frame(
                sender: Duml.rxCamera,
                receiver: Duml.senderApp,
                seq: recEntry.seq,
                flags: Duml.flagResponse,
                cmdSet: 0x02,
                cmdId: 0x02,
                payload: [0x00]
            ))
            transport.onFrameByHost["192.168.8.214"]?(makeRecordingFrame(recording: true))
        }
        let startOutcome = await startTask.value
        #expect(startOutcome == .confirmed)

        transport.autoAck = true
        transport.onFrameByHost["192.168.8.214"]?(
            makeAttitudeFrame(yawTenthDeg: 0, displayPitchTenthDeg: 0, nativePitchTenthDeg: 1800)
        )
        let liveRecall = await session.recallShotPreset(timedPreset)
        #expect(liveRecall.isSuccess)
        #expect(session.telemetry.recording.isConfirmedRecording)

        // 3. Disconnected link rejects cleanly without sending anything.
        session.disconnect()
        #expect(session.activeShotPresetID == nil)
        let offlineResult = await session.recallShotPreset(timedPreset)
        if case .blockedDisconnected = offlineResult.outcome {} else {
            Issue.record("Expected blockedDisconnected when offline, got \(offlineResult.outcome)")
        }
    }

    @Test("Non-gimbal cameras reject gimbal commands honestly and multi-lens iPhone supports lens-only shot stops while stopped")
    @MainActor
    func nonGimbalAndPhoneLensOnlyShotRecall() async {
        // 1. Osmo Action 6 (non-gimbal, no zoom) refuses Shot Recall with zero wire traffic.
        let transport = ShotRecallTestTransport()
        let (action6Session, action6Handle) = await makeConnectedDJISession(
            modelName: "Osmo Action 6",
            modelId: 0x0018,
            host: "192.168.8.215",
            transport: transport,
            recording: false
        )
        let gimbalPreset = ShotRecallPreset(
            name: "Wide",
            gimbalFraming: .recenter,
            zoomFactor: 1.0
        )
        let action6Result = await action6Session.recallShotPreset(gimbalPreset)
        if case .blockedUnsupported = action6Result.outcome {} else {
            Issue.record("Expected Action 6 blockedUnsupported, got \(action6Result.outcome)")
        }
        #expect(action6Handle.sentFrames.isEmpty)
        action6Session.disconnect()

        // 2. Multi-lens iPhone Camera Node supports lens-only shot recall while stopped, hides gimbal, and blocks while recording.
        let phoneTransport = ShotRecallMockPhoneTransport(recording: false)
        let phoneCam = KitCamera(
            nickname: "Stage iPhone",
            family: .iPhoneCamera,
            modelName: "iPhone 16 Pro",
            lastKnownHost: "192.168.8.240",
            lastKnownPort: 45678,
            capabilities: [.switchLensOrZoom: .confirmed]
        )
        let phoneSession = PhoneCameraSession(
            camera: phoneCam,
            transport: phoneTransport,
            timing: .init(commandTimeout: .milliseconds(150), keepaliveInterval: .zero)
        )
        await phoneSession.connect(explicitHost: "192.168.8.240", explicitPort: 45678)
        #expect(!phoneSession.shotRecallCapability.supportsGimbalFraming)
        #expect(phoneSession.shotRecallCapability.supportsOpticalLens)

        let telePreset = ShotRecallPreset(name: "Tight 5x", opticalLensID: "tele-5x")
        let phoneOK = await phoneSession.recallShotPreset(telePreset)
        #expect(phoneOK.isSuccess)
        #expect(phoneSession.activeLens == .superTelephoto)
        #expect(phoneSession.activeShotPresetID == telePreset.id)

        // Gimbal-only preset is rejected honestly on iPhone.
        let phoneGimbalOnly = ShotRecallPreset(name: "Pan", gimbalFraming: .recenter)
        let phoneUnsupported = await phoneSession.recallShotPreset(phoneGimbalOnly)
        if case .blockedUnsupported = phoneUnsupported.outcome {} else {
            Issue.record("Expected blockedUnsupported for gimbal-only preset on iPhone, got \(phoneUnsupported.outcome)")
        }

        // While recording, iPhone lens recall is blocked cleanly without interrupting recording.
        phoneTransport.isRecording = true
        let recordingPhone = PhoneCameraSession(
            camera: phoneCam,
            transport: phoneTransport,
            timing: .init(commandTimeout: .milliseconds(150), keepaliveInterval: .zero)
        )
        await recordingPhone.connect(explicitHost: "192.168.8.240", explicitPort: 45678)
        let blockedWhileRec = await recordingPhone.recallShotPreset(telePreset)
        if case .blockedWhileRecording = blockedWhileRec.outcome {} else {
            Issue.record("Expected blockedWhileRecording on rolling iPhone, got \(blockedWhileRec.outcome)")
        }

        phoneSession.disconnect()
        recordingPhone.disconnect()
    }

    @Test("Codex review regressions: live native pitch rebasing, Save Current freshness, 650/651 precision, discrete SlowMo zoom, firmware clamp, mid-recenter D-Log2, and phone disconnect token")
    @MainActor
    func codexAdversarialRegressions() async throws {
        let clock = MutableShotClock()
        let transport = ShotRecallTestTransport()
        let (session, handle) = await makeConnectedDJISession(
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            host: "192.168.8.216",
            transport: transport,
            recording: false,
            now: { clock.now() }
        )

        // 1. Save Current returns nil before attitude arrives and when attitude goes stale (never invents 0°, 0°, 1x).
        #expect(session.captureCurrentShotPreset(name: "Wide") == nil)
        transport.onFrameByHost["192.168.8.216"]?(
            makeAttitudeFrame(yawTenthDeg: 100, displayPitchTenthDeg: 0, nativePitchTenthDeg: 1600)
        )
        #expect(session.captureCurrentShotPreset(name: "Wide") != nil)
        clock.advance(milliseconds: 400)
        #expect(session.captureCurrentShotPreset(name: "Wide") == nil)

        // 2. Saved nativePitchDeg (170°) is rebased from live pose (liveDisplayPitch=0°, liveNative=160°)
        // so target pitchDeg=+10° sends 160° - (10° - 0°) = 150° (1500 tenths), NOT stale 170°!
        transport.onFrameByHost["192.168.8.216"]?(
            makeAttitudeFrame(yawTenthDeg: 0, displayPitchTenthDeg: 0, nativePitchTenthDeg: 1600)
        )
        let rebasedPreset = ShotRecallPreset(
            name: "Tilted Handle",
            gimbalFraming: ShotRecallGimbalFraming(yawDeg: 15, pitchDeg: 10, nativePitchDeg: 170)
        )
        #expect((await session.recallShotPreset(rebasedPreset)).isSuccess)
        if let frame = handle.sentFrames.first(where: { $0.frame.cmdSet == 0x04 && $0.frame.cmdId == 0x14 })?.frame,
           frame.payload.count == 8
        {
            let pitchTenth = Int16(bitPattern: UInt16(frame.payload[4]) | (UInt16(frame.payload[5]) << 8))
            #expect(pitchTenth == 1500)
        } else {
            Issue.record("Expected timed gimbal frame")
        }

        // 3. Preserve zoom precision at physical lens handoff: lens position 650 (~2.99539x, wide sensor)
        // must NOT round up to 3.0x (position 651, telephoto sensor)!
        let exact650Factor = CamFov.factor(lens: 650)
        let precisionPreset = ShotRecallPreset(name: "Edge 650", zoomFactor: exact650Factor)
        let roundTripped = try JSONDecoder().decode(
            ShotRecallPreset.self,
            from: JSONEncoder().encode(precisionPreset)
        )
        #expect(CamFov.lensPosition(for: roundTripped.zoomFactor!) == 650)
        #expect(session.opticalLensProfile.activeLens(forZoomFactor: roundTripped.zoomFactor!)?.id == "wide-1x")

        // 4. Discrete Slow-Mo zoom restriction on Pocket 4 Pro (`[1x, 3x]`): 2x is rejected with zero wire traffic!
        transport.onFrameByHost["192.168.8.216"]?(makeRecordingFrame(recording: false, shootingMode: ShootingMode.slowMo.rawValue))
        handle.sentFrames.removeAll()
        let illegal2x = ShotRecallPreset(name: "SlowMo 2x", zoomFactor: 2.0)
        let slowMoBlocked = await session.recallShotPreset(illegal2x)
        if case .failed = slowMoBlocked.outcome {} else {
            Issue.record("Expected Slow-Mo 2x to be rejected, got \(slowMoBlocked.outcome)")
        }
        #expect(handle.sentFrames.isEmpty)

        // Restore Video mode (`0x01`).
        transport.onFrameByHost["192.168.8.216"]?(makeRecordingFrame(recording: false, shootingMode: 0x01))

        // 5. Clamped zoom (asking 18x, older firmware ACKs and reports 12x) must NOT mark preset active!
        let lens12x = CamFov.lensPosition(for: 12.0)
        var lensState12x = [UInt8](repeating: 0, count: 16)
        lensState12x[14] = UInt8(lens12x & 0xFF)
        lensState12x[15] = UInt8(lens12x >> 8)
        transport.customResponder = { seq, frame, onFrame in
            guard frame.flags == Duml.flagRequest, frame.cmdSet == 0x02, frame.cmdId == 0xB8 else { return }
            Task { @MainActor in
                onFrame(makeSubscribePushFrame(key: "cam_lens_state", value: lensState12x))
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp,
                    seq: seq, flags: Duml.flagResponse,
                    cmdSet: 0x02, cmdId: 0xB8, payload: [0x00]
                ))
            }
        }
        let shot18x = ShotRecallPreset(name: "Max 18x", opticalLensID: "tele-3x", zoomFactor: 18.0)
        let clamped18x = await session.recallShotPreset(shot18x)
        if case .failed = clamped18x.outcome {} else {
            Issue.record("Expected clamped 18x -> 12x to fail, got \(clamped18x.outcome)")
        }
        #expect(session.activeShotPresetID == nil)

        // 6. Camera enters D-Log2 WHILE awaiting recenter ACK -> Stage 2 rechecks and refuses to transmit 0x02/0xB8!
        handle.sentFrames.removeAll()
        let model = session.resolvedModel
        transport.customResponder = { seq, frame, onFrame in
            guard frame.flags == Duml.flagRequest, frame.cmdSet == 0x04, frame.cmdId == 0x4C else { return }
            Task { @MainActor in
                // Camera transitions into D-Log2 before sending recenter ACK.
                onFrame(makeColorModePushFrame(.dLog2, model: model))
                onFrame(Duml.Frame(
                    sender: 0x04, receiver: Duml.senderApp,
                    seq: seq, flags: Duml.flagAck80,
                    cmdSet: 0x04, cmdId: 0x4C, payload: [0x00]
                ))
            }
        }
        let recenterAndTele = ShotRecallPreset(name: "Home 3x", gimbalFraming: .recenter, opticalLensID: "tele-3x")
        let midRecenterDLog = await session.recallShotPreset(recenterAndTele)
        if case .partialSuccess = midRecenterDLog.outcome {} else {
            Issue.record("Expected partialSuccess when D-Log2 activates during recenter ACK, got \(midRecenterDLog.outcome)")
        }
        #expect(!handle.hasSentFrame(cmdSet: 0x02, cmdId: 0xB8))
        #expect(session.activeShotPresetID == nil)

        session.disconnect()

        // 7. Phone disconnect mid-selectLens discards stale recall result instead of mutating cleared session state.
        let phoneTransport = ShotRecallMockPhoneTransport(recording: false)
        let phoneCam = KitCamera(
            nickname: "Drop iPhone",
            family: .iPhoneCamera,
            modelName: "iPhone 16 Pro",
            lastKnownHost: "192.168.8.240",
            lastKnownPort: 45678,
            capabilities: [.switchLensOrZoom: .confirmed]
        )
        let phoneSession = PhoneCameraSession(
            camera: phoneCam,
            transport: phoneTransport,
            timing: .init(commandTimeout: .milliseconds(250), keepaliveInterval: .zero)
        )
        await phoneSession.connect(explicitHost: "192.168.8.240", explicitPort: 45678)
        // Hold selectLens reply open and disconnect while in flight.
        phoneTransport.connection.onCommand = { _ in }
        let phonePreset = ShotRecallPreset(name: "Tele", opticalLensID: "tele-5x")
        let recallTask = Task { @MainActor in
            await phoneSession.recallShotPreset(phonePreset)
        }
        try? await Task.sleep(for: .milliseconds(20))
        phoneSession.disconnect()
        _ = await recallTask.value
        #expect(phoneSession.lastShotRecallResult == nil)
        #expect(phoneSession.activeShotPresetID == nil)
        #expect(phoneSession.pendingShotPresetID == nil)
        #expect(phoneSession.lastError == nil)
    }

    @Test("Second-pass Codex regressions: FPV mode gate, unclamped out-of-range yaw, zoom lock during recenter, 650 SlowMo precision, and phone live lens status clearing")
    @MainActor
    func secondPassCodexRegressions() async {
        let clock = MutableShotClock()
        let transport = ShotRecallTestTransport()
        let (session, handle) = await makeConnectedDJISession(
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            host: "192.168.8.217",
            transport: transport,
            recording: false,
            now: { clock.now() }
        )

        // 1. Pocket 4 Pro usable pan reach is -62°...+218°:
        //    - Live yaw -50° IS valid on Pocket 4 Pro, yet panning -50° -> +131° (181° >= 180°) fails cross-stop guard.
        //    - Out-of-range live yaw (-65° below -62°, or raw -140° = +220° above +218°) fails closed.
        //    - Target yaw +222° (> +218° Pocket 4 Pro soft-hang boundary) fails closed with zero wire traffic.
        transport.onFrameByHost["192.168.8.217"]?(
            makeAttitudeFrame(yawTenthDeg: -500, displayPitchTenthDeg: 0, nativePitchTenthDeg: 1800)
        )
        #expect(session.currentGimbalFramingSnapshot?.yawDeg == -50.0)
        let target131 = ShotRecallPreset(
            name: "Far Right",
            gimbalFraming: ShotRecallGimbalFraming(yawDeg: 131, pitchDeg: 0)
        )
        let crossStopResult = await session.recallShotPreset(target131)
        if case .failed = crossStopResult.outcome {} else {
            Issue.record("Expected 181° cross-stop pan (-50° -> +131°) to fail, got \(crossStopResult.outcome)")
        }
        #expect(handle.sentFrames.isEmpty)

        // Out-of-range live yaw (-65°) fails closed on Pocket 4 Pro.
        transport.onFrameByHost["192.168.8.217"]?(
            makeAttitudeFrame(yawTenthDeg: -650, displayPitchTenthDeg: 0, nativePitchTenthDeg: 1800)
        )
        #expect(session.currentGimbalFramingSnapshot == nil)
        let outOfRangeResult = await session.recallShotPreset(ShotRecallPreset(
            name: "Front",
            gimbalFraming: ShotRecallGimbalFraming(yawDeg: 0, pitchDeg: 0)
        ))
        if case .failed = outOfRangeResult.outcome {} else {
            Issue.record("Expected out-of-range Pocket 4 Pro live yaw (-65°) to fail, got \(outOfRangeResult.outcome)")
        }
        #expect(handle.sentFrames.isEmpty)

        // Target yaw +222° exceeds Pocket 4 Pro's +218° soft-hang boundary -> must fail closed with zero wire traffic!
        transport.onFrameByHost["192.168.8.217"]?(
            makeAttitudeFrame(yawTenthDeg: 1800, displayPitchTenthDeg: 0, nativePitchTenthDeg: 1800)
        )
        let over218Preset = ShotRecallPreset(
            name: "Past 218",
            gimbalFraming: ShotRecallGimbalFraming(yawDeg: 222, pitchDeg: 0)
        )
        let over218Result = await session.recallShotPreset(over218Preset)
        if case .failed = over218Result.outcome {} else {
            Issue.record("Expected Pocket 4 Pro target +222° to fail closed past +218°, got \(over218Result.outcome)")
        }
        #expect(handle.sentFrames.isEmpty)

        // Valid Pocket 4 Pro negative reach (-55° inside -62°...+218°) succeeds cleanly!
        transport.onFrameByHost["192.168.8.217"]?(
            makeAttitudeFrame(yawTenthDeg: 0, displayPitchTenthDeg: 0, nativePitchTenthDeg: 1800)
        )
        let p4pNeg55 = ShotRecallPreset(
            name: "Left -55",
            gimbalFraming: ShotRecallGimbalFraming(yawDeg: -55, pitchDeg: 0)
        )
        let neg55Result = await session.recallShotPreset(p4pNeg55)
        #expect(neg55Result.isSuccess)
        if let frame = handle.sentFrames.first(where: { $0.frame.cmdSet == 0x04 && $0.frame.cmdId == 0x14 })?.frame,
           frame.payload.count == 8
        {
            let yawTenths = Int16(bitPattern: UInt16(frame.payload[0]) | (UInt16(frame.payload[1]) << 8))
            #expect(yawTenths == -550)
        } else {
            Issue.record("Expected timed gimbal frame for Pocket 4 Pro -55°")
        }

        // 2. FPV gimbal mode blocks timed absolute recall (OpenPocketCine#638) while allowing hardware recenter!
        transport.onFrameByHost["192.168.8.217"]?(
            makeAttitudeFrame(yawTenthDeg: 0, displayPitchTenthDeg: 0, nativePitchTenthDeg: 1800)
        )
        #expect(await session.controls.setGimbalMode(.fpv) == .acceptedAwaitingReadback)
        #expect(session.requestedControlState.gimbalMode == .fpv)
        handle.sentFrames.removeAll()
        let fpvTimed = ShotRecallPreset(
            name: "Center",
            gimbalFraming: ShotRecallGimbalFraming(yawDeg: 10, pitchDeg: 0)
        )
        let fpvBlocked = await session.recallShotPreset(fpvTimed)
        if case .failed = fpvBlocked.outcome {} else {
            Issue.record("Expected FPV mode to block timed recall, got \(fpvBlocked.outcome)")
        }
        #expect(handle.sentFrames.isEmpty)
        let fpvRecenter = ShotRecallPreset(name: "Home", gimbalFraming: .recenter)
        #expect((await session.recallShotPreset(fpvRecenter)).isSuccess)
        #expect(await session.controls.setGimbalMode(.follow) == .acceptedAwaitingReadback)
        // Fresh 50-byte attitude heartbeat confirming Follow mode clears requestedControlState.gimbalMode.
        transport.onFrameByHost["192.168.8.217"]?(
            makeAttitudeFrame(yawTenthDeg: 0, displayPitchTenthDeg: 0, nativePitchTenthDeg: 1800)
        )
        #expect(session.controlState.gimbalMode == .follow)
        #expect(session.requestedControlState.gimbalMode == nil)

        // 3. Pocket 4 Pro lens position 650 (~2.99539x, wide sensor) MUST fail Slow-Mo discrete [1x, 3x] check!
        transport.onFrameByHost["192.168.8.217"]?(makeRecordingFrame(recording: false, shootingMode: ShootingMode.slowMo.rawValue))
        handle.sentFrames.removeAll()
        let edge650 = ShotRecallPreset(name: "Wide Edge", zoomFactor: CamFov.factor(lens: 650))
        let slowMoEdgeBlocked = await session.recallShotPreset(edge650)
        if case .failed = slowMoEdgeBlocked.outcome {} else {
            Issue.record("Expected lens 650 to fail Slow-Mo discrete [1x, 3x] stop check, got \(slowMoEdgeBlocked.outcome)")
        }
        #expect(handle.sentFrames.isEmpty)
        transport.onFrameByHost["192.168.8.217"]?(makeRecordingFrame(recording: false, shootingMode: 0x01))

        // 4. Manual setZoom / selectOpticalLens are blocked while shot recall awaits recenter ACK!
        var releaseRecenterAck: (@MainActor () -> Void)?
        transport.customResponder = { seq, frame, onFrame in
            guard frame.flags == Duml.flagRequest else { return }
            if frame.cmdSet == 0x04 && frame.cmdId == 0x4C {
                releaseRecenterAck = {
                    onFrame(Duml.Frame(
                        sender: 0x04, receiver: Duml.senderApp,
                        seq: seq, flags: Duml.flagAck80,
                        cmdSet: 0x04, cmdId: 0x4C, payload: [0x00]
                    ))
                }
            } else if frame.cmdSet == 0x02 && frame.cmdId == 0xB8 {
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp,
                        seq: seq, flags: Duml.flagResponse,
                        cmdSet: 0x02, cmdId: 0xB8, payload: [0x00]
                    ))
                }
            }
        }
        let recenterTele = ShotRecallPreset(name: "Home 3x", gimbalFraming: .recenter, opticalLensID: "tele-3x")
        let recallTask = Task { @MainActor in
            await session.recallShotPreset(recenterTele)
        }
        try? await Task.sleep(for: .milliseconds(20))
        #expect(session.pendingShotPresetID == recenterTele.id)
        #expect(await session.setZoom(factor: 6.0) == false)
        #expect(await session.selectOpticalLens(.wide1x) == false)
        releaseRecenterAck?()
        let recallOutcome = await recallTask.value
        #expect(recallOutcome.isSuccess)
        session.disconnect()

        // 5. Phone live lens status change from the device clears activeShotPresetID!
        let phoneTransport = ShotRecallMockPhoneTransport(recording: false)
        let phoneCam = KitCamera(
            nickname: "Live iPhone",
            family: .iPhoneCamera,
            modelName: "iPhone 16 Pro",
            lastKnownHost: "192.168.8.240",
            lastKnownPort: 45678,
            capabilities: [.switchLensOrZoom: .confirmed]
        )
        var pushPhoneData: (@MainActor (Data) -> Void)?
        let customPhoneTransport = CapturingPhoneTransport(base: phoneTransport) { push in
            pushPhoneData = push
        }
        let phoneSession = PhoneCameraSession(
            camera: phoneCam,
            transport: customPhoneTransport,
            timing: .init(commandTimeout: .milliseconds(150), keepaliveInterval: .zero)
        )
        await phoneSession.connect(explicitHost: "192.168.8.240", explicitPort: 45678)
        let teleShot = ShotRecallPreset(name: "Tele 5x", opticalLensID: "tele-5x")
        #expect((await phoneSession.recallShotPreset(teleShot)).isSuccess)
        #expect(phoneSession.activeShotPresetID == teleShot.id)

        // Device locally switches back to Wide and pushes status -> must clear activeShotPresetID!
        phoneTransport.activeLens = .wide
        if let encoded = try? PhoneCameraFrameCodec.encodeEvent(.status(phoneTransport.currentStatus())) {
            pushPhoneData?(encoded)
        }
        #expect(phoneSession.activeLens == .wide)
        #expect(phoneSession.activeShotPresetID == nil)
        phoneSession.disconnect()
    }
}

@MainActor
private final class CapturingPhoneTransport: PhoneCameraTransport {
    let base: ShotRecallMockPhoneTransport
    let onCaptureDataCallback: @MainActor (@escaping @MainActor (Data) -> Void) -> Void

    init(
        base: ShotRecallMockPhoneTransport,
        onCaptureDataCallback: @escaping @MainActor (@escaping @MainActor (Data) -> Void) -> Void
    ) {
        self.base = base
        self.onCaptureDataCallback = onCaptureDataCallback
    }

    func browseBonjour() -> AsyncStream<PhoneCameraDiscoveryEvent> { base.browseBonjour() }
    func stopBonjourBrowse() { base.stopBonjourBrowse() }

    func connect(
        host: String,
        port: UInt16,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        onCaptureDataCallback(onData)
        return try await base.connect(host: host, port: port, onData: onData, onDisconnect: onDisconnect)
    }

    func connect(
        bonjourServiceName: String,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        onCaptureDataCallback(onData)
        return try await base.connect(bonjourServiceName: bonjourServiceName, onData: onData, onDisconnect: onDisconnect)
    }
}
