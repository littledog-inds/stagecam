import Foundation
import Testing
@testable import StageCamSyncCore

@Suite("Bounded Audio Buffer Cache & SyncEngine Memory Budget (#176)")
struct BoundedAudioCacheTests {
    @Test("BoundedAudioBufferCache enforces strict byte budget, LRU eviction, pinning, and oversized bypass")
    func cacheEnforcesLRUAndByteBudget() {
        // Each buffer has 250 floats = 1,000 bytes; budget holds exactly 2 buffers (2,000 bytes).
        var cache = BoundedAudioBufferCache<String>(maxBytes: 2_000)
        let a = [Float](repeating: 1.0, count: 250)
        let b = [Float](repeating: 2.0, count: 250)
        let c = [Float](repeating: 3.0, count: 250)
        let d = [Float](repeating: 4.0, count: 250)
        let oversized = [Float](repeating: 9.0, count: 600) // 2,400 bytes > 2,000

        let insertedA = cache.insert(a, for: "a")
        let insertedB = cache.insert(b, for: "b")
        #expect(insertedA)
        #expect(insertedB)
        #expect(cache.metrics.currentBytes == 2_000)
        #expect(cache.metrics.peakBytes == 2_000)
        #expect(cache.metrics.evictionCount == 0)

        // Touch "a" so "b" becomes least-recently-used.
        let hitA = cache.get("a")
        #expect(hitA?.first == 1.0)
        #expect(cache.metrics.hitCount == 1)

        // Inserting "c" must evict "b", keeping "a" and "c" within 2,000 bytes.
        let insertedC = cache.insert(c, for: "c")
        let evictedB = cache.get("b")
        #expect(insertedC)
        #expect(evictedB == nil)
        #expect(cache.metrics.evictionCount == 1)
        #expect(cache.metrics.currentBytes == 2_000)
        #expect(cache.metrics.peakBytes <= 2_000)

        // Pinning "a" while inserting "d" must evict "c" instead of "a" even though "a" is older.
        _ = cache.get("c") // Make "c" newer than "a"
        let insertedD = cache.insert(d, for: "d", pinnedKey: "a")
        let pinnedA = cache.get("a")
        let evictedC = cache.get("c")
        #expect(insertedD)
        #expect(pinnedA != nil)
        #expect(evictedC == nil)
        #expect(cache.metrics.peakBytes <= 2_000)

        // Oversized entry bypasses retention without violating peakBytes or evicting live entries.
        let insertedHuge = cache.insert(oversized, for: "huge")
        #expect(!insertedHuge)
        #expect(cache.metrics.oversizedBypassCount == 1)
        #expect(cache.metrics.currentBytes <= 2_000)
        #expect(cache.metrics.peakBytes <= 2_000)

        // removeAll clears live memory while preserving peak and eviction telemetry.
        cache.removeAll()
        #expect(cache.metrics.currentBytes == 0)
        #expect(cache.metrics.cachedEntryCount == 0)
        #expect(cache.metrics.peakBytes == 2_000)
        #expect(cache.metrics.evictionCount == 2)
    }

    @Test("SyncEngine preserves exact multicam alignment when bounded audio cache forces LRU evictions")
    func syncEnginePreservesExactAlignmentUnderTightCacheBudget() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-sync-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Create a deterministic broadband concert bed (6.0 s @ 48 kHz) and 4 camera WAVs starting
        // at staggered offsets (0.00 s, +0.40 s, +0.90 s, +1.50 s) with zero embedded timecode so
        // SyncEngine exercises Layer 3 audio cross-correlation across all 4 clips.
        // Each 4.0 s mono 48 kHz Float32 clip occupies 4 * 48,000 * 4 = 768,000 bytes (~768 KB).
        let sampleRate = 48_000
        let masterBed = makeBroadbandConcertBed(durationSeconds: 6.5, sampleRate: sampleRate)
        let clipDuration = 4.0
        let clipSpecs: [(name: String, offsetSec: Double)] = [
            ("Zoom_H4_Master.wav", 0.00),
            ("CamA_Pocket3.wav", 0.40),
            ("CamB_Action6.wav", 0.90),
            ("CamC_iPhone.wav", 1.50),
        ]

        var clipURLs: [URL] = []
        for (idx, spec) in clipSpecs.enumerated() {
            let startSample = Int((spec.offsetSec * Double(sampleRate)).rounded())
            let count = Int((clipDuration * Double(sampleRate)).rounded())
            var slice = Array(masterBed[startSample..<(startSample + count)])
            // Slight deterministic acoustic attenuation per camera angle.
            let gain: Float = 1.0 - Float(idx) * 0.12
            for i in slice.indices {
                slice[i] *= gain
            }
            let url = dir.appendingPathComponent(spec.name)
            try writePCM16Wav(samples: slice, sampleRate: sampleRate, to: url)
            clipURLs.append(url)
        }

        // Baseline run: 64 MiB cache holds all 4 clips (~3.07 MB) with zero evictions.
        let baselineConfig = SyncConfiguration(
            targetFrameRate: .fps30,
            masterAudioPreference: "Zoom_H4_Master",
            maxAudioAnalysisSeconds: 10.0,
            maxAudioCacheBytes: SyncConfiguration.defaultMaxAudioCacheBytes
        )
        let (baselinePlan, baselineMetrics) = try await SyncEngine.synchronizeWithCacheMetrics(
            clipURLs: clipURLs,
            configuration: baselineConfig
        )
        #expect(baselineMetrics.evictionCount == 0)
        #expect(baselineMetrics.currentBytes == 0)
        #expect(baselineMetrics.peakBytes > 2_000_000)

        // Tight budget run: 1,600,000 bytes (~1.6 MB -> fits at most 2 of the 4 clips simultaneously).
        let tightBudget = 1_600_000
        let tightConfig = SyncConfiguration(
            targetFrameRate: .fps30,
            masterAudioPreference: "Zoom_H4_Master",
            maxAudioAnalysisSeconds: 10.0,
            maxAudioCacheBytes: tightBudget
        )
        let (tightPlan, tightMetrics) = try await SyncEngine.synchronizeWithCacheMetrics(
            clipURLs: clipURLs,
            configuration: tightConfig
        )

        #expect(tightMetrics.maxBytes == tightBudget)
        #expect(tightMetrics.peakBytes > 0)
        #expect(tightMetrics.peakBytes <= tightBudget)
        #expect(tightMetrics.currentBytes == 0)
        #expect(tightMetrics.evictionCount > 0)

        // Ultra-tight budget run: 100,000 bytes (smaller than 1 clip -> forces oversized bypass).
        let ultraTightBudget = 100_000
        let ultraConfig = SyncConfiguration(
            targetFrameRate: .fps30,
            masterAudioPreference: "Zoom_H4_Master",
            maxAudioAnalysisSeconds: 10.0,
            maxAudioCacheBytes: ultraTightBudget
        )
        let (ultraPlan, ultraMetrics) = try await SyncEngine.synchronizeWithCacheMetrics(
            clipURLs: clipURLs,
            configuration: ultraConfig
        )

        #expect(ultraMetrics.peakBytes <= ultraTightBudget)
        #expect(ultraMetrics.currentBytes == 0)
        #expect(ultraMetrics.oversizedBypassCount > 0)

        // Verify alignment accuracy and exact SyncPlan parity across all 3 cache budgets!
        let expectedOffsetsByName: [String: Int64] = [
            "Zoom_H4_Master.wav": 0,
            "CamA_Pocket3.wav": 12,  // 0.40 s @ 30 fps
            "CamB_Action6.wav": 27,  // 0.90 s @ 30 fps
            "CamC_iPhone.wav": 45,   // 1.50 s @ 30 fps
        ]

        for plan in [baselinePlan, tightPlan, ultraPlan] {
            #expect(plan.totalDurationFrames == baselinePlan.totalDurationFrames)
            #expect(plan.angles.count == 4)
            let segments = plan.angles.flatMap(\.segments)
            for seg in segments {
                let expectedFrames = try #require(expectedOffsetsByName[seg.clip.fileName])
                #expect(seg.offsetFrames == expectedFrames)
            }
        }

        // Exact segment-for-segment equality between tight/ultra-tight and baseline plans.
        let baselineSegments = Dictionary(uniqueKeysWithValues: baselinePlan.angles.flatMap(\.segments).map { ($0.clip.fileName, $0) })
        for comparedPlan in [tightPlan, ultraPlan] {
            for seg in comparedPlan.angles.flatMap(\.segments) {
                let base = try #require(baselineSegments[seg.clip.fileName])
                #expect(seg.offsetFrames == base.offsetFrames)
                #expect(seg.method == base.method)
                #expect(abs(seg.rawOffsetSeconds - base.rawOffsetSeconds) < 1e-6)
                #expect(abs(seg.confidence - base.confidence) < 1e-6)
            }
        }
    }

    // MARK: - Deterministic Synthetic Audio Helpers

    private func makeBroadbandConcertBed(durationSeconds: Double, sampleRate: Int) -> [Float] {
        let count = Int((durationSeconds * Double(sampleRate)).rounded())
        var out = [Float](repeating: 0, count: count)
        var rng: UInt64 = 0x5EED_CAFE_1234_ABCD
        for i in 0..<count {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            let white = Float(Double(Int32(truncatingIfNeeded: rng >> 32)) / Double(Int32.max))
            let t = Double(i) / Double(sampleRate)
            // Combine non-repeating broadband noise bursts + pitched hits for sharp NCC peak.
            let burst = (sin(2.0 * .pi * 1.7 * t) > 0.25) ? Float(0.45) : Float(0.12)
            let chime = Float(0.25 * sin(2.0 * .pi * (220.0 + 90.0 * t) * t))
            out[i] = max(-0.95, min(0.95, white * burst + chime))
        }
        return out
    }

    private func writePCM16Wav(samples: [Float], sampleRate: Int, to url: URL) throws {
        var pcm = [Int16](repeating: 0, count: samples.count)
        for i in samples.indices {
            let clamped = max(-1.0, min(1.0, samples[i]))
            pcm[i] = Int16((clamped * 32_767.0).rounded())
        }
        let dataSize = UInt32(pcm.count * 2)
        let chunkSize = UInt32(36) + dataSize
        var data = Data()
        data.reserveCapacity(44 + Int(dataSize))
        data.append(contentsOf: "RIFF".utf8)
        data.appendLE(chunkSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        data.appendLE(UInt32(16))
        data.appendLE(UInt16(1))
        data.appendLE(UInt16(1))
        data.appendLE(UInt32(sampleRate))
        data.appendLE(UInt32(sampleRate * 2))
        data.appendLE(UInt16(2))
        data.appendLE(UInt16(16))
        data.append(contentsOf: "data".utf8)
        data.appendLE(dataSize)
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        try data.write(to: url, options: [.atomic])
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { self.append(contentsOf: $0) }
    }
}
