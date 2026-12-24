import Foundation
import Testing
#if canImport(AVFoundation)
@preconcurrency import AVFoundation
#endif
#if canImport(CoreMedia)
import CoreMedia
#endif
#if canImport(CoreVideo)
import CoreVideo
#endif
@testable import StageCamKit

#if canImport(AVFoundation) && canImport(CoreMedia)
private enum AndroidHandoffFixtureFactory {
    static func makeTempDir(prefix: String = "stagecam-android-handoff") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Writes a headless-CI-safe uncompressed `32BGRA` + 48 kHz LPCM `.mov` fixture with
    /// zero VideoToolbox encoder dependencies.
    static func writeUncompressedBGRAFixture(
        to url: URL,
        frameCount: Int = 30,
        fps: Int32 = 30,
        width: Int32 = 64,
        height: Int32 = 64,
        includeAudio: Bool = true
    ) async throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        let extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
            kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
        ]
        var videoDesc: CMVideoFormatDescription?
        let vStatus = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCVPixelFormatType_32BGRA,
            width: width,
            height: height,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &videoDesc
        )
        guard vStatus == noErr, let videoDesc else {
            throw NSError(domain: "AndroidHandoffFixtureFactory", code: Int(vStatus))
        }

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoDesc)
        videoInput.expectsMediaDataInRealTime = false
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if includeAudio {
            let aSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
            aIn.expectsMediaDataInRealTime = false
            writer.add(aIn)
            audioInput = aIn
        }

        guard writer.startWriting() else {
            throw NSError(domain: "AndroidHandoffFixtureFactory", code: -1)
        }
        writer.startSession(atSourceTime: .zero)

        let frameDuration = CMTime(value: 1, timescale: fps)
        let bytesPerFrame = Int(width) * Int(height) * 4

        for i in 0..<frameCount {
            while !videoInput.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(1))
            }
            var pixelBytes = [UInt8](repeating: UInt8((i * 7) % 250), count: bytesPerFrame)
            let sb = try makeVideoSampleBuffer(
                bytes: &pixelBytes,
                formatDescription: videoDesc,
                pts: CMTime(value: CMTimeValue(i), timescale: fps),
                duration: frameDuration
            )
            #expect(videoInput.append(sb))
        }
        videoInput.markAsFinished()

        if let audioInput {
            let totalDurationSec = Double(frameCount) / Double(fps)
            let totalAudioFrames = max(1, Int((totalDurationSec * 48_000.0).rounded()))
            let chunkFrames = 1_600
            var asbd = AudioStreamBasicDescription(
                mSampleRate: 48_000,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 2,
                mFramesPerPacket: 1,
                mBytesPerFrame: 2,
                mChannelsPerFrame: 1,
                mBitsPerChannel: 16,
                mReserved: 0
            )
            var audioDesc: CMAudioFormatDescription?
            let aStatus = CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &audioDesc
            )
            guard aStatus == noErr, let audioDesc else {
                throw NSError(domain: "AndroidHandoffFixtureFactory.Audio", code: Int(aStatus))
            }
            var offset = 0
            while offset < totalAudioFrames {
                while !audioInput.isReadyForMoreMediaData {
                    try await Task.sleep(for: .milliseconds(1))
                }
                let count = min(chunkFrames, totalAudioFrames - offset)
                var pcm = [Int16](repeating: 0, count: count)
                for k in 0..<count {
                    let t = Double(offset + k) / 48_000.0
                    pcm[k] = Int16((sin(2.0 * Double.pi * 440.0 * t) * 8_000.0).rounded())
                }
                let sb = try makeAudioSampleBuffer(
                    samples: pcm,
                    formatDescription: audioDesc,
                    pts: CMTime(value: CMTimeValue(offset), timescale: 48_000)
                )
                #expect(audioInput.append(sb))
                offset += count
            }
            audioInput.markAsFinished()
        }

        await writer.finishWriting()
        #expect(writer.status == .completed)
    }

    static func countReadableVideoFrames(at url: URL) async throws -> Int {
        let asset = AVURLAsset(url: url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let vTrack = videoTracks.first else { return 0 }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: vTrack, outputSettings: nil)
        guard reader.canAdd(output) else { return 0 }
        reader.add(output)
        guard reader.startReading() else { return 0 }
        defer { reader.cancelReading() }
        var total = 0
        while let sb = output.copyNextSampleBuffer() {
            if CMSampleBufferGetDataBuffer(sb) != nil || CMSampleBufferGetImageBuffer(sb) != nil {
                total += CMSampleBufferGetNumSamples(sb)
            }
        }
        return total
    }

    private static func makeVideoSampleBuffer(
        bytes: inout [UInt8],
        formatDescription: CMFormatDescription,
        pts: CMTime,
        duration: CMTime
    ) throws -> CMSampleBuffer {
        var block: CMBlockBuffer?
        let s1 = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: bytes.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: bytes.count,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        )
        guard s1 == kCMBlockBufferNoErr, let block else {
            throw NSError(domain: "AndroidHandoffFixtureFactory.Block", code: Int(s1))
        }
        let s2 = bytes.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count)
        }
        guard s2 == kCMBlockBufferNoErr else {
            throw NSError(domain: "AndroidHandoffFixtureFactory.Copy", code: Int(s2))
        }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var size = bytes.count
        var sb: CMSampleBuffer?
        let s3 = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sb
        )
        guard s3 == noErr, let sb else {
            throw NSError(domain: "AndroidHandoffFixtureFactory.Sample", code: Int(s3))
        }
        return sb
    }

    private static func makeAudioSampleBuffer(
        samples: [Int16],
        formatDescription: CMAudioFormatDescription,
        pts: CMTime
    ) throws -> CMSampleBuffer {
        let byteCount = samples.count * MemoryLayout<Int16>.size
        var block: CMBlockBuffer?
        let s1 = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        )
        guard s1 == kCMBlockBufferNoErr, let block else {
            throw NSError(domain: "AndroidHandoffFixtureFactory.AudioBlock", code: Int(s1))
        }
        let s2 = samples.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount)
        }
        guard s2 == kCMBlockBufferNoErr else {
            throw NSError(domain: "AndroidHandoffFixtureFactory.AudioCopy", code: Int(s2))
        }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 48_000),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sb: CMSampleBuffer?
        let s3 = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleCount: samples.count,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sb
        )
        guard s3 == noErr, let sb else {
            throw NSError(domain: "AndroidHandoffFixtureFactory.AudioSample", code: Int(s3))
        }
        return sb
    }
}

@Suite("Issue #169 Android Take Editorial Handoff (StageCamKit)", .serialized)
struct AndroidTakeEditorialHandoffTests {

    @Test("Stamps single-file consolidated Android take with verified tmcd, chap, studio metadata, and untouched original")
    func stampsSingleFileConsolidatedTake() async throws {
        let dir = try AndroidHandoffFixtureFactory.makeTempDir(prefix: "android-kit-single")
        defer { try? FileManager.default.removeItem(at: dir) }

        let takeDir = dir.appendingPathComponent("take_20261224_143015_11223344", isDirectory: true)
        try FileManager.default.createDirectory(at: takeDir, withIntermediateDirectories: true)

        let rawFileName = "take_20261224_143015_11223344.mov"
        let rawFileURL = takeDir.appendingPathComponent(rawFileName)
        try await AndroidHandoffFixtureFactory.writeUncompressedBGRAFixture(to: rawFileURL, frameCount: 60, fps: 30)
        let originalBytes = try Data(contentsOf: rawFileURL)

        // 2026-12-24T14:30:15.500Z => 14:30:15:15 @ 30 fps UTC.
        let firstFrameDate = try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse("2026-12-24T14:30:15.500Z")
        let firstFrameMs = Int64((firstFrameDate.timeIntervalSince1970 * 1000.0).rounded())

        let manifestJSON = """
        {
          "schemaVersion": 2,
          "takeID": "11223344-5566-4777-8888-9999AABBCCDD",
          "createdAtUtc": "2026-12-24T14:30:15Z",
          "stoppedAtUtc": "2026-12-24T14:30:17Z",
          "videoCodec": "hevc",
          "resolution": "4K",
          "frameRate": 30,
          "fragmentIntervalSeconds": 2.0,
          "containerFormat": "mp4-consolidated",
          "primaryFile": "\(rawFileName)",
          "consolidatedFile": "\(rawFileName)",
          "consolidationStatus": "completed",
          "originalSegmentCount": 1,
          "clockOffsetMs": 14.0,
          "clockUncertaintyMs": 1.5,
          "firstVideoPtsUs": 5000000,
          "firstFrameUtcMs": \(firstFrameMs),
          "firstFrameUtc": "2026-12-24T14:30:15.500Z",
          "clockSyncStart": {
            "source": "lan_ntp",
            "offsetMs": 14.0,
            "uncertaintyMs": 1.5,
            "observedAtUtcMs": \(firstFrameMs),
            "roundTripMs": 3,
            "sampleCount": 6
          },
          "cameraOptics": {
            "lensBucket": "wide",
            "lensDisplayLabel": "1x",
            "focalLengthMm": 6.3,
            "focalLengthEquivalent35mm": 24,
            "colorStandard": "BT709"
          },
          "audioRoute": {
            "routeCategory": "usb_audio_interface",
            "deviceLabel": "Focusrite Scarlett",
            "isUsbAudioInterface": true,
            "ltcChannelDesignation": "left",
            "sampleRateHz": 48000,
            "channelCount": 1,
            "encoding": "aac-lc"
          },
          "takeIdentity": {
            "showID": "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE",
            "showTitle": "Winter Concert",
            "takeNumber": 2,
            "scene": "Act 1",
            "cameraAlias": "CAM-D",
            "cameraRole": "Balcony",
            "deviceLabel": "Galaxy S25 Ultra"
          },
          "cues": [
            {
              "id": "11111111-2222-4333-8444-555555555555",
              "label": "Overture",
              "cueType": "segment",
              "elapsedSeconds": 0.2
            },
            {
              "id": "11111111-2222-4333-8444-555555555555",
              "label": "Overture",
              "cueType": "segment",
              "elapsedSeconds": 0.2
            },
            {
              "id": "22222222-3333-4444-8555-666666666666",
              "label": "Solo",
              "cueType": "highlight",
              "elapsedSeconds": 1.0
            }
          ],
          "segments": ["\(rawFileName)"]
        }
        """
        try Data(manifestJSON.utf8).write(to: takeDir.appendingPathComponent("manifest.json"))

        let outMOV = dir.appendingPathComponent("editorial_CAM_D.mov")
        let result = try await AndroidTakeEditorialHandoff.stampTake(
            takeDirectory: takeDir,
            destinationURL: outMOV,
            verifyAllCompressedSamples: true
        )

        #expect(result.resolvedMedia == .singleFile(rawFileURL))
        #expect(abs(result.stampResult.verification.destinationDurationSeconds - 2.0) < 0.1)
        #expect(try await AndroidHandoffFixtureFactory.countReadableVideoFrames(at: outMOV) == 60)
        #expect(result.stampResult.verification.compressedSamplesVerifiedByteIdentical == true)
        #expect(result.stampResult.verification.timecodeTrackCount == 1)
        #expect(result.stampResult.verification.locationMetadataPresent == false)
        #expect(result.stampResult.verification.readbackChapterTitles == ["Overture", "Highlight: Solo"])
        #expect(result.relinkRecord.originalFileName == rawFileName)
        #expect(result.studioMetadata.cameraIdentifier == "CAM-D")

        let expectedTC = try QuickTimeSMPTETimecode(hours: 14, minutes: 30, seconds: 15, frames: 15, rate: .fps30)
        #expect(result.stampResult.verification.readbackStartTimecodeFrame == Int64(expectedTC.frameNumber(for: .fps30)))

        // Raw source file MUST remain byte-for-byte untouched.
        let afterBytes = try Data(contentsOf: rawFileURL)
        #expect(afterBytes == originalBytes)
    }

    @Test("Respects uncertaintyMs threshold and defers unverified/high-uncertainty clock sync to sidecar only")
    func defersTimecodeWhenUncertaintyExceedsThreshold() async throws {
        let dir = try AndroidHandoffFixtureFactory.makeTempDir(prefix: "android-kit-uncertain")
        defer { try? FileManager.default.removeItem(at: dir) }

        let takeDir = dir.appendingPathComponent("take_high_unc", isDirectory: true)
        try FileManager.default.createDirectory(at: takeDir, withIntermediateDirectories: true)

        let rawFileURL = takeDir.appendingPathComponent("clip.mov")
        try await AndroidHandoffFixtureFactory.writeUncompressedBGRAFixture(to: rawFileURL, frameCount: 30, fps: 30)

        let manifestJSON = """
        {
          "schemaVersion": 2,
          "takeID": "22334455-6677-4888-8999-AABBCCDDEEFF",
          "createdAtUtc": "2026-12-24T15:00:00Z",
          "videoCodec": "hevc",
          "resolution": "4K",
          "frameRate": 30,
          "fragmentIntervalSeconds": 2.0,
          "primaryFile": "clip.mov",
          "clockSyncStart": {
            "source": "lan_ntp",
            "offsetMs": 10.0,
            "uncertaintyMs": 85.0,
            "observedAtUtcMs": 1798124400000
          },
          "segments": ["clip.mov"]
        }
        """
        try Data(manifestJSON.utf8).write(to: takeDir.appendingPathComponent("manifest.json"))

        let outMOV = dir.appendingPathComponent("editorial_deferred.mov")
        let result = try await AndroidTakeEditorialHandoff.stampTake(
            takeDirectory: takeDir,
            destinationURL: outMOV,
            maxTimecodeUncertaintyMs: 50.0
        )

        #expect(result.stampResult.verification.timecodeTrackCount == 0)
        if case .deferredToSidecarOnly(_, let unc, _) = result.stampResult.timecodeOutcome {
            #expect(unc == 85.0)
        } else {
            Issue.record("Expected deferredToSidecarOnly, got \(result.stampResult.timecodeOutcome)")
        }
    }

    @Test("Imports legacy v1 multi-segment Android takes losslessly and rejects path traversal")
    func importsLegacyMultiSegmentTakeAndRejectsPathTraversal() async throws {
        let dir = try AndroidHandoffFixtureFactory.makeTempDir(prefix: "android-kit-legacy")
        defer { try? FileManager.default.removeItem(at: dir) }

        let takeDir = dir.appendingPathComponent("take_legacy_01", isDirectory: true)
        try FileManager.default.createDirectory(at: takeDir, withIntermediateDirectories: true)

        let seg0 = takeDir.appendingPathComponent("seg_00000.mov")
        let seg1 = takeDir.appendingPathComponent("seg_00001.mov")
        try await AndroidHandoffFixtureFactory.writeUncompressedBGRAFixture(to: seg0, frameCount: 30, fps: 30)
        try await AndroidHandoffFixtureFactory.writeUncompressedBGRAFixture(to: seg1, frameCount: 30, fps: 30)
        let orig0 = try Data(contentsOf: seg0)
        let orig1 = try Data(contentsOf: seg1)

        // Legacy v1 manifest: omits schemaVersion, primaryFile, clockSyncStart, cues.
        let legacyJSON = """
        {
          "takeID": "LEGACY-TAKE-99",
          "createdAtUtc": "2026-12-24T16:00:00Z",
          "videoCodec": "h264",
          "resolution": "1080p",
          "frameRate": 30,
          "fragmentIntervalSeconds": 2.0,
          "clockOffsetMs": 0.0,
          "clockUncertaintyMs": 2.5,
          "segments": ["seg_00000.mov", "seg_00001.mov"]
        }
        """
        try Data(legacyJSON.utf8).write(to: takeDir.appendingPathComponent("manifest.json"))

        let outMOV = dir.appendingPathComponent("legacy_editorial.mov")
        let result = try await AndroidTakeEditorialHandoff.stampTake(
            takeDirectory: takeDir,
            destinationURL: outMOV
        )

        #expect(result.resolvedMedia == .legacySegments([seg0, seg1]))
        #expect(try await AndroidHandoffFixtureFactory.countReadableVideoFrames(at: outMOV) == 60)
        #expect(abs(result.stampResult.verification.destinationDurationSeconds - 2.0) < 0.1)
        #expect(result.stampResult.verification.timecodeTrackCount == 1)

        // Both raw legacy segment files stay untouched byte-for-byte.
        #expect(try Data(contentsOf: seg0) == orig0)
        #expect(try Data(contentsOf: seg1) == orig1)

        // Path traversal in manifest.json MUST fail closed.
        let badDir = dir.appendingPathComponent("take_bad_path", isDirectory: true)
        try FileManager.default.createDirectory(at: badDir, withIntermediateDirectories: true)
        let badJSON = """
        {
          "takeID": "BAD-PATH",
          "createdAtUtc": "2026-12-24T16:00:00Z",
          "videoCodec": "hevc",
          "resolution": "4K",
          "frameRate": 30,
          "fragmentIntervalSeconds": 2.0,
          "primaryFile": "../escape.mov",
          "segments": []
        }
        """
        try Data(badJSON.utf8).write(to: badDir.appendingPathComponent("manifest.json"))
        let badManifest = try AndroidTakeEditorialHandoff.loadManifest(from: badDir)
        #expect(throws: AndroidTakeHandoffError.unsafeFileName("../escape.mov")) {
            _ = try AndroidTakeEditorialHandoff.resolveMedia(for: badManifest, in: badDir)
        }
    }
}
#endif
