import Foundation
#if canImport(AVFoundation)
import AVFoundation
#endif
import Observation

/// Standard SMPTE 12M Linear Timecode (LTC) frame rates supported by StageCam's in-house generator.
public enum LTCFrameRate: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case fps24 = "24"
    case fps25 = "25"
    case fps2997DropFrame = "29.97 DF"
    case fps30 = "30"

    public var id: String { rawValue }

    /// Exact frame rate in frames per second (uses exact `30000 / 1001` for NTSC 29.97 DF).
    public var exactFramesPerSecond: Double {
        switch self {
        case .fps24: 24.0
        case .fps25: 25.0
        case .fps2997DropFrame: 30_000.0 / 1_001.0
        case .fps30: 30.0
        }
    }

    /// Integer frame count per nominal second (`24`, `25`, or `30`).
    public var nominalFramesPerSecond: Int {
        switch self {
        case .fps24: 24
        case .fps25: 25
        case .fps2997DropFrame: 30
        case .fps30: 30
        }
    }

    /// Whether SMPTE 12M drop-frame counting applies (skips frames 00 and 01 at every minute except every 10th).
    public var isDropFrame: Bool {
        self == .fps2997DropFrame
    }

    /// SMPTE 12M-1 / `libltc` biphase-mark polarity correction bit index within the 80-bit frame:
    /// bit 59 for 25 fps (EBU / PAL `LTC_TV_625_50`), bit 27 for 24, 29.97 DF, and 30 fps.
    public var biphaseCorrectionBitIndex: Int {
        switch self {
        case .fps25: 59
        case .fps24, .fps2997DropFrame, .fps30: 27
        }
    }

    /// Human-readable label for UI pickers.
    public var displayLabel: String {
        switch self {
        case .fps24: "24 fps"
        case .fps25: "25 fps"
        case .fps2997DropFrame: "29.97 DF"
        case .fps30: "30 fps"
        }
    }

    /// Maps an observed camera frame rate (e.g., `24`, `25`, `29.97`, `30`, `50`, `59.94`, `60`) to
    /// the best matching LTC sync rate, defaulting to `.fps30` when unknown.
    /// Uses tight tolerances around `29.97` (`30000/1001`) and `59.94` (`60000/1001`) so exact
    /// integer `30.0` and `60.0` fps cameras stay on `.fps30` instead of drop-frame.
    public static func recommended(for fps: Double?) -> LTCFrameRate {
        guard let fps, fps.isFinite, fps > 0 else { return .fps30 }
        let ntsc2997 = 30_000.0 / 1_001.0
        let ntsc5994 = 60_000.0 / 1_001.0
        if abs(fps - ntsc2997) <= 0.01 || abs(fps - ntsc5994) <= 0.015 {
            return .fps2997DropFrame
        }
        if abs(fps - 25.0) <= 0.05 || abs(fps - 50.0) <= 0.1 {
            return .fps25
        }
        if abs(fps - 24.0) <= 0.05 || abs(fps - (24_000.0 / 1_001.0)) <= 0.01 || abs(fps - 48.0) <= 0.1 {
            return .fps24
        }
        return .fps30
    }

    /// Selects a default LTC frame rate from the live `FrameRateAudit`, falling back to `.fps30`.
    /// Preserves fractional NTSC rates (`29.97`/`59.94`) by voting over non-overridden raw camera
    /// frame rates instead of rounding through integer DJI presets.
    public static func recommended(for audit: FrameRateAudit) -> LTCFrameRate {
        switch audit.status {
        case .aligned(let fps):
            return recommended(for: fps)
        case .harmonicMultiple(let baseFPS):
            return recommended(for: baseFPS)
        case .overridden(let underlying, _):
            switch underlying {
            case .aligned(let fps):
                return recommended(for: fps)
            case .harmonicMultiple(let baseFPS):
                return recommended(for: baseFPS)
            case .mismatch:
                break
            }
        case .insufficientData, .mismatch:
            break
        }

        let nonOverridden = audit.entries.filter { !$0.isOverrideAllowed }
        let pool = nonOverridden.isEmpty ? audit.entries : nonOverridden
        guard !pool.isEmpty else { return .fps30 }

        var counts: [LTCFrameRate: Int] = [:]
        for entry in pool {
            counts[recommended(for: entry.fps), default: 0] += 1
        }
        return counts.max { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            if lhs.key == .fps30 { return false }
            if rhs.key == .fps30 { return true }
            return lhs.key.exactFramesPerSecond > rhs.key.exactFramesPerSecond
        }?.key ?? .fps30
    }
}

/// Validation and synthesis errors thrown by StageCam's SMPTE 12M LTC encoder/decoder.
public enum LTCError: Error, Equatable, LocalizedError, Sendable {
    case invalidTimecode(String)
    case frameRateDropFrameMismatch(expectedDropFrame: Bool, actualDropFrame: Bool)
    case invalidDuration(Double)
    case invalidSampleRate(Int)
    case invalidWAVData(String)

    public var errorDescription: String? {
        switch self {
        case .invalidTimecode(let detail):
            "Invalid SMPTE timecode: \(detail)"
        case .frameRateDropFrameMismatch(let expected, let actual):
            "Timecode drop-frame flag (\(actual)) does not match frame rate (\(expected))."
        case .invalidDuration(let seconds):
            "Invalid LTC chirp duration: \(seconds)s."
        case .invalidSampleRate(let rate):
            "Unsupported LTC audio sample rate: \(rate) Hz."
        case .invalidWAVData(let detail):
            "Invalid WAV audio data: \(detail)"
        }
    }
}

/// Validated SMPTE 12M timecode value (`HH:MM:SS:FF` for non-drop-frame, `HH:MM:SS;FF` for drop-frame).
public struct SMPTETimecode: Codable, Equatable, Hashable, Sendable {
    public let hours: Int
    public let minutes: Int
    public let seconds: Int
    public let frames: Int
    public let dropFrame: Bool

    /// Creates a validated SMPTE timecode with strict bounds (`hours 0...23`, `minutes 0...59`,
    /// `seconds 0...59`, `frames 0...29`) and drop-frame forbidden-frame checks.
    public init(
        hours: Int,
        minutes: Int,
        seconds: Int,
        frames: Int,
        dropFrame: Bool = false
    ) throws {
        guard (0...23).contains(hours) else {
            throw LTCError.invalidTimecode("hours \(hours) out of range 0...23")
        }
        guard (0...59).contains(minutes) else {
            throw LTCError.invalidTimecode("minutes \(minutes) out of range 0...59")
        }
        guard (0...59).contains(seconds) else {
            throw LTCError.invalidTimecode("seconds \(seconds) out of range 0...59")
        }
        guard (0...29).contains(frames) else {
            throw LTCError.invalidTimecode("frames \(frames) out of range 0...29")
        }
        if dropFrame && seconds == 0 && (minutes % 10 != 0) && frames < 2 {
            throw LTCError.invalidTimecode(
                String(format: "%02d:%02d:%02d;%02d is skipped in 29.97 drop-frame", hours, minutes, seconds, frames)
            )
        }
        self.hours = hours
        self.minutes = minutes
        self.seconds = seconds
        self.frames = frames
        self.dropFrame = dropFrame
    }

    /// Creates a validated SMPTE timecode bound to `frameRate` (enforcing `frames < nominalFramesPerSecond`
    /// and matching drop-frame semantics).
    public init(
        hours: Int,
        minutes: Int,
        seconds: Int,
        frames: Int,
        frameRate: LTCFrameRate
    ) throws {
        try self.init(
            hours: hours,
            minutes: minutes,
            seconds: seconds,
            frames: frames,
            dropFrame: frameRate.isDropFrame
        )
        try validate(for: frameRate)
    }

    private enum CodingKeys: String, CodingKey {
        case hours, minutes, seconds, frames, dropFrame
    }

    /// Decodes via the strict throwing initializer so malformed JSON cannot bypass range or drop-frame checks.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let hours = try c.decode(Int.self, forKey: .hours)
        let minutes = try c.decode(Int.self, forKey: .minutes)
        let seconds = try c.decode(Int.self, forKey: .seconds)
        let frames = try c.decode(Int.self, forKey: .frames)
        let dropFrame = try c.decode(Bool.self, forKey: .dropFrame)
        try self.init(hours: hours, minutes: minutes, seconds: seconds, frames: frames, dropFrame: dropFrame)
    }

    /// Validates that this timecode is legal for `frameRate`.
    public func validate(for frameRate: LTCFrameRate) throws {
        guard (0...23).contains(hours) else {
            throw LTCError.invalidTimecode("hours \(hours) out of range 0...23")
        }
        guard (0...59).contains(minutes) else {
            throw LTCError.invalidTimecode("minutes \(minutes) out of range 0...59")
        }
        guard (0...59).contains(seconds) else {
            throw LTCError.invalidTimecode("seconds \(seconds) out of range 0...59")
        }
        if dropFrame != frameRate.isDropFrame {
            throw LTCError.frameRateDropFrameMismatch(
                expectedDropFrame: frameRate.isDropFrame,
                actualDropFrame: dropFrame
            )
        }
        guard (0..<frameRate.nominalFramesPerSecond).contains(frames) else {
            throw LTCError.invalidTimecode(
                "frames \(frames) out of range 0..<\(frameRate.nominalFramesPerSecond) for \(frameRate.displayLabel)"
            )
        }
        if frameRate.isDropFrame && seconds == 0 && (minutes % 10 != 0) && frames < 2 {
            throw LTCError.invalidTimecode(
                "\(formatted) is skipped in 29.97 drop-frame"
            )
        }
    }

    /// Rounds `date` forward to the next exact whole-frame boundary at `frameRate` (zero sub-frame
    /// offset) so scheduled opening and closing chirps align to the exact LTC frame grid.
    public static func nextFrameBoundary(
        after date: Date,
        frameRate: LTCFrameRate,
        timeZone: TimeZone = .current
    ) -> (airDate: Date, timecode: SMPTETimecode) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let dayStart = calendar.startOfDay(for: date)
        let elapsedSeconds = max(0, date.timeIntervalSince(dayStart))
        let fps = frameRate.exactFramesPerSecond
        let nextFrameIndex = Int(ceil(elapsedSeconds * fps))
        let alignedAirDate = dayStart.addingTimeInterval(Double(nextFrameIndex) / fps)
        let tc = fromFrameIndex(nextFrameIndex, frameRate: frameRate)
        return (airDate: alignedAirDate, timecode: tc)
    }

    /// Derives a valid SMPTE time-of-day timecode from a wall-clock `Date`, converting elapsed
    /// time since local midnight using `frameRate.exactFramesPerSecond` so 29.97 drop-frame
    /// advances monotonically without clumping at non-tenth minute boundaries.
    public static func fromDate(
        _ date: Date,
        frameRate: LTCFrameRate,
        timeZone: TimeZone = .current
    ) -> SMPTETimecode {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let comps = calendar.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        let h = min(max(comps.hour ?? 0, 0), 23)
        let m = min(max(comps.minute ?? 0, 0), 59)
        let s = min(max(comps.second ?? 0, 0), 59)
        let nanos = min(max(comps.nanosecond ?? 0, 0), 999_999_999)
        let elapsedSeconds = Double(h * 3_600 + m * 60 + s) + Double(nanos) / 1_000_000_000.0
        let frameIndex = Int(floor(elapsedSeconds * frameRate.exactFramesPerSecond))
        return fromFrameIndex(frameIndex, frameRate: frameRate)
    }

    /// Converts a continuous zero-based frame count since midnight into a valid `SMPTETimecode`
    /// (wrapping modulo 24 hours and applying exact SMPTE 12M drop-frame numbering for `29.97 DF`).
    public static func fromFrameIndex(_ rawFrameIndex: Int, frameRate: LTCFrameRate) -> SMPTETimecode {
        if frameRate.isDropFrame {
            // 29.97 DF: 17,982 frames per 10 minutes, 1,798 frames per non-tenth minute, 2,589,408 frames per 24h.
            let framesPer10Minutes = 17_982
            let framesPerMinute = 1_798
            let framesPer24Hours = 24 * 6 * framesPer10Minutes
            let normalized = ((rawFrameIndex % framesPer24Hours) + framesPer24Hours) % framesPer24Hours

            let tenMinuteBlocks = normalized / framesPer10Minutes
            let remainder = normalized % framesPer10Minutes
            let adjusted: Int
            if remainder < 2 {
                adjusted = normalized + 18 * tenMinuteBlocks
            } else {
                adjusted = normalized + 18 * tenMinuteBlocks + 2 * ((remainder - 2) / framesPerMinute)
            }

            let f = adjusted % 30
            let s = (adjusted / 30) % 60
            let min = (adjusted / 1_800) % 60
            let h = (adjusted / 108_000) % 24
            return try! SMPTETimecode(hours: h, minutes: min, seconds: s, frames: f, frameRate: frameRate)
        } else {
            let nominal = frameRate.nominalFramesPerSecond
            let framesPer24Hours = 86_400 * nominal
            let normalized = ((rawFrameIndex % framesPer24Hours) + framesPer24Hours) % framesPer24Hours
            let f = normalized % nominal
            let totalSeconds = normalized / nominal
            let s = totalSeconds % 60
            let min = (totalSeconds / 60) % 60
            let h = (totalSeconds / 3_600) % 24
            return try! SMPTETimecode(hours: h, minutes: min, seconds: s, frames: f, frameRate: frameRate)
        }
    }

    /// Advances by exactly one SMPTE frame at `frameRate`, honoring 29.97 drop-frame rollover
    /// (skipping frames 00 and 01 at every minute except every 10th) and 24-hour wrap-around.
    public func nextFrame(frameRate: LTCFrameRate) throws -> SMPTETimecode {
        try validate(for: frameRate)
        var f = frames + 1
        var s = seconds
        var m = minutes
        var h = hours
        if f >= frameRate.nominalFramesPerSecond {
            f = 0
            s += 1
            if s >= 60 {
                s = 0
                m += 1
                if m >= 60 {
                    m = 0
                    h = (h + 1) % 24
                }
                if frameRate.isDropFrame && (m % 10 != 0) {
                    f = 2
                }
            }
        }
        return try SMPTETimecode(hours: h, minutes: m, seconds: s, frames: f, frameRate: frameRate)
    }

    /// Advances by `count` frames (`count >= 0`) at `frameRate`.
    public func advancing(byFrames count: Int, frameRate: LTCFrameRate) throws -> SMPTETimecode {
        try validate(for: frameRate)
        guard count >= 0 else {
            throw LTCError.invalidTimecode("Frame advance count must be non-negative (got \(count))")
        }
        var current = self
        for _ in 0..<count {
            current = try current.nextFrame(frameRate: frameRate)
        }
        return current
    }

    /// Standard SMPTE string formatting (`HH:MM:SS:FF` NDF, `HH:MM:SS;FF` DF).
    public var formatted: String {
        let separator = dropFrame ? ";" : ":"
        return String(format: "%02d:%02d:%02d%@%02d", hours, minutes, seconds, separator, frames)
    }
}

/// Complete synthesized LTC audio sync chirp ready for playback or verification.
public struct LTCChirpPayload: Equatable, Sendable {
    public let startTimecode: SMPTETimecode
    public let endTimecode: SMPTETimecode
    public let frameRate: LTCFrameRate
    public let sampleRate: Int
    public let frameCount: Int
    public let durationSeconds: Double
    /// Offset in seconds from the start of `wavData` to the opening zero-crossing of frame 0 bit 0
    /// (leading silence pad plus 1 leading boundary half-bit).
    public let firstFrameOffsetSeconds: Double
    public let gainDBFS: Double
    public let pcmSamples: [Float]
    public let wavData: Data

    public init(
        startTimecode: SMPTETimecode,
        endTimecode: SMPTETimecode,
        frameRate: LTCFrameRate,
        sampleRate: Int,
        frameCount: Int,
        durationSeconds: Double,
        firstFrameOffsetSeconds: Double = 0,
        gainDBFS: Double,
        pcmSamples: [Float],
        wavData: Data
    ) {
        self.startTimecode = startTimecode
        self.endTimecode = endTimecode
        self.frameRate = frameRate
        self.sampleRate = sampleRate
        self.frameCount = frameCount
        self.durationSeconds = durationSeconds
        self.firstFrameOffsetSeconds = firstFrameOffsetSeconds
        self.gainDBFS = gainDBFS
        self.pcmSamples = pcmSamples
        self.wavData = wavData
    }
}

/// MIT-clean, pure-Swift SMPTE 12M Linear Timecode (LTC) encoder and 48 kHz biphase-mark PCM/WAV synthesizer.
/// Avoids statically linking LGPL `libltc` on iOS while remaining bitstream-compatible with SMPTE 12M / `libltc`.
public enum LTCGenerator {
    /// Standard 16-bit SMPTE 12M forward sync word (`0011 1111 1111 1101`, bits 64..79).
    public static let syncWord: UInt16 = 0x3FFD
    /// Default broadcast audio sample rate (48 kHz).
    public static let defaultSampleRate: Int = 48_000
    /// Default pre-show sync chirp duration (3.0 seconds).
    public static let defaultDurationSeconds: Double = 3.0
    /// Safe auditorium headroom (`-12 dBFS`, linear amplitude ~0.251) so venue PA and camera mics do not clip.
    public static let defaultGainDBFS: Double = -12.0
    /// Leading and trailing zero-silence pad around the LTC burst (10 ms) to prevent speaker pop clicks.
    public static let silencePadSeconds: Double = 0.010

    /// Encodes a single `SMPTETimecode` into its exact 80-bit SMPTE 12M LTC bitstream (`bits[0]` transmitted first).
    public static func encodeFrameBits(
        timecode: SMPTETimecode,
        frameRate: LTCFrameRate
    ) throws -> [Bool] {
        try timecode.validate(for: frameRate)
        var bits = [Bool](repeating: false, count: 80)

        // Bits 0..3: frame units (BCD, LSB first)
        writeBCD(timecode.frames % 10, into: &bits, startIndex: 0, width: 4)
        // Bits 4..7: user bits group 1 (0)
        // Bits 8..9: frame tens (BCD, LSB first)
        writeBCD(timecode.frames / 10, into: &bits, startIndex: 8, width: 2)
        // Bit 10: drop-frame flag
        bits[10] = frameRate.isDropFrame
        // Bit 11: color frame flag (0)
        // Bits 12..15: user bits group 2 (0)

        // Bits 16..19: seconds units (BCD, LSB first)
        writeBCD(timecode.seconds % 10, into: &bits, startIndex: 16, width: 4)
        // Bits 20..23: user bits group 3 (0)
        // Bits 24..26: seconds tens (BCD, LSB first)
        writeBCD(timecode.seconds / 10, into: &bits, startIndex: 24, width: 3)
        // Bit 27: biphase polarity correction for 24/29.97/30 fps, BGF0 (0) for 25 fps
        // Bits 28..31: user bits group 4 (0)

        // Bits 32..35: minutes units (BCD, LSB first)
        writeBCD(timecode.minutes % 10, into: &bits, startIndex: 32, width: 4)
        // Bits 36..39: user bits group 5 (0)
        // Bits 40..42: minutes tens (BCD, LSB first)
        writeBCD(timecode.minutes / 10, into: &bits, startIndex: 40, width: 3)
        // Bit 43: BGF0/BGF2 (0)
        // Bits 44..47: user bits group 6 (0)

        // Bits 48..51: hours units (BCD, LSB first)
        writeBCD(timecode.hours % 10, into: &bits, startIndex: 48, width: 4)
        // Bits 52..55: user bits group 7 (0)
        // Bits 56..57: hours tens (BCD, LSB first)
        writeBCD(timecode.hours / 10, into: &bits, startIndex: 56, width: 2)
        // Bit 58: BGF1 (0)
        // Bit 59: biphase polarity correction for 25 fps, BGF2 (0) for 24/29.97/30 fps
        // Bits 60..63: user bits group 8 (0)

        // Bits 64..79: 16-bit SMPTE 12M sync word `0x3FFD` (`0011 1111 1111 1101`, bit 64 = MSB `0`, bit 79 = LSB `1`)
        for offset in 0..<16 {
            let shift = 15 - offset
            bits[64 + offset] = ((syncWord >> shift) & 1) == 1
        }

        // Biphase-mark polarity correction bit ensures an even count of 0s (and therefore 1s) across all 80 bits.
        let correctionIndex = frameRate.biphaseCorrectionBitIndex
        var ones = 0
        for index in 0..<80 where index != correctionIndex {
            if bits[index] { ones += 1 }
        }
        bits[correctionIndex] = (ones % 2 != 0)

        return bits
    }

    /// Packs the 80-bit SMPTE 12M frame into 10 bytes (bit 0 at LSB of byte 0, ..., bit 79 at MSB of byte 9).
    public static func encodeFrameBytes(
        timecode: SMPTETimecode,
        frameRate: LTCFrameRate
    ) throws -> [UInt8] {
        let bits = try encodeFrameBits(timecode: timecode, frameRate: frameRate)
        var bytes = [UInt8](repeating: 0, count: 10)
        for index in 0..<80 where bits[index] {
            bytes[index / 8] |= UInt8(1 << (index % 8))
        }
        return bytes
    }

    /// Synthesizes a multi-frame biphase-mark (BMC) LTC audio sync chirp as both Float32 PCM samples
    /// and an in-memory canonical 16-bit mono WAV file.
    public static func generateChirp(
        startTimecode: SMPTETimecode,
        frameRate: LTCFrameRate,
        durationSeconds: Double = defaultDurationSeconds,
        sampleRate: Int = defaultSampleRate,
        gainDBFS: Double = defaultGainDBFS
    ) throws -> LTCChirpPayload {
        try startTimecode.validate(for: frameRate)
        guard durationSeconds.isFinite, durationSeconds >= 0.1, durationSeconds <= 30.0 else {
            throw LTCError.invalidDuration(durationSeconds)
        }
        guard (44_100...96_000).contains(sampleRate) else {
            throw LTCError.invalidSampleRate(sampleRate)
        }

        let clampedGain = min(max(gainDBFS, -36.0), -3.0)
        let amplitude = Float(pow(10.0, clampedGain / 20.0))

        let frameCount = max(1, Int((durationSeconds * frameRate.exactFramesPerSecond).rounded()))
        var allBits: [Bool] = []
        allBits.reserveCapacity(frameCount * 80)

        var currentTC = startTimecode
        var lastTC = startTimecode
        for frameIndex in 0..<frameCount {
            let frameBits = try encodeFrameBits(timecode: currentTC, frameRate: frameRate)
            allBits.append(contentsOf: frameBits)
            lastTC = currentTC
            if frameIndex + 1 < frameCount {
                currentTC = try currentTC.nextFrame(frameRate: frameRate)
            }
        }

        // Convert the continuous bitstream into half-bit polarity states using biphase-mark (BMC):
        // every bit starts with a polarity flip; a `1` bit adds a second flip at the bit midpoint.
        // Bracket the burst with a 1-half-bit lead-in and 1-half-bit lead-out of opposite polarity
        // so bit 0 of the first frame and bit 79 of the final frame both have full-amplitude
        // opening and closing zero-crossings (prevents losing edge frames in `libltc` / BMC decoders).
        var halfBitPolarities: [Float] = []
        halfBitPolarities.reserveCapacity(allBits.count * 2 + 2)
        var polarity: Float = -1.0
        halfBitPolarities.append(polarity)
        for bit in allBits {
            polarity = -polarity
            halfBitPolarities.append(polarity)
            if bit {
                polarity = -polarity
            }
            halfBitPolarities.append(polarity)
        }
        polarity = -polarity
        halfBitPolarities.append(polarity)

        let halfBitDurationSamples = Double(sampleRate) / (160.0 * frameRate.exactFramesPerSecond)
        let activeSampleCount = Int((Double(halfBitPolarities.count) * halfBitDurationSamples).rounded())
        let padSamples = Int((Double(sampleRate) * silencePadSeconds).rounded())
        let totalSamples = padSamples + activeSampleCount + padSamples

        // Build target waveform then apply SMPTE-friendly ~40 us rise-time edge smoothing (2 samples at 48 kHz)
        // so transitions stay crisp for `libltc` without ultrasonic square-wave harshness or DC pops.
        var raw = [Float](repeating: 0.0, count: totalSamples)
        for idx in 0..<activeSampleCount {
            let continuousHalfBit = (Double(idx) + 0.5) / halfBitDurationSamples
            let halfBitIndex = min(Int(floor(continuousHalfBit)), halfBitPolarities.count - 1)
            raw[padSamples + idx] = halfBitPolarities[halfBitIndex] * amplitude
        }

        var smoothed = [Float](repeating: 0.0, count: totalSamples)
        // 3-tap symmetric raised-edge kernel [0.25, 0.5, 0.25] preserves zero-crossing phase symmetry
        // and yields a ~42 us rise time at 48 kHz (within SMPTE 12M's 25-50 us target).
        if totalSamples >= 3 {
            smoothed[0] = raw[0]
            for i in 1..<(totalSamples - 1) {
                smoothed[i] = 0.25 * raw[i - 1] + 0.5 * raw[i] + 0.25 * raw[i + 1]
            }
            smoothed[totalSamples - 1] = raw[totalSamples - 1]
        } else {
            smoothed = raw
        }

        let wavData = encodePCM16WAV(samples: smoothed, sampleRate: sampleRate)
        let firstFrameOffsetSeconds = (Double(padSamples) + halfBitDurationSamples) / Double(sampleRate)
        return LTCChirpPayload(
            startTimecode: startTimecode,
            endTimecode: lastTC,
            frameRate: frameRate,
            sampleRate: sampleRate,
            frameCount: frameCount,
            durationSeconds: Double(totalSamples) / Double(sampleRate),
            firstFrameOffsetSeconds: firstFrameOffsetSeconds,
            gainDBFS: clampedGain,
            pcmSamples: smoothed,
            wavData: wavData
        )
    }

    /// Convenience helper generating a chirp anchored to a wall-clock `Date` (e.g., Showtime / take start).
    public static func generateChirp(
        startDate: Date = Date(),
        frameRate: LTCFrameRate,
        durationSeconds: Double = defaultDurationSeconds,
        sampleRate: Int = defaultSampleRate,
        gainDBFS: Double = defaultGainDBFS,
        timeZone: TimeZone = .current
    ) throws -> LTCChirpPayload {
        let startTC = SMPTETimecode.fromDate(startDate, frameRate: frameRate, timeZone: timeZone)
        return try generateChirp(
            startTimecode: startTC,
            frameRate: frameRate,
            durationSeconds: durationSeconds,
            sampleRate: sampleRate,
            gainDBFS: gainDBFS
        )
    }

    /// Encodes normalized mono Float32 PCM samples into canonical 16-bit little-endian RIFF/WAVE bytes.
    public static func encodePCM16WAV(samples: [Float], sampleRate: Int) -> Data {
        let dataByteCount = samples.count * 2
        let riffChunkSize = UInt32(36 + dataByteCount)
        let sampleRate32 = UInt32(sampleRate)
        let byteRate = sampleRate32 * 2
        let dataSize32 = UInt32(dataByteCount)

        var data = Data()
        data.reserveCapacity(44 + dataByteCount)

        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLittleEndian(riffChunkSize, to: &data)
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"

        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLittleEndian(UInt32(16), to: &data)         // PCM subchunk size
        appendLittleEndian(UInt16(1), to: &data)          // PCM format
        appendLittleEndian(UInt16(1), to: &data)          // mono
        appendLittleEndian(sampleRate32, to: &data)
        appendLittleEndian(byteRate, to: &data)
        appendLittleEndian(UInt16(2), to: &data)          // block align
        appendLittleEndian(UInt16(16), to: &data)         // bits per sample

        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLittleEndian(dataSize32, to: &data)

        for sample in samples {
            let clamped = max(-1.0 as Float, min(1.0 as Float, sample))
            let scaled = Int16((clamped * 32_767.0).rounded())
            appendLittleEndian(UInt16(bitPattern: scaled), to: &data)
        }
        return data
    }

    private static func writeBCD(_ value: Int, into bits: inout [Bool], startIndex: Int, width: Int) {
        for offset in 0..<width {
            bits[startIndex + offset] = ((value >> offset) & 1) == 1
        }
    }

    private static func appendLittleEndian(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendLittleEndian(_ value: UInt16, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}

/// Pure-Swift SMPTE 12M LTC bitstream and PCM audio decoder used to verify round-trip waveform fidelity.
public enum LTCDecoder {
    /// Decodes a single 80-bit SMPTE 12M LTC frame back into a validated `SMPTETimecode`.
    public static func decodeFrameBits(
        _ bits: [Bool],
        frameRate: LTCFrameRate
    ) -> SMPTETimecode? {
        guard bits.count == 80 else { return nil }

        // Verify exact 16-bit SMPTE 12M forward sync word (`0x3FFD`) at bits 64..79.
        var sync: UInt16 = 0
        for offset in 0..<16 {
            sync = (sync << 1) | (bits[64 + offset] ? 1 : 0)
        }
        guard sync == LTCGenerator.syncWord else { return nil }

        // Verify even parity across all 80 bits.
        var ones = 0
        for bit in bits where bit { ones += 1 }
        guard ones % 2 == 0 else { return nil }

        let frameUnits = readBCD(bits, startIndex: 0, width: 4)
        let frameTens = readBCD(bits, startIndex: 8, width: 2)
        let dropFlag = bits[10]
        let secUnits = readBCD(bits, startIndex: 16, width: 4)
        let secTens = readBCD(bits, startIndex: 24, width: 3)
        let minUnits = readBCD(bits, startIndex: 32, width: 4)
        let minTens = readBCD(bits, startIndex: 40, width: 3)
        let hourUnits = readBCD(bits, startIndex: 48, width: 4)
        let hourTens = readBCD(bits, startIndex: 56, width: 2)

        guard frameUnits <= 9, secUnits <= 9, minUnits <= 9, hourUnits <= 9 else { return nil }
        guard dropFlag == frameRate.isDropFrame else { return nil }

        let frames = frameTens * 10 + frameUnits
        let seconds = secTens * 10 + secUnits
        let minutes = minTens * 10 + minUnits
        let hours = hourTens * 10 + hourUnits

        return try? SMPTETimecode(
            hours: hours,
            minutes: minutes,
            seconds: seconds,
            frames: frames,
            frameRate: frameRate
        )
    }

    /// Decodes biphase-mark (BMC) PCM Float32 audio into every valid SMPTE 12M frame found in order.
    public static func decode(
        samples: [Float],
        sampleRate: Int,
        frameRate: LTCFrameRate
    ) -> [SMPTETimecode] {
        guard samples.count >= 2, sampleRate > 0 else { return [] }

        // Detect sub-sample zero-crossings outside a quiet noise deadband.
        let noiseFloor: Float = 0.005
        var crossings: [Double] = []
        crossings.reserveCapacity(samples.count / 10)

        var lastSign: Int = 0
        var lastNonZeroIndex: Int = 0
        var lastNonZeroValue: Float = 0

        for i in 0..<samples.count {
            let v = samples[i]
            if abs(v) < noiseFloor { continue }
            let sign = v > 0 ? 1 : -1
            if lastSign != 0 && sign != lastSign {
                let dv = abs(v - lastNonZeroValue)
                let frac = dv > 0 ? Double(abs(lastNonZeroValue)) / Double(dv) : 0.5
                let position = Double(lastNonZeroIndex) + frac * Double(i - lastNonZeroIndex)
                crossings.append(position)
            }
            lastSign = sign
            lastNonZeroIndex = i
            lastNonZeroValue = v
        }

        guard crossings.count >= 2 else { return [] }

        let nominalBitSamples = Double(sampleRate) / (80.0 * frameRate.exactFramesPerSecond)
        let minHalfBit = nominalBitSamples * 0.25
        let halfToFullThreshold = nominalBitSamples * 0.75
        let maxFullBit = nominalBitSamples * 1.35

        var decodedBits: [Bool] = []
        decodedBits.reserveCapacity(crossings.count)
        var awaitingSecondHalf = false

        for idx in 1..<crossings.count {
            let dt = crossings[idx] - crossings[idx - 1]
            if dt < minHalfBit || dt > maxFullBit {
                // Gap or noise spike — resynchronize bit phase.
                awaitingSecondHalf = false
                continue
            }
            if dt < halfToFullThreshold {
                if awaitingSecondHalf {
                    decodedBits.append(true)
                    awaitingSecondHalf = false
                } else {
                    awaitingSecondHalf = true
                }
            } else {
                // Full-bit interval represents binary `0`.
                awaitingSecondHalf = false
                decodedBits.append(false)
            }
        }

        guard decodedBits.count >= 80 else { return [] }

        var results: [SMPTETimecode] = []
        var cursor = 0
        while cursor + 80 <= decodedBits.count {
            let slice = Array(decodedBits[cursor..<(cursor + 80)])
            if let tc = decodeFrameBits(slice, frameRate: frameRate) {
                results.append(tc)
                cursor += 80
            } else {
                cursor += 1
            }
        }
        return results
    }

    /// Parses a canonical 16-bit mono PCM WAV file and decodes all SMPTE 12M LTC frames within it.
    public static func decodeWAV(
        _ rawData: Data,
        frameRate: LTCFrameRate
    ) throws -> [SMPTETimecode] {
        // Normalize Data slices with nonzero `startIndex` so 0-based byte offsets never trap.
        let data = rawData.startIndex == 0 ? rawData : Data(rawData)
        guard data.count >= 44 else {
            throw LTCError.invalidWAVData("WAV data shorter than 44-byte header")
        }
        guard String(data: data[0..<4], encoding: .ascii) == "RIFF",
              String(data: data[8..<12], encoding: .ascii) == "WAVE"
        else {
            throw LTCError.invalidWAVData("Missing RIFF/WAVE header")
        }

        var offset = 12
        var sampleRate: Int?
        var channels: UInt16?
        var bitsPerSample: UInt16?
        var audioFormat: UInt16?
        var pcmChunk: Data?

        while offset + 8 <= data.count {
            let chunkID = String(data: data[offset..<(offset + 4)], encoding: .ascii) ?? ""
            let chunkSize = Int(readUInt32LE(data, at: offset + 4))
            let bodyStart = offset + 8
            let bodyEnd = bodyStart + chunkSize
            guard bodyEnd <= data.count else {
                throw LTCError.invalidWAVData("Truncated chunk '\(chunkID)'")
            }

            if chunkID == "fmt " {
                guard chunkSize >= 16 else {
                    throw LTCError.invalidWAVData("fmt chunk smaller than 16 bytes")
                }
                audioFormat = readUInt16LE(data, at: bodyStart)
                channels = readUInt16LE(data, at: bodyStart + 2)
                sampleRate = Int(readUInt32LE(data, at: bodyStart + 4))
                bitsPerSample = readUInt16LE(data, at: bodyStart + 14)
            } else if chunkID == "data" {
                pcmChunk = data[bodyStart..<bodyEnd]
            }

            offset = bodyEnd + (chunkSize % 2)
        }

        guard audioFormat == 1, channels == 1, bitsPerSample == 16,
              let resolvedRate = sampleRate, resolvedRate > 0,
              let rawPCM = pcmChunk
        else {
            throw LTCError.invalidWAVData("Expected 16-bit mono PCM WAV")
        }

        let sampleCount = rawPCM.count / 2
        var samples = [Float](repeating: 0, count: sampleCount)
        rawPCM.withUnsafeBytes { buffer in
            for i in 0..<sampleCount {
                let lo = UInt16(buffer[i * 2])
                let hi = UInt16(buffer[i * 2 + 1])
                let signed = Int16(bitPattern: lo | (hi << 8))
                samples[i] = Float(signed) / 32_767.0
            }
        }
        return decode(samples: samples, sampleRate: resolvedRate, frameRate: frameRate)
    }

    private static func readBCD(_ bits: [Bool], startIndex: Int, width: Int) -> Int {
        var value = 0
        for offset in 0..<width where bits[startIndex + offset] {
            value |= (1 << offset)
        }
        return value
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}

#if canImport(AVFoundation)
private final class LTCAudioPlayerDelegateBridge: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
    private let onFinished: @Sendable (Bool, String?) -> Void

    init(onFinished: @escaping @Sendable (Bool, String?) -> Void) {
        self.onFinished = onFinished
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        onFinished(flag, flag ? nil : "LTC audio playback stopped before completing.")
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        onFinished(false, error?.localizedDescription ?? "LTC audio decode error occurred.")
    }
}

/// Testable abstraction over `AVAudioSession` so LTC interruption, route-change, media-services
/// reset, and `.notifyOthersOnDeactivation` teardown are verified deterministically across macOS
/// and iPad Simulator.
@MainActor
public protocol LTCAudioSessionManaging: AnyObject {
    func activateForPlayback() throws
    func deactivateNotifyingOthers() throws
    func currentOutputRouteDescription() -> String
}

@MainActor
private final class SystemLTCAudioSessionManager: LTCAudioSessionManaging {
    func activateForPlayback() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try session.setActive(true)
        #endif
    }

    func deactivateNotifyingOthers() throws {
        #if os(iOS)
        try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        #endif
    }

    func currentOutputRouteDescription() -> String {
        #if os(iOS)
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        guard !outputs.isEmpty else { return "Unavailable" }
        let labels = outputs.map { output -> String in
            let name = output.portName.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? output.portType.rawValue : name
        }
        return labels.joined(separator: " + ")
        #else
        return "System Default"
        #endif
    }
}

#if os(iOS)
private final class LTCAudioSessionObserverBox: @unchecked Sendable {
    private let tokens: [any NSObjectProtocol]

    init(
        onInterruptionBegan: @escaping @Sendable () -> Void,
        onRouteChange: @escaping @Sendable (UInt) -> Void,
        onMediaServicesReset: @escaping @Sendable () -> Void
    ) {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        let interruptionToken = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if typeRaw == AVAudioSession.InterruptionType.began.rawValue {
                onInterruptionBegan()
            }
        }
        let routeToken = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { notification in
            let reasonRaw = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
            onRouteChange(reasonRaw)
        }
        let resetToken = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session,
            queue: .main
        ) { _ in
            onMediaServicesReset()
        }
        self.tokens = [interruptionToken, routeToken, resetToken]
    }

    deinit {
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
    }
}
#endif

/// Lightweight `@MainActor` audio player that synthesizes an in-memory SMPTE 12M LTC WAV chirp
/// off the main thread and schedules playback against the hardware audio clock on an exact LTC
/// frame boundary so bit 0 of the first LTC frame airs at the encoded wall-clock timestamp.
@MainActor
@Observable
public final class LTCAudioPlayer {
    /// Initial lead time before scheduled live playback so synthesis and `prepareToPlay()` complete
    /// ahead of the target frame boundary without introducing variable timestamp offset.
    public static let liveScheduleLeadTimeSeconds: TimeInterval = 0.150
    /// Fallback lead time if the initial scheduling attempt misses its deadline (e.g., cold audio session).
    public static let retryScheduleLeadTimeSeconds: TimeInterval = 0.280
    /// Maximum tolerated lateness after `prepareToPlay()` before rejecting a stale chirp timestamp.
    public static let maxAcceptableLatenessSeconds: TimeInterval = 0.005

    public private(set) var isPlaying = false
    public private(set) var activeOutputRouteDescription: String
    public private(set) var lastChirpStartTimecode: SMPTETimecode?
    public private(set) var lastChirpEndTimecode: SMPTETimecode?
    public private(set) var lastChirpFrameRate: LTCFrameRate?
    /// Timestamp at which the most recent chirp was scheduled to air.
    public private(set) var lastChirpScheduledAt: Date?
    /// Timestamp at which the most recent chirp finished playing cleanly (nil until completion).
    public private(set) var lastChirpCompletedAt: Date?
    /// `true` only when the most recent chirp played all the way to clean completion.
    public private(set) var lastChirpDidComplete = false
    /// Compatibility alias updated strictly upon clean playback completion (never on schedule).
    public private(set) var lastChirpPlayedAt: Date?
    public private(set) var lastError: String?

    @ObservationIgnored private let audioSession: any LTCAudioSessionManaging
    @ObservationIgnored private let dateNow: @Sendable () -> Date
    @ObservationIgnored private var audioSessionActivated = false
    @ObservationIgnored private var audioPlayer: AVAudioPlayer?
    @ObservationIgnored private var delegateBridge: LTCAudioPlayerDelegateBridge?
    @ObservationIgnored private var synthesisTask: Task<Void, Never>?
    @ObservationIgnored private var playbackToken: UInt64 = 0
    @ObservationIgnored private let audioSessionOwnerID = UUID()
    @ObservationIgnored private let audioSessionCoordinator: StageCamAudioSessionCoordinator
    #if os(iOS)
    @ObservationIgnored private var sessionObserver: LTCAudioSessionObserverBox?
    #endif

    public convenience init(audioSessionCoordinator: StageCamAudioSessionCoordinator = .shared) {
        self.init(
            audioSession: SystemLTCAudioSessionManager(),
            audioSessionCoordinator: audioSessionCoordinator,
            dateNow: Date.init
        )
    }

    public init(
        audioSession: any LTCAudioSessionManaging,
        audioSessionCoordinator: StageCamAudioSessionCoordinator = .shared,
        dateNow: @escaping @Sendable () -> Date = Date.init
    ) {
        self.audioSession = audioSession
        self.audioSessionCoordinator = audioSessionCoordinator
        self.dateNow = dateNow
        self.activeOutputRouteDescription = audioSession.currentOutputRouteDescription()
        #if os(iOS)
        sessionObserver = LTCAudioSessionObserverBox(
            onInterruptionBegan: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleAudioInterruption()
                }
            },
            onRouteChange: { [weak self] reasonRaw in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw)
                    let shouldStop: Bool
                    let description: String
                    switch reason {
                    case .oldDeviceUnavailable:
                        shouldStop = true
                        description = "audio output disconnected"
                    case .categoryChange:
                        shouldStop = true
                        description = "audio category changed"
                    case .override:
                        shouldStop = true
                        description = "audio route overridden"
                    case .newDeviceAvailable:
                        shouldStop = false
                        description = "new audio device connected"
                    default:
                        shouldStop = false
                        description = "route updated"
                    }
                    self.handleAudioRouteChange(
                        reasonDescription: description,
                        shouldStopPlayback: shouldStop
                    )
                }
            },
            onMediaServicesReset: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleMediaServicesReset()
                }
            }
        )
        #endif
    }

    /// Refreshes the displayed active audio output route (e.g., Speaker, Headphones, USB Audio).
    public func refreshOutputRoute() {
        activeOutputRouteDescription = audioSession.currentOutputRouteDescription()
    }

    /// Synthesizes and plays an LTC sync chirp. When `startDate` is `nil` (default live mode),
    /// pre-warms the audio session, rounds the future target forward to an exact LTC frame boundary,
    /// and schedules `AVAudioPlayer.play(atTime:)` compensating for `firstFrameOffsetSeconds`.
    /// Rejects stale timestamps if audio preparation misses the scheduled deadline.
    public func playChirp(
        frameRate: LTCFrameRate,
        durationSeconds: Double = LTCGenerator.defaultDurationSeconds,
        startDate: Date? = nil,
        timeZone: TimeZone = .current
    ) {
        stop()
        lastError = nil
        lastChirpDidComplete = false
        playbackToken &+= 1
        let token = playbackToken
        isPlaying = true

        audioSessionCoordinator.beginLTCPlayback(ownerID: audioSessionOwnerID)
        configureAudioSessionIfNeeded()
        refreshOutputRoute()
        let isLiveWallClock = (startDate == nil)

        synthesisTask = Task { [weak self] in
            guard let self else { return }
            if !isLiveWallClock, let explicitDate = startDate {
                let tc = SMPTETimecode.fromDate(explicitDate, frameRate: frameRate, timeZone: timeZone)
                let result = await Self.synthesizePayload(
                    startTimecode: tc,
                    frameRate: frameRate,
                    durationSeconds: durationSeconds
                )
                guard !Task.isCancelled, self.playbackToken == token else { return }
                switch result {
                case .failure(let error):
                    self.isPlaying = false
                    self.lastError = error.localizedDescription
                    self.deactivateAudioSessionIfNeeded()
                    self.audioSessionCoordinator.endLTCPlayback(ownerID: self.audioSessionOwnerID)
                case .success(let payload):
                    _ = self.startPreparedPlayback(
                        payload: payload,
                        token: token,
                        targetAirDate: explicitDate,
                        scheduleAgainstClock: false
                    )
                }
                return
            }

            let leadTimes = [Self.liveScheduleLeadTimeSeconds, Self.retryScheduleLeadTimeSeconds]
            for (attempt, leadTime) in leadTimes.enumerated() {
                let boundary = SMPTETimecode.nextFrameBoundary(
                    after: self.dateNow().addingTimeInterval(leadTime),
                    frameRate: frameRate,
                    timeZone: timeZone
                )
                let result = await Self.synthesizePayload(
                    startTimecode: boundary.timecode,
                    frameRate: frameRate,
                    durationSeconds: durationSeconds
                )
                guard !Task.isCancelled, self.playbackToken == token else { return }
                switch result {
                case .failure(let error):
                    self.isPlaying = false
                    self.lastError = error.localizedDescription
                    self.deactivateAudioSessionIfNeeded()
                    self.audioSessionCoordinator.endLTCPlayback(ownerID: self.audioSessionOwnerID)
                    return
                case .success(let payload):
                    let outcome = self.startPreparedPlayback(
                        payload: payload,
                        token: token,
                        targetAirDate: boundary.airDate,
                        scheduleAgainstClock: true
                    )
                    switch outcome {
                    case .started, .failed:
                        return
                    case .missedDeadline:
                        if attempt + 1 >= leadTimes.count {
                            self.isPlaying = false
                            self.lastError = "Audio hardware missed the LTC frame deadline. Tap Play to retry."
                            self.deactivateAudioSessionIfNeeded()
                            self.audioSessionCoordinator.endLTCPlayback(ownerID: self.audioSessionOwnerID)
                            SessionLogStore.shared.append("ltc", "aborted stale chirp after \(leadTimes.count) scheduling attempts")
                            return
                        }
                    }
                }
            }
        }
    }

    /// Stops any in-flight synthesis or active LTC chirp playback cleanly and deactivates the
    /// audio session with `.notifyOthersOnDeactivation`.
    public func stop() {
        playbackToken &+= 1
        synthesisTask?.cancel()
        synthesisTask = nil
        audioPlayer?.stop()
        audioPlayer = nil
        delegateBridge = nil
        isPlaying = false
        deactivateAudioSessionIfNeeded()
        audioSessionCoordinator.endLTCPlayback(ownerID: audioSessionOwnerID)
    }

    /// Handles an `AVAudioSession.interruptionNotification` `.began` event cleanly.
    public func handleAudioInterruption() {
        let wasActive = isPlaying || audioSessionActivated
        guard wasActive else { return }
        stop()
        lastChirpDidComplete = false
        lastError = "LTC chirp interrupted by system audio. Replay the sync chirp."
        SessionLogStore.shared.append("ltc", "chirp interrupted by AVAudioSession interruption", severity: .warning)
    }

    /// Handles an `AVAudioSession.routeChangeNotification`, updating the visible output route and
    /// halting/resetting playback if the active output device disconnected or changed underneath.
    public func handleAudioRouteChange(reasonDescription: String, shouldStopPlayback: Bool) {
        refreshOutputRoute()
        guard shouldStopPlayback, isPlaying || audioSessionActivated else { return }
        stop()
        lastChirpDidComplete = false
        lastError = "LTC chirp stopped because audio output changed (\(reasonDescription)). Replay the sync chirp."
        SessionLogStore.shared.append(
            "ltc",
            "chirp stopped on audio route change (\(reasonDescription)) route=\(activeOutputRouteDescription)",
            severity: .warning
        )
    }

    /// Handles `AVAudioSession.mediaServicesWereResetNotification`, resetting audio player state cleanly.
    public func handleMediaServicesReset() {
        let wasActive = isPlaying || audioSessionActivated
        stop()
        refreshOutputRoute()
        if wasActive {
            lastChirpDidComplete = false
            lastError = "Audio services reset by iOS during LTC chirp. Replay the sync chirp."
        }
        SessionLogStore.shared.append("ltc", "AVAudioSession media services were reset; player reset", severity: .warning)
    }

    /// Records scheduled playback state cleanly for tests simulating an active chirp without
    /// requiring host audio hardware.
    internal func simulateActiveChirpForTesting(
        startTimecode: SMPTETimecode,
        endTimecode: SMPTETimecode,
        frameRate: LTCFrameRate,
        scheduledAt: Date
    ) -> UInt64 {
        stop()
        lastError = nil
        playbackToken &+= 1
        let token = playbackToken
        isPlaying = true
        audioSessionCoordinator.beginLTCPlayback(ownerID: audioSessionOwnerID)
        configureAudioSessionIfNeeded()
        refreshOutputRoute()
        lastChirpStartTimecode = startTimecode
        lastChirpEndTimecode = endTimecode
        lastChirpFrameRate = frameRate
        lastChirpScheduledAt = scheduledAt
        lastChirpDidComplete = false
        return token
    }

    internal func handlePlaybackDidFinish(token: UInt64, succeeded: Bool, errorDetail: String?) {
        guard playbackToken == token else { return }
        isPlaying = false
        audioPlayer = nil
        delegateBridge = nil
        deactivateAudioSessionIfNeeded()
        audioSessionCoordinator.endLTCPlayback(ownerID: audioSessionOwnerID)
        if succeeded {
            let completed = dateNow()
            lastChirpCompletedAt = completed
            lastChirpPlayedAt = completed
            lastChirpDidComplete = true
            SessionLogStore.shared.append("ltc", "chirp playback completed cleanly route=\(activeOutputRouteDescription)")
        } else {
            lastChirpDidComplete = false
            lastError = errorDetail ?? "LTC audio playback failed to complete."
            SessionLogStore.shared.append("ltc", "playback failed: \(lastError ?? "unknown")", severity: .warning)
        }
    }

    private enum ScheduleOutcome {
        case started
        case missedDeadline
        case failed
    }

    private static func synthesizePayload(
        startTimecode: SMPTETimecode,
        frameRate: LTCFrameRate,
        durationSeconds: Double
    ) async -> Result<LTCChirpPayload, any Error> {
        await Task.detached(priority: .userInitiated) {
            Result {
                try LTCGenerator.generateChirp(
                    startTimecode: startTimecode,
                    frameRate: frameRate,
                    durationSeconds: durationSeconds,
                    sampleRate: LTCGenerator.defaultSampleRate,
                    gainDBFS: LTCGenerator.defaultGainDBFS
                )
            }
        }.value
    }

    private func configureAudioSessionIfNeeded() {
        do {
            try audioSession.activateForPlayback()
            audioSessionActivated = true
        } catch {
            // Non-fatal: still attempt AVAudioPlayer playback if session configuration fails in simulator/restricted audio states.
            audioSessionActivated = false
            SessionLogStore.shared.append("ltc", "AVAudioSession setup warning: \(error.localizedDescription)", severity: .warning)
        }
    }

    private func deactivateAudioSessionIfNeeded() {
        guard audioSessionActivated else { return }
        audioSessionActivated = false
        do {
            try audioSession.deactivateNotifyingOthers()
        } catch {
            SessionLogStore.shared.append("ltc", "AVAudioSession deactivate warning: \(error.localizedDescription)", severity: .warning)
        }
    }

    private func startPreparedPlayback(
        payload: LTCChirpPayload,
        token: UInt64,
        targetAirDate: Date,
        scheduleAgainstClock: Bool
    ) -> ScheduleOutcome {
        do {
            let player = try AVAudioPlayer(data: payload.wavData, fileTypeHint: AVFileType.wav.rawValue)
            let bridge = LTCAudioPlayerDelegateBridge { [weak self] succeeded, errorDetail in
                Task { @MainActor [weak self] in
                    self?.handlePlaybackDidFinish(
                        token: token,
                        succeeded: succeeded,
                        errorDetail: errorDetail
                    )
                }
            }
            player.delegate = bridge
            player.prepareToPlay()

            let started: Bool
            if scheduleAgainstClock {
                // Re-check deadline AFTER `prepareToPlay()` so stale timestamps are never played.
                let remainingUntilWaveStart = targetAirDate.timeIntervalSinceNow - payload.firstFrameOffsetSeconds
                if remainingUntilWaveStart < -Self.maxAcceptableLatenessSeconds {
                    return .missedDeadline
                } else if remainingUntilWaveStart > 0.002 {
                    started = player.play(atTime: player.deviceCurrentTime + remainingUntilWaveStart)
                } else {
                    started = player.play()
                }
            } else {
                started = player.play()
            }

            guard started else {
                isPlaying = false
                lastChirpDidComplete = false
                lastError = "Unable to start LTC audio playback on this device."
                deactivateAudioSessionIfNeeded()
                audioSessionCoordinator.endLTCPlayback(ownerID: audioSessionOwnerID)
                return .failed
            }
            self.delegateBridge = bridge
            self.audioPlayer = player
            self.lastChirpStartTimecode = payload.startTimecode
            self.lastChirpEndTimecode = payload.endTimecode
            self.lastChirpFrameRate = payload.frameRate
            self.lastChirpScheduledAt = targetAirDate
            self.lastChirpDidComplete = false
            SessionLogStore.shared.append(
                "ltc",
                "scheduled chirp fps=\(payload.frameRate.rawValue) start=\(payload.startTimecode.formatted) end=\(payload.endTimecode.formatted) frames=\(payload.frameCount) route=\(activeOutputRouteDescription)"
            )
            return .started
        } catch {
            isPlaying = false
            lastChirpDidComplete = false
            lastError = "LTC playback error: \(error.localizedDescription)"
            deactivateAudioSessionIfNeeded()
            audioSessionCoordinator.endLTCPlayback(ownerID: audioSessionOwnerID)
            return .failed
        }
    }
}
#endif
