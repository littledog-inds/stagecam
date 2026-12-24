import AVFoundation
import CoreGraphics
import Foundation
import SoundAnalysis
import Vision

/// Protocol for 100% local per-angle video analysis (Vision + sharpness/motion/occlusion).
public protocol AngleFrameAnalyzer: Sendable {
    func analyze(angle: AngleInput, sampleIntervalSeconds: Double) async throws -> AngleAnalysisTimeline
}

/// Protocol for 100% local audio activity and transition analysis (AVFoundation DSP + SoundAnalysis).
public protocol AudioActivityAnalyzer: Sendable {
    func analyze(audioURL: URL, windowDurationSeconds: Double) async throws -> AudioAnalysisTimeline
}

/// Local track metadata inspected directly from a media file via `AVURLAsset` with remote references forbidden.
public struct ProbedMediaMetadata: Equatable, Sendable {
    public var durationSeconds: Double
    public var width: Int?
    public var height: Int?
    public var frameRate: Double?
    public var hasAudio: Bool
    public var audioChannels: Int
    public var audioSampleRate: Int

    public init(
        durationSeconds: Double,
        width: Int? = nil,
        height: Int? = nil,
        frameRate: Double? = nil,
        hasAudio: Bool = false,
        audioChannels: Int = 2,
        audioSampleRate: Int = 48_000
    ) {
        self.durationSeconds = durationSeconds
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.hasAudio = hasAudio
        self.audioChannels = audioChannels
        self.audioSampleRate = audioSampleRate
    }
}

/// Inspects real local media tracks using `AVURLAsset` with `AVAssetReferenceRestrictions.forbidAll`
/// so crafted reference movies can never trigger outbound network requests.
public enum LocalMediaInspector {
    /// Strict `AVURLAsset` options forbidding external/remote media data references.
    public static func offlineAssetOptions() -> [String: Any] {
        [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
        ]
    }

    public static func inspect(url: URL) async throws -> ProbedMediaMetadata {
        try LocalStoragePolicy.validateLocalURL(url)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw EditorError.missingMediaFile(url.path)
        }
        let asset = AVURLAsset(url: url, options: offlineAssetOptions())
        let loadedDuration = try await asset.load(.duration)
        let durationSeconds = max(0, CMTimeGetSeconds(loadedDuration))

        var width: Int?
        var height: Int?
        var frameRate: Double?
        if let videoTrack = try await asset.loadTracks(withMediaType: .video).first {
            let naturalSize = try await videoTrack.load(.naturalSize)
            let transform = try await videoTrack.load(.preferredTransform)
            let transformed = naturalSize.applying(transform)
            let w = Int(abs(transformed.width).rounded())
            let h = Int(abs(transformed.height).rounded())
            if w >= 16 && h >= 16 {
                width = w
                height = h
            }
            let nominal = Double(try await videoTrack.load(.nominalFrameRate))
            if nominal.isFinite && nominal > 0 {
                frameRate = nominal
            }
        }

        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let hasAudio = !audioTracks.isEmpty
        var channels = 2
        var sampleRate = 48_000
        if let audioTrack = audioTracks.first,
           let formatDescriptions = try? await audioTrack.load(.formatDescriptions),
           let firstDesc = formatDescriptions.first,
           let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(firstDesc)
        {
            let asbd = asbdPtr.pointee
            if asbd.mChannelsPerFrame > 0 {
                channels = Int(asbd.mChannelsPerFrame)
            }
            if asbd.mSampleRate.isFinite && asbd.mSampleRate >= 8_000 {
                sampleRate = Int(asbd.mSampleRate.rounded())
            }
        }

        return ProbedMediaMetadata(
            durationSeconds: durationSeconds,
            width: width,
            height: height,
            frameRate: frameRate,
            hasAudio: hasAudio,
            audioChannels: channels,
            audioSampleRate: sampleRate
        )
    }
}

/// On-device Apple Silicon video analyzer powered by `AVFoundation` + `Vision`.
/// Never makes any network calls, refuses non-local URLs, and forbids external asset references.
public struct VisionAngleFrameAnalyzer: AngleFrameAnalyzer, Sendable {
    public let maximumAnalysisWidth: CGFloat
    public let maximumAnalysisHeight: CGFloat

    public init(maximumAnalysisWidth: CGFloat = 640, maximumAnalysisHeight: CGFloat = 360) {
        self.maximumAnalysisWidth = maximumAnalysisWidth
        self.maximumAnalysisHeight = maximumAnalysisHeight
    }

    public func analyze(angle: AngleInput, sampleIntervalSeconds: Double = 0.5) async throws -> AngleAnalysisTimeline {
        try angle.validateLocalURL()
        guard FileManager.default.fileExists(atPath: angle.mediaURL.path) else {
            throw EditorError.missingMediaFile(angle.mediaURL.path)
        }

        let step = (sampleIntervalSeconds.isFinite && sampleIntervalSeconds > 0) ? sampleIntervalSeconds : 0.5
        let asset = AVURLAsset(url: angle.mediaURL, options: LocalMediaInspector.offlineAssetOptions())
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard !videoTracks.isEmpty else {
            throw EditorError.missingVideoTrack(angle.mediaURL.path)
        }
        let loadedDuration = try await asset.load(.duration)
        let durationSeconds = max(0, CMTimeGetSeconds(loadedDuration))
        guard durationSeconds.isFinite, durationSeconds > 0 else {
            throw EditorError.invalidTimelineDuration(durationSeconds)
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maximumAnalysisWidth, height: maximumAnalysisHeight)
        generator.requestedTimeToleranceBefore = CMTime(seconds: step * 0.4, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: step * 0.4, preferredTimescale: 600)

        var samples: [FrameSample] = []
        var decodedFrameCount = 0
        var previousLuma: [UInt8]?
        var t = 0.0
        while t < durationSeconds {
            let cmTime = CMTime(seconds: t, preferredTimescale: 600)
            do {
                let (cgImage, _) = try await generator.image(at: cmTime)
                let (sample, luma) = Self.evaluateFrame(
                    cgImage: cgImage,
                    timestampSeconds: t,
                    previousLuma: previousLuma
                )
                samples.append(sample)
                previousLuma = luma
                decodedFrameCount += 1
            } catch {
                samples.append(
                    FrameSample(
                        timestampSeconds: t,
                        faceCount: 0,
                        primaryFaceCoverage: 0,
                        framingScore: 0,
                        sharpness: 0,
                        motionMagnitude: 0,
                        occlusionScore: 1.0,
                        confidence: 0
                    )
                )
            }
            t += step
        }

        guard decodedFrameCount > 0 else {
            throw EditorError.videoDecodeFailed(angle.mediaURL.path)
        }

        return AngleAnalysisTimeline(
            angleID: angle.id,
            durationSeconds: durationSeconds,
            samples: samples
        )
    }

    /// Evaluates a single `CGImage` 100% locally via Vision face/human detection and luma sharpness/occlusion/motion.
    public static func evaluateFrame(
        cgImage: CGImage,
        timestampSeconds: Double,
        previousLuma: [UInt8]? = nil
    ) -> (sample: FrameSample, lumaGrid: [UInt8]) {
        let faceRequest = VNDetectFaceRectanglesRequest()
        let humanRequest = VNDetectHumanRectanglesRequest()
        humanRequest.upperBodyOnly = true

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try? handler.perform([faceRequest, humanRequest])

        let faces = faceRequest.results ?? []
        let humans = humanRequest.results ?? []

        let faceCount = faces.count
        let primaryFace = faces.max(by: {
            ($0.boundingBox.width * $0.boundingBox.height) < ($1.boundingBox.width * $1.boundingBox.height)
        })
        let primaryFaceCoverage = primaryFace.map { Double($0.boundingBox.width * $0.boundingBox.height) } ?? 0.0

        let (lumaGrid, sharpness, occlusion, motion) = computeLumaMetrics(
            cgImage: cgImage,
            previousLuma: previousLuma
        )

        let framingScore: Double
        let detectionConfidence: Double
        if let face = primaryFace {
            let centerDX = abs(Double(face.boundingBox.midX) - 0.5)
            let centerDY = abs(Double(face.boundingBox.midY) - 0.58)
            let centrality = max(0.0, 1.0 - (centerDX * 1.4 + centerDY * 1.2))
            let scaleScore = min(1.0, primaryFaceCoverage / 0.04)
            framingScore = min(1.0, max(0.0, 0.55 * centrality + 0.45 * scaleScore))
            detectionConfidence = Double(face.confidence)
        } else if let body = humans.max(by: {
            ($0.boundingBox.width * $0.boundingBox.height) < ($1.boundingBox.width * $1.boundingBox.height)
        }) {
            let centerDX = abs(Double(body.boundingBox.midX) - 0.5)
            let coverage = Double(body.boundingBox.width * body.boundingBox.height)
            let centrality = max(0.0, 1.0 - centerDX * 1.3)
            let scaleScore = min(1.0, coverage / 0.12)
            framingScore = min(1.0, max(0.0, 0.50 * centrality + 0.50 * scaleScore))
            detectionConfidence = Double(body.confidence) * 0.9
        } else {
            framingScore = max(0.0, (1.0 - occlusion) * sharpness * 0.45)
            detectionConfidence = max(0.25, (1.0 - occlusion) * 0.75)
        }

        let overallConfidence = min(1.0, max(0.0, detectionConfidence * (1.0 - occlusion * 0.6)))

        let sample = FrameSample(
            timestampSeconds: timestampSeconds,
            faceCount: faceCount,
            primaryFaceCoverage: primaryFaceCoverage,
            framingScore: framingScore,
            sharpness: sharpness,
            motionMagnitude: motion,
            occlusionScore: occlusion,
            confidence: overallConfidence
        )
        return (sample, lumaGrid)
    }

    private static func computeLumaMetrics(
        cgImage: CGImage,
        previousLuma: [UInt8]?
    ) -> (luma: [UInt8], sharpness: Double, occlusion: Double, motion: Double) {
        let gridW = 96
        let gridH = 54
        var pixels = [UInt8](repeating: 0, count: gridW * gridH)

        let colorSpace = CGColorSpaceCreateDeviceGray()
        pixels.withUnsafeMutableBytes { rawBuffer in
            if let base = rawBuffer.baseAddress,
               let ctx = CGContext(
                   data: base,
                   width: gridW,
                   height: gridH,
                   bitsPerComponent: 8,
                   bytesPerRow: gridW,
                   space: colorSpace,
                   bitmapInfo: CGImageAlphaInfo.none.rawValue
               )
            {
                ctx.interpolationQuality = .low
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: gridW, height: gridH))
            }
        }

        let count = Double(pixels.count)
        var sum = 0.0
        for px in pixels { sum += Double(px) }
        let mean = sum / count

        var varSum = 0.0
        for px in pixels {
            let diff = Double(px) - mean
            varSum += diff * diff
        }
        let stdDev = sqrt(varSum / count)

        var lapSum = 0.0
        var lapSqSum = 0.0
        var lapCount = 0.0
        for y in 1..<(gridH - 1) {
            let row = y * gridW
            for x in 1..<(gridW - 1) {
                let idx = row + x
                let center = Double(pixels[idx])
                let lap = (4.0 * center)
                    - Double(pixels[idx - 1])
                    - Double(pixels[idx + 1])
                    - Double(pixels[idx - gridW])
                    - Double(pixels[idx + gridW])
                lapSum += lap
                lapSqSum += lap * lap
                lapCount += 1.0
            }
        }
        let lapMean = lapCount > 0 ? (lapSum / lapCount) : 0
        let lapVariance = lapCount > 0 ? max(0, (lapSqSum / lapCount) - (lapMean * lapMean)) : 0
        let sharpness = 1.0 - exp(-lapVariance / 420.0)

        let darknessPenalty = mean < 20.0 ? min(1.0, (20.0 - mean) / 20.0) : 0.0
        let flatnessPenalty = stdDev < 16.0 ? min(1.0, (16.0 - stdDev) / 16.0) : 0.0
        let occlusion = min(1.0, max(darknessPenalty, flatnessPenalty))

        var motion = 0.0
        if let prev = previousLuma, prev.count == pixels.count {
            var diffSum = 0.0
            for i in 0..<pixels.count {
                diffSum += abs(Double(pixels[i]) - Double(prev[i]))
            }
            let mad = diffSum / count
            motion = min(1.0, mad / 64.0)
        }

        return (pixels, min(1.0, max(0.0, sharpness)), occlusion, motion)
    }
}

/// Thread-safe SoundAnalysis classification collector used locally by `SoundAnalysisAudioAnalyzer`.
private final class SoundClassificationCollector: NSObject, SNResultsObserving, @unchecked Sendable {
    struct WindowScores: Sendable {
        var applause: Double = 0
        var speech: Double = 0
        var music: Double = 0
        var silence: Double = 0
    }

    private let lock = NSLock()
    private let windowDuration: Double
    private var buckets: [Int: WindowScores] = [:]

    init(windowDuration: Double) {
        self.windowDuration = max(1e-3, windowDuration)
        super.init()
    }

    func request(_ request: any SNRequest, didProduce result: any SNResult) {
        guard let classification = result as? SNClassificationResult else { return }
        let startSec = max(0, CMTimeGetSeconds(classification.timeRange.start))
        let bucketIndex = Int((startSec / windowDuration).rounded(.down))

        var scores = WindowScores()
        for item in classification.classifications {
            let id = item.identifier.lowercased()
            let conf = item.confidence
            if id.contains("applause") || id.contains("cheering") || id.contains("clapping") {
                scores.applause = max(scores.applause, conf)
            } else if id.contains("speech") || id.contains("talk") || id.contains("narration") {
                scores.speech = max(scores.speech, conf)
            } else if id.contains("music") || id.contains("singing") || id.contains("piano") || id.contains("guitar") || id.contains("violin") {
                scores.music = max(scores.music, conf)
            } else if id.contains("silence") {
                scores.silence = max(scores.silence, conf)
            }
        }

        lock.withLock {
            var existing = buckets[bucketIndex] ?? WindowScores()
            existing.applause = max(existing.applause, scores.applause)
            existing.speech = max(existing.speech, scores.speech)
            existing.music = max(existing.music, scores.music)
            existing.silence = max(existing.silence, scores.silence)
            buckets[bucketIndex] = existing
        }
    }

    func request(_ request: any SNRequest, didFailWithError error: any Error) {
        // Non-fatal: PCM DSP metrics still provide deterministic local RMS/onset/phrase analysis.
    }

    func snapshot() -> [Int: WindowScores] {
        lock.withLock { buckets }
    }
}

/// Runtime memory accounting captured during streaming PCM audio analysis.
public struct StreamingPCMWindowMetrics: Equatable, Sendable {
    public let totalSamplesProcessed: Int
    public let totalPCMBytesStreamed: Int
    public let peakBufferedPCMBytes: Int
    public let chunkCount: Int

    public init(
        totalSamplesProcessed: Int,
        totalPCMBytesStreamed: Int,
        peakBufferedPCMBytes: Int,
        chunkCount: Int
    ) {
        self.totalSamplesProcessed = totalSamplesProcessed
        self.totalPCMBytesStreamed = totalPCMBytesStreamed
        self.peakBufferedPCMBytes = peakBufferedPCMBytes
        self.chunkCount = chunkCount
    }
}

/// Incremental O(1)-working-memory accumulator computing per-window RMS linear & dB energy
/// directly from streamed Float32 PCM chunks without retaining the full audio track in RAM.
public struct StreamingPCMWindowAccumulator: Sendable {
    public let samplesPerWindow: Int
    public let windowCount: Int

    private var currentWindowIndex: Int = 0
    private var currentWindowSumSq: Double = 0
    private var currentWindowSampleCount: Int = 0
    private var rawRMSLinear: [Double] = []
    private var rmsDBValues: [Double] = []
    private var totalSamplesProcessed: Int = 0
    private var peakBufferedPCMBytes: Int = 0
    private var chunkCount: Int = 0

    public init(samplesPerWindow: Int, windowCount: Int) {
        self.samplesPerWindow = max(1, samplesPerWindow)
        self.windowCount = max(1, windowCount)
        self.rawRMSLinear.reserveCapacity(self.windowCount)
        self.rmsDBValues.reserveCapacity(self.windowCount)
    }

    public mutating func append(_ chunk: [Float]) {
        chunk.withUnsafeBufferPointer { append($0) }
    }

    public mutating func append(_ chunk: UnsafeBufferPointer<Float>) {
        guard !chunk.isEmpty else { return }
        chunkCount += 1
        totalSamplesProcessed += chunk.count
        let chunkBytes = chunk.count * MemoryLayout<Float>.stride
        if chunkBytes > peakBufferedPCMBytes {
            peakBufferedPCMBytes = chunkBytes
        }

        guard currentWindowIndex < windowCount else { return }

        var offset = 0
        while offset < chunk.count && currentWindowIndex < windowCount {
            let needed = samplesPerWindow - currentWindowSampleCount
            let take = min(needed, chunk.count - offset)
            let end = offset + take
            var partialSumSq = 0.0
            for i in offset..<end {
                let raw = chunk[i]
                if raw.isFinite {
                    let v = Double(raw)
                    partialSumSq += v * v
                }
            }
            currentWindowSumSq += partialSumSq
            currentWindowSampleCount += take
            offset = end

            if currentWindowSampleCount == samplesPerWindow {
                commitCurrentWindow()
            }
        }
    }

    public mutating func finalize() -> (
        rawRMSLinear: [Double],
        rmsDBValues: [Double],
        metrics: StreamingPCMWindowMetrics
    ) {
        if currentWindowSampleCount > 0 && currentWindowIndex < windowCount {
            commitCurrentWindow()
        }
        while currentWindowIndex < windowCount {
            rawRMSLinear.append(0)
            rmsDBValues.append(-96.0)
            currentWindowIndex += 1
        }
        let metrics = StreamingPCMWindowMetrics(
            totalSamplesProcessed: totalSamplesProcessed,
            totalPCMBytesStreamed: totalSamplesProcessed * MemoryLayout<Float>.stride,
            peakBufferedPCMBytes: peakBufferedPCMBytes,
            chunkCount: chunkCount
        )
        return (rawRMSLinear, rmsDBValues, metrics)
    }

    private mutating func commitCurrentWindow() {
        let rms = sqrt(currentWindowSumSq / Double(currentWindowSampleCount))
        rawRMSLinear.append(rms)
        let db = rms > 1e-6 ? max(-96.0, 20.0 * log10(rms)) : -96.0
        rmsDBValues.append(db)
        currentWindowIndex += 1
        currentWindowSumSq = 0
        currentWindowSampleCount = 0
    }
}

/// On-device Apple Silicon audio analyzer combining `AVAssetReader` streaming PCM DSP (RMS, onset/beat flux,
/// phrase boundaries) with `SoundAnalysis` built-in sound classification (applause, speech, music, silence).
/// Executes 100% locally with zero network access, streams PCM in fixed bounded chunks without holding
/// full-track audio in RAM, and propagates decode errors rather than inferring silence.
public struct SoundAnalysisAudioAnalyzer: AudioActivityAnalyzer, Sendable {
    /// Default bounded PCM chunk working buffer (64 KiB = 16,384 Float32 samples ≈ 1.024 s at 16 kHz).
    public static let defaultMaxPCMChunkBytes: Int = 65_536

    public let onsetPeakThreshold: Double
    public let silenceDBThreshold: Double
    public let applauseThreshold: Double
    public let speechDeltaThreshold: Double
    public let maxPCMChunkBytes: Int

    public init(
        onsetPeakThreshold: Double = 0.42,
        silenceDBThreshold: Double = -42.0,
        applauseThreshold: Double = 0.65,
        speechDeltaThreshold: Double = 0.30,
        maxPCMChunkBytes: Int = SoundAnalysisAudioAnalyzer.defaultMaxPCMChunkBytes
    ) {
        self.onsetPeakThreshold = onsetPeakThreshold
        self.silenceDBThreshold = silenceDBThreshold
        self.applauseThreshold = applauseThreshold
        self.speechDeltaThreshold = speechDeltaThreshold
        let minChunkBytes = 256 * MemoryLayout<Float>.stride
        let aligned = max(minChunkBytes, (maxPCMChunkBytes / MemoryLayout<Float>.stride) * MemoryLayout<Float>.stride)
        self.maxPCMChunkBytes = aligned
    }

    public func analyze(audioURL: URL, windowDurationSeconds: Double = 0.5) async throws -> AudioAnalysisTimeline {
        try await analyzeWithStreamingMetrics(
            audioURL: audioURL,
            windowDurationSeconds: windowDurationSeconds
        ).timeline
    }

    /// Analyzes local audio while returning streaming PCM memory-bound metrics for verification.
    public func analyzeWithStreamingMetrics(
        audioURL: URL,
        windowDurationSeconds: Double = 0.5
    ) async throws -> (timeline: AudioAnalysisTimeline, metrics: StreamingPCMWindowMetrics) {
        try LocalStoragePolicy.validateLocalURL(audioURL)
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw EditorError.missingMediaFile(audioURL.path)
        }

        let windowSec = (windowDurationSeconds.isFinite && windowDurationSeconds > 0) ? windowDurationSeconds : 0.5
        let asset = AVURLAsset(url: audioURL, options: LocalMediaInspector.offlineAssetOptions())
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = audioTracks.first else {
            throw EditorError.missingAudioTrack(audioURL.path)
        }

        let loadedDuration = try await asset.load(.duration)
        let durationSeconds = max(0, CMTimeGetSeconds(loadedDuration))
        guard durationSeconds.isFinite, durationSeconds > 0 else {
            throw EditorError.invalidTimelineDuration(durationSeconds)
        }

        // Pass 1: Bounded streaming PCM Float32 energy & onset extraction via AVAssetReader.
        let sampleRate = 16_000.0
        let samplesPerWindow = max(1, Int((sampleRate * windowSec).rounded()))
        let windowCount = max(1, Int(ceil(durationSeconds / windowSec)))
        let (rawRMSLinear, rmsValues, metrics) = try streamWindowedRMSMetrics(
            asset: asset,
            track: track,
            targetSampleRate: sampleRate,
            samplesPerWindow: samplesPerWindow,
            windowCount: windowCount
        )

        // Pass 2: Local SoundAnalysis classifier (version1 built-in Apple Silicon model).
        let classifications = runSoundAnalysis(url: audioURL, windowDuration: windowSec)

        var onsetStrengths = [Double](repeating: 0, count: windowCount)
        for i in 1..<windowCount {
            let delta = max(0.0, rawRMSLinear[i] - rawRMSLinear[i - 1])
            onsetStrengths[i] = min(1.0, delta * 5.0)
        }

        var output: [AudioWindowSample] = []
        output.reserveCapacity(windowCount)
        var previousSpeech = 0.0

        for i in 0..<windowCount {
            let t = Double(i) * windowSec
            let rmsDB = rmsValues[i]
            let onset = onsetStrengths[i]
            let sn = classifications[i] ?? SoundClassificationCollector.WindowScores()

            let pcmSilence = rmsDB <= silenceDBThreshold ? 1.0 : max(0.0, min(1.0, (silenceDBThreshold + 12.0 - rmsDB) / 12.0))
            let silenceConf = max(sn.silence, pcmSilence)
            let speechConf = sn.speech
            let applauseConf = sn.applause
            let musicConf = sn.music

            var transitions: [AudioTransitionKind] = []
            if applauseConf >= applauseThreshold {
                transitions.append(.applause)
            }
            if i > 0, rmsValues[i - 1] <= silenceDBThreshold, rmsDB > silenceDBThreshold + 6.0 {
                transitions.append(.phraseBoundary)
            } else if i > 0, rmsValues[i - 1] > silenceDBThreshold + 8.0, rmsDB <= silenceDBThreshold {
                transitions.append(.phraseBoundary)
            }
            if i > 0, abs(speechConf - previousSpeech) >= speechDeltaThreshold {
                transitions.append(.speechTransition)
            }
            if onset >= onsetPeakThreshold {
                transitions.append(.beat)
            }

            output.append(
                AudioWindowSample(
                    timestampSeconds: t,
                    rmsDB: rmsDB,
                    onsetStrength: onset,
                    speechActivity: speechConf,
                    applauseConfidence: applauseConf,
                    musicConfidence: musicConf,
                    silenceConfidence: silenceConf,
                    transitions: transitions
                )
            )
            previousSpeech = speechConf
        }

        let timeline = AudioAnalysisTimeline(durationSeconds: durationSeconds, samples: output)
        return (timeline, metrics)
    }

    private func streamWindowedRMSMetrics(
        asset: AVURLAsset,
        track: AVAssetTrack,
        targetSampleRate: Double,
        samplesPerWindow: Int,
        windowCount: Int
    ) throws -> (rawRMSLinear: [Double], rmsDBValues: [Double], metrics: StreamingPCMWindowMetrics) {
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw EditorError.audioDecodeFailed("AVAssetReader cannot attach audio track output for '\(asset.url.lastPathComponent)'.")
        }
        reader.add(output)
        guard reader.startReading() else {
            let reason = reader.error?.localizedDescription ?? "unknown AVAssetReader start failure"
            throw EditorError.audioDecodeFailed(reason)
        }

        let maxChunkFloats = max(256, maxPCMChunkBytes / MemoryLayout<Float>.stride)
        var scratchChunk: [Float] = []
        var accumulator = StreamingPCMWindowAccumulator(
            samplesPerWindow: samplesPerWindow,
            windowCount: windowCount
        )

        var keepReading = true
        while keepReading {
            try autoreleasepool {
                guard let sampleBuffer = output.copyNextSampleBuffer() else {
                    keepReading = false
                    return
                }
                guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
                let totalByteLength = CMBlockBufferGetDataLength(blockBuffer)
                let totalFloats = totalByteLength / MemoryLayout<Float>.size
                guard totalFloats > 0 else { return }

                var floatOffset = 0
                while floatOffset < totalFloats {
                    let batchFloats = min(maxChunkFloats, totalFloats - floatOffset)
                    if scratchChunk.count < batchFloats {
                        scratchChunk = [Float](repeating: 0, count: batchFloats)
                    }
                    let byteOffset = floatOffset * MemoryLayout<Float>.size
                    let byteLength = batchFloats * MemoryLayout<Float>.size
                    let status = scratchChunk.withUnsafeMutableBytes { raw -> OSStatus in
                        guard let base = raw.baseAddress else { return kCMBlockBufferBadCustomBlockSourceErr }
                        return CMBlockBufferCopyDataBytes(
                            blockBuffer,
                            atOffset: byteOffset,
                            dataLength: byteLength,
                            destination: base
                        )
                    }
                    guard status == kCMBlockBufferNoErr else {
                        reader.cancelReading()
                        throw EditorError.audioDecodeFailed("CMBlockBufferCopyDataBytes failed with OSStatus \(status).")
                    }
                    scratchChunk.withUnsafeBufferPointer { buf in
                        accumulator.append(UnsafeBufferPointer(rebasing: buf.prefix(batchFloats)))
                    }
                    floatOffset += batchFloats
                }
            }
        }

        guard reader.status == .completed else {
            let reason = reader.error?.localizedDescription ?? "reader ended with status \(reader.status.rawValue)"
            throw EditorError.audioDecodeFailed("Audio decode incomplete for '\(asset.url.lastPathComponent)': \(reason)")
        }
        return accumulator.finalize()
    }

    private func runSoundAnalysis(url: URL, windowDuration: Double) -> [Int: SoundClassificationCollector.WindowScores] {
        guard let analyzer = try? SNAudioFileAnalyzer(url: url),
              let request = try? SNClassifySoundRequest(classifierIdentifier: .version1)
        else {
            return [:]
        }
        request.windowDuration = CMTime(seconds: max(0.5, windowDuration), preferredTimescale: 600)
        request.overlapFactor = 0.5
        let collector = SoundClassificationCollector(windowDuration: windowDuration)
        guard (try? analyzer.add(request, withObserver: collector)) != nil else {
            return [:]
        }
        analyzer.analyze()
        return collector.snapshot()
    }
}
