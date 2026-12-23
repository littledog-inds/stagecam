import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import OpenCineMedia

/// Monotonic decoder for DJI `cam_audio_status_v2` subscribe payloads.
///
/// Replaces OpenCine's `CamAudioStatus.parse` heuristic, which had two defects:
/// 1. A 14→15 scale-flip cliff in `parsePocketV2` that mapped `14` to `0 dBFS` (clipping) and
///    `15` to `-51 dBFS` (percent of 100).
/// 2. A `bestU8Window` scan across unknown 114-byte structs that latched onto arbitrary non-audio
///    metadata bytes.
///
/// Physical hardware captures (`session.log` in the same room) proved that DJI bodies share the
/// same 114-byte `@10/@12 == 100` Pocket V2 layout while using two model-specific numeric scales:
/// - **15-segment (`0...14`)**: Osmo Action 6 (`0x0018`), Osmo Nano (`0x0019`), and Osmo Pocket 4
///   Pro (`0x0022`) emit `0...14` (quiet `2...5`, speech `8...9`, full scale `14`).
/// - **Percent (`0...100`)**: Osmo Pocket 3 (`0x0020`, including Xtra Muse) emits `0...100`
///   percentage values (e.g. room speech `32...55` / `0x20...0x37` -> `-40.8...-27.0 dBFS`).
///
/// Callers select the scale via `PocketV2Scale` (defaulting per model via
/// `defaultPocketV2Scale(for:)` and latching `.percent0To100` monotonically per connection for
/// unmapped models when `pocketV2ExceedsSegmentRange(_:)` observes values in `15...100`). Verified
/// models never switch scale mid-stream (`0...14` bodies clamp stray `> 14` values to `0.0 dBFS`;
/// Pocket 3 starts in `.percent0To100` on frame 1). Unmapped models may perform a single one-time
/// recalibration on the first `> 14` frame (e.g. `14` -> `0.0 dBFS`, then `15` -> `-51.0 dBFS`),
/// after which `.percent0To100` remains latched for the rest of the connection with zero repeated
/// `14 <-> 15` oscillation.
public enum DJIAudioMeterDecoder {
    /// Fixed scale used when decoding Pocket/Osmo `cam_audio_status_v2` payloads
    /// (`count >= 14`, `@10/@12 == 100`).
    public enum PocketV2Scale: Equatable, Hashable, Sendable {
        /// 15-segment scale (`0...14` onto `floorDB...0.0 dBFS`, clamping `15...100` to `0.0 dBFS`).
        case segment0To14
        /// Percentage scale (`0...100` linearly onto `floorDB...0.0 dBFS`).
        case percent0To100

        /// Compact diagnostic label for `session.log` entries.
        public var diagnosticLabel: String {
            switch self {
            case .segment0To14: "seg14"
            case .percent0To100: "pct100"
            }
        }
    }

    /// Fixed scale used when decoding small signed little-endian `Int16` dBFS frames.
    /// Keeping the scale fixed per source avoids any `-61 -> -60` scale-flip discontinuity.
    public enum SignedInt16Scale: Equatable, Hashable, Sendable {
        /// Signed whole dBFS in `-60...0`.
        case wholeDB
        /// Signed tenths of a dBFS in `-600...0` (divided by `10.0`).
        case tenthsDB
    }

    /// Meter noise floor in dBFS (matches `MonitorAudioMeterBallistics.floorDB`).
    public static let floorDB: Double = MonitorAudioMeterBallistics.floorDB
    /// Expected `scale` marker at `@10` and `@12` in DJI Pocket/Osmo `cam_audio_status_v2`.
    public static let pocketV2Scale: UInt16 = 100
    /// Maximum segment index in the 15-segment stereo layout (`0...14`).
    public static let maxSegment: Int = 14

    private static func normalizedModelName(_ name: String) -> String {
        name
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
    }

    /// Returns the default Pocket V2 numeric scale for a resolved DJI camera model.
    ///
    /// Osmo Pocket 3 (including rebadged Xtra Muse) emits `0...100` percent values immediately on
    /// frame 1; Osmo Action 6, Osmo Nano, Osmo Pocket 4 Pro, and unknown models default to
    /// `0...14` segments.
    public static func defaultPocketV2Scale(for model: CameraModel?) -> PocketV2Scale {
        guard let model, !model.isDrone else { return .segment0To14 }
        if model.isPocket3 { return .percent0To100 }
        let normalized = normalizedModelName(model.name)
        if normalized.contains("pocket3") || normalized.contains("muse") {
            return .percent0To100
        }
        return .segment0To14
    }

    /// Returns `true` when `model` is a hardware-verified `0...14` segment-scale DJI body
    /// (Osmo Action 6, Osmo Nano / Xtra Atto, Osmo Pocket 4 / 4 Pro) whose scale stays fixed to
    /// `.segment0To14` rather than auto-latching `.percent0To100` on a stray `> 14` value.
    public static func isKnownSegmentPocketV2Model(_ model: CameraModel?) -> Bool {
        guard let model, !model.isDrone else { return false }
        if model.isAction6 || model.family == .nano || model.isPocket4Pro {
            return true
        }
        let normalized = normalizedModelName(model.name)
        return normalized.contains("pocket4")
            || normalized.contains("action6")
            || normalized.contains("nano")
            || normalized.contains("atto")
    }

    /// Returns `true` iff `raw` is a valid Pocket V2 payload (`count >= 14`, `@10/@12 == 100`,
    /// channels and peak in `0...100`) whose left, left-peak, or right reading exceeds
    /// `maxSegment` (`14`), indicating the camera is emitting a `0...100` percentage scale.
    public static func pocketV2ExceedsSegmentRange(_ raw: [UInt8]) -> Bool {
        guard raw.count >= 14 else { return false }
        guard u16be(raw, 10) == pocketV2Scale, u16be(raw, 12) == pocketV2Scale else {
            return false
        }
        let left = Int(u16be(raw, 2))
        let leftPeak = Int(u16be(raw, 6))
        let right = Int(u16be(raw, 8))
        guard (0...100).contains(left),
              (0...100).contains(leftPeak),
              (0...100).contains(right)
        else { return false }
        return max(left, max(leftPeak, right)) > maxSegment
    }

    /// Decodes a raw DJI `cam_audio_status_v2` payload into instantaneous stereo dBFS levels
    /// (plus camera-reported peak markers when present in the payload).
    /// Returns `nil` when the payload does not match a verified layout or fails bounds checks.
    public static func decode(
        raw: [UInt8],
        signedInt16Scale: SignedInt16Scale = .wholeDB,
        pocketV2Scale: PocketV2Scale = .segment0To14
    ) -> AudioChannelLevel? {
        guard raw.count >= 4 else { return nil }
        if raw.count >= 14 {
            return decodePocketV2(raw, scale: pocketV2Scale)
        }
        if let segments = decodeFourByteSegments(raw) {
            return segments
        }
        return decodeSignedInt16Pairs(raw, scale: signedInt16Scale)
    }

    /// Maps a `0...100` DJI meter percentage monotonically onto `floorDB...0.0` dBFS.
    ///
    /// - `0`   -> `-60.0 dBFS`
    /// - `14`  -> `-51.6 dBFS`
    /// - `15`  -> `-51.0 dBFS`
    /// - `100` -> `0.0 dBFS`
    public static func decibels(forPercent percent: Int) -> Double {
        let clamped = min(max(percent, 0), 100)
        if clamped == 0 { return floorDB }
        if clamped == 100 { return 0.0 }
        return (floorDB * Double(100 - clamped)) / 100.0
    }

    /// Maps a `0...14` segment reading monotonically onto `floorDB...0.0` dBFS.
    public static func decibels(forSegment segment: Int) -> Double {
        let clamped = min(max(segment, 0), maxSegment)
        if clamped == 0 { return floorDB }
        if clamped == maxSegment { return 0.0 }
        return (floorDB * Double(maxSegment - clamped)) / Double(maxSegment)
    }

    /// Decodes Pocket/Osmo `cam_audio_status_v2` (`count >= 14`, `u16be(@10) == 100`, `u16be(@12) == 100`).
    /// Reads `@2` (left current), `@6` (left peak), and `@8` (right current).
    ///
    /// - `.segment0To14`: Maps `0...14` monotonically onto `-60...0 dBFS` via `decibels(forSegment:)`
    ///   and clamps `15...100` cleanly to `0.0 dBFS` (Osmo Action 6, Osmo Nano, Osmo Pocket 4 Pro).
    /// - `.percent0To100`: Maps `0...100` monotonically onto `-60...0 dBFS` via `decibels(forPercent:)`
    ///   (Osmo Pocket 3 / Xtra Muse, or monotonic session fallback when values exceed `14`).
    ///
    /// Rejects non-100 scales and out-of-range readings (`> 100`) by returning `nil`.
    private static func decodePocketV2(
        _ raw: [UInt8],
        scale: PocketV2Scale
    ) -> AudioChannelLevel? {
        guard raw.count >= 14 else { return nil }
        let scaleLeft = u16be(raw, 10)
        let scaleRight = u16be(raw, 12)
        guard scaleLeft == pocketV2Scale, scaleRight == pocketV2Scale else { return nil }
        let left = Int(u16be(raw, 2))
        let leftPeak = Int(u16be(raw, 6))
        let right = Int(u16be(raw, 8))
        guard (0...100).contains(left),
              (0...100).contains(leftPeak),
              (0...100).contains(right)
        else { return nil }
        let effectiveLeftPeak = max(left, leftPeak)
        switch scale {
        case .segment0To14:
            return AudioChannelLevel(
                leftDBFS: decibels(forSegment: left),
                rightDBFS: decibels(forSegment: right),
                leftPeakDBFS: decibels(forSegment: effectiveLeftPeak),
                rightPeakDBFS: decibels(forSegment: right)
            )
        case .percent0To100:
            return AudioChannelLevel(
                leftDBFS: decibels(forPercent: left),
                rightDBFS: decibels(forPercent: right),
                leftPeakDBFS: decibels(forPercent: effectiveLeftPeak),
                rightPeakDBFS: decibels(forPercent: right)
            )
        }
    }

    /// Decodes the exact 4-byte 15-segment stereo layout (`[currentL, currentR, peakL, peakR]`)
    /// where every byte is in `0...14` and `peak >= current` on both channels.
    /// Never scans larger structs.
    fileprivate static func decodeFourByteSegments(_ raw: [UInt8]) -> AudioChannelLevel? {
        guard raw.count == 4 else { return nil }
        let currentLeft = Int(raw[0])
        let currentRight = Int(raw[1])
        let peakLeft = Int(raw[2])
        let peakRight = Int(raw[3])
        guard currentLeft <= maxSegment,
              currentRight <= maxSegment,
              peakLeft <= maxSegment,
              peakRight <= maxSegment,
              peakLeft >= currentLeft,
              peakRight >= currentRight
        else { return nil }
        return AudioChannelLevel(
            leftDBFS: decibels(forSegment: currentLeft),
            rightDBFS: decibels(forSegment: currentRight),
            leftPeakDBFS: decibels(forSegment: peakLeft),
            rightPeakDBFS: decibels(forSegment: peakRight)
        )
    }

    /// Decodes small 4-, 6-, or 8-byte little-endian signed `Int16` dBFS frames using an explicit
    /// fixed scale (`.wholeDB` in `-60...0` or `.tenthsDB` in `-600...0`). All-zero payloads map
    /// to silence (`floorDB`), never `0 dBFS` clipping.
    private static func decodeSignedInt16Pairs(
        _ raw: [UInt8],
        scale: SignedInt16Scale
    ) -> AudioChannelLevel? {
        guard (4...8).contains(raw.count), raw.count.isMultiple(of: 2) else { return nil }
        var samples: [Int] = []
        samples.reserveCapacity(raw.count / 2)
        var offset = 0
        while offset + 1 < raw.count {
            let bits = UInt16(raw[offset]) | (UInt16(raw[offset + 1]) << 8)
            samples.append(Int(Int16(bitPattern: bits)))
            offset += 2
        }
        guard samples.count >= 2 else { return nil }
        if samples.allSatisfy({ $0 == 0 }) {
            return AudioChannelLevel(
                leftDBFS: floorDB,
                rightDBFS: floorDB,
                leftPeakDBFS: floorDB,
                rightPeakDBFS: floorDB
            )
        }
        let validRange: ClosedRange<Int>
        let divisor: Double
        switch scale {
        case .wholeDB:
            validRange = -60...0
            divisor = 1.0
        case .tenthsDB:
            validRange = -600...0
            divisor = 10.0
        }
        guard samples.allSatisfy({ validRange.contains($0) }) else { return nil }
        let left = clampDB(Double(samples[0]) / divisor)
        let right = clampDB(Double(samples[1]) / divisor)
        let leftPeak = samples.count >= 3 ? max(left, clampDB(Double(samples[2]) / divisor)) : left
        let rightPeak = samples.count >= 4 ? max(right, clampDB(Double(samples[3]) / divisor)) : right
        return AudioChannelLevel(
            leftDBFS: left,
            rightDBFS: right,
            leftPeakDBFS: leftPeak,
            rightPeakDBFS: rightPeak
        )
    }

    private static func u16be(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
    }

    private static func clampDB(_ value: Double) -> Double {
        guard value.isFinite else { return floorDB }
        if value <= floorDB { return floorDB }
        if value >= 0.0 { return 0.0 }
        return value
    }

    /// Stateful per-connection decoder for DJI `cam_audio_status_v2` payloads.
    ///
    /// For small signed `Int16` streams (`4...8` bytes):
    /// - When `signedInt16Scale` is explicitly configured, the decoder stays pinned to that scale.
    /// - When auto-detecting (`signedInt16Scale == nil`), readings in `-60...0` decode on `.wholeDB`
    ///   tentatively without permanently locking out `.tenthsDB`: if any subsequent frame carries a
    ///   valid `.tenthsDB` reading in `-600...-61`, the stream upgrades and permanently latches
    ///   `.tenthsDB` (never flipping back to `.wholeDB`), avoiding both loud-first `.tenthsDB`
    ///   mis-latches and mid-stream `-61 -> -60` scale-flip cliffs.
    public struct StreamDecoder: Equatable, Sendable {
        private let fixedSignedScale: SignedInt16Scale?
        private var latchedSignedScale: SignedInt16Scale?

        public init(signedInt16Scale: SignedInt16Scale? = nil) {
            self.fixedSignedScale = signedInt16Scale
            self.latchedSignedScale = signedInt16Scale
        }

        public mutating func reset() {
            latchedSignedScale = fixedSignedScale
        }

        public mutating func decode(
            raw: [UInt8],
            pocketV2Scale: PocketV2Scale = .segment0To14
        ) -> AudioChannelLevel? {
            guard raw.count >= 4 else { return nil }
            if raw.count >= 14 {
                return DJIAudioMeterDecoder.decode(raw: raw, pocketV2Scale: pocketV2Scale)
            }
            if let segments = DJIAudioMeterDecoder.decodeFourByteSegments(raw) {
                return segments
            }
            if let fixedSignedScale {
                return DJIAudioMeterDecoder.decode(raw: raw, signedInt16Scale: fixedSignedScale)
            }
            if latchedSignedScale == .tenthsDB {
                return DJIAudioMeterDecoder.decode(raw: raw, signedInt16Scale: .tenthsDB)
            }
            // All-zero silence is identical across both signed scales, so do not latch on zeros.
            if raw.allSatisfy({ $0 == 0 }) {
                return DJIAudioMeterDecoder.decode(raw: raw, signedInt16Scale: .wholeDB)
            }
            if let whole = DJIAudioMeterDecoder.decode(raw: raw, signedInt16Scale: .wholeDB) {
                latchedSignedScale = .wholeDB
                return whole
            }
            if let tenths = DJIAudioMeterDecoder.decode(raw: raw, signedInt16Scale: .tenthsDB) {
                latchedSignedScale = .tenthsDB
                return tenths
            }
            return nil
        }
    }
}

/// Broadcast PPM audio meter ballistics filter (instant attack, timed decay, peak hold).
///
/// Uses `MonotonicInstant` timestamps with `dt` clamped to `0...maxDeltaSeconds` so clock
/// anomalies or background pauses never produce negative decay or numerical spikes.
/// Honors camera-reported peak markers (`leftPeakDBFS` / `rightPeakDBFS`) when higher than the
/// instantaneous bar level so inter-frame transients are never lost.
public struct AudioMeterBallisticsFilter: Equatable, Sendable {
    private struct ChannelState: Equatable, Sendable {
        var levelDB: Double
        var peakDB: Double
        var peakAge: Double
    }

    public let floorDB: Double
    public let levelDecayPerSecond: Double
    public let peakHoldSeconds: Double
    public let peakDecayPerSecond: Double
    public let maxDeltaSeconds: Double

    private var left: ChannelState?
    private var right: ChannelState?
    private var lastTimestamp: MonotonicInstant?

    public init(
        floorDB: Double = MonitorAudioMeterBallistics.floorDB,
        levelDecayPerSecond: Double = MonitorAudioMeterBallistics.levelDecayPerSecond,
        peakHoldSeconds: Double = 1.5,
        peakDecayPerSecond: Double = MonitorAudioMeterBallistics.peakDecayPerSecond,
        maxDeltaSeconds: Double = 2.0
    ) {
        self.floorDB = floorDB.isFinite ? min(floorDB, -1.0) : MonitorAudioMeterBallistics.floorDB
        self.levelDecayPerSecond = levelDecayPerSecond.isFinite ? max(0, levelDecayPerSecond) : 26.0
        self.peakHoldSeconds = peakHoldSeconds.isFinite ? max(0, peakHoldSeconds) : 1.5
        self.peakDecayPerSecond = peakDecayPerSecond.isFinite ? max(0, peakDecayPerSecond) : 12.0
        self.maxDeltaSeconds = maxDeltaSeconds.isFinite ? max(0, maxDeltaSeconds) : 2.0
    }

    /// Clears all bar, peak-hold, and timing state (call on disconnect/reconnect/reset).
    public mutating func reset() {
        left = nil
        right = nil
        lastTimestamp = nil
    }

    /// Advances the filter to `timestamp` with a new instantaneous stereo reading and returns
    /// the smoothed levels plus peak-hold markers.
    public mutating func process(
        _ incoming: AudioChannelLevel,
        at timestamp: MonotonicInstant
    ) -> AudioChannelLevel {
        let dt: Double
        if let previous = lastTimestamp {
            let delta = timestamp - previous
            let rawSeconds = Double(delta.components.seconds)
                + (Double(delta.components.attoseconds) / 1e18)
            dt = min(max(rawSeconds, 0.0), maxDeltaSeconds)
            if timestamp > previous {
                lastTimestamp = timestamp
            }
        } else {
            dt = 0.0
            lastTimestamp = timestamp
        }

        if let incomingLeft = incoming.leftDBFS {
            left = step(
                channel: left,
                incomingDB: incomingLeft,
                incomingPeakDB: incoming.leftPeakDBFS,
                dt: dt
            )
        } else {
            left = nil
        }

        if let incomingRight = incoming.rightDBFS {
            right = step(
                channel: right,
                incomingDB: incomingRight,
                incomingPeakDB: incoming.rightPeakDBFS,
                dt: dt
            )
        } else {
            right = nil
        }

        return AudioChannelLevel(
            leftDBFS: left?.levelDB,
            rightDBFS: right?.levelDB,
            leftPeakDBFS: left?.peakDB,
            rightPeakDBFS: right?.peakDB
        )
    }

    private func step(
        channel previous: ChannelState?,
        incomingDB rawIncoming: Double,
        incomingPeakDB rawIncomingPeak: Double?,
        dt: Double
    ) -> ChannelState {
        let incoming = clampDB(rawIncoming)
        let incomingPeak = max(incoming, rawIncomingPeak.map(clampDB) ?? incoming)
        guard let previous else {
            return ChannelState(levelDB: incoming, peakDB: incomingPeak, peakAge: 0.0)
        }
        let decayedLevel = max(floorDB, previous.levelDB - levelDecayPerSecond * dt)
        let nextLevel = max(incoming, decayedLevel)

        let nextPeak: Double
        let nextPeakAge: Double
        if incomingPeak >= previous.peakDB {
            nextPeak = incomingPeak
            nextPeakAge = 0.0
        } else {
            let aged = previous.peakAge + dt
            if aged <= peakHoldSeconds {
                nextPeak = max(previous.peakDB, nextLevel)
                nextPeakAge = aged
            } else {
                let decayDt = min(dt, aged - peakHoldSeconds)
                let decayedPeak = max(floorDB, previous.peakDB - peakDecayPerSecond * decayDt)
                let candidatePeak = max(nextLevel, incomingPeak)
                if candidatePeak >= decayedPeak {
                    nextPeak = candidatePeak
                    nextPeakAge = 0.0
                } else {
                    nextPeak = decayedPeak
                    nextPeakAge = aged
                }
            }
        }

        return ChannelState(
            levelDB: nextLevel,
            peakDB: max(nextPeak, nextLevel),
            peakAge: nextPeakAge
        )
    }

    private func clampDB(_ value: Double) -> Double {
        guard value.isFinite else { return floorDB }
        if value <= floorDB { return floorDB }
        if value >= 0.0 { return 0.0 }
        return value
    }
}
