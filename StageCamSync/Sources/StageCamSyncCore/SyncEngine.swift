import Foundation

/// How a clip's timeline sync offset was determined.
public enum SyncMethod: String, Codable, Equatable, Hashable, Sendable {
    case embeddedTimecode = "embedded_timecode"
    case broadcastWaveTimecode = "bwf_timecode"
    case clipSidecarTimecode = "clip_sidecar_timecode"
    case ltcAudioChirp = "ltc_audio_chirp"
    case audioCrossCorrelation = "audio_cross_correlation"
    case sidecarTakeTimecode = "show_take_timecode"
    case sidecarUTCFallback = "show_take_utc_fallback"
    case unalignedOrigin = "unaligned_origin"
}

/// Configuration for `SyncEngine`.
public struct SyncConfiguration: Equatable, Sendable {
    /// Default bounded audio analysis window per clip (180 seconds) so long multi-camera recordings
    /// stay memory-bounded while still covering opening LTC chirps and audio correlation.
    public static let defaultMaxAudioAnalysisSeconds: Double = 180.0
    /// Default LRU memory budget (64 MiB) for cached mono 48 kHz correlation audio buffers.
    public static let defaultMaxAudioCacheBytes: Int = 64 * 1024 * 1024

    /// Target timeline frame rate. When `nil`, inferred from `show-take.json` / inspected clips (default 30 fps).
    public var targetFrameRate: LTCFrameRate?
    /// Explicit angle label overrides keyed by clip filename or canonical path.
    public var angleNameOverrides: [String: String]
    /// Preferred master audio angle name or clip filename (e.g., `"Zoom H4"`).
    public var masterAudioPreference: String?
    /// Minimum audio cross-correlation confidence required to accept Layer 3 alignment.
    public var minimumAudioCorrelationConfidence: Double
    /// Maximum audio window (in seconds) decoded per clip for LTC / audio correlation (`nil` = full clip).
    public var maxAudioAnalysisSeconds: Double?
    /// Explicit byte budget for Layer 3 cached mono correlation buffers (enforced via LRU eviction).
    public var maxAudioCacheBytes: Int
    /// When `true`, never override an outlier or zero-based embedded timecode with LTC/audio correlation.
    public var strictEmbeddedTimecode: Bool

    public init(
        targetFrameRate: LTCFrameRate? = nil,
        angleNameOverrides: [String: String] = [:],
        masterAudioPreference: String? = nil,
        minimumAudioCorrelationConfidence: Double = 0.25,
        maxAudioAnalysisSeconds: Double? = SyncConfiguration.defaultMaxAudioAnalysisSeconds,
        maxAudioCacheBytes: Int = SyncConfiguration.defaultMaxAudioCacheBytes,
        strictEmbeddedTimecode: Bool = false
    ) {
        self.targetFrameRate = targetFrameRate
        self.angleNameOverrides = angleNameOverrides
        self.masterAudioPreference = masterAudioPreference
        self.minimumAudioCorrelationConfidence = minimumAudioCorrelationConfidence
        self.maxAudioAnalysisSeconds = maxAudioAnalysisSeconds
        self.maxAudioCacheBytes = max(0, maxAudioCacheBytes)
        self.strictEmbeddedTimecode = strictEmbeddedTimecode
    }
}

/// One synchronized clip placed on its angle's multicam timeline.
public struct SyncedClipSegment: Codable, Equatable, Sendable {
    public let clip: InspectedMediaClip
    public let angleID: String
    public let angleName: String
    public let matchedCameraID: UUID?
    public let method: SyncMethod
    /// Exact frame offset from the multicam's `timelineStart` (`>= 0`).
    public let offsetFrames: Int64
    /// Exact rational offset from the multicam's `timelineStart`.
    public let offsetTime: RationalTime
    /// Sub-frame offset in seconds measured prior to frame quantization.
    public let rawOffsetSeconds: Double
    /// Frame-quantized clip duration (`>= 1` frame).
    public let durationFrames: Int64
    public let durationTime: RationalTime
    /// Native media start timecode for `<asset start="...">` and `<asset-clip start="...">`.
    public let assetMediaStart: RationalTime
    /// Effective SMPTE start timecode on the common synchronized clock.
    public let syncedStartTimecode: SMPTETimecode
    /// Confidence in `[0, 1]`.
    public let confidence: Double
    /// Measured crystal drift in ppm when start and end LTC chirps were decoded.
    public let estimatedDriftPPM: Double?
    /// Diagnostic notes (e.g., audio correlation score, outlier fallback reason).
    public let notes: [String]
}

/// One labeled angle inside the Final Cut Pro `<multicam>` container (supports split-file segments).
public struct SyncedAngle: Codable, Equatable, Sendable {
    public let angleID: String
    public let name: String
    public let vendor: MediaVendor
    public let matchedCameraID: UUID?
    public let isAudioOnly: Bool
    public let segments: [SyncedClipSegment]
}

/// Cue marker projected onto the synchronized multicam timeline.
public struct SyncedCueMarker: Codable, Equatable, Sendable {
    public let id: UUID
    public let label: String
    public let note: String?
    /// Frame offset from the multicam timeline start (`>= 0`).
    public let offsetFrames: Int64
    public let offsetTime: RationalTime
    public let originalElapsedSeconds: Double
    public let cueType: ShowCueType?
    public let rangeStartOffsetFrames: Int64?
    public let rangeEndOffsetFrames: Int64?

    public init(
        id: UUID,
        label: String,
        note: String?,
        offsetFrames: Int64,
        offsetTime: RationalTime,
        originalElapsedSeconds: Double,
        cueType: ShowCueType? = nil,
        rangeStartOffsetFrames: Int64? = nil,
        rangeEndOffsetFrames: Int64? = nil
    ) {
        self.id = id
        self.label = label
        self.note = note
        self.offsetFrames = offsetFrames
        self.offsetTime = offsetTime
        self.originalElapsedSeconds = originalElapsedSeconds
        self.cueType = cueType
        self.rangeStartOffsetFrames = rangeStartOffsetFrames
        self.rangeEndOffsetFrames = rangeEndOffsetFrames
    }

    private enum CodingKeys: String, CodingKey {
        case id, label, note, offsetFrames, offsetTime, originalElapsedSeconds
        case cueType, rangeStartOffsetFrames, rangeEndOffsetFrames
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.label = try c.decode(String.self, forKey: .label)
        self.note = try c.decodeIfPresent(String.self, forKey: .note)
        self.offsetFrames = try c.decode(Int64.self, forKey: .offsetFrames)
        self.offsetTime = try c.decode(RationalTime.self, forKey: .offsetTime)
        self.originalElapsedSeconds = try c.decode(Double.self, forKey: .originalElapsedSeconds)
        self.cueType = try c.decodeIfPresent(ShowCueType.self, forKey: .cueType)
        self.rangeStartOffsetFrames = try c.decodeIfPresent(Int64.self, forKey: .rangeStartOffsetFrames)
        self.rangeEndOffsetFrames = try c.decodeIfPresent(Int64.self, forKey: .rangeEndOffsetFrames)
    }
}

/// Live switcher / director angle-switch decision projected onto the synchronized multicam timeline.
public struct SyncedDirectorCut: Codable, Equatable, Sendable {
    public let id: UUID
    public let targetCameraID: UUID
    /// Resolved `SyncedAngle.angleID`, or `nil` when the requested camera's media was not imported.
    public let targetAngleID: String?
    public let targetAngleName: String
    public let previousAngleID: String?
    /// Frame offset from the multicam timeline start (`>= 0`).
    public let offsetFrames: Int64
    public let offsetTime: RationalTime
    public let originalElapsedSeconds: Double
    public let transitionStyle: LiveDirectorTransitionStyle
    public let transitionDurationFrames: Int64?
    public let transitionDurationTime: RationalTime?
    public let latencyOffsetSeconds: Double?
    public let reason: String
    public let isWideSafetyFallback: Bool
    public let requestedLensLabel: String?

    public init(
        id: UUID,
        targetCameraID: UUID,
        targetAngleID: String?,
        targetAngleName: String,
        previousAngleID: String? = nil,
        offsetFrames: Int64,
        offsetTime: RationalTime,
        originalElapsedSeconds: Double,
        transitionStyle: LiveDirectorTransitionStyle = .cut,
        transitionDurationFrames: Int64? = nil,
        transitionDurationTime: RationalTime? = nil,
        latencyOffsetSeconds: Double? = nil,
        reason: String = "",
        isWideSafetyFallback: Bool = false,
        requestedLensLabel: String? = nil
    ) {
        self.id = id
        self.targetCameraID = targetCameraID
        self.targetAngleID = targetAngleID
        self.targetAngleName = targetAngleName
        self.previousAngleID = previousAngleID
        self.offsetFrames = offsetFrames
        self.offsetTime = offsetTime
        self.originalElapsedSeconds = originalElapsedSeconds
        self.transitionStyle = transitionStyle
        self.transitionDurationFrames = transitionDurationFrames
        self.transitionDurationTime = transitionDurationTime
        self.latencyOffsetSeconds = latencyOffsetSeconds
        self.reason = reason
        self.isWideSafetyFallback = isWideSafetyFallback
        self.requestedLensLabel = requestedLensLabel
    }

    public var isResolvedAngle: Bool {
        targetAngleID != nil
    }

    public var fcpxmlMarkerValue: String {
        let base: String
        if targetAngleID == nil {
            base = "[Missing Angle] \(targetAngleName)"
        } else if isWideSafetyFallback {
            base = "[Safety Wide] \(targetAngleName)"
        } else if transitionStyle == .dissolve {
            let secs = transitionDurationTime?.seconds ?? 0.5
            base = String(format: "Dissolve (%.2gs): %@", locale: Locale(identifier: "en_US_POSIX"), secs, targetAngleName)
        } else {
            base = "Switch: \(targetAngleName)"
        }
        if let lens = requestedLensLabel, !lens.isEmpty {
            return "\(base) (\(lens))"
        }
        return base
    }

    public var fcpxmlMarkerNote: String {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String] = []
        if !trimmed.isEmpty {
            parts.append("Reason: \(trimmed)")
        }
        if targetAngleID == nil {
            parts.append("Unresolved: source media for this angle was not imported")
        }
        if transitionStyle == .dissolve {
            let secs = transitionDurationTime?.seconds ?? 0.5
            parts.append(String(format: "Transition: dissolve %.2fs", locale: Locale(identifier: "en_US_POSIX"), secs))
        }
        if let lat = latencyOffsetSeconds, lat > 0 {
            parts.append(String(format: "Latency Offset: -%.2fs", locale: Locale(identifier: "en_US_POSIX"), lat))
        }
        if isWideSafetyFallback {
            parts.append("Fallback: wide-safety")
        }
        return parts.joined(separator: " | ")
    }
}

/// Complete deterministic output of `SyncEngine.synchronize(...)`.
public struct SyncPlan: Codable, Equatable, Sendable {
    public let showTitle: String
    public let takeID: UUID?
    public let frameRate: LTCFrameRate
    public let frameDuration: RationalTime
    /// Multicam sequence start timecode (`tcStart`).
    public let timelineStartTimecode: SMPTETimecode
    public let timelineStartTime: RationalTime
    /// Total duration of the synchronized multicam timeline in frames and rational time.
    public let totalDurationFrames: Int64
    public let totalDuration: RationalTime
    public let angles: [SyncedAngle]
    public let primaryVideoAngleID: String?
    public let primaryAudioAngleID: String?
    public let markers: [SyncedCueMarker]
    public let directorCuts: [SyncedDirectorCut]
    public let warnings: [String]

    public init(
        showTitle: String,
        takeID: UUID?,
        frameRate: LTCFrameRate,
        frameDuration: RationalTime,
        timelineStartTimecode: SMPTETimecode,
        timelineStartTime: RationalTime,
        totalDurationFrames: Int64,
        totalDuration: RationalTime,
        angles: [SyncedAngle],
        primaryVideoAngleID: String?,
        primaryAudioAngleID: String?,
        markers: [SyncedCueMarker],
        directorCuts: [SyncedDirectorCut] = [],
        warnings: [String]
    ) {
        self.showTitle = showTitle
        self.takeID = takeID
        self.frameRate = frameRate
        self.frameDuration = frameDuration
        self.timelineStartTimecode = timelineStartTimecode
        self.timelineStartTime = timelineStartTime
        self.totalDurationFrames = totalDurationFrames
        self.totalDuration = totalDuration
        self.angles = angles
        self.primaryVideoAngleID = primaryVideoAngleID
        self.primaryAudioAngleID = primaryAudioAngleID
        self.markers = markers
        self.directorCuts = directorCuts
        self.warnings = warnings
    }

    private enum CodingKeys: String, CodingKey {
        case showTitle, takeID, frameRate, frameDuration
        case timelineStartTimecode, timelineStartTime
        case totalDurationFrames, totalDuration, angles
        case primaryVideoAngleID, primaryAudioAngleID
        case markers, directorCuts, warnings
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.showTitle = try c.decode(String.self, forKey: .showTitle)
        self.takeID = try c.decodeIfPresent(UUID.self, forKey: .takeID)
        self.frameRate = try c.decode(LTCFrameRate.self, forKey: .frameRate)
        self.frameDuration = try c.decode(RationalTime.self, forKey: .frameDuration)
        self.timelineStartTimecode = try c.decode(SMPTETimecode.self, forKey: .timelineStartTimecode)
        self.timelineStartTime = try c.decode(RationalTime.self, forKey: .timelineStartTime)
        self.totalDurationFrames = try c.decode(Int64.self, forKey: .totalDurationFrames)
        self.totalDuration = try c.decode(RationalTime.self, forKey: .totalDuration)
        self.angles = try c.decode([SyncedAngle].self, forKey: .angles)
        self.primaryVideoAngleID = try c.decodeIfPresent(String.self, forKey: .primaryVideoAngleID)
        self.primaryAudioAngleID = try c.decodeIfPresent(String.self, forKey: .primaryAudioAngleID)
        self.markers = try c.decodeIfPresent([SyncedCueMarker].self, forKey: .markers) ?? []
        self.directorCuts = try c.decodeIfPresent([SyncedDirectorCut].self, forKey: .directorCuts) ?? []
        self.warnings = try c.decodeIfPresent([String].self, forKey: .warnings) ?? []
    }
}

public enum SyncEngineError: Error, LocalizedError, Equatable, Sendable {
    case noClipsProvided
    case clipHasZeroDuration(String)

    public var errorDescription: String? {
        switch self {
        case .noClipsProvided:
            "At least one media clip is required to compute a multicam sync plan."
        case .clipHasZeroDuration(let name):
            "Media clip '\(name)' reported zero duration and cannot be placed on a timeline."
        }
    }
}

/// Deterministic multi-layer post-production sync engine for macOS.
public enum SyncEngine {
    /// Synchronizes multi-vendor clips alongside an optional StageCam `show-take.json` sidecar.
    public static func synchronize(
        clipURLs: [URL],
        takeSidecar: ShowTakeSidecar? = nil,
        configuration: SyncConfiguration = SyncConfiguration()
    ) async throws -> SyncPlan {
        try await synchronizeWithCacheMetrics(
            clipURLs: clipURLs,
            takeSidecar: takeSidecar,
            configuration: configuration
        ).plan
    }

    /// Synchronizes multi-vendor clips while returning Layer 3 bounded-cache memory accounting.
    public static func synchronizeWithCacheMetrics(
        clipURLs: [URL],
        takeSidecar: ShowTakeSidecar? = nil,
        configuration: SyncConfiguration = SyncConfiguration()
    ) async throws -> (plan: SyncPlan, audioCacheMetrics: AudioBufferCacheMetrics) {
        let discovered = try MediaInspector.discoverClips(at: clipURLs)
        guard !discovered.isEmpty else {
            throw SyncEngineError.noClipsProvided
        }

        // Step 1: Infer preliminary frame rate from configuration / show-take.json.
        let initialRate = configuration.targetFrameRate ?? inferFrameRate(from: takeSidecar, clips: [])

        // Step 2: Inspect every clip's metadata, container timecode, and tracks.
        var inspected: [InspectedMediaClip] = []
        inspected.reserveCapacity(discovered.count)
        for url in discovered {
            let clip = try await MediaInspector.inspect(url: url, fallbackFrameRate: initialRate)
            guard clip.durationSeconds > 0 else {
                throw SyncEngineError.clipHasZeroDuration(clip.fileName)
            }
            inspected.append(clip)
        }

        let targetRate = configuration.targetFrameRate ?? inferFrameRate(from: takeSidecar, clips: inspected)
        let frameDur = targetRate.frameDuration
        let fps = targetRate.exactFramesPerSecond
        let daySeconds = Double(targetRate.framesPer24Hours) / fps

        // Step 3: Match clips to `show-take.json` camera records deterministically.
        let matchedCameras = matchCameras(clips: inspected, take: takeSidecar, overrides: configuration.angleNameOverrides)

        // Step 4: Scan bounded audio windows per clip for Layer 2 LTC, immediately releasing
        // multi-channel PCM buffers after decoding so long multi-camera takes stay memory-bounded.
        var clipsWithReadableAudio: Set<Int> = []
        var ltcMeasurements: [Int: LTCSyncMeasurement] = [:]

        for index in inspected.indices where inspected[index].hasAudio {
            if let buffer = try? await MediaInspector.extractAudio(
                from: inspected[index].url,
                maxDurationSeconds: configuration.maxAudioAnalysisSeconds
            ), buffer.frameCount > 0 {
                clipsWithReadableAudio.insert(index)
                if let measurement = LTCDecoder.measureSync(
                    channels: buffer.channels,
                    sampleRate: buffer.sampleRate,
                    preferredFrameRate: targetRate
                ) {
                    ltcMeasurements[index] = measurement
                }
            }
        }

        // Step 5: Compute initial SMPTE clock anchor for clips with Layer 1 (embedded TC) or Layer 2 (LTC).
        struct ClipAnchor {
            var timelineStartSeconds: Double
            var method: SyncMethod
            var confidence: Double
            var driftPPM: Double?
            var notes: [String]
        }

        var anchors: [Int: ClipAnchor] = [:]
        var warnings: [String] = []

        for index in inspected.indices {
            let clip = inspected[index]
            if let embedded = clip.embeddedTimecode {
                let sec = embedded.exactSecondsSinceMidnight
                let method: SyncMethod
                switch embedded.source {
                case .quickTimeTrack: method = .embeddedTimecode
                case .broadcastWaveBEXT: method = .broadcastWaveTimecode
                case .clipSidecarFile: method = .clipSidecarTimecode
                }
                var notes = ["Embedded \(embedded.source.rawValue) TC \(embedded.timecode.formatted) @ \(embedded.frameRate.displayLabel)"]
                var drift: Double?
                if let ltc = ltcMeasurements[index] {
                    drift = ltc.estimatedDriftPPM
                    if let d = drift {
                        notes.append(String(format: "LTC drift check %.1f ppm", d))
                    }
                }
                anchors[index] = ClipAnchor(
                    timelineStartSeconds: sec,
                    method: method,
                    confidence: 1.0,
                    driftPPM: drift,
                    notes: notes
                )
            } else if let ltc = ltcMeasurements[index] {
                var notes = [
                    "Decoded \(ltc.validFrameCount) LTC frames (ch \(ltc.channelIndex)): first \(ltc.firstDecodedFrame.timecode.formatted) at \(String(format: "%.4fs", ltc.firstDecodedFrame.startSeconds))",
                ]
                if let drift = ltc.estimatedDriftPPM {
                    notes.append(String(format: "Estimated drift %.1f ppm", drift))
                }
                anchors[index] = ClipAnchor(
                    timelineStartSeconds: ltc.clipStartSeconds,
                    method: .ltcAudioChirp,
                    confidence: ltc.confidence,
                    driftPPM: ltc.estimatedDriftPPM,
                    notes: notes
                )
            }
        }

        // Step 5a: When all embedded TC clips sit near unjammed `00:00:00:00` (< 10s), check if
        // reliable multi-frame LTC locks OR waveform cross-correlation establish real relative
        // offsets (unless strictEmbeddedTimecode is active).
        var deferredZeroTCFallbacks: [Int: ClipAnchor] = [:]
        if !configuration.strictEmbeddedTimecode {
            let embeddedIndices = anchors.keys.filter { idx in
                let m = anchors[idx]!.method
                return m == .embeddedTimecode || m == .broadcastWaveTimecode
            }.sorted()
            let allEmbeddedNearZero = !embeddedIndices.isEmpty && embeddedIndices.allSatisfy {
                abs(anchors[$0]!.timelineStartSeconds) < 10.0
            }
            let reliableLTCIndices = ltcMeasurements.keys.filter {
                (ltcMeasurements[$0]?.validFrameCount ?? 0) >= 2
            }.sorted()

            if allEmbeddedNearZero && reliableLTCIndices.count >= 2 {
                var ltcDisagreesWithZeroTC = false
                for idx in reliableLTCIndices {
                    if let ltc = ltcMeasurements[idx], abs(ltc.clipStartSeconds) > 60.0 {
                        ltcDisagreesWithZeroTC = true
                        break
                    }
                }
                if !ltcDisagreesWithZeroTC, let first = reliableLTCIndices.first {
                    let baseLTC = ltcMeasurements[first]!.clipStartSeconds
                    let baseEmb = anchors[first]?.timelineStartSeconds ?? 0
                    for idx in reliableLTCIndices.dropFirst() {
                        let dLTC = unwrappedDelta(ltcMeasurements[idx]!.clipStartSeconds - baseLTC, daySeconds: daySeconds)
                        let dEmb = unwrappedDelta((anchors[idx]?.timelineStartSeconds ?? 0) - baseEmb, daySeconds: daySeconds)
                        if abs(dLTC - dEmb) > 0.1 {
                            ltcDisagreesWithZeroTC = true
                            break
                        }
                    }
                }

                if ltcDisagreesWithZeroTC {
                    warnings.append("Detected unjammed zero-based embedded timecodes across cameras; synchronizing via decoded LTC audio chirps instead.")
                    for idx in embeddedIndices {
                        if let ltc = ltcMeasurements[idx], ltc.validFrameCount >= 2 {
                            var notes = [
                                "Promoted LTC over unjammed 00:00:00:00 embedded TC (\(ltc.validFrameCount) frames, ch \(ltc.channelIndex))",
                            ]
                            if let drift = ltc.estimatedDriftPPM {
                                notes.append(String(format: "Estimated drift %.1f ppm", drift))
                            }
                            anchors[idx] = ClipAnchor(
                                timelineStartSeconds: ltc.clipStartSeconds,
                                method: .ltcAudioChirp,
                                confidence: ltc.confidence,
                                driftPPM: ltc.estimatedDriftPPM,
                                notes: notes
                            )
                        } else if clipsWithReadableAudio.contains(idx) {
                            anchors.removeValue(forKey: idx)
                        }
                    }
                }
            } else if allEmbeddedNearZero && embeddedIndices.count >= 2 {
                // No LTC available, yet multiple cameras share unjammed `00:00:00:00` embedded TC:
                // keep the deterministic audio reference anchored at 0 and let Layer 3 waveform
                // cross-correlation measure true relative offsets (restoring embedded TC if no audio match).
                let zeroAudioClips = embeddedIndices.filter { clipsWithReadableAudio.contains($0) }
                if zeroAudioClips.count >= 2 {
                    let keepRefIdx = zeroAudioClips.max { lhs, rhs in
                        let lScore = referencePriorityScore(index: lhs, clip: inspected[lhs], matched: matchedCameras[lhs], masterPref: configuration.masterAudioPreference)
                        let rScore = referencePriorityScore(index: rhs, clip: inspected[rhs], matched: matchedCameras[rhs], masterPref: configuration.masterAudioPreference)
                        if lScore != rScore { return lScore < rScore }
                        return inspected[lhs].fileName > inspected[rhs].fileName
                    } ?? zeroAudioClips[0]

                    for idx in zeroAudioClips where idx != keepRefIdx {
                        if let saved = anchors.removeValue(forKey: idx) {
                            deferredZeroTCFallbacks[idx] = saved
                        }
                    }
                }
            }
        }

        // Step 5b: Detect unjammed free-run `00:00:00:00` timecode outliers when other clips share a
        // time-of-day cluster. If an embedded TC clip is > 1h away from the dominant cluster and has
        // LTC or audio, drop its outlier TC anchor so LTC/audio correlation aligns it accurately.
        if !configuration.strictEmbeddedTimecode && anchors.count >= 2 {
            let maxClipDur = inspected.map(\.durationSeconds).max() ?? 0
            let clusterWindow = max(3_600.0, maxClipDur * 2.0 + 300.0)
            let anchorIndices = anchors.keys.sorted()

            // Find the largest cluster of anchors within `clusterWindow` (handling midnight wrap).
            var bestCluster: [Int] = []
            for seedIdx in anchorIndices {
                let seedTime = anchors[seedIdx]!.timelineStartSeconds
                let members = anchorIndices.filter { idx in
                    let dt = abs(unwrappedDelta(anchors[idx]!.timelineStartSeconds - seedTime, daySeconds: daySeconds))
                    return dt <= clusterWindow
                }
                if members.count > bestCluster.count {
                    bestCluster = members
                } else if members.count == bestCluster.count {
                    let membersScore = members.reduce(0.0) { $0 + (anchors[$1]!.timelineStartSeconds > 60 ? 2.0 : 0.0) + (anchors[$1]!.method == .ltcAudioChirp ? 1.0 : 0.0) }
                    let bestScore = bestCluster.reduce(0.0) { $0 + (anchors[$1]!.timelineStartSeconds > 60 ? 2.0 : 0.0) + (anchors[$1]!.method == .ltcAudioChirp ? 1.0 : 0.0) }
                    if membersScore > bestScore {
                        bestCluster = members
                    }
                }
            }

            let clusterSet = Set(bestCluster)
            for idx in anchorIndices where !clusterSet.contains(idx) {
                let oldAnchor = anchors[idx]!
                if let ltc = ltcMeasurements[idx] {
                    warnings.append("Clip '\(inspected[idx].fileName)' embedded TC diverged from dominant TC cluster; aligned via LTC audio chirp instead.")
                    anchors[idx] = ClipAnchor(
                        timelineStartSeconds: ltc.clipStartSeconds,
                        method: .ltcAudioChirp,
                        confidence: ltc.confidence,
                        driftPPM: ltc.estimatedDriftPPM,
                        notes: oldAnchor.notes + ["Overrode outlier embedded TC with LTC decode"]
                    )
                } else if clipsWithReadableAudio.contains(idx) {
                    warnings.append("Clip '\(inspected[idx].fileName)' embedded TC diverged from dominant TC cluster; falling back to audio waveform cross-correlation.")
                    anchors.removeValue(forKey: idx)
                }
            }
        }

        // Step 6: Layer 3 — Iterative audio waveform cross-correlation for clips without TC/LTC.
        // If NO clips have TC/LTC yet, establish a deterministic reference clip first.
        if anchors.isEmpty {
            let refIdx = selectDeterministicReferenceClip(
                clips: inspected,
                clipsWithAudio: clipsWithReadableAudio,
                matchedCameras: matchedCameras,
                masterAudioPreference: configuration.masterAudioPreference
            )
            let refStartSec: Double
            let refMethod: SyncMethod
            var refNotes: [String] = []
            if let cam = matchedCameras[refIdx],
               let tcStr = cam.timecodeAtStart,
               let (parsedTC, camRate) = parseCameraTimecode(tcStr, camera: cam, fallbackRate: targetRate)
            {
                refStartSec = parsedTC.secondsSinceMidnight(for: camRate)
                refMethod = .sidecarTakeTimecode
                refNotes.append("Reference anchored from show-take.json timecodeAtStart \(parsedTC.formatted) @ \(camRate.displayLabel)")
            } else {
                refStartSec = 0.0
                refMethod = .unalignedOrigin
                refNotes.append("Reference clip anchored at 00:00:00:00 for audio cross-correlation")
            }
            anchors[refIdx] = ClipAnchor(
                timelineStartSeconds: refStartSec,
                method: refMethod,
                confidence: 1.0,
                driftPPM: nil,
                notes: refNotes
            )
        }

        // Lazily load bounded mono 48 kHz analysis buffers ONLY if at least one clip needs Layer 3 correlation,
        // enforcing the configured LRU cache byte budget so multi-camera takes stay strictly memory-bounded.
        let analysisRate = 48_000
        var monoAudioCache = BoundedAudioBufferCache<Int>(maxBytes: configuration.maxAudioCacheBytes)
        func loadMonoSamples(for index: Int, pinnedKey: Int? = nil) async -> [Float]? {
            if let cached = monoAudioCache.get(index) { return cached }
            guard clipsWithReadableAudio.contains(index) else { return nil }
            guard let buf = try? await MediaInspector.extractAudio(
                from: inspected[index].url,
                maxDurationSeconds: configuration.maxAudioAnalysisSeconds
            ), buf.frameCount > 0 else { return nil }
            let mono = buf.monoMix()
            let resampled = ExtractedAudioBuffer.resampleLinear(mono, from: buf.sampleRate, to: analysisRate)
            monoAudioCache.insert(resampled, for: index, pinnedKey: pinnedKey)
            return resampled
        }

        // Best-first (maximum-spanning-tree) iterative correlation so high-confidence bridges
        // (A <-> B <-> C) always lock before any lower-confidence spurious pair is accepted.
        var unanchoredAudioIndices = inspected.indices.filter { anchors[$0] == nil && clipsWithReadableAudio.contains($0) }
        var bestCandidateByTarget: [Int: (refIndex: Int, result: AudioCorrelationResult)] = [:]
        var newlyAnchoredRefs = anchors.keys
            .filter { clipsWithReadableAudio.contains($0) }
            .sorted { lhs, rhs in
                let lhsScore = referencePriorityScore(index: lhs, clip: inspected[lhs], matched: matchedCameras[lhs], masterPref: configuration.masterAudioPreference)
                let rhsScore = referencePriorityScore(index: rhs, clip: inspected[rhs], matched: matchedCameras[rhs], masterPref: configuration.masterAudioPreference)
                if lhsScore != rhsScore { return lhsScore > rhsScore }
                return inspected[lhs].fileName < inspected[rhs].fileName
            }

        // If existing anchors are silent video clips (no audio), seed a deterministic audio-group
        // reference among the unanchored audio clips so they still align accurately with each other.
        if unanchoredAudioIndices.count >= 2 && newlyAnchoredRefs.isEmpty {
            let groupRefIdx = unanchoredAudioIndices.max { lhs, rhs in
                let lScore = referencePriorityScore(index: lhs, clip: inspected[lhs], matched: matchedCameras[lhs], masterPref: configuration.masterAudioPreference)
                let rScore = referencePriorityScore(index: rhs, clip: inspected[rhs], matched: matchedCameras[rhs], masterPref: configuration.masterAudioPreference)
                if lScore != rScore { return lScore < rScore }
                return inspected[lhs].fileName > inspected[rhs].fileName
            } ?? unanchoredAudioIndices[0]

            let takeOriginHint = deriveTakeOriginTimelineSeconds(
                take: takeSidecar,
                matchedCameras: matchedCameras,
                anchoredStarts: anchors.mapValues(\.timelineStartSeconds),
                targetRate: targetRate,
                daySeconds: daySeconds
            )
            let groupStart: Double
            let groupMethod: SyncMethod
            var groupNote: String
            if let cam = matchedCameras[groupRefIdx],
               let tcStr = cam.timecodeAtStart,
               let (parsedTC, camRate) = parseCameraTimecode(tcStr, camera: cam, fallbackRate: targetRate)
            {
                groupStart = parsedTC.secondsSinceMidnight(for: camRate)
                groupMethod = .sidecarTakeTimecode
                groupNote = "Audio-group reference anchored via show-take.json timecodeAtStart \(parsedTC.formatted)"
            } else if let cam = matchedCameras[groupRefIdx],
                      let camUTC = cam.startedAtUTC,
                      let take = takeSidecar,
                      let takeOrigin = takeOriginHint
            {
                groupStart = takeOrigin + camUTC.timeIntervalSince(take.startedAtUTC)
                groupMethod = .sidecarUTCFallback
                groupNote = "Audio-group reference anchored via show-take.json UTC offset"
            } else {
                groupStart = anchors.values.map(\.timelineStartSeconds).min() ?? 0.0
                groupMethod = .unalignedOrigin
                groupNote = "Audio-group reference seeded at silent-anchor origin for relative waveform sync"
            }
            anchors[groupRefIdx] = ClipAnchor(
                timelineStartSeconds: groupStart,
                method: groupMethod,
                confidence: 0.50,
                driftPPM: nil,
                notes: [groupNote]
            )
            unanchoredAudioIndices.removeAll { $0 == groupRefIdx }
            newlyAnchoredRefs = [groupRefIdx]
        }

        if !unanchoredAudioIndices.isEmpty && !newlyAnchoredRefs.isEmpty {
            while !unanchoredAudioIndices.isEmpty && !newlyAnchoredRefs.isEmpty {
                // Score every unanchored clip against only the newly anchored reference(s).
                for refIdx in newlyAnchoredRefs {
                    guard let refMono = await loadMonoSamples(for: refIdx) else { continue }
                    for targetIdx in unanchoredAudioIndices {
                        guard let targetMono = await loadMonoSamples(for: targetIdx, pinnedKey: refIdx) else { continue }
                        if let corr = AudioCrossCorrelator.correlate(
                            reference: refMono,
                            target: targetMono,
                            sampleRate: analysisRate
                        ) {
                            if let existing = bestCandidateByTarget[targetIdx] {
                                if corr.confidence > existing.result.confidence {
                                    bestCandidateByTarget[targetIdx] = (refIdx, corr)
                                }
                            } else {
                                bestCandidateByTarget[targetIdx] = (refIdx, corr)
                            }
                        }
                    }
                    // Every remaining unanchored clip has now been scored against `refIdx`;
                    // release it immediately to maximize cache headroom for remaining targets.
                    monoAudioCache.removeValue(for: refIdx)
                }

                // Lock the single highest-confidence unanchored clip above threshold, then expand the bridge frontier.
                let winningTarget = unanchoredAudioIndices
                    .compactMap { idx -> (targetIdx: Int, refIndex: Int, result: AudioCorrelationResult)? in
                        guard let cand = bestCandidateByTarget[idx],
                              cand.result.confidence >= configuration.minimumAudioCorrelationConfidence
                        else { return nil }
                        return (idx, cand.refIndex, cand.result)
                    }
                    .max { lhs, rhs in
                        if lhs.result.confidence != rhs.result.confidence {
                            return lhs.result.confidence < rhs.result.confidence
                        }
                        return inspected[lhs.targetIdx].fileName > inspected[rhs.targetIdx].fileName
                    }

                guard let winner = winningTarget else { break }

                let refStart = anchors[winner.refIndex]!.timelineStartSeconds
                let estStart = refStart + winner.result.lagSeconds
                var notes = [
                    String(
                        format: "Audio %@ vs '%@': lag %+.4fs (confidence %.3f, PSR %.2f)",
                        winner.result.strategy.rawValue,
                        inspected[winner.refIndex].fileName,
                        winner.result.lagSeconds,
                        winner.result.confidence,
                        winner.result.peakToSideLobeRatio
                    ),
                ]
                if deferredZeroTCFallbacks.removeValue(forKey: winner.targetIdx) != nil {
                    notes.append("Overrode unjammed zero-based embedded TC via audio cross-correlation")
                    warnings.append("Clip '\(inspected[winner.targetIdx].fileName)' shared unjammed 00:00:00:00 embedded TC; aligned via audio cross-correlation.")
                }
                anchors[winner.targetIdx] = ClipAnchor(
                    timelineStartSeconds: estStart,
                    method: .audioCrossCorrelation,
                    confidence: winner.result.confidence,
                    driftPPM: nil,
                    notes: notes
                )
                unanchoredAudioIndices.removeAll { $0 == winner.targetIdx }
                bestCandidateByTarget.removeValue(forKey: winner.targetIdx)
                newlyAnchoredRefs = [winner.targetIdx]
            }
            // Release correlation mono buffers once Layer 3 completes.
            monoAudioCache.removeAll(keepingCapacity: false)
        }

        // Restore any deferred zero-TC clips that failed to match via waveform cross-correlation.
        for (idx, saved) in deferredZeroTCFallbacks where anchors[idx] == nil {
            anchors[idx] = saved
        }

        // Step 7: Layer 4 — show-take.json camera timecode / take-anchored UTC start fallback.
        // Only apply absolute `timecodeAtStart` when the existing clock is also absolute SMPTE;
        // if existing anchors sit on a relative 00:00:00:00 origin, align via relative take-UTC deltas
        // so relative and absolute clocks are never mixed across hours.
        let hasAbsoluteClock = anchors.values.contains {
            switch $0.method {
            case .embeddedTimecode, .broadcastWaveTimecode, .clipSidecarTimecode, .ltcAudioChirp, .sidecarTakeTimecode:
                return true
            case .audioCrossCorrelation, .sidecarUTCFallback, .unalignedOrigin:
                return false
            }
        }
        let takeOriginForFallback = deriveTakeOriginTimelineSeconds(
            take: takeSidecar,
            matchedCameras: matchedCameras,
            anchoredStarts: anchors.mapValues(\.timelineStartSeconds),
            targetRate: targetRate,
            daySeconds: daySeconds
        )

        for index in inspected.indices where anchors[index] == nil {
            if let cam = matchedCameras[index] {
                if hasAbsoluteClock,
                   let tcStr = cam.timecodeAtStart,
                   let (parsedTC, camRate) = parseCameraTimecode(tcStr, camera: cam, fallbackRate: targetRate)
                {
                    anchors[index] = ClipAnchor(
                        timelineStartSeconds: parsedTC.secondsSinceMidnight(for: camRate),
                        method: .sidecarTakeTimecode,
                        confidence: 0.50,
                        driftPPM: nil,
                        notes: ["Aligned from show-take.json timecodeAtStart \(parsedTC.formatted) @ \(camRate.displayLabel)"]
                    )
                    continue
                }
                if let camStart = cam.startedAtUTC, let take = takeSidecar {
                    let takeOrigin = takeOriginForFallback ?? (anchors.values.map(\.timelineStartSeconds).min() ?? 0.0)
                    let delta = camStart.timeIntervalSince(take.startedAtUTC)
                    anchors[index] = ClipAnchor(
                        timelineStartSeconds: takeOrigin + delta,
                        method: .sidecarUTCFallback,
                        confidence: 0.30,
                        driftPPM: nil,
                        notes: [String(format: "Fallback aligned via show-take.json UTC delta %+.3fs from take origin", delta)]
                    )
                    warnings.append("Clip '\(inspected[index].fileName)' fell back to show-take.json UTC timestamp (no TC/LTC/audio match).")
                    continue
                }
            }

            // Last-resort origin placement so no clip is silently dropped.
            let fallbackStart = anchors.values.map(\.timelineStartSeconds).min() ?? 0.0
            anchors[index] = ClipAnchor(
                timelineStartSeconds: fallbackStart,
                method: .unalignedOrigin,
                confidence: 0.0,
                driftPPM: nil,
                notes: ["Unaligned fallback: placed at timeline origin (no embedded TC, LTC chirp, or audio correlation match)"]
            )
            warnings.append("Clip '\(inspected[index].fileName)' could not be synced automatically and was placed at timeline start.")
        }

        // Step 8: Unwrap midnight rollover across all anchors relative to the first anchored clip,
        // then normalize so the earliest clip begins at `offsetFrames == 0`.
        let seedIdx = anchors.keys.sorted().first ?? 0
        let seedTime = anchors[seedIdx]?.timelineStartSeconds ?? 0.0
        var unwrappedStarts: [Int: Double] = [:]
        for (idx, anchor) in anchors {
            let delta = unwrappedDelta(anchor.timelineStartSeconds - seedTime, daySeconds: daySeconds)
            unwrappedStarts[idx] = seedTime + delta
        }

        let earliestRawSec = unwrappedStarts.values.min() ?? 0.0
        let timelineStartFrameIdx = Int((earliestRawSec * fps).rounded())
        let timelineStartTC = SMPTETimecode.fromFrameIndex(timelineStartFrameIdx, frameRate: targetRate)
        let timelineStartTime = timelineStartTC.rationalTime(for: targetRate)

        // Step 9: Build `SyncedClipSegment`s with exact integer frame offsets and durations.
        var rawSegments: [(index: Int, baseAngleName: String, segment: SyncedClipSegment)] = []
        rawSegments.reserveCapacity(inspected.count)

        for index in inspected.indices {
            let clip = inspected[index]
            let anchor = anchors[index]!
            let unwrappedStart = unwrappedStarts[index]!
            let rawOffsetSec = unwrappedStart - earliestRawSec
            let offsetFrames = max(0, RationalTime.quantizedFrames(seconds: rawOffsetSec, frameDuration: frameDur))
            let offsetTime = RationalTime(frames: offsetFrames, frameDuration: frameDur)

            // Floor timeline edit duration (with microsecond tolerance for exact multiples) so
            // `<asset-clip>` never over-claims beyond a mixed-rate source asset's native duration.
            let durationFrames = max(
                1,
                RationalTime.quantizedFrames(
                    seconds: clip.durationSeconds + 1e-6,
                    frameDuration: frameDur,
                    rounding: .down
                )
            )
            let durationTime = RationalTime(frames: durationFrames, frameDuration: frameDur)

            let assetMediaStart: RationalTime
            if let embedded = clip.embeddedTimecode {
                assetMediaStart = embedded.startTime
            } else {
                assetMediaStart = .zero
            }

            let syncedTC = SMPTETimecode.fromFrameIndex(timelineStartFrameIdx + Int(offsetFrames), frameRate: targetRate)
            let matched = matchedCameras[index]
            let angleName = resolveAngleName(
                clip: clip,
                matchedCamera: matched,
                overrides: configuration.angleNameOverrides
            )

            let seg = SyncedClipSegment(
                clip: clip,
                angleID: "",
                angleName: angleName,
                matchedCameraID: matched?.cameraID ?? clip.sidecarCameraIDHint,
                method: anchor.method,
                offsetFrames: offsetFrames,
                offsetTime: offsetTime,
                rawOffsetSeconds: rawOffsetSec,
                durationFrames: durationFrames,
                durationTime: durationTime,
                assetMediaStart: assetMediaStart,
                syncedStartTimecode: syncedTC,
                confidence: anchor.confidence,
                estimatedDriftPPM: anchor.driftPPM,
                notes: anchor.notes
            )
            rawSegments.append((index, angleName, seg))
        }

        // Step 10: Group non-overlapping split-file segments mapped to the same camera/angle;
        // assign distinct deterministic `angleID`s when clips overlap.
        let angles = buildAngles(from: rawSegments)

        // Step 11: Pick primary video angle and master audio angle deterministically.
        let primaryVideoAngleID = angles.first(where: { !$0.isAudioOnly })?.angleID
        let primaryAudioAngleID = selectPrimaryAudioAngleID(
            angles: angles,
            preference: configuration.masterAudioPreference
        )

        // Step 12: Compute total timeline span (including cue markers and live switcher cuts).
        let maxClipEndFrames = angles
            .flatMap(\.segments)
            .map { $0.offsetFrames + $0.durationFrames }
            .max() ?? 1

        let projectedMarkers = projectMarkers(
            take: takeSidecar,
            matchedCameras: matchedCameras,
            unwrappedStarts: unwrappedStarts,
            earliestRawSeconds: earliestRawSec,
            maxRecordedFrames: maxClipEndFrames,
            targetRate: targetRate,
            daySeconds: daySeconds
        )

        let projectedDirectorCuts = projectDirectorCuts(
            take: takeSidecar,
            angles: angles,
            matchedCameras: matchedCameras,
            unwrappedStarts: unwrappedStarts,
            earliestRawSeconds: earliestRawSec,
            targetRate: targetRate,
            daySeconds: daySeconds,
            warnings: &warnings
        )

        // Never extend the synchronized sequence beyond recorded media just for Highlight/Slo-Mo
        // post-roll windows (ranges are clamped strictly within [0, maxClipEndFrames]).
        let maxMarkerEndFrames = projectedMarkers.map { $0.offsetFrames + 1 }.max() ?? 0
        let maxCutEndFrames = projectedDirectorCuts.map { $0.offsetFrames + 1 }.max() ?? 0
        let totalDurationFrames = max(1, max(maxClipEndFrames, max(maxMarkerEndFrames, maxCutEndFrames)))
        let totalDuration = RationalTime(frames: totalDurationFrames, frameDuration: frameDur)

        let plan = SyncPlan(
            showTitle: takeSidecar?.displayTitle ?? "StageCam Multicam",
            takeID: takeSidecar?.id,
            frameRate: targetRate,
            frameDuration: frameDur,
            timelineStartTimecode: timelineStartTC,
            timelineStartTime: timelineStartTime,
            totalDurationFrames: totalDurationFrames,
            totalDuration: totalDuration,
            angles: angles,
            primaryVideoAngleID: primaryVideoAngleID,
            primaryAudioAngleID: primaryAudioAngleID,
            markers: projectedMarkers,
            directorCuts: projectedDirectorCuts,
            warnings: warnings
        )
        return (plan, monoAudioCache.metrics)
    }

    // MARK: - Helpers

    private static func inferFrameRate(
        from take: ShowTakeSidecar?,
        clips: [InspectedMediaClip]
    ) -> LTCFrameRate {
        var votes: [LTCFrameRate: Int] = [:]
        if let take {
            for cam in take.cameras where !cam.mixedFrameRateOverride {
                if let fps = cam.frameRate {
                    votes[LTCFrameRate.recommended(for: fps), default: 0] += 1
                }
            }
        }
        for clip in clips {
            if let tc = clip.embeddedTimecode, tc.source != .broadcastWaveBEXT {
                // BWF `bext` TimeReference supplies sample positions, not a video frame rate.
                votes[tc.frameRate, default: 0] += 2
            } else if let fps = clip.nominalFrameRate {
                votes[LTCFrameRate.recommended(for: fps), default: 0] += 1
            }
        }
        guard !votes.isEmpty else { return .fps30 }
        return votes.max { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            if lhs.key == .fps30 { return false }
            if rhs.key == .fps30 { return true }
            return lhs.key.exactFramesPerSecond < rhs.key.exactFramesPerSecond
        }?.key ?? .fps30
    }

    private static func matchCameras(
        clips: [InspectedMediaClip],
        take: ShowTakeSidecar?,
        overrides: [String: String]
    ) -> [Int: TakeCameraRecord] {
        guard let take, !take.cameras.isEmpty else { return [:] }
        var result: [Int: TakeCameraRecord] = [:]

        for (idx, clip) in clips.enumerated() {
            if let camID = clip.sidecarCameraIDHint,
               let cam = take.cameras.first(where: { $0.cameraID == camID })
            {
                result[idx] = cam
                continue
            }

            let overrideName = overrides[clip.fileName] ?? overrides[clip.url.path] ?? clip.sidecarAngleHint
            if let overrideName {
                let norm = normalizeToken(overrideName)
                if let cam = take.cameras.first(where: {
                    normalizeToken($0.angleDisplayName) == norm
                        || normalizeToken($0.nickname) == norm
                        || normalizeToken($0.role) == norm
                }) {
                    result[idx] = cam
                    continue
                }
            }

            let haystack = normalizeToken([
                clip.fileName,
                clip.titleMetadata ?? "",
                clip.descriptionMetadata ?? "",
                clip.model ?? "",
            ].joined(separator: " "))

            // Score each camera record by specific token matches; leave strict ties unresolved
            // so two identical camera models are never misassigned to the first record.
            var bestCam: TakeCameraRecord?
            var bestScore = 0
            var tiedCount = 0
            for cam in take.cameras {
                var score = 0
                let nick = normalizeToken(cam.nickname)
                let role = normalizeToken(cam.role)
                let model = normalizeToken(cam.modelName)
                if !nick.isEmpty && haystack.contains(nick) { score += 5 }
                if !model.isEmpty && haystack.contains(model) { score += 4 }
                if !role.isEmpty && haystack.contains(role) { score += 3 }
                let camVendor = inferCameraVendor(cam.modelName)
                if camVendor != .unknown && camVendor == clip.vendor {
                    score += 2
                }
                if score > bestScore {
                    bestScore = score
                    bestCam = cam
                    tiedCount = 1
                } else if score == bestScore && score > 0 {
                    tiedCount += 1
                }
            }
            if let bestCam, bestScore >= 3, tiedCount == 1 {
                result[idx] = bestCam
            }
        }

        // Second pass: unambiguous 1-to-1 vendor matching for remaining clips.
        let matchedIDs = Set(result.values.map(\.cameraID))
        let unmatchedCams = take.cameras.filter { !matchedIDs.contains($0.cameraID) }
        for idx in clips.indices where result[idx] == nil {
            let clipVendor = clips[idx].vendor
            guard clipVendor != .unknown else { continue }
            let vendorCams = unmatchedCams.filter { inferCameraVendor($0.modelName) == clipVendor }
            let vendorClips = clips.indices.filter { result[$0] == nil && clips[$0].vendor == clipVendor }
            if vendorCams.count == 1 && vendorClips.count == 1 {
                result[idx] = vendorCams[0]
            }
        }

        return result
    }

    private static func inferCameraVendor(_ modelName: String) -> MediaVendor {
        let lower = modelName.lowercased()
        if lower.contains("dji") || lower.contains("osmo") || lower.contains("pocket") || lower.contains("action") || lower.contains("nano") {
            return .dji
        }
        if lower.contains("insta360") || lower.contains("go 3") || lower.contains("go3") || lower.contains("x4") || lower.contains("x5") || lower.contains("x6") || lower.contains("luna") {
            return .insta360
        }
        if lower.contains("iphone") || lower.contains("ipad") || lower.contains("apple") {
            return .apple
        }
        if lower.contains("android") || lower.contains("samsung") || lower.contains("galaxy") || lower.contains("pixel") {
            return .android
        }
        if lower.contains("zoom") || lower.contains("h4") || lower.contains("h6") || lower.contains("f3") || lower.contains("f6") || lower.contains("q8") {
            return .zoom
        }
        return .unknown
    }

    private static func resolveAngleName(
        clip: InspectedMediaClip,
        matchedCamera: TakeCameraRecord?,
        overrides: [String: String]
    ) -> String {
        if let explicit = overrides[clip.url.path] ?? overrides[clip.fileName],
           !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return explicit.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let hint = clip.sidecarAngleHint, !hint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return hint.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let matchedCamera {
            return matchedCamera.angleDisplayName
        }
        let stem = clip.url.deletingPathExtension().lastPathComponent
        if clip.isAudioOnly {
            return "Master Audio — \(stem)"
        }
        if clip.vendor != .unknown {
            return "\(clip.vendor.displayName) — \(stem)"
        }
        return stem
    }

    private static func buildAngles(
        from rawSegments: [(index: Int, baseAngleName: String, segment: SyncedClipSegment)]
    ) -> [SyncedAngle] {
        // Group segments sharing the same angle key (matched cameraID or exact angle name)
        // onto one angle ONLY when their timeline intervals do not overlap (split-file continuity).
        struct GroupBucket {
            var name: String
            var vendor: MediaVendor
            var matchedCameraID: UUID?
            var isAudioOnly: Bool
            var segments: [SyncedClipSegment]
        }

        var buckets: [GroupBucket] = []

        for item in rawSegments.sorted(by: { lhs, rhs in
            if lhs.segment.offsetFrames != rhs.segment.offsetFrames {
                return lhs.segment.offsetFrames < rhs.segment.offsetFrames
            }
            return lhs.segment.clip.fileName < rhs.segment.clip.fileName
        }) {
            let seg = item.segment
            let start = seg.offsetFrames
            let end = seg.offsetFrames + seg.durationFrames

            if let bucketIdx = buckets.firstIndex(where: { bucket in
                let sameIdentity: Bool
                if let camID = seg.matchedCameraID, let bucketCamID = bucket.matchedCameraID {
                    sameIdentity = (camID == bucketCamID)
                } else {
                    sameIdentity = (bucket.name == item.baseAngleName)
                }
                guard sameIdentity && bucket.isAudioOnly == seg.clip.isAudioOnly else { return false }
                // Only merge if strictly non-overlapping with every segment already in the bucket.
                return bucket.segments.allSatisfy { existing in
                    let exStart = existing.offsetFrames
                    let exEnd = existing.offsetFrames + existing.durationFrames
                    return end <= exStart || start >= exEnd
                }
            }) {
                buckets[bucketIdx].segments.append(seg)
            } else {
                buckets.append(
                    GroupBucket(
                        name: item.baseAngleName,
                        vendor: seg.clip.vendor,
                        matchedCameraID: seg.matchedCameraID,
                        isAudioOnly: seg.clip.isAudioOnly,
                        segments: [seg]
                    )
                )
            }
        }

        // Deterministic angle ordering: video angles alphabetically by name first, then audio-only angles.
        buckets.sort { lhs, rhs in
            if lhs.isAudioOnly != rhs.isAudioOnly { return !lhs.isAudioOnly }
            let cmp = lhs.name.localizedStandardCompare(rhs.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return (lhs.segments.first?.clip.fileName ?? "") < (rhs.segments.first?.clip.fileName ?? "")
        }

        // Disambiguate duplicate angle display names cleanly.
        var nameCounts: [String: Int] = [:]
        for b in buckets { nameCounts[b.name, default: 0] += 1 }
        var seenNames: [String: Int] = [:]

        var angles: [SyncedAngle] = []
        angles.reserveCapacity(buckets.count)
        for (idx, bucket) in buckets.enumerated() {
            let angleID = String(format: "angle-%02d", idx + 1)
            let displayName: String
            if (nameCounts[bucket.name] ?? 0) > 1 {
                let n = (seenNames[bucket.name] ?? 0) + 1
                seenNames[bucket.name] = n
                displayName = "\(bucket.name) (\(n))"
            } else {
                displayName = bucket.name
            }

            let orderedSegments = bucket.segments
                .sorted { $0.offsetFrames < $1.offsetFrames }
                .map { seg in
                    SyncedClipSegment(
                        clip: seg.clip,
                        angleID: angleID,
                        angleName: displayName,
                        matchedCameraID: seg.matchedCameraID,
                        method: seg.method,
                        offsetFrames: seg.offsetFrames,
                        offsetTime: seg.offsetTime,
                        rawOffsetSeconds: seg.rawOffsetSeconds,
                        durationFrames: seg.durationFrames,
                        durationTime: seg.durationTime,
                        assetMediaStart: seg.assetMediaStart,
                        syncedStartTimecode: seg.syncedStartTimecode,
                        confidence: seg.confidence,
                        estimatedDriftPPM: seg.estimatedDriftPPM,
                        notes: seg.notes
                    )
                }

            angles.append(
                SyncedAngle(
                    angleID: angleID,
                    name: displayName,
                    vendor: bucket.vendor,
                    matchedCameraID: bucket.matchedCameraID,
                    isAudioOnly: bucket.isAudioOnly,
                    segments: orderedSegments
                )
            )
        }
        return angles
    }

    private static func selectDeterministicReferenceClip(
        clips: [InspectedMediaClip],
        clipsWithAudio: Set<Int>,
        matchedCameras: [Int: TakeCameraRecord],
        masterAudioPreference: String?
    ) -> Int {
        clips.indices.max { lhs, rhs in
            let lScore = referencePriorityScore(index: lhs, clip: clips[lhs], matched: matchedCameras[lhs], masterPref: masterAudioPreference)
                + (clipsWithAudio.contains(lhs) ? 100.0 : 0.0)
            let rScore = referencePriorityScore(index: rhs, clip: clips[rhs], matched: matchedCameras[rhs], masterPref: masterAudioPreference)
                + (clipsWithAudio.contains(rhs) ? 100.0 : 0.0)
            if lScore != rScore { return lScore < rScore }
            return clips[lhs].fileName > clips[rhs].fileName
        } ?? 0
    }

    private static func referencePriorityScore(
        index: Int,
        clip: InspectedMediaClip,
        matched: TakeCameraRecord?,
        masterPref: String?
    ) -> Double {
        var score = 0.0
        if let pref = masterPref?.lowercased(), !pref.isEmpty {
            if clip.fileName.lowercased().contains(pref)
                || (matched?.angleDisplayName.lowercased().contains(pref) ?? false)
            {
                score += 50.0
            }
        }
        if clip.vendor == .zoom || clip.isAudioOnly { score += 20.0 }
        if clip.hasAudio { score += 10.0 }
        score += min(5.0, clip.durationSeconds / 600.0)
        return score
    }

    private static func selectPrimaryAudioAngleID(
        angles: [SyncedAngle],
        preference: String?
    ) -> String? {
        let audioCapable = angles.filter { $0.segments.contains(where: { $0.clip.hasAudio }) }
        guard !audioCapable.isEmpty else { return angles.first?.angleID }

        if let pref = preference?.lowercased(), !pref.isEmpty,
           let matched = audioCapable.first(where: {
               $0.name.lowercased().contains(pref)
                   || $0.segments.contains(where: { $0.clip.fileName.lowercased().contains(pref) })
           })
        {
            return matched.angleID
        }
        if let zoom = audioCapable.first(where: { $0.vendor == .zoom }) {
            return zoom.angleID
        }
        if let audioOnly = audioCapable.first(where: { $0.isAudioOnly }) {
            return audioOnly.angleID
        }
        return audioCapable.first?.angleID
    }

    /// Parses a `TakeCameraRecord.timecodeAtStart` using the camera's own frame rate rather than
    /// the timeline rate so mixed-rate cameras (e.g., 25 fps camera on a 30 fps timeline) convert accurately.
    private static func parseCameraTimecode(
        _ raw: String,
        camera: TakeCameraRecord,
        fallbackRate: LTCFrameRate
    ) -> (SMPTETimecode, LTCFrameRate)? {
        let camRate = camera.frameRate.map { LTCFrameRate.recommended(for: $0) } ?? fallbackRate
        if let parsed = try? SMPTETimecode.parse(raw, frameRate: camRate) {
            return (parsed, camRate)
        }
        if camRate != fallbackRate, let fallback = try? SMPTETimecode.parse(raw, frameRate: fallbackRate) {
            return (fallback, fallbackRate)
        }
        return nil
    }

    /// Derives where `take.startedAtUTC` sits on the synchronized clock (in raw unwrapped seconds),
    /// using the earliest synchronized segment per `cameraID` (so split files never skew the median)
    /// and interpreting sidecar timecodes at each camera's own source frame rate.
    private static func deriveTakeOriginTimelineSeconds(
        take: ShowTakeSidecar?,
        matchedCameras: [Int: TakeCameraRecord],
        anchoredStarts: [Int: Double],
        targetRate: LTCFrameRate,
        daySeconds: Double
    ) -> Double? {
        guard let take else { return nil }

        // Group by cameraID and keep only the earliest synchronized segment for each camera
        // (subsequent split-file segments share the same `startedAtUTC` and are not new recording starts).
        var earliestByCamera: [UUID: (cam: TakeCameraRecord, earliestStart: Double)] = [:]
        for idx in matchedCameras.keys.sorted() {
            guard let cam = matchedCameras[idx], let clipStart = anchoredStarts[idx] else { continue }
            if let existing = earliestByCamera[cam.cameraID] {
                if clipStart < existing.earliestStart {
                    earliestByCamera[cam.cameraID] = (cam, clipStart)
                }
            } else {
                earliestByCamera[cam.cameraID] = (cam, clipStart)
            }
        }

        // 1. Best source: earliest synchronized segment per camera with `startedAtUTC`.
        var utcEstimates: [Double] = []
        for entry in earliestByCamera.values {
            guard let camUTC = entry.cam.startedAtUTC else { continue }
            let camDelayAfterTake = camUTC.timeIntervalSince(take.startedAtUTC)
            utcEstimates.append(entry.earliestStart - camDelayAfterTake)
        }
        if !utcEstimates.isEmpty {
            let sorted = utcEstimates.sorted()
            return sorted[sorted.count / 2]
        }

        // 2. Sidecar camera `timecodeAtStart` converted at the camera's source frame rate.
        let earliest = anchoredStarts.values.min() ?? 0.0
        for cam in take.cameras {
            if let tcStr = cam.timecodeAtStart,
               let (tc, camRate) = parseCameraTimecode(tcStr, camera: cam, fallbackRate: targetRate)
            {
                let camTCStart = tc.secondsSinceMidnight(for: camRate)
                let camDelayAfterTake = cam.startedAtUTC?.timeIntervalSince(take.startedAtUTC) ?? 0.0
                let impliedTakeStart = camTCStart - camDelayAfterTake
                let delta = unwrappedDelta(impliedTakeStart - earliest, daySeconds: daySeconds)
                if abs(delta) <= 3_600.0 {
                    return earliest + delta
                }
            }
        }

        // 3. Earliest confirmed-start matched camera without `startedAtUTC` / `timecodeAtStart`.
        let confirmedStarts = earliestByCamera.values
            .filter { $0.cam.confirmedStart }
            .map(\.earliestStart)
        if let firstMatchedStart = confirmedStarts.min() {
            return firstMatchedStart
        }

        return nil
    }

    /// Upper bound on sidecar timeline seconds (~115 days), preventing `Int64` traps on malformed JSON.
    private static let maxSidecarOffsetSeconds: Double = 10_000_000.0

    private static func clampSidecarSeconds(_ seconds: Double) -> Double {
        guard seconds.isFinite, seconds > 0 else { return 0.0 }
        return min(seconds, maxSidecarOffsetSeconds)
    }

    private static func projectMarkers(
        take: ShowTakeSidecar?,
        matchedCameras: [Int: TakeCameraRecord],
        unwrappedStarts: [Int: Double],
        earliestRawSeconds: Double,
        maxRecordedFrames: Int64,
        targetRate: LTCFrameRate,
        daySeconds: Double
    ) -> [SyncedCueMarker] {
        guard let take, !take.markers.isEmpty else { return [] }
        let frameDur = targetRate.frameDuration
        let recordedLimit = max(1, maxRecordedFrames)

        let takeOriginTimelineSec = deriveTakeOriginTimelineSeconds(
            take: take,
            matchedCameras: matchedCameras,
            anchoredStarts: unwrappedStarts,
            targetRate: targetRate,
            daySeconds: daySeconds
        )
        let takeOriginOffsetSeconds: Double
        if let origin = takeOriginTimelineSec {
            takeOriginOffsetSeconds = origin - earliestRawSeconds
        } else {
            takeOriginOffsetSeconds = 0.0
        }

        return take.markers
            .sorted { $0.elapsedSeconds < $1.elapsedSeconds }
            .map { marker in
                let safeElapsed = clampSidecarSeconds(marker.elapsedSeconds)
                let projectedSec = clampSidecarSeconds(takeOriginOffsetSeconds + safeElapsed)
                let offsetFrames = max(0, RationalTime.quantizedFrames(seconds: projectedSec, frameDuration: frameDur))
                let rangeStartFrames: Int64?
                let rangeEndFrames: Int64?
                if let rStart = marker.rangeStartOffsetSeconds, let rEnd = marker.rangeEndOffsetSeconds {
                    let safeStartSec = clampSidecarSeconds(takeOriginOffsetSeconds + clampSidecarSeconds(rStart))
                    let safeEndSec = clampSidecarSeconds(takeOriginOffsetSeconds + clampSidecarSeconds(rEnd))
                    let rawStart = max(0, RationalTime.quantizedFrames(seconds: safeStartSec, frameDuration: frameDur))
                    let rawEnd = max(rawStart + 1, RationalTime.quantizedFrames(seconds: safeEndSec, frameDuration: frameDur))
                    let clampedStart = min(rawStart, max(0, recordedLimit - 1))
                    let clampedEnd = min(max(clampedStart + 1, rawEnd), recordedLimit)
                    rangeStartFrames = clampedStart
                    rangeEndFrames = clampedEnd
                } else {
                    rangeStartFrames = nil
                    rangeEndFrames = nil
                }
                return SyncedCueMarker(
                    id: marker.id,
                    label: marker.label,
                    note: marker.note,
                    offsetFrames: offsetFrames,
                    offsetTime: RationalTime(frames: offsetFrames, frameDuration: frameDur),
                    originalElapsedSeconds: safeElapsed,
                    cueType: marker.cueType,
                    rangeStartOffsetFrames: rangeStartFrames,
                    rangeEndOffsetFrames: rangeEndFrames
                )
            }
    }

    private static func projectDirectorCuts(
        take: ShowTakeSidecar?,
        angles: [SyncedAngle],
        matchedCameras: [Int: TakeCameraRecord],
        unwrappedStarts: [Int: Double],
        earliestRawSeconds: Double,
        targetRate: LTCFrameRate,
        daySeconds: Double,
        warnings: inout [String]
    ) -> [SyncedDirectorCut] {
        guard let take, let cues = take.directorCues, !cues.isEmpty, !angles.isEmpty else { return [] }
        let frameDur = targetRate.frameDuration
        let videoAngles = angles.filter { !$0.isAudioOnly }
        let candidateAngles = videoAngles.isEmpty ? angles : videoAngles

        let takeOriginTimelineSec = deriveTakeOriginTimelineSeconds(
            take: take,
            matchedCameras: matchedCameras,
            anchoredStarts: unwrappedStarts,
            targetRate: targetRate,
            daySeconds: daySeconds
        )
        let takeOriginOffsetSeconds: Double = takeOriginTimelineSec.map { $0 - earliestRawSeconds } ?? 0.0

        func angleCoversFrame(_ angle: SyncedAngle, frame: Int64) -> Bool {
            angle.segments.contains { seg in
                seg.offsetFrames <= frame && frame < (seg.offsetFrames + seg.durationFrames)
            }
        }

        func matchingAngles(cameraID: UUID?, angleName: String?) -> [SyncedAngle] {
            if let cameraID {
                let byID = candidateAngles.filter { $0.matchedCameraID == cameraID }
                if !byID.isEmpty { return byID }
            }
            if let angleName, !angleName.isEmpty {
                let norm = normalizeToken(angleName)
                let byName = candidateAngles.filter { normalizeToken($0.name) == norm }
                if !byName.isEmpty { return byName }
            }
            return []
        }

        func resolveAngle(cameraID: UUID?, angleName: String?, coveringFrame frame: Int64?) -> (angle: SyncedAngle?, matchedButUncovered: Bool) {
            let matches = matchingAngles(cameraID: cameraID, angleName: angleName)
            guard !matches.isEmpty else { return (nil, false) }
            if let frame {
                if let covering = matches.first(where: { angleCoversFrame($0, frame: frame) }) {
                    return (covering, false)
                }
                return (nil, true)
            }
            return (matches.first, false)
        }

        return cues.enumerated()
            .map { idx, cue -> (index: Int, cut: SyncedDirectorCut) in
                let safeElapsed = clampSidecarSeconds(cue.elapsedSeconds)
                let projectedSec = clampSidecarSeconds(takeOriginOffsetSeconds + safeElapsed)
                let offsetFrames = max(0, RationalTime.quantizedFrames(seconds: projectedSec, frameDuration: frameDur))
                let targetResolution = resolveAngle(cameraID: cue.targetCameraID, angleName: cue.targetAngleName, coveringFrame: offsetFrames)
                let targetAngle = targetResolution.angle
                if targetAngle == nil {
                    if targetResolution.matchedButUncovered {
                        warnings.append(
                            String(
                                format: "Director cut at %.2fs targets angle '%@' which has no recorded media covering frame %lld; preserved marker without switching to blank video.",
                                locale: Locale(identifier: "en_US_POSIX"),
                                safeElapsed,
                                cue.targetAngleName,
                                offsetFrames
                            )
                        )
                    } else {
                        warnings.append(
                            String(
                                format: "Director cut at %.2fs targets missing angle '%@' (no matching source media imported); preserved marker without inventing a substitute angle switch.",
                                locale: Locale(identifier: "en_US_POSIX"),
                                safeElapsed,
                                cue.targetAngleName
                            )
                        )
                    }
                }
                let previousAngle = resolveAngle(cameraID: cue.previousProgramCameraID, angleName: nil, coveringFrame: nil).angle
                let style = cue.effectiveTransitionStyle
                let dissolveFrames: Int64?
                let dissolveTime: RationalTime?
                if style == .dissolve {
                    let durSec = min(max(cue.transitionDurationSeconds ?? 0.5, 0.1), 5.0)
                    let frames = max(2, RationalTime.quantizedFrames(seconds: durSec, frameDuration: frameDur))
                    dissolveFrames = frames
                    dissolveTime = RationalTime(frames: frames, frameDuration: frameDur)
                } else {
                    dissolveFrames = nil
                    dissolveTime = nil
                }
                let cut = SyncedDirectorCut(
                    id: cue.id,
                    targetCameraID: cue.targetCameraID,
                    targetAngleID: targetAngle?.angleID,
                    targetAngleName: targetAngle?.name ?? cue.targetAngleName,
                    previousAngleID: previousAngle?.angleID,
                    offsetFrames: offsetFrames,
                    offsetTime: RationalTime(frames: offsetFrames, frameDuration: frameDur),
                    originalElapsedSeconds: safeElapsed,
                    transitionStyle: style,
                    transitionDurationFrames: dissolveFrames,
                    transitionDurationTime: dissolveTime,
                    latencyOffsetSeconds: cue.latencyOffsetSeconds,
                    reason: cue.reason,
                    isWideSafetyFallback: cue.isWideSafetyFallback,
                    requestedLensLabel: cue.requestedLensLabel
                )
                return (idx, cut)
            }
            .sorted { lhs, rhs in
                if lhs.cut.offsetFrames != rhs.cut.offsetFrames {
                    return lhs.cut.offsetFrames < rhs.cut.offsetFrames
                }
                return lhs.index < rhs.index
            }
            .map(\.cut)
    }

    private static func unwrappedDelta(_ delta: Double, daySeconds: Double) -> Double {
        let half = daySeconds * 0.5
        if delta > half { return delta - daySeconds }
        if delta < -half { return delta + daySeconds }
        return delta
    }

    private static func normalizeToken(_ raw: String) -> String {
        raw.lowercased()
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "—", with: " ")
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .joined(separator: " ")
    }
}
