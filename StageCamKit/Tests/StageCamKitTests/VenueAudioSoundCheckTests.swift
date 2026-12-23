import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

// MARK: - Test Doubles

@MainActor
private final class VenueAudioTestHandle: DJIDatalinkHandle {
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
}

@MainActor
private final class VenueAudioTestTransport: DJIStationTransport {
    struct CameraMockState {
        var audioChannel: AudioChannel = .mono
        var vocalBoost: VocalBoost = .on
        var audioDspBlob: [UInt8]
        var commitWritesOnSet: Bool = true
        var answerGetProbes: Bool = true
        /// Optional cap on how many `0x02/0xA0` GET replies to send (for testing post-write GET timeout).
        var maxAudioDspGetReplies: Int? = nil
        var audioDspGetCount: Int = 0
        /// Optional hook invoked right after a `0x02/0x8E` SET request arrives (for mid-batch safety tests).
        var onParamSet: (@MainActor (UInt16) -> Void)? = nil
    }

    var handlesByHost: [String: VenueAudioTestHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var stateByHost: [String: CameraMockState] = [:]

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = VenueAudioTestHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        if stateByHost[host] == nil {
            let expectedLen = DJIAudioDspBlobCodec.expectedBlobLength(for: model) ?? 26
            var blob = [UInt8](repeating: 0x00, count: expectedLen)
            blob[0] = 0x11
            blob[1] = 0x22
            blob[2] = WindNoiseReduction.off.rawValue
            blob[expectedLen - 1] = 0xAA
            stateByHost[host] = CameraMockState(audioDspBlob: blob)
        }

        handle.onSend = { [weak self] seq, frame in
            guard let self else { return }
            guard frame.flags == Duml.flagRequest, frame.cmdSet == 0x02 else { return }
            guard var camState = self.stateByHost[host] else { return }

            let replyPayload: [UInt8]?
            if frame.cmdId == 0xA0 {
                // Audio DSP GET
                camState.audioDspGetCount += 1
                self.stateByHost[host] = camState
                let withinCap = camState.maxAudioDspGetReplies.map { camState.audioDspGetCount <= $0 } ?? true
                replyPayload = (camState.answerGetProbes && withinCap) ? ([0x00] + camState.audioDspBlob) : nil
            } else if frame.cmdId == 0x9F {
                // Audio DSP SET
                if camState.commitWritesOnSet {
                    camState.audioDspBlob = frame.payload
                    self.stateByHost[host] = camState
                }
                replyPayload = [0x00]
            } else if frame.cmdId == 0x8E && frame.payload.first == 0x00 {
                // Param GET
                guard camState.answerGetProbes else { return }
                let pidLo = frame.payload.count > 2 ? frame.payload[2] : 0
                let pidHi = frame.payload.count > 3 ? frame.payload[3] : 0
                let pid = UInt16(pidLo) | (UInt16(pidHi) << 8)
                switch pid {
                case CameraParam.audioChannel.rawValue:
                    replyPayload = [0x00, 0x00, 0x01, pidLo, pidHi, 0x01, camState.audioChannel.rawValue]
                case CameraParam.vocalBoost.rawValue:
                    replyPayload = [0x00, 0x00, 0x01, pidLo, pidHi, 0x01, camState.vocalBoost.rawValue]
                default:
                    replyPayload = [0x00]
                }
            } else if frame.cmdId == 0x8E && frame.payload.first == 0x01 {
                // Param SET
                let pidLo = frame.payload.count > 2 ? frame.payload[2] : 0
                let pidHi = frame.payload.count > 3 ? frame.payload[3] : 0
                let pid = UInt16(pidLo) | (UInt16(pidHi) << 8)
                let val = frame.payload.last ?? 0
                camState.onParamSet?(pid)
                if camState.commitWritesOnSet {
                    if pid == CameraParam.audioChannel.rawValue, let ch = AudioChannel(rawValue: val) {
                        camState.audioChannel = ch
                    } else if pid == CameraParam.vocalBoost.rawValue, let vb = VocalBoost(rawValue: val) {
                        camState.vocalBoost = vb
                    }
                    self.stateByHost[host] = camState
                }
                replyPayload = [0x00]
            } else {
                replyPayload = [0x00]
            }

            guard let payload = replyPayload else { return }
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera,
                    receiver: Duml.senderApp,
                    seq: seq,
                    flags: Duml.flagResponse,
                    cmdSet: frame.cmdSet,
                    cmdId: frame.cmdId,
                    payload: payload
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

private final class FailingVenueKitStore: ShowKitPersistence, @unchecked Sendable {
    struct SaveFailure: Error {}
    private var kit: ShowKit
    var shouldFailSave = false

    init(initial: ShowKit = ShowKit()) {
        self.kit = initial
    }

    func load() throws -> ShowKit { kit }
    func save(_ kit: ShowKit) throws {
        if shouldFailSave { throw SaveFailure() }
        self.kit = kit
    }
}

private func makeSineWave(
    frequencyHz: Double,
    amplitude: Float,
    sampleRate: Double = 48_000.0,
    durationSeconds: Double = 0.25,
    dcOffset: Float = 0.0
) -> [Float] {
    let count = Int(sampleRate * durationSeconds)
    var samples = [Float](repeating: 0, count: count)
    let twoPi = 2.0 * Double.pi
    for i in 0..<count {
        let t = Double(i) / sampleRate
        samples[i] = dcOffset + amplitude * Float(sin(twoPi * frequencyHz * t))
    }
    return samples
}

@MainActor
private func pushRecordingStatus(
    to host: String,
    transport: VenueAudioTestTransport,
    recording: Bool
) {
    guard let onFrame = transport.onFrameByHost[host] else { return }
    var status = [UInt8](repeating: 0, count: 58)
    status[0] = recording ? 0x81 : 0x01
    status[57] = 0x01
    onFrame(Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 1,
        flags: 0x00,
        cmdSet: 0x02,
        cmdId: 0x80,
        payload: status
    ))
}

// MARK: - Suite 1: Venue Audio Presets & Sound Check Normalization (#148)

@Suite("Venue Audio Presets & Camera-Meter Sound Check (#148)")
struct VenueAudioPresetsAndSoundCheckTests {
    @Test("VenueAudioPreset round-trips through JSONFileShowKitStore and legacy show-kit.json decodes cleanly")
    func venueAudioPresetCodableRoundTripAndLegacyDecoding() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("StageCamVenueAudioTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("show-kit.json")
        let store = JSONFileShowKitStore(fileURL: fileURL)

        // 1. Legacy JSON without `venueAudioPresets` decodes safely to empty list.
        let legacyJSON = """
        {
          "showNetworkSSID": "SHOW-5G",
          "cameras": []
        }
        """
        try Data(legacyJSON.utf8).write(to: fileURL)
        let decodedLegacy = try store.load()
        #expect(decodedLegacy.showNetworkSSID == "SHOW-5G")
        #expect(decodedLegacy.venueAudioPresets.isEmpty)

        // 2. Full named venue preset round-trips with gain notes and sound-check metadata.
        let camID = UUID()
        let timestamp = Date(timeIntervalSince1970: 1_760_000_000)
        var preset = VenueAudioPreset(
            name: "  Belching Beaver\nBrewery  ",
            notes: "Loud patio PA near stage left",
            audioChannel: .stereo,
            vocalBoostEnabled: false,
            windNoiseReductionEnabled: true,
            directionalAudio: .all,
            observedAmbientDB: 91.5,
            observedLoudnessClass: .loud,
            observedCameraPeakDBFS: -2.0,
            observedCameraAverageDBFS: -14.5,
            updatedAtUTC: timestamp
        )
        preset.setGainNote("Drop on-body gain 6 dB near drum kit", for: camID)

        let kit = ShowKit(showNetworkSSID: "SHOW-5G", venueAudioPresets: [preset])
        try store.save(kit)

        let reloaded = try store.load()
        #expect(reloaded.venueAudioPresets.count == 1)
        let saved = try #require(reloaded.venueAudioPresets.first)
        #expect(saved.name == "Belching Beaver Brewery")
        #expect(saved.audioChannel == .stereo)
        #expect(saved.vocalBoostEnabled == false)
        #expect(saved.windNoiseReductionEnabled == true)
        #expect(saved.directionalAudio == .all)
        #expect(saved.gainNote(for: camID) == "Drop on-body gain 6 dB near drum kit")
        #expect(saved.observedAmbientDB == 91.5)
        #expect(saved.observedLoudnessClass == .loud)
        #expect(saved.observedCameraPeakDBFS == -2.0)
        #expect(saved.observedCameraAverageDBFS == -14.5)
        #expect(saved.updatedAtUTC == timestamp)
    }

    @Test("StageControllerStore Venue Audio Preset CRUD validates names and rolls back on persistence failure")
    @MainActor
    func venueAudioPresetCRUDAndRollbackSafety() {
        let failingStore = FailingVenueKitStore()
        let controller = StageControllerStore(
            transport: VenueAudioTestTransport(),
            persistence: failingStore,
            secrets: InMemorySecretStore()
        )

        // Empty name rejected
        let empty = VenueAudioPreset(name: "   ", audioChannel: .stereo)
        #expect(!controller.saveVenueAudioPreset(empty))
        #expect(controller.kit.venueAudioPresets.isEmpty)

        // Overlong (61-character) name rejected before truncation
        let tooLong = VenueAudioPreset(name: String(repeating: "A", count: 61), audioChannel: .stereo)
        #expect(controller.validateVenueAudioPreset(tooLong) != nil)
        #expect(!controller.saveVenueAudioPreset(tooLong))
        #expect(controller.kit.venueAudioPresets.isEmpty)

        // Save valid venue preset
        let preset = VenueAudioPreset(
            name: "Belching Beaver",
            audioChannel: .stereo,
            vocalBoostEnabled: false,
            windNoiseReductionEnabled: false
        )
        #expect(controller.saveVenueAudioPreset(preset))
        #expect(controller.kit.venueAudioPresets.count == 1)

        // Case-insensitive duplicate rejected
        let duplicate = VenueAudioPreset(name: "belching beaver", audioChannel: .mono)
        #expect(!controller.saveVenueAudioPreset(duplicate))
        #expect(controller.kit.venueAudioPresets.count == 1)

        // Rollback on save failure
        failingStore.shouldFailSave = true
        let second = VenueAudioPreset(name: "Auditorium Hall", audioChannel: .stereo, vocalBoostEnabled: true)
        #expect(!controller.saveVenueAudioPreset(second))
        #expect(controller.kit.venueAudioPresets.count == 1)
        #expect(controller.kit.venueAudioPresets.first?.name == "Belching Beaver")

        // Rollback on delete failure
        #expect(!controller.deleteVenueAudioPreset(preset.id))
        #expect(controller.kit.venueAudioPresets.count == 1)

        // Succeeds once persistence recovers
        failingStore.shouldFailSave = false
        #expect(controller.deleteVenueAudioPreset(preset.id))
        #expect(controller.kit.venueAudioPresets.isEmpty)
    }

    @Test("Sound Check advisor classifies Quiet, Optimal, Hot, Clipping, and No Signal with concrete gain guidance")
    func soundCheckAdvisorClassificationsAndDSPRecommendations() {
        let clipCam = UUID()
        let hotCam = UUID()
        let okCam = UUID()
        let quietCam = UUID()
        let silentCam = UUID()

        let observations = [
            CameraSoundCheckObservation(cameraID: clipCam, nickname: "Pocket 3", modelName: "Osmo Pocket 3", sampleCount: 30, averageDBFS: -8.0, peakDBFS: -0.5),
            CameraSoundCheckObservation(cameraID: hotCam, nickname: "Action 6", modelName: "Osmo Action 6", sampleCount: 30, averageDBFS: -12.0, peakDBFS: -3.5),
            CameraSoundCheckObservation(cameraID: okCam, nickname: "Pocket 4 Pro", modelName: "Osmo Pocket 4 Pro", sampleCount: 30, averageDBFS: -18.0, peakDBFS: -11.0),
            CameraSoundCheckObservation(cameraID: quietCam, nickname: "Nano Wide", modelName: "Osmo Nano", sampleCount: 30, averageDBFS: -38.0, peakDBFS: -29.0),
            CameraSoundCheckObservation(cameraID: silentCam, nickname: "Stage Right", modelName: "Osmo Pocket 3", sampleCount: 0, averageDBFS: nil, peakDBFS: nil),
        ]

        // Loud music room without wind -> Stereo, Vocal Boost OFF, Wind NR OFF
        let loudRec = VenueAudioSoundCheckAdvisor.recommend(
            cameras: observations,
            ambientReading: AmbientDecibelReading(
                rmsDBFS: -20.0,
                estimatedSPLdB: 90.0,
                peakHoldSPLdB: 92.0,
                loudnessClass: .loud,
                windRumbleDetected: false,
                calibrationOffsetDB: 0.0
            )
        )
        #expect(loudRec.overallLoudness == .veryLoud) // Escalated by clipping stage camera
        #expect(loudRec.audioChannel == .stereo)
        #expect(loudRec.vocalBoostEnabled == false)
        #expect(loudRec.windNoiseReductionEnabled == false)
        #expect(loudRec.directionalAudio == nil)

        let byID = Dictionary(uniqueKeysWithValues: loudRec.cameraAssessments.map { ($0.cameraID, $0) })
        #expect(byID[clipCam]?.status == .clipping)
        #expect((byID[clipCam]?.recommendedGainDeltaDB ?? 0) <= -6)
        #expect(byID[clipCam]?.gainGuidance.contains("drop Pocket 3 on-body gain") == true)

        #expect(byID[hotCam]?.status == .hot)
        #expect((byID[hotCam]?.recommendedGainDeltaDB ?? 0) <= -3)

        #expect(byID[okCam]?.status == .optimal)
        #expect(byID[okCam]?.recommendedGainDeltaDB == 0)

        #expect(byID[quietCam]?.status == .quiet)
        #expect((byID[quietCam]?.recommendedGainDeltaDB ?? 0) >= 4)

        #expect(byID[silentCam]?.status == .noSignal)
        #expect(byID[silentCam]?.recommendedGainDeltaDB == nil)

        // Loud music WITH wind rumble -> Wind NR ON + Directional All
        let windyLoudRec = VenueAudioSoundCheckAdvisor.recommend(
            cameras: [observations[1]],
            ambientReading: nil,
            windRumbleDetected: true
        )
        #expect(windyLoudRec.overallLoudness == .loud)
        #expect(windyLoudRec.vocalBoostEnabled == false)
        #expect(windyLoudRec.windNoiseReductionEnabled == true)
        #expect(windyLoudRec.directionalAudio == .all)

        // Quiet speech room -> Vocal Boost ON + Front directional
        let quietRec = VenueAudioSoundCheckAdvisor.recommend(
            cameras: [observations[3]],
            ambientReading: AmbientDecibelReading(
                rmsDBFS: -56.0,
                estimatedSPLdB: 54.0,
                peakHoldSPLdB: 56.0,
                loudnessClass: .quiet,
                windRumbleDetected: false,
                calibrationOffsetDB: 0.0
            )
        )
        #expect(quietRec.overallLoudness == .quiet)
        #expect(quietRec.vocalBoostEnabled == true)
        #expect(quietRec.directionalAudio == .front)

        // Preset generation preserves observed metadata and excludes noSignal cameras from gain notes
        let generated = loudRec.makePreset(name: "Belching Beaver")
        #expect(generated.name == "Belching Beaver")
        #expect(generated.gainNote(for: clipCam) != nil)
        #expect(generated.gainNote(for: silentCam) == nil)
        #expect(generated.observedAmbientDB == 90.0)
        #expect(generated.observedCameraPeakDBFS == -0.5)
    }

    @Test("VenueSoundCheckSampler aggregates live camera PPM ticks and ambient readings cleanly")
    func soundCheckSamplerAggregation() {
        var sampler = VenueSoundCheckSampler()
        let camA = UUID()
        let camB = UUID()

        sampler.registerCamera(id: camA, nickname: "Pocket 3", modelName: "Osmo Pocket 3")
        sampler.registerCamera(id: camB, nickname: "Action 6", modelName: "Osmo Action 6")

        sampler.recordCameraLevel(
            cameraID: camA,
            nickname: "Pocket 3",
            modelName: "Osmo Pocket 3",
            level: AudioChannelLevel(leftDBFS: -12.0, rightDBFS: -14.0, leftPeakDBFS: -10.0, rightPeakDBFS: -11.0)
        )
        sampler.recordCameraLevel(
            cameraID: camA,
            nickname: "Pocket 3",
            modelName: "Osmo Pocket 3",
            level: AudioChannelLevel(leftDBFS: -2.0, rightDBFS: -4.0, leftPeakDBFS: -0.4, rightPeakDBFS: -2.0)
        )
        sampler.recordAmbientReading(
            AmbientDecibelReading(
                rmsDBFS: -24.0,
                estimatedSPLdB: 86.0,
                peakHoldSPLdB: 88.0,
                loudnessClass: .loud,
                windRumbleDetected: true,
                calibrationOffsetDB: 0.0
            )
        )

        #expect(sampler.hasAnySamples)
        let rec = sampler.makeRecommendation()
        #expect(rec.windRumbleDetected == true)
        #expect(rec.overallLoudness == .veryLoud)
        #expect(rec.cameraAssessments.count == 2)
        #expect(rec.cameraAssessments[0].status == .clipping)
        #expect(rec.cameraAssessments[0].peakDBFS == -0.4)
        #expect(rec.cameraAssessments[1].status == .noSignal)
    }

    @Test("applyVenueAudioPreset refuses entire batch while ANY connected camera is recording or unknown")
    @MainActor
    func applyVenueAudioPresetRecordingSafetyRefusals() async throws {
        let transport = VenueAudioTestTransport()
        let p3 = KitCamera(nickname: "Pocket 3", family: .djiStation, modelName: "Osmo Pocket 3", modelId: 0x0020, lastKnownHost: "192.168.8.201")
        let a6 = KitCamera(nickname: "Action 6", family: .djiStation, modelName: "Osmo Action 6", modelId: 0x0018, lastKnownHost: "192.168.8.202")
        let controller = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(cameras: [p3, a6])),
            secrets: InMemorySecretStore(),
            timing: DJIStationSession.TimingPolicy(controlReplyTimeout: .milliseconds(250))
        )

        let s1 = try #require(controller.sessions[p3.id])
        let s2 = try #require(controller.sessions[a6.id])
        await s1.connect(explicitHost: p3.lastKnownHost)
        await s2.connect(explicitHost: a6.lastKnownHost)

        // Case 1: s1 is stopped, s2 is still `.unknown` -> MUST refuse entire batch with ZERO audio writes!
        pushRecordingStatus(to: "192.168.8.201", transport: transport, recording: false)
        let handle1 = try #require(transport.handlesByHost["192.168.8.201"])
        let handle2 = try #require(transport.handlesByHost["192.168.8.202"])
        handle1.sentFrames.removeAll()
        handle2.sentFrames.removeAll()

        let preset = VenueAudioPreset(
            name: "Belching Beaver",
            audioChannel: .stereo,
            vocalBoostEnabled: false,
            windNoiseReductionEnabled: false
        )
        let unknownResult = await controller.applyVenueAudioPreset(preset)
        #expect(unknownResult.refusedReason != nil)
        #expect(unknownResult.refusedReason?.contains("Action 6") == true)
        #expect(handle1.sentFrames.isEmpty)
        #expect(handle2.sentFrames.isEmpty)

        // Case 2: s1 is stopped, s2 is `.recording` -> MUST refuse entire batch with ZERO audio writes!
        pushRecordingStatus(to: "192.168.8.202", transport: transport, recording: true)
        #expect(s1.telemetry.recording.isConfirmedStopped)
        #expect(s2.telemetry.recording.isConfirmedRecording)
        let recResult = await controller.applyVenueAudioPreset(preset)
        #expect(recResult.refusedReason != nil)
        #expect(recResult.refusedReason?.contains("recording") == true)
        #expect(handle1.sentFrames.isEmpty)
        #expect(handle2.sentFrames.isEmpty)

        s1.disconnect()
        s2.disconnect()
    }

    @Test("applyVenueAudioPreset pushes verified DJI pre-roll DSP controls with readback confirmation and 27-byte preservation")
    @MainActor
    func applyVenueAudioPresetVerifiedPushAndReadbackConfirmation() async throws {
        let transport = VenueAudioTestTransport()
        let p3 = KitCamera(nickname: "Pocket 3", family: .djiStation, modelName: "Osmo Pocket 3", modelId: 0x0020, lastKnownHost: "192.168.8.211")
        let a6 = KitCamera(nickname: "Action 6", family: .djiStation, modelName: "Osmo Action 6", modelId: 0x0018, lastKnownHost: "192.168.8.212")
        let controller = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(cameras: [p3, a6])),
            secrets: InMemorySecretStore(),
            timing: DJIStationSession.TimingPolicy(controlReplyTimeout: .milliseconds(250))
        )

        let s1 = try #require(controller.sessions[p3.id])
        let s2 = try #require(controller.sessions[a6.id])
        await s1.connect(explicitHost: p3.lastKnownHost)
        await s2.connect(explicitHost: a6.lastKnownHost)
        pushRecordingStatus(to: "192.168.8.211", transport: transport, recording: false)
        pushRecordingStatus(to: "192.168.8.212", transport: transport, recording: false)

        let preset = VenueAudioPreset(
            name: "Belching Beaver",
            audioChannel: .stereo,
            vocalBoostEnabled: false,
            windNoiseReductionEnabled: true,
            directionalAudio: .front
        )

        let result = await controller.applyVenueAudioPreset(preset)
        #expect(result.refusedReason == nil)
        #expect(result.isFullConfirmedSuccess)
        #expect(result.confirmedCameraNames == ["Pocket 3", "Action 6"])

        // Pocket 3 received 27-byte lossless DSP write with Front directional and preserved @26 == 0xAA
        #expect(s1.controlState.audioChannel == .stereo)
        #expect(s1.controlState.vocalBoost == .off)
        #expect(s1.controlState.directionalAudio == .front)
        #expect(s1.controlState.windNoiseReduction == .on)
        #expect(s1.rawCameraStatus.audioDspBlob?.count == 27)
        #expect(s1.rawCameraStatus.audioDspBlob?[26] == 0xAA)

        // Action 6 gracefully skipped unsupported Directional Mic and confirmed Wind NR On + Stereo + Vocal Off
        #expect(s2.controlState.audioChannel == .stereo)
        #expect(s2.controlState.vocalBoost == .off)
        #expect(s2.controlState.windNoiseReduction == .on)
        #expect(s2.rawCameraStatus.audioDspBlob?.count == 26)

        // When camera accepts writes but stops answering readback GET probes, status stays awaiting readback!
        transport.stateByHost["192.168.8.211"]?.answerGetProbes = false
        let windOffPreset = VenueAudioPreset(
            name: "Indoor Quiet",
            audioChannel: .mono,
            vocalBoostEnabled: true,
            windNoiseReductionEnabled: nil
        )
        let pendingResult = await controller.applyVenueAudioPreset(windOffPreset)
        #expect(pendingResult.refusedReason == nil)
        #expect(pendingResult.pendingReadbackCameraNames == ["Pocket 3"])
        #expect(pendingResult.confirmedCameraNames == ["Action 6"])
        #expect(!pendingResult.isFullConfirmedSuccess)

        s1.disconnect()
        s2.disconnect()
    }

    @Test("Codex regressions: post-write DSP GET timeout reports awaiting readback and mid-batch recording aborts remaining writes")
    @MainActor
    func postWriteDSPTimeoutAndMidBatchKitSafetyRecheck() async throws {
        let transport = VenueAudioTestTransport()
        let p3 = KitCamera(nickname: "Pocket 3", family: .djiStation, modelName: "Osmo Pocket 3", modelId: 0x0020, lastKnownHost: "192.168.8.231")
        let a6 = KitCamera(nickname: "Action 6", family: .djiStation, modelName: "Osmo Action 6", modelId: 0x0018, lastKnownHost: "192.168.8.232")
        let controller = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(cameras: [p3, a6])),
            secrets: InMemorySecretStore(),
            timing: DJIStationSession.TimingPolicy(controlReplyTimeout: .milliseconds(200))
        )

        let s1 = try #require(controller.sessions[p3.id])
        let s2 = try #require(controller.sessions[a6.id])
        await s1.connect(explicitHost: p3.lastKnownHost)
        await s2.connect(explicitHost: a6.lastKnownHost)
        pushRecordingStatus(to: "192.168.8.231", transport: transport, recording: false)
        pushRecordingStatus(to: "192.168.8.232", transport: transport, recording: false)

        // 1. Allow ONLY the pre-write 0x02/0xA0 GET (1 reply), time out the post-write confirmation GET.
        // Must report `.acceptedAwaitingReadback` (never false confirmation or false mismatch from pre-write GET!).
        transport.stateByHost["192.168.8.231"]?.maxAudioDspGetReplies = 1
        let dspOnly = VenueAudioPreset(
            name: "Wind Check",
            windNoiseReductionEnabled: true,
            directionalAudio: .front
        )
        let timeoutResult = await controller.applyVenueAudioPreset(dspOnly)
        #expect(timeoutResult.refusedReason == nil)
        #expect(timeoutResult.pendingReadbackCameraNames == ["Pocket 3"])
        #expect(timeoutResult.confirmedCameraNames == ["Action 6"])
        #expect(timeoutResult.failedOutcomes.isEmpty)

        // 2. Mid-batch kit-wide safety recheck: while applying Audio Channel to Pocket 3,
        // Action 6 transitions to `.recording`. Pocket 3 MUST abort before writing Vocal Boost or DSP!
        transport.stateByHost["192.168.8.231"]?.maxAudioDspGetReplies = nil
        transport.stateByHost["192.168.8.231"]?.onParamSet = { pid in
            if pid == CameraParam.audioChannel.rawValue {
                pushRecordingStatus(to: "192.168.8.232", transport: transport, recording: true)
            }
        }
        let handle1 = try #require(transport.handlesByHost["192.168.8.231"])
        handle1.sentFrames.removeAll()

        let multiPreset = VenueAudioPreset(
            name: "Full Venue",
            audioChannel: .spatial,
            vocalBoostEnabled: true,
            windNoiseReductionEnabled: false
        )
        let midBatchResult = await controller.applyVenueAudioPreset(multiPreset)
        let pocketOutcome = midBatchResult.outcomes.first(where: { $0.cameraID == p3.id })
        let failedMidBatch: Bool
        if case .failed(let reason) = pocketOutcome?.status {
            failedMidBatch = reason.contains("recording")
        } else {
            failedMidBatch = false
        }
        #expect(failedMidBatch)
        let sentDSPSet = handle1.sentFrames.contains(where: { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x9F })
        #expect(!sentDSPSet)

        s1.disconnect()
        s2.disconnect()
    }

    @Test("Codex regressions: sampler ignores pre-reset peakHoldSPLdB and preserves microphone clipping")
    func samplerWindowPeakIsolationAndClippingPreservation() {
        // 1. Pre-reset peakHoldSPLdB (104 dB) must NOT contaminate a quiet 54 dB sampling window
        var quietSampler = VenueSoundCheckSampler()
        quietSampler.recordAmbientReading(
            AmbientDecibelReading(
                rmsDBFS: -56.0,
                estimatedSPLdB: 54.0,
                peakHoldSPLdB: 104.0,
                loudnessClass: .quiet,
                windRumbleDetected: false,
                calibrationOffsetDB: 0.0,
                isClipping: false
            )
        )
        let quietRec = quietSampler.makeRecommendation()
        #expect(quietRec.overallLoudness == .quiet)
        #expect(quietRec.observedAmbientDB == 54.0)

        // 2. Clipped transient at moderate estimated SPL (75 dB) MUST remain `.veryLoud`
        var clippedSampler = VenueSoundCheckSampler()
        clippedSampler.recordAmbientReading(
            AmbientDecibelReading(
                rmsDBFS: -35.0,
                estimatedSPLdB: 75.0,
                peakHoldSPLdB: 75.0,
                loudnessClass: .veryLoud,
                windRumbleDetected: false,
                calibrationOffsetDB: 0.0,
                isClipping: true
            )
        )
        let clippedRec = clippedSampler.makeRecommendation()
        #expect(clippedRec.overallLoudness == .veryLoud)
        #expect(clippedRec.vocalBoostEnabled == false)
    }
}

// MARK: - Suite 2: iPad Ambient Decibel Reader (#149)

@Suite("iPad Ambient Decibel Reader (#149)")
struct AmbientDecibelReaderTests {
    @Test("AmbientLoudnessClassifier enforces Quiet/Moderate/Loud/Very Loud thresholds and 3 dB downward hysteresis")
    func loudnessThresholdsAndHysteresis() {
        // Initial cold classification
        #expect(AmbientLoudnessClassifier.classify(estimatedSPLdB: 48.0) == .quiet)
        #expect(AmbientLoudnessClassifier.classify(estimatedSPLdB: 60.0) == .moderate)
        #expect(AmbientLoudnessClassifier.classify(estimatedSPLdB: 80.0) == .loud)
        #expect(AmbientLoudnessClassifier.classify(estimatedSPLdB: 96.0) == .veryLoud)

        // Hysteresis prevents rapid flicker around 60 dB boundary (downward threshold = 57 dB)
        var state: AmbientLoudnessClass = .quiet
        state = AmbientLoudnessClassifier.classify(estimatedSPLdB: 60.5, previous: state)
        #expect(state == .moderate)
        state = AmbientLoudnessClassifier.classify(estimatedSPLdB: 58.0, previous: state)
        #expect(state == .moderate) // Holds inside [57, 60)
        state = AmbientLoudnessClassifier.classify(estimatedSPLdB: 59.5, previous: state)
        #expect(state == .moderate)
        state = AmbientLoudnessClassifier.classify(estimatedSPLdB: 56.5, previous: state)
        #expect(state == .quiet)

        // Hysteresis around 80 dB boundary (downward threshold = 77 dB)
        state = AmbientLoudnessClassifier.classify(estimatedSPLdB: 81.0, previous: state)
        #expect(state == .loud)
        state = AmbientLoudnessClassifier.classify(estimatedSPLdB: 78.0, previous: state)
        #expect(state == .loud)
        state = AmbientLoudnessClassifier.classify(estimatedSPLdB: 76.5, previous: state)
        #expect(state == .moderate)

        // Hysteresis around 96 dB boundary (downward threshold = 93 dB)
        state = AmbientLoudnessClassifier.classify(estimatedSPLdB: 97.0, previous: state)
        #expect(state == .veryLoud)
        state = AmbientLoudnessClassifier.classify(estimatedSPLdB: 94.0, previous: state)
        #expect(state == .veryLoud)
        state = AmbientLoudnessClassifier.classify(estimatedSPLdB: 92.5, previous: state)
        #expect(state == .loud)

        // Clipping flag always escalates to .veryLoud regardless of SPL estimate
        #expect(AmbientLoudnessClassifier.classify(estimatedSPLdB: 72.0, previous: .moderate, isClipping: true) == .veryLoud)
    }

    @Test("AmbientAudioAnalyzer detects low-frequency wind/rumble while ignoring speech tones and DC offset")
    func windRumbleDetectionAndDCRemoval() {
        // 50 Hz low-frequency rumble should yield > 0.65 low-band energy ratio
        let windSamples = makeSineWave(frequencyHz: 50.0, amplitude: 0.2)
        let windMetrics = AmbientAudioAnalyzer.analyze(samples: windSamples, sampleRate: 48_000.0)
        #expect(windMetrics.lowBandEnergyRatio >= 0.75)
        #expect(windMetrics.rmsDBFS > -25.0)
        #expect(!windMetrics.isClipping)

        // 1000 Hz vocal/speech tone should have minimal low-band energy
        let speechSamples = makeSineWave(frequencyHz: 1_000.0, amplitude: 0.2)
        let speechMetrics = AmbientAudioAnalyzer.analyze(samples: speechSamples, sampleRate: 48_000.0)
        #expect(speechMetrics.lowBandEnergyRatio < 0.10)

        // Constant DC offset + 1000 Hz tone must strip DC and NOT falsely flag wind rumble
        let dcBiasedSpeech = makeSineWave(frequencyHz: 1_000.0, amplitude: 0.15, dcOffset: 0.4)
        let dcMetrics = AmbientAudioAnalyzer.analyze(samples: dcBiasedSpeech, sampleRate: 48_000.0)
        #expect(dcMetrics.lowBandEnergyRatio < 0.10)

        // Full-scale clipped wave triggers clipping flag
        let clippedWave = makeSineWave(frequencyHz: 440.0, amplitude: 0.995)
        let clippedMetrics = AmbientAudioAnalyzer.analyze(samples: clippedWave, sampleRate: 48_000.0)
        #expect(clippedMetrics.isClipping)
    }

    @Test("AmbientDecibelMonitor applies calibration offset, tracks peak hold, and stabilizes wind indicator")
    @MainActor
    func monitorCalibrationPeakHoldAndWindHysteresis() async {
        let engine = FakeAmbientDecibelEngine(permissionGranted: true)
        let coordinator = StageCamAudioSessionCoordinator()
        let monitor = AmbientDecibelMonitor(
            engine: engine,
            coordinator: coordinator,
            calibrationOffsetDB: 0.0,
            attackAlpha: 1.0,
            releaseAlpha: 1.0
        )

        await monitor.start()
        #expect(monitor.state == .listening)
        #expect(engine.startCount == 1)

        // Quiet room (-58 dBFS -> 52 dB SPL)
        engine.emit(AmbientAudioFrameMetrics(rmsDBFS: -58.0, peakDBFS: -54.0, lowBandEnergyRatio: 0.1))
        #expect(monitor.currentReading?.loudnessClass == .quiet)
        #expect(monitor.currentReading?.estimatedSPLdB == 52.0)
        #expect(monitor.currentReading?.windRumbleDetected == false)

        // Apply +10 dB calibration offset -> shifts live & peak immediately from 52 -> 62 dB (.moderate)
        monitor.calibrationOffsetDB = 10.0
        #expect(monitor.currentReading?.estimatedSPLdB == 62.0)
        #expect(monitor.peakHoldSPLdB == 62.0)
        #expect(monitor.currentReading?.loudnessClass == .moderate)

        // Out-of-range calibration offset clamps cleanly to [-12, +12]
        monitor.calibrationOffsetDB = 25.0
        #expect(monitor.calibrationOffsetDB == 12.0)
        monitor.calibrationOffsetDB = -25.0
        #expect(monitor.calibrationOffsetDB == -12.0)
        monitor.calibrationOffsetDB = 0.0

        // Loud windy burst -> triggers windRumbleDetected and updates peak hold
        engine.emit(AmbientAudioFrameMetrics(rmsDBFS: -22.0, peakDBFS: -18.0, lowBandEnergyRatio: 0.72))
        #expect(monitor.currentReading?.loudnessClass == .loud)
        #expect(monitor.currentReading?.windRumbleDetected == true)
        #expect(monitor.peakHoldSPLdB == 88.0)

        // Wind hysteresis holds active at 0.55 (> 0.50 release threshold), clears below 0.50
        engine.emit(AmbientAudioFrameMetrics(rmsDBFS: -30.0, peakDBFS: -26.0, lowBandEnergyRatio: 0.55))
        #expect(monitor.currentReading?.windRumbleDetected == true)
        engine.emit(AmbientAudioFrameMetrics(rmsDBFS: -30.0, peakDBFS: -26.0, lowBandEnergyRatio: 0.42))
        #expect(monitor.currentReading?.windRumbleDetected == false)

        // Peak hold stays at 88.0 until resetPeakHold()
        #expect(monitor.peakHoldSPLdB == 88.0)
        monitor.resetPeakHold()
        #expect(monitor.peakHoldSPLdB == 80.0)

        monitor.stop()
        #expect(monitor.state == .idle)
        #expect(engine.stopCount == 1)
    }

    @Test("AmbientDecibelMonitor handles denied microphone permission cleanly with camera-PPM-only fallback")
    @MainActor
    func permissionDeniedFallback() async {
        let engine = FakeAmbientDecibelEngine(permissionGranted: false)
        let coordinator = StageCamAudioSessionCoordinator()
        let monitor = AmbientDecibelMonitor(engine: engine, coordinator: coordinator)

        await monitor.start()
        #expect(monitor.state == .permissionDenied)
        #expect(!monitor.isListening)
        #expect(engine.startCount == 0)
        #expect(monitor.currentReading == nil)

        // Camera-PPM-only Sound Check still produces a complete recommendation when ambient reading is nil
        let camID = UUID()
        let fallbackRec = VenueAudioSoundCheckAdvisor.recommend(
            cameras: [
                CameraSoundCheckObservation(
                    cameraID: camID,
                    nickname: "Pocket 3",
                    modelName: "Osmo Pocket 3",
                    sampleCount: 15,
                    averageDBFS: -14.0,
                    peakDBFS: -4.0
                )
            ],
            ambientReading: monitor.currentReading
        )
        #expect(fallbackRec.overallLoudness == .loud)
        #expect(fallbackRec.vocalBoostEnabled == false)
        #expect(fallbackRec.cameraAssessments.first?.status == .hot)
    }

    @Test("AmbientDecibelMonitor yields AVAudioSession to LTC sync chirp playback and stops on backgrounding")
    @MainActor
    func ltcCoexistenceAndBackgroundStop() async {
        let engine = FakeAmbientDecibelEngine(permissionGranted: true)
        let coordinator = StageCamAudioSessionCoordinator()
        let monitor = AmbientDecibelMonitor(engine: engine, coordinator: coordinator)

        await monitor.start()
        #expect(monitor.state == .listening)
        #expect(engine.isRunning)

        // LTC chirp begins -> monitor MUST stop engine immediately and enter .pausedForLTC
        let ltcOwner = UUID()
        coordinator.beginLTCPlayback(ownerID: ltcOwner)
        #expect(monitor.state == .pausedForLTC)
        #expect(!engine.isRunning)
        #expect(engine.stopCount == 1)

        // LTC chirp finishes -> monitor resumes cleanly
        coordinator.endLTCPlayback(ownerID: ltcOwner)
        // Yield briefly to allow the MainActor resume task to run
        await Task.yield()
        await Task.yield()
        #expect(monitor.state == .listening)
        #expect(engine.isRunning)
        #expect(engine.startCount == 2)

        // Starting while LTC is already playing defers to .pausedForLTC without starting mic
        monitor.stop()
        coordinator.beginLTCPlayback(ownerID: ltcOwner)
        await monitor.start()
        #expect(monitor.state == .pausedForLTC)
        #expect(!engine.isRunning)
        coordinator.endLTCPlayback(ownerID: ltcOwner)
        await Task.yield()
        await Task.yield()
        #expect(monitor.state == .listening)

        // Background entry immediately stops capture and never runs in background
        monitor.handleEnteredBackground()
        #expect(monitor.state == .idle)
        #expect(!engine.isRunning)

        // Codex regression: stop() immediately after endLTCPlayback() cancels queued resume task
        await monitor.start()
        #expect(monitor.state == .listening)
        let startsBeforePause = engine.startCount
        coordinator.beginLTCPlayback(ownerID: ltcOwner)
        #expect(monitor.state == .pausedForLTC)
        coordinator.endLTCPlayback(ownerID: ltcOwner)
        monitor.stop()
        await Task.yield()
        await Task.yield()
        #expect(monitor.state == .idle)
        #expect(!engine.isRunning)
        #expect(engine.startCount == startsBeforePause)
    }
}
