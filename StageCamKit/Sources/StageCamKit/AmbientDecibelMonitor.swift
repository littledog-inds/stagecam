import Foundation
import Observation
#if canImport(AVFAudio)
import AVFAudio
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Room / venue ambient loudness classification derived from estimated relative dB SPL
/// (or inferred from camera PPM meters when the iPad microphone is unavailable).
public enum AmbientLoudnessClass: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case quiet
    case moderate
    case loud
    case veryLoud

    /// Short broadcast pill label.
    public var label: String {
        switch self {
        case .quiet: "Quiet"
        case .moderate: "Moderate"
        case .loud: "Loud"
        case .veryLoud: "Very Loud"
        }
    }

    /// Expanded description including saturation warning for `.veryLoud`.
    public var detailLabel: String {
        switch self {
        case .quiet: "Quiet (< 60 dB est.)"
        case .moderate: "Moderate (60–79 dB est.)"
        case .loud: "Loud (80–95 dB est.)"
        case .veryLoud: "Very Loud / Clipping Risk (96+ dB est.)"
        }
    }
}

/// Pure, deterministic classifier converting estimated relative dB SPL into `AmbientLoudnessClass`
/// with asymmetric hysteresis so UI pills never flicker around threshold boundaries.
public enum AmbientLoudnessClassifier {
    /// Upward transition thresholds in estimated relative dB SPL.
    public static let moderateUpThresholdDB: Double = 60.0
    public static let loudUpThresholdDB: Double = 80.0
    public static let veryLoudUpThresholdDB: Double = 96.0

    /// Downward hysteresis margin (dB below each upward threshold required to step down).
    public static let hysteresisMarginDB: Double = 3.0

    public static var moderateDownThresholdDB: Double { moderateUpThresholdDB - hysteresisMarginDB }
    public static var loudDownThresholdDB: Double { loudUpThresholdDB - hysteresisMarginDB }
    public static var veryLoudDownThresholdDB: Double { veryLoudUpThresholdDB - hysteresisMarginDB }

    /// Classifies `estimatedSPLdB` with optional prior state for hysteresis.
    /// When `isClipping` is `true`, always classifies as `.veryLoud` so hardware saturation
    /// is never masked by calibration offsets.
    public static func classify(
        estimatedSPLdB: Double,
        previous: AmbientLoudnessClass? = nil,
        isClipping: Bool = false
    ) -> AmbientLoudnessClass {
        if isClipping {
            return .veryLoud
        }
        guard estimatedSPLdB.isFinite else {
            return previous ?? .quiet
        }
        guard let previous else {
            if estimatedSPLdB >= veryLoudUpThresholdDB { return .veryLoud }
            if estimatedSPLdB >= loudUpThresholdDB { return .loud }
            if estimatedSPLdB >= moderateUpThresholdDB { return .moderate }
            return .quiet
        }

        switch previous {
        case .quiet:
            if estimatedSPLdB >= veryLoudUpThresholdDB { return .veryLoud }
            if estimatedSPLdB >= loudUpThresholdDB { return .loud }
            if estimatedSPLdB >= moderateUpThresholdDB { return .moderate }
            return .quiet

        case .moderate:
            if estimatedSPLdB >= veryLoudUpThresholdDB { return .veryLoud }
            if estimatedSPLdB >= loudUpThresholdDB { return .loud }
            if estimatedSPLdB < moderateDownThresholdDB { return .quiet }
            return .moderate

        case .loud:
            if estimatedSPLdB >= veryLoudUpThresholdDB { return .veryLoud }
            if estimatedSPLdB < moderateDownThresholdDB { return .quiet }
            if estimatedSPLdB < loudDownThresholdDB { return .moderate }
            return .loud

        case .veryLoud:
            if estimatedSPLdB < moderateDownThresholdDB { return .quiet }
            if estimatedSPLdB < loudDownThresholdDB { return .moderate }
            if estimatedSPLdB < veryLoudDownThresholdDB { return .loud }
            return .veryLoud
        }
    }
}

/// Instantaneous in-memory metrics extracted from one PCM audio buffer.
/// Zero audio samples are ever retained, written to disk, or transmitted.
public struct AmbientAudioFrameMetrics: Equatable, Sendable {
    public let rmsDBFS: Double
    public let peakDBFS: Double
    /// Fraction of AC signal energy below ~120 Hz (`0.0...1.0`), used to detect wind / HVAC rumble.
    public let lowBandEnergyRatio: Double
    public let isClipping: Bool
    public let timestamp: Date

    public init(
        rmsDBFS: Double,
        peakDBFS: Double,
        lowBandEnergyRatio: Double,
        isClipping: Bool = false,
        timestamp: Date = Date()
    ) {
        self.rmsDBFS = rmsDBFS
        self.peakDBFS = peakDBFS
        self.lowBandEnergyRatio = min(max(lowBandEnergyRatio, 0.0), 1.0)
        self.isClipping = isClipping
        self.timestamp = timestamp
    }
}

/// Pure-Swift, zero-persistence in-memory PCM analyzer computing RMS dBFS, peak dBFS, clipping,
/// and low-frequency (<120 Hz) wind/rumble energy ratio.
public enum AmbientAudioAnalyzer {
    public static let floorDBFS: Double = -80.0
    public static let windCutoffHz: Double = 120.0
    public static let clippingSampleThreshold: Double = 0.98

    /// Analyzes a Float32 PCM array strictly in memory.
    public static func analyze(
        samples: [Float],
        sampleRate: Double,
        timestamp: Date = Date()
    ) -> AmbientAudioFrameMetrics {
        samples.withUnsafeBufferPointer { buffer in
            analyze(samples: buffer, sampleRate: sampleRate, timestamp: timestamp)
        }
    }

    /// Analyzes a raw Float32 PCM buffer strictly in memory (zero heap allocations).
    public static func analyze(
        samples: UnsafeBufferPointer<Float>,
        sampleRate: Double,
        timestamp: Date = Date()
    ) -> AmbientAudioFrameMetrics {
        guard !samples.isEmpty, sampleRate.isFinite, sampleRate > 0 else {
            return AmbientAudioFrameMetrics(
                rmsDBFS: floorDBFS,
                peakDBFS: floorDBFS,
                lowBandEnergyRatio: 0.0,
                isClipping: false,
                timestamp: timestamp
            )
        }

        // Pass 1: compute mean to strip any MEMS DC offset so DC never masquerades as low-band wind.
        var sum: Double = 0
        var validCount = 0
        for sample in samples {
            let v = Double(sample)
            guard v.isFinite else { continue }
            sum += v
            validCount += 1
        }
        guard validCount > 0 else {
            return AmbientAudioFrameMetrics(
                rmsDBFS: floorDBFS,
                peakDBFS: floorDBFS,
                lowBandEnergyRatio: 0.0,
                isClipping: false,
                timestamp: timestamp
            )
        }
        let mean = sum / Double(validCount)

        // Pass 2: compute AC RMS, raw peak, and 1st-order 120 Hz low-pass energy ratio.
        let dt = 1.0 / sampleRate
        let rc = 1.0 / (2.0 * Double.pi * windCutoffHz)
        let alpha = dt / (rc + dt)

        var totalEnergy: Double = 0
        var lowEnergy: Double = 0
        var peak: Double = 0
        var lowPassState: Double = 0
        var isFirst = true

        for sample in samples {
            let raw = Double(sample)
            guard raw.isFinite else { continue }
            let absRaw = abs(raw)
            if absRaw > peak { peak = absRaw }

            let ac = raw - mean
            totalEnergy += ac * ac
            if isFirst {
                lowPassState = ac
                isFirst = false
            } else {
                lowPassState += alpha * (ac - lowPassState)
            }
            lowEnergy += lowPassState * lowPassState
        }

        let rms = sqrt(totalEnergy / Double(validCount))
        let rmsDBFS = rms > 1e-4 ? min(max(20.0 * log10(rms), floorDBFS), 0.0) : floorDBFS
        let peakDBFS = peak > 1e-4 ? min(max(20.0 * log10(peak), floorDBFS), 0.0) : floorDBFS
        let lowRatio = totalEnergy > 1e-10 ? min(max(lowEnergy / totalEnergy, 0.0), 1.0) : 0.0
        let clipping = peak >= clippingSampleThreshold || rmsDBFS >= -1.0

        return AmbientAudioFrameMetrics(
            rmsDBFS: rmsDBFS,
            peakDBFS: peakDBFS,
            lowBandEnergyRatio: lowRatio,
            isClipping: clipping,
            timestamp: timestamp
        )
    }
}

/// Snapshot published by `AmbientDecibelMonitor` representing the current room level.
public struct AmbientDecibelReading: Equatable, Sendable {
    public let rmsDBFS: Double
    public let estimatedSPLdB: Double
    public let peakHoldSPLdB: Double
    public let loudnessClass: AmbientLoudnessClass
    public let windRumbleDetected: Bool
    public let calibrationOffsetDB: Double
    public let isClipping: Bool

    public init(
        rmsDBFS: Double,
        estimatedSPLdB: Double,
        peakHoldSPLdB: Double,
        loudnessClass: AmbientLoudnessClass,
        windRumbleDetected: Bool,
        calibrationOffsetDB: Double,
        isClipping: Bool = false
    ) {
        self.rmsDBFS = rmsDBFS
        self.estimatedSPLdB = estimatedSPLdB
        self.peakHoldSPLdB = peakHoldSPLdB
        self.loudnessClass = loudnessClass
        self.windRumbleDetected = windRumbleDetected
        self.calibrationOffsetDB = calibrationOffsetDB
        self.isClipping = isClipping
    }
}

/// Operational state of `AmbientDecibelMonitor`.
public enum AmbientDecibelMonitorState: Equatable, Sendable {
    case idle
    case starting
    case listening
    case pausedForLTC
    case permissionDenied
    case unavailable(String)

    public var isListening: Bool { self == .listening }
}

/// Lightweight `@MainActor` coordinator ensuring the iPad Ambient Decibel Reader and
/// `LTCAudioPlayer` never fight over `AVAudioSession`. SMPTE LTC sync chirps always take priority.
@MainActor
public final class StageCamAudioSessionCoordinator {
    public static let shared = StageCamAudioSessionCoordinator()

    private var activeLTCOwners: Set<UUID> = []
    private var ltcBeganObservers: [UUID: @MainActor () -> Void] = [:]
    private var ltcEndedObservers: [UUID: @MainActor () -> Void] = [:]

    public init() {}

    public var isLTCPlaybackActive: Bool {
        !activeLTCOwners.isEmpty
    }

    /// Registers callbacks invoked whenever LTC playback begins or finishes.
    /// Returns a token that must be passed to `unregisterObserver(_:)`.
    @discardableResult
    public func registerObserver(
        onLTCBegan: @escaping @MainActor () -> Void,
        onLTCEnded: @escaping @MainActor () -> Void
    ) -> UUID {
        let id = UUID()
        ltcBeganObservers[id] = onLTCBegan
        ltcEndedObservers[id] = onLTCEnded
        return id
    }

    public func unregisterObserver(_ id: UUID) {
        ltcBeganObservers.removeValue(forKey: id)
        ltcEndedObservers.removeValue(forKey: id)
    }

    /// Marks an LTC playback session as active and synchronously notifies ambient listeners
    /// so they release `.record` / `.measurement` before `AVAudioPlayer` configures `.playback`.
    public func beginLTCPlayback(ownerID: UUID) {
        let wasActive = !activeLTCOwners.isEmpty
        activeLTCOwners.insert(ownerID)
        if !wasActive {
            for observer in ltcBeganObservers.values {
                observer()
            }
        }
    }

    /// Marks an LTC playback session as ended; notifies listeners once no LTC playback remains.
    public func endLTCPlayback(ownerID: UUID) {
        guard activeLTCOwners.remove(ownerID) != nil else { return }
        if activeLTCOwners.isEmpty {
            for observer in ltcEndedObservers.values {
                observer()
            }
        }
    }
}

/// Hardware/test seam for streaming in-memory ambient microphone frame metrics.
@MainActor
public protocol AmbientDecibelEngine: AnyObject {
    func requestPermission() async -> Bool
    func start(onMetrics: @escaping @MainActor (AmbientAudioFrameMetrics) -> Void) throws
    func stop()
}

/// Deterministic fake engine for unit tests across macOS and iPad Simulator.
@MainActor
public final class FakeAmbientDecibelEngine: AmbientDecibelEngine {
    public var permissionGranted: Bool
    public var startError: (any Error)?
    public private(set) var requestPermissionCount: Int = 0
    public private(set) var startCount: Int = 0
    public private(set) var stopCount: Int = 0
    public private(set) var isRunning: Bool = false

    private var onMetrics: (@MainActor (AmbientAudioFrameMetrics) -> Void)?

    public init(permissionGranted: Bool = true, startError: (any Error)? = nil) {
        self.permissionGranted = permissionGranted
        self.startError = startError
    }

    public func requestPermission() async -> Bool {
        requestPermissionCount += 1
        return permissionGranted
    }

    public func start(onMetrics: @escaping @MainActor (AmbientAudioFrameMetrics) -> Void) throws {
        if let startError {
            throw startError
        }
        startCount += 1
        isRunning = true
        self.onMetrics = onMetrics
    }

    public func stop() {
        guard isRunning || onMetrics != nil else { return }
        stopCount += 1
        isRunning = false
        onMetrics = nil
    }

    /// Delivers a synthetic frame metric snapshot directly into the active monitor.
    public func emit(_ metrics: AmbientAudioFrameMetrics) {
        guard isRunning else { return }
        onMetrics?(metrics)
    }

    /// Runs `AmbientAudioAnalyzer` over raw synthetic PCM samples and delivers the result.
    public func emitSamples(_ samples: [Float], sampleRate: Double = 48_000.0, timestamp: Date = Date()) {
        guard isRunning else { return }
        let metrics = AmbientAudioAnalyzer.analyze(samples: samples, sampleRate: sampleRate, timestamp: timestamp)
        onMetrics?(metrics)
    }
}

#if canImport(AVFAudio)
public enum AppleAmbientDecibelEngineError: Error, LocalizedError, Sendable {
    case invalidInputFormat
    case engineUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidInputFormat:
            "Microphone input format is unavailable on this device."
        case .engineUnavailable:
            "Audio engine is unavailable."
        }
    }
}

/// Production `AVAudioEngine` implementation using `AVAudioSession` `.record` + `.measurement` mode.
/// Analyzes buffers strictly in memory — zero audio is recorded, persisted, or transmitted.
@MainActor
public final class AppleAmbientDecibelEngine: AmbientDecibelEngine {
    private var engine: AVAudioEngine?
    private var isTapInstalled = false

    public init() {}

    public func requestPermission() async -> Bool {
        #if os(iOS)
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await AVAudioApplication.requestRecordPermission()
        @unknown default:
            return false
        }
        #else
        return false
        #endif
    }

    public func start(onMetrics: @escaping @MainActor (AmbientAudioFrameMetrics) -> Void) throws {
        stop()

        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: [])
        try session.setActive(true)
        #endif

        let audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
            throw AppleAmbientDecibelEngineError.invalidInputFormat
        }

        let sampleRate = format.sampleRate
        // 4096 frames at 48 kHz ≈ 85 ms (~11.7 Hz updates) — crisp meter without saturating A12 CPU.
        let bufferSize: AVAudioFrameCount = 4_096
        // Install tap via a nonisolated helper so the realtime audio callback NEVER inherits
        // @MainActor isolation (Swift 6 executor checks would otherwise trap on the audio thread).
        Self.installNonIsolatedTap(
            on: inputNode,
            bufferSize: bufferSize,
            format: format,
            sampleRate: sampleRate,
            onMetrics: onMetrics
        )
        isTapInstalled = true
        self.engine = audioEngine

        do {
            audioEngine.prepare()
            try audioEngine.start()
        } catch {
            stop()
            throw error
        }
    }

    private nonisolated static func installNonIsolatedTap(
        on inputNode: AVAudioInputNode,
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat,
        sampleRate: Double,
        onMetrics: @escaping @MainActor (AmbientAudioFrameMetrics) -> Void
    ) {
        let deliver: @Sendable (AmbientAudioFrameMetrics) -> Void = { metrics in
            Task { @MainActor in
                onMetrics(metrics)
            }
        }
        inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: format) { buffer, _ in
            guard let channelData = buffer.floatChannelData else { return }
            let frameLength = Int(buffer.frameLength)
            guard frameLength > 0 else { return }
            let samples = UnsafeBufferPointer(start: channelData[0], count: frameLength)
            let metrics = AmbientAudioAnalyzer.analyze(samples: samples, sampleRate: sampleRate)
            deliver(metrics)
        }
    }

    public func stop() {
        if let engine {
            if isTapInstalled {
                engine.inputNode.removeTap(onBus: 0)
                isTapInstalled = false
            }
            engine.stop()
            engine.reset()
            self.engine = nil
        }
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}
#endif

#if os(iOS)
private final class AmbientLifecycleObserverBox: @unchecked Sendable {
    private let tokens: [any NSObjectProtocol]

    init(
        onBackground: @escaping @Sendable () -> Void,
        onAudioInterruption: @escaping @Sendable () -> Void
    ) {
        let bgToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            onBackground()
        }
        let intToken = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if typeRaw == AVAudioSession.InterruptionType.began.rawValue {
                onAudioInterruption()
            }
        }
        self.tokens = [bgToken, intToken]
    }

    deinit {
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
    }
}
#endif

/// On-iPad Ambient Decibel Reader publishing smoothed estimated relative dB SPL, peak hold,
/// hysteresis-stabilized quiet/moderate/loud/very-loud classification, and wind/rumble detection.
///
/// Privacy & lifecycle guarantees:
/// - Activates only when `start()` is explicitly called while Sound Check is open.
/// - Analyzes PCM buffers strictly in memory (zero recording, persistence, or network I/O).
/// - Stops immediately on `stop()`, background entry, audio interruption, or LTC chirp playback.
@MainActor
@Observable
public final class AmbientDecibelMonitor {
    /// Nominal 0 dBFS -> estimated dB SPL mapping for typical iPad MEMS microphones.
    public static let baseReferenceSPLdB: Double = 110.0
    public static let minCalibrationOffsetDB: Double = -12.0
    public static let maxCalibrationOffsetDB: Double = 12.0
    public static let minEstimatedSPLdB: Double = 20.0
    public static let maxEstimatedSPLdB: Double = 125.0

    /// Wind/rumble low-band energy ratio hysteresis bounds (onset ≥ 65%, release < 50%).
    public static let windOnsetRatio: Double = 0.65
    public static let windReleaseRatio: Double = 0.50
    public static let windOnsetMinDBFS: Double = -48.0
    public static let windReleaseMinDBFS: Double = -52.0

    /// Honest hardware disclosure shown alongside live decibel readings.
    public static let estimatedDisclosure: String =
        "Estimated relative dB SPL (±3–6 dB by iPad model; mics saturate near 115–120 dB SPL). Analyzed strictly in memory — zero audio is recorded or sent."

    public private(set) var state: AmbientDecibelMonitorState = .idle
    public private(set) var currentReading: AmbientDecibelReading?
    public private(set) var peakHoldSPLdB: Double?

    public var isListening: Bool { state == .listening }

    /// Optional user calibration offset in `-12...+12 dB`, applied immediately to live & peak readouts.
    public var calibrationOffsetDB: Double {
        didSet {
            let clamped = Self.clampCalibration(calibrationOffsetDB)
            if clamped != calibrationOffsetDB {
                calibrationOffsetDB = clamped
                return
            }
            let delta = clamped - appliedCalibrationOffsetDB
            guard delta != 0 else { return }
            appliedCalibrationOffsetDB = clamped
            if let existingPeak = peakHoldSPLdB {
                peakHoldSPLdB = Self.clampSPL(existingPeak + delta)
            }
            if let lastRMS = smoothedRMSDBFS, let current = currentReading {
                let updatedSPL = Self.estimatedSPL(rmsDBFS: lastRMS, calibrationOffsetDB: clamped)
                let updatedPeak = max(peakHoldSPLdB ?? updatedSPL, updatedSPL)
                peakHoldSPLdB = updatedPeak
                let updatedClass = AmbientLoudnessClassifier.classify(
                    estimatedSPLdB: updatedSPL,
                    previous: current.loudnessClass,
                    isClipping: lastFrameWasClipping
                )
                currentReading = AmbientDecibelReading(
                    rmsDBFS: lastRMS,
                    estimatedSPLdB: updatedSPL,
                    peakHoldSPLdB: updatedPeak,
                    loudnessClass: updatedClass,
                    windRumbleDetected: current.windRumbleDetected,
                    calibrationOffsetDB: clamped,
                    isClipping: lastFrameWasClipping
                )
            }
        }
    }

    @ObservationIgnored private let engine: any AmbientDecibelEngine
    @ObservationIgnored private let coordinator: StageCamAudioSessionCoordinator
    @ObservationIgnored private let attackAlpha: Double
    @ObservationIgnored private let releaseAlpha: Double
    @ObservationIgnored private var coordinatorToken: UUID?
    @ObservationIgnored private var appliedCalibrationOffsetDB: Double
    @ObservationIgnored private var smoothedRMSDBFS: Double?
    @ObservationIgnored private var lastFrameWasClipping: Bool = false
    @ObservationIgnored private var windRumbleActive: Bool = false
    @ObservationIgnored private var shouldResumeAfterLTC: Bool = false
    @ObservationIgnored private var startAttemptToken: UInt64 = 0
    @ObservationIgnored private var pendingLTCResumeTask: Task<Void, Never>?
    #if os(iOS)
    @ObservationIgnored private var lifecycleObserver: AmbientLifecycleObserverBox?
    #endif

    public init(
        engine: (any AmbientDecibelEngine)? = nil,
        coordinator: StageCamAudioSessionCoordinator = .shared,
        calibrationOffsetDB: Double = 0.0,
        attackAlpha: Double = 0.55,
        releaseAlpha: Double = 0.25
    ) {
        #if canImport(AVFAudio)
        self.engine = engine ?? AppleAmbientDecibelEngine()
        #else
        self.engine = engine ?? FakeAmbientDecibelEngine(permissionGranted: false)
        #endif
        self.coordinator = coordinator
        let clampedCal = Self.clampCalibration(calibrationOffsetDB)
        self.calibrationOffsetDB = clampedCal
        self.appliedCalibrationOffsetDB = clampedCal
        self.attackAlpha = min(max(attackAlpha, 0.05), 1.0)
        self.releaseAlpha = min(max(releaseAlpha, 0.05), 1.0)

        self.coordinatorToken = coordinator.registerObserver(
            onLTCBegan: { [weak self] in
                self?.handleLTCPlaybackBegan()
            },
            onLTCEnded: { [weak self] in
                self?.handleLTCPlaybackEnded()
            }
        )

        #if os(iOS)
        self.lifecycleObserver = AmbientLifecycleObserverBox(
            onBackground: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleEnteredBackground()
                }
            },
            onAudioInterruption: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.stop()
                }
            }
        )
        #endif
    }

    deinit {
        if let token = coordinatorToken {
            let coord = coordinator
            Task { @MainActor in
                coord.unregisterObserver(token)
            }
        }
    }

    /// Explicitly requests microphone permission (if undetermined) and begins in-memory level
    /// measurement. Defers cleanly into `.pausedForLTC` if an LTC sync chirp is currently playing.
    public func start() async {
        guard state != .listening && state != .starting else { return }

        if coordinator.isLTCPlaybackActive {
            shouldResumeAfterLTC = true
            state = .pausedForLTC
            return
        }

        startAttemptToken &+= 1
        let token = startAttemptToken
        state = .starting

        let granted = await engine.requestPermission()
        guard startAttemptToken == token else { return }

        guard granted else {
            shouldResumeAfterLTC = false
            state = .permissionDenied
            return
        }

        if coordinator.isLTCPlaybackActive {
            shouldResumeAfterLTC = true
            state = .pausedForLTC
            return
        }

        do {
            try engine.start { [weak self] metrics in
                self?.ingest(metrics)
            }
            shouldResumeAfterLTC = false
            state = .listening
        } catch {
            engine.stop()
            shouldResumeAfterLTC = false
            state = .unavailable(error.localizedDescription)
        }
    }

    /// Immediately stops microphone capture, removes the input tap, and deactivates `AVAudioSession`.
    public func stop() {
        startAttemptToken &+= 1
        shouldResumeAfterLTC = false
        pendingLTCResumeTask?.cancel()
        pendingLTCResumeTask = nil
        engine.stop()
        if state != .permissionDenied {
            state = .idle
        }
    }

    /// Clears the peak-hold marker while keeping live monitoring active.
    public func resetPeakHold() {
        if let current = currentReading {
            peakHoldSPLdB = current.estimatedSPLdB
            currentReading = AmbientDecibelReading(
                rmsDBFS: current.rmsDBFS,
                estimatedSPLdB: current.estimatedSPLdB,
                peakHoldSPLdB: current.estimatedSPLdB,
                loudnessClass: current.loudnessClass,
                windRumbleDetected: current.windRumbleDetected,
                calibrationOffsetDB: current.calibrationOffsetDB,
                isClipping: current.isClipping
            )
        } else {
            peakHoldSPLdB = nil
        }
    }

    /// Invoked automatically when `LTCAudioPlayer` begins a sync chirp so the microphone session
    /// is released before `.playback` activates.
    public func handleLTCPlaybackBegan() {
        guard state == .listening || state == .starting else { return }
        startAttemptToken &+= 1
        pendingLTCResumeTask?.cancel()
        pendingLTCResumeTask = nil
        shouldResumeAfterLTC = true
        engine.stop()
        state = .pausedForLTC
    }

    /// Invoked automatically when `LTCAudioPlayer` finishes or stops a sync chirp.
    public func handleLTCPlaybackEnded() {
        guard state == .pausedForLTC, shouldResumeAfterLTC else { return }
        shouldResumeAfterLTC = false
        let resumeToken = startAttemptToken
        pendingLTCResumeTask?.cancel()
        pendingLTCResumeTask = Task { @MainActor [weak self] in
            guard let self,
                  !Task.isCancelled,
                  self.startAttemptToken == resumeToken,
                  self.state == .pausedForLTC
            else { return }
            self.pendingLTCResumeTask = nil
            await self.start()
        }
    }

    /// Stops capture immediately when the app enters the background (never runs in background).
    public func handleEnteredBackground() {
        guard state == .listening || state == .starting || state == .pausedForLTC else { return }
        stop()
    }

    /// Processes one in-memory frame metric update from the active engine.
    public func ingest(_ metrics: AmbientAudioFrameMetrics) {
        guard state == .listening else { return }

        let clampedRMS = min(max(metrics.rmsDBFS, AmbientAudioAnalyzer.floorDBFS), 0.0)
        let smoothed: Double
        if let previous = smoothedRMSDBFS {
            let alpha = clampedRMS >= previous ? attackAlpha : releaseAlpha
            smoothed = previous + alpha * (clampedRMS - previous)
        } else {
            smoothed = clampedRMS
        }
        smoothedRMSDBFS = smoothed
        lastFrameWasClipping = metrics.isClipping || clampedRMS >= -3.0

        let spl = Self.estimatedSPL(rmsDBFS: smoothed, calibrationOffsetDB: calibrationOffsetDB)
        let nextPeak = max(peakHoldSPLdB ?? spl, spl)
        peakHoldSPLdB = nextPeak

        let nextClass = AmbientLoudnessClassifier.classify(
            estimatedSPLdB: spl,
            previous: currentReading?.loudnessClass,
            isClipping: lastFrameWasClipping
        )

        if windRumbleActive {
            if metrics.lowBandEnergyRatio < Self.windReleaseRatio || clampedRMS <= Self.windReleaseMinDBFS {
                windRumbleActive = false
            }
        } else {
            if metrics.lowBandEnergyRatio >= Self.windOnsetRatio && clampedRMS > Self.windOnsetMinDBFS {
                windRumbleActive = true
            }
        }

        currentReading = AmbientDecibelReading(
            rmsDBFS: smoothed,
            estimatedSPLdB: spl,
            peakHoldSPLdB: nextPeak,
            loudnessClass: nextClass,
            windRumbleDetected: windRumbleActive,
            calibrationOffsetDB: calibrationOffsetDB,
            isClipping: lastFrameWasClipping
        )
    }

    public static func clampCalibration(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return min(max(value, minCalibrationOffsetDB), maxCalibrationOffsetDB)
    }

    public static func clampSPL(_ value: Double) -> Double {
        guard value.isFinite else { return minEstimatedSPLdB }
        return min(max(value, minEstimatedSPLdB), maxEstimatedSPLdB)
    }

    public static func estimatedSPL(rmsDBFS: Double, calibrationOffsetDB: Double) -> Double {
        clampSPL(rmsDBFS + baseReferenceSPLdB + clampCalibration(calibrationOffsetDB))
    }
}
