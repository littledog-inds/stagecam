import Foundation
import Testing
@testable import StageCamSyncCore

@Suite("Accelerate Audio Waveform Cross-Correlator")
struct AudioCrossCorrelatorTests {
    /// Generates a deterministic broadband acoustic test signal (multi-band swept chirps + sharp transients).
    private static func makeAcousticSignal(durationSeconds: Double, sampleRate: Int, seed: UInt64 = 42) -> [Float] {
        let count = Int((durationSeconds * Double(sampleRate)).rounded())
        var out = [Float](repeating: 0, count: count)
        var rng = seed
        func nextUniform() -> Float {
            rng = rng &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(Int32(bitPattern: UInt32(truncatingIfNeeded: rng >> 32))) / Float(Int32.max)
        }

        // Ambient broadband texture + 3 distinct swept tonal/transient cues across the timeline.
        for i in 0..<count {
            let t = Double(i) / Double(sampleRate)
            var val: Float = nextUniform() * 0.04
            // Cue 1: rising log-like sweep around 0.6s..1.1s
            if t >= 0.6 && t <= 1.1 {
                let u = t - 0.6
                let phase = 2.0 * Double.pi * (400.0 * u + 1_800.0 * u * u)
                val += Float(sin(phase)) * 0.45
            }
            // Cue 2: sharp rhythmic percussion bursts around 1.8s..2.2s
            if t >= 1.8 && t <= 2.2 {
                let env = Float(exp(-12.0 * (t - 1.8)))
                val += env * (0.4 * sin(Float(2.0 * Double.pi * 880.0 * t)) + 0.35 * nextUniform())
            }
            // Cue 3: descending sweep around 2.6s..3.2s
            if t >= 2.6 && t <= 3.2 {
                let u = t - 2.6
                let phase = 2.0 * Double.pi * (2_200.0 * u - 1_400.0 * u * u)
                val += Float(sin(phase)) * 0.40
            }
            out[i] = val
        }
        return out
    }

    @Test("Recovers exact positive and negative offsets with zero-frame error")
    func positiveAndNegativeLagAccuracy() throws {
        let sr = 48_000
        let master = Self.makeAcousticSignal(durationSeconds: 4.0, sampleRate: sr)

        // Positive lag: target starts +1.200s (+36 frames @ 30fps) AFTER reference.
        let posShift = Int(1.200 * Double(sr))
        let targetLater = Array(master[posShift..<(posShift + Int(2.4 * Double(sr)))])
        let posResult = try #require(
            AudioCrossCorrelator.correlate(reference: master, target: targetLater, sampleRate: sr)
        )
        #expect(posResult.strategy == .waveformFFT)
        #expect(abs(posResult.lagSeconds - 1.200) < 0.0005, "Expected +1.200s lag, got \(posResult.lagSeconds)s")
        #expect(posResult.confidence > 0.95)

        // Negative lag: target starts -0.800s (-24 frames @ 30fps) BEFORE reference.
        let negShift = Int(0.800 * Double(sr))
        let refStartsLater = Array(master[negShift..<(negShift + Int(2.6 * Double(sr)))])
        let negResult = try #require(
            AudioCrossCorrelator.correlate(reference: refStartsLater, target: master, sampleRate: sr)
        )
        #expect(abs(negResult.lagSeconds - (-0.800)) < 0.0005, "Expected -0.800s lag, got \(negResult.lagSeconds)s")
        #expect(negResult.confidence > 0.95)
    }

    @Test("Handles inverted mic polarity, DC offset, and additive room noise")
    func invertedPolarityAndNoiseResilience() throws {
        let sr = 48_000
        let master = Self.makeAcousticSignal(durationSeconds: 3.5, sampleRate: sr, seed: 99)
        let shiftSamples = Int(0.600 * Double(sr)) // +18 frames @ 30fps

        var rng: UInt64 = 0xCAFE_BABE
        var noisyTarget = Array(master[shiftSamples..<(shiftSamples + Int(2.5 * Double(sr)))])
        for i in 0..<noisyTarget.count {
            rng = rng &* 6_364_136_223_846_793_005 &+ 1
            let n = Float(Int32(bitPattern: UInt32(truncatingIfNeeded: rng >> 32))) / Float(Int32.max)
            noisyTarget[i] = -noisyTarget[i] * 0.65 + n * 0.10 + 0.08
        }

        let result = try #require(
            AudioCrossCorrelator.correlate(reference: master, target: noisyTarget, sampleRate: sr)
        )
        #expect(abs(result.lagSeconds - 0.600) < 0.001, "Expected +0.600s, got \(result.lagSeconds)s")
        #expect(result.signedCorrelation < -0.5)
        #expect(result.confidence > 0.5)
    }

    @Test("Exercises two-stage coarse-to-fine decimated FFT path on long audio (>262k samples)")
    func longDecimatedCoarseToFinePath() throws {
        let sr = 48_000
        // 6.0s reference + 4.0s target = 480,000 samples (> 262,144 threshold -> forces Stage 1 decimation + Stage 2 fine refinement).
        let master = Self.makeAcousticSignal(durationSeconds: 6.0, sampleRate: sr, seed: 777)
        let shiftSamples = Int(1.500 * Double(sr)) // +45 frames @ 30fps
        let target = Array(master[shiftSamples..<(shiftSamples + Int(4.0 * Double(sr)))])

        let result = try #require(
            AudioCrossCorrelator.correlate(reference: master, target: target, sampleRate: sr)
        )
        #expect(result.strategy == .waveformFFT)
        #expect(abs(result.lagSeconds - 1.500) < 0.0005, "Expected +1.500s on coarse-to-fine path, got \(result.lagSeconds)s")
        #expect(result.confidence > 0.98)
    }

    @Test("Energy-envelope fallback aligns phase-uncorrelated signals sharing identical amplitude envelope")
    func energyEnvelopeFallback() throws {
        let sr = 48_000
        let totalRef = Int(3.0 * Double(sr))
        var rngA: UInt64 = 111
        var rngB: UInt64 = 999
        func rand(_ state: inout UInt64) -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return Float(Int32(bitPattern: UInt32(truncatingIfNeeded: state >> 32))) / Float(Int32.max)
        }

        // Construct a distinct 3-burst rhythmic amplitude envelope modulating two independent noise carriers.
        func envelope(at t: Double) -> Float {
            let b1 = (t >= 0.40 && t < 0.55) ? Float(1.0) : 0
            let b2 = (t >= 0.90 && t < 1.15) ? Float(0.85) : 0
            let b3 = (t >= 1.65 && t < 1.80) ? Float(1.0) : 0
            let b4 = (t >= 2.10 && t < 2.35) ? Float(0.90) : 0
            return 0.02 + b1 + b2 + b3 + b4
        }

        var ref = [Float](repeating: 0, count: totalRef)
        for i in 0..<totalRef {
            ref[i] = envelope(at: Double(i) / Double(sr)) * rand(&rngA) * 0.5
        }

        let shiftSec = 0.500 // +15 frames @ 30fps
        let targetCount = Int(2.2 * Double(sr))
        var target = [Float](repeating: 0, count: targetCount)
        for i in 0..<targetCount {
            let tRef = Double(i) / Double(sr) + shiftSec
            target[i] = envelope(at: tRef) * rand(&rngB) * 0.5
        }

        let result = try #require(
            AudioCrossCorrelator.correlate(reference: ref, target: target, sampleRate: sr)
        )
        #expect(result.strategy == .energyEnvelope)
        // Within half a frame at 30fps (~16.7ms).
        #expect(abs(result.lagSeconds - shiftSec) < 0.012, "Expected ~+0.500s via envelope fallback, got \(result.lagSeconds)s")
        #expect(result.confidence > 0.70)
    }
}
