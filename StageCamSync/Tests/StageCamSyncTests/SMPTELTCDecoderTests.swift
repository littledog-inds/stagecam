import Foundation
import Testing
@testable import StageCamSyncCore

@Suite("Pure-Swift SMPTE 12M LTC Decoder")
struct SMPTELTCDecoderTests {
    @Test("Round-trip LTC chirp decode and exact sub-sample startSeconds across all 4 frame rates")
    func roundTripAllFrameRates() throws {
        for rate in LTCFrameRate.allCases {
            let startTC = try SMPTETimecode(hours: 19, minutes: 30, seconds: 10, frames: 5, frameRate: rate)
            let chirp = try LTCGenerator.generateChirp(
                startTimecode: startTC,
                frameRate: rate,
                durationSeconds: 1.0,
                sampleRate: 48_000,
                gainDBFS: -12.0
            )
            let decoded = LTCDecoder.decodeTimed(
                samples: chirp.pcmSamples,
                sampleRate: 48_000,
                frameRate: rate
            )
            #expect(decoded.count == chirp.frameCount)
            #expect(decoded.first?.timecode == startTC)
            #expect(decoded.last?.timecode == chirp.endTimecode)

            let firstOffsetErr = abs((decoded.first?.startSeconds ?? -1) - chirp.firstFrameOffsetSeconds)
            #expect(firstOffsetErr < 0.0005, "Expected sub-0.5ms bit-0 timestamp accuracy for \(rate.displayLabel), got \(firstOffsetErr)s")
        }
    }

    @Test("LTC chirp offset inside longer clip yields exact clip-start timecode")
    func offsetChirpMeasuresExactClipStart() throws {
        let rate = LTCFrameRate.fps30
        let sampleRate = 48_000
        let chirpTC = try SMPTETimecode(hours: 19, minutes: 30, seconds: 5, frames: 0, frameRate: rate)
        let chirp = try LTCGenerator.generateChirp(
            startTimecode: chirpTC,
            frameRate: rate,
            durationSeconds: 1.5,
            sampleRate: sampleRate,
            gainDBFS: -14.0
        )

        // Place chirp so bit-0 of frame 0 lands at exactly t = 1.750s (52.5 frames -> 19:30:03:07.5, wait let's use exact 1.500s = 45 frames!).
        let targetBit0Sec = 1.500
        let leadSamples = Int(((targetBit0Sec - chirp.firstFrameOffsetSeconds) * Double(sampleRate)).rounded())
        var buffer = [Float](repeating: 0, count: leadSamples)
        buffer.append(contentsOf: chirp.pcmSamples)
        buffer.append(contentsOf: [Float](repeating: 0, count: sampleRate)) // 1s trailing silence

        let measurement = try #require(
            LTCDecoder.measureSync(channels: [buffer], sampleRate: sampleRate, preferredFrameRate: rate)
        )
        // 19:30:05:00 - 1.500s (45 frames) = 19:30:03:15.
        #expect(measurement.clipStartTimecode.formatted == "19:30:03:15")
        let expectedStartSec = Double(try SMPTETimecode(hours: 19, minutes: 30, seconds: 3, frames: 15, frameRate: rate).frameIndex(for: rate)) / 30.0
        #expect(abs(measurement.clipStartSeconds - expectedStartSec) < 0.001)
        #expect(measurement.validFrameCount >= 40)
        #expect(measurement.confidence >= 0.9)
    }

    @Test("Stereo right-channel quiet inverted LTC with DC offset decodes cleanly")
    func stereoQuietInvertedWithDCOffset() throws {
        let rate = LTCFrameRate.fps2997DropFrame
        let sampleRate = 48_000
        let chirpTC = try SMPTETimecode(hours: 1, minutes: 0, seconds: 59, frames: 25, frameRate: rate)
        let chirp = try LTCGenerator.generateChirp(
            startTimecode: chirpTC,
            frameRate: rate,
            durationSeconds: 1.0,
            sampleRate: sampleRate,
            gainDBFS: -26.0
        )

        let padCount = sampleRate / 2
        let total = padCount + chirp.pcmSamples.count + padCount
        // Channel 0: low-level non-LTC ambient hum; Channel 1: inverted polarity + DC offset +0.12.
        var ch0 = [Float](repeating: 0, count: total)
        var ch1 = [Float](repeating: 0.12, count: total)
        for i in 0..<total {
            ch0[i] = 0.02 * sin(Float(i) * 2.0 * .pi * 120.0 / Float(sampleRate))
        }
        for i in 0..<chirp.pcmSamples.count {
            ch1[padCount + i] = -chirp.pcmSamples[i] + 0.12
        }

        let measurement = try #require(
            LTCDecoder.measureSync(channels: [ch0, ch1], sampleRate: sampleRate, preferredFrameRate: rate)
        )
        #expect(measurement.frameRate == rate)
        #expect(measurement.channelIndex == 1)
        #expect(measurement.validFrameCount >= 25)
        let expectedStartSec = chirpTC.secondsSinceMidnight(for: rate) - (Double(padCount) / Double(sampleRate) + chirp.firstFrameOffsetSeconds)
        #expect(abs(measurement.clipStartSeconds - expectedStartSec) < 0.002)
    }

    @Test("Opening and closing LTC chirps measure crystal drift in ppm")
    func openingAndClosingChirpDriftPPM() throws {
        let rate = LTCFrameRate.fps30
        let sampleRate = 48_000
        let startTC = try SMPTETimecode(hours: 20, minutes: 0, seconds: 0, frames: 0, frameRate: rate)
        let endChirpTC = try SMPTETimecode(hours: 20, minutes: 0, seconds: 20, frames: 0, frameRate: rate)

        let openChirp = try LTCGenerator.generateChirp(startTimecode: startTC, frameRate: rate, durationSeconds: 1.0, sampleRate: sampleRate)
        let closeChirp = try LTCGenerator.generateChirp(startTimecode: endChirpTC, frameRate: rate, durationSeconds: 1.0, sampleRate: sampleRate)

        // Simulate a camera clock running -100 ppm slow (so 20.000s of real SMPTE time occupies 19.998s of camera samples -> +100 ppm timeline/clip slope).
        let openBit0Sec = 0.500
        let closeBit0Sec = 20.498 // 19.998s later in clip time for 20.000s of SMPTE time -> slope = 20/19.998 = +100.01 ppm
        let openStartIdx = Int(((openBit0Sec - openChirp.firstFrameOffsetSeconds) * Double(sampleRate)).rounded())
        let closeStartIdx = Int(((closeBit0Sec - closeChirp.firstFrameOffsetSeconds) * Double(sampleRate)).rounded())
        let total = closeStartIdx + closeChirp.pcmSamples.count + sampleRate / 4

        var samples = [Float](repeating: 0, count: total)
        for i in 0..<openChirp.pcmSamples.count { samples[openStartIdx + i] = openChirp.pcmSamples[i] }
        for i in 0..<closeChirp.pcmSamples.count { samples[closeStartIdx + i] = closeChirp.pcmSamples[i] }

        let measurement = try #require(
            LTCDecoder.measureSync(channels: [samples], sampleRate: sampleRate, preferredFrameRate: rate)
        )
        let ppm = try #require(measurement.estimatedDriftPPM)
        #expect(abs(ppm - 100.0) < 15.0, "Expected ~+100 ppm drift estimate, got \(ppm)")
    }

    @Test("Silence and deterministic pseudo-random noise produce no false LTC locks")
    func silenceAndNoiseRejectFalseLocks() {
        let silence = [Float](repeating: 0, count: 48_000)
        #expect(LTCDecoder.measureSync(channels: [silence], sampleRate: 48_000, preferredFrameRate: .fps30) == nil)

        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        var noise = [Float](repeating: 0, count: 48_000)
        for i in 0..<noise.count {
            state = state &* 6_364_136_223_846_793_005 &+ 1
            let unit = Float(Int32(bitPattern: UInt32(truncatingIfNeeded: state >> 32))) / Float(Int32.max)
            noise[i] = unit * 0.25
        }
        #expect(LTCDecoder.measureSync(channels: [noise], sampleRate: 48_000, preferredFrameRate: .fps30) == nil)
    }

    @Test("Cadence check distinguishes 24 fps LTC chirp even when 25 fps is preferred")
    func cadenceCheckDistinguishes24vs25() throws {
        let startTC = try SMPTETimecode(hours: 12, minutes: 0, seconds: 0, frames: 0, frameRate: .fps24)
        let chirp = try LTCGenerator.generateChirp(
            startTimecode: startTC,
            frameRate: .fps24,
            durationSeconds: 1.0,
            sampleRate: 48_000
        )
        let measurement = try #require(
            LTCDecoder.measureSync(channels: [chirp.pcmSamples], sampleRate: 48_000, preferredFrameRate: .fps25)
        )
        #expect(measurement.frameRate == .fps24)
        #expect(measurement.firstDecodedFrame.timecode == startTC)
    }

    @Test("Explicit LTCFrameRate.parse rejects unsupported frame rates")
    func explicitParseRejectsUnsupportedRates() {
        #expect(LTCFrameRate.parse("24") == .fps24)
        #expect(LTCFrameRate.parse("25") == .fps25)
        #expect(LTCFrameRate.parse("29.97") == .fps2997DropFrame)
        #expect(LTCFrameRate.parse("30") == .fps30)
        #expect(LTCFrameRate.parse("999") == nil)
        #expect(LTCFrameRate.parse("60") == nil)
        #expect(LTCFrameRate.parse("-30") == nil)
    }
}
