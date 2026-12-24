import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import Testing
@testable import StageCamSyncCore

/// Serializes `AVAssetWriter` fixture creation so concurrent Swift Testing suites never stampede
/// CoreMedia muxing queues on 3-core headless CI VMs.
private actor FixtureWriterGate {
    static let shared = FixtureWriterGate()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withExclusiveAccess<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        while busy {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
        busy = true
        defer {
            busy = false
            if !waiters.isEmpty {
                waiters.removeFirst().resume()
            }
        }
        return try await operation()
    }
}

/// Deterministic macOS media fixture builder writing real QuickTime `.mov` files (uncompressed
/// 32BGRA video with zero VideoToolbox XPC dependency, 48 kHz LPCM audio, optional `tmcd` 32-bit
/// timecode track, and QuickTime metadata) and Broadcast Wave `.wav` files.
enum TestMediaFixtureFactory {
    static func makeTempDirectory(prefix: String = "stagecam-sync-tests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func writeQuickTimeMOV(
        to url: URL,
        durationSeconds: Double,
        fps: Int32 = 30,
        width: Int = 160,
        height: Int = 90,
        audioSamples: [Float]? = nil,
        audioStartOffsetSeconds: Double = 0.0,
        sampleRate: Int = 48_000,
        embeddedStartTC: SMPTETimecode? = nil,
        embeddedTCFrameRate: LTCFrameRate = .fps30,
        embeddedNativeFrameNumber: Int32? = nil,
        embeddedNativeFrameDuration: CMTime? = nil,
        embeddedNativeFrameQuanta: UInt32? = nil,
        make: String? = nil,
        model: String? = nil,
        title: String? = nil
    ) async throws {
        try await FixtureWriterGate.shared.withExclusiveAccess {
            try await writeQuickTimeMOVUnlocked(
                to: url,
                durationSeconds: durationSeconds,
                fps: fps,
                width: width,
                height: height,
                audioSamples: audioSamples,
                audioStartOffsetSeconds: audioStartOffsetSeconds,
                sampleRate: sampleRate,
                embeddedStartTC: embeddedStartTC,
                embeddedTCFrameRate: embeddedTCFrameRate,
                embeddedNativeFrameNumber: embeddedNativeFrameNumber,
                embeddedNativeFrameDuration: embeddedNativeFrameDuration,
                embeddedNativeFrameQuanta: embeddedNativeFrameQuanta,
                make: make,
                model: model,
                title: title
            )
        }
    }

    private static func writeQuickTimeMOVUnlocked(
        to url: URL,
        durationSeconds: Double,
        fps: Int32,
        width: Int,
        height: Int,
        audioSamples: [Float]?,
        audioStartOffsetSeconds: Double,
        sampleRate: Int,
        embeddedStartTC: SMPTETimecode?,
        embeddedTCFrameRate: LTCFrameRate,
        embeddedNativeFrameNumber: Int32?,
        embeddedNativeFrameDuration: CMTime?,
        embeddedNativeFrameQuanta: UInt32?,
        make: String?,
        model: String?,
        title: String?
    ) async throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        var metaItems: [AVMetadataItem] = []
        if let make {
            let item = AVMutableMetadataItem()
            item.identifier = .quickTimeMetadataMake
            item.value = make as NSString
            metaItems.append(item)
        }
        if let model {
            let item = AVMutableMetadataItem()
            item.identifier = .quickTimeMetadataModel
            item.value = model as NSString
            metaItems.append(item)
        }
        if let title {
            let item = AVMutableMetadataItem()
            item.identifier = .commonIdentifierTitle
            item.value = title as NSString
            metaItems.append(item)
        }
        writer.metadata = metaItems

        // Uncompressed 32BGRA passthrough video input (outputSettings: nil) bypasses VideoToolbox
        // and VTEncoderXPCService completely so fixtures write deterministically on headless CI VMs.
        var videoFormatDesc: CMVideoFormatDescription?
        let videoFmtStatus = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCVPixelFormatType_32BGRA,
            width: Int32(width),
            height: Int32(height),
            extensions: nil,
            formatDescriptionOut: &videoFormatDesc
        )
        guard videoFmtStatus == noErr, let videoFormatDesc else {
            throw MediaInspectorError.unreadableMedia("Failed to create CMVideoFormatDescription (\(videoFmtStatus))")
        }
        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: nil,
            sourceFormatHint: videoFormatDesc
        )
        videoInput.expectsMediaDataInRealTime = false
        writer.add(videoInput)

        // Optional 48 kHz mono 16-bit LPCM audio track.
        var audioInput: AVAssetWriterInput?
        if audioSamples != nil {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aIn.expectsMediaDataInRealTime = false
            writer.add(aIn)
            audioInput = aIn
        }

        // Optional QuickTime `tmcd` 32-bit timecode track linked to the video track.
        var tcInput: AVAssetWriterInput?
        var tcFormatDesc: CMTimeCodeFormatDescription?
        if embeddedStartTC != nil || embeddedNativeFrameNumber != nil {
            let frameDur = embeddedNativeFrameDuration ?? CMTime(
                value: embeddedTCFrameRate.frameDuration.numerator,
                timescale: CMTimeScale(embeddedTCFrameRate.frameDuration.denominator)
            )
            let quanta = embeddedNativeFrameQuanta ?? UInt32(embeddedTCFrameRate.nominalFramesPerSecond)
            let flags: UInt32 = (embeddedTCFrameRate.isDropFrame ? kCMTimeCodeFlag_DropFrame : 0) | kCMTimeCodeFlag_24HourMax
            var desc: CMTimeCodeFormatDescription?
            let status = CMTimeCodeFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                timeCodeFormatType: kCMTimeCodeFormatType_TimeCode32,
                frameDuration: frameDur,
                frameQuanta: quanta,
                flags: flags,
                extensions: nil,
                formatDescriptionOut: &desc
            )
            guard status == noErr, let createdDesc = desc else {
                throw MediaInspectorError.unreadableMedia("Failed to create CMTimeCodeFormatDescription (\(status))")
            }
            let tIn = AVAssetWriterInput(mediaType: .timecode, outputSettings: nil, sourceFormatHint: createdDesc)
            tIn.expectsMediaDataInRealTime = false
            writer.add(tIn)
            videoInput.addTrackAssociation(withTrackOf: tIn, type: AVAssetTrack.AssociationType.timecode.rawValue)
            tcInput = tIn
            tcFormatDesc = createdDesc
        }

        guard writer.startWriting() else {
            throw MediaInspectorError.unreadableMedia(writer.error?.localizedDescription ?? "startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        let totalVideoFrames = max(1, Int((durationSeconds * Double(fps)).rounded()))

        func waitUntilReady(_ input: AVAssetWriterInput, label: String) async throws {
            var spins = 0
            while !input.isReadyForMoreMediaData {
                if writer.status != .writing {
                    throw MediaInspectorError.unreadableMedia(
                        "AVAssetWriter stopped while waiting for \(label): status=\(writer.status.rawValue) error=\(String(describing: writer.error))"
                    )
                }
                spins += 1
                if spins > 2_000 {
                    throw MediaInspectorError.unreadableMedia("Timed out waiting for \(label) isReadyForMoreMediaData")
                }
                try await Task.sleep(for: .milliseconds(1))
            }
        }

        // Write embedded timecode sample at t = 0 spanning the full clip.
        if let tcInput, let tcFormatDesc, (embeddedStartTC != nil || embeddedNativeFrameNumber != nil) {
            let frameNumber = embeddedNativeFrameNumber ?? Int32(embeddedStartTC!.frameIndex(for: embeddedTCFrameRate))
            var bigEndianFrame = frameNumber.bigEndian
            var blockBuffer: CMBlockBuffer?
            let status = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: 4,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: 4,
                flags: kCMBlockBufferAssureMemoryNowFlag,
                blockBufferOut: &blockBuffer
            )
            guard status == kCMBlockBufferNoErr, let blockBuffer else {
                throw MediaInspectorError.unreadableMedia("CMBlockBuffer allocation failed (\(status))")
            }
            let replaceStatus = withUnsafeBytes(of: &bigEndianFrame) { raw in
                CMBlockBufferReplaceDataBytes(
                    with: raw.baseAddress!,
                    blockBuffer: blockBuffer,
                    offsetIntoDestination: 0,
                    dataLength: 4
                )
            }
            guard replaceStatus == kCMBlockBufferNoErr else {
                throw MediaInspectorError.unreadableMedia("CMBlockBufferReplaceDataBytes failed (\(replaceStatus))")
            }
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: Int64(totalVideoFrames), timescale: fps),
                presentationTimeStamp: .zero,
                decodeTimeStamp: .invalid
            )
            var sampleSize = 4
            var sampleBuf: CMSampleBuffer?
            let sbStatus = CMSampleBufferCreate(
                allocator: kCFAllocatorDefault,
                dataBuffer: blockBuffer,
                dataReady: true,
                makeDataReadyCallback: nil,
                refcon: nil,
                formatDescription: tcFormatDesc,
                sampleCount: 1,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: 1,
                sampleSizeArray: &sampleSize,
                sampleBufferOut: &sampleBuf
            )
            guard sbStatus == noErr, let sampleBuf else {
                throw MediaInspectorError.unreadableMedia("CMSampleBufferCreate for tmcd failed (\(sbStatus))")
            }
            try await waitUntilReady(tcInput, label: "tcInput")
            guard tcInput.append(sampleBuf) else {
                throw MediaInspectorError.unreadableMedia("tcInput.append failed: \(String(describing: writer.error))")
            }
            tcInput.markAsFinished()
        }

        // Prepare audio format description if audio is present.
        var audioFormatDesc: CMAudioFormatDescription?
        if audioSamples != nil {
            var asbd = AudioStreamBasicDescription(
                mSampleRate: Double(sampleRate),
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                mBytesPerPacket: 2,
                mFramesPerPacket: 1,
                mBytesPerFrame: 2,
                mChannelsPerFrame: 1,
                mBitsPerChannel: 16,
                mReserved: 0
            )
            let descStatus = CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &audioFormatDesc
            )
            guard descStatus == noErr, audioFormatDesc != nil else {
                throw MediaInspectorError.unreadableMedia("CMAudioFormatDescriptionCreate failed (\(descStatus))")
            }
        }

        // Interleave video frames and audio chunks in presentation-time order so AVAssetWriter
        // never stalls waiting for a lagging track.
        let chunkFrames = 4_096
        var videoIdx = 0
        var audioOffset = 0
        let totalAudioSamples = audioSamples?.count ?? 0
        var videoFinished = false
        var audioFinished = (audioInput == nil || totalAudioSamples == 0)
        if audioFinished, let audioInput {
            audioInput.markAsFinished()
        }

        var idleSpins = 0
        while !videoFinished || !audioFinished {
            if writer.status != .writing {
                throw MediaInspectorError.unreadableMedia(
                    "AVAssetWriter failed mid-write: status=\(writer.status.rawValue) error=\(String(describing: writer.error))"
                )
            }

            let videoTime = videoFinished ? Double.infinity : Double(videoIdx) / Double(fps)
            let audioTime = audioFinished ? Double.infinity : (audioStartOffsetSeconds + Double(audioOffset) / Double(sampleRate))
            let videoReady = !videoFinished && videoInput.isReadyForMoreMediaData
            let audioReady = !audioFinished && (audioInput?.isReadyForMoreMediaData ?? false)

            if videoReady && (!audioReady || videoTime <= audioTime) {
                idleSpins = 0
                var pixelBuffer: CVPixelBuffer?
                let pbStatus = CVPixelBufferCreate(
                    kCFAllocatorDefault,
                    width,
                    height,
                    kCVPixelFormatType_32BGRA,
                    nil,
                    &pixelBuffer
                )
                guard pbStatus == kCVReturnSuccess, let pb = pixelBuffer else {
                    throw MediaInspectorError.unreadableMedia("Failed to create CVPixelBuffer (\(pbStatus))")
                }
                CVPixelBufferLockBaseAddress(pb, [])
                if let base = CVPixelBufferGetBaseAddress(pb) {
                    let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
                    memset(base, Int32((videoIdx * 7) % 255), bytesPerRow * height)
                }
                CVPixelBufferUnlockBaseAddress(pb, [])
                var frameFormatDesc: CMVideoFormatDescription?
                let fdStatus = CMVideoFormatDescriptionCreateForImageBuffer(
                    allocator: kCFAllocatorDefault,
                    imageBuffer: pb,
                    formatDescriptionOut: &frameFormatDesc
                )
                guard fdStatus == noErr, let frameFormatDesc else {
                    throw MediaInspectorError.unreadableMedia("CMVideoFormatDescriptionCreateForImageBuffer failed (\(fdStatus))")
                }
                var timing = CMSampleTimingInfo(
                    duration: CMTime(value: 1, timescale: fps),
                    presentationTimeStamp: CMTime(value: Int64(videoIdx), timescale: fps),
                    decodeTimeStamp: .invalid
                )
                var videoSampleBuffer: CMSampleBuffer?
                let vsbStatus = CMSampleBufferCreateReadyWithImageBuffer(
                    allocator: kCFAllocatorDefault,
                    imageBuffer: pb,
                    formatDescription: frameFormatDesc,
                    sampleTiming: &timing,
                    sampleBufferOut: &videoSampleBuffer
                )
                guard vsbStatus == noErr, let videoSampleBuffer else {
                    throw MediaInspectorError.unreadableMedia("CMSampleBufferCreateReadyWithImageBuffer failed (\(vsbStatus))")
                }
                guard videoInput.append(videoSampleBuffer) else {
                    throw MediaInspectorError.unreadableMedia("videoInput.append failed at frame \(videoIdx): \(String(describing: writer.error))")
                }
                videoIdx += 1
                if videoIdx >= totalVideoFrames {
                    videoInput.markAsFinished()
                    videoFinished = true
                }
            } else if audioReady, let audioSamples, let audioInput, let audioFormatDesc {
                idleSpins = 0
                let count = min(chunkFrames, totalAudioSamples - audioOffset)
                var pcm16 = [Int16](repeating: 0, count: count)
                for i in 0..<count {
                    let clamped = max(-1.0 as Float, min(1.0 as Float, audioSamples[audioOffset + i]))
                    pcm16[i] = Int16((clamped * 32_767.0).rounded())
                }
                let byteLen = count * 2
                var blockBuf: CMBlockBuffer?
                let bbStatus = CMBlockBufferCreateWithMemoryBlock(
                    allocator: kCFAllocatorDefault,
                    memoryBlock: nil,
                    blockLength: byteLen,
                    blockAllocator: kCFAllocatorDefault,
                    customBlockSource: nil,
                    offsetToData: 0,
                    dataLength: byteLen,
                    flags: kCMBlockBufferAssureMemoryNowFlag,
                    blockBufferOut: &blockBuf
                )
                guard bbStatus == kCMBlockBufferNoErr, let blockBuf else {
                    throw MediaInspectorError.unreadableMedia("Audio CMBlockBuffer failed (\(bbStatus))")
                }
                let repStatus = pcm16.withUnsafeBytes { raw in
                    CMBlockBufferReplaceDataBytes(
                        with: raw.baseAddress!,
                        blockBuffer: blockBuf,
                        offsetIntoDestination: 0,
                        dataLength: byteLen
                    )
                }
                guard repStatus == kCMBlockBufferNoErr else {
                    throw MediaInspectorError.unreadableMedia("Audio CMBlockBufferReplaceDataBytes failed (\(repStatus))")
                }
                let audioPTSOffsetSamples = Int64((audioStartOffsetSeconds * Double(sampleRate)).rounded())
                var timing = CMSampleTimingInfo(
                    duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
                    presentationTimeStamp: CMTime(value: audioPTSOffsetSamples + Int64(audioOffset), timescale: CMTimeScale(sampleRate)),
                    decodeTimeStamp: .invalid
                )
                var sampleSize = 2
                var sb: CMSampleBuffer?
                let sbStatus = CMSampleBufferCreate(
                    allocator: kCFAllocatorDefault,
                    dataBuffer: blockBuf,
                    dataReady: true,
                    makeDataReadyCallback: nil,
                    refcon: nil,
                    formatDescription: audioFormatDesc,
                    sampleCount: count,
                    sampleTimingEntryCount: 1,
                    sampleTimingArray: &timing,
                    sampleSizeEntryCount: 1,
                    sampleSizeArray: &sampleSize,
                    sampleBufferOut: &sb
                )
                guard sbStatus == noErr, let sb else {
                    throw MediaInspectorError.unreadableMedia("Audio CMSampleBufferCreate failed (\(sbStatus))")
                }
                guard audioInput.append(sb) else {
                    throw MediaInspectorError.unreadableMedia("audioInput.append failed: \(String(describing: writer.error))")
                }
                audioOffset += count
                if audioOffset >= totalAudioSamples {
                    audioInput.markAsFinished()
                    audioFinished = true
                }
            } else {
                idleSpins += 1
                if idleSpins > 3_000 {
                    throw MediaInspectorError.unreadableMedia("Timed out waiting for AVAssetWriter inputs (videoFinished=\(videoFinished), audioFinished=\(audioFinished))")
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        await writer.finishWriting()
        if writer.status == .failed {
            throw MediaInspectorError.unreadableMedia("finishWriting failed: \(String(describing: writer.error))")
        }
    }

    static func makeBroadbandSoundtrack(durationSeconds: Double, sampleRate: Int) -> [Float] {
        let count = Int((durationSeconds * Double(sampleRate)).rounded())
        var out = [Float](repeating: 0, count: count)
        var rng: UInt64 = 0x5A17_9921_ABCD_EF01
        for i in 0..<count {
            let t = Double(i) / Double(sampleRate)
            rng = rng &* 6_364_136_223_846_793_005 &+ 1
            let n = Float(Int32(bitPattern: UInt32(truncatingIfNeeded: rng >> 32))) / Float(Int32.max)
            var v: Float = n * 0.03
            // Distinct acoustic bursts at 2.2s, 2.9s, 3.6s (well after opening LTC chirp).
            if t >= 2.2 && t <= 2.6 {
                let u = t - 2.2
                v += 0.45 * Float(sin(2.0 * Double.pi * (440.0 * u + 1_600.0 * u * u)))
            }
            if t >= 2.9 && t <= 3.3 {
                let u = t - 2.9
                v += 0.40 * Float(sin(2.0 * Double.pi * (1_900.0 * u - 1_100.0 * u * u))) + 0.15 * n
            }
            if t >= 3.6 && t <= 4.1 {
                let u = t - 3.6
                v += 0.42 * Float(sin(2.0 * Double.pi * (620.0 * u + 900.0 * u * u)))
            }
            out[i] = v
        }
        return out
    }
}

@Suite("Multi-Vendor MediaInspector and SyncEngine", .serialized)
struct MediaInspectorAndSyncEngineTests {
    @Test("End-to-end 4-vendor hybrid sync across embedded tmcd, BWF bext, LTC chirp, and audio cross-correlation")
    func fourVendorHybridSyncAccuracy() async throws {
        let dir = try TestMediaFixtureFactory.makeTempDirectory(prefix: "hybrid-sync")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sr = 48_000
        let rate = LTCFrameRate.fps30

        // Common timeline origin: 19:29:59:00 (t = 0.0s on our master acoustic clock).
        // 1. Zoom H4essential (`ZOOM0001.WAV`): starts at 19:29:59:00 (0f), duration 5.5s, BWF `bext` TC.
        // 2. DJI Pocket 4 Pro (`DJI_0001.MOV`): starts at 19:30:00:00 (+30f), duration 4.5s, embedded QT `tmcd` + soundtrack.
        // 3. Insta360 GO 3S (`PRO_VID_GO3S.MOV`): starts at 19:30:00:15 (+45f), duration 4.0s, NO `tmcd`, LTC chirp at 19:30:01:00.
        // 4. Insta360 X6 (`X6_Stage.MOV`): starts at 19:30:01:00 (+60f), duration 3.5s, NO `tmcd`, NO LTC, aligned via Layer 3 audio NCC!
        // 5. Apple iPhone 18 Pro Max (`IMG_0042.MOV`): starts at 19:30:02:00 (+90f), duration 3.0s, embedded QT `tmcd`.
        let masterSound = TestMediaFixtureFactory.makeBroadbandSoundtrack(durationSeconds: 6.0, sampleRate: sr)

        // Generate an LTC chirp encoding 19:30:01:00 (which occurs at master t = 2.000s).
        let ltcTC = try SMPTETimecode(hours: 19, minutes: 30, seconds: 1, frames: 0, frameRate: rate)
        let ltcChirp = try LTCGenerator.generateChirp(
            startTimecode: ltcTC,
            frameRate: rate,
            durationSeconds: 1.0,
            sampleRate: sr,
            gainDBFS: -12.0
        )

        // 1. Zoom H4essential WAV with BWF `bext` TimeReference = 19:29:59:00 in 48 kHz samples.
        let zoomTC = try SMPTETimecode(hours: 19, minutes: 29, seconds: 59, frames: 0, frameRate: rate)
        let zoomTimeRefSamples = UInt64(zoomTC.secondsSinceMidnight(for: rate) * Double(sr))
        let zoomAudio = Array(masterSound[0..<Int(5.5 * Double(sr))])
        let zoomWAV = LTCGenerator.encodePCM16WAV(
            channels: [zoomAudio, zoomAudio],
            sampleRate: sr,
            bwfTimeReferenceSamples: zoomTimeRefSamples,
            bwfOriginator: "ZOOM H4essential"
        )
        let zoomURL = dir.appendingPathComponent("ZOOM0001.WAV")
        try zoomWAV.write(to: zoomURL)

        // 2. DJI Pocket 4 Pro MOV with embedded `tmcd` = 19:30:00:00 (+30f after Zoom) and soundtrack starting at master t = 1.0s.
        let djiURL = dir.appendingPathComponent("DJI_0001.MOV")
        let djiAudio = Array(masterSound[Int(1.0 * Double(sr))..<Int(5.5 * Double(sr))])
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: djiURL,
            durationSeconds: 4.5,
            fps: 30,
            audioSamples: djiAudio,
            sampleRate: sr,
            embeddedStartTC: try SMPTETimecode(hours: 19, minutes: 30, seconds: 0, frames: 0, frameRate: rate),
            embeddedTCFrameRate: rate,
            make: "DJI",
            model: "Osmo Pocket 4 Pro"
        )

        // 3. Insta360 GO 3S MOV (NO tmcd) starting at 19:30:00:15 (+45f after Zoom).
        //    LTC chirp (19:30:01:00) bit-0 lands at t = 0.500s inside this clip!
        let go3sURL = dir.appendingPathComponent("PRO_VID_GO3S.MOV")
        var go3sAudio = [Float](repeating: 0, count: Int(4.0 * Double(sr)))
        let chirpInsertIdx = Int(((0.500 - ltcChirp.firstFrameOffsetSeconds) * Double(sr)).rounded())
        for i in 0..<ltcChirp.pcmSamples.count where (chirpInsertIdx + i) < go3sAudio.count {
            go3sAudio[chirpInsertIdx + i] = ltcChirp.pcmSamples[i]
        }
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: go3sURL,
            durationSeconds: 4.0,
            fps: 30,
            audioSamples: go3sAudio,
            sampleRate: sr,
            embeddedStartTC: nil,
            make: "Insta360",
            model: "Insta360 GO 3S"
        )

        // 4. Insta360 X6 MOV (NO tmcd, NO LTC) starting at 19:30:01:00 (+60f after Zoom),
        //    carrying master soundtrack slice starting at master t = 2.0s!
        let x6URL = dir.appendingPathComponent("X6_Stage.MOV")
        let x6Audio = Array(masterSound[Int(2.0 * Double(sr))..<Int(5.5 * Double(sr))])
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: x6URL,
            durationSeconds: 3.5,
            fps: 30,
            audioSamples: x6Audio,
            sampleRate: sr,
            embeddedStartTC: nil,
            make: "Insta360",
            model: "Insta360 X6"
        )

        // 5. Apple iPhone 18 Pro Max MOV with embedded `tmcd` = 19:30:02:00 (+90f after Zoom).
        let iphoneURL = dir.appendingPathComponent("IMG_0042.MOV")
        let iphoneAudio = Array(masterSound[Int(3.0 * Double(sr))..<Int(6.0 * Double(sr))])
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: iphoneURL,
            durationSeconds: 3.0,
            fps: 30,
            audioSamples: iphoneAudio,
            sampleRate: sr,
            embeddedStartTC: try SMPTETimecode(hours: 19, minutes: 30, seconds: 2, frames: 0, frameRate: rate),
            embeddedTCFrameRate: rate,
            make: "Apple",
            model: "iPhone 18 Pro Max"
        )

        // Build StageCam `show-take.json` matching the cameras + live tapped cue markers.
        let takeStart = ISO8601DateFormatter().date(from: "2026-12-22T19:30:00Z")!
        let sidecar = ShowTakeSidecar(
            showTitle: "Winter Recital",
            startedAtUTC: takeStart,
            stoppedAtUTC: takeStart.addingTimeInterval(5.0),
            locationTaggingEnabled: true,
            startLocation: LocationSample(timestampUTC: takeStart, latitude: 37.33182, longitude: -122.03118),
            cameras: [
                TakeCameraRecord(
                    cameraID: UUID(),
                    nickname: "Pocket 4 Pro",
                    role: "Close-up",
                    modelName: "DJI Osmo Pocket 4 Pro",
                    frameRate: 30.0,
                    timecodeAtStart: "19:30:00:00",
                    startedAtUTC: takeStart,
                    confirmedStart: true
                ),
                TakeCameraRecord(
                    cameraID: UUID(),
                    nickname: "GO 3S",
                    role: "Piano Cam",
                    modelName: "Insta360 GO 3S",
                    frameRate: 30.0,
                    confirmedStart: true
                ),
                TakeCameraRecord(
                    cameraID: UUID(),
                    nickname: "iPhone 18 Pro Max",
                    role: "Handheld",
                    modelName: "iPhone 18 Pro Max",
                    frameRate: 30.0,
                    timecodeAtStart: "19:30:02:00",
                    startedAtUTC: takeStart.addingTimeInterval(2.0),
                    confirmedStart: true
                ),
            ],
            markers: [
                ShowCueMarker(timestampUTC: takeStart.addingTimeInterval(1.0), elapsedSeconds: 1.0, label: "Piece 1 — Nocturne", note: "Opening chord"),
                ShowCueMarker(timestampUTC: takeStart.addingTimeInterval(3.5), elapsedSeconds: 3.5, label: "Bows"),
            ]
        )

        let plan = try await SyncEngine.synchronize(
            clipURLs: [dir],
            takeSidecar: sidecar
        )

        #expect(plan.frameRate == .fps30)
        #expect(plan.timelineStartTimecode.formatted == "19:29:59:00")
        #expect(plan.angles.count == 5)

        func segment(named fileName: String) throws -> SyncedClipSegment {
            let seg = plan.angles.flatMap(\.segments).first { $0.clip.fileName == fileName }
            return try #require(seg, "Missing segment for \(fileName)")
        }

        let zoomSeg = try segment(named: "ZOOM0001.WAV")
        let djiSeg = try segment(named: "DJI_0001.MOV")
        let go3sSeg = try segment(named: "PRO_VID_GO3S.MOV")
        let x6Seg = try segment(named: "X6_Stage.MOV")
        let iphoneSeg = try segment(named: "IMG_0042.MOV")

        // Verify vendor classification across all 4 vendors.
        #expect(zoomSeg.clip.vendor == .zoom)
        #expect(djiSeg.clip.vendor == .dji)
        #expect(go3sSeg.clip.vendor == .insta360)
        #expect(x6Seg.clip.vendor == .insta360)
        #expect(iphoneSeg.clip.vendor == .apple)

        // Verify exact sync layer used for each clip.
        #expect(zoomSeg.method == .broadcastWaveTimecode)
        #expect(djiSeg.method == .embeddedTimecode)
        #expect(go3sSeg.method == .ltcAudioChirp)
        #expect(x6Seg.method == .audioCrossCorrelation)
        #expect(iphoneSeg.method == .embeddedTimecode)

        // Verify EXACT 0-frame-error offsets on the unified multicam timeline!
        #expect(zoomSeg.offsetFrames == 0)
        #expect(djiSeg.offsetFrames == 30)
        #expect(go3sSeg.offsetFrames == 45)
        #expect(x6Seg.offsetFrames == 60)
        #expect(iphoneSeg.offsetFrames == 90)

        // Verify camera angle labels from `show-take.json`.
        #expect(djiSeg.angleName == "Close-up — Pocket 4 Pro")
        #expect(go3sSeg.angleName == "Piano Cam — GO 3S")
        #expect(iphoneSeg.angleName == "Handheld — iPhone 18 Pro Max")

        // Master audio automatically routes to Zoom recorder angle.
        #expect(plan.primaryAudioAngleID == zoomSeg.angleID)
        #expect(plan.primaryVideoAngleID != zoomSeg.angleID)

        // Cue markers projected onto unified timeline (take started at 19:30:00:00 = +30f after Zoom 19:29:59:00):
        // Marker 1 (+1.0s after take start) -> 30 + 30 = 60f; Marker 2 (+3.5s) -> 30 + 105 = 135f.
        #expect(plan.markers.count == 2)
        #expect(plan.markers[0].label == "Piece 1 — Nocturne")
        #expect(plan.markers[0].offsetFrames == 60)
        #expect(plan.markers[1].label == "Bows")
        #expect(plan.markers[1].offsetFrames == 135)
    }

    @Test("Outlier unjammed 00:00:00:00 embedded timecode automatically falls back to audio cross-correlation")
    func outlierEmbeddedTimecodeFallback() async throws {
        let dir = try TestMediaFixtureFactory.makeTempDirectory(prefix: "outlier-tc")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sr = 48_000
        let rate = LTCFrameRate.fps30
        let sound = TestMediaFixtureFactory.makeBroadbandSoundtrack(durationSeconds: 5.0, sampleRate: sr)

        // Camera A & B are properly jammed to time-of-day 19:30:00:00 and 19:30:00:15.
        let camA = dir.appendingPathComponent("DJI_A.MOV")
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: camA,
            durationSeconds: 4.5,
            fps: 30,
            audioSamples: Array(sound[0..<Int(4.5 * Double(sr))]),
            sampleRate: sr,
            embeddedStartTC: try SMPTETimecode(hours: 19, minutes: 30, seconds: 0, frames: 0, frameRate: rate)
        )
        let camB = dir.appendingPathComponent("DJI_B.MOV")
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: camB,
            durationSeconds: 4.0,
            fps: 30,
            audioSamples: Array(sound[Int(0.5 * Double(sr))..<Int(4.5 * Double(sr))]),
            sampleRate: sr,
            embeddedStartTC: try SMPTETimecode(hours: 19, minutes: 30, seconds: 0, frames: 15, frameRate: rate)
        )

        // Camera C was left unjammed at 00:00:00:00, but actually started +1.000s (+30f) after Camera A!
        let camC = dir.appendingPathComponent("IMG_Unjammed.MOV")
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: camC,
            durationSeconds: 3.5,
            fps: 30,
            audioSamples: Array(sound[Int(1.0 * Double(sr))..<Int(4.5 * Double(sr))]),
            sampleRate: sr,
            embeddedStartTC: try SMPTETimecode(hours: 0, minutes: 0, seconds: 0, frames: 0, frameRate: rate)
        )

        let plan = try await SyncEngine.synchronize(clipURLs: [camA, camB, camC])
        let segC = try #require(plan.angles.flatMap(\.segments).first { $0.clip.fileName == "IMG_Unjammed.MOV" })
        #expect(segC.method == .audioCrossCorrelation)
        #expect(segC.offsetFrames == 30)
        #expect(!plan.warnings.isEmpty)
    }

    @Test("Split-file sequential segments for the same camera group onto a single mc-angle")
    func splitFileAngleGrouping() async throws {
        let dir = try TestMediaFixtureFactory.makeTempDirectory(prefix: "split-files")
        defer { try? FileManager.default.removeItem(at: dir) }

        let rate = LTCFrameRate.fps30
        let part1 = dir.appendingPathComponent("DJI_Pocket3_001.MOV")
        let part2 = dir.appendingPathComponent("DJI_Pocket3_002.MOV")

        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: part1,
            durationSeconds: 2.0,
            fps: 30,
            embeddedStartTC: try SMPTETimecode(hours: 19, minutes: 30, seconds: 0, frames: 0, frameRate: rate)
        )
        // Part 2 begins 1 second after part 1 ends (testing explicit <gap> insertion inside the same <mc-angle>).
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: part2,
            durationSeconds: 2.0,
            fps: 30,
            embeddedStartTC: try SMPTETimecode(hours: 19, minutes: 30, seconds: 3, frames: 0, frameRate: rate)
        )

        let config = SyncConfiguration(
            angleNameOverrides: [
                "DJI_Pocket3_001.MOV": "Wide — Pocket 3",
                "DJI_Pocket3_002.MOV": "Wide — Pocket 3",
            ]
        )
        let plan = try await SyncEngine.synchronize(clipURLs: [part1, part2], configuration: config)
        let angle = try #require(plan.angles.first)
        #expect(plan.angles.count == 1, "Angles: \(plan.angles.map { "\($0.name): \($0.segments.map { "\($0.clip.fileName)@\($0.offsetFrames)f/\($0.durationFrames)f/\($0.method.rawValue)" })" })")
        try #require(angle.segments.count == 2)
        #expect(angle.segments[0].offsetFrames == 0)
        #expect(angle.segments[1].offsetFrames == 90)

        let xml = FCPXMLMulticamExporter.render(plan)
        try FCPXMLValidator.validate(xml)
        #expect(xml.contains(#"<gap name="Gap" offset="2s" duration="1s" start="0s"/>"#))
    }

    @Test("Preserves delayed audio PTS, 60 fps tmcd & FCPXML asset format, and BWF non-voting FPS")
    func delayedAudioPTSAnd60fpsTMCDAndBWF() async throws {
        let dir = try TestMediaFixtureFactory.makeTempDirectory(prefix: "pts-60fps-bwf")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sr = 48_000
        let ltcTC = try SMPTETimecode(hours: 1, minutes: 0, seconds: 1, frames: 0, frameRate: .fps30)
        let ltcChirp = try LTCGenerator.generateChirp(
            startTimecode: ltcTC,
            frameRate: .fps30,
            durationSeconds: 1.0,
            sampleRate: sr
        )

        // Clip 1: 60 fps MOV with native 60 fps tmcd = 216,000 frames (exactly 1:00:00:00 = 3600s, NOT 2 hours!).
        let cam60 = dir.appendingPathComponent("DJI_60fps.MOV")
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: cam60,
            durationSeconds: 2.0,
            fps: 60,
            audioSamples: [Float](repeating: 0, count: sr * 2),
            sampleRate: sr,
            embeddedNativeFrameNumber: 216_000,
            embeddedNativeFrameDuration: CMTime(value: 1, timescale: 60),
            embeddedNativeFrameQuanta: 60,
            make: "DJI",
            model: "Osmo Action 6"
        )

        // Clip 2: 30 fps MOV whose audio starts at PTS = +0.500s carrying the LTC chirp for 01:00:01:00.
        // Because audio begins at +0.500s - firstFrameOffset, bit-0 is at clip t = 0.500s -> clip starts at 01:00:00:15 (+15f @ 30fps)!
        let delayedClip = dir.appendingPathComponent("PRO_VID_DelayedAudio.MOV")
        let audioPTS = max(0.0, 0.500 - ltcChirp.firstFrameOffsetSeconds)
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: delayedClip,
            durationSeconds: 2.0,
            fps: 30,
            audioSamples: ltcChirp.pcmSamples,
            audioStartOffsetSeconds: audioPTS,
            sampleRate: sr,
            make: "Insta360",
            model: "Insta360 GO 3S"
        )

        let plan = try await SyncEngine.synchronize(clipURLs: [cam60, delayedClip])
        let seg60 = try #require(plan.angles.flatMap(\.segments).first { $0.clip.fileName == "DJI_60fps.MOV" })
        let segDelayed = try #require(plan.angles.flatMap(\.segments).first { $0.clip.fileName == "PRO_VID_DelayedAudio.MOV" })

        #expect(seg60.syncedStartTimecode.formatted == "01:00:00:00")
        #expect(seg60.offsetFrames == 0)
        #expect(segDelayed.method == .ltcAudioChirp)
        #expect(segDelayed.offsetFrames == 15)

        // Verify FCPXML preserves native 60 fps frameDuration="1/60s" for the 60 fps asset!
        let xml = FCPXMLMulticamExporter.render(plan)
        try FCPXMLValidator.validate(xml)
        #expect(xml.contains(#"frameDuration="1/60s""#))

        // Verify BWF WAV does NOT defeat a 25 fps video clip's inferred timeline frame rate.
        let dir25 = try TestMediaFixtureFactory.makeTempDirectory(prefix: "bwf-25fps")
        defer { try? FileManager.default.removeItem(at: dir25) }
        let cam25 = dir25.appendingPathComponent("DJI_25fps.MOV")
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: cam25,
            durationSeconds: 2.0,
            fps: 25,
            make: "DJI",
            model: "Osmo Pocket 3"
        )
        let bwf25 = dir25.appendingPathComponent("ZOOM_25.WAV")
        let wavData = LTCGenerator.encodePCM16WAV(
            channels: [[Float](repeating: 0, count: sr * 2)],
            sampleRate: sr,
            bwfTimeReferenceSamples: UInt64(3600 * sr),
            bwfOriginator: "ZOOM H4essential"
        )
        try wavData.write(to: bwf25)
        let plan25 = try await SyncEngine.synchronize(clipURLs: [cam25, bwf25])
        #expect(plan25.frameRate == .fps25)
    }

    @Test("Zero-based unjammed embedded TC promotes LTC, tied models stay unresolved, and cues anchor to matched camera UTC")
    func zeroTimecodePromotionAndTiedCamerasAndCueProjection() async throws {
        let dir = try TestMediaFixtureFactory.makeTempDirectory(prefix: "zero-tc-cues")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sr = 48_000
        let rate = LTCFrameRate.fps30
        let chirpTC = try SMPTETimecode(hours: 19, minutes: 0, seconds: 1, frames: 0, frameRate: rate)
        let chirp = try LTCGenerator.generateChirp(startTimecode: chirpTC, frameRate: rate, durationSeconds: 0.8, sampleRate: sr)

        // Two cameras BOTH left unjammed at embedded tmcd = 00:00:00:00,
        // but Cam 1 recorded chirp at t = 1.0s (start 19:00:00:00) and Cam 2 at t = 0.5s (start 19:00:00:15, +15f).
        var audio1 = [Float](repeating: 0, count: sr * 3)
        let ins1 = Int(((1.0 - chirp.firstFrameOffsetSeconds) * Double(sr)).rounded())
        for i in 0..<chirp.pcmSamples.count { audio1[ins1 + i] = chirp.pcmSamples[i] }

        var audio2 = [Float](repeating: 0, count: sr * 3)
        let ins2 = Int(((0.5 - chirp.firstFrameOffsetSeconds) * Double(sr)).rounded())
        for i in 0..<chirp.pcmSamples.count { audio2[ins2 + i] = chirp.pcmSamples[i] }

        let zeroTC = try SMPTETimecode(hours: 0, minutes: 0, seconds: 0, frames: 0, frameRate: rate)
        let c1 = dir.appendingPathComponent("DJI_0100.MOV")
        let c2 = dir.appendingPathComponent("DJI_0200.MOV")
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: c1, durationSeconds: 3.0, fps: 30, audioSamples: audio1, sampleRate: sr,
            embeddedStartTC: zeroTC, make: "DJI", model: "Osmo Pocket 3"
        )
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: c2, durationSeconds: 3.0, fps: 30, audioSamples: audio2, sampleRate: sr,
            embeddedStartTC: zeroTC, make: "DJI", model: "Osmo Pocket 3"
        )

        // Two identical-model cameras in show-take.json with generic nicknames that do not appear in filenames:
        // tie-breaking must leave clips unmatched rather than assigning both to Camera A!
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let takeStart = try #require(isoFrac.date(from: "2026-12-22T19:00:00.500Z"))
        let sidecar = ShowTakeSidecar(
            showTitle: "Zero TC Show",
            startedAtUTC: takeStart,
            cameras: [
                TakeCameraRecord(cameraID: UUID(), nickname: "Stage Left", role: "Left", modelName: "DJI Osmo Pocket 3"),
                TakeCameraRecord(cameraID: UUID(), nickname: "Stage Right", role: "Right", modelName: "DJI Osmo Pocket 3"),
            ],
            markers: [
                ShowCueMarker(timestampUTC: takeStart.addingTimeInterval(1.0), elapsedSeconds: 1.0, label: "Cue A"),
            ]
        )

        let plan = try await SyncEngine.synchronize(clipURLs: [c1, c2], takeSidecar: sidecar)
        let s1 = try #require(plan.angles.flatMap(\.segments).first { $0.clip.fileName == "DJI_0100.MOV" })
        let s2 = try #require(plan.angles.flatMap(\.segments).first { $0.clip.fileName == "DJI_0200.MOV" })
        #expect(s1.method == .ltcAudioChirp)
        #expect(s2.method == .ltcAudioChirp)
        #expect(s1.offsetFrames == 0)
        #expect(s2.offsetFrames == 15)
        // Tied models were NOT misassigned to "Left — Stage Left".
        #expect(s1.matchedCameraID == nil)
        #expect(s2.matchedCameraID == nil)

        // Now verify cue projection anchors to matched camera UTC even without `timecodeAtStart`:
        // Match c2 (offset 15f = 0.5s) as starting at `takeStart`; cue at elapsed 1.0s must land at 0.5s + 1.0s = 45f!
        let cueSidecar = ShowTakeSidecar(
            showTitle: "UTC Cue Show",
            startedAtUTC: takeStart,
            cameras: [
                TakeCameraRecord(
                    cameraID: UUID(),
                    nickname: "DJI 0200",
                    role: "Wide",
                    modelName: "DJI Osmo Pocket 3",
                    timecodeAtStart: nil,
                    startedAtUTC: takeStart,
                    confirmedStart: true
                ),
            ],
            markers: [
                ShowCueMarker(timestampUTC: takeStart.addingTimeInterval(1.0), elapsedSeconds: 1.0, label: "Matched Cue"),
            ]
        )
        let cuePlan = try await SyncEngine.synchronize(clipURLs: [c1, c2], takeSidecar: cueSidecar)
        #expect(cuePlan.markers.count == 1)
        #expect(cuePlan.markers[0].offsetFrames == 45)
    }

    @Test("Iterative waveform correlation bridges partially overlapping clips A <-> B <-> C")
    func iterativeWaveformBridge() async throws {
        let dir = try TestMediaFixtureFactory.makeTempDirectory(prefix: "audio-bridge")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sr = 48_000
        let master = TestMediaFixtureFactory.makeBroadbandSoundtrack(durationSeconds: 5.0, sampleRate: sr)

        // Clip A: [0.0s .. 2.7s] (contains Cue 1 at 2.2..2.6s)
        // Clip B: [1.8s .. 4.3s] (overlaps A on 1.8..2.7s AND overlaps C on 2.8..4.3s!)
        // Clip C: [2.8s .. 4.8s] (does NOT overlap A at all!)
        let aURL = dir.appendingPathComponent("ClipA.WAV")
        let bURL = dir.appendingPathComponent("ClipB.WAV")
        let cURL = dir.appendingPathComponent("ClipC.WAV")

        try LTCGenerator.encodePCM16WAV(samples: Array(master[0..<Int(2.7 * Double(sr))]), sampleRate: sr).write(to: aURL)
        try Data(#"{"startTimecode":"10:00:00:00","frameRate":"30"}"#.utf8).write(to: dir.appendingPathComponent("ClipA.tc.json"))
        try LTCGenerator.encodePCM16WAV(samples: Array(master[Int(1.8 * Double(sr))..<Int(4.3 * Double(sr))]), sampleRate: sr).write(to: bURL)
        try LTCGenerator.encodePCM16WAV(samples: Array(master[Int(2.8 * Double(sr))..<Int(4.8 * Double(sr))]), sampleRate: sr).write(to: cURL)

        let plan = try await SyncEngine.synchronize(clipURLs: [aURL, bURL, cURL])
        let segA = try #require(plan.angles.flatMap(\.segments).first { $0.clip.fileName == "ClipA.WAV" })
        let segB = try #require(plan.angles.flatMap(\.segments).first { $0.clip.fileName == "ClipB.WAV" })
        let segC = try #require(plan.angles.flatMap(\.segments).first { $0.clip.fileName == "ClipC.WAV" })

        #expect(segA.offsetFrames == 0)
        #expect(segB.method == .audioCrossCorrelation)
        #expect(segB.offsetFrames == 54) // 1.8s * 30fps
        #expect(segC.method == .audioCrossCorrelation)
        #expect(segC.offsetFrames == 84) // 2.8s * 30fps
    }

    @Test("Zero-based embedded TC without LTC correlates via audio waveform, and split-file cues use earliest segment")
    func zeroTimecodeAudioCorrelationAndSplitFileCueOrigin() async throws {
        let dir = try TestMediaFixtureFactory.makeTempDirectory(prefix: "zero-audio-split-cue")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sr = 48_000
        let rate = LTCFrameRate.fps30
        let sound = TestMediaFixtureFactory.makeBroadbandSoundtrack(durationSeconds: 5.0, sampleRate: sr)
        let zeroTC = try SMPTETimecode(hours: 0, minutes: 0, seconds: 0, frames: 0, frameRate: rate)

        // Two cameras BOTH left unjammed at embedded 00:00:00:00 with NO LTC, only matching audio offset by +1.0s (+30f).
        let aURL = dir.appendingPathComponent("CamA.MOV")
        let bURL = dir.appendingPathComponent("CamB.MOV")
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: aURL, durationSeconds: 4.5, fps: 30,
            audioSamples: Array(sound[0..<Int(4.5 * Double(sr))]),
            sampleRate: sr, embeddedStartTC: zeroTC
        )
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: bURL, durationSeconds: 3.5, fps: 30,
            audioSamples: Array(sound[Int(1.0 * Double(sr))..<Int(4.5 * Double(sr))]),
            sampleRate: sr, embeddedStartTC: zeroTC
        )

        let plan = try await SyncEngine.synchronize(clipURLs: [aURL, bURL])
        let segA = try #require(plan.angles.flatMap(\.segments).first { $0.clip.fileName == "CamA.MOV" })
        let segB = try #require(plan.angles.flatMap(\.segments).first { $0.clip.fileName == "CamB.MOV" })
        #expect(segA.offsetFrames == 0)
        #expect(segB.method == .audioCrossCorrelation)
        #expect(segB.offsetFrames == 30)

        // Split-file cue origin test: camera has 2 segments at 0s and 4s; cue at elapsed 1.0s must anchor to segment 1 (0s -> 30f), NOT segment 2!
        let splitDir = try TestMediaFixtureFactory.makeTempDirectory(prefix: "split-cue-origin")
        defer { try? FileManager.default.removeItem(at: splitDir) }
        let p1 = splitDir.appendingPathComponent("Pocket3_part1.MOV")
        let p2 = splitDir.appendingPathComponent("Pocket3_part2.MOV")
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: p1, durationSeconds: 2.0, fps: 30,
            embeddedStartTC: try SMPTETimecode(hours: 19, minutes: 0, seconds: 0, frames: 0, frameRate: rate)
        )
        try await TestMediaFixtureFactory.writeQuickTimeMOV(
            to: p2, durationSeconds: 2.0, fps: 30,
            embeddedStartTC: try SMPTETimecode(hours: 19, minutes: 0, seconds: 4, frames: 0, frameRate: rate)
        )
        let takeStart = ISO8601DateFormatter().date(from: "2026-12-22T19:00:00Z")!
        let sidecar = ShowTakeSidecar(
            showTitle: "Split Cue Take",
            startedAtUTC: takeStart,
            cameras: [
                TakeCameraRecord(
                    cameraID: UUID(),
                    nickname: "Pocket3",
                    role: "Wide",
                    modelName: "DJI Osmo Pocket 3",
                    frameRate: 30.0,
                    startedAtUTC: takeStart,
                    confirmedStart: true
                ),
            ],
            markers: [
                ShowCueMarker(timestampUTC: takeStart.addingTimeInterval(1.0), elapsedSeconds: 1.0, label: "Downbeat"),
            ]
        )
        let splitPlan = try await SyncEngine.synchronize(clipURLs: [p1, p2], takeSidecar: sidecar)
        #expect(splitPlan.angles.count == 1)
        #expect(splitPlan.markers.count == 1)
        #expect(splitPlan.markers[0].offsetFrames == 30)
    }
}
