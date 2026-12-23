import Foundation
import OpenCineCameraVocabulary
import OpenCineDJI

/// Stable Codable representation of verified DJI pre-roll Audio Channel modes (`0x02/0x8E` PID `0x0020`).
public enum CameraAudioChannel: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case mono
    case stereo
    case spatial

    public var label: String {
        switch self {
        case .mono: "Mono"
        case .stereo: "Stereo"
        case .spatial: "Spatial"
        }
    }

    public var djiValue: AudioChannel {
        switch self {
        case .mono: .mono
        case .stereo: .stereo
        case .spatial: .spatial
        }
    }

    public init(djiValue: AudioChannel) {
        switch djiValue {
        case .mono: self = .mono
        case .stereo: self = .stereo
        case .spatial: self = .spatial
        }
    }
}

/// Stable Codable representation of verified DJI Pocket Directional Mic patterns (`0x02/0x9F` `@2`).
public enum CameraDirectionalAudio: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case all
    case front
    case frontAndBack

    public var label: String {
        switch self {
        case .all: "All"
        case .front: "Front"
        case .frontAndBack: "Front + Back"
        }
    }

    public var djiValue: DirectionalAudio {
        switch self {
        case .all: .all
        case .front: .front
        case .frontAndBack: .frontAndBack
        }
    }

    public init(djiValue: DirectionalAudio) {
        switch djiValue {
        case .all: self = .all
        case .front: self = .front
        case .frontAndBack: self = .frontAndBack
        }
    }
}

/// Named, persisted venue audio preset storing verified DJI pre-roll DSP settings, per-camera
/// manual gain notes (for on-body adjustment), and observed sound-check metadata.
/// Strictly secret-free and backward-compatible inside `show-kit.json`.
public struct VenueAudioPreset: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var notes: String
    public var audioChannel: CameraAudioChannel?
    public var vocalBoostEnabled: Bool?
    public var windNoiseReductionEnabled: Bool?
    public var directionalAudio: CameraDirectionalAudio?
    /// Manual on-body gain guidance keyed by camera UUID string (`UUID.uuidString`) for clean JSON.
    public var perCameraGainNotes: [String: String]
    /// Observed iPad estimated ambient SPL in dB during sound check, if measured.
    public var observedAmbientDB: Double?
    /// Observed room/stage loudness classification during sound check, if measured.
    public var observedLoudnessClass: AmbientLoudnessClass?
    /// Observed maximum camera PPM peak across sampled cameras in dBFS, if measured.
    public var observedCameraPeakDBFS: Double?
    /// Observed average camera PPM level across sampled cameras in dBFS, if measured.
    public var observedCameraAverageDBFS: Double?
    public var updatedAtUTC: Date

    public init(
        id: UUID = UUID(),
        name: String,
        notes: String = "",
        audioChannel: CameraAudioChannel? = nil,
        vocalBoostEnabled: Bool? = nil,
        windNoiseReductionEnabled: Bool? = nil,
        directionalAudio: CameraDirectionalAudio? = nil,
        perCameraGainNotes: [String: String] = [:],
        observedAmbientDB: Double? = nil,
        observedLoudnessClass: AmbientLoudnessClass? = nil,
        observedCameraPeakDBFS: Double? = nil,
        observedCameraAverageDBFS: Double? = nil,
        updatedAtUTC: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.notes = notes
        self.audioChannel = audioChannel
        self.vocalBoostEnabled = vocalBoostEnabled
        self.windNoiseReductionEnabled = windNoiseReductionEnabled
        self.directionalAudio = directionalAudio
        self.perCameraGainNotes = perCameraGainNotes
        self.observedAmbientDB = observedAmbientDB
        self.observedLoudnessClass = observedLoudnessClass
        self.observedCameraPeakDBFS = observedCameraPeakDBFS
        self.observedCameraAverageDBFS = observedCameraAverageDBFS
        self.updatedAtUTC = updatedAtUTC
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case notes
        case audioChannel
        case vocalBoostEnabled
        case windNoiseReductionEnabled
        case directionalAudio
        case perCameraGainNotes
        case observedAmbientDB
        case observedLoudnessClass
        case observedCameraPeakDBFS
        case observedCameraAverageDBFS
        case updatedAtUTC
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        self.audioChannel = try c.decodeIfPresent(CameraAudioChannel.self, forKey: .audioChannel)
        self.vocalBoostEnabled = try c.decodeIfPresent(Bool.self, forKey: .vocalBoostEnabled)
        self.windNoiseReductionEnabled = try c.decodeIfPresent(Bool.self, forKey: .windNoiseReductionEnabled)
        self.directionalAudio = try c.decodeIfPresent(CameraDirectionalAudio.self, forKey: .directionalAudio)
        self.perCameraGainNotes = try c.decodeIfPresent([String: String].self, forKey: .perCameraGainNotes) ?? [:]
        self.observedAmbientDB = try c.decodeIfPresent(Double.self, forKey: .observedAmbientDB)
        self.observedLoudnessClass = try c.decodeIfPresent(AmbientLoudnessClass.self, forKey: .observedLoudnessClass)
        self.observedCameraPeakDBFS = try c.decodeIfPresent(Double.self, forKey: .observedCameraPeakDBFS)
        self.observedCameraAverageDBFS = try c.decodeIfPresent(Double.self, forKey: .observedCameraAverageDBFS)
        self.updatedAtUTC = try c.decodeIfPresent(Date.self, forKey: .updatedAtUTC) ?? Date(timeIntervalSince1970: 0)
    }

    /// True when at least one verified DJI pre-roll DSP control is configured on this preset.
    public var hasVerifiedDSPSettings: Bool {
        audioChannel != nil
            || vocalBoostEnabled != nil
            || windNoiseReductionEnabled != nil
            || directionalAudio != nil
    }

    /// Concise human-readable summary of verified DSP settings stored in this preset.
    public var dspSummary: String {
        var parts: [String] = []
        if let audioChannel {
            parts.append(audioChannel.label)
        }
        if let vocalBoostEnabled {
            parts.append("Vocal \(vocalBoostEnabled ? "On" : "Off")")
        }
        if let windNoiseReductionEnabled {
            parts.append("Wind NR \(windNoiseReductionEnabled ? "On" : "Off")")
        }
        if let directionalAudio {
            parts.append("Mic \(directionalAudio.label)")
        }
        return parts.isEmpty ? "Gain notes only" : parts.joined(separator: " · ")
    }

    /// Lookup helper for per-camera manual gain guidance keyed by camera `UUID`.
    public func gainNote(for cameraID: UUID) -> String? {
        perCameraGainNotes[cameraID.uuidString]
    }

    /// Mutating helper to set or clear manual gain guidance for a camera `UUID`.
    public mutating func setGainNote(_ note: String?, for cameraID: UUID) {
        let cleaned = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if cleaned.isEmpty {
            perCameraGainNotes.removeValue(forKey: cameraID.uuidString)
        } else {
            perCameraGainNotes[cameraID.uuidString] = String(cleaned.prefix(240))
        }
    }

    /// Returns a sanitized copy with trimmed strings, bounded lengths, and finite numbers.
    public func normalized() -> VenueAudioPreset {
        var copy = self
        copy.name = Self.sanitizedName(copy.name)
        copy.notes = String(copy.notes.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))

        var cleanNotes: [String: String] = [:]
        for (key, value) in copy.perCameraGainNotes {
            let cleanKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanVal = String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(240))
            if !cleanKey.isEmpty && !cleanVal.isEmpty {
                cleanNotes[cleanKey] = cleanVal
            }
        }
        copy.perCameraGainNotes = cleanNotes

        if let amb = copy.observedAmbientDB, !amb.isFinite {
            copy.observedAmbientDB = nil
        }
        if let peak = copy.observedCameraPeakDBFS, !peak.isFinite {
            copy.observedCameraPeakDBFS = nil
        }
        if let avg = copy.observedCameraAverageDBFS, !avg.isFinite {
            copy.observedCameraAverageDBFS = nil
        }
        return copy
    }

    /// Collapses newlines and trims surrounding whitespace without truncating (used for validation).
    public static func cleanedName(_ raw: String) -> String {
        raw
            .components(separatedBy: .newlines)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Sanitizes and clamps a preset name to 60 characters for storage normalization.
    public static func sanitizedName(_ raw: String) -> String {
        String(cleanedName(raw).prefix(60))
    }
}

/// Per-camera PPM loudness classification produced during a 10–15 second Sound Check.
public enum CameraMeterLoudnessStatus: String, CaseIterable, Codable, Equatable, Hashable, Comparable, Sendable {
    case noSignal
    case quiet
    case optimal
    case hot
    case clipping

    private var severityRank: Int {
        switch self {
        case .optimal: 0
        case .noSignal: 1
        case .quiet: 2
        case .hot: 3
        case .clipping: 4
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.severityRank < rhs.severityRank
    }

    public var label: String {
        switch self {
        case .noSignal: "No Signal"
        case .quiet: "Quiet"
        case .optimal: "Optimal"
        case .hot: "Hot"
        case .clipping: "Clipping"
        }
    }
}

/// Aggregated Sound Check PPM reading and manual gain guidance for a single camera.
public struct CameraMeterSampleSummary: Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID { cameraID }
    public let cameraID: UUID
    public let nickname: String
    public let modelName: String
    public let sampleCount: Int
    public let averageDBFS: Double?
    public let peakDBFS: Double?
    public let status: CameraMeterLoudnessStatus
    /// Recommended manual on-body gain adjustment in dB (`-12...+12`), or `nil` when no signal.
    public let recommendedGainDeltaDB: Int?
    /// Operator-actionable manual gain recommendation (never sent as unverified wire bytes).
    public let gainGuidance: String

    public init(
        cameraID: UUID,
        nickname: String,
        modelName: String,
        sampleCount: Int,
        averageDBFS: Double?,
        peakDBFS: Double?,
        status: CameraMeterLoudnessStatus,
        recommendedGainDeltaDB: Int?,
        gainGuidance: String
    ) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.modelName = modelName
        self.sampleCount = sampleCount
        self.averageDBFS = averageDBFS
        self.peakDBFS = peakDBFS
        self.status = status
        self.recommendedGainDeltaDB = recommendedGainDeltaDB
        self.gainGuidance = gainGuidance
    }
}

/// Raw camera PPM measurement input to `VenueAudioSoundCheckAdvisor`.
public struct CameraSoundCheckObservation: Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID { cameraID }
    public let cameraID: UUID
    public let nickname: String
    public let modelName: String
    public let sampleCount: Int
    public let averageDBFS: Double?
    public let peakDBFS: Double?

    public init(
        cameraID: UUID,
        nickname: String,
        modelName: String,
        sampleCount: Int,
        averageDBFS: Double?,
        peakDBFS: Double?
    ) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.modelName = modelName
        self.sampleCount = sampleCount
        self.averageDBFS = averageDBFS
        self.peakDBFS = peakDBFS
    }
}

/// Complete normalization output combining optional iPad ambient dB readings and camera PPM samples.
public struct SoundCheckRecommendation: Equatable, Sendable {
    public let overallLoudness: AmbientLoudnessClass
    public let windRumbleDetected: Bool
    public let audioChannel: CameraAudioChannel
    public let vocalBoostEnabled: Bool
    public let windNoiseReductionEnabled: Bool
    /// Recommended directional pattern on Pocket bodies (`nil` when Wind NR should stay OFF,
    /// because DJI's `0x02/0x9F` `@2` byte couples directional patterns with Wind NR ON).
    public let directionalAudio: CameraDirectionalAudio?
    public let rationale: String
    public let cameraAssessments: [CameraMeterSampleSummary]
    public let observedAmbientDB: Double?
    public let observedCameraPeakDBFS: Double?
    public let observedCameraAverageDBFS: Double?

    public init(
        overallLoudness: AmbientLoudnessClass,
        windRumbleDetected: Bool,
        audioChannel: CameraAudioChannel,
        vocalBoostEnabled: Bool,
        windNoiseReductionEnabled: Bool,
        directionalAudio: CameraDirectionalAudio?,
        rationale: String,
        cameraAssessments: [CameraMeterSampleSummary],
        observedAmbientDB: Double?,
        observedCameraPeakDBFS: Double?,
        observedCameraAverageDBFS: Double?
    ) {
        self.overallLoudness = overallLoudness
        self.windRumbleDetected = windRumbleDetected
        self.audioChannel = audioChannel
        self.vocalBoostEnabled = vocalBoostEnabled
        self.windNoiseReductionEnabled = windNoiseReductionEnabled
        self.directionalAudio = directionalAudio
        self.rationale = rationale
        self.cameraAssessments = cameraAssessments
        self.observedAmbientDB = observedAmbientDB
        self.observedCameraPeakDBFS = observedCameraPeakDBFS
        self.observedCameraAverageDBFS = observedCameraAverageDBFS
    }

    /// Converts this recommendation into a `VenueAudioPreset` ready to apply or save to `ShowKit`.
    public func makePreset(
        name: String,
        notes: String = "",
        existingID: UUID? = nil,
        updatedAtUTC: Date = Date()
    ) -> VenueAudioPreset {
        var gainNotes: [String: String] = [:]
        for item in cameraAssessments where item.status != .noSignal {
            gainNotes[item.cameraID.uuidString] = item.gainGuidance
        }
        let resolvedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? rationale
            : notes
        return VenueAudioPreset(
            id: existingID ?? UUID(),
            name: name,
            notes: resolvedNotes,
            audioChannel: audioChannel,
            vocalBoostEnabled: vocalBoostEnabled,
            windNoiseReductionEnabled: windNoiseReductionEnabled,
            directionalAudio: directionalAudio,
            perCameraGainNotes: gainNotes,
            observedAmbientDB: observedAmbientDB,
            observedLoudnessClass: overallLoudness,
            observedCameraPeakDBFS: observedCameraPeakDBFS,
            observedCameraAverageDBFS: observedCameraAverageDBFS,
            updatedAtUTC: updatedAtUTC
        ).normalized()
    }
}

/// Pure, deterministic Sound Check normalizer classifying per-camera PPM meters and/or
/// iPad ambient SPL into verified DJI pre-roll DSP settings and concrete per-camera gain notes.
public enum VenueAudioSoundCheckAdvisor {
    /// Broadcast PPM classification thresholds (in dBFS).
    public static let clippingPeakThresholdDBFS: Double = -1.5
    public static let hotPeakThresholdDBFS: Double = -6.0
    public static let quietPeakThresholdDBFS: Double = -24.0
    public static let quietAverageThresholdDBFS: Double = -34.0
    /// Target healthy live peak headroom (`-10 dBFS` gives ~10 dB headroom for sudden peaks).
    public static let targetPeakDBFS: Double = -10.0

    /// Classifies a single camera's observed PPM peak/average readings and emits manual gain advice.
    public static func assessCamera(_ observation: CameraSoundCheckObservation) -> CameraMeterSampleSummary {
        guard observation.sampleCount > 0,
              let peak = observation.peakDBFS, peak.isFinite
        else {
            return CameraMeterSampleSummary(
                cameraID: observation.cameraID,
                nickname: observation.nickname,
                modelName: observation.modelName,
                sampleCount: observation.sampleCount,
                averageDBFS: nil,
                peakDBFS: nil,
                status: .noSignal,
                recommendedGainDeltaDB: nil,
                gainGuidance: "No live audio meter readings from \(observation.nickname) — verify mic input."
            )
        }

        let avg = (observation.averageDBFS?.isFinite == true) ? observation.averageDBFS! : peak
        let status: CameraMeterLoudnessStatus
        if peak >= clippingPeakThresholdDBFS {
            status = .clipping
        } else if peak >= hotPeakThresholdDBFS {
            status = .hot
        } else if peak < quietPeakThresholdDBFS || (avg < quietAverageThresholdDBFS && peak < -18.0) {
            status = .quiet
        } else {
            status = .optimal
        }

        let rawDelta = Int((targetPeakDBFS - peak).rounded())
        let clampedDelta = min(max(rawDelta, -12), 12)
        let peakStr = String(format: "%.1f dBFS", peak)
        let avgStr = String(format: "%.1f dBFS", avg)

        let guidance: String
        let finalDelta: Int
        switch status {
        case .clipping:
            let drop = min(max(abs(clampedDelta), 6), 12)
            finalDelta = -drop
            let low = max(6, drop - 2)
            let high = min(12, drop + 1)
            if low == high {
                guidance = "Peaked at \(peakStr) (clipping) — drop \(observation.nickname) on-body gain ~\(drop) dB and re-check."
            } else {
                guidance = "Peaked at \(peakStr) (clipping) — drop \(observation.nickname) on-body gain ~\(low) to \(high) dB and re-check."
            }
        case .hot:
            let drop = min(max(abs(clampedDelta), 3), 6)
            finalDelta = -drop
            let low = max(3, drop - 1)
            let high = min(6, drop + 2)
            guidance = "Peaked at \(peakStr) (hot) — drop \(observation.nickname) on-body gain ~\(low) to \(high) dB for headroom."
        case .quiet:
            let boost = min(max(clampedDelta, 4), 12)
            finalDelta = boost
            let low = max(3, boost - 2)
            let high = min(12, boost + 1)
            guidance = "Averaged \(avgStr), peaked at \(peakStr) (quiet) — raise \(observation.nickname) on-body gain ~\(low) to \(high) dB."
        case .optimal:
            finalDelta = 0
            guidance = "Peaked at \(peakStr), avg \(avgStr) (optimal) — keep \(observation.nickname) on-body gain as-is."
        case .noSignal:
            finalDelta = 0
            guidance = "No live audio meter readings from \(observation.nickname) — verify mic input."
        }

        return CameraMeterSampleSummary(
            cameraID: observation.cameraID,
            nickname: observation.nickname,
            modelName: observation.modelName,
            sampleCount: observation.sampleCount,
            averageDBFS: avg,
            peakDBFS: peak,
            status: status,
            recommendedGainDeltaDB: finalDelta,
            gainGuidance: guidance
        )
    }

    /// Generates a normalized DSP + manual gain recommendation from camera PPM samples,
    /// an optional iPad ambient reading, and an optional wind/rumble flag.
    public static func recommend(
        cameras: [CameraSoundCheckObservation],
        ambientReading: AmbientDecibelReading? = nil,
        windRumbleDetected: Bool = false
    ) -> SoundCheckRecommendation {
        let assessments = cameras.map { assessCamera($0) }
        let activeAssessments = assessments.filter { $0.status != .noSignal }

        let observedPeak = activeAssessments.compactMap(\.peakDBFS).max()
        let observedAvg: Double? = {
            let avgs = activeAssessments.compactMap(\.averageDBFS)
            guard !avgs.isEmpty else { return nil }
            return avgs.reduce(0.0, +) / Double(avgs.count)
        }()

        let effectiveWind = windRumbleDetected || (ambientReading?.windRumbleDetected == true)
        let cameraInferredLoudness = inferLoudnessFromCameras(activeAssessments)
        let overallLoudness = resolveOverallLoudness(
            ambient: ambientReading?.loudnessClass,
            cameraInferred: cameraInferredLoudness
        )

        let audioChannel: CameraAudioChannel = .stereo
        let vocalBoostEnabled: Bool
        let windNoiseReductionEnabled: Bool
        let directionalAudio: CameraDirectionalAudio?
        let rationale: String

        switch overallLoudness {
        case .quiet:
            vocalBoostEnabled = true
            // Quiet speech benefits from Front directional focus on Pocket bodies (which couples
            // with Wind NR ON in DJI's @2 byte) and Vocal Boost ON across all Osmo bodies.
            windNoiseReductionEnabled = true
            directionalAudio = .front
            if effectiveWind {
                rationale = "Quiet room with low-frequency rumble detected — Vocal Boost ON, Stereo, Wind NR ON, and Front directional mic to isolate speech."
            } else {
                rationale = "Quiet speech/acoustic room — Vocal Boost ON, Stereo, and Front directional mic (with Wind NR ON per DJI DSP) for clear dialogue."
            }

        case .moderate:
            vocalBoostEnabled = false
            if effectiveWind {
                windNoiseReductionEnabled = true
                directionalAudio = .front
                rationale = "Moderate room with low-frequency wind/HVAC rumble — Stereo, Vocal Boost OFF, Wind NR ON, and Front directional focus."
            } else {
                windNoiseReductionEnabled = false
                directionalAudio = nil
                rationale = "Moderate room — natural Stereo with Vocal Boost OFF and Wind NR OFF for uncolored sound."
            }

        case .loud:
            vocalBoostEnabled = false
            if effectiveWind {
                windNoiseReductionEnabled = true
                directionalAudio = .all
                rationale = "Loud live music with wind/sub rumble — Stereo, Vocal Boost OFF (prevents midrange harshness), Wind NR ON, and All-direction pickup."
            } else {
                windNoiseReductionEnabled = false
                directionalAudio = nil
                rationale = "Loud live music — Stereo, Vocal Boost OFF, and Wind NR OFF to preserve full-range dynamics; adjust hot cameras on-body."
            }

        case .veryLoud:
            vocalBoostEnabled = false
            if effectiveWind {
                windNoiseReductionEnabled = true
                directionalAudio = .all
                rationale = "Very loud / clipping risk with heavy rumble — Stereo, Vocal Boost OFF, Wind NR ON, All-direction pickup, and reduce on-body camera gain."
            } else {
                windNoiseReductionEnabled = false
                directionalAudio = nil
                rationale = "Very loud / clipping risk — Stereo, Vocal Boost OFF, and Wind NR OFF; drop on-body camera gain 6–12 dB before rolling."
            }
        }

        return SoundCheckRecommendation(
            overallLoudness: overallLoudness,
            windRumbleDetected: effectiveWind,
            audioChannel: audioChannel,
            vocalBoostEnabled: vocalBoostEnabled,
            windNoiseReductionEnabled: windNoiseReductionEnabled,
            directionalAudio: directionalAudio,
            rationale: rationale,
            cameraAssessments: assessments,
            observedAmbientDB: ambientReading?.estimatedSPLdB,
            observedCameraPeakDBFS: observedPeak,
            observedCameraAverageDBFS: observedAvg
        )
    }

    private static func inferLoudnessFromCameras(_ assessments: [CameraMeterSampleSummary]) -> AmbientLoudnessClass? {
        guard !assessments.isEmpty else { return nil }
        if assessments.contains(where: { $0.status == .clipping }) {
            return .veryLoud
        }
        if assessments.contains(where: { $0.status == .hot }) {
            return .loud
        }
        if assessments.allSatisfy({ $0.status == .quiet }) {
            return .quiet
        }
        return .moderate
    }

    private static func resolveOverallLoudness(
        ambient: AmbientLoudnessClass?,
        cameraInferred: AmbientLoudnessClass?
    ) -> AmbientLoudnessClass {
        switch (ambient, cameraInferred) {
        case (nil, nil):
            return .moderate
        case let (amb?, nil):
            return amb
        case let (nil, cam?):
            return cam
        case let (amb?, cam?):
            // Take the louder severity so clipping on a stage camera is never downgraded by a
            // quieter FOH iPad position, and a loud room is never masked by a padded camera.
            return rank(amb) >= rank(cam) ? amb : cam
        }
    }

    private static func rank(_ c: AmbientLoudnessClass) -> Int {
        switch c {
        case .quiet: 0
        case .moderate: 1
        case .loud: 2
        case .veryLoud: 3
        }
    }
}

/// Accumulates 10–15 second live camera PPM + optional iPad ambient samples for Sound Check.
public struct VenueSoundCheckSampler: Equatable, Sendable {
    private struct CameraAccumulator: Equatable, Sendable {
        var nickname: String
        var modelName: String
        var sampleCount: Int = 0
        var sumDBFS: Double = 0
        var peakDBFS: Double = -Double.infinity
    }

    private var cameras: [UUID: CameraAccumulator] = [:]
    private var orderedCameraIDs: [UUID] = []
    private var latestAmbientReading: AmbientDecibelReading?
    private var peakAmbientSPLdB: Double?
    private var windRumbleSeen: Bool = false
    private var ambientClippingSeen: Bool = false

    public init() {}

    public mutating func reset() {
        cameras.removeAll()
        orderedCameraIDs.removeAll()
        latestAmbientReading = nil
        peakAmbientSPLdB = nil
        windRumbleSeen = false
        ambientClippingSeen = false
    }

    /// Registers a connected camera even before its first PPM sample arrives so silent cameras
    /// surface honestly as `.noSignal`.
    public mutating func registerCamera(id: UUID, nickname: String, modelName: String) {
        if cameras[id] == nil {
            cameras[id] = CameraAccumulator(nickname: nickname, modelName: modelName)
            orderedCameraIDs.append(id)
        } else {
            cameras[id]?.nickname = nickname
            cameras[id]?.modelName = modelName
        }
    }

    /// Records one instantaneous camera PPM reading. Ignores `nil` / non-finite channel values.
    public mutating func recordCameraLevel(
        cameraID: UUID,
        nickname: String,
        modelName: String,
        level: AudioChannelLevel?
    ) {
        registerCamera(id: cameraID, nickname: nickname, modelName: modelName)
        guard let level else { return }

        let instantCandidates = [level.leftDBFS, level.rightDBFS].compactMap { v -> Double? in
            guard let v, v.isFinite else { return nil }
            return v
        }
        let peakCandidates = [level.leftDBFS, level.rightDBFS, level.leftPeakDBFS, level.rightPeakDBFS].compactMap { v -> Double? in
            guard let v, v.isFinite else { return nil }
            return v
        }
        guard let instant = instantCandidates.max() ?? peakCandidates.max(),
              let peak = peakCandidates.max()
        else {
            return
        }

        cameras[cameraID]?.sampleCount += 1
        cameras[cameraID]?.sumDBFS += instant
        if let existingPeak = cameras[cameraID]?.peakDBFS {
            cameras[cameraID]?.peakDBFS = max(existingPeak, peak)
        }
    }

    /// Records an iPad ambient decibel sample during the sound-check window.
    public mutating func recordAmbientReading(_ reading: AmbientDecibelReading) {
        latestAmbientReading = reading
        if let existing = peakAmbientSPLdB {
            peakAmbientSPLdB = max(existing, reading.estimatedSPLdB)
        } else {
            peakAmbientSPLdB = reading.estimatedSPLdB
        }
        if reading.windRumbleDetected {
            windRumbleSeen = true
        }
        if reading.isClipping || reading.rmsDBFS >= -3.0 {
            ambientClippingSeen = true
        }
    }

    public var hasAnySamples: Bool {
        latestAmbientReading != nil || cameras.values.contains(where: { $0.sampleCount > 0 })
    }

    public var observations: [CameraSoundCheckObservation] {
        orderedCameraIDs.compactMap { id in
            guard let acc = cameras[id] else { return nil }
            let avg = acc.sampleCount > 0 ? acc.sumDBFS / Double(acc.sampleCount) : nil
            let peak = acc.sampleCount > 0 && acc.peakDBFS.isFinite ? acc.peakDBFS : nil
            return CameraSoundCheckObservation(
                cameraID: id,
                nickname: acc.nickname,
                modelName: acc.modelName,
                sampleCount: acc.sampleCount,
                averageDBFS: avg,
                peakDBFS: peak
            )
        }
    }

    /// Produces a `SoundCheckRecommendation` from all accumulated camera and ambient samples.
    public func makeRecommendation() -> SoundCheckRecommendation {
        let effectiveAmbient: AmbientDecibelReading?
        if let latest = latestAmbientReading {
            // Use ONLY peaks observed within this sampling window (never pre-reset `peakHoldSPLdB`).
            let windowPeakSPL = peakAmbientSPLdB ?? latest.estimatedSPLdB
            let peakClass = AmbientLoudnessClassifier.classify(
                estimatedSPLdB: windowPeakSPL,
                previous: nil,
                isClipping: ambientClippingSeen || latest.isClipping
            )
            effectiveAmbient = AmbientDecibelReading(
                rmsDBFS: latest.rmsDBFS,
                estimatedSPLdB: windowPeakSPL,
                peakHoldSPLdB: windowPeakSPL,
                loudnessClass: peakClass,
                windRumbleDetected: windRumbleSeen || latest.windRumbleDetected,
                calibrationOffsetDB: latest.calibrationOffsetDB,
                isClipping: ambientClippingSeen || latest.isClipping
            )
        } else {
            effectiveAmbient = nil
        }

        return VenueAudioSoundCheckAdvisor.recommend(
            cameras: observations,
            ambientReading: effectiveAmbient,
            windRumbleDetected: windRumbleSeen
        )
    }
}

/// Per-camera status after attempting to push a `VenueAudioPreset`'s verified DJI pre-roll controls.
public enum VenueAudioCameraApplyStatus: Equatable, Hashable, Sendable {
    /// Every requested setting was acknowledged AND verified by fresh camera readback.
    case confirmed(appliedControls: [String], notes: [String])
    /// Every requested setting returned `0x00` ACK, awaiting fresh camera telemetry readback.
    case acceptedAwaitingReadback(appliedControls: [String], notes: [String])
    /// Camera was skipped safely (e.g., offline, busy, non-DJI body, or no supported DSP controls).
    case skipped(reason: String)
    /// One or more writes were refused, timed out, or failed transport delivery.
    case failed(reason: String)
}

/// Per-camera outcome record inside `VenueAudioPresetApplyResult`.
public struct VenueAudioCameraApplyOutcome: Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID { cameraID }
    public let cameraID: UUID
    public let nickname: String
    public let status: VenueAudioCameraApplyStatus

    public init(cameraID: UUID, nickname: String, status: VenueAudioCameraApplyStatus) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.status = status
    }
}

/// Aggregate result of applying a `VenueAudioPreset` across idle connected DJI cameras.
public struct VenueAudioPresetApplyResult: Equatable, Sendable {
    public let presetName: String
    /// Non-nil when the entire batch was refused upfront (e.g., hard recording-safety guard
    /// triggered because a connected camera is recording or in unknown recording state).
    public let refusedReason: String?
    public let outcomes: [VenueAudioCameraApplyOutcome]

    public init(
        presetName: String,
        refusedReason: String? = nil,
        outcomes: [VenueAudioCameraApplyOutcome] = []
    ) {
        self.presetName = presetName
        self.refusedReason = refusedReason
        self.outcomes = outcomes
    }

    public var confirmedCameraNames: [String] {
        outcomes.compactMap {
            if case .confirmed = $0.status { return $0.nickname }
            return nil
        }
    }

    public var pendingReadbackCameraNames: [String] {
        outcomes.compactMap {
            if case .acceptedAwaitingReadback = $0.status { return $0.nickname }
            return nil
        }
    }

    public var failedOutcomes: [VenueAudioCameraApplyOutcome] {
        outcomes.filter {
            if case .failed = $0.status { return true }
            return false
        }
    }

    public var skippedOutcomes: [VenueAudioCameraApplyOutcome] {
        outcomes.filter {
            if case .skipped = $0.status { return true }
            return false
        }
    }

    public var isFullConfirmedSuccess: Bool {
        refusedReason == nil
            && !confirmedCameraNames.isEmpty
            && pendingReadbackCameraNames.isEmpty
            && failedOutcomes.isEmpty
    }

    public var summary: String {
        if let refusedReason {
            return refusedReason
        }
        var parts: [String] = []
        if !confirmedCameraNames.isEmpty {
            let count = confirmedCameraNames.count
            parts.append("Confirmed \(presetName) on \(count) camera\(count == 1 ? "" : "s")")
        }
        if !pendingReadbackCameraNames.isEmpty {
            let count = pendingReadbackCameraNames.count
            let verb = confirmedCameraNames.isEmpty ? "Requested \(presetName) on" : "awaiting readback on"
            parts.append("\(verb) \(count) camera\(count == 1 ? "" : "s")")
        }
        if !failedOutcomes.isEmpty {
            parts.append("failed on \(failedOutcomes.count)")
        }
        if !skippedOutcomes.isEmpty {
            parts.append("skipped \(skippedOutcomes.count)")
        }
        if parts.isEmpty {
            return "No idle connected DJI cameras available for \(presetName)."
        }
        return parts.joined(separator: "; ") + "."
    }
}
