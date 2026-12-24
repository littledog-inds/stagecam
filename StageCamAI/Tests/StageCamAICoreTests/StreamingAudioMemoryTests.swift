import Foundation
import Testing
@testable import StageCamAICore

@Suite("Streaming PCM Audio Memory Bounding (#176)")
struct StreamingAudioMemoryTests {
    @Test("StreamingPCMWindowAccumulator matches full-buffer RMS calculation across irregular chunk boundaries")
    func accumulatorMatchesFullBufferReference() {
        let sampleRate = 16_000
        let windowSec = 0.5
        let samplesPerWindow = Int((Double(sampleRate) * windowSec).rounded()) // 8,000
        let durationSeconds = 12.25 // Includes a partial final window + 1 trailing padded window
        let totalSamples = Int((durationSeconds * Double(sampleRate)).rounded())
        let windowCount = Int(ceil(13.0 / windowSec)) // 26 windows (last window has 0 samples -> -96 dB)

        var fullPCM = [Float](repeating: 0, count: totalSamples)
        for i in 0..<totalSamples {
            let t = Double(i) / Double(sampleRate)
            let env: Double = (Int(t) % 3 == 0) ? 0.0 : (0.15 + 0.55 * abs(sin(0.7 * t)))
            fullPCM[i] = Float(env * sin(2.0 * Double.pi * 330.0 * t))
        }

        // Reference full-track calculation (previous in-memory algorithm).
        var expectedLinear: [Double] = []
        var expectedDB: [Double] = []
        for idx in 0..<windowCount {
            let start = idx * samplesPerWindow
            let end = min(fullPCM.count, start + samplesPerWindow)
            guard start < end else {
                expectedLinear.append(0)
                expectedDB.append(-96.0)
                continue
            }
            var sumSq = 0.0
            for i in start..<end {
                let v = Double(fullPCM[i])
                sumSq += v * v
            }
            let rms = sqrt(sumSq / Double(end - start))
            expectedLinear.append(rms)
            expectedDB.append(rms > 1e-6 ? max(-96.0, 20.0 * log10(rms)) : -96.0)
        }

        // Stream in uneven prime-sized chunks (max 4,093 floats = 16,372 bytes) crossing window boundaries.
        let chunkSizes = [313, 1_999, 4_093, 777, 2_503]
        var accumulator = StreamingPCMWindowAccumulator(
            samplesPerWindow: samplesPerWindow,
            windowCount: windowCount
        )
        var cursor = 0
        var step = 0
        while cursor < fullPCM.count {
            let len = min(chunkSizes[step % chunkSizes.count], fullPCM.count - cursor)
            fullPCM.withUnsafeBufferPointer { buf in
                let slice = UnsafeBufferPointer(rebasing: buf[cursor..<(cursor + len)])
                accumulator.append(slice)
            }
            cursor += len
            step += 1
        }
        let (actualLinear, actualDB, metrics) = accumulator.finalize()

        #expect(actualLinear.count == expectedLinear.count)
        #expect(actualDB.count == expectedDB.count)
        for idx in 0..<windowCount {
            #expect(abs(actualLinear[idx] - expectedLinear[idx]) < 1e-12)
            #expect(abs(actualDB[idx] - expectedDB[idx]) < 1e-12)
        }
        #expect(metrics.totalSamplesProcessed == totalSamples)
        #expect(metrics.totalPCMBytesStreamed == totalSamples * MemoryLayout<Float>.stride)
        #expect(metrics.peakBufferedPCMBytes == 4_093 * MemoryLayout<Float>.stride)
        #expect(metrics.peakBufferedPCMBytes < metrics.totalPCMBytesStreamed / 40)
    }

    @Test("SoundAnalysisAudioAnalyzer streams 120-second concert WAV within strict PCM chunk budget and matches full-track DSP")
    func streamingAnalyzerMatchesFullTrackOnLongSyntheticAudio() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-ai-stream-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 120 seconds @ 16 kHz = 1,920,000 samples = 7,680,000 bytes (7.68 MB) if retained as Float32.
        let sampleRate = 16_000
        let durationSeconds = 120.0
        let windowDuration = 0.5
        let wavURL = dir.appendingPathComponent("concert-120s.wav")
        let expectedSamples = try writeLongConcertWav(
            to: wavURL,
            durationSeconds: durationSeconds,
            sampleRate: sampleRate
        )

        let tightChunkLimit = 32_768 // 32 KiB
        let tightAnalyzer = SoundAnalysisAudioAnalyzer(maxPCMChunkBytes: tightChunkLimit)
        let defaultAnalyzer = SoundAnalysisAudioAnalyzer()

        let (tightTimeline, tightMetrics) = try await tightAnalyzer.analyzeWithStreamingMetrics(
            audioURL: wavURL,
            windowDurationSeconds: windowDuration
        )
        let (defaultTimeline, defaultMetrics) = try await defaultAnalyzer.analyzeWithStreamingMetrics(
            audioURL: wavURL,
            windowDurationSeconds: windowDuration
        )

        // Memory-bound proofs: full track is ~7.68 MB, peak working PCM chunk stays strictly <= configured cap.
        let expectedTrackBytes = expectedSamples.count * MemoryLayout<Float>.stride
        #expect(tightMetrics.totalPCMBytesStreamed >= expectedTrackBytes - 1024)
        #expect(tightMetrics.peakBufferedPCMBytes > 0)
        #expect(tightMetrics.peakBufferedPCMBytes <= tightChunkLimit)
        #expect(tightMetrics.chunkCount >= 200)
        #expect(defaultMetrics.peakBufferedPCMBytes <= SoundAnalysisAudioAnalyzer.defaultMaxPCMChunkBytes)
        #expect(tightMetrics.peakBufferedPCMBytes * 200 < tightMetrics.totalPCMBytesStreamed)

        // Exact equivalence between 32 KiB and 64 KiB streaming chunk sizes.
        #expect(tightTimeline.samples.count == defaultTimeline.samples.count)
        #expect(tightTimeline.samples.count == 240)
        for (a, b) in zip(tightTimeline.samples, defaultTimeline.samples) {
            #expect(abs(a.timestampSeconds - b.timestampSeconds) < 1e-9)
            #expect(abs(a.rmsDB - b.rmsDB) < 1e-9)
            #expect(abs(a.onsetStrength - b.onsetStrength) < 1e-9)
            #expect(a.transitions == b.transitions)
        }

        // Exact equivalence against full-buffer PCM DSP reference.
        let samplesPerWindow = Int((Double(sampleRate) * windowDuration).rounded())
        var refLinear: [Double] = []
        var refDB: [Double] = []
        for idx in 0..<240 {
            let start = idx * samplesPerWindow
            let end = min(expectedSamples.count, start + samplesPerWindow)
            var sumSq = 0.0
            for i in start..<end {
                let v = Double(expectedSamples[i])
                sumSq += v * v
            }
            let rms = sqrt(sumSq / Double(max(1, end - start)))
            refLinear.append(rms)
            refDB.append(rms > 1e-6 ? max(-96.0, 20.0 * log10(rms)) : -96.0)
        }
        for idx in 0..<240 {
            // 16-bit WAV -> AVAssetReader Float32 conversion matches within tiny quantization/rounding epsilon.
            #expect(abs(tightTimeline.samples[idx].rmsDB - refDB[idx]) < 0.05)
            let expectedOnset = idx > 0 ? min(1.0, max(0.0, refLinear[idx] - refLinear[idx - 1]) * 5.0) : 0.0
            #expect(abs(tightTimeline.samples[idx].onsetStrength - expectedOnset) < 1e-3)
        }

        let phraseCount = tightTimeline.samples.filter { $0.transitions.contains(.phraseBoundary) }.count
        let beatCount = tightTimeline.samples.filter { $0.transitions.contains(.beat) }.count
        #expect(phraseCount >= 10)
        #expect(beatCount >= 5)
    }

    /// Generates a deterministic 120-second 16-bit mono WAV with alternating silence, musical
    /// passages, and sharp dynamic hits, returning the exact normalized Float32 sample sequence.
    private func writeLongConcertWav(
        to url: URL,
        durationSeconds: Double,
        sampleRate: Int
    ) throws -> [Float] {
        let totalSamples = Int((durationSeconds * Double(sampleRate)).rounded())
        var pcmInt16 = [Int16](repeating: 0, count: totalSamples)
        var normalized = [Float](repeating: 0, count: totalSamples)

        for i in 0..<totalSamples {
            let t = Double(i) / Double(sampleRate)
            let cyclePos = t.truncatingRemainder(dividingBy: 12.0)
            let amplitude: Double
            if cyclePos < 2.0 {
                amplitude = 0.0 // Quiet pause between movements/phrases
            } else if cyclePos < 4.0 {
                amplitude = 0.25 // Soft passage
            } else if cyclePos < 9.0 {
                amplitude = 0.80 // Full ensemble section (triggers beat/onset)
            } else {
                amplitude = 0.0 // Return to silence (triggers phrase boundary)
            }
            let sample = amplitude * sin(2.0 * Double.pi * 440.0 * t)
            let quantized = Int16(max(-32_767.0, min(32_767.0, (sample * 32_767.0).rounded())))
            pcmInt16[i] = quantized
            normalized[i] = Float(quantized) / 32_768.0
        }

        let dataSize = UInt32(totalSamples * 2)
        let chunkSize = UInt32(36) + dataSize
        var wav = Data()
        wav.reserveCapacity(44 + Int(dataSize))
        wav.append(contentsOf: "RIFF".utf8)
        wav.appendLE(chunkSize)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        wav.appendLE(UInt32(16))
        wav.appendLE(UInt16(1))
        wav.appendLE(UInt16(1))
        wav.appendLE(UInt32(sampleRate))
        wav.appendLE(UInt32(sampleRate * 2))
        wav.appendLE(UInt16(2))
        wav.appendLE(UInt16(16))
        wav.append(contentsOf: "data".utf8)
        wav.appendLE(dataSize)
        pcmInt16.withUnsafeBytes { wav.append(contentsOf: $0) }
        try wav.write(to: url, options: [.atomic])
        return normalized
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { self.append(contentsOf: $0) }
    }
}
