import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

@MainActor
private final class ControlsTestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var nextSeq: UInt16 = 0xC100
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
}

@MainActor
private final class ControlsTestTransport: DJIStationTransport {
    var handlesByHost: [String: ControlsTestHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var customResponder: (@MainActor (UInt16, Duml.Frame, @escaping @MainActor (Duml.Frame) -> Void) -> Void)?
    var autoAck = true
    var trackingPollLocked = false
    var audioDspBlob: [UInt8] = {
        // Default 27-byte Pocket 3 / Pocket 4 Pro Audio DSP blob with distinct trailing byte @26.
        var b = [UInt8](repeating: 0x00, count: 27)
        b[0] = 0x11
        b[1] = 0x22
        b[2] = WindNoiseReduction.off.rawValue
        b[25] = 0x99
        b[26] = 0xAA
        return b
    }()

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = ControlsTestHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { [weak self] seq, frame in
            guard let self else { return }
            if let custom = self.customResponder {
                custom(seq, frame, onFrame)
                return
            }
            guard self.autoAck, frame.flags == Duml.flagRequest else { return }
            // Ignore GetVersion 0x00/0x00 in auto-ack responder.
            guard frame.cmdSet == 0x02 || frame.cmdSet == 0x04 else { return }
            let replyFlags: UInt8 = frame.cmdSet == 0x04 ? Duml.flagAck80 : Duml.flagResponse
            let replySender: UInt8 = frame.cmdSet == 0x04 ? 0x04 : Duml.rxCamera
            let replyPayload: [UInt8]
            if frame.cmdSet == 0x02 && frame.cmdId == 0xA0 {
                replyPayload = [0x00] + self.audioDspBlob
            } else if frame.cmdSet == 0x02 && frame.cmdId == 0xA5 {
                replyPayload = self.trackingPollLocked ? [0x00, 0x01, 0x00, 0x00] : [0x00, 0x00, 0x00, 0x00]
            } else if frame.cmdSet == 0x04 && frame.cmdId == 0x50 && frame.payload == [0x01, 0x04, 0x05] {
                replyPayload = [0x00, 0x01, 0x04, 0x01, 0x00, 0x05, 0x01, GimbalSpeed.defaultSpeed.rawValue]
            } else if frame.cmdSet == 0x02 && frame.cmdId == 0x8E && frame.payload.first == 0x00 {
                // Param GET reply
                let pidLo = frame.payload.count > 2 ? frame.payload[2] : 0
                let pidHi = frame.payload.count > 3 ? frame.payload[3] : 0
                let pid = UInt16(pidLo) | (UInt16(pidHi) << 8)
                switch pid {
                case CameraParam.fov.rawValue:
                    replyPayload = [0x00, 0x00, 0x01, pidLo, pidHi, 0x01, FovSetting.naturalWide.rawValue]
                case CameraParam.audioChannel.rawValue:
                    replyPayload = [0x00, 0x00, 0x01, pidLo, pidHi, 0x01, AudioChannel.stereo.rawValue]
                case CameraParam.vocalBoost.rawValue:
                    replyPayload = [0x00, 0x00, 0x01, pidLo, pidHi, 0x01, VocalBoost.off.rawValue]
                case CameraParam.isoLimit.rawValue:
                    replyPayload = [0x00, 0x00, 0x01, pidLo, pidHi, 0x01, IsoLimit.max1600.rawValue]
                case CameraParam.focusTrack.rawValue:
                    replyPayload = [0x00, 0x00, 0x01, pidLo, pidHi, 0x02, 0x01, FocusTrackMode.default.rawValue]
                default:
                    replyPayload = [0x00]
                }
            } else {
                replyPayload = [0x00]
            }
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: replySender,
                    receiver: Duml.senderApp,
                    seq: seq,
                    flags: replyFlags,
                    cmdSet: frame.cmdSet,
                    cmdId: frame.cmdId,
                    payload: replyPayload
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

private func makeRecordingStatusFrame(recording: Bool, shootingMode: UInt8 = 0x01) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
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

private func makeGimbalAttitudeFrame(
    nativePitchTenthDeg: Int16,
    yawTenthDeg: Int16 = 0,
    compact49Byte: Bool = false,
    modeFamily: GimbalModeFamily = .follow
) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: compact49Byte ? 49 : 50)
    let pBits = UInt16(bitPattern: nativePitchTenthDeg)
    payload[0] = UInt8(pBits & 0xFF)
    payload[1] = UInt8(pBits >> 8)
    let yBits = UInt16(bitPattern: yawTenthDeg)
    payload[4] = UInt8(yBits & 0xFF)
    payload[5] = UInt8(yBits >> 8)
    if !compact49Byte {
        payload[6] = modeFamily.rawValue << 6
    }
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

private func makeGimbalFaceFrame(selfie: Bool) -> Duml.Frame {
    Duml.Frame(
        sender: 0x04,
        receiver: Duml.senderApp,
        seq: 6,
        flags: 0x00,
        cmdSet: 0x04,
        cmdId: 0x27,
        payload: [0x00, 0x00, selfie ? 0x40 : 0x00]
    )
}

private func makeLiveTrackingPushFrame(centerX: Float, centerY: Float, width: Float, height: Float) -> Duml.Frame {
    func f32LE(_ v: Float) -> [UInt8] {
        var le = v.bitPattern.littleEndian
        return withUnsafeBytes(of: &le) { Array($0) }
    }
    let payload: [UInt8] = [0, 0, 0, 0, 0, 0xA0, 0x41]
        + f32LE(centerX) + f32LE(centerY) + f32LE(width) + f32LE(height)
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 7,
        flags: 0x00,
        cmdSet: 0x02,
        cmdId: 0x89,
        payload: payload
    )
}

private func makeSubscribePushFrame(key: String, value: [UInt8], seq: UInt16 = 20) -> Duml.Frame {
    Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: seq,
        flags: 0x00,
        cmdSet: 0x00,
        cmdId: 0x99,
        payload: SubscribePush.pack(name: key, value: value)
    )
}

private func makeExpoParamPushFrame(
    expoMode: ExpoMode,
    shutterDenom: Int = 100,
    isoIndex: IsoIndex = .iso400,
    evComp: EvComp = .zero,
    isoValue: Int = 400
) -> Duml.Frame {
    var value = [UInt8](repeating: 0, count: 24)
    let shutterRaw = UInt16(shutterDenom) | 0x8000
    value[2] = UInt8(shutterRaw & 0xFF)
    value[3] = UInt8(shutterRaw >> 8)
    value[5] = isoIndex.rawValue
    value[6] = evComp.rawValue
    value[7] = expoMode.rawValue
    let iso16 = UInt16(isoValue)
    value[16] = UInt8(iso16 & 0xFF)
    value[17] = UInt8(iso16 >> 8)
    if expoMode == .auto {
        value[20] = UInt8(shutterRaw & 0xFF)
        value[21] = UInt8(shutterRaw >> 8)
        value[22] = 0x00
    }
    return makeSubscribePushFrame(key: "cam_expo_param", value: value)
}

private func makeImageEffectWBPushFrame(_ wb: WhiteBalance, colorMode: ColorMode = .normal, model: CameraModel? = nil) -> Duml.Frame {
    var value = [UInt8](repeating: 0, count: 9)
    value[2] = colorMode.wireByte(for: model)
    value[4] = wb.mode.rawValue
    if wb.mode == .custom {
        let hundreds = UInt16(max(wb.kelvin, 0) / 100)
        value[5] = UInt8(hundreds & 0xFF)
        value[6] = UInt8(hundreds >> 8)
    }
    let tintBits = UInt16(bitPattern: Int16(clamping: wb.tint))
    value[7] = UInt8(tintBits & 0xFF)
    value[8] = UInt8(tintBits >> 8)
    return makeSubscribePushFrame(key: "cam_image_effect", value: value)
}

private func makeLensStateFocusPushFrame(mode: OpenCineCameraVocabulary.FocusMode, x: Float = 0.5, y: Float = 0.5) -> Duml.Frame {
    func f32LE(_ v: Float) -> [UInt8] {
        var le = v.bitPattern.littleEndian
        return withUnsafeBytes(of: &le) { Array($0) }
    }
    let modeByte: UInt8 = mode == .single ? 0x01 : 0x02
    let value: [UInt8] = [modeByte] + f32LE(x) + f32LE(y)
    return makeSubscribePushFrame(key: "cam_lens_state", value: value)
}

private func makeApertureStatePushFrame(_ strategy: ApertureStrategy) -> Duml.Frame {
    makeSubscribePushFrame(key: ApertureStrategy.stateKey, value: [0x01, 0x00, 0x00, strategy.rawValue])
}

private final class MutableDateClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.current = start
    }

    func now() -> Date { lock.withLock { current } }
    func advance(seconds delta: TimeInterval) { lock.withLock { current = current.addingTimeInterval(delta) } }
}

private final class MutableMonotonicClock: @unchecked Sendable {
    private let lock = NSLock()
    private var milliseconds: Int64 = 10_000

    func now() -> MonotonicInstant { lock.withLock { MonotonicInstant(.milliseconds(milliseconds)) } }
    func advance(milliseconds delta: Int64) { lock.withLock { milliseconds += delta } }
}

@MainActor
private func makeConnectedSession(
    modelName: String,
    modelId: Int,
    host: String = "192.168.8.201",
    transport: ControlsTestTransport,
    recording: Bool? = false,
    replyTimeout: Duration = .milliseconds(80),
    nudgeDuration: Duration = .milliseconds(10),
    trackingAcquireTimeout: Duration = .milliseconds(60),
    trackingPollInterval: Duration = .milliseconds(15),
    now: @escaping @Sendable () -> MonotonicInstant = MonotonicInstant.now,
    dateNow: @escaping @Sendable () -> Date = Date.init
) async -> (DJIStationSession, ControlsTestHandle) {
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
            retransmitDelay: .zero,
            keepaliveInterval: .zero,
            controlReplyTimeout: replyTimeout,
            gimbalNudgeDuration: nudgeDuration,
            trackingAcquireTimeout: trackingAcquireTimeout,
            trackingPollInterval: trackingPollInterval
        ),
        now: now,
        dateNow: dateNow
    )
    await session.connect(explicitHost: host, allowBLEFallback: false)
    if let recording {
        transport.onFrameByHost[host]?(makeRecordingStatusFrame(recording: recording))
    }
    let handle = transport.handlesByHost[host]!
    // Clear initial GetVersion frame so assertions inspect only test-triggered frames.
    handle.sentFrames.removeAll()
    return (session, handle)
}

@Suite("DJI Camera Controls & Capability Gating", .serialized)
struct DJICameraControlsTests {

    @Test("Per-model capability gating matches OpenCine profiles across Pocket 4 Pro, Pocket 3, Nano, Action 6, and drones")
    func perModelCapabilityMatrix() {
        let p4p = DJICameraControlCapabilities.make(for: CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro"))
        #expect(p4p.isSupportedBody)
        #expect(p4p.supportsExposureMode)
        #expect(p4p.supportsISOCeiling)
        #expect(p4p.isoAutoRangeFloor == 100)
        #expect(!p4p.supportsApertureStrategy)
        #expect(p4p.supportsWhiteBalance)
        #expect(p4p.supportsFocusMode)
        #expect(p4p.supportsTapFocus)
        #expect(p4p.supportsSubjectTracking)
        #expect(p4p.supportsFOV)
        #expect(p4p.supportsAudioChannel)
        #expect(p4p.supportsVocalBoost)
        #expect(p4p.supportsWindNoiseReduction)
        #expect(p4p.supportsDirectionalAudio)
        #expect(p4p.supportsGimbal)

        let p3 = DJICameraControlCapabilities.make(for: CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3"))
        #expect(p3.isSupportedBody)
        #expect(p3.isoAutoRangeFloor == 50)
        #expect(!p3.supportsApertureStrategy)
        #expect(p3.supportsFocusMode)
        #expect(p3.supportsTapFocus)
        #expect(p3.supportsSubjectTracking)
        #expect(p3.supportsDirectionalAudio)
        #expect(p3.supportsGimbal)

        let nano = DJICameraControlCapabilities.make(for: CameraModel.resolve(modelId: 0x0019, name: "Osmo Nano"))
        #expect(nano.isSupportedBody)
        #expect(nano.supportsExposureMode)
        #expect(nano.supportsEVCompensation)
        #expect(nano.supportsWhiteBalance)
        #expect(nano.supportsISOCeiling)
        #expect(nano.supportsFOV)
        #expect(nano.supportsAudioChannel)
        #expect(nano.supportsVocalBoost)
        #expect(nano.supportsWindNoiseReduction)
        #expect(!nano.supportsApertureStrategy)
        #expect(!nano.supportsFocusMode)
        #expect(!nano.supportsTapFocus)
        #expect(!nano.supportsSubjectTracking)
        #expect(!nano.supportsDirectionalAudio)
        #expect(!nano.supportsGimbal)

        let action6 = DJICameraControlCapabilities.make(for: CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6"))
        #expect(action6.isSupportedBody)
        #expect(action6.supportsApertureStrategy)
        #expect(action6.supportsExposureMode)
        #expect(action6.supportsEVCompensation)
        #expect(action6.supportsWhiteBalance)
        #expect(!action6.supportsFocusMode)
        #expect(!action6.supportsTapFocus)
        #expect(!action6.supportsSubjectTracking)
        #expect(!action6.supportsDirectionalAudio)
        #expect(!action6.supportsGimbal)

        let drone = DJICameraControlCapabilities.make(for: CameraModel.resolve(modelId: 0x0070, name: "Mavic 3"))
        #expect(!drone.isSupportedBody)
        #expect(!drone.supportsGimbal)
        #expect(!drone.supportsExposureMode)
        #expect(!drone.supportsApertureStrategy)
    }

    @Test("Unsupported controls are strictly blocked without wire traffic on Nano, Action 6, and Pocket")
    @MainActor
    func unsupportedControlsBlockedBeforeWire() async {
        let transport = ControlsTestTransport()

        // Osmo Nano: no gimbal, no focus/tap-focus/tracking, no aperture, no directional audio.
        let (nano, nanoHandle) = await makeConnectedSession(
            modelName: "Osmo Nano", modelId: 0x0019, host: "192.168.8.210", transport: transport, recording: false
        )
        if case .blockedUnsupported = await nano.controls.recenterGimbal() {} else { Issue.record("Expected unsupported") }
        if case .blockedUnsupported = await nano.controls.flipGimbal() {} else { Issue.record("Expected unsupported") }
        if case .blockedUnsupported = await nano.controls.setGimbalMode(.fpv) {} else { Issue.record("Expected unsupported") }
        if case .blockedUnsupported = await nano.controls.setGimbalSpeed(.fast) {} else { Issue.record("Expected unsupported") }
        if case .blockedUnsupported = await nano.controls.nudgeGimbal(direction: .left) {} else { Issue.record("Expected unsupported") }
        if case .blockedUnsupported = await nano.controls.setFocusMode(.single) {} else { Issue.record("Expected unsupported") }
        if case .blockedUnsupported = await nano.controls.tapToFocus(x: 0.5, y: 0.5) {} else { Issue.record("Expected unsupported") }
        if case .blockedUnsupported = await nano.controls.trackCenterSubject() {} else { Issue.record("Expected unsupported") }
        if case .blockedUnsupported = await nano.controls.setApertureStrategy(.f28) {} else { Issue.record("Expected unsupported") }
        if case .blockedUnsupported = await nano.controls.setDirectionalAudio(.front) {} else { Issue.record("Expected unsupported") }
        #expect(nanoHandle.sentFrames.isEmpty)

        // Osmo Action 6: aperture succeeds (0x02/0x8E pid 0x0044), gimbal & focus blocked.
        let (action6, actionHandle) = await makeConnectedSession(
            modelName: "Osmo Action 6", modelId: 0x0018, host: "192.168.8.211", transport: transport, recording: false
        )
        if case .blockedUnsupported = await action6.controls.recenterGimbal() {} else { Issue.record("Expected unsupported") }
        if case .blockedUnsupported = await action6.controls.tapToFocus(x: 0.5, y: 0.5) {} else { Issue.record("Expected unsupported") }
        #expect(actionHandle.sentFrames.isEmpty)

        let apertureOutcome = await action6.controls.setApertureStrategy(.f28)
        #expect(apertureOutcome == .acceptedAwaitingReadback)
        #expect(action6.requestedControlState.apertureStrategy == .f28)
        // 0x00 ACK alone must NOT overwrite camera-reported apertureStrategy before readback.
        #expect(action6.controlState.apertureStrategy == nil)
        transport.onFrameByHost["192.168.8.211"]?(makeApertureStatePushFrame(.f28))
        #expect(action6.controlState.apertureStrategy == .f28)
        #expect(action6.requestedControlState.apertureStrategy == nil)
        #expect(actionHandle.sentFrames.count == 1)
        #expect(actionHandle.sentFrames[0].frame.cmdSet == 0x02)
        #expect(actionHandle.sentFrames[0].frame.cmdId == 0x8E)
        #expect(actionHandle.sentFrames[0].frame.payload == [0x01, 0x01, 0x44, 0x00, 0x01, ApertureStrategy.f28.rawValue])

        // Pocket 4 Pro: aperture blocked (only Action 6 has variable iris).
        let (p4p, p4pHandle) = await makeConnectedSession(
            modelName: "Osmo Pocket 4 Pro", modelId: 0x0022, host: "192.168.8.212", transport: transport, recording: false
        )
        if case .blockedUnsupported = await p4p.controls.setApertureStrategy(.auto) {} else { Issue.record("Expected unsupported") }
        #expect(p4pHandle.sentFrames.isEmpty)

        nano.disconnect()
        action6.disconnect()
        p4p.disconnect()
    }

    @Test("Pre-roll controls are strictly blocked when recording is .unknown or .recording, while live-safe controls work during recording without stopping it")
    @MainActor
    func preRollGuardsVsLiveSafeDuringRecording() async {
        let transport = ControlsTestTransport()
        let (session, handle) = await makeConnectedSession(
            modelName: "Osmo Pocket 4 Pro", modelId: 0x0022, host: "192.168.8.220", transport: transport, recording: nil
        )

        // 1. Recording state == .unknown -> every pre-roll control must refuse with zero wire traffic.
        #expect(session.telemetry.recording == .unknown)
        #expect(!session.controls.isAllowed(safety: .preRollOnly))
        if case .blockedRecordingStateUnknown = await session.controls.setExposureMode(.manual) {} else { Issue.record("Expected unknown block") }
        if case .blockedRecordingStateUnknown = await session.controls.setISOCeiling(.max3200) {} else { Issue.record("Expected unknown block") }
        if case .blockedRecordingStateUnknown = await session.controls.setFocusMode(.single) {} else { Issue.record("Expected unknown block") }
        if case .blockedRecordingStateUnknown = await session.controls.setFOV(.naturalWide) {} else { Issue.record("Expected unknown block") }
        if case .blockedRecordingStateUnknown = await session.controls.setAudioChannel(.mono) {} else { Issue.record("Expected unknown block") }
        if case .blockedRecordingStateUnknown = await session.controls.setVocalBoost(.on) {} else { Issue.record("Expected unknown block") }
        if case .blockedRecordingStateUnknown = await session.controls.setWindNoiseReduction(.on) {} else { Issue.record("Expected unknown block") }
        if case .blockedRecordingStateUnknown = await session.controls.setDirectionalAudio(.front) {} else { Issue.record("Expected unknown block") }
        #expect(handle.sentFrames.isEmpty)

        // 2. Recording state == .recording -> pre-roll settings blocked, live-safe controls succeed!
        transport.onFrameByHost["192.168.8.220"]?(makeRecordingStatusFrame(recording: true))
        #expect(session.telemetry.recording.isConfirmedRecording)
        #expect(!session.controls.isAllowed(safety: .preRollOnly))
        #expect(session.controls.isAllowed(safety: .liveSafe))

        if case .blockedWhileRecording = await session.controls.setExposureMode(.manual) {} else { Issue.record("Expected recording block") }
        if case .blockedWhileRecording = await session.controls.setISOCeiling(.max1600) {} else { Issue.record("Expected recording block") }
        if case .blockedWhileRecording = await session.controls.setFocusOption(.productShowcase) {} else { Issue.record("Expected recording block") }
        if case .blockedWhileRecording = await session.controls.setFOV(.wide) {} else { Issue.record("Expected recording block") }
        if case .blockedWhileRecording = await session.controls.setAudioChannel(.spatial) {} else { Issue.record("Expected recording block") }
        if case .blockedWhileRecording = await session.controls.setVocalBoost(.on) {} else { Issue.record("Expected recording block") }
        if case .blockedWhileRecording = await session.controls.setWindNoiseReduction(.on) {} else { Issue.record("Expected recording block") }
        #expect(handle.sentFrames.isEmpty)

        // Live-safe controls during active take: ACK records pending request without overwriting
        // camera-reported `controlState` until fresh readback telemetry arrives.
        #expect(await session.controls.setEVCompensation(EvComp(thirds: 3)) == .acceptedAwaitingReadback)
        #expect(session.requestedControlState.evComp == EvComp(thirds: 3))
        #expect(session.controlState.evComp == nil)
        transport.onFrameByHost["192.168.8.220"]?(makeExpoParamPushFrame(expoMode: .auto, evComp: EvComp(thirds: 3)))
        #expect(session.controlState.evComp == EvComp(thirds: 3))
        #expect(session.requestedControlState.evComp == nil)

        #expect(await session.controls.setWhiteBalance(.custom(kelvin: 4500, tint: -10)) == .acceptedAwaitingReadback)
        #expect(session.requestedControlState.whiteBalance == .custom(kelvin: 4500, tint: -10))
        #expect(session.controlState.whiteBalance == nil)
        transport.onFrameByHost["192.168.8.220"]?(makeImageEffectWBPushFrame(.custom(kelvin: 4500, tint: -10)))
        #expect(session.controlState.whiteBalance == .custom(kelvin: 4500, tint: -10))
        #expect(session.requestedControlState.whiteBalance == nil)

        #expect(await session.controls.tapToFocus(x: 0.35, y: 0.65) == .acceptedAwaitingReadback)
        #expect(session.requestedControlState.focusPoint == DJIFocusPoint(x: 0.35, y: 0.65))
        #expect(!session.controlState.hasCameraFocusPoint)
        transport.onFrameByHost["192.168.8.220"]?(makeLensStateFocusPushFrame(mode: .continuous, x: 0.35, y: 0.65))
        #expect(abs(session.controlState.focusPoint.x - 0.35) < 0.001)
        #expect(abs(session.controlState.focusPoint.y - 0.65) < 0.001)
        #expect(session.requestedControlState.focusPoint == nil)

        transport.trackingPollLocked = true
        #expect(await session.controls.trackCenterSubject() == .confirmed)
        #expect(session.controlState.trackingActive)
        #expect(session.camera.capabilities[.builtInTracking] == .confirmed)

        #expect(await session.controls.clearSubjectTracking() == .confirmed)
        #expect(!session.controlState.trackingActive)

        #expect(await session.controls.recenterGimbal() == .confirmed)
        #expect(await session.controls.flipGimbal() == .confirmed)
        #expect(await session.controls.setGimbalMode(.tiltLocked) == .acceptedAwaitingReadback)
        #expect(session.requestedControlState.gimbalMode == .tiltLocked)
        #expect(session.controlState.gimbalMode == nil)
        #expect(await session.controls.setGimbalSpeed(.slow) == .acceptedAwaitingReadback)
        #expect(session.requestedControlState.gimbalSpeed == .slow)
        #expect(session.controlState.gimbalSpeed == nil)
        #expect(await session.controls.nudgeGimbal(direction: .right) == .sentNoAck)
        #expect(session.camera.capabilities[.gimbalMoves] == .confirmed)

        // Recording must still be active and zero recordStop frames were ever sent!
        #expect(session.telemetry.recording.isConfirmedRecording)
        let stopFrames = handle.sentFrames.filter {
            $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02 && $0.frame.payload == [0x00]
        }
        #expect(stopFrames.isEmpty)

        session.disconnect()
    }

    @Test("Pre-roll exposure, shutter, ISO, focus, FOV, and Audio DSP blob patching send exact wire frames when stopped")
    @MainActor
    func preRollExposureFocusAndAudioDSPWirePayloads() async {
        let transport = ControlsTestTransport()
        let (session, handle) = await makeConnectedSession(
            modelName: "Osmo Pocket 3", modelId: 0x0020, host: "192.168.8.221", transport: transport, recording: false
        )

        // Shutter with unknown expoMode (`nil`) must be rejected even when stopped!
        #expect(session.controlState.expoMode == nil)
        if case .invalidParameter = await session.controls.setShutter(denom: 100) {} else {
            Issue.record("Expected shutter with unknown expoMode to be rejected")
        }
        #expect(handle.sentFrames.isEmpty)

        // Shutter in Auto mode is rejected locally before hitting the wire.
        #expect(await session.controls.setExposureMode(.auto) == .acceptedAwaitingReadback)
        #expect(session.requestedControlState.expoMode == .auto)
        #expect(session.controlState.expoMode == nil)
        transport.onFrameByHost["192.168.8.221"]?(makeExpoParamPushFrame(expoMode: .auto))
        #expect(session.controlState.expoMode == .auto)
        #expect(session.requestedControlState.expoMode == nil)
        if case .invalidParameter = await session.controls.setShutter(denom: 100) {} else {
            Issue.record("Expected shutter in Auto mode to be rejected")
        }

        // Switch to Manual -> ACK alone does NOT confirm Manual mode until cam_expo_param arrives!
        #expect(await session.controls.setExposureMode(.manual) == .acceptedAwaitingReadback)
        #expect(session.controlState.expoMode == .auto)
        #expect(session.requestedControlState.expoMode == .manual)
        if case .invalidParameter = await session.controls.setShutter(denom: 100) {} else {
            Issue.record("Expected shutter before Manual readback confirmation to be rejected")
        }
        transport.onFrameByHost["192.168.8.221"]?(makeExpoParamPushFrame(expoMode: .manual, shutterDenom: 50, isoIndex: .iso200, isoValue: 200))
        #expect(session.controlState.expoMode == .manual)
        #expect(session.requestedControlState.expoMode == nil)

        #expect(await session.controls.setShutter(denom: 100) == .acceptedAwaitingReadback)
        #expect(session.requestedControlState.shutterDenom == 100)
        #expect(session.controlState.shutterDenom == 50)
        #expect(await session.controls.setISO(.iso400) == .acceptedAwaitingReadback)
        #expect(session.requestedControlState.isoIndex == .iso400)
        #expect(session.controlState.isoIndex == .iso200)
        transport.onFrameByHost["192.168.8.221"]?(makeExpoParamPushFrame(expoMode: .manual, shutterDenom: 100, isoIndex: .iso400, isoValue: 400))
        #expect(session.controlState.shutterDenom == 100)
        #expect(session.controlState.isoIndex == .iso400)
        #expect(session.requestedControlState.shutterDenom == nil)
        #expect(session.requestedControlState.isoIndex == nil)

        // Switch back to Auto -> ISO ceiling succeeds (requested until GET readback confirms).
        #expect(await session.controls.setExposureMode(.auto) == .acceptedAwaitingReadback)
        transport.onFrameByHost["192.168.8.221"]?(makeExpoParamPushFrame(expoMode: .auto))
        #expect(await session.controls.setISOCeiling(.max3200) == .acceptedAwaitingReadback)
        #expect(session.requestedControlState.isoLimit == .max3200)
        #expect(session.controlState.isoLimit == nil)

        // Focus option (AF-C Product Showcase) sends 0x02/0x24 then 0x02/0x8E pid 0x003B without
        // overwriting camera-reported focus state before readback.
        handle.sentFrames.removeAll()
        #expect(await session.controls.setFocusOption(.productShowcase) == .acceptedAwaitingReadback)
        #expect(session.requestedControlState.focusMode == .continuous)
        #expect(session.requestedControlState.focusTrack == .productShowcase)
        #expect(session.controlState.focusMode == nil)
        #expect(session.controlState.focusTrack == nil)
        #expect(handle.sentFrames.count == 2)
        #expect(handle.sentFrames[0].frame.cmdId == 0x24)
        #expect(handle.sentFrames[0].frame.payload == [FocusMode.continuous.rawValue])
        #expect(handle.sentFrames[1].frame.cmdId == 0x8E)
        #expect(handle.sentFrames[1].frame.payload == [0x01, 0x01, 0x3B, 0x00, 0x02, 0x01, FocusTrackMode.productShowcase.rawValue])

        // FOV, Audio Channel, Vocal Boost: record requested values without mutating controlState on ACK.
        #expect(await session.controls.setFOV(.naturalWide) == .acceptedAwaitingReadback)
        #expect(session.requestedControlState.fov == .naturalWide)
        #expect(session.controlState.fov == nil)
        #expect(await session.controls.setAudioChannel(.spatial) == .acceptedAwaitingReadback)
        #expect(session.requestedControlState.audioChannel == .spatial)
        #expect(session.controlState.audioChannel == nil)
        #expect(await session.controls.setVocalBoost(.on) == .acceptedAwaitingReadback)
        #expect(session.requestedControlState.vocalBoost == .on)
        #expect(session.controlState.vocalBoost == nil)

        // Audio DSP: fetches full 27-byte Pocket 3 blob via 0x02/0xA0, patches @2 preserving all
        // other bytes INCLUDING trailing byte @26, and sends 27-byte 0x02/0x9F without mutating
        // camera-reported controlState solely on 0x00 ACK!
        handle.sentFrames.removeAll()
        #expect(await session.controls.setDirectionalAudio(.front) == .acceptedAwaitingReadback)
        #expect(handle.sentFrames.count == 2)
        #expect(handle.sentFrames[0].frame.cmdSet == 0x02 && handle.sentFrames[0].frame.cmdId == 0xA0)
        #expect(handle.sentFrames[1].frame.cmdSet == 0x02 && handle.sentFrames[1].frame.cmdId == 0x9F)
        let setPayload = handle.sentFrames[1].frame.payload
        #expect(setPayload.count == 27)
        #expect(setPayload[0] == 0x11)
        #expect(setPayload[1] == 0x22)
        #expect(setPayload[2] == DirectionalAudio.front.rawValue)
        #expect(setPayload[25] == 0x99)
        #expect(setPayload[26] == 0xAA)
        #expect(session.rawCameraStatus.audioDspBlob?.count == 27)
        #expect(session.rawCameraStatus.audioDspBlob?[26] == 0xAA)
        // Before fresh 0x02/0xA0 readback, camera-reported state remains Wind Off (from the GET reply).
        #expect(session.controlState.windNoiseReduction == .off)
        #expect(session.controlState.directionalAudio == nil)
        #expect(session.requestedControlState.directionalAudio == .front)
        #expect(session.requestedControlState.windNoiseReduction == .on)

        // Simulate camera committing the 27-byte blob + on-camera change to byte @10, then verify
        // subsequent Wind NR Off fetches fresh 0x02/0xA0 (which confirms Front via readback) and
        // sends a lossless 27-byte 0x02/0x9F preserving @10 and @26.
        transport.audioDspBlob[2] = DirectionalAudio.front.rawValue
        transport.audioDspBlob[10] = 0x77
        handle.sentFrames.removeAll()
        #expect(await session.controls.setWindNoiseReduction(.off) == .acceptedAwaitingReadback)
        #expect(handle.sentFrames.count == 2)
        #expect(handle.sentFrames[0].frame.cmdId == 0xA0)
        #expect(handle.sentFrames[1].frame.cmdId == 0x9F)
        #expect(handle.sentFrames[1].frame.payload.count == 27)
        #expect(handle.sentFrames[1].frame.payload[2] == WindNoiseReduction.off.rawValue)
        #expect(handle.sentFrames[1].frame.payload[10] == 0x77)
        #expect(handle.sentFrames[1].frame.payload[26] == 0xAA)
        // Camera-reported state still reflects the pre-write 0xA0 readback (.on/.front) until next GET!
        #expect(session.controlState.windNoiseReduction == .on)
        #expect(session.controlState.directionalAudio == .front)
        #expect(session.requestedControlState.windNoiseReduction == .off)

        // Fresh 0x02/0xA0 readback via refreshState() confirms Wind NR Off, clears stale
        // directionalAudio (.front -> nil), confirms FOV via 0x02/0x8E GET, and clears requested state.
        transport.audioDspBlob[2] = WindNoiseReduction.off.rawValue
        await session.controls.refreshState()
        #expect(session.controlState.windNoiseReduction == .off)
        #expect(session.controlState.directionalAudio == nil)
        #expect(session.controlState.fov == .naturalWide)
        #expect(session.requestedControlState.fov == nil)
        #expect(session.requestedControlState.windNoiseReduction == nil)
        #expect(session.rawCameraStatus.audioDspBlob?.count == 27)
        #expect(session.rawCameraStatus.audioDspBlob?[26] == 0xAA)

        session.disconnect()
    }

    @Test("Tap-to-focus follows exact OpenCine 4-write sequence and respects point refusal vs hint refusal")
    @MainActor
    func tapToFocusSequenceAndRefusalSemantics() async {
        let transport = ControlsTestTransport()
        let (session, handle) = await makeConnectedSession(
            modelName: "Osmo Pocket 4 Pro", modelId: 0x0022, host: "192.168.8.222", transport: transport, recording: true
        )

        // Case 1: 0x02/0x68 live hint refused -> still proceeds to commit 0x02/0x32 and succeeds.
        transport.customResponder = { seq, frame, onFrame in
            guard frame.cmdSet == 0x02, frame.flags == Duml.flagRequest else { return }
            let status: UInt8 = frame.cmdId == 0x68 ? 0xE0 : 0x00
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp,
                    seq: seq, flags: Duml.flagResponse,
                    cmdSet: 0x02, cmdId: frame.cmdId, payload: [status]
                ))
            }
        }
        let hintRefusedOutcome = await session.controls.tapToFocus(x: 0.25, y: 0.75)
        #expect(hintRefusedOutcome == .acceptedAwaitingReadback)
        #expect(handle.sentFrames.map(\.frame.cmdId) == [0x22, 0x30, 0x68, 0x32])
        #expect(session.requestedControlState.focusPoint == DJIFocusPoint(x: 0.25, y: 0.75))
        #expect(!session.controlState.hasCameraFocusPoint)
        transport.onFrameByHost["192.168.8.222"]?(makeLensStateFocusPushFrame(mode: .continuous, x: 0.25, y: 0.75))
        #expect(abs(session.controlState.focusPoint.x - 0.25) < 0.001)

        // Case 2: 0x02/0x30 point refused -> aborts before hint/commit and preserves prior focusPoint.
        handle.sentFrames.removeAll()
        transport.customResponder = { seq, frame, onFrame in
            guard frame.cmdSet == 0x02, frame.flags == Duml.flagRequest else { return }
            let status: UInt8 = frame.cmdId == 0x30 ? 0xD9 : 0x00
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp,
                    seq: seq, flags: Duml.flagResponse,
                    cmdSet: 0x02, cmdId: frame.cmdId, payload: [status]
                ))
            }
        }
        let pointRefusedOutcome = await session.controls.tapToFocus(x: 0.80, y: 0.20)
        if case .refused = pointRefusedOutcome {} else { Issue.record("Expected refusal, got \(pointRefusedOutcome)") }
        #expect(handle.sentFrames.map(\.frame.cmdId) == [0x22, 0x30])
        #expect(abs(session.controlState.focusPoint.x - 0.25) < 0.001)

        session.disconnect()
    }

    @Test("ACK verification rejects refused/timed-out/wrong-seq replies without mutating displayed state")
    @MainActor
    func ackRefusalTimeoutAndWrongSeqIsolation() async {
        let transport = ControlsTestTransport()
        let (session, handle) = await makeConnectedSession(
            modelName: "Osmo Pocket 4 Pro", modelId: 0x0022, host: "192.168.8.223",
            transport: transport, recording: false, replyTimeout: .milliseconds(50)
        )

        // 1. Refused EV write (0xD9) must NOT update controlState.evComp.
        transport.customResponder = { seq, frame, onFrame in
            guard frame.cmdSet == 0x02 else { return }
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp,
                    seq: seq, flags: Duml.flagResponse,
                    cmdSet: 0x02, cmdId: frame.cmdId, payload: [0xD9]
                ))
            }
        }
        let refusedEV = await session.controls.setEVCompensation(EvComp(thirds: 6))
        if case .refused = refusedEV {} else { Issue.record("Expected refusal") }
        #expect(session.controlState.evComp == nil)
        #expect(session.controlError != nil)

        // 2. Wrong-sequence ACK and non-reply frame must NOT confirm; command must time out cleanly.
        transport.customResponder = { seq, frame, onFrame in
            Task { @MainActor in
                // Wrong sequence reply
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp,
                    seq: seq &+ 7, flags: Duml.flagResponse,
                    cmdSet: frame.cmdSet, cmdId: frame.cmdId, payload: [0x00]
                ))
                // Matching sequence but non-reply flags (flagRequest)
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp,
                    seq: seq, flags: Duml.flagRequest,
                    cmdSet: frame.cmdSet, cmdId: frame.cmdId, payload: [0x00]
                ))
            }
        }
        let timedOutWB = await session.controls.setWhiteBalance(.custom(kelvin: 5200, tint: 5))
        #expect(timedOutWB == .timedOut)
        #expect(session.controlState.whiteBalance == nil)

        // 3. Gimbal mode step-1 refusal must NOT send step-2 tilt lock or update gimbalMode.
        handle.sentFrames.removeAll()
        transport.customResponder = { seq, frame, onFrame in
            guard frame.cmdSet == 0x04 else { return }
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: 0x04, receiver: Duml.senderApp,
                    seq: seq, flags: Duml.flagAck80,
                    cmdSet: 0x04, cmdId: frame.cmdId, payload: [0xE3]
                ))
            }
        }
        let refusedGimbal = await session.controls.setGimbalMode(.tiltLocked)
        if case .refused = refusedGimbal {} else { Issue.record("Expected gimbal mode refusal") }
        #expect(handle.sentFrames.count == 1)
        #expect(session.controlState.gimbalMode == nil)

        // 4. Audio DSP GET timeout must fail cleanly without inventing a 26-byte blob or sending 0x02/0x9F.
        handle.sentFrames.removeAll()
        transport.customResponder = { _, _, _ in }
        let timedOutWind = await session.controls.setWindNoiseReduction(.on)
        #expect(timedOutWind == .timedOut)
        #expect(handle.sentFrames.map(\.frame.cmdId) == [0xA0])
        #expect(session.controlState.windNoiseReduction == nil)

        session.disconnect()
    }

    @Test("Gimbal virtual stick nudge always sends trailing center rest frame (1024, 1024) and live-safe commands never block Stop Recording")
    @MainActor
    func gimbalNudgeRestFrameAndNonBlockingLiveSafe() async {
        let transport = ControlsTestTransport()
        let (session, handle) = await makeConnectedSession(
            modelName: "Osmo Pocket 4 Pro", modelId: 0x0022, host: "192.168.8.224",
            transport: transport, recording: true, replyTimeout: .milliseconds(250), nudgeDuration: .milliseconds(15)
        )

        // Nudge up: axis0 > center (tilt up), axis1 == center, followed by (center, center).
        let nudgeOutcome = await session.controls.nudgeGimbal(direction: .up, magnitude: 0.6)
        #expect(nudgeOutcome == .sentNoAck)
        let stickFrames = handle.sentFrames.filter { $0.frame.cmdSet == 0x04 && $0.frame.cmdId == 0x01 }
        #expect(stickFrames.count == 2)
        #expect(stickFrames[0].frame.flags == Duml.flagNotify)
        let firstAxis0 = UInt16(stickFrames[0].frame.payload[0]) | (UInt16(stickFrames[0].frame.payload[1]) << 8)
        let firstAxis1 = UInt16(stickFrames[0].frame.payload[4]) | (UInt16(stickFrames[0].frame.payload[5]) << 8)
        #expect(firstAxis0 > GimbalStick.center)
        #expect(firstAxis1 == GimbalStick.center)
        let restAxis0 = UInt16(stickFrames[1].frame.payload[0]) | (UInt16(stickFrames[1].frame.payload[1]) << 8)
        let restAxis1 = UInt16(stickFrames[1].frame.payload[4]) | (UInt16(stickFrames[1].frame.payload[5]) << 8)
        #expect(restAxis0 == GimbalStick.center)
        #expect(restAxis1 == GimbalStick.center)

        // Timed gimbal move requires live attitude first, then resolves continuous pitch on 49-byte Pocket 3 firmware.
        handle.sentFrames.removeAll()
        if case .invalidParameter = await session.controls.moveGimbalTimed(yawDeg: 30, nativePitchDeg: -179, durationSeconds: 0.6) {} else {
            Issue.record("Expected timed move without live attitude to be rejected")
        }
        #expect(handle.sentFrames.isEmpty)

        // Feed 49-byte continuous Pocket 3 attitude at live native pitch +179.0°: target -179.0° must resolve to +181.0° (1810 tenths)!
        transport.onFrameByHost["192.168.8.224"]?(makeGimbalAttitudeFrame(nativePitchTenthDeg: 1790, yawTenthDeg: 0, compact49Byte: true))
        #expect(await session.controls.moveGimbalTimed(yawDeg: 30, nativePitchDeg: -179, durationSeconds: 0.6) == .sentNoAck)
        #expect(await session.controls.stopGimbalTimedMove() == .sentNoAck)
        #expect(handle.sentFrames.map(\.frame.cmdId) == [0x14, 0x14])
        let pitchPayload = handle.sentFrames[0].frame.payload
        let encodedPitchTenths = Int16(bitPattern: UInt16(pitchPayload[4]) | (UInt16(pitchPayload[5]) << 8))
        #expect(encodedPitchTenths == 1810)

        // Out-of-reach pitch (> maxOffsetDeg from live pitch) must be rejected without wire traffic.
        handle.sentFrames.removeAll()
        if case .invalidParameter = await session.controls.moveGimbalTimed(yawDeg: 0, nativePitchDeg: 20, durationSeconds: 0.5) {} else {
            Issue.record("Expected out-of-reach pitch target to be rejected")
        }
        #expect(handle.sentFrames.isEmpty)

        // Tracking box too small rejected before hitting wire.
        handle.sentFrames.removeAll()
        let tinyBox = TrackingBox(x: 0.45, y: 0.45, width: 0.05, height: 0.05)
        if case .invalidParameter = await session.controls.startSubjectTracking(box: tinyBox) {} else {
            Issue.record("Expected too-small tracking box to be rejected")
        }
        #expect(handle.sentFrames.isEmpty)

        // Live-safe control awaiting slow ACK must NOT hold `isCommandInFlight` so Stop Recording is never blocked.
        transport.customResponder = { seq, frame, onFrame in
            if frame.cmdSet == 0x02 && frame.cmdId == 0x02 {
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp,
                        seq: seq, flags: Duml.flagResponse,
                        cmdSet: 0x02, cmdId: 0x02, payload: [0x00]
                    ))
                    onFrame(makeRecordingStatusFrame(recording: false))
                }
            }
            // Deliberately leave gimbal recenter (0x04/0x4C) unacknowledged so it waits on timeout.
        }
        let pendingRecenter = Task { await session.controls.recenterGimbal() }
        try? await Task.sleep(for: .milliseconds(25))
        #expect(session.isControlCommandInFlight)
        #expect(!session.isCommandInFlight)

        let stopOutcome = await session.stopRecording()
        #expect(stopOutcome == .confirmed)
        #expect(session.telemetry.recording == .stopped)

        let recenterResult = await pendingRecenter.value
        #expect(recenterResult == .timedOut)

        session.disconnect()
    }

    @Test("refreshState() reads non-pushed parameters via GET probes and populates controlState")
    @MainActor
    func refreshStatePopulatesParameters() async {
        let transport = ControlsTestTransport()
        let (session, handle) = await makeConnectedSession(
            modelName: "Osmo Pocket 4 Pro", modelId: 0x0022, host: "192.168.8.225",
            transport: transport, recording: true
        )

        await session.controls.refreshState()

        #expect(session.controlState.isoLimit == .max1600)
        #expect(session.controlState.focusTrack == .default)
        #expect(session.controlState.audioChannel == .stereo)
        #expect(session.controlState.vocalBoost == .off)
        #expect(session.controlState.windNoiseReduction == .off)
        #expect(session.controlState.hasAudioDspBlob)
        #expect(session.controlState.gimbalSpeed == .defaultSpeed)
        // 0x04/0x50 GET alone cannot distinguish Follow/Tilt Locked from FPV/Direction Lock.
        #expect(session.controlState.gimbalMode == nil)
        #expect(!session.controlState.trackingActive)

        // Once a 50-byte 0x04/0x05 attitude frame carries Follow family (byte6 >> 6 == 2), gimbalMode resolves.
        var followAttitude = [UInt8](repeating: 0, count: 50)
        followAttitude[6] = GimbalModeFamily.follow.rawValue << 6
        transport.onFrameByHost["192.168.8.225"]?(Duml.Frame(
            sender: 0x04, receiver: Duml.senderApp, seq: 9, flags: 0x00,
            cmdSet: 0x04, cmdId: 0x05, payload: followAttitude
        ))
        #expect(session.controlState.gimbalMode == .follow)

        // Every frame sent during refreshState() must be a read-only GET (zero writes, zero recordStop).
        let writeFrames = handle.sentFrames.filter { entry in
            let f = entry.frame
            if f.cmdSet == 0x02 && f.cmdId == 0x8E { return f.payload.first != 0x00 }
            if f.cmdSet == 0x02 && (f.cmdId == 0xA0 || f.cmdId == 0xA5) { return false }
            if f.cmdSet == 0x04 && f.cmdId == 0x50 { return f.payload != [0x01, 0x04, 0x05] }
            return true
        }
        #expect(writeFrames.isEmpty)

        // Disconnect resets controlState cleanly.
        session.disconnect()
        #expect(session.controlState.audioChannel == nil)
        #expect(session.controlState.gimbalSpeed == nil)
        #expect(!session.controlState.hasAudioDspBlob)
    }

    @Test("Gimbal pan nudges invert in selfie orientation and report failure if center rest frame cannot be sent")
    @MainActor
    func gimbalPanInvertOnSelfieAndRestFailureHandling() async {
        let transport = ControlsTestTransport()
        let (session, handle) = await makeConnectedSession(
            modelName: "Osmo Pocket 4 Pro", modelId: 0x0022, host: "192.168.8.226",
            transport: transport, recording: true, nudgeDuration: .milliseconds(15)
        )

        // Front orientation: right -> axis1 > center, left -> axis1 < center.
        transport.onFrameByHost["192.168.8.226"]?(makeGimbalFaceFrame(selfie: false))
        #expect(session.controlState.gimbalFace == .front)
        handle.sentFrames.removeAll()
        #expect(await session.controls.nudgeGimbal(direction: .right, magnitude: 0.6) == .sentNoAck)
        let frontRightAxis1 = UInt16(handle.sentFrames[0].frame.payload[4]) | (UInt16(handle.sentFrames[0].frame.payload[5]) << 8)
        #expect(frontRightAxis1 > GimbalStick.center)

        handle.sentFrames.removeAll()
        #expect(await session.controls.nudgeGimbal(direction: .left, magnitude: 0.6) == .sentNoAck)
        let frontLeftAxis1 = UInt16(handle.sentFrames[0].frame.payload[4]) | (UInt16(handle.sentFrames[0].frame.payload[5]) << 8)
        #expect(frontLeftAxis1 < GimbalStick.center)

        // Selfie orientation: right -> axis1 < center, left -> axis1 > center (picture-relative invert!).
        transport.onFrameByHost["192.168.8.226"]?(makeGimbalFaceFrame(selfie: true))
        #expect(session.controlState.gimbalFace == .selfie)
        handle.sentFrames.removeAll()
        #expect(await session.controls.nudgeGimbal(direction: .right, magnitude: 0.6) == .sentNoAck)
        let selfieRightAxis1 = UInt16(handle.sentFrames[0].frame.payload[4]) | (UInt16(handle.sentFrames[0].frame.payload[5]) << 8)
        #expect(selfieRightAxis1 < GimbalStick.center)

        handle.sentFrames.removeAll()
        #expect(await session.controls.nudgeGimbal(direction: .left, magnitude: 0.6) == .sentNoAck)
        let selfieLeftAxis1 = UInt16(handle.sentFrames[0].frame.payload[4]) | (UInt16(handle.sentFrames[0].frame.payload[5]) << 8)
        #expect(selfieLeftAxis1 > GimbalStick.center)

        // If the flow drops before the trailing center rest frame is sent, nudge must report failure (not .sentNoAck).
        handle.sentFrames.removeAll()
        handle.onSend = { _, frame in
            if frame.cmdSet == 0x04 && frame.cmdId == 0x01 {
                handle.isFlowHealthy = false
            }
        }
        let failedRest = await session.controls.nudgeGimbal(direction: .up, magnitude: 0.6)
        if case .notSent = failedRest {} else {
            Issue.record("Expected .notSent when rest frame fails, got \(failedRest)")
        }

        // If disconnect occurs during an active nudge, teardown sends a center rest frame before closing,
        // the interrupted nudge reports .notSent, and controlError stays cleared for future reconnects.
        // Synchronize deterministically on the nudge's `controlSleep` entry instead of wall-clock sleeps.
        handle.isFlowHealthy = true
        handle.onSend = nil
        final class NudgeSleepGate: @unchecked Sendable {
            private let lock = NSLock()
            private var entered = false
            private var enteredWaiter: CheckedContinuation<Void, Never>?
            private var releaseWaiter: CheckedContinuation<Void, Never>?

            func enterAndHold() async {
                await withCheckedContinuation { cont in
                    let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
                        entered = true
                        releaseWaiter = cont
                        let w = enteredWaiter
                        enteredWaiter = nil
                        return w
                    }
                    waiter?.resume()
                }
            }

            func waitUntilEntered() async {
                await withCheckedContinuation { cont in
                    let alreadyEntered: Bool = lock.withLock {
                        if entered { return true }
                        enteredWaiter = cont
                        return false
                    }
                    if alreadyEntered { cont.resume() }
                }
            }

            func release() {
                let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                    let c = releaseWaiter
                    releaseWaiter = nil
                    return c
                }
                cont?.resume()
            }
        }
        let nudgeGate = NudgeSleepGate()
        let camera2 = KitCamera(
            nickname: "Osmo Pocket 4 Pro",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.227"
        )
        let session2 = DJIStationSession(
            camera: camera2,
            transport: transport,
            timing: .init(
                retransmitDelay: .zero,
                keepaliveInterval: .zero,
                controlReplyTimeout: .milliseconds(80),
                gimbalNudgeDuration: .seconds(5)
            ),
            sleep: { _ in
                await nudgeGate.enterAndHold()
            }
        )
        await session2.connect(explicitHost: "192.168.8.227", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.227"]?(makeRecordingStatusFrame(recording: true))
        let handle2 = transport.handlesByHost["192.168.8.227"]!
        handle2.sentFrames.removeAll()

        let nudgeTask = Task { @MainActor in
            await session2.controls.nudgeGimbal(direction: .right, magnitude: 0.6)
        }
        await nudgeGate.waitUntilEntered()
        session2.disconnect()
        nudgeGate.release()
        let interrupted = await nudgeTask.value
        if case .notSent = interrupted {} else {
            Issue.record("Expected .notSent when disconnected mid-nudge, got \(interrupted)")
        }
        #expect(session2.controlError == nil)
        let stickFrames2 = handle2.sentFrames.filter { $0.frame.cmdSet == 0x04 && $0.frame.cmdId == 0x01 }
        #expect(stickFrames2.count == 2)
        let teardownAxis1 = UInt16(stickFrames2[1].frame.payload[4]) | (UInt16(stickFrames2[1].frame.payload[5]) << 8)
        #expect(teardownAxis1 == GimbalStick.center)

        // Consecutive right nudges crossing +90 deg yaw WITHOUT a 0x04/0x27 face report must NOT reverse pan!
        let (session3, handle3) = await makeConnectedSession(
            modelName: "Osmo Pocket 4 Pro", modelId: 0x0022, host: "192.168.8.231",
            transport: transport, recording: true, nudgeDuration: .milliseconds(10)
        )
        transport.onFrameByHost["192.168.8.231"]?(makeGimbalAttitudeFrame(nativePitchTenthDeg: 1800, yawTenthDeg: 100))
        handle3.sentFrames.removeAll()
        #expect(await session3.controls.nudgeGimbal(direction: .right, magnitude: 0.6) == .sentNoAck)
        let panBefore90 = UInt16(handle3.sentFrames[0].frame.payload[4]) | (UInt16(handle3.sentFrames[0].frame.payload[5]) << 8)
        #expect(panBefore90 > GimbalStick.center)

        // Ordinary pan motion crosses +90 deg to +120 deg (no FE 09 flip, no 0x04/0x27 selfie report).
        transport.onFrameByHost["192.168.8.231"]?(makeGimbalAttitudeFrame(nativePitchTenthDeg: 1800, yawTenthDeg: 1200))
        handle3.sentFrames.removeAll()
        #expect(await session3.controls.nudgeGimbal(direction: .right, magnitude: 0.6) == .sentNoAck)
        let panPast90 = UInt16(handle3.sentFrames[0].frame.payload[4]) | (UInt16(handle3.sentFrames[0].frame.payload[5]) << 8)
        #expect(panPast90 > GimbalStick.center)

        session3.disconnect()
        session.disconnect()
    }

    @Test("ActiveTrack requires lock evidence, suppresses delayed pushes after Clear, and expires stale locks")
    @MainActor
    func activeTrackEvidenceClearSuppressionAndSilenceExpiry() async {
        let clock = MutableDateClock()
        let transport = ControlsTestTransport()
        let (session, _) = await makeConnectedSession(
            modelName: "Osmo Pocket 4 Pro", modelId: 0x0022, host: "192.168.8.228",
            transport: transport, recording: true, dateNow: { clock.now() }
        )

        // 1. 0x02/0xA6 ACK + 0x02/0xA5 idle -> NOT locked, .builtInTracking NOT confirmed!
        transport.trackingPollLocked = false
        let noLock = await session.controls.trackCenterSubject()
        if case .refused = noLock {} else {
            Issue.record("Expected refusal when camera finds no subject, got \(noLock)")
        }
        #expect(!session.controlState.trackingActive)
        #expect(!session.controlState.trackingSearching)
        #expect(session.camera.capabilities[.builtInTracking] != .confirmed)

        // 2. 0x02/0xA6 ACK + 0x02/0xA5 locked -> confirmed lock & capability recorded!
        transport.trackingPollLocked = true
        let locked = await session.controls.trackCenterSubject()
        #expect(locked == .confirmed)
        #expect(session.controlState.trackingActive)
        #expect(session.camera.capabilities[.builtInTracking] == .confirmed)

        // 3. Clear suppresses delayed 0x02/0x89 pushes within TrackingClearPolicy.leftoverIgnore (0.28s).
        #expect(await session.controls.clearSubjectTracking() == .confirmed)
        #expect(!session.controlState.trackingActive)

        clock.advance(seconds: 0.10)
        transport.onFrameByHost["192.168.8.228"]?(makeLiveTrackingPushFrame(centerX: 0.5, centerY: 0.5, width: 0.25, height: 0.30))
        #expect(!session.controlState.trackingActive)

        // 4. After leftoverIgnore window passes, a genuine body-initiated 0x02/0x89 lock is accepted.
        clock.advance(seconds: 0.25) // total 0.35s >= 0.28s
        transport.onFrameByHost["192.168.8.228"]?(makeLiveTrackingPushFrame(centerX: 0.5, centerY: 0.5, width: 0.25, height: 0.30))
        #expect(session.controlState.trackingActive)

        // 5. Silence past TrackingClearPolicy.pushSilence (0.35s) drops the stale lock.
        clock.advance(seconds: 0.40)
        session.expireStaleTrackingIfNeeded()
        #expect(!session.controlState.trackingActive)
        #expect(session.controlState.trackingBox == nil)

        session.disconnect()
    }

    @Test("Switching ActiveTrack targets rejects stale subject pushes, retries across acquisition window, and discards mismatched 0xA5 polls")
    @MainActor
    func activeTrackRetargetAcquisitionRetryAndSequenceMatching() async {
        let clock = MutableDateClock()
        let transport = ControlsTestTransport()
        let (session, _) = await makeConnectedSession(
            modelName: "Osmo Pocket 4 Pro", modelId: 0x0022, host: "192.168.8.229",
            transport: transport, recording: true,
            trackingAcquireTimeout: .milliseconds(120),
            trackingPollInterval: .milliseconds(15),
            dateNow: { clock.now() }
        )

        // Lock initial subject on the left side (0.15, 0.50).
        transport.trackingPollLocked = true
        let leftBox = TrackingBox.fromCenter(x: 0.15, y: 0.50, width: 0.20, height: 0.25)
        #expect(await session.controls.startSubjectTracking(box: leftBox) == .confirmed)
        #expect(session.controlState.trackingActive)

        // Obsolete / unsolicited 0x02/0xA5 idle frame with wrong seq or non-reply flags must NOT clear lock!
        transport.onFrameByHost["192.168.8.229"]?(Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp,
            seq: 0x9999, flags: Duml.flagResponse,
            cmdSet: 0x02, cmdId: 0xA5, payload: [0x00, 0x00, 0x00, 0x00]
        ))
        transport.onFrameByHost["192.168.8.229"]?(Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp,
            seq: 0x9998, flags: Duml.flagNotify,
            cmdSet: 0x02, cmdId: 0xA5, payload: [0x00, 0x00, 0x00, 0x00]
        ))
        #expect(session.controlState.trackingActive)

        // Switch target to the right side (0.85, 0.50):
        // - Stale 0x02/0x89 push for the OLD left subject arrives right after 0xA6 ACK -> must be ignored!
        // - First 0x02/0xA5 poll returns idle -> must keep searching!
        // - Second 0x02/0xA5 poll returns locked -> confirms new target!
        var pollCount = 0
        transport.customResponder = { seq, frame, onFrame in
            guard frame.cmdSet == 0x02, frame.flags == Duml.flagRequest else { return }
            if frame.cmdId == 0xA6 {
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp,
                        seq: seq, flags: Duml.flagResponse,
                        cmdSet: 0x02, cmdId: 0xA6, payload: [0x00]
                    ))
                    // Stale push for previous left-side subject must be rejected by TrackingStartPolicy.
                    onFrame(makeLiveTrackingPushFrame(centerX: 0.15, centerY: 0.50, width: 0.20, height: 0.25))
                }
            } else if frame.cmdId == 0xA5 {
                pollCount += 1
                let locked = pollCount >= 2
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp,
                        seq: seq, flags: Duml.flagResponse,
                        cmdSet: 0x02, cmdId: 0xA5,
                        payload: locked ? [0x00, 0x01, 0x00, 0x00] : [0x00, 0x00, 0x00, 0x00]
                    ))
                }
            }
        }
        let rightBox = TrackingBox.fromCenter(x: 0.85, y: 0.50, width: 0.20, height: 0.25)
        let switched = await session.controls.startSubjectTracking(box: rightBox)
        #expect(switched == .confirmed)
        #expect(pollCount >= 2)
        #expect(session.controlState.trackingActive)
        #expect(abs((session.controlState.trackingBox?.centerX ?? 0) - 0.85) < 0.01)

        // Even after the 0x02/0xA5 lock report, a delayed 0x02/0x89 push for the OLD left target
        // within TrackingStartPolicy.settle (1.5s) must STILL be ignored!
        clock.advance(seconds: 0.20)
        transport.onFrameByHost["192.168.8.229"]?(makeLiveTrackingPushFrame(centerX: 0.15, centerY: 0.50, width: 0.20, height: 0.25))
        #expect(abs((session.controlState.trackingBox?.centerX ?? 0) - 0.85) < 0.01)

        session.disconnect()
    }

    @Test("Poll-only tracking locks survive keepalive ticks and stale unmatched GET replies cannot overwrite newer confirmed settings")
    @MainActor
    func pollOnlyTrackingKeepaliveAndStaleGetReplyRejection() async {
        let clock = MutableDateClock()
        let transport = ControlsTestTransport()
        transport.trackingPollLocked = true
        let camera = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.232"
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(
                retransmitDelay: .zero,
                keepaliveInterval: .milliseconds(25),
                staleLinkTimeout: .seconds(10),
                controlReplyTimeout: .milliseconds(60),
                gimbalNudgeDuration: .milliseconds(10),
                trackingAcquireTimeout: .milliseconds(80),
                trackingPollInterval: .milliseconds(15)
            ),
            dateNow: { clock.now() }
        )
        await session.connect(explicitHost: "192.168.8.232", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.232"]?(makeRecordingStatusFrame(recording: false))

        // Poll-only lock (zero 0x02/0x89 live pushes) must remain active across keepalive ticks
        // even when wall clock advances past TrackingClearPolicy.pushSilence (0.35s).
        #expect(await session.controls.trackCenterSubject() == .confirmed)
        #expect(session.controlState.trackingActive)
        clock.advance(seconds: 1.0)
        try? await Task.sleep(for: .milliseconds(65))
        #expect(session.controlState.trackingActive)

        // Populate Stereo via refreshState() GET readback, then request Spatial (ACK only), then
        // inject a stale unmatched 0x02/0x8E GET reply claiming Mono: must be rejected so displayed
        // audioChannel remains Stereo!
        await session.controls.refreshState()
        #expect(session.controlState.audioChannel == .stereo)
        #expect(await session.controls.setAudioChannel(.spatial) == .acceptedAwaitingReadback)
        #expect(session.requestedControlState.audioChannel == .spatial)
        #expect(session.controlState.audioChannel == .stereo)
        let pidLo = UInt8(CameraParam.audioChannel.rawValue & 0xFF)
        let pidHi = UInt8(CameraParam.audioChannel.rawValue >> 8)
        transport.onFrameByHost["192.168.8.232"]?(Duml.Frame(
            sender: Duml.rxCamera,
            receiver: Duml.senderApp,
            seq: 0x7777,
            flags: Duml.flagResponse,
            cmdSet: 0x02,
            cmdId: 0x8E,
            payload: [0x00, 0x00, 0x01, pidLo, pidHi, 0x01, AudioChannel.mono.rawValue]
        ))
        #expect(session.controlState.audioChannel == .stereo)

        session.disconnect()
    }

    @Test("Stale gimbal attitude rejects timed moves and extreme Kelvin inputs clamp without overflow")
    @MainActor
    func staleAttitudeRejectionAndKelvinClampSafety() async {
        let monoClock = MutableMonotonicClock()
        let transport = ControlsTestTransport()
        let (session, handle) = await makeConnectedSession(
            modelName: "Osmo Pocket 3", modelId: 0x0020, host: "192.168.8.230",
            transport: transport, recording: true,
            now: { monoClock.now() }
        )

        // Fresh 49-byte attitude -> accepted.
        transport.onFrameByHost["192.168.8.230"]?(makeGimbalAttitudeFrame(nativePitchTenthDeg: 1790, yawTenthDeg: 0, compact49Byte: true))
        #expect(await session.controls.moveGimbalTimed(yawDeg: 10, nativePitchDeg: -179, durationSeconds: 0.5) == .sentNoAck)

        // Advance past OpenCine's 300 ms gimbal feedback limit -> rejected with zero wire traffic.
        handle.sentFrames.removeAll()
        monoClock.advance(milliseconds: 350)
        if case .invalidParameter = await session.controls.moveGimbalTimed(yawDeg: 10, nativePitchDeg: -179, durationSeconds: 0.5) {} else {
            Issue.record("Expected stale attitude to reject timed gimbal move")
        }
        #expect(handle.sentFrames.isEmpty)

        // Extreme Int.max / Int.min Kelvin values clamp cleanly to 10000 K / 2000 K without overflow
        // in the transmitted wire payload & requestedControlState, while controlState waits for readback.
        handle.sentFrames.removeAll()
        #expect(await session.controls.setWhiteBalance(.custom(kelvin: Int.max, tint: 0)) == .acceptedAwaitingReadback)
        #expect(session.requestedControlState.whiteBalance?.kelvin == 10_000)
        #expect(session.controlState.whiteBalance == nil)
        #expect(handle.sentFrames.last?.frame.payload == WhiteBalance.custom(kelvin: 10_000, tint: 0).setPayload)
        transport.onFrameByHost["192.168.8.230"]?(makeImageEffectWBPushFrame(.custom(kelvin: 10_000, tint: 0)))
        #expect(session.controlState.whiteBalance?.kelvin == 10_000)

        #expect(await session.controls.setWhiteBalance(.custom(kelvin: Int.min, tint: 0)) == .acceptedAwaitingReadback)
        #expect(session.requestedControlState.whiteBalance?.kelvin == 2_000)
        #expect(session.controlState.whiteBalance?.kelvin == 10_000)
        #expect(handle.sentFrames.last?.frame.payload == WhiteBalance.custom(kelvin: 2_000, tint: 0).setPayload)
        transport.onFrameByHost["192.168.8.230"]?(makeImageEffectWBPushFrame(.custom(kelvin: 2_000, tint: 0)))
        #expect(session.controlState.whiteBalance?.kelvin == 2_000)

        session.disconnect()
    }

    @Test("Issue #103: DJIAudioDspBlobCodec preserves 27-byte Pocket 4 Pro/3 blobs and refuses truncated, unknown-encoding, and unqualified writes")
    @MainActor
    func audioDspBlobCodec27BytePreservationAndRefusals() async throws {
        let transport = ControlsTestTransport()

        // 1. Pocket 4 Pro with truncated 26-byte blob -> MUST refuse before sending 0x02/0x9F!
        transport.audioDspBlob = [UInt8](repeating: 0x00, count: 26)
        transport.audioDspBlob[2] = WindNoiseReduction.off.rawValue
        let (p4p, p4pHandle) = await makeConnectedSession(
            modelName: "Osmo Pocket 4 Pro", modelId: 0x0022, host: "192.168.8.240",
            transport: transport, recording: false
        )
        let truncatedOutcome = await p4p.controls.setWindNoiseReduction(.on)
        if case .refused(let reason) = truncatedOutcome {
            #expect(reason.contains("27-byte"))
        } else {
            Issue.record("Expected refusal for truncated 26-byte blob on Pocket 4 Pro, got \(truncatedOutcome)")
        }
        #expect(p4pHandle.sentFrames.map(\.frame.cmdId) == [0xA0])

        // 2. Pocket 4 Pro with unknown @2 byte (0xFF) -> MUST refuse before sending 0x02/0x9F!
        var unknownAt2Blob = [UInt8](repeating: 0x00, count: 27)
        unknownAt2Blob[2] = 0xFF
        unknownAt2Blob[26] = 0x01
        transport.audioDspBlob = unknownAt2Blob
        p4pHandle.sentFrames.removeAll()
        let unknownByteOutcome = await p4p.controls.setWindNoiseReduction(.on)
        if case .refused = unknownByteOutcome {} else {
            Issue.record("Expected refusal for unknown byte @2 on Pocket 4 Pro, got \(unknownByteOutcome)")
        }
        #expect(p4pHandle.sentFrames.map(\.frame.cmdId) == [0xA0])
        // Even though mutation was refused, inbound 0x02/0xA0 stored the full 27-byte blob losslessly.
        #expect(p4p.rawCameraStatus.audioDspBlob?.count == 27)
        #expect(p4p.rawCameraStatus.audioDspBlob?[26] == 0x01)

        // 3. Qualified 27-byte Pocket 4 Pro blob -> sends full 27-byte 0x02/0x9F preserving @26!
        var valid27 = [UInt8](repeating: 0x00, count: 27)
        valid27[0] = 0xC0
        valid27[1] = 0x04
        valid27[2] = WindNoiseReduction.off.rawValue
        valid27[26] = 0x05
        transport.audioDspBlob = valid27
        p4pHandle.sentFrames.removeAll()
        let ok27 = await p4p.controls.setWindNoiseReduction(.on)
        #expect(ok27 == .acceptedAwaitingReadback)
        #expect(p4pHandle.sentFrames.map(\.frame.cmdId) == [0xA0, 0x9F])
        let p4pSetFrame = try #require(p4pHandle.sentFrames.last?.frame)
        #expect(p4pSetFrame.payload.count == 27)
        #expect(p4pSetFrame.payload[2] == WindNoiseReduction.on.rawValue)
        #expect(p4pSetFrame.payload[26] == 0x05)
        // Camera-reported state remains .off until fresh 0x02/0xA0 readback arrives.
        #expect(p4p.controlState.windNoiseReduction == .off)
        #expect(p4p.requestedControlState.windNoiseReduction == .on)

        // 4. Unqualified Osmo model ("Osmo Pocket 2" with nil modelId) -> refuses cleanly with ZERO wire traffic!
        let unqCamera = KitCamera(
            nickname: "Osmo Pocket 2",
            family: .djiStation,
            modelName: "Osmo Pocket 2",
            modelId: nil,
            lastKnownHost: "192.168.8.241"
        )
        let unqualified = DJIStationSession(
            camera: unqCamera,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero, controlReplyTimeout: .milliseconds(80))
        )
        await unqualified.connect(explicitHost: "192.168.8.241", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.241"]?(makeRecordingStatusFrame(recording: false))
        let unqHandle = try #require(transport.handlesByHost["192.168.8.241"])
        unqHandle.sentFrames.removeAll()
        #expect(unqualified.resolvedModel.name == "Osmo Pocket 2")
        let unqOutcome = await unqualified.controls.setWindNoiseReduction(.on)
        if case .refused = unqOutcome {} else {
            Issue.record("Expected refusal on unqualified Osmo Pocket 2, got \(unqOutcome)")
        }
        #expect(unqHandle.sentFrames.isEmpty)

        // 5. Qualified 26-byte Action 6 blob -> sends 26-byte 0x02/0x9F for Wind NR, rejects 27-byte blob!
        let (action6, a6Handle) = await makeConnectedSession(
            modelName: "Osmo Action 6", modelId: 0x0018, host: "192.168.8.242",
            transport: transport, recording: false
        )
        // Currently transport.audioDspBlob is 27 bytes -> Action 6 expects 26 bytes -> refused!
        let a6WrongLen = await action6.controls.setWindNoiseReduction(.on)
        if case .refused = a6WrongLen {} else {
            Issue.record("Expected Action 6 to refuse 27-byte blob, got \(a6WrongLen)")
        }
        #expect(a6Handle.sentFrames.map(\.frame.cmdId) == [0xA0])

        var valid26 = [UInt8](repeating: 0x00, count: 26)
        valid26[2] = WindNoiseReduction.off.rawValue
        valid26[25] = 0x7E
        transport.audioDspBlob = valid26
        a6Handle.sentFrames.removeAll()
        #expect(await action6.controls.setWindNoiseReduction(.on) == .acceptedAwaitingReadback)
        #expect(a6Handle.sentFrames.map(\.frame.cmdId) == [0xA0, 0x9F])
        let a6SetFrame = try #require(a6Handle.sentFrames.last?.frame)
        #expect(a6SetFrame.payload.count == 26)
        #expect(a6SetFrame.payload[25] == 0x7E)

        p4p.disconnect()
        unqualified.disconnect()
        action6.disconnect()
    }

    @Test("Issue #103: moveGimbalTimed enforces Pocket 4 Pro -62..+218 pan bounds, cross-stop guard, and FPV block")
    @MainActor
    func moveGimbalTimedPocket4ProBoundsAndCrossStopGuard() async throws {
        let transport = ControlsTestTransport()
        let (p4p, p4pHandle) = await makeConnectedSession(
            modelName: "Osmo Pocket 4 Pro", modelId: 0x0022, host: "192.168.8.243",
            transport: transport, recording: true
        )

        // 1. Live yaw +150°, target +225° -> clamped to Pocket 4 Pro max +218.0° (2180 tenths), NEVER +225°!
        transport.onFrameByHost["192.168.8.243"]?(
            makeGimbalAttitudeFrame(nativePitchTenthDeg: 1800, yawTenthDeg: 1500, compact49Byte: false)
        )
        p4pHandle.sentFrames.removeAll()
        #expect(await p4p.controls.moveGimbalTimed(yawDeg: 225, nativePitchDeg: 180, durationSeconds: 0.6) == .sentNoAck)
        let clampFrame = try #require(p4pHandle.sentFrames.first?.frame)
        let clampPayload = clampFrame.payload
        let clampedYawTenths = Int16(bitPattern: UInt16(clampPayload[0]) | (UInt16(clampPayload[1]) << 8))
        #expect(clampedYawTenths == 2180)

        // 2. Live yaw 0°, target -60° (valid inside Pocket 4 Pro -62°...+218°) -> sends -600 tenths!
        transport.onFrameByHost["192.168.8.243"]?(
            makeGimbalAttitudeFrame(nativePitchTenthDeg: 1800, yawTenthDeg: 0, compact49Byte: false)
        )
        p4pHandle.sentFrames.removeAll()
        #expect(await p4p.controls.moveGimbalTimed(yawDeg: -60, nativePitchDeg: 180, durationSeconds: 0.6) == .sentNoAck)
        let negFrame = try #require(p4pHandle.sentFrames.first?.frame)
        let negPayload = negFrame.payload
        let negYawTenths = Int16(bitPattern: UInt16(negPayload[0]) | (UInt16(negPayload[1]) << 8))
        #expect(negYawTenths == -600)

        // 3. Cross-stop guard: live yaw 0°, target +218° (218° delta >= 180°) MUST be rejected with ZERO wire traffic!
        p4pHandle.sentFrames.removeAll()
        if case .invalidParameter = await p4p.controls.moveGimbalTimed(yawDeg: 218, nativePitchDeg: 180, durationSeconds: 0.6) {} else {
            Issue.record("Expected >=180° cross-stop move to be rejected")
        }
        #expect(p4pHandle.sentFrames.isEmpty)

        // 4. Cross-stop guard from wrapped positive yaw: raw -160° (= +200° unwrapped) to -20° (220° delta) rejected!
        transport.onFrameByHost["192.168.8.243"]?(
            makeGimbalAttitudeFrame(nativePitchTenthDeg: 1800, yawTenthDeg: -1600, compact49Byte: false)
        )
        p4pHandle.sentFrames.removeAll()
        if case .invalidParameter = await p4p.controls.moveGimbalTimed(yawDeg: -20, nativePitchDeg: 180, durationSeconds: 0.6) {} else {
            Issue.record("Expected 220° cross-stop move from +200° to -20° to be rejected")
        }
        #expect(p4pHandle.sentFrames.isEmpty)

        // 5. Out-of-range Pocket 4 Pro live yaw (-65° < -62°) fails closed with ZERO wire traffic!
        transport.onFrameByHost["192.168.8.243"]?(
            makeGimbalAttitudeFrame(nativePitchTenthDeg: 1800, yawTenthDeg: -650, compact49Byte: false)
        )
        p4pHandle.sentFrames.removeAll()
        if case .invalidParameter = await p4p.controls.moveGimbalTimed(yawDeg: 0, nativePitchDeg: 180, durationSeconds: 0.6) {} else {
            Issue.record("Expected out-of-range live yaw (-65°) to be rejected")
        }
        #expect(p4pHandle.sentFrames.isEmpty)

        // 6. Direction Lock & FPV modes reject moveGimbalTimed with zero wire traffic!
        transport.onFrameByHost["192.168.8.243"]?(
            makeGimbalAttitudeFrame(nativePitchTenthDeg: 1800, yawTenthDeg: 0, compact49Byte: false, modeFamily: .fpv)
        )
        p4pHandle.sentFrames.removeAll()
        if case .invalidParameter = await p4p.controls.moveGimbalTimed(yawDeg: 10, nativePitchDeg: 180, durationSeconds: 0.6) {} else {
            Issue.record("Expected FPV mode to reject moveGimbalTimed")
        }
        #expect(p4pHandle.sentFrames.isEmpty)

        // 7. Pocket 3 keeps -48°...+225° reach: clamps -60° -> -48.0° and allows +225° from +100°!
        let (p3, p3Handle) = await makeConnectedSession(
            modelName: "Osmo Pocket 3", modelId: 0x0020, host: "192.168.8.244",
            transport: transport, recording: true
        )
        transport.onFrameByHost["192.168.8.244"]?(
            makeGimbalAttitudeFrame(nativePitchTenthDeg: 1800, yawTenthDeg: 1000, compact49Byte: true)
        )
        p3Handle.sentFrames.removeAll()
        #expect(await p3.controls.moveGimbalTimed(yawDeg: 225, nativePitchDeg: 180, durationSeconds: 0.6) == .sentNoAck)
        let p3Frame = try #require(p3Handle.sentFrames.first?.frame)
        let p3Payload = p3Frame.payload
        let p3YawTenths = Int16(bitPattern: UInt16(p3Payload[0]) | (UInt16(p3Payload[1]) << 8))
        #expect(p3YawTenths == 2250)

        p4p.disconnect()
        p3.disconnect()
    }

    @Test("Issue #103 Codex regressions: unrelated telemetry never falsely confirms controls and partial pushes preserve pending requests")
    @MainActor
    func unrelatedAndPartialTelemetryNeverFalseConfirmControls() async {
        let transport = ControlsTestTransport()
        let (session, _) = await makeConnectedSession(
            modelName: "Osmo Pocket 4 Pro", modelId: 0x0022, host: "192.168.8.245",
            transport: transport, recording: false
        )

        // Seed ISO 400 from camera telemetry.
        transport.onFrameByHost["192.168.8.245"]?(makeExpoParamPushFrame(expoMode: .manual, isoIndex: .iso400, isoValue: 400))
        #expect(session.controlState.isoIndex == .iso400)

        // Inject an unrelated battery frame (0x0D/0x02) during the ISO 400 ACK wait:
        // must STILL return .acceptedAwaitingReadback (NOT .confirmed!) because no cam_expo_param arrived!
        transport.customResponder = { seq, frame, onFrame in
            guard frame.cmdSet == 0x02, frame.cmdId == 0x2A else { return }
            var batt = [UInt8](repeating: 0, count: 36)
            batt[20] = 75
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 88, flags: 0x40,
                    cmdSet: 0x0D, cmdId: 0x02, payload: batt
                ))
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq, flags: Duml.flagResponse,
                    cmdSet: 0x02, cmdId: 0x2A, payload: [0x00]
                ))
            }
        }
        let isoOutcome = await session.controls.setISO(.iso400)
        #expect(isoOutcome == .acceptedAwaitingReadback)
        #expect(session.requestedControlState.isoIndex == .iso400)
        #expect(session.telemetry.batteryPercent == 75)

        // Request WB 4500K, then inject a partial 3-byte cam_image_effect (color only, no WB bytes @4..8):
        // pending requestedControlState.whiteBalance MUST survive the partial color-only push!
        transport.customResponder = nil
        #expect(await session.controls.setWhiteBalance(.custom(kelvin: 4500, tint: 0)) == .acceptedAwaitingReadback)
        #expect(session.requestedControlState.whiteBalance == .custom(kelvin: 4500, tint: 0))
        transport.onFrameByHost["192.168.8.245"]?(makeSubscribePushFrame(
            key: "cam_image_effect",
            value: [0x00, 0x00, ColorMode.normal.wireByte(for: session.resolvedModel)]
        ))
        #expect(session.requestedControlState.whiteBalance == .custom(kelvin: 4500, tint: 0))

        // Full 9-byte cam_image_effect carrying WB clears requestedControlState.whiteBalance!
        transport.onFrameByHost["192.168.8.245"]?(makeImageEffectWBPushFrame(.custom(kelvin: 4500, tint: 0)))
        #expect(session.requestedControlState.whiteBalance == nil)
        #expect(session.controlState.whiteBalance == .custom(kelvin: 4500, tint: 0))

        session.disconnect()
    }
}
