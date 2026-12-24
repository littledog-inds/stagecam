import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI

/// Pure value-type reducers and state containers for DJI station telemetry, audio metering,
/// storage freshness, zoom feedback, optical capture context, link metrics, and Nano dock state.
///
/// Designed so `DJIStationSession` delegates pure state transitions without widening `private`
/// recording-safety state, while preserving:
/// - #173's 10–30 Hz audio fast-path (isolated from full telemetry sync and zoom stop computation)
/// - #147's Pocket 3 `0...100` vs `0...14` audio scale auto-upgrade
/// - N24 color-based zoom restriction retention across transient `nil` color profiles
/// - N35 hardware-verified Osmo Nano (`0x0019`) dock decoding
/// - N36 independent aggregate / SD / internal / remaining-time storage freshness
public enum DJITelemetryReducer {
    // MARK: - Shared Types

    public struct StorageFreshnessFlags: Equatable, Sendable {
        public var aggregate: Bool
        public var sd: Bool
        public var internalStore: Bool

        public init(aggregate: Bool = false, sd: Bool = false, internalStore: Bool = false) {
            self.aggregate = aggregate
            self.sd = sd
            self.internalStore = internalStore
        }
    }

    public struct StorageSnapshot: Equatable, Sendable {
        public let freeMB: Int?
        public let totalMB: Int?
        public let remainingSeconds: Int?
        public let activeMedium: CameraStorageMedium

        public init(
            freeMB: Int?,
            totalMB: Int?,
            remainingSeconds: Int?,
            activeMedium: CameraStorageMedium
        ) {
            self.freeMB = freeMB
            self.totalMB = totalMB
            self.remainingSeconds = remainingSeconds
            self.activeMedium = activeMedium
        }
    }

    public struct PendingShotPresetTarget: Equatable, Sendable {
        public let presetID: UUID
        public let targetFactor: Double
        public let targetLens: OpticalLens?

        public init(presetID: UUID, targetFactor: Double, targetLens: OpticalLens?) {
            self.presetID = presetID
            self.targetFactor = targetFactor
            self.targetLens = targetLens
        }
    }

    public struct AudioDiagnosticEvent: Equatable, Sendable {
        public let raw: [UInt8]
        public let decoded: AudioChannelLevel?
        public let pocketV2Scale: DJIAudioMeterDecoder.PocketV2Scale?
    }

    public struct RecordingTransitionEvents: Equatable, Sendable {
        public let epochIncremented: Bool
        public let confirmedStopIncremented: Bool
        public let bucketChanged: Bool
        public let observedElapsedSeconds: Int?
    }

    // MARK: - Audio Meter State (Deduplicated Fallback + #147 Pocket 3 Scale + #173 Fast-Path)

    public struct AudioMeterState: Sendable {
        public static let decayHoldDuration: Duration = .milliseconds(1500)
        public static let staleTimeout: Duration = .seconds(4)
        public static let diagInitialBurstLimit = 5
        public static let diagMaxPerConnection = 20
        public static let diagChangeThrottleInterval: Duration = .seconds(2)
        public static let diagMaxHexBytes = 128

        public var decoder = DJIAudioMeterDecoder.StreamDecoder()
        public var pocketV2Scale: DJIAudioMeterDecoder.PocketV2Scale?
        public var ballistics = AudioMeterBallisticsFilter()
        public var lastFallbackAudioMeters: AudioMeterLevels?
        public var lastAudioLevelAt: MonotonicInstant?
        public var levels: AudioChannelLevel?
        public var diagLoggedFrames = 0
        public var lastDiagPayload: [UInt8]?
        public var lastDiagLoggedAt: MonotonicInstant?

        public init() {}

        public func effectivePocketV2Scale(for model: CameraModel) -> DJIAudioMeterDecoder.PocketV2Scale {
            pocketV2Scale ?? DJIAudioMeterDecoder.defaultPocketV2Scale(for: model)
        }

        /// Processes an explicit audio push (`cam_audio_status_v2` fast-path or `syncTelemetry`
        /// audio update). Preserves #147's Pocket 3 `0...100` vs `0...14` scale auto-upgrade and
        /// clears visible levels on playback or malformed payloads while retaining learned scale.
        @discardableResult
        public mutating func applyAudioUpdate(
            raw: [UInt8]?,
            fallback: AudioMeterLevels?,
            inPlayback: Bool,
            model: CameraModel,
            at currentNow: MonotonicInstant
        ) -> AudioDiagnosticEvent? {
            if let raw {
                lastFallbackAudioMeters = nil
                if inPlayback {
                    let event = AudioDiagnosticEvent(
                        raw: raw,
                        decoded: nil,
                        pocketV2Scale: raw.count >= 14 ? effectivePocketV2Scale(for: model) : nil
                    )
                    resetForPlayback()
                    return event
                }

                var didUpgradePocketV2Scale = false
                if effectivePocketV2Scale(for: model) == .segment0To14,
                   !DJIAudioMeterDecoder.isKnownSegmentPocketV2Model(model),
                   DJIAudioMeterDecoder.pocketV2ExceedsSegmentRange(raw)
                {
                    pocketV2Scale = .percent0To100
                    didUpgradePocketV2Scale = true
                }
                let activePocketV2Scale = effectivePocketV2Scale(for: model)
                let loggedPocketV2Scale: DJIAudioMeterDecoder.PocketV2Scale? =
                    raw.count >= 14 ? activePocketV2Scale : nil

                if let decoded = decoder.decode(raw: raw, pocketV2Scale: activePocketV2Scale) {
                    if didUpgradePocketV2Scale {
                        ballistics.reset()
                    } else if let previousAudioAt = lastAudioLevelAt,
                              (currentNow - previousAudioAt) >= Self.staleTimeout
                    {
                        ballistics.reset()
                    }
                    lastAudioLevelAt = currentNow
                    let smoothed = ballistics.process(decoded, at: currentNow)
                    if smoothed != levels {
                        levels = smoothed
                    }
                    return AudioDiagnosticEvent(
                        raw: raw,
                        decoded: decoded,
                        pocketV2Scale: loggedPocketV2Scale
                    )
                } else {
                    // Clear visible levels and ballistics on malformed/unknown payloads, while
                    // retaining any connection-scoped learned scales until disconnect/reconnect.
                    ballistics.reset()
                    lastAudioLevelAt = nil
                    levels = nil
                    return AudioDiagnosticEvent(
                        raw: raw,
                        decoded: nil,
                        pocketV2Scale: loggedPocketV2Scale
                    )
                }
            } else if inPlayback {
                resetForPlayback()
                return nil
            } else if let fallback {
                applyFallbackMeters(fallback, at: currentNow)
                return nil
            } else {
                ballistics.reset()
                lastFallbackAudioMeters = nil
                lastAudioLevelAt = nil
                levels = nil
                return nil
            }
        }

        /// Non-audio frame path in `syncTelemetry`: applies fallback `status.audioMeters` when
        /// changed and `audioStatusRaw` is absent, otherwise steps stale audio ballistics decay.
        public mutating func applyFallbackOrTickDecay(
            raw: [UInt8]?,
            fallback: AudioMeterLevels?,
            inPlayback: Bool,
            at currentNow: MonotonicInstant
        ) {
            if !inPlayback,
               raw == nil,
               let fallback,
               fallback != lastFallbackAudioMeters
            {
                applyFallbackMeters(fallback, at: currentNow)
            } else {
                tickDecay(inPlayback: inPlayback, at: currentNow)
            }
        }

        /// Single shared fallback-meter ballistics path used by both `applyAudioUpdate` and
        /// `applyFallbackOrTickDecay`.
        private mutating func applyFallbackMeters(
            _ fallback: AudioMeterLevels,
            at currentNow: MonotonicInstant
        ) {
            lastFallbackAudioMeters = fallback
            if let previousAudioAt = lastAudioLevelAt,
               (currentNow - previousAudioAt) >= Self.staleTimeout
            {
                ballistics.reset()
            }
            lastAudioLevelAt = currentNow
            let incoming = AudioChannelLevel(
                leftDBFS: fallback.left.levelDB,
                rightDBFS: fallback.right.levelDB,
                leftPeakDBFS: fallback.left.peakDB,
                rightPeakDBFS: fallback.right.peakDB
            )
            let smoothed = ballistics.process(incoming, at: currentNow)
            if smoothed != levels {
                levels = smoothed
            }
        }

        /// Steps stale audio meter ballistics toward floor when `cam_audio_status_v2` pushes pause,
        /// and clears `levels` once the last fresh audio frame ages past `staleTimeout`.
        public mutating func tickDecay(inPlayback: Bool, at currentNow: MonotonicInstant) {
            if inPlayback {
                resetForPlayback()
                return
            }
            guard let currentLevels = levels, let lastAudioAt = lastAudioLevelAt else {
                return
            }
            let age = currentNow - lastAudioAt
            guard age > Self.decayHoldDuration else {
                return
            }
            if age >= Self.staleTimeout {
                ballistics.reset()
                lastAudioLevelAt = nil
                levels = nil
                return
            }
            let floorSample = AudioChannelLevel(
                leftDBFS: currentLevels.leftDBFS != nil ? DJIAudioMeterDecoder.floorDB : nil,
                rightDBFS: currentLevels.rightDBFS != nil ? DJIAudioMeterDecoder.floorDB : nil,
                leftPeakDBFS: currentLevels.leftDBFS != nil ? DJIAudioMeterDecoder.floorDB : nil,
                rightPeakDBFS: currentLevels.rightDBFS != nil ? DJIAudioMeterDecoder.floorDB : nil
            )
            let decayed = ballistics.process(floorSample, at: currentNow)
            if decayed != levels {
                levels = decayed
            }
        }

        public mutating func resetForPlayback() {
            ballistics.reset()
            lastAudioLevelAt = nil
            levels = nil
        }

        public mutating func handleModelChange(previousModel: CameraModel, newModel: CameraModel) {
            guard newModel != previousModel else { return }
            let previousEffectiveScale = effectivePocketV2Scale(for: previousModel)
            pocketV2Scale = nil
            if effectivePocketV2Scale(for: newModel) != previousEffectiveScale {
                ballistics.reset()
                lastAudioLevelAt = nil
                levels = nil
            }
        }

        public mutating func reset() {
            decoder.reset()
            pocketV2Scale = nil
            ballistics.reset()
            lastFallbackAudioMeters = nil
            lastAudioLevelAt = nil
            levels = nil
            diagLoggedFrames = 0
            lastDiagPayload = nil
            lastDiagLoggedAt = nil
        }

        /// Rate-limits diagnostic log formatting for `cam_audio_status_v2` payloads.
        public mutating func formatThrottledDiagnostic(
            event: AudioDiagnosticEvent,
            cameraNickname: String,
            at currentNow: MonotonicInstant
        ) -> String? {
            guard diagLoggedFrames < Self.diagMaxPerConnection else { return nil }
            let shouldLog: Bool
            if diagLoggedFrames < Self.diagInitialBurstLimit {
                shouldLog = true
            } else if event.raw != lastDiagPayload {
                if let lastLoggedAt = lastDiagLoggedAt {
                    shouldLog = (currentNow - lastLoggedAt) >= Self.diagChangeThrottleInterval
                } else {
                    shouldLog = true
                }
            } else {
                shouldLog = false
            }
            guard shouldLog else { return nil }

            diagLoggedFrames += 1
            lastDiagPayload = event.raw
            lastDiagLoggedAt = currentNow

            let prefix = event.raw.prefix(Self.diagMaxHexBytes)
            let hexBody = prefix.map { String(format: "%02X", $0) }.joined(separator: " ")
            let hex = event.raw.count > Self.diagMaxHexBytes ? "\(hexBody)..." : hexBody
            let decodedSummary: String
            if let decoded = event.decoded {
                let leftText = decoded.leftDBFS.map { String(format: "%.1f", $0) } ?? "nil"
                let rightText = decoded.rightDBFS.map { String(format: "%.1f", $0) } ?? "nil"
                decodedSummary = "L:\(leftText) R:\(rightText)"
            } else {
                decodedSummary = "nil"
            }
            let scaleField = event.pocketV2Scale.map { " scale=\($0.diagnosticLabel)" } ?? ""
            return "cam=\(cameraNickname) cam_audio_status_v2 len=\(event.raw.count)\(scaleField) decoded=\(decodedSummary) hex=\(hex)"
        }
    }

    // MARK: - Storage Freshness State (N36)

    public struct StorageState: Equatable, Sendable {
        public var lastAggregateAt: MonotonicInstant?
        public var lastSDAt: MonotonicInstant?
        public var lastInternalAt: MonotonicInstant?
        public var lastRecordRemainingTimeAt: MonotonicInstant?

        public init() {}

        /// Active storage medium backing the latest fresh storage readout, matching
        /// `computeTelemetry(from:)`'s aggregate-first selection rule.
        public var activeMedium: CameraStorageMedium {
            if lastAggregateAt != nil { return .unknown }
            if lastSDAt != nil { return .sdCard }
            if lastInternalAt != nil { return .internalStorage }
            return .unknown
        }

        public var capacityObservedAt: MonotonicInstant? {
            [lastAggregateAt, lastSDAt, lastInternalAt].compactMap { $0 }.max()
        }

        public mutating func reset() {
            lastAggregateAt = nil
            lastSDAt = nil
            lastInternalAt = nil
            lastRecordRemainingTimeAt = nil
        }

        @discardableResult
        public mutating func applyFreshness(
            flags: StorageFreshnessFlags,
            isRecordRemainingTimeUpdate: Bool,
            timeout: Duration,
            at currentNow: MonotonicInstant,
            rawStatus: inout CameraStatus
        ) -> Bool {
            var anyExpired = false
            if flags.aggregate {
                lastAggregateAt = currentNow
            } else if let ts = lastAggregateAt, (currentNow - ts) >= timeout {
                lastAggregateAt = nil
                rawStatus.storageTotalMb = 0
                rawStatus.storageFreeMb = 0
                anyExpired = true
            }
            if flags.sd {
                lastSDAt = currentNow
            } else if let ts = lastSDAt, (currentNow - ts) >= timeout {
                lastSDAt = nil
                rawStatus.sdTotalMb = 0
                rawStatus.sdFreeMb = 0
                anyExpired = true
            }
            if flags.internalStore {
                lastInternalAt = currentNow
            } else if let ts = lastInternalAt, (currentNow - ts) >= timeout {
                lastInternalAt = nil
                rawStatus.internalTotalMb = -1
                rawStatus.internalFreeMb = -1
                anyExpired = true
            }
            if isRecordRemainingTimeUpdate {
                lastRecordRemainingTimeAt = currentNow
            } else if let ts = lastRecordRemainingTimeAt, (currentNow - ts) >= timeout {
                lastRecordRemainingTimeAt = nil
                rawStatus.recordRemainingSec = 0
                anyExpired = true
            }
            return anyExpired
        }

        public func computeTelemetry(from liveStatus: CameraStatus) -> StorageSnapshot {
            let storageFree: Int?
            let storageTotal: Int?
            if lastAggregateAt != nil || lastSDAt != nil {
                if let readout = liveStatus.storageReadout {
                    storageFree = Int(readout.freeBytes / 1_048_576)
                    storageTotal = readout.totalBytes.map { Int($0 / 1_048_576) }
                } else if lastInternalAt != nil, liveStatus.internalTotalMb > 0, liveStatus.internalFreeMb >= 0 {
                    storageFree = liveStatus.internalFreeMb
                    storageTotal = liveStatus.internalTotalMb
                } else {
                    storageFree = nil
                    storageTotal = nil
                }
            } else if lastInternalAt != nil, liveStatus.internalTotalMb > 0, liveStatus.internalFreeMb >= 0 {
                storageFree = liveStatus.internalFreeMb
                storageTotal = liveStatus.internalTotalMb
            } else {
                storageFree = nil
                storageTotal = nil
            }

            let hasFreshCapacity = lastAggregateAt != nil || lastSDAt != nil || lastInternalAt != nil
            let remainSec: Int? = if lastRecordRemainingTimeAt != nil, liveStatus.recordRemainingSec > 0 {
                liveStatus.recordRemainingSec
            } else if hasFreshCapacity, storageFree == 0 {
                0
            } else {
                nil
            }
            return StorageSnapshot(
                freeMB: storageFree,
                totalMB: storageTotal,
                remainingSeconds: remainSec,
                activeMedium: activeMedium
            )
        }
    }

    public static func storageFreshnessFlags(
        _ frame: Duml.Frame,
        previousSDTotalMb: Int
    ) -> StorageFreshnessFlags {
        let p = frame.payload
        switch (frame.cmdSet, frame.cmdId) {
        case (0x02, 0x80) where p.count >= 13:
            let total = Int(u32LE(p, 5))
            let free = Int(u32LE(p, 9))
            let fresh = (1...50_000_000).contains(total)
                && (0...50_000_000).contains(free)
                && free <= total
            return StorageFreshnessFlags(aggregate: fresh, sd: false, internalStore: false)
        case (0x02, 0xDC) where p.count >= 22:
            let sdTotal = Int(u32LE(p, 6))
            let sdFree = Int(u32LE(p, 10))
            let firstBlockBlanked = sdTotal == 0 && previousSDTotalMb > 0
            let freshSD = !firstBlockBlanked
                && (1...50_000_000).contains(sdTotal)
                && (0...50_000_000).contains(sdFree)
                && sdFree <= sdTotal
            let freshInternal: Bool
            if p.count >= 32 {
                let it = Int(u32LE(p, 24))
                let ifree = Int(u32LE(p, 28))
                freshInternal = (1...50_000_000).contains(it)
                    && (0...50_000_000).contains(ifree)
                    && ifree <= it
            } else {
                freshInternal = false
            }
            return StorageFreshnessFlags(aggregate: false, sd: freshSD, internalStore: freshInternal)
        default:
            return StorageFreshnessFlags()
        }
    }

    public static func carriesFreshRecordRemainingTime(_ frame: Duml.Frame) -> Bool {
        let p = frame.payload
        guard frame.cmdSet == 0x02, frame.cmdId == 0x80, p.count >= 21 else { return false }
        let remain = Int(u32LE(p, 17))
        return (1...86_400).contains(remain)
    }

    // MARK: - Link Metrics Sampler State

    public struct LinkMetricsState: Equatable, Sendable {
        public var lastDatagrams = 0
        public var lastErrors = 0
        public var lastSampleInstant: MonotonicInstant?
        public var receivedBytesSinceLastTick = 0
        public var lastCommandRTTMs: Int?

        public init() {}

        public mutating func resetForAdopt(
            initial: DJIDatalinkMetrics,
            at currentNow: MonotonicInstant
        ) -> CameraLinkMetrics {
            lastDatagrams = initial.receivedDatagrams
            lastErrors = initial.receiveErrors
            lastSampleInstant = currentNow
            receivedBytesSinceLastTick = 0
            return CameraLinkMetrics(
                health: .good,
                datagramsPerSecond: 0,
                bytesPerSecond: 0,
                lastCommandRTTMs: lastCommandRTTMs,
                receiveErrors: 0
            )
        }

        public mutating func resetForTeardown() {
            lastSampleInstant = nil
            lastErrors = 0
            receivedBytesSinceLastTick = 0
        }

        public mutating func sample(
            raw: DJIDatalinkMetrics,
            isFlowHealthy: Bool,
            isClosed: Bool,
            keepaliveInterval: Duration,
            at currentNow: MonotonicInstant
        ) -> CameraLinkMetrics {
            let deltaDatagrams: Int
            let deltaErrors: Int
            if raw.receivedDatagrams < lastDatagrams || raw.receiveErrors < lastErrors {
                // Underlying socket reset its counters; start a fresh delta baseline.
                deltaDatagrams = raw.receivedDatagrams
                deltaErrors = raw.receiveErrors
            } else {
                deltaDatagrams = raw.receivedDatagrams - lastDatagrams
                deltaErrors = raw.receiveErrors - lastErrors
            }
            lastDatagrams = raw.receivedDatagrams
            lastErrors = raw.receiveErrors

            let elapsedSeconds: Double
            if let prev = lastSampleInstant {
                let delta = currentNow - prev
                let seconds = Double(delta.components.seconds)
                    + (Double(delta.components.attoseconds) / 1e18)
                elapsedSeconds = max(0.05, seconds)
            } else {
                elapsedSeconds = max(
                    0.1,
                    Double(keepaliveInterval.components.seconds)
                        + (Double(keepaliveInterval.components.attoseconds) / 1e18)
                )
            }
            lastSampleInstant = currentNow

            let pktPerSec = Int((Double(deltaDatagrams) / elapsedSeconds).rounded())
            let bytesPerSec = Int((Double(receivedBytesSinceLastTick) / elapsedSeconds).rounded())
            receivedBytesSinceLastTick = 0

            let health: LinkHealth
            if !isFlowHealthy || isClosed {
                health = .degraded
            } else if let age = raw.lastDatagramAge, age >= 4.0 {
                health = .degraded
            } else if (raw.lastDatagramAge ?? 0) >= 2.0 || deltaErrors > 0 {
                health = .fair
            } else {
                health = .good
            }

            return CameraLinkMetrics(
                health: health,
                datagramsPerSecond: pktPerSec,
                bytesPerSecond: bytesPerSec,
                lastCommandRTTMs: lastCommandRTTMs,
                receiveErrors: raw.receiveErrors
            )
        }
    }

    // MARK: - Recording, Battery, Timecode, Format, and Optical Context Reducers

    /// Reduces the 2-bit `0x02/0x80` transition state + `CameraStatus` flags into `RecordingState`,
    /// preserving monotonic elapsed seconds across Pocket 3 `0x02/0x80` vs `cam_record_time` jitter.
    public static func reduceRecordingState(
        transitionState: DJIRecordingTransitionState,
        status: CameraStatus,
        previousRecording: RecordingState
    ) -> RecordingState {
        switch transitionState {
        case .recording where status.recordingReported && status.isRecording:
            let reportedSec = status.recordElapsedSec > 0 ? status.recordElapsedSec : nil
            if case .recording(let prevSec) = previousRecording, let prevSec {
                return .recording(elapsedSeconds: reportedSec.map { max(prevSec, $0) } ?? prevSec)
            }
            return .recording(elapsedSeconds: reportedSec)
        case .idle where status.recordingReported && !status.isRecording:
            return .stopped
        case .starting, .stopping, .unknown:
            return .unknown
        default:
            return .unknown
        }
    }

    public static func reduceRecordingTransitions(
        previous: RecordingState,
        next: RecordingState
    ) -> RecordingTransitionEvents {
        let observedElapsed: Int? = if case .recording(let sec?) = next { sec } else { nil }
        return RecordingTransitionEvents(
            epochIncremented: !previous.isConfirmedRecording && next.isConfirmedRecording,
            confirmedStopIncremented: !previous.isConfirmedStopped && next.isConfirmedStopped,
            bucketChanged: (previous.isConfirmedRecording != next.isConfirmedRecording)
                || (previous.isConfirmedStopped != next.isConfirmedStopped),
            observedElapsedSeconds: observedElapsed
        )
    }

    public struct BatteryReduction: Equatable, Sendable {
        public let batteryPercent: Int?
        public let milliVolts: Int?
        public let estimatedMinutesRemaining: Int?
    }

    public static func reduceBattery(
        status: CameraStatus,
        isBatteryUpdate: Bool,
        lastBatteryFrameAt: inout MonotonicInstant?,
        drainEstimator: inout BatteryDrainEstimator,
        previousEstimatedMinutes: Int?,
        at currentNow: MonotonicInstant
    ) -> BatteryReduction {
        let battery: Int? = (0...100).contains(status.batteryPercent) ? status.batteryPercent : nil
        let milliVolts: Int? = status.batteryMilliVolts > 0 ? status.batteryMilliVolts : nil
        let estimatedMinutes: Int?
        if isBatteryUpdate {
            lastBatteryFrameAt = currentNow
            estimatedMinutes = drainEstimator.recordSample(
                percent: battery,
                isCharging: status.chargingReading,
                at: currentNow
            )
        } else if let lastBattAt = lastBatteryFrameAt,
                  (currentNow - lastBattAt) >= .seconds(180)
        {
            drainEstimator.reset()
            estimatedMinutes = nil
        } else {
            estimatedMinutes = previousEstimatedMinutes
        }
        return BatteryReduction(
            batteryPercent: battery,
            milliVolts: milliVolts,
            estimatedMinutesRemaining: estimatedMinutes
        )
    }

    public static func formatTimecode(_ timecodeValue: CameraTimecode?) -> String? {
        timecodeValue.map { tc in
            let sep = tc.dropFrame == true ? ";" : ":"
            return String(format: "%02d:%02d:%02d%@%02d", tc.hours, tc.minutes, tc.seconds, sep, tc.frames)
        }
    }

    /// N24: Retains an active color-based zoom restriction when `status.colorMode` becomes `nil`,
    /// until a known color profile refreshes it (while `telemetry.colorModeLabel` still clears).
    public static func reduceOpticalCaptureContext(
        status: CameraStatus,
        priorContext: OpticalCaptureContext,
        opticalLensProfile: OpticalLensProfile
    ) -> OpticalCaptureContext {
        let effectiveOpticalColorProfile: OpticalColorProfile?
        if let knownColor = status.colorMode {
            effectiveOpticalColorProfile = OpticalColorProfile(djiColorMode: knownColor)
        } else if let priorColor = priorContext.colorProfile,
                  opticalLensProfile.colorRestrictions[priorColor] != nil
        {
            effectiveOpticalColorProfile = priorColor
        } else {
            effectiveOpticalColorProfile = nil
        }
        return OpticalCaptureContext(
            shootingMode: ShootingMode.fromStatus(status.shootingMode).map(OpticalShootingMode.init(djiShootingMode:)),
            resolution: (status.videoFormat?.resolution ?? status.videoResolution).map(OpticalResolutionKey.init(djiResolution:)),
            colorProfile: effectiveOpticalColorProfile
        )
    }

    public static func reduceReportedFrameRate(from status: CameraStatus) -> Double? {
        if let vf = status.videoFormat {
            // An explicit videoFormat with an unrecognized FPS index clears any stale FPS instead of
            // falling back to an older `status.fps` or `telemetry.frameRate`.
            return vf.frameRate.fps > 0 ? Double(vf.frameRate.fps) : nil
        } else if status.fps > 0 {
            return Double(status.fps)
        } else {
            return nil
        }
    }

    public static func reduceVideoResolutionLabel(from status: CameraStatus) -> String? {
        let reportedResolution = status.videoFormat?.resolution ?? status.videoResolution
        return reportedResolution.flatMap { res in
            let label = res.label
            return label.hasPrefix("0x") ? nil : label
        }
    }

    public static func reduceColorModeLabel(
        from status: CameraStatus,
        captureProfile: CameraCaptureProfile
    ) -> String? {
        status.colorMode?.label(in: captureProfile.labels)
    }

    // MARK: - Zoom Feedback & Supported Stops (Deduplicated Pure Reducer)

    public static func carriesFreshZoomTelemetry(
        _ frame: Duml.Frame,
        hasCachedLensPosition: Bool
    ) -> Bool {
        guard frame.cmdSet == 0x00, frame.cmdId == 0x99,
              let push = SubscribePush.parse(frame.payload)
        else { return false }
        switch push.name {
        case "cam_fov":
            return !hasCachedLensPosition && CamFov.rawAt0(push.value) != nil
        case "cam_lens_state":
            return CamFov.lensAt14(push.value) != nil
        default:
            return false
        }
    }

    public static func doesReportedZoom(
        _ reported: Double,
        matchTargetFactor targetFactor: Double,
        targetLens: OpticalLens?,
        opticalLensProfile: OpticalLensProfile
    ) -> Bool {
        guard reported.isFinite, reported > 0 else { return false }
        let factorMatches = abs(reported - targetFactor) <= OpticalLensProfile.zoomMatchTolerance
        if let targetLens, opticalLensProfile.isMultiLens {
            guard opticalLensProfile.activeLens(forZoomFactor: reported)?.id == targetLens.id else {
                return false
            }
        }
        return factorMatches
    }

    public static func computeSupportedZoomStops(
        model: CameraModel,
        captureContext: OpticalCaptureContext,
        opticalLensProfile: OpticalLensProfile,
        hasLensOverride: Bool,
        effectiveFirmware: String?
    ) -> [Double] {
        if !hasLensOverride, !model.supportsZoom {
            return []
        }
        if opticalLensProfile.zoomWriteBlockReason(in: captureContext) != nil {
            return []
        }
        let stopFWReqs: [Double: FeatureFirmwareRequirement] = model.isPocket4Pro
            ? [18.0: CameraFeatureProfile.pocket4Pro18xFirmwareRequirement]
            : [:]
        let stops = opticalLensProfile
            .legalZoomStops(in: captureContext)
            .filter { factor in
                guard factor >= 1.0 else { return false }
                for (gatedFactor, req) in stopFWReqs
                    where abs(gatedFactor - factor) <= OpticalLensProfile.zoomMatchTolerance
                {
                    if !req.evaluate(effectiveFirmware: effectiveFirmware).isAllowed {
                        return false
                    }
                }
                return true
            }
        return stops.count > 1 ? stops : []
    }

    public struct ZoomReductionState: Equatable, Sendable {
        public var currentZoomFactor: Double
        public var hasReportedZoomFactor: Bool
        public var reportedZoomFactor: Double?
        public var zoomFeedbackSequence: UInt64
        public var zoomTelemetryRevision: UInt64
        public var lastAcceptedZoomRequest: AcceptedZoomRequest?
        public var hasPendingZoomCapabilityConfirmation: Bool
        public var pendingActiveShotPreset: PendingShotPresetTarget?
        public var activeShotPresetID: UUID?

        public init(
            currentZoomFactor: Double = 1.0,
            hasReportedZoomFactor: Bool = false,
            reportedZoomFactor: Double? = nil,
            zoomFeedbackSequence: UInt64 = 0,
            zoomTelemetryRevision: UInt64 = 0,
            lastAcceptedZoomRequest: AcceptedZoomRequest? = nil,
            hasPendingZoomCapabilityConfirmation: Bool = false,
            pendingActiveShotPreset: PendingShotPresetTarget? = nil,
            activeShotPresetID: UUID? = nil
        ) {
            self.currentZoomFactor = currentZoomFactor
            self.hasReportedZoomFactor = hasReportedZoomFactor
            self.reportedZoomFactor = reportedZoomFactor
            self.zoomFeedbackSequence = zoomFeedbackSequence
            self.zoomTelemetryRevision = zoomTelemetryRevision
            self.lastAcceptedZoomRequest = lastAcceptedZoomRequest
            self.hasPendingZoomCapabilityConfirmation = hasPendingZoomCapabilityConfirmation
            self.pendingActiveShotPreset = pendingActiveShotPreset
            self.activeShotPresetID = activeShotPresetID
        }
    }

    public struct ZoomReductionEffects: Equatable, Sendable {
        public var clearRequestedZoomAndLens: Bool = false
        public var shouldConfirmZoomCapability: Bool = false
        public var shouldClearRawZoomStatus: Bool = false
    }

    /// Pure deduplicated zoom-feedback reducer unifying the interactive-zoom and single-lens /
    /// color-restricted (`<= 1.05`) acceptance paths as well as out-of-range rejection.
    public static func reduceZoomUpdate(
        state: inout ZoomReductionState,
        isZoomUpdate: Bool,
        isZoomFeedbackUpdate: Bool,
        reportedZoom: Double?,
        activeZoomMax: Double?,
        opticalLensProfile: OpticalLensProfile,
        requestedZoomFactor: Double?,
        requestedOpticalLensID: String?,
        shotPresets: [ShotRecallPreset]
    ) -> ZoomReductionEffects {
        var effects = ZoomReductionEffects()

        guard isZoomUpdate else {
            if reportedZoom == nil {
                state.reportedZoomFactor = nil
                state.lastAcceptedZoomRequest = nil
            }
            return effects
        }

        state.zoomTelemetryRevision &+= 1
        guard let reportedZoom else {
            state.reportedZoomFactor = nil
            state.lastAcceptedZoomRequest = nil
            return effects
        }

        let isInteractiveInRange = activeZoomMax.map { reportedZoom <= $0 + 0.05 } ?? false
        let isRestricted1x = (activeZoomMax == nil) && reportedZoom <= 1.05

        guard isInteractiveInRange || isRestricted1x else {
            // Reject delayed or out-of-range lens feedback (e.g., 4x arriving after switching
            // Pocket 3 to 4K [1, 2]) and clear cached raw zoom fields so it cannot stick.
            effects.shouldClearRawZoomStatus = true
            state.reportedZoomFactor = nil
            state.lastAcceptedZoomRequest = nil
            return effects
        }

        // Shared zoom/lens observation reconciliation (deduplicated across interactive & restricted 1x).
        let hadReported = state.hasReportedZoomFactor
        let lensChanged = !hadReported
            || opticalLensProfile.activeLens(forZoomFactor: reportedZoom)
                != opticalLensProfile.activeLens(forZoomFactor: state.currentZoomFactor)
        state.hasReportedZoomFactor = true
        if lensChanged || abs(reportedZoom - state.currentZoomFactor) >= 0.02 {
            state.currentZoomFactor = reportedZoom
        }

        let pendingRequestedLens = requestedOpticalLensID.flatMap { id in
            opticalLensProfile.lenses.first(where: { $0.id == id })
        }
        effects.clearRequestedZoomAndLens = true

        if state.hasPendingZoomCapabilityConfirmation {
            state.hasPendingZoomCapabilityConfirmation = false
            let matchesPendingRequest: Bool = {
                guard let requestedZoomFactor else { return true }
                return doesReportedZoom(
                    reportedZoom,
                    matchTargetFactor: requestedZoomFactor,
                    targetLens: pendingRequestedLens,
                    opticalLensProfile: opticalLensProfile
                )
            }()
            if matchesPendingRequest {
                effects.shouldConfirmZoomCapability = true
            }
        }

        if let pendingShot = state.pendingActiveShotPreset {
            state.pendingActiveShotPreset = nil
            if doesReportedZoom(
                reportedZoom,
                matchTargetFactor: pendingShot.targetFactor,
                targetLens: pendingShot.targetLens,
                opticalLensProfile: opticalLensProfile
            ) {
                state.activeShotPresetID = pendingShot.presetID
            } else {
                state.activeShotPresetID = nil
            }
        } else if let activeID = state.activeShotPresetID,
                  let activePreset = shotPresets.first(where: { $0.id == activeID })
        {
            let expectedLens = activePreset.opticalLensID.flatMap { id in
                opticalLensProfile.lenses.first(where: { $0.id == id })
            }
            let expectedFactor: Double? = switch (expectedLens?.zoomFactor, activePreset.zoomFactor) {
            case let (l?, z?): max(l, z)
            case let (l?, nil): l
            case let (nil, z?): z
            case (nil, nil): nil
            }
            if let expectedFactor,
               !doesReportedZoom(
                   reportedZoom,
                   matchTargetFactor: expectedFactor,
                   targetLens: expectedLens,
                   opticalLensProfile: opticalLensProfile
               )
            {
                state.activeShotPresetID = nil
            }
        }

        if isInteractiveInRange {
            if isZoomFeedbackUpdate {
                state.zoomFeedbackSequence &+= 1
            }
            if state.reportedZoomFactor == nil || abs(reportedZoom - (state.reportedZoomFactor ?? 0)) >= 0.02 {
                state.reportedZoomFactor = reportedZoom
            }
            if isZoomFeedbackUpdate, let req = state.lastAcceptedZoomRequest {
                if abs(reportedZoom - req.baselineFactor) >= 0.25 {
                    state.lastAcceptedZoomRequest = nil
                } else if !req.observedFeedbackAfterAck {
                    state.lastAcceptedZoomRequest = AcceptedZoomRequest(
                        baselineFactor: req.baselineFactor,
                        requestedFactor: req.requestedFactor,
                        observedFeedbackAfterAck: true
                    )
                }
            }
        } else {
            // Single-lens or color-restricted 1x body: do not expose interactive zoom stops.
            state.reportedZoomFactor = nil
            state.lastAcceptedZoomRequest = nil
        }

        return effects
    }

    // MARK: - Nano Dock Helpers (N35)

    /// True strictly when hardware BLE model ID confirms DJI Osmo Nano (`0x0019`, non-drone).
    public static func isVerifiedOsmoNano(modelId: Int?, model: CameraModel) -> Bool {
        !model.isDrone && modelId == 0x0019
    }

    /// True for DJI Osmo Nano (`0x0019`, or `.nano` family when BLE model ID is absent).
    public static func isOsmoNano(modelId: Int?, model: CameraModel) -> Bool {
        guard !model.isDrone else { return false }
        if let modelId {
            return modelId == 0x0019
        }
        return model.family == .nano
    }

    /// Decodes `0x0D/0x02 @27` dock attachment strictly for verified Osmo Nano (`0x0019`).
    public static func decodeNanoDockState(
        fromBatteryFrame frame: Duml.Frame,
        modelId: Int?,
        model: CameraModel
    ) -> Bool? {
        guard frame.cmdSet == 0x0D,
              frame.cmdId == 0x02,
              frame.payload.count >= 34,
              isVerifiedOsmoNano(modelId: modelId, model: model)
        else { return nil }
        return frame.payload[27] != 0
    }

    // MARK: - Little-Endian Helper

    private static func u32LE(_ p: [UInt8], _ i: Int) -> UInt32 {
        UInt32(p[i])
            | (UInt32(p[i + 1]) << 8)
            | (UInt32(p[i + 2]) << 16)
            | (UInt32(p[i + 3]) << 24)
    }
}
