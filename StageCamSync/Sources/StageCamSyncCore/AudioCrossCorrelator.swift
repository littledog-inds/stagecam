import Foundation
import Accelerate

/// Deterministic result of aligning a target audio track against a reference audio track.
public struct AudioCorrelationResult: Codable, Equatable, Sendable {
    public enum Strategy: String, Codable, Equatable, Sendable {
        case waveformFFT = "waveform_fft_ncc"
        case energyEnvelope = "energy_envelope_ncc"
    }

    /// Lag in seconds of `target` relative to `reference`:
    /// - Positive (`> 0`): `target` started AFTER `reference` (`target[t] ≈ reference[t + lagSeconds]`).
    /// - Negative (`< 0`): `target` started BEFORE `reference`.
    public let lagSeconds: Double
    /// Sub-sample lag in samples at `sampleRate`.
    public let lagSamples: Double
    public let sampleRate: Int
    /// Peak absolute normalized Pearson correlation (`0...1`).
    public let confidence: Double
    /// Signed peak Pearson correlation (`-1...1`); negative indicates inverted mic polarity.
    public let signedCorrelation: Double
    /// Peak-to-second-peak prominence ratio (`> 1.0`, higher means less ambiguous match).
    public let peakToSideLobeRatio: Double
    public let strategy: Strategy

    public init(
        lagSeconds: Double,
        lagSamples: Double,
        sampleRate: Int,
        confidence: Double,
        signedCorrelation: Double,
        peakToSideLobeRatio: Double,
        strategy: Strategy
    ) {
        self.lagSeconds = lagSeconds
        self.lagSamples = lagSamples
        self.sampleRate = sampleRate
        self.confidence = confidence
        self.signedCorrelation = signedCorrelation
        self.peakToSideLobeRatio = peakToSideLobeRatio
        self.strategy = strategy
    }
}

/// Pure-Swift + Accelerate (`vDSP`) two-stage coarse-to-fine overlap-normalized FFT cross-correlator.
///
/// Sign convention:
/// If `target` began recording `Δ` seconds AFTER `reference`, the same sound occurs earlier in
/// `target` (`target[n] ≈ reference[n + Δ*fs]`), so `lagSeconds = +Δ`.
public enum AudioCrossCorrelator {
    /// Minimum correlation confidence for waveform FFT alignment before trying energy-envelope fallback.
    public static let waveformFallbackThreshold: Double = 0.20

    /// Aligns `target` mono PCM against `reference` mono PCM at `sampleRate` Hz.
    ///
    /// - Parameters:
    ///   - reference: Reference audio samples.
    ///   - target: Target audio samples to align against `reference`.
    ///   - sampleRate: Common sample rate in Hz (e.g., `48_000`).
    ///   - maxLagSeconds: Optional symmetric search bound (`[-maxLag, +maxLag]`).
    ///   - minimumOverlapSeconds: Minimum overlapping duration required to score a lag.
    public static func correlate(
        reference: [Float],
        target: [Float],
        sampleRate: Int,
        maxLagSeconds: Double? = nil,
        minimumOverlapSeconds: Double = 0.25
    ) -> AudioCorrelationResult? {
        guard sampleRate > 0, reference.count >= 32, target.count >= 32 else { return nil }

        let minLen = min(reference.count, target.count)
        let minOverlapSamples = max(
            16,
            min(minLen / 2, Int((minimumOverlapSeconds * Double(sampleRate)).rounded()))
        )
        let maxLagSamples: Int? = maxLagSeconds.map { max(1, Int(($0 * Double(sampleRate)).rounded())) }

        let waveformResult = correlateWaveform(
            reference: reference,
            target: target,
            sampleRate: sampleRate,
            maxLagSamples: maxLagSamples,
            minOverlapSamples: minOverlapSamples
        )

        if let waveformResult, waveformResult.confidence >= waveformFallbackThreshold {
            return waveformResult
        }

        // Fallback: energy-envelope NCC handles strongly phase-scrambled or reverberant acoustic captures.
        if let envResult = correlateEnvelope(
            reference: reference,
            target: target,
            sampleRate: sampleRate,
            maxLagSamples: maxLagSamples,
            minOverlapSamples: minOverlapSamples
        ) {
            if let wf = waveformResult, wf.confidence > envResult.confidence {
                return wf
            }
            return envResult
        }

        return waveformResult
    }

    // MARK: - Stage 1 & 2 Waveform FFT NCC

    private static func correlateWaveform(
        reference: [Float],
        target: [Float],
        sampleRate: Int,
        maxLagSamples: Int?,
        minOverlapSamples: Int
    ) -> AudioCorrelationResult? {
        // Choose coarse decimation so FFT stays fast even in unoptimized Debug builds while
        // Stage 2 refines to exact native sample resolution.
        let totalSamples = reference.count + target.count
        let decimation: Int
        if totalSamples <= 32_768 {
            decimation = 1
        } else if sampleRate >= 32_000 {
            decimation = max(1, sampleRate / 4_000)
        } else {
            decimation = 4
        }

        let coarseRef = decimation == 1 ? reference : decimateBlockAverage(reference, factor: decimation)
        let coarseTgt = decimation == 1 ? target : decimateBlockAverage(target, factor: decimation)
        let coarseMinOverlap = max(16, minOverlapSamples / decimation)
        let coarseMaxLag = maxLagSamples.map { max(1, ($0 + decimation - 1) / decimation) }

        let coarsePeaks = topNormalizedFFTPeaks(
            reference: coarseRef,
            target: coarseTgt,
            maxLag: coarseMaxLag,
            minOverlap: coarseMinOverlap,
            topK: 5,
            minPeakSeparation: max(4, (sampleRate / decimation) / 25)
        )
        guard let bestCoarse = coarsePeaks.first else { return nil }

        if decimation == 1 {
            // Refine with parabolic sub-sample interpolation around exact integer lag.
            let bestLag = bestCoarse.lag
            let rMinus = exactPearsonNCC(reference: reference, target: target, lag: bestLag - 1, minOverlap: minOverlapSamples) ?? 0
            let rCenter = bestCoarse.signedCorrelation
            let rPlus = exactPearsonNCC(reference: reference, target: target, lag: bestLag + 1, minOverlap: minOverlapSamples) ?? 0
            let subOffset = parabolicOffset(yMinus: abs(rMinus), yCenter: abs(rCenter), yPlus: abs(rPlus))
            let refinedLag = Double(bestLag) + subOffset
            let secondConf = coarsePeaks.count > 1 ? coarsePeaks[1].absCorrelation : 1e-6
            let ratio = bestCoarse.absCorrelation / max(secondConf, 1e-6)
            return AudioCorrelationResult(
                lagSeconds: refinedLag / Double(sampleRate),
                lagSamples: refinedLag,
                sampleRate: sampleRate,
                confidence: bestCoarse.absCorrelation,
                signedCorrelation: rCenter,
                peakToSideLobeRatio: ratio,
                strategy: .waveformFFT
            )
        }

        // Stage 2: Exact full-rate Pearson NCC search around each top coarse candidate.
        let searchRadius = decimation * 3
        let minLen = min(reference.count, target.count)
        var bestFineLag = bestCoarse.lag * decimation
        var bestFineSigned = 0.0
        var bestFineAbs = -1.0
        var bestFineScore = -1.0
        var secondFineScore = 1e-6

        for (candidateIdx, candidate) in coarsePeaks.enumerated() {
            let center = candidate.lag * decimation
            var localBestLag = center
            var localBestSigned = 0.0
            var localBestAbs = -1.0
            var localBestScore = -1.0

            let lo = center - searchRadius
            let hi = center + searchRadius
            for lag in lo...hi {
                if let maxLagSamples, abs(lag) > maxLagSamples { continue }
                guard let (r, overlap) = exactPearsonNCCWithOverlap(
                    reference: reference,
                    target: target,
                    lag: lag,
                    minOverlap: minOverlapSamples
                ) else { continue }
                let mag = abs(r)
                let score = mag * sqrt(Double(overlap) / Double(max(1, minLen)))
                if score > localBestScore {
                    localBestScore = score
                    localBestAbs = mag
                    localBestSigned = r
                    localBestLag = lag
                }
            }

            if localBestScore > bestFineScore {
                if candidateIdx > 0 {
                    secondFineScore = max(secondFineScore, bestFineScore)
                }
                bestFineScore = localBestScore
                bestFineAbs = localBestAbs
                bestFineSigned = localBestSigned
                bestFineLag = localBestLag
            } else if localBestScore > secondFineScore {
                secondFineScore = localBestScore
            }
        }

        guard bestFineAbs >= 0 else { return nil }
        let rMinus = exactPearsonNCC(reference: reference, target: target, lag: bestFineLag - 1, minOverlap: minOverlapSamples) ?? 0
        let rPlus = exactPearsonNCC(reference: reference, target: target, lag: bestFineLag + 1, minOverlap: minOverlapSamples) ?? 0
        let subOffset = parabolicOffset(yMinus: abs(rMinus), yCenter: bestFineAbs, yPlus: abs(rPlus))
        let refinedLag = Double(bestFineLag) + subOffset

        return AudioCorrelationResult(
            lagSeconds: refinedLag / Double(sampleRate),
            lagSamples: refinedLag,
            sampleRate: sampleRate,
            confidence: bestFineAbs,
            signedCorrelation: bestFineSigned,
            peakToSideLobeRatio: bestFineScore / max(secondFineScore, 1e-6),
            strategy: .waveformFFT
        )
    }

    // MARK: - Energy-Envelope Fallback

    private static func correlateEnvelope(
        reference: [Float],
        target: [Float],
        sampleRate: Int,
        maxLagSamples: Int?,
        minOverlapSamples: Int
    ) -> AudioCorrelationResult? {
        // 5 ms RMS envelope (~200 Hz envelope rate -> 5 ms coarse resolution, well under 1 frame at 30 fps).
        let hop = max(1, sampleRate / 200)
        let refEnv = rmsEnvelope(reference, hop: hop)
        let tgtEnv = rmsEnvelope(target, hop: hop)
        guard refEnv.count >= 8, tgtEnv.count >= 8 else { return nil }

        let envMinOverlap = max(4, minOverlapSamples / hop)
        let envMaxLag = maxLagSamples.map { max(1, ($0 + hop - 1) / hop) }
        let peaks = topNormalizedFFTPeaks(
            reference: refEnv,
            target: tgtEnv,
            maxLag: envMaxLag,
            minOverlap: envMinOverlap,
            topK: 3,
            minPeakSeparation: 4
        )
        guard let best = peaks.first, best.signedCorrelation > 0 else { return nil }

        let rMinus = exactPearsonNCC(reference: refEnv, target: tgtEnv, lag: best.lag - 1, minOverlap: envMinOverlap) ?? 0
        let rPlus = exactPearsonNCC(reference: refEnv, target: tgtEnv, lag: best.lag + 1, minOverlap: envMinOverlap) ?? 0
        let sub = parabolicOffset(yMinus: max(0, rMinus), yCenter: max(0, best.signedCorrelation), yPlus: max(0, rPlus))
        let lagSamples = (Double(best.lag) + sub) * Double(hop)
        let second = peaks.count > 1 ? peaks[1].absCorrelation : 1e-6

        return AudioCorrelationResult(
            lagSeconds: lagSamples / Double(sampleRate),
            lagSamples: lagSamples,
            sampleRate: sampleRate,
            confidence: best.signedCorrelation,
            signedCorrelation: best.signedCorrelation,
            peakToSideLobeRatio: best.signedCorrelation / max(second, 1e-6),
            strategy: .energyEnvelope
        )
    }

    // MARK: - Core Accelerate FFT Overlap-Windowed Pearson NCC

    private struct PeakCandidate {
        let lag: Int
        let signedCorrelation: Double
        let selectionScore: Double
        var absCorrelation: Double { abs(signedCorrelation) }
    }

    /// Computes exact overlap-windowed Pearson cross-correlation across all valid lags in `O(N log N)`
    /// using `Accelerate` real FFT + `Double` prefix sums for overlap mean and variance.
    private static func topNormalizedFFTPeaks(
        reference: [Float],
        target: [Float],
        maxLag: Int?,
        minOverlap: Int,
        topK: Int,
        minPeakSeparation: Int
    ) -> [PeakCandidate] {
        let lenR = reference.count
        let lenT = target.count
        guard lenR >= minOverlap, lenT >= minOverlap else { return [] }

        let requiredLen = lenR + lenT - 1
        var log2n: vDSP_Length = 1
        var fftSize = 2
        while fftSize < requiredLen {
            fftSize <<= 1
            log2n += 1
        }
        // `vDSP_fft_zrip` requires `log2n >= 2` (fftSize >= 4).
        if log2n < 2 {
            log2n = 2
            fftSize = 4
        }

        guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return []
        }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        let halfN = fftSize / 2
        var refReal = [Float](repeating: 0, count: halfN)
        var refImag = [Float](repeating: 0, count: halfN)
        var tgtReal = [Float](repeating: 0, count: halfN)
        var tgtImag = [Float](repeating: 0, count: halfN)

        packRealToSplitComplex(reference, real: &refReal, imag: &refImag)
        packRealToSplitComplex(target, real: &tgtReal, imag: &tgtImag)

        var outReal = [Float](repeating: 0, count: halfN)
        var outImag = [Float](repeating: 0, count: halfN)

        refReal.withUnsafeMutableBufferPointer { rr in
            refImag.withUnsafeMutableBufferPointer { ri in
                tgtReal.withUnsafeMutableBufferPointer { tr in
                    tgtImag.withUnsafeMutableBufferPointer { ti in
                        outReal.withUnsafeMutableBufferPointer { orPtr in
                            outImag.withUnsafeMutableBufferPointer { oiPtr in
                                var rSplit = DSPSplitComplex(realp: rr.baseAddress!, imagp: ri.baseAddress!)
                                var tSplit = DSPSplitComplex(realp: tr.baseAddress!, imagp: ti.baseAddress!)
                                var oSplit = DSPSplitComplex(realp: orPtr.baseAddress!, imagp: oiPtr.baseAddress!)

                                vDSP_fft_zrip(fftSetup, &rSplit, 1, log2n, FFTDirection(kFFTDirection_Forward))
                                vDSP_fft_zrip(fftSetup, &tSplit, 1, log2n, FFTDirection(kFFTDirection_Forward))

                                // In vDSP packed real FFT format:
                                // index 0 holds DC in realp[0] and Nyquist in imagp[0].
                                oSplit.realp[0] = rSplit.realp[0] * tSplit.realp[0]
                                oSplit.imagp[0] = rSplit.imagp[0] * tSplit.imagp[0]

                                // For bins 1..<halfN: compute R * conj(T) = (rr*tr + ri*ti) + i*(ri*tr - rr*ti).
                                for k in 1..<halfN {
                                    let rRe = rSplit.realp[k]
                                    let rIm = rSplit.imagp[k]
                                    let tRe = tSplit.realp[k]
                                    let tIm = tSplit.imagp[k]
                                    oSplit.realp[k] = rRe * tRe + rIm * tIm
                                    oSplit.imagp[k] = rIm * tRe - rRe * tIm
                                }

                                vDSP_fft_zrip(fftSetup, &oSplit, 1, log2n, FFTDirection(kFFTDirection_Inverse))
                            }
                        }
                    }
                }
            }
        }

        // Unpack inverse FFT:
        // Forward `vDSP_fft_zrip` scales by 2, so R * conj(T) scales by 4;
        // Inverse `vDSP_fft_zrip` scales by `fftSize`, yielding total scale `4 * fftSize`.
        let scale = 1.0 / Double(4 * fftSize)
        var rawDot = [Double](repeating: 0, count: fftSize)
        for i in 0..<halfN {
            rawDot[2 * i] = Double(outReal[i]) * scale
            rawDot[2 * i + 1] = Double(outImag[i]) * scale
        }

        // Prefix sums for exact O(1) overlap mean and variance.
        let (prefR, prefR2) = prefixSums(reference)
        let (prefT, prefT2) = prefixSums(target)

        let minValidLag = max(-(lenT - minOverlap), maxLag.map { -$0 } ?? -(lenT - minOverlap))
        let maxValidLag = min(lenR - minOverlap, maxLag ?? (lenR - minOverlap))
        guard minValidLag <= maxValidLag else { return [] }

        let minLen = Double(max(1, min(lenR, lenT)))
        var peaks: [PeakCandidate] = []
        peaks.reserveCapacity(topK + 1)

        for lag in minValidLag...maxValidLag {
            let qStart = max(0, -lag)
            let qEnd = min(lenT, lenR - lag)
            let overlap = qEnd - qStart
            guard overlap >= minOverlap else { continue }
            let pStart = qStart + lag
            let pEnd = qEnd + lag

            let dotIndex = lag >= 0 ? lag : (fftSize + lag)
            let sumRT = rawDot[dotIndex]
            let sumR = prefR[pEnd] - prefR[pStart]
            let sumR2 = prefR2[pEnd] - prefR2[pStart]
            let sumT = prefT[qEnd] - prefT[qStart]
            let sumT2 = prefT2[qEnd] - prefT2[qStart]

            let invL = 1.0 / Double(overlap)
            let cov = sumRT - (sumR * sumT) * invL
            let varR = sumR2 - (sumR * sumR) * invL
            let varT = sumT2 - (sumT * sumT) * invL
            guard varR > 1e-10, varT > 1e-10 else { continue }

            let denom = sqrt(varR * varT)
            guard denom > 1e-10 else { continue }
            let ncc = max(-1.0, min(1.0, cov / denom))
            // Weight candidate ranking by sqrt(overlap / minLen) so tiny noisy edge overlaps
            // cannot outscore a full-overlap true alignment.
            let score = abs(ncc) * sqrt(Double(overlap) / minLen)

            if peaks.count < topK || score > (peaks.last?.selectionScore ?? 0) {
                insertCandidate(
                    PeakCandidate(lag: lag, signedCorrelation: ncc, selectionScore: score),
                    into: &peaks,
                    topK: topK,
                    minSeparation: minPeakSeparation
                )
            }
        }

        return peaks
    }

    private static func insertCandidate(
        _ candidate: PeakCandidate,
        into peaks: inout [PeakCandidate],
        topK: Int,
        minSeparation: Int
    ) {
        // If near an existing peak, replace it only if stronger; otherwise ignore.
        if let nearbyIdx = peaks.firstIndex(where: { abs($0.lag - candidate.lag) < minSeparation }) {
            if candidate.selectionScore > peaks[nearbyIdx].selectionScore {
                peaks[nearbyIdx] = candidate
                peaks.sort { $0.selectionScore > $1.selectionScore }
            }
            return
        }
        peaks.append(candidate)
        peaks.sort { $0.selectionScore > $1.selectionScore }
        if peaks.count > topK {
            peaks.removeLast()
        }
    }

    private static func exactPearsonNCC(
        reference: [Float],
        target: [Float],
        lag: Int,
        minOverlap: Int
    ) -> Double? {
        exactPearsonNCCWithOverlap(reference: reference, target: target, lag: lag, minOverlap: minOverlap)?.ncc
    }

    private static func exactPearsonNCCWithOverlap(
        reference: [Float],
        target: [Float],
        lag: Int,
        minOverlap: Int
    ) -> (ncc: Double, overlap: Int)? {
        let qStart = max(0, -lag)
        let qEnd = min(target.count, reference.count - lag)
        let overlap = qEnd - qStart
        guard overlap >= minOverlap else { return nil }
        let pStart = qStart + lag

        var sumRF: Float = 0
        var sumTF: Float = 0
        var sumR2F: Float = 0
        var sumT2F: Float = 0
        var sumRTF: Float = 0
        let count = vDSP_Length(overlap)

        reference.withUnsafeBufferPointer { rBuf in
            target.withUnsafeBufferPointer { tBuf in
                let rPtr = rBuf.baseAddress! + pStart
                let tPtr = tBuf.baseAddress! + qStart
                vDSP_sve(rPtr, 1, &sumRF, count)
                vDSP_sve(tPtr, 1, &sumTF, count)
                vDSP_svesq(rPtr, 1, &sumR2F, count)
                vDSP_svesq(tPtr, 1, &sumT2F, count)
                vDSP_dotpr(rPtr, 1, tPtr, 1, &sumRTF, count)
            }
        }

        let sumR = Double(sumRF)
        let sumT = Double(sumTF)
        let sumR2 = Double(sumR2F)
        let sumT2 = Double(sumT2F)
        let sumRT = Double(sumRTF)

        let invL = 1.0 / Double(overlap)
        let cov = sumRT - (sumR * sumT) * invL
        let varR = sumR2 - (sumR * sumR) * invL
        let varT = sumT2 - (sumT * sumT) * invL
        guard varR > 1e-10, varT > 1e-10 else { return nil }
        let ncc = max(-1.0, min(1.0, cov / sqrt(varR * varT)))
        return (ncc, overlap)
    }

    private static func parabolicOffset(yMinus: Double, yCenter: Double, yPlus: Double) -> Double {
        let denom = yMinus - 2.0 * yCenter + yPlus
        guard abs(denom) > 1e-12 else { return 0.0 }
        let delta = 0.5 * (yMinus - yPlus) / denom
        return max(-0.5, min(0.5, delta))
    }

    private static func packRealToSplitComplex(_ input: [Float], real: inout [Float], imag: inout [Float]) {
        let halfLen = input.count / 2
        for i in 0..<halfLen {
            real[i] = input[2 * i]
            imag[i] = input[2 * i + 1]
        }
        if input.count % 2 == 1 {
            real[halfLen] = input[input.count - 1]
        }
    }

    private static func prefixSums(_ values: [Float]) -> (sum: [Double], sumSq: [Double]) {
        var sum = [Double](repeating: 0, count: values.count + 1)
        var sumSq = [Double](repeating: 0, count: values.count + 1)
        var acc = 0.0
        var acc2 = 0.0
        for i in 0..<values.count {
            let v = Double(values[i])
            acc += v
            acc2 += v * v
            sum[i + 1] = acc
            sumSq[i + 1] = acc2
        }
        return (sum, sumSq)
    }

    private static func decimateBlockAverage(_ input: [Float], factor: Int) -> [Float] {
        guard factor > 1 else { return input }
        let outCount = input.count / factor
        guard outCount > 0 else { return [] }
        var out = [Float](repeating: 0, count: outCount)
        let inv = 1.0 / Float(factor)
        for i in 0..<outCount {
            var acc: Float = 0
            let base = i * factor
            for j in 0..<factor {
                acc += input[base + j]
            }
            out[i] = acc * inv
        }
        return out
    }

    private static func rmsEnvelope(_ input: [Float], hop: Int) -> [Float] {
        let count = input.count / hop
        guard count > 0 else { return [] }
        var out = [Float](repeating: 0, count: count)
        let inv = 1.0 / Double(hop)
        for i in 0..<count {
            var acc = 0.0
            let base = i * hop
            for j in 0..<hop {
                let v = Double(input[base + j])
                acc += v * v
            }
            out[i] = Float(sqrt(acc * inv))
        }
        return out
    }
}
