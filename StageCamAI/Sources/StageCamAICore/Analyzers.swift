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

/// On-device Apple Silicon audio analyzer combining `AVAssetReader` PCM DSP (RMS, onset/beat flux,
/// phrase boundaries) with `SoundAnalysis` built-in sound classification (applause, speech, music, silence).
/// Executes 100% locally with zero network access and propagates decode errors rather than inferring silence.
public struct SoundAnalysisAudioAnalyzer: AudioActivityAnalyzer, Sendable {
    public let onsetPeakThreshold: Double
    public let silenceDBThreshold: Double
    public let applauseThreshold: Double
    public let speechDeltaThreshold: Double

    public init(
        onsetPeakThreshold: Double = 0.42,
        silenceDBThreshold: Double = -42.0,
        applauseThreshold: Double = 0.65,
        speechDeltaThreshold: Double = 0.30
    ) {
        self.onsetPeakThreshold = onsetPeakThreshold
        self.silenceDBThreshold = silenceDBThreshold
        self.applauseThreshold = applauseThreshold
        self.speechDeltaThreshold = speechDeltaThreshold
    }

    public func analyze(audioURL: URL, windowDurationSeconds: Double = 0.5) async throws -> AudioAnalysisTimeline {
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

        // Pass 1: Local PCM Float32 energy & onset extraction via AVAssetReader.
        let sampleRate = 16_000.0
        let pcmSamples = try extractMonoPCM(asset: asset, track: track, targetSampleRate: sampleRate)

        // Pass 2: Local SoundAnalysis classifier (version1 built-in Apple Silicon model).
        let classifications = runSoundAnalysis(url: audioURL, windowDuration: windowSec)

        let samplesPerWindow = max(1, Int((sampleRate * windowSec).rounded()))
        let windowCount = max(1, Int(ceil(durationSeconds / windowSec)))

        var rmsValues: [Double] = []
        rmsValues.reserveCapacity(windowCount)
        var rawRMSLinear: [Double] = []
        rawRMSLinear.reserveCapacity(windowCount)

        for idx in 0..<windowCount {
            let start = idx * samplesPerWindow
            let end = min(pcmSamples.count, start + samplesPerWindow)
            guard start < end else {
                rawRMSLinear.append(0)
                rmsValues.append(-96.0)
                continue
            }
            var sumSq = 0.0
            for i in start..<end {
                let v = Double(pcmSamples[i])
                sumSq += v * v
            }
            let rms = sqrt(sumSq / Double(end - start))
            rawRMSLinear.append(rms)
            let db = rms > 1e-6 ? max(-96.0, 20.0 * log10(rms)) : -96.0
            rmsValues.append(db)
        }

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

        return AudioAnalysisTimeline(durationSeconds: durationSeconds, samples: output)
    }

    private func extractMonoPCM(asset: AVURLAsset, track: AVAssetTrack, targetSampleRate: Double) throws -> [Float] {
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

        var samples: [Float] = []
        while let sampleBuffer = output.copyNextSampleBuffer() {
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let length = CMBlockBufferGetDataLength(blockBuffer)
            let floatCount = length / MemoryLayout<Float>.size
            guard floatCount > 0 else { continue }
            var chunk = [Float](repeating: 0, count: floatCount)
            let status = chunk.withUnsafeMutableBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return kCMBlockBufferBadCustomBlockSourceErr }
                return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: base)
            }
            guard status == kCMBlockBufferNoErr else {
                reader.cancelReading()
                throw EditorError.audioDecodeFailed("CMBlockBufferCopyDataBytes failed with OSStatus \(status).")
            }
            samples.append(contentsOf: chunk)
        }

        guard reader.status == .completed else {
            let reason = reader.error?.localizedDescription ?? "reader ended with status \(reader.status.rawValue)"
            throw EditorError.audioDecodeFailed("Audio decode incomplete for '\(asset.url.lastPathComponent)': \(reason)")
        }
        return samples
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
