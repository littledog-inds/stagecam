import Foundation

/// Standard SMPTE 12M Linear Timecode (LTC) frame rates supported by StageCam.
/// Mirrors `StageCamKit/LTCGenerator.swift` exactly so chirps encoded on iOS decode identically on macOS.
public enum LTCFrameRate: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case fps24 = "24"
    case fps25 = "25"
    case fps2997DropFrame = "29.97 DF"
    case fps30 = "30"

    public var id: String { rawValue }

    /// Exact frame rate in frames per second (`30000 / 1001` for NTSC 29.97 DF).
    public var exactFramesPerSecond: Double {
        switch self {
        case .fps24: 24.0
        case .fps25: 25.0
        case .fps2997DropFrame: 30_000.0 / 1_001.0
        case .fps30: 30.0
        }
    }

    /// Exact rational frame duration for Final Cut Pro FCPXML.
    public var frameDuration: RationalTime {
        switch self {
        case .fps24: RationalTime(numerator: 1, denominator: 24)
        case .fps25: RationalTime(numerator: 1, denominator: 25)
        case .fps2997DropFrame: RationalTime(numerator: 1_001, denominator: 30_000)
        case .fps30: RationalTime(numerator: 1, denominator: 30)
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

    public var isDropFrame: Bool {
        self == .fps2997DropFrame
    }

    /// Total frames in 24 hours at this SMPTE frame rate.
    public var framesPer24Hours: Int {
        if isDropFrame {
            // 29.97 DF: 17,982 frames per 10 minutes * 6 * 24 = 2,589,408 frames per 24h.
            return 2_589_408
        }
        return 86_400 * nominalFramesPerSecond
    }

    /// SMPTE 12M-1 biphase-mark polarity correction bit index within the 80-bit frame:
    /// bit 59 for 25 fps (EBU / PAL), bit 27 for 24, 29.97 DF, and 30 fps.
    public var biphaseCorrectionBitIndex: Int {
        switch self {
        case .fps25: 59
        case .fps24, .fps2997DropFrame, .fps30: 27
        }
    }

    public var fcpxmlTCFormat: String {
        isDropFrame ? "DF" : "NDF"
    }

    public var displayLabel: String {
        switch self {
        case .fps24: "24 fps"
        case .fps25: "25 fps"
        case .fps2997DropFrame: "29.97 DF"
        case .fps30: "30 fps"
        }
    }

    /// Parses explicit user/CLI frame rate strings (`"24"`, `"25"`, `"29.97"`, `"29.97 DF"`, `"29.97df"`, `"30"`).
    /// Strictly rejects unsupported explicit rates (never silently maps unknown numbers to 30 fps).
    public static func parse(_ raw: String) -> LTCFrameRate? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "24", "24fps", "24.0":
            return .fps24
        case "25", "25fps", "25.0":
            return .fps25
        case "29.97", "29.97 df", "29.97df", "2997", "ntsc":
            return .fps2997DropFrame
        case "30", "30fps", "30.0":
            return .fps30
        default:
            return nil
        }
    }

    /// Maps an observed camera frame rate (`24`, `25`, `29.97`, `30`, `50`, `59.94`, `60`) to the
    /// matching LTC sync rate, defaulting to `.fps30` when unknown.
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
}

/// Validation and synthesis errors thrown by StageCamSync's SMPTE 12M LTC codec.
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

/// Validated SMPTE 12M timecode (`HH:MM:SS:FF` NDF or `HH:MM:SS;FF` DF).
public struct SMPTETimecode: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public let hours: Int
    public let minutes: Int
    public let seconds: Int
    public let frames: Int
    public let dropFrame: Bool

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

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let hours = try c.decode(Int.self, forKey: .hours)
        let minutes = try c.decode(Int.self, forKey: .minutes)
        let seconds = try c.decode(Int.self, forKey: .seconds)
        let frames = try c.decode(Int.self, forKey: .frames)
        let dropFrame = try c.decode(Bool.self, forKey: .dropFrame)
        try self.init(hours: hours, minutes: minutes, seconds: seconds, frames: frames, dropFrame: dropFrame)
    }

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
            throw LTCError.invalidTimecode("\(formatted) is skipped in 29.97 drop-frame")
        }
    }

    /// Parses `"HH:MM:SS:FF"` (NDF) or `"HH:MM:SS;FF"` (DF).
    public static func parse(_ raw: String, frameRate: LTCFrameRate? = nil) throws -> SMPTETimecode {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let isDropSeparator = trimmed.contains(";")
        let parts = trimmed.split(whereSeparator: { $0 == ":" || $0 == ";" })
        guard parts.count == 4,
              let h = Int(parts[0]),
              let m = Int(parts[1]),
              let s = Int(parts[2]),
              let f = Int(parts[3])
        else {
            throw LTCError.invalidTimecode("cannot parse '\(raw)' as HH:MM:SS:FF or HH:MM:SS;FF")
        }
        let dropFlag = frameRate?.isDropFrame ?? isDropSeparator
        let tc = try SMPTETimecode(hours: h, minutes: m, seconds: s, frames: f, dropFrame: dropFlag)
        if let frameRate {
            try tc.validate(for: frameRate)
        }
        return tc
    }

    /// Converts this timecode into its exact zero-based frame count since `00:00:00:00` at `frameRate`.
    public func frameIndex(for frameRate: LTCFrameRate) -> Int {
        if frameRate.isDropFrame {
            let totalMinutes = hours * 60 + minutes
            let droppedFrames = 2 * (totalMinutes - totalMinutes / 10)
            let nominal = ((hours * 3_600 + minutes * 60 + seconds) * 30) + frames
            return nominal - droppedFrames
        } else {
            return ((hours * 3_600 + minutes * 60 + seconds) * frameRate.nominalFramesPerSecond) + frames
        }
    }

    /// Exact rational time since midnight at `frameRate`.
    public func rationalTime(for frameRate: LTCFrameRate) -> RationalTime {
        RationalTime(frames: Int64(frameIndex(for: frameRate)), frameDuration: frameRate.frameDuration)
    }

    /// Elapsed seconds since midnight at `frameRate.exactFramesPerSecond`.
    public func secondsSinceMidnight(for frameRate: LTCFrameRate) -> Double {
        Double(frameIndex(for: frameRate)) / frameRate.exactFramesPerSecond
    }

    /// Converts a continuous zero-based frame count since midnight into a valid `SMPTETimecode`
    /// (wrapping modulo 24 hours and applying exact SMPTE 12M drop-frame numbering for `29.97 DF`).
    public static func fromFrameIndex(_ rawFrameIndex: Int, frameRate: LTCFrameRate) -> SMPTETimecode {
        let framesPer24Hours = frameRate.framesPer24Hours
        let normalized = ((rawFrameIndex % framesPer24Hours) + framesPer24Hours) % framesPer24Hours
        if frameRate.isDropFrame {
            let framesPer10Minutes = 17_982
            let framesPerMinute = 1_798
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
            let f = normalized % nominal
            let totalSeconds = normalized / nominal
            let s = totalSeconds % 60
            let min = (totalSeconds / 60) % 60
            let h = (totalSeconds / 3_600) % 24
            return try! SMPTETimecode(hours: h, minutes: min, seconds: s, frames: f, frameRate: frameRate)
        }
    }

    /// Derives a valid SMPTE time-of-day timecode from a `Date`.
    public static func fromDate(
        _ date: Date,
        frameRate: LTCFrameRate,
        timeZone: TimeZone = TimeZone(secondsFromGMT: 0) ?? .current
    ) -> SMPTETimecode {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let comps = calendar.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        let h = min(max(comps.hour ?? 0, 0), 23)
        let m = min(max(comps.minute ?? 0, 0), 59)
        let s = min(max(comps.second ?? 0, 0), 59)
        let nanos = min(max(comps.nanosecond ?? 0, 0), 999_999_999)
        let elapsedSeconds = Double(h * 3_600 + m * 60 + s) + Double(nanos) / 1_000_000_000.0
        let frameIndex = Int((elapsedSeconds * frameRate.exactFramesPerSecond).rounded(.down))
        return fromFrameIndex(frameIndex, frameRate: frameRate)
    }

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

    public func advancing(byFrames count: Int, frameRate: LTCFrameRate) throws -> SMPTETimecode {
        try validate(for: frameRate)
        return Self.fromFrameIndex(frameIndex(for: frameRate) + count, frameRate: frameRate)
    }

    public var formatted: String {
        let separator = dropFrame ? ";" : ":"
        return String(format: "%02d:%02d:%02d%@%02d", hours, minutes, seconds, separator, frames)
    }

    public var description: String { formatted }
}

/// Complete synthesized LTC audio sync chirp (exact parity with `StageCamKit.LTCChirpPayload`).
public struct LTCChirpPayload: Equatable, Sendable {
    public let startTimecode: SMPTETimecode
    public let endTimecode: SMPTETimecode
    public let frameRate: LTCFrameRate
    public let sampleRate: Int
    public let frameCount: Int
    public let durationSeconds: Double
    public let firstFrameOffsetSeconds: Double
    public let gainDBFS: Double
    public let pcmSamples: [Float]
    public let wavData: Data
}

/// Pure-Swift SMPTE 12M LTC encoder matching `StageCamKit/LTCGenerator.swift` bit-for-bit.
public enum LTCGenerator {
    public static let syncWord: UInt16 = 0x3FFD
    public static let defaultSampleRate: Int = 48_000
    public static let defaultDurationSeconds: Double = 3.0
    public static let defaultGainDBFS: Double = -12.0
    public static let silencePadSeconds: Double = 0.010

    public static func encodeFrameBits(
        timecode: SMPTETimecode,
        frameRate: LTCFrameRate
    ) throws -> [Bool] {
        try timecode.validate(for: frameRate)
        var bits = [Bool](repeating: false, count: 80)

        writeBCD(timecode.frames % 10, into: &bits, startIndex: 0, width: 4)
        writeBCD(timecode.frames / 10, into: &bits, startIndex: 8, width: 2)
        bits[10] = frameRate.isDropFrame

        writeBCD(timecode.seconds % 10, into: &bits, startIndex: 16, width: 4)
        writeBCD(timecode.seconds / 10, into: &bits, startIndex: 24, width: 3)

        writeBCD(timecode.minutes % 10, into: &bits, startIndex: 32, width: 4)
        writeBCD(timecode.minutes / 10, into: &bits, startIndex: 40, width: 3)

        writeBCD(timecode.hours % 10, into: &bits, startIndex: 48, width: 4)
        writeBCD(timecode.hours / 10, into: &bits, startIndex: 56, width: 2)

        for offset in 0..<16 {
            let shift = 15 - offset
            bits[64 + offset] = ((syncWord >> shift) & 1) == 1
        }

        let correctionIndex = frameRate.biphaseCorrectionBitIndex
        var ones = 0
        for index in 0..<80 where index != correctionIndex {
            if bits[index] { ones += 1 }
        }
        bits[correctionIndex] = (ones % 2 != 0)
        return bits
    }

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

        var raw = [Float](repeating: 0.0, count: totalSamples)
        for idx in 0..<activeSampleCount {
            let continuousHalfBit = (Double(idx) + 0.5) / halfBitDurationSamples
            let halfBitIndex = min(Int(floor(continuousHalfBit)), halfBitPolarities.count - 1)
            raw[padSamples + idx] = halfBitPolarities[halfBitIndex] * amplitude
        }

        var smoothed = [Float](repeating: 0.0, count: totalSamples)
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

    public static func encodePCM16WAV(samples: [Float], sampleRate: Int) -> Data {
        encodePCM16WAV(channels: [samples], sampleRate: sampleRate)
    }

    /// Encodes 1 or more Float32 channels into canonical 16-bit interleaved little-endian RIFF/WAVE bytes.
    public static func encodePCM16WAV(
        channels: [[Float]],
        sampleRate: Int,
        bwfTimeReferenceSamples: UInt64? = nil,
        bwfOriginator: String? = nil
    ) -> Data {
        let channelCount = max(1, channels.count)
        let frameCount = channels.map(\.count).max() ?? 0
        let dataByteCount = frameCount * channelCount * 2

        var bextChunk = Data()
        if let timeRef = bwfTimeReferenceSamples {
            // Standard Broadcast Wave `bext` v1 chunk (602 bytes body).
            var body = Data(count: 602)
            let originator = (bwfOriginator ?? "StageCamSync").prefix(32)
            let origBytes = Array(originator.utf8)
            for i in 0..<origBytes.count {
                body[256 + i] = origBytes[i]
            }
            let low = UInt32(truncatingIfNeeded: timeRef)
            let high = UInt32(truncatingIfNeeded: timeRef >> 32)
            writeUInt32LE(low, into: &body, at: 338)
            writeUInt32LE(high, into: &body, at: 342)
            // Version = 1
            writeUInt16LE(1, into: &body, at: 346)

            bextChunk.append(contentsOf: [0x62, 0x65, 0x78, 0x74]) // "bext"
            appendLittleEndian(UInt32(body.count), to: &bextChunk)
            bextChunk.append(body)
        }

        let riffChunkSize = UInt32(4 + bextChunk.count + 24 + 8 + dataByteCount)
        let sampleRate32 = UInt32(sampleRate)
        let blockAlign = UInt16(channelCount * 2)
        let byteRate = sampleRate32 * UInt32(blockAlign)

        var data = Data()
        data.reserveCapacity(Int(riffChunkSize) + 8)

        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLittleEndian(riffChunkSize, to: &data)
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"

        if !bextChunk.isEmpty {
            data.append(bextChunk)
        }

        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLittleEndian(UInt32(16), to: &data)
        appendLittleEndian(UInt16(1), to: &data)          // PCM
        appendLittleEndian(UInt16(channelCount), to: &data)
        appendLittleEndian(sampleRate32, to: &data)
        appendLittleEndian(byteRate, to: &data)
        appendLittleEndian(blockAlign, to: &data)
        appendLittleEndian(UInt16(16), to: &data)

        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLittleEndian(UInt32(dataByteCount), to: &data)

        for frame in 0..<frameCount {
            for ch in 0..<channelCount {
                let sample = frame < channels[ch].count ? channels[ch][frame] : 0.0
                let clamped = max(-1.0 as Float, min(1.0 as Float, sample))
                let scaled = Int16((clamped * 32_767.0).rounded())
                appendLittleEndian(UInt16(bitPattern: scaled), to: &data)
            }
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

    private static func writeUInt32LE(_ value: UInt32, into data: inout Data, at offset: Int) {
        data[offset] = UInt8(value & 0xFF)
        data[offset + 1] = UInt8((value >> 8) & 0xFF)
        data[offset + 2] = UInt8((value >> 16) & 0xFF)
        data[offset + 3] = UInt8((value >> 24) & 0xFF)
    }

    private static func writeUInt16LE(_ value: UInt16, into data: inout Data, at offset: Int) {
        data[offset] = UInt8(value & 0xFF)
        data[offset + 1] = UInt8((value >> 8) & 0xFF)
    }
}

/// Single decoded SMPTE 12M LTC frame with its exact sub-sample start position in the audio buffer.
public struct DecodedLTCFrame: Codable, Equatable, Hashable, Sendable {
    public let timecode: SMPTETimecode
    public let frameRate: LTCFrameRate
    /// Sub-sample index where bit 0 of this LTC frame begins in the source audio buffer.
    public let startSample: Double
    /// Exact timestamp in seconds from the start of the audio buffer (`startSample / Double(sampleRate)`).
    public let startSeconds: Double
    /// Source audio channel index (0-based), or `-1` for mono mixdown.
    public let channelIndex: Int

    public init(
        timecode: SMPTETimecode,
        frameRate: LTCFrameRate,
        startSample: Double,
        startSeconds: Double,
        channelIndex: Int = 0
    ) {
        self.timecode = timecode
        self.frameRate = frameRate
        self.startSample = startSample
        self.startSeconds = startSeconds
        self.channelIndex = channelIndex
    }
}

/// Aggregated clip-start timecode measurement derived from one or more decoded LTC chirps in a clip.
public struct LTCSyncMeasurement: Codable, Equatable, Sendable {
    public let frameRate: LTCFrameRate
    /// Estimated clip start timecode on the SMPTE clock (accounting for the chirp's audio offset inside the clip).
    public let clipStartTimecode: SMPTETimecode
    /// Continuous clip start position in seconds on the SMPTE clock (may be sub-frame accurate).
    public let clipStartSeconds: Double
    /// Number of validated LTC frames contributing to this measurement.
    public let validFrameCount: Int
    /// First validated decoded LTC frame.
    public let firstDecodedFrame: DecodedLTCFrame
    /// Last validated decoded LTC frame.
    public let lastDecodedFrame: DecodedLTCFrame
    /// Measured clock drift in parts-per-million when opening and closing chirps span >= 10 seconds.
    public let estimatedDriftPPM: Double?
    /// Channel index where the winning LTC signal was decoded.
    public let channelIndex: Int
    /// Confidence in `[0, 1]` based on consecutive frame run length and timing residual.
    public let confidence: Double
}

/// Pure-Swift SMPTE 12M LTC biphase-mark decoder with exact sub-sample timestamp tracking.
/// No GPL/LGPL C libraries are used.
public enum LTCDecoder {
    /// Decodes an 80-bit SMPTE 12M LTC frame into a validated `SMPTETimecode`.
    public static func decodeFrameBits(
        _ bits: [Bool],
        frameRate: LTCFrameRate
    ) -> SMPTETimecode? {
        guard bits.count == 80 else { return nil }

        var sync: UInt16 = 0
        for offset in 0..<16 {
            sync = (sync << 1) | (bits[64 + offset] ? 1 : 0)
        }
        guard sync == LTCGenerator.syncWord else { return nil }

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

    /// Decodes biphase-mark (BMC) PCM Float32 audio into every valid SMPTE 12M frame with its exact
    /// sub-sample bit-0 position. Applies DC-blocking and adaptive deadband thresholding so quiet
    /// room-recorded chirps decode reliably without false-triggering on silence.
    public static func decodeTimed(
        samples: [Float],
        sampleRate: Int,
        frameRate: LTCFrameRate,
        channelIndex: Int = 0
    ) -> [DecodedLTCFrame] {
        guard samples.count >= 16, sampleRate > 0 else { return [] }

        // Remove DC offset / low-frequency rumble with a lightweight 1-pole high-pass filter
        // (fc ~ 38 Hz at 48 kHz; LTC carrier is 960–2400 Hz, so phase shift is < 0.15 samples).
        let filtered = removeDCAndLowRumble(samples)
        var peakAbs: Float = 0
        for v in filtered {
            let a = abs(v)
            if a > peakAbs { peakAbs = a }
        }
        guard peakAbs >= 0.002 else { return [] }

        let noiseFloor: Float = min(0.01, max(0.0008, peakAbs * 0.02))
        var crossings: [Double] = []
        crossings.reserveCapacity(filtered.count / 10)

        var lastSign = 0
        var lastNonZeroIndex = 0
        var lastNonZeroValue: Float = 0

        for i in 0..<filtered.count {
            let v = filtered[i]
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

        guard crossings.count >= 82 else { return [] }

        let nominalBitSamples = Double(sampleRate) / (80.0 * frameRate.exactFramesPerSecond)
        let minHalfBit = nominalBitSamples * 0.25
        let halfToFullThreshold = nominalBitSamples * 0.75
        let maxFullBit = nominalBitSamples * 1.35

        var decodedBits: [Bool] = []
        var bitStartSamples: [Double] = []
        decodedBits.reserveCapacity(crossings.count)
        bitStartSamples.reserveCapacity(crossings.count)

        var awaitingSecondHalf = false
        var pendingBitStart: Double = 0

        for idx in 1..<crossings.count {
            let dt = crossings[idx] - crossings[idx - 1]
            if dt < minHalfBit || dt > maxFullBit {
                awaitingSecondHalf = false
                continue
            }
            if dt < halfToFullThreshold {
                if awaitingSecondHalf {
                    decodedBits.append(true)
                    bitStartSamples.append(pendingBitStart)
                    awaitingSecondHalf = false
                } else {
                    awaitingSecondHalf = true
                    pendingBitStart = crossings[idx - 1]
                }
            } else {
                awaitingSecondHalf = false
                decodedBits.append(false)
                bitStartSamples.append(crossings[idx - 1])
            }
        }

        guard decodedBits.count >= 80 else { return [] }

        var results: [DecodedLTCFrame] = []
        var cursor = 0
        while cursor + 80 <= decodedBits.count {
            let slice = Array(decodedBits[cursor..<(cursor + 80)])
            if let tc = decodeFrameBits(slice, frameRate: frameRate) {
                let startSample = bitStartSamples[cursor]
                results.append(
                    DecodedLTCFrame(
                        timecode: tc,
                        frameRate: frameRate,
                        startSample: startSample,
                        startSeconds: startSample / Double(sampleRate),
                        channelIndex: channelIndex
                    )
                )
                cursor += 80
            } else {
                cursor += 1
            }
        }
        return results
    }

    /// Convenience helper returning just the decoded `SMPTETimecode` sequence.
    public static func decode(
        samples: [Float],
        sampleRate: Int,
        frameRate: LTCFrameRate
    ) -> [SMPTETimecode] {
        decodeTimed(samples: samples, sampleRate: sampleRate, frameRate: frameRate).map(\.timecode)
    }

    /// Scans all channels individually (plus a mono mixdown if multi-channel) across candidate frame
    /// rates (trying `preferredFrameRate` first) and computes a robust clip-start timecode measurement.
    public static func measureSync(
        channels: [[Float]],
        sampleRate: Int,
        preferredFrameRate: LTCFrameRate? = nil
    ) -> LTCSyncMeasurement? {
        guard !channels.isEmpty, sampleRate > 0 else { return nil }

        var candidateRates: [LTCFrameRate] = []
        if let preferred = preferredFrameRate {
            candidateRates.append(preferred)
        }
        for rate in [LTCFrameRate.fps30, .fps2997DropFrame, .fps25, .fps24] where !candidateRates.contains(rate) {
            candidateRates.append(rate)
        }

        var candidateBuffers: [(channelIndex: Int, samples: [Float])] = channels.enumerated().map { ($0.offset, $0.element) }
        if channels.count > 1 {
            let minLen = channels.map(\.count).min() ?? 0
            if minLen > 0 {
                var mono = [Float](repeating: 0, count: minLen)
                let inv = 1.0 / Float(channels.count)
                for ch in channels {
                    for i in 0..<minLen {
                        mono[i] += ch[i] * inv
                    }
                }
                candidateBuffers.append((-1, mono))
            }
        }

        var bestCandidate: (measurement: LTCSyncMeasurement, cadenceError: Double)?

        for rate in candidateRates {
            for candidate in candidateBuffers {
                let rawFrames = decodeTimed(
                    samples: candidate.samples,
                    sampleRate: sampleRate,
                    frameRate: rate,
                    channelIndex: candidate.channelIndex
                )
                guard !rawFrames.isEmpty else { continue }
                if let (measurement, cadenceError) = aggregateMeasurement(
                    frames: rawFrames,
                    frameRate: rate,
                    channelIndex: candidate.channelIndex
                ) {
                    if let currentBest = bestCandidate {
                        let newMulti = measurement.validFrameCount >= 2
                        let curMulti = currentBest.measurement.validFrameCount >= 2
                        let better: Bool
                        if newMulti != curMulti {
                            better = newMulti
                        } else if newMulti && abs(cadenceError - currentBest.cadenceError) > 0.01 {
                            // Compare measured inter-frame cadence error against candidate rate
                            // so a 24 fps chirp is never accepted as 25 fps (4.17% cadence error).
                            better = cadenceError < currentBest.cadenceError
                        } else if measurement.validFrameCount != currentBest.measurement.validFrameCount {
                            better = measurement.validFrameCount > currentBest.measurement.validFrameCount
                        } else if rate == preferredFrameRate && currentBest.measurement.frameRate != preferredFrameRate {
                            better = true
                        } else if (candidate.channelIndex >= 0) != (currentBest.measurement.channelIndex >= 0) {
                            // Prefer an isolated LTC audio channel over a multi-channel mono mixdown on ties.
                            better = candidate.channelIndex >= 0
                        } else {
                            better = cadenceError < currentBest.cadenceError
                        }
                        if better {
                            bestCandidate = (measurement, cadenceError)
                        }
                    } else {
                        bestCandidate = (measurement, cadenceError)
                    }
                }
            }
        }

        return bestCandidate?.measurement
    }

    private static func aggregateMeasurement(
        frames: [DecodedLTCFrame],
        frameRate: LTCFrameRate,
        channelIndex: Int
    ) -> (measurement: LTCSyncMeasurement, cadenceError: Double)? {
        guard !frames.isEmpty else { return nil }

        let nominalFrameDur = 1.0 / frameRate.exactFramesPerSecond
        let framesPer24h = frameRate.framesPer24Hours

        // Identify consecutive monotonic runs (frame[i+1] == frame[i] + 1 and dt within +/-15% of 1 frame).
        var validRuns: [[DecodedLTCFrame]] = []
        var currentRun: [DecodedLTCFrame] = [frames[0]]
        for idx in 1..<frames.count {
            let prev = frames[idx - 1]
            let curr = frames[idx]
            let prevIdx = prev.timecode.frameIndex(for: frameRate)
            let currIdx = curr.timecode.frameIndex(for: frameRate)
            let frameStep = (currIdx - prevIdx + framesPer24h) % framesPer24h
            let dt = curr.startSeconds - prev.startSeconds
            if frameStep == 1 && abs(dt - nominalFrameDur) <= nominalFrameDur * 0.15 {
                currentRun.append(curr)
            } else {
                if currentRun.count >= 2 {
                    validRuns.append(currentRun)
                }
                currentRun = [curr]
            }
        }
        if currentRun.count >= 2 {
            validRuns.append(currentRun)
        }

        let validated: [DecodedLTCFrame]
        let hasMultiFrameRun = !validRuns.isEmpty
        if hasMultiFrameRun {
            // Keep all runs consistent with the dominant run (allows both opening & closing chirps).
            let primaryRun = validRuns.max(by: { $0.count < $1.count })!
            let primaryAnchor = primaryRun[0]
            let primaryTCFrames = Double(primaryAnchor.timecode.frameIndex(for: frameRate))
            let primaryClipStart = (primaryTCFrames / frameRate.exactFramesPerSecond) - primaryAnchor.startSeconds
            let daySec = Double(framesPer24h) / frameRate.exactFramesPerSecond

            var consistent: [DecodedLTCFrame] = []
            for run in validRuns {
                let first = run[0]
                let startSec = unwrappedClipStartSeconds(
                    frame: first,
                    referenceClipStart: primaryClipStart,
                    frameRate: frameRate,
                    daySeconds: daySec
                )
                // Accept runs whose implied clip start agrees within 0.25s (accommodates realistic crystal drift over hours).
                if abs(startSec - primaryClipStart) <= 0.25 {
                    consistent.append(contentsOf: run)
                }
            }
            validated = consistent.isEmpty ? primaryRun : consistent
        } else {
            // Single isolated frame (e.g. ultra-short 1-frame test fixture).
            validated = [frames[0]]
        }

        guard let first = validated.first, let last = validated.last else { return nil }
        let daySeconds = Double(framesPer24h) / frameRate.exactFramesPerSecond
        let anchorStart = first.timecode.secondsSinceMidnight(for: frameRate) - first.startSeconds

        let pairs: [(clipSec: Double, timelineSec: Double)] = validated.map { f in
            let estStart = unwrappedClipStartSeconds(
                frame: f,
                referenceClipStart: anchorStart,
                frameRate: frameRate,
                daySeconds: daySeconds
            )
            return (clipSec: f.startSeconds, timelineSec: estStart + f.startSeconds)
        }

        let spanSeconds = last.startSeconds - first.startSeconds
        let clipStartSeconds: Double
        var driftPPM: Double?

        if validated.count >= 4 && spanSeconds >= 10.0 {
            // Ordinary least-squares regression across opening and closing chirps:
            // timelineSec = intercept + slope * clipSec.
            let n = Double(pairs.count)
            let meanX = pairs.reduce(0.0) { $0 + $1.clipSec } / n
            let meanY = pairs.reduce(0.0) { $0 + $1.timelineSec } / n
            var num = 0.0
            var den = 0.0
            for p in pairs {
                let dx = p.clipSec - meanX
                num += dx * (p.timelineSec - meanY)
                den += dx * dx
            }
            if den > 1e-9 {
                let slope = num / den
                let intercept = meanY - slope * meanX
                clipStartSeconds = intercept
                let ppm = (slope - 1.0) * 1_000_000.0
                if ppm.isFinite && abs(ppm) < 5_000 {
                    driftPPM = ppm
                }
            } else {
                clipStartSeconds = median(pairs.map { $0.timelineSec - $0.clipSec })
            }
        } else {
            clipStartSeconds = median(pairs.map { $0.timelineSec - $0.clipSec })
        }

        let startFrameIndex = Int((clipStartSeconds * frameRate.exactFramesPerSecond).rounded())
        let clipStartTC = SMPTETimecode.fromFrameIndex(startFrameIndex, frameRate: frameRate)
        let confidence: Double = hasMultiFrameRun
            ? min(1.0, 0.70 + 0.05 * Double(min(validated.count, 6)))
            : 0.40

        // Compute mean relative inter-frame cadence error across consecutive frames.
        var cadenceErrors: [Double] = []
        for idx in 1..<validated.count {
            let prev = validated[idx - 1]
            let curr = validated[idx]
            let prevIdx = prev.timecode.frameIndex(for: frameRate)
            let currIdx = curr.timecode.frameIndex(for: frameRate)
            let step = (currIdx - prevIdx + framesPer24h) % framesPer24h
            if step == 1 {
                let dt = curr.startSeconds - prev.startSeconds
                cadenceErrors.append(abs(dt - nominalFrameDur) / nominalFrameDur)
            }
        }
        let meanCadenceError = cadenceErrors.isEmpty
            ? 1.0
            : cadenceErrors.reduce(0.0, +) / Double(cadenceErrors.count)

        let measurement = LTCSyncMeasurement(
            frameRate: frameRate,
            clipStartTimecode: clipStartTC,
            clipStartSeconds: clipStartSeconds,
            validFrameCount: validated.count,
            firstDecodedFrame: first,
            lastDecodedFrame: last,
            estimatedDriftPPM: driftPPM,
            channelIndex: channelIndex,
            confidence: confidence
        )
        return (measurement, meanCadenceError)
    }

    private static func unwrappedClipStartSeconds(
        frame: DecodedLTCFrame,
        referenceClipStart: Double,
        frameRate: LTCFrameRate,
        daySeconds: Double
    ) -> Double {
        var est = frame.timecode.secondsSinceMidnight(for: frameRate) - frame.startSeconds
        let halfDay = daySeconds * 0.5
        if est - referenceClipStart > halfDay {
            est -= daySeconds
        } else if referenceClipStart - est > halfDay {
            est += daySeconds
        }
        return est
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 {
            return sorted[mid]
        }
        return 0.5 * (sorted[mid - 1] + sorted[mid])
    }

    private static func removeDCAndLowRumble(_ input: [Float]) -> [Float] {
        guard input.count >= 2 else { return input }
        var out = [Float](repeating: 0, count: input.count)
        let alpha: Float = 0.995
        var prevIn: Float = input[0]
        var prevOut: Float = 0
        out[0] = 0
        for i in 1..<input.count {
            let x = input[i]
            let y = x - prevIn + alpha * prevOut
            out[i] = y
            prevIn = x
            prevOut = y
        }
        return out
    }

    private static func readBCD(_ bits: [Bool], startIndex: Int, width: Int) -> Int {
        var value = 0
        for offset in 0..<width where bits[startIndex + offset] {
            value |= (1 << offset)
        }
        return value
    }
}
