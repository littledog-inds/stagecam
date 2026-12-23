import Foundation
import Observation
import OpenCineCore
import OpenCineMulticam

/// Pure SMPTE timecode parsing, formatting, SMPTE 12M drop-frame indexing, and midnight-safe
/// arithmetic helpers over `OpenCineCore.CameraTimecode`.
public enum TimecodeCodec {
    public static let secondsPerDay: Double = 86_400

    /// Parses `"HH:MM:SS:FF"` (NDF) or `"HH:MM:SS;FF"` (DF) into `OpenCineCore.CameraTimecode`.
    public static func parse(_ raw: String?) -> CameraTimecode? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 11 else { return nil }
        let chars = Array(trimmed)
        guard chars[2] == ":", chars[5] == ":", (chars[8] == ":" || chars[8] == ";") else {
            return nil
        }
        let dropFrame = chars[8] == ";"
        guard let hours = parseTwoDigits(chars[0], chars[1]),
              let minutes = parseTwoDigits(chars[3], chars[4]),
              let seconds = parseTwoDigits(chars[6], chars[7]),
              let frames = parseTwoDigits(chars[9], chars[10]),
              (0..<24).contains(hours),
              (0..<60).contains(minutes),
              (0..<60).contains(seconds),
              (0..<60).contains(frames)
        else {
            return nil
        }
        return CameraTimecode(
            hours: hours,
            minutes: minutes,
            seconds: seconds,
            frames: frames,
            dropFrame: dropFrame
        )
    }

    /// Formats `CameraTimecode` as `"HH:MM:SS:FF"` or `"HH:MM:SS;FF"` when `dropFrame == true`.
    public static func format(_ tc: CameraTimecode) -> String {
        let sep = tc.dropFrame == true ? ";" : ":"
        return String(
            format: "%02d:%02d:%02d%@%02d",
            locale: Locale(identifier: "en_US_POSIX"),
            tc.hours,
            tc.minutes,
            tc.seconds,
            sep,
            tc.frames
        )
    }

    /// Converts a reported floating-point frame rate (e.g. `23.976`, `29.97`, `30.0`, `59.94`)
    /// into its nominal integer timecode counting rate (`24`, `25`, `30`, `50`, `60`).
    public static func nominalRate(from frameRate: Double?) -> Int? {
        guard let frameRate, frameRate.isFinite, frameRate >= 1 else { return nil }
        return max(1, Int(frameRate.rounded()))
    }

    /// SMPTE 12M drop count per non-10th minute (`2` for 29.97 DF, `4` for 59.94 DF, `0` otherwise).
    public static func dropCountPerMinute(nominalRate: Int) -> Int {
        switch nominalRate {
        case 30: 2
        case 60: 4
        default: 0
        }
    }

    /// Total frames in one 24-hour timecode day for `nominalRate` and `dropFrame`.
    public static func framesPerDay(nominalRate: Int, dropFrame: Bool) -> Int {
        let safeRate = max(1, nominalRate)
        let drop = dropFrame ? dropCountPerMinute(nominalRate: safeRate) : 0
        let framesPerHour = safeRate * 3600 - drop * 54
        return framesPerHour * 24
    }

    /// Converts `tc` to a 0-based frame index since midnight, applying exact SMPTE 12M
    /// drop-frame accounting when `tc.dropFrame == true`.
    public static func frameIndex(_ tc: CameraTimecode, nominalRate: Int) -> Int {
        let safeRate = max(1, nominalRate)
        let clampedFrames = min(max(0, tc.frames), safeRate - 1)
        let linear = (tc.hours * 3600 + tc.minutes * 60 + tc.seconds) * safeRate + clampedFrames
        let drop = (tc.dropFrame == true) ? dropCountPerMinute(nominalRate: safeRate) : 0
        guard drop > 0 else { return linear }
        let totalMinutes = tc.hours * 60 + tc.minutes
        let dropped = drop * (totalMinutes - totalMinutes / 10)
        return max(0, linear - dropped)
    }

    /// Converts a 0-based frame index since midnight back into a legal SMPTE `CameraTimecode`
    /// (never emitting illegal drop-frame labels such as `HH:MM:00;00` on non-10th minutes).
    public static func timecode(
        fromFrameIndex rawIndex: Int,
        nominalRate: Int,
        dropFrame: Bool? = nil
    ) -> CameraTimecode {
        let safeRate = max(1, nominalRate)
        let isDF = dropFrame == true && dropCountPerMinute(nominalRate: safeRate) > 0
        let dayFrames = framesPerDay(nominalRate: safeRate, dropFrame: isDF)
        var idx = rawIndex % dayFrames
        if idx < 0 { idx += dayFrames }

        let adjusted: Int
        if isDF {
            let drop = dropCountPerMinute(nominalRate: safeRate)
            let framesPer10Min = safeRate * 600 - drop * 9
            let framesPerMin = safeRate * 60 - drop
            let d10 = idx / framesPer10Min
            let m10 = idx % framesPer10Min
            if m10 < drop {
                adjusted = idx + drop * 9 * d10
            } else {
                adjusted = idx + drop * 9 * d10 + drop * ((m10 - drop) / framesPerMin)
            }
        } else {
            adjusted = idx
        }

        let frames = adjusted % safeRate
        let totalSeconds = adjusted / safeRate
        let seconds = totalSeconds % 60
        let minutes = (totalSeconds / 60) % 60
        let hours = (totalSeconds / 3600) % 24
        return CameraTimecode(
            hours: hours,
            minutes: minutes,
            seconds: seconds,
            frames: frames,
            dropFrame: dropFrame
        )
    }

    /// Converts a timecode to linear seconds-of-day at `nominalRate`.
    public static func secondsOfDay(_ tc: CameraTimecode, nominalRate: Int) -> Double {
        let safeRate = max(1, nominalRate)
        return Double(tc.hours * 3600 + tc.minutes * 60 + tc.seconds)
            + Double(tc.frames) / Double(safeRate)
    }

    /// Converts seconds-of-day back into a `CameraTimecode` at `nominalRate` (non-finite inputs clamp to 0).
    public static func timecode(
        secondsOfDay: Double,
        nominalRate: Int,
        dropFrame: Bool? = nil
    ) -> CameraTimecode {
        guard secondsOfDay.isFinite else {
            return CameraTimecode(hours: 0, minutes: 0, seconds: 0, frames: 0, dropFrame: dropFrame)
        }
        let safeRate = max(1, nominalRate)
        var wrapped = secondsOfDay.truncatingRemainder(dividingBy: secondsPerDay)
        if wrapped < 0 { wrapped += secondsPerDay }
        let frameIdx = Int((wrapped * Double(safeRate)).rounded())
        return timecode(fromFrameIndex: frameIdx, nominalRate: safeRate, dropFrame: dropFrame)
    }

    /// Signed difference `(observed - expected)` wrapped across midnight into `(-dayFrames/2, +dayFrames/2]`.
    public static func wrappedFrameDifference(
        observed: Double,
        expected: Double,
        framesPerDay: Int
    ) -> Double {
        let day = Double(max(1, framesPerDay))
        var diff = (observed - expected).truncatingRemainder(dividingBy: day)
        if diff > day / 2 { diff -= day }
        if diff <= -day / 2 { diff += day }
        return diff
    }

    private static func parseTwoDigits(_ a: Character, _ b: Character) -> Int? {
        guard let av = a.asciiValue, let bv = b.asciiValue,
              av >= 48, av <= 57, bv >= 48, bv <= 57
        else { return nil }
        return Int(av - 48) * 10 + Int(bv - 48)
    }
}

/// Narrow camera seam for pre-roll native timecode jamming and read-back.
/// Exposes zero recording-stop or disconnect capabilities.
@MainActor
public protocol NativeTimecodeEndpoint: AnyObject {
    var cameraID: UUID { get }
    var nickname: String { get }
    var linkStatus: CameraLinkStatus { get }
    var recordingState: RecordingState { get }
    var isBusy: Bool { get }
    var reportedFrameRate: Double? { get }
    /// `true` ONLY when hardware capability evidence confirms native timecode write support.
    var supportsNativeTimecodeWrite: Bool { get }
    /// `false` when the camera reports that recording timecode is switched off.
    var isRecordingTimecodeEnabled: Bool { get }
    /// Current running timecode read from camera telemetry, if available.
    var currentRunningTimecode: CameraTimecode? { get }

    func writeNativeTimecode(mode: TimecodeJamMode, origin: CameraTimecode) async throws
    func readBackTimecode(expectedOrigin: CameraTimecode) async -> TimecodeJamReadBack
}

@MainActor
public extension NativeTimecodeEndpoint {
    var isRecordingTimecodeEnabled: Bool { true }

    func readBackTimecode(expectedOrigin: CameraTimecode) async -> TimecodeJamReadBack {
        TimecodeJamReadBack(running: currentRunningTimecode, stored: nil)
    }
}

/// Adapts a `DJIStationSession` onto `NativeTimecodeEndpoint`.
///
/// OpenCine DJI at pinned SHA `eb302d290a2f` reads live `timecode_info` HUD telemetry but does not
/// yet expose a hardware-captured DUML timecode-SET command. Unless a verified `timecodeWriter` is
/// supplied AND `camera.support(for: .setTimecode) == .confirmed`, this adapter honestly reports
/// `supportsNativeTimecodeWrite == false` while still supplying live `currentRunningTimecode` for
/// drift measurement.
@MainActor
public final class DJIStationNativeTimecodeEndpoint: NativeTimecodeEndpoint {
    public typealias NativeWriter = @MainActor (DJIStationSession, TimecodeJamMode, CameraTimecode) async throws -> Void
    public typealias NativeReadBack = @MainActor (DJIStationSession, CameraTimecode) async -> TimecodeJamReadBack

    private weak var session: DJIStationSession?
    public let cameraID: UUID
    private let fallbackNickname: String
    private let writer: NativeWriter?
    private let customReadBack: NativeReadBack?
    private let extraBusyCheck: (@MainActor () -> Bool)?

    public init(
        session: DJIStationSession,
        writer: NativeWriter? = nil,
        readBack: NativeReadBack? = nil,
        extraBusyCheck: (@MainActor () -> Bool)? = nil
    ) {
        self.session = session
        self.cameraID = session.cameraID
        self.fallbackNickname = session.camera.nickname
        self.writer = writer
        self.customReadBack = readBack
        self.extraBusyCheck = extraBusyCheck
    }

    public var nickname: String { session?.camera.nickname ?? fallbackNickname }
    public var linkStatus: CameraLinkStatus { session?.linkStatus ?? .disconnected }
    public var recordingState: RecordingState { session?.telemetry.recording ?? .unknown }
    public var isBusy: Bool {
        guard let session else { return false }
        return session.isCommandInFlight
            || session.isTestingCapabilities
            || session.isZoomCommandInFlight
            || session.isInPlaybackMode
            || session.isPlaybackExitUncertain
            || (extraBusyCheck?() == true)
    }
    public var reportedFrameRate: Double? { session?.telemetry.frameRate }
    public var supportsNativeTimecodeWrite: Bool {
        guard let session, writer != nil else { return false }
        return session.camera.support(for: .setTimecode) == .confirmed
    }
    public var currentRunningTimecode: CameraTimecode? {
        TimecodeCodec.parse(session?.timecode)
    }

    public func writeNativeTimecode(mode: TimecodeJamMode, origin: CameraTimecode) async throws {
        guard let session, let writer, session.camera.support(for: .setTimecode) == .confirmed else {
            throw TimecodeJamRefusal("Native timecode set is not hardware-verified on this camera.")
        }
        try await writer(session, mode, origin)
    }

    public func readBackTimecode(expectedOrigin: CameraTimecode) async -> TimecodeJamReadBack {
        guard let session else { return TimecodeJamReadBack() }
        if let customReadBack {
            return await customReadBack(session, expectedOrigin)
        }
        return TimecodeJamReadBack(running: TimecodeCodec.parse(session.timecode), stored: nil)
    }
}

/// Bridges one `NativeTimecodeEndpoint` into `OpenCineMulticam.TimecodeJamTarget`, enforcing
/// strict pre-roll safety gating at BOTH `prepare()` and `write()` (TOCTOU protection):
/// - Recording cameras are blocked (`.recording`)
/// - Unknown recording state is blocked (`.unavailable` — unknown stays unknown, never coerced)
/// - Offline, busy/playback, Rec-TC-off, and unverified-capability cameras are blocked
@MainActor
public final class StageCameraTimecodeJamTarget: TimecodeJamTarget {
    public let slot: Int
    public let endpoint: any NativeTimecodeEndpoint
    private let dateNow: @Sendable () -> Date
    public private(set) var blockedDetail: String?
    public private(set) var lastObservedReadBack: CameraTimecode?
    public private(set) var writtenAtUTC: Date?
    public private(set) var observedAtUTC: Date?

    public init(
        slot: Int,
        endpoint: any NativeTimecodeEndpoint,
        dateNow: @escaping @Sendable () -> Date = Date.init
    ) {
        self.slot = slot
        self.endpoint = endpoint
        self.dateNow = dateNow
    }

    public func evaluateReadiness() -> (readiness: TimecodeJamReadiness, detail: String?) {
        guard endpoint.linkStatus.isConnected else {
            return (.unavailable, "Blocked: camera offline")
        }
        switch endpoint.recordingState {
        case .recording:
            return (.recording, "Blocked: camera is recording")
        case .unknown:
            return (.unavailable, "Blocked: recording state unknown")
        case .stopped:
            break
        }
        if endpoint.isBusy {
            return (.unavailable, "Blocked: camera busy")
        }
        guard endpoint.supportsNativeTimecodeWrite else {
            return (.unavailable, "Blocked: native timecode set not verified")
        }
        guard endpoint.isRecordingTimecodeEnabled else {
            return (.timecodeOff, "Blocked: Rec TC is off")
        }
        return (.ready, nil)
    }

    public func prepare() async -> TimecodeJamCamera {
        let evaluation = evaluateReadiness()
        blockedDetail = evaluation.detail
        return TimecodeJamCamera(
            slot: slot,
            name: endpoint.nickname,
            readiness: evaluation.readiness,
            framesPerSecond: TimecodeCodec.nominalRate(from: endpoint.reportedFrameRate)
        )
    }

    public func write(mode: TimecodeJamMode, origin: CameraTimecode) async throws {
        // TOCTOU double-gate: re-verify pre-roll safety right before transmitting the write.
        let evaluation = evaluateReadiness()
        guard evaluation.readiness == .ready else {
            let reason = evaluation.detail ?? "Blocked: camera is no longer ready for timecode jam"
            blockedDetail = reason
            throw TimecodeJamRefusal(reason)
        }
        try await endpoint.writeNativeTimecode(mode: mode, origin: origin)
        writtenAtUTC = dateNow()
    }

    public func readBack(origin: CameraTimecode) async -> TimecodeJamReadBack {
        let result = await endpoint.readBackTimecode(expectedOrigin: origin)
        lastObservedReadBack = result.running
        if result.running != nil {
            observedAtUTC = dateNow()
        }
        return result
    }
}

/// Per-camera jam outcome tag persisted in `show-take.json`.
public enum CameraTimecodeJamStatus: String, Codable, Equatable, Hashable, Sendable {
    case verified
    case stored
    case written
    case mismatch
    case refused
    case skipped

    public var isJammed: Bool {
        switch self {
        case .verified, .stored, .written: true
        case .mismatch, .refused, .skipped: false
        }
    }
}

/// Verified per-camera timecode jam result persisted inside `ShowTakeSidecar.timecodeJam`.
public struct CameraTimecodeJamRecord: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID { cameraID }
    public var cameraID: UUID
    public var nickname: String
    public var status: CameraTimecodeJamStatus
    public var writtenTimecode: String?
    public var observedTimecode: String?
    public var expectedTimecode: String?
    /// Exact UTC instant when `writtenTimecode` completed writing (before settle wait).
    public var writtenAtUTC: Date?
    /// Exact UTC instant when `observedTimecode` was read back (after settle wait).
    public var observedAtUTC: Date?
    /// Verified read-back offset in frames (`0` means exact frame lock; signed).
    public var offsetFrames: Int?
    /// Verified read-back offset converted to milliseconds using `framesPerSecond`.
    public var offsetMilliseconds: Double?
    public var framesPerSecond: Int?
    public var detail: String

    public init(
        cameraID: UUID,
        nickname: String,
        status: CameraTimecodeJamStatus,
        writtenTimecode: String? = nil,
        observedTimecode: String? = nil,
        expectedTimecode: String? = nil,
        writtenAtUTC: Date? = nil,
        observedAtUTC: Date? = nil,
        offsetFrames: Int? = nil,
        offsetMilliseconds: Double? = nil,
        framesPerSecond: Int? = nil,
        detail: String
    ) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.status = status
        self.writtenTimecode = writtenTimecode
        self.observedTimecode = observedTimecode
        self.expectedTimecode = expectedTimecode
        self.writtenAtUTC = writtenAtUTC
        self.observedAtUTC = observedAtUTC
        self.offsetFrames = offsetFrames
        self.offsetMilliseconds = offsetMilliseconds
        self.framesPerSecond = framesPerSecond
        self.detail = detail
    }
}

/// Pre-roll OpenCine `TimecodeJam` summary persisted in `show-take.json`.
public struct TimecodeJamSidecarRecord: Codable, Equatable, Hashable, Sendable {
    public var jammedAtUTC: Date
    public var mode: String
    public var requestedStart: String
    public var summary: String
    public var spreadFrames: Int?
    public var cameras: [CameraTimecodeJamRecord]

    public init(
        jammedAtUTC: Date,
        mode: String,
        requestedStart: String,
        summary: String,
        spreadFrames: Int? = nil,
        cameras: [CameraTimecodeJamRecord]
    ) {
        self.jammedAtUTC = jammedAtUTC
        self.mode = mode
        self.requestedStart = requestedStart
        self.summary = summary
        self.spreadFrames = spreadFrames
        self.cameras = cameras
    }

    public func record(for cameraID: UUID) -> CameraTimecodeJamRecord? {
        cameras.first(where: { $0.cameraID == cameraID })
    }

    public var verifiedCameraCount: Int {
        cameras.filter { $0.status == .verified }.count
    }

    public var hasJammedCameras: Bool {
        cameras.contains { $0.status.isJammed }
    }
}

/// Severity tier for measured camera timecode clock drift across a take or rehearsal.
public enum TimecodeDriftSeverity: String, Codable, Equatable, Hashable, Comparable, Sendable {
    case nominal
    case warning
    case excessive

    private var rank: Int {
        switch self {
        case .nominal: 0
        case .warning: 1
        case .excessive: 2
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rank < rhs.rank
    }

    public static func classify(absoluteDriftFrames: Double) -> Self {
        let mag = abs(absoluteDriftFrames)
        if mag <= 1.0 + 1e-6 { return .nominal }
        if mag <= 2.0 + 1e-6 { return .warning }
        return .excessive
    }
}

/// Measured timecode drift for one camera between a known baseline and a later reading.
public struct CameraTimecodeDriftRecord: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID { cameraID }
    public var cameraID: UUID
    public var nickname: String
    public var initialTimecode: String
    public var finalTimecode: String
    public var expectedFinalTimecode: String
    public var elapsedSeconds: Double
    public var framesPerSecond: Double
    /// Signed drift in frames (`positive` = camera clock ran ahead of expected timecode).
    public var driftFrames: Double
    /// Signed drift in milliseconds.
    public var driftMilliseconds: Double
    /// Clock drift rate in parts-per-million (`nil` when `elapsedSeconds <= 0` or non-finite).
    public var driftPPM: Double?
    public var severity: TimecodeDriftSeverity

    public init(
        cameraID: UUID,
        nickname: String,
        initialTimecode: String,
        finalTimecode: String,
        expectedFinalTimecode: String,
        elapsedSeconds: Double,
        framesPerSecond: Double,
        driftFrames: Double,
        driftMilliseconds: Double,
        driftPPM: Double?,
        severity: TimecodeDriftSeverity
    ) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.initialTimecode = initialTimecode
        self.finalTimecode = finalTimecode
        self.expectedFinalTimecode = expectedFinalTimecode
        self.elapsedSeconds = elapsedSeconds
        self.framesPerSecond = framesPerSecond
        self.driftFrames = driftFrames
        self.driftMilliseconds = driftMilliseconds
        self.driftPPM = driftPPM.flatMap { $0.isFinite ? $0 : nil }
        self.severity = severity
    }
}

/// Aggregate drift report across all measured cameras, persisted in `show-take.json`.
public struct TimecodeDriftSummary: Codable, Equatable, Hashable, Sendable {
    public var measuredAtUTC: Date
    public var cameras: [CameraTimecodeDriftRecord]
    public var maxAbsoluteDriftFrames: Double?
    public var maxAbsoluteDriftMilliseconds: Double?
    public var interCameraSpreadFrames: Double?
    public var interCameraSpreadMilliseconds: Double?
    public var worstSeverity: TimecodeDriftSeverity
    public var summaryLine: String

    public init(
        measuredAtUTC: Date,
        cameras: [CameraTimecodeDriftRecord],
        maxAbsoluteDriftFrames: Double?,
        maxAbsoluteDriftMilliseconds: Double?,
        interCameraSpreadFrames: Double?,
        interCameraSpreadMilliseconds: Double?,
        worstSeverity: TimecodeDriftSeverity,
        summaryLine: String
    ) {
        self.measuredAtUTC = measuredAtUTC
        self.cameras = cameras
        self.maxAbsoluteDriftFrames = maxAbsoluteDriftFrames
        self.maxAbsoluteDriftMilliseconds = maxAbsoluteDriftMilliseconds
        self.interCameraSpreadFrames = interCameraSpreadFrames
        self.interCameraSpreadMilliseconds = interCameraSpreadMilliseconds
        self.worstSeverity = worstSeverity
        self.summaryLine = summaryLine
    }

    public func record(for cameraID: UUID) -> CameraTimecodeDriftRecord? {
        cameras.first(where: { $0.cameraID == cameraID })
    }
}

/// Pure, deterministic timecode drift calculator supporting integer rates, fractional NDF/DF rates
/// (via exact SMPTE 12M drop-frame indexing), midnight rollover, and inter-camera spread.
public enum TimecodeDriftEvaluator {
    public static func measureCamera(
        cameraID: UUID,
        nickname: String,
        initialTimecode: CameraTimecode,
        finalTimecode: CameraTimecode,
        elapsedSeconds: Double,
        framesPerSecond: Double
    ) -> CameraTimecodeDriftRecord? {
        guard elapsedSeconds.isFinite, elapsedSeconds >= 0,
              framesPerSecond.isFinite, framesPerSecond >= 1
        else {
            return nil
        }

        // Refuse mixing explicit drop-frame and non-drop-frame timecodes on the same measurement.
        if let initDF = initialTimecode.dropFrame,
           let finalDF = finalTimecode.dropFrame,
           initDF != finalDF
        {
            return nil
        }

        let nominalRate = max(1, Int(framesPerSecond.rounded()))
        let useDropFrame = (initialTimecode.dropFrame == true || finalTimecode.dropFrame == true)
            && TimecodeCodec.dropCountPerMinute(nominalRate: nominalRate) > 0
        let dayFrames = TimecodeCodec.framesPerDay(nominalRate: nominalRate, dropFrame: useDropFrame)

        let normalizedInitial = CameraTimecode(
            hours: initialTimecode.hours,
            minutes: initialTimecode.minutes,
            seconds: initialTimecode.seconds,
            frames: initialTimecode.frames,
            dropFrame: useDropFrame ? true : initialTimecode.dropFrame
        )
        let normalizedFinal = CameraTimecode(
            hours: finalTimecode.hours,
            minutes: finalTimecode.minutes,
            seconds: finalTimecode.seconds,
            frames: finalTimecode.frames,
            dropFrame: useDropFrame ? true : finalTimecode.dropFrame
        )

        let initialIndex = Double(TimecodeCodec.frameIndex(normalizedInitial, nominalRate: nominalRate))
        let finalIndex = Double(TimecodeCodec.frameIndex(normalizedFinal, nominalRate: nominalRate))
        let expectedDeltaFrames = elapsedSeconds * framesPerSecond
        guard expectedDeltaFrames.isFinite else { return nil }

        let dayDouble = Double(dayFrames)
        var expectedIndex = (initialIndex + expectedDeltaFrames).truncatingRemainder(dividingBy: dayDouble)
        if expectedIndex < 0 { expectedIndex += dayDouble }

        let expectedTC = TimecodeCodec.timecode(
            fromFrameIndex: Int(expectedIndex.rounded()),
            nominalRate: nominalRate,
            dropFrame: useDropFrame ? true : initialTimecode.dropFrame
        )

        let driftFrames = TimecodeCodec.wrappedFrameDifference(
            observed: finalIndex,
            expected: expectedIndex,
            framesPerDay: dayFrames
        )
        let driftRealSeconds = driftFrames / framesPerSecond
        let driftMilliseconds = driftRealSeconds * 1000.0
        guard driftFrames.isFinite, driftMilliseconds.isFinite else { return nil }

        let rawPPM: Double? = elapsedSeconds > 0
            ? (driftRealSeconds / elapsedSeconds) * 1_000_000.0
            : nil
        let driftPPM = rawPPM.flatMap { $0.isFinite ? $0 : nil }
        let severity = TimecodeDriftSeverity.classify(absoluteDriftFrames: driftFrames)

        return CameraTimecodeDriftRecord(
            cameraID: cameraID,
            nickname: nickname,
            initialTimecode: TimecodeCodec.format(initialTimecode),
            finalTimecode: TimecodeCodec.format(finalTimecode),
            expectedFinalTimecode: TimecodeCodec.format(expectedTC),
            elapsedSeconds: elapsedSeconds,
            framesPerSecond: framesPerSecond,
            driftFrames: driftFrames,
            driftMilliseconds: driftMilliseconds,
            driftPPM: driftPPM,
            severity: severity
        )
    }

    public static func summarize(
        _ records: [CameraTimecodeDriftRecord],
        measuredAtUTC: Date
    ) -> TimecodeDriftSummary {
        guard !records.isEmpty else {
            return TimecodeDriftSummary(
                measuredAtUTC: measuredAtUTC,
                cameras: [],
                maxAbsoluteDriftFrames: nil,
                maxAbsoluteDriftMilliseconds: nil,
                interCameraSpreadFrames: nil,
                interCameraSpreadMilliseconds: nil,
                worstSeverity: .nominal,
                summaryLine: "No timecode drift samples available."
            )
        }

        let maxDriftFrames = records.map { abs($0.driftFrames) }.max() ?? 0
        let maxDriftMs = records.map { abs($0.driftMilliseconds) }.max() ?? 0
        let worst = records.map(\.severity).max() ?? .nominal

        let spreadFrames: Double?
        let spreadMs: Double?
        if records.count >= 2,
           let minF = records.map(\.driftFrames).min(),
           let maxF = records.map(\.driftFrames).max(),
           let minMs = records.map(\.driftMilliseconds).min(),
           let maxMs = records.map(\.driftMilliseconds).max()
        {
            spreadFrames = maxF - minF
            spreadMs = maxMs - minMs
        } else {
            spreadFrames = nil
            spreadMs = nil
        }

        let driftText = String(format: "%.2f f (%.1f ms)", locale: Locale(identifier: "en_US_POSIX"), maxDriftFrames, maxDriftMs)
        var summary = "Max drift \(driftText) across \(records.count) camera\(records.count == 1 ? "" : "s")"
        if let spreadFrames {
            summary += String(format: " · spread %.2f f", locale: Locale(identifier: "en_US_POSIX"), spreadFrames)
        }

        return TimecodeDriftSummary(
            measuredAtUTC: measuredAtUTC,
            cameras: records,
            maxAbsoluteDriftFrames: maxDriftFrames,
            maxAbsoluteDriftMilliseconds: maxDriftMs,
            interCameraSpreadFrames: spreadFrames,
            interCameraSpreadMilliseconds: spreadMs,
            worstSeverity: worst,
            summaryLine: summary
        )
    }
}

/// Snapshot of a single camera's pre-roll timecode jam readiness.
public struct CameraTimecodeReadinessSnapshot: Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID { cameraID }
    public var cameraID: UUID
    public var camera: TimecodeJamCamera
    public var detail: String?

    public init(cameraID: UUID, camera: TimecodeJamCamera, detail: String? = nil) {
        self.cameraID = cameraID
        self.camera = camera
        self.detail = detail
    }
}

/// One live timecode reading supplied to drift evaluation.
public struct CameraTimecodeSample: Equatable, Hashable, Sendable {
    public var cameraID: UUID
    public var nickname: String
    public var timecode: CameraTimecode
    public var framesPerSecond: Double

    public init(
        cameraID: UUID,
        nickname: String,
        timecode: CameraTimecode,
        framesPerSecond: Double
    ) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.timecode = timecode
        self.framesPerSecond = framesPerSecond
    }
}

/// Pre-roll hardware timecode jam and drift-measurement coordinator built directly on
/// `OpenCineMulticam.TimecodeJam`.
@MainActor
@Observable
public final class TimecodeJamService {
    public var mode: TimecodeJamMode = .freeRun
    public var start: TimecodeJamStart = .currentTime
    public private(set) var isJamming: Bool = false
    public private(set) var lastReadiness: [CameraTimecodeReadinessSnapshot] = []
    public private(set) var lastReport: TimecodeJamReport?
    /// Latest jam attempt record (including runs where cameras were skipped or refused).
    public private(set) var lastSidecarRecord: TimecodeJamSidecarRecord?
    /// Fresh pre-roll jam baseline eligible to be attached to the next new take; cleared on
    /// take finalization or camera link lifecycle changes so stale jams never leak across takes.
    public private(set) var activePreRollJamRecord: TimecodeJamSidecarRecord?
    public private(set) var lastDriftSummary: TimecodeDriftSummary?
    public private(set) var lastError: String?

    @ObservationIgnored private let endpointsProvider: @MainActor () -> [any NativeTimecodeEndpoint]
    @ObservationIgnored private let clock: HostClock
    @ObservationIgnored private let settle: Duration
    @ObservationIgnored private let phoneSecondsOfDay: @MainActor @Sendable () -> Double

    public init(
        endpointsProvider: @escaping @MainActor () -> [any NativeTimecodeEndpoint],
        clock: HostClock = .live,
        settle: Duration = TimecodeJam.settle,
        phoneSecondsOfDay: @escaping @MainActor @Sendable () -> Double = TimecodeJamService.currentLocalSecondsOfDay
    ) {
        self.endpointsProvider = endpointsProvider
        self.clock = clock
        self.settle = settle
        self.phoneSecondsOfDay = phoneSecondsOfDay
    }

    /// Named `@Sendable` helper returning seconds since local midnight (avoids Swift 6.2 closure-literal defaults).
    public static func currentLocalSecondsOfDay() -> Double {
        let now = Date()
        let parts = Calendar.current.dateComponents([.hour, .minute, .second, .nanosecond], from: now)
        let whole = (parts.hour ?? 0) * 3600 + (parts.minute ?? 0) * 60 + (parts.second ?? 0)
        return Double(whole) + Double(parts.nanosecond ?? 0) / 1e9
    }

    /// Clears the pending pre-roll jam baseline (called on take finalization or link changes so
    /// stale jam snapshots are never attached to unrelated later takes).
    public func invalidatePreRollJam() {
        activePreRollJamRecord = nil
    }

    /// Evaluates every configured camera's pre-roll readiness without transmitting any write command.
    @discardableResult
    public func refreshReadiness() async -> [CameraTimecodeReadinessSnapshot] {
        let targets = makeTargets()
        var snapshots: [CameraTimecodeReadinessSnapshot] = []
        for target in targets {
            let camera = await target.prepare()
            snapshots.append(
                CameraTimecodeReadinessSnapshot(
                    cameraID: target.endpoint.cameraID,
                    camera: camera,
                    detail: target.blockedDetail
                )
            )
        }
        lastReadiness = snapshots
        return snapshots
    }

    /// Runs one pre-roll timecode jam via `OpenCineMulticam.TimecodeJam.run(...)` across all ready
    /// cameras, skipping recording, unknown-state, offline, busy, and unverified cameras.
    @discardableResult
    public func jamAllReady(
        mode overrideMode: TimecodeJamMode? = nil,
        start overrideStart: TimecodeJamStart? = nil
    ) async -> TimecodeJamSidecarRecord? {
        guard !isJamming else { return nil }
        isJamming = true
        lastError = nil
        defer { isJamming = false }

        let activeMode = overrideMode ?? mode
        let activeStart = overrideStart ?? start
        let request = TimecodeJamRequest(mode: activeMode, start: activeStart)
        let targets = makeTargets()

        let report = await TimecodeJam.run(
            request,
            targets: targets,
            clock: clock,
            settle: settle,
            phoneSecondsOfDay: phoneSecondsOfDay
        )

        let jammedAt = clock.date()
        let cameraRecords: [CameraTimecodeJamRecord] = zip(targets, report.cameras).map { target, camera in
            let outcome = report.outcomes[camera.slot] ?? .skipped(camera.readiness)
            return Self.makeCameraRecord(
                target: target,
                camera: camera,
                outcome: outcome
            )
        }

        let sidecar = TimecodeJamSidecarRecord(
            jammedAtUTC: jammedAt,
            mode: activeMode.rawValue,
            requestedStart: activeStart.label,
            summary: report.summary,
            spreadFrames: TimecodeJam.spreadFrames(report.ordered),
            cameras: cameraRecords
        )

        lastReadiness = zip(targets, report.cameras).map { target, camera in
            CameraTimecodeReadinessSnapshot(
                cameraID: target.endpoint.cameraID,
                camera: camera,
                detail: target.blockedDetail
            )
        }
        lastReport = report
        lastSidecarRecord = sidecar
        if sidecar.hasJammedCameras {
            activePreRollJamRecord = sidecar
            lastDriftSummary = nil
        } else {
            lastError = report.summary
        }
        SessionLogStore.shared.append("timecode", "jam mode=\(activeMode.rawValue) start=\(activeStart.label) summary=\(report.summary)")
        return sidecar
    }

    /// Measures Free-Run clock drift from a baseline `TimecodeJamSidecarRecord` to live endpoint
    /// readings (or explicit `samples`). Returns `nil` for Rec Run baselines (where timecode holds
    /// while stopped) and skips cameras that were not cleanly jammed (`.skipped`, `.refused`, `.mismatch`).
    @discardableResult
    public func evaluateDrift(
        against baseline: TimecodeJamSidecarRecord? = nil,
        samples: [CameraTimecodeSample]? = nil,
        measuredAtUTC: Date? = nil
    ) -> TimecodeDriftSummary? {
        guard let baseline = baseline ?? activePreRollJamRecord ?? lastSidecarRecord else { return nil }
        // In Rec Run, camera timecode does not advance while stopped between jam and later check.
        guard baseline.mode != TimecodeJamMode.recRun.rawValue else { return nil }
        let now = measuredAtUTC ?? clock.date()

        let liveSamples: [CameraTimecodeSample] = if let samples {
            samples
        } else {
            endpointsProvider().compactMap { endpoint in
                guard let running = endpoint.currentRunningTimecode else { return nil }
                let fps = endpoint.reportedFrameRate
                    ?? baseline.record(for: endpoint.cameraID)?.framesPerSecond.map(Double.init)
                    ?? 24.0
                return CameraTimecodeSample(
                    cameraID: endpoint.cameraID,
                    nickname: endpoint.nickname,
                    timecode: running,
                    framesPerSecond: fps
                )
            }
        }

        var driftRecords: [CameraTimecodeDriftRecord] = []
        for sample in liveSamples {
            guard let baseCam = baseline.record(for: sample.cameraID),
                  baseCam.status.isJammed
            else {
                continue
            }

            let initialTC: CameraTimecode?
            let anchorDate: Date
            if let obs = TimecodeCodec.parse(baseCam.observedTimecode) {
                initialTC = obs
                anchorDate = baseCam.observedAtUTC ?? baseline.jammedAtUTC
            } else if let written = TimecodeCodec.parse(baseCam.writtenTimecode),
                      let writtenAt = baseCam.writtenAtUTC
            {
                initialTC = written
                anchorDate = writtenAt
            } else {
                continue
            }

            guard let initialTC else { continue }
            let elapsed = now.timeIntervalSince(anchorDate)
            guard elapsed >= 0 else { continue }
            if let measured = TimecodeDriftEvaluator.measureCamera(
                cameraID: sample.cameraID,
                nickname: sample.nickname,
                initialTimecode: initialTC,
                finalTimecode: sample.timecode,
                elapsedSeconds: elapsed,
                framesPerSecond: sample.framesPerSecond
            ) {
                driftRecords.append(measured)
            }
        }

        guard !driftRecords.isEmpty else { return nil }
        let summary = TimecodeDriftEvaluator.summarize(driftRecords, measuredAtUTC: now)
        lastDriftSummary = summary
        SessionLogStore.shared.append("timecode", "drift \(summary.summaryLine)")
        return summary
    }

    /// Evaluates end-of-take drift from a finalized `ShowTakeSidecar`'s start/stop timecodes
    /// (anchored to their exact capture timestamps when present, or falling back to a verified
    /// Free Run `timecodeJam` baseline when `timecodeAtStart` is absent).
    @discardableResult
    public func evaluateTakeDrift(
        for take: ShowTakeSidecar,
        measuredAtUTC: Date? = nil
    ) -> TimecodeDriftSummary? {
        let stopReference = measuredAtUTC ?? take.stoppedAtUTC ?? clock.date()
        var records: [CameraTimecodeDriftRecord] = []

        for cam in take.cameras {
            guard let finalTC = TimecodeCodec.parse(cam.timecodeAtStop) else { continue }
            let endDate = cam.timecodeAtStopCapturedAtUTC ?? cam.stoppedAtUTC ?? stopReference
            let fps = cam.frameRate
                ?? take.timecodeJam?.record(for: cam.cameraID)?.framesPerSecond.map(Double.init)
                ?? 30.0

            let initialTC: CameraTimecode?
            let startDate: Date
            if let startTC = TimecodeCodec.parse(cam.timecodeAtStart) {
                initialTC = startTC
                startDate = cam.timecodeAtStartCapturedAtUTC ?? cam.startedAtUTC ?? take.startedAtUTC
            } else if let jamBaseline = take.timecodeJam,
                      jamBaseline.mode != TimecodeJamMode.recRun.rawValue,
                      let jamCam = jamBaseline.record(for: cam.cameraID),
                      jamCam.status.isJammed
            {
                if let obs = TimecodeCodec.parse(jamCam.observedTimecode) {
                    initialTC = obs
                    startDate = jamCam.observedAtUTC ?? jamBaseline.jammedAtUTC
                } else if let written = TimecodeCodec.parse(jamCam.writtenTimecode),
                          let writtenAt = jamCam.writtenAtUTC
                {
                    initialTC = written
                    startDate = writtenAt
                } else {
                    initialTC = nil
                    startDate = take.startedAtUTC
                }
            } else {
                initialTC = nil
                startDate = take.startedAtUTC
            }

            guard let initialTC else { continue }
            let elapsed = endDate.timeIntervalSince(startDate)
            guard elapsed >= 0 else { continue }
            if let measured = TimecodeDriftEvaluator.measureCamera(
                cameraID: cam.cameraID,
                nickname: cam.nickname,
                initialTimecode: initialTC,
                finalTimecode: finalTC,
                elapsedSeconds: elapsed,
                framesPerSecond: fps
            ) {
                records.append(measured)
            }
        }

        guard !records.isEmpty else { return nil }
        let summary = TimecodeDriftEvaluator.summarize(records, measuredAtUTC: stopReference)
        lastDriftSummary = summary
        return summary
    }

    // MARK: - Private helpers

    private func makeTargets() -> [StageCameraTimecodeJamTarget] {
        let clockDate = clock.date
        return endpointsProvider().enumerated().map { slot, endpoint in
            StageCameraTimecodeJamTarget(slot: slot, endpoint: endpoint, dateNow: clockDate)
        }
    }

    private static func makeCameraRecord(
        target: StageCameraTimecodeJamTarget,
        camera: TimecodeJamCamera,
        outcome: TimecodeJamOutcome
    ) -> CameraTimecodeJamRecord {
        let fps = camera.framesPerSecond
        switch outcome {
        case .verified(let written, let offsetFrames):
            let offsetMs: Double? = fps.map { rate in
                (Double(offsetFrames) / Double(max(1, rate))) * 1000.0
            }
            return CameraTimecodeJamRecord(
                cameraID: target.endpoint.cameraID,
                nickname: camera.name,
                status: .verified,
                writtenTimecode: TimecodeCodec.format(written),
                observedTimecode: target.lastObservedReadBack.map(TimecodeCodec.format),
                expectedTimecode: nil,
                writtenAtUTC: target.writtenAtUTC,
                observedAtUTC: target.observedAtUTC,
                offsetFrames: offsetFrames,
                offsetMilliseconds: offsetMs,
                framesPerSecond: fps,
                detail: outcome.label
            )
        case .stored(let written):
            return CameraTimecodeJamRecord(
                cameraID: target.endpoint.cameraID,
                nickname: camera.name,
                status: .stored,
                writtenTimecode: TimecodeCodec.format(written),
                observedTimecode: target.lastObservedReadBack.map(TimecodeCodec.format),
                writtenAtUTC: target.writtenAtUTC,
                observedAtUTC: target.observedAtUTC,
                framesPerSecond: fps,
                detail: outcome.label
            )
        case .written(let written):
            return CameraTimecodeJamRecord(
                cameraID: target.endpoint.cameraID,
                nickname: camera.name,
                status: .written,
                writtenTimecode: TimecodeCodec.format(written),
                observedTimecode: target.lastObservedReadBack.map(TimecodeCodec.format),
                writtenAtUTC: target.writtenAtUTC,
                observedAtUTC: target.observedAtUTC,
                framesPerSecond: fps,
                detail: outcome.label
            )
        case .mismatch(let expected, let observed):
            return CameraTimecodeJamRecord(
                cameraID: target.endpoint.cameraID,
                nickname: camera.name,
                status: .mismatch,
                writtenTimecode: nil,
                observedTimecode: TimecodeCodec.format(observed),
                expectedTimecode: TimecodeCodec.format(expected),
                writtenAtUTC: target.writtenAtUTC,
                observedAtUTC: target.observedAtUTC,
                framesPerSecond: fps,
                detail: outcome.label
            )
        case .refused(let message):
            return CameraTimecodeJamRecord(
                cameraID: target.endpoint.cameraID,
                nickname: camera.name,
                status: .refused,
                framesPerSecond: fps,
                detail: message
            )
        case .skipped:
            return CameraTimecodeJamRecord(
                cameraID: target.endpoint.cameraID,
                nickname: camera.name,
                status: .skipped,
                framesPerSecond: fps,
                detail: target.blockedDetail ?? outcome.label
            )
        }
    }
}
