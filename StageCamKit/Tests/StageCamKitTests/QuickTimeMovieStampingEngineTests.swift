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

// MARK: - Headless-CI-Safe Synthetic Media Fixture Builders (Zero VideoToolbox XPC Encoding!)

#if canImport(AVFoundation) && canImport(CoreMedia)
private enum StampingFixtureFactory {
    static func makeTempDir(prefix: String = "stagecam-qt-stamp") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Minimal valid 16x16 H.264 Baseline SPS/PPS (zero VideoToolbox encoder calls).
    static func makeH264FormatDescription(includeRec709ColorTags: Bool = true) throws -> CMVideoFormatDescription {
        let sps: [UInt8] = [0x67, 0x42, 0xC0, 0x0A, 0xDD, 0xC4]
        let pps: [UInt8] = [0x68, 0xCE, 0x38, 0x80]
        var baseDesc: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBufferPointer { spsBuf in
            pps.withUnsafeBufferPointer { ppsBuf in
                var ptrs: [UnsafePointer<UInt8>] = [spsBuf.baseAddress!, ppsBuf.baseAddress!]
                var sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: &ptrs,
                    parameterSetSizes: &sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &baseDesc
                )
            }
        }
        guard status == noErr, let baseDesc else {
            throw NSError(domain: "StampingFixtureFactory", code: Int(status))
        }
        guard includeRec709ColorTags else { return baseDesc }

        var exts = (CMFormatDescriptionGetExtensions(baseDesc) as? [CFString: Any]) ?? [:]
        exts[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_709_2
        exts[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_ITU_R_709_2
        exts[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
        let dims = CMVideoFormatDescriptionGetDimensions(baseDesc)
        var taggedDesc: CMVideoFormatDescription?
        let tagStatus = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_H264,
            width: dims.width,
            height: dims.height,
            extensions: exts as CFDictionary,
            formatDescriptionOut: &taggedDesc
        )
        return (tagStatus == noErr ? taggedDesc : nil) ?? baseDesc
    }

    /// Minimal pure-Swift HEVC Main Profile VPS/SPS/PPS (`hvc1`) format description (zero VideoToolbox encoder calls).
    static func makeHEVCFormatDescription() throws -> CMVideoFormatDescription {
        // Minimal standard 16x16 HEVC Main Profile Level 3.0 VPS, SPS, PPS NAL units.
        let vps: [UInt8] = [
            0x40, 0x01, 0x0C, 0x01, 0xFF, 0xFF, 0x01, 0x60,
            0x00, 0x00, 0x03, 0x00, 0x90, 0x00, 0x00, 0x03,
            0x00, 0x00, 0x03, 0x00, 0x5A, 0x95, 0x98, 0x09,
        ]
        let sps: [UInt8] = [
            0x42, 0x01, 0x01, 0x01, 0x60, 0x00, 0x00, 0x03,
            0x00, 0x90, 0x00, 0x00, 0x03, 0x00, 0x00, 0x03,
            0x00, 0x5A, 0xA0, 0x20, 0x80, 0x20, 0x16, 0x59,
            0x59, 0xA4, 0x93, 0x2B, 0xC0, 0x40, 0x40, 0x00,
            0x00, 0x03, 0x00, 0x40, 0x00, 0x00, 0x07, 0x82,
        ]
        let pps: [UInt8] = [
            0x44, 0x01, 0xC1, 0x73, 0xD1, 0x89,
        ]
        var desc: CMVideoFormatDescription?
        let status: OSStatus = vps.withUnsafeBufferPointer { vBuf in
            sps.withUnsafeBufferPointer { sBuf in
                pps.withUnsafeBufferPointer { pBuf in
                    var ptrs: [UnsafePointer<UInt8>] = [vBuf.baseAddress!, sBuf.baseAddress!, pBuf.baseAddress!]
                    var sizes: [Int] = [vps.count, sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 3,
                        parameterSetPointers: &ptrs,
                        parameterSetSizes: &sizes,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &desc
                    )
                }
            }
        }
        guard status == noErr, let desc else {
            throw NSError(domain: "StampingFixtureFactory.HEVC", code: Int(status))
        }
        return desc
    }

    static func makeBGRAFormatDescription(width: Int32 = 64, height: Int32 = 64) throws -> CMVideoFormatDescription {
        let extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
            kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
        ]
        var desc: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCVPixelFormatType_32BGRA,
            width: width,
            height: height,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &desc
        )
        guard status == noErr, let desc else {
            throw NSError(domain: "StampingFixtureFactory.BGRA", code: Int(status))
        }
        return desc
    }

    static func makeH264SamplePayload(seed: UInt8) -> [UInt8] {
        var bits: [UInt8] = []
        func push(_ str: String) { for c in str { bits.append(c == "1" ? 1 : 0) } }
        push("1"); push("0001000"); push("1"); push("0000"); push("1"); push("00"); push("1"); push("000011010")
        while bits.count % 8 != 0 { bits.append(0) }
        var rbsp: [UInt8] = []
        for i in stride(from: 0, to: bits.count, by: 8) {
            var b: UInt8 = 0
            for k in 0..<8 { b = (b << 1) | bits[i + k] }
            rbsp.append(b)
        }
        let safeY = max(UInt8(16), min(UInt8(235), seed))
        rbsp.append(contentsOf: repeatElement(safeY, count: 256))
        rbsp.append(contentsOf: repeatElement(UInt8(128), count: 128))
        rbsp.append(0x80)
        var nal: [UInt8] = [0x65]
        var zeros = 0
        for byte in rbsp {
            if zeros >= 2 && byte <= 0x03 { nal.append(0x03); zeros = 0 }
            nal.append(byte)
            zeros = (byte == 0) ? (zeros + 1) : 0
        }
        let len = UInt32(nal.count).bigEndian
        var avcc = withUnsafeBytes(of: len) { Array($0) }
        avcc.append(contentsOf: nal)
        return avcc
    }

    static func makeHEVCSamplePayload(seed: UInt8) -> [UInt8] {
        // Synthetic IDR_W_RADL NAL unit (nal_unit_type = 19 -> header bytes 0x26, 0x01) with deterministic body.
        var nal: [UInt8] = [0x26, 0x01, 0xAF, 0x08]
        nal.append(contentsOf: repeatElement(max(UInt8(0x10), seed), count: 64))
        nal.append(0x80)
        let len = UInt32(nal.count).bigEndian
        var hvcc = withUnsafeBytes(of: len) { Array($0) }
        hvcc.append(contentsOf: nal)
        return hvcc
    }

    static func makeSampleBuffer(
        bytes: [UInt8],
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
            throw NSError(domain: "StampingFixtureFactory.Block", code: Int(s1))
        }
        let s2 = bytes.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count)
        }
        guard s2 == kCMBlockBufferNoErr else {
            throw NSError(domain: "StampingFixtureFactory.Copy", code: Int(s2))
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
            throw NSError(domain: "StampingFixtureFactory.Sample", code: Int(s3))
        }
        return sb
    }

    enum VideoProfile {
        case h264MP4
        case h264MOV
        case hevcMP4
        case bgraMOV
    }

    static func writeFixtureClip(
        to url: URL,
        profile: VideoProfile,
        frameCount: Int = 30,
        frameDuration: CMTime = CMTime(value: 1001, timescale: 30_000),
        fragmented: Bool = false,
        preferredTransform: CGAffineTransform = .identity,
        includeAudio: Bool = true,
        includeVendorIMUTrack: Bool = false,
        nativeTimecodeFrame: Int32? = nil,
        metadata: [AVMetadataItem] = []
    ) async throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        let fileType: AVFileType = (profile == .bgraMOV || profile == .h264MOV) ? .mov : .mp4
        let writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        if fragmented {
            writer.movieFragmentInterval = CMTime(seconds: 0.5, preferredTimescale: 600)
        }
        if !metadata.isEmpty {
            writer.metadata = metadata
        }

        let videoDesc: CMVideoFormatDescription
        switch profile {
        case .h264MP4, .h264MOV:
            videoDesc = try makeH264FormatDescription()
        case .hevcMP4:
            videoDesc = try makeHEVCFormatDescription()
        case .bgraMOV:
            videoDesc = try makeBGRAFormatDescription()
        }

        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoDesc)
        vIn.expectsMediaDataInRealTime = false
        vIn.transform = preferredTransform
        writer.add(vIn)

        var aIn: AVAssetWriterInput?
        if includeAudio {
            let aSettings: [String: Any]
            if fileType == .mov {
                aSettings = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ]
            } else {
                aSettings = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitRateKey: 64_000,
                ]
            }
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            aIn = input
        }

        var metaIn: AVAssetWriterInput?
        var metaAdaptor: AVAssetWriterInputMetadataAdaptor?
        if includeVendorIMUTrack {
            let spec: [String: Any] = [
                kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String: "mdta/com.dji.gyroflow.imu",
                kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String: kCMMetadataBaseDataType_RawData as String,
            ]
            var mDesc: CMFormatDescription?
            let st = CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
                allocator: kCFAllocatorDefault,
                metadataType: kCMMetadataFormatType_Boxed,
                metadataSpecifications: [spec] as CFArray,
                formatDescriptionOut: &mDesc
            )
            if st == noErr, let mDesc {
                let input = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: mDesc)
                input.expectsMediaDataInRealTime = false
                let adaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: input)
                writer.add(input)
                metaIn = input
                metaAdaptor = adaptor
            }
        }

        var tcIn: AVAssetWriterInput?
        var tcDesc: CMTimeCodeFormatDescription?
        if nativeTimecodeFrame != nil {
            var desc: CMTimeCodeFormatDescription?
            let st = CMTimeCodeFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                timeCodeFormatType: kCMTimeCodeFormatType_TimeCode32,
                frameDuration: frameDuration,
                frameQuanta: 30,
                flags: kCMTimeCodeFlag_24HourMax,
                extensions: nil,
                formatDescriptionOut: &desc
            )
            if st == noErr, let desc {
                let input = AVAssetWriterInput(mediaType: .timecode, outputSettings: nil, sourceFormatHint: desc)
                input.expectsMediaDataInRealTime = false
                writer.add(input)
                vIn.addTrackAssociation(withTrackOf: input, type: AVAssetTrack.AssociationType.timecode.rawValue)
                tcIn = input
                tcDesc = desc
            }
        }

        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "StampingFixtureFactory.Start", code: 1)
        }
        writer.startSession(atSourceTime: .zero)

        // Prepare every track's sample buffers up front and pump all tracks concurrently via
        // `requestMediaDataWhenReady(on:)` off Swift's cooperative pool so multi-track
        // AVAssetWriter interleaving can never deadlock or spin if `writer.status != .writing`.
        final class Box<T>: @unchecked Sendable {
            let value: T
            init(_ value: T) { self.value = value }
        }
        final class LockedErr: @unchecked Sendable {
            private let lock = NSLock()
            private var err: Error?
            var error: Error? { lock.withLock { err } }
            func set(_ e: Error) { lock.withLock { if err == nil { err = e } } }
        }

        var videoSamples: [CMSampleBuffer] = []
        videoSamples.reserveCapacity(frameCount)
        for i in 0..<frameCount {
            let pts = CMTimeMultiply(frameDuration, multiplier: Int32(i))
            let payload: [UInt8]
            switch profile {
            case .h264MP4, .h264MOV:
                payload = makeH264SamplePayload(seed: UInt8(30 + (i * 5) % 180))
            case .hevcMP4:
                payload = makeHEVCSamplePayload(seed: UInt8(30 + (i * 5) % 180))
            case .bgraMOV:
                payload = [UInt8](repeating: UInt8(30 + (i * 5) % 180), count: 64 * 64 * 4)
            }
            videoSamples.append(try makeSampleBuffer(bytes: payload, formatDescription: videoDesc, pts: pts, duration: frameDuration))
        }

        var audioSample: CMSampleBuffer?
        if aIn != nil {
            let totalDurationSec = CMTimeMultiply(frameDuration, multiplier: Int32(frameCount)).seconds
            let totalAudioSamples = max(1024, Int((totalDurationSec * 48_000.0).rounded()))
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
            var aDesc: CMAudioFormatDescription?
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &aDesc
            )
            if let aDesc {
                let byteLen = totalAudioSamples * 2
                var block: CMBlockBuffer?
                CMBlockBufferCreateWithMemoryBlock(
                    allocator: kCFAllocatorDefault,
                    memoryBlock: nil,
                    blockLength: byteLen,
                    blockAllocator: kCFAllocatorDefault,
                    customBlockSource: nil,
                    offsetToData: 0,
                    dataLength: byteLen,
                    flags: kCMBlockBufferAssureMemoryNowFlag,
                    blockBufferOut: &block
                )
                if let block {
                    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000), presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
                    var sb: CMSampleBuffer?
                    CMSampleBufferCreate(
                        allocator: kCFAllocatorDefault,
                        dataBuffer: block,
                        dataReady: true,
                        makeDataReadyCallback: nil,
                        refcon: nil,
                        formatDescription: aDesc,
                        sampleCount: totalAudioSamples,
                        sampleTimingEntryCount: 1,
                        sampleTimingArray: &timing,
                        sampleSizeEntryCount: 0,
                        sampleSizeArray: nil,
                        sampleBufferOut: &sb
                    )
                    audioSample = sb
                }
            }
        }

        var metaGroup: AVTimedMetadataGroup?
        if metaAdaptor != nil, metaIn != nil {
            let item = AVMutableMetadataItem()
            item.identifier = AVMetadataIdentifier("mdta/com.dji.gyroflow.imu")
            item.dataType = kCMMetadataBaseDataType_RawData as String
            item.value = Data([0xDE, 0xAD, 0xBE, 0xEF]) as NSData
            let dur = CMTimeMultiply(frameDuration, multiplier: Int32(frameCount))
            metaGroup = AVTimedMetadataGroup(items: [item], timeRange: CMTimeRange(start: .zero, duration: dur))
        }

        var tcSample: CMSampleBuffer?
        if tcIn != nil, let tcDesc, let frameNum = nativeTimecodeFrame {
            var be = frameNum.bigEndian
            let bytes = withUnsafeBytes(of: &be) { Array($0) }
            let dur = CMTimeMultiply(frameDuration, multiplier: Int32(frameCount))
            tcSample = try makeSampleBuffer(bytes: bytes, formatDescription: tcDesc, pts: .zero, duration: dur)
        }

        final class LockedFinishers: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [@Sendable () -> Void] = []
            private var hasTriggered = false
            func add(_ fn: @escaping @Sendable () -> Void) {
                let runNow = lock.withLock { () -> Bool in
                    if hasTriggered { return true }
                    items.append(fn)
                    return false
                }
                if runNow { fn() }
            }
            func runAll() {
                let copy = lock.withLock { () -> [@Sendable () -> Void] in
                    hasTriggered = true
                    let snapshot = items
                    items.removeAll()
                    return snapshot
                }
                for fn in copy { fn() }
            }
        }

        let group = DispatchGroup()
        let writerBox = Box(writer)
        let pumpErr = LockedErr()
        let finishers = LockedFinishers()
        let abortAll: @Sendable (Error) -> Void = { err in
            pumpErr.set(err)
            finishers.runAll()
        }

        func pumpSamples(_ input: AVAssetWriterInput, samples: [CMSampleBuffer], label: String) {
            let inBox = Box(input)
            let sBox = Box(samples)
            let queue = DispatchQueue(label: "stagecam.test.fixture.\(label)", qos: .utility)
            final class State: @unchecked Sendable {
                var idx = 0
                var done = false
            }
            let st = State()
            group.enter()
            finishers.add {
                queue.async {
                    guard !st.done else { return }
                    st.done = true
                    inBox.value.markAsFinished()
                    group.leave()
                }
            }
            input.requestMediaDataWhenReady(on: queue) {
                guard !st.done else { return }
                let w = writerBox.value
                let inp = inBox.value
                let arr = sBox.value
                while inp.isReadyForMoreMediaData {
                    if w.status != .writing || pumpErr.error != nil {
                        if w.status != .writing {
                            abortAll(w.error ?? NSError(domain: "StampingFixtureFactory.Pump", code: -1))
                        }
                        st.done = true
                        inp.markAsFinished()
                        group.leave()
                        return
                    }
                    if st.idx < arr.count {
                        let ok = inp.append(arr[st.idx])
                        st.idx += 1
                        if !ok {
                            abortAll(w.error ?? NSError(domain: "StampingFixtureFactory.Append", code: -2))
                            st.done = true
                            inp.markAsFinished()
                            group.leave()
                            return
                        }
                    } else {
                        st.done = true
                        inp.markAsFinished()
                        group.leave()
                        return
                    }
                }
                if w.status != .writing && !st.done {
                    abortAll(w.error ?? NSError(domain: "StampingFixtureFactory.Pump", code: -1))
                    st.done = true
                    inp.markAsFinished()
                    group.leave()
                }
            }
        }

        pumpSamples(vIn, samples: videoSamples, label: "video")
        if let aIn {
            pumpSamples(aIn, samples: audioSample.map { [$0] } ?? [], label: "audio")
        }
        if let tcIn {
            pumpSamples(tcIn, samples: tcSample.map { [$0] } ?? [], label: "tmcd")
        }
        if let metaAdaptor, let metaIn {
            let inBox = Box(metaIn)
            let adBox = Box(metaAdaptor)
            let grpBox = Box(metaGroup)
            let queue = DispatchQueue(label: "stagecam.test.fixture.meta", qos: .utility)
            final class State: @unchecked Sendable {
                var done = false
            }
            let st = State()
            group.enter()
            finishers.add {
                queue.async {
                    guard !st.done else { return }
                    st.done = true
                    inBox.value.markAsFinished()
                    group.leave()
                }
            }
            metaIn.requestMediaDataWhenReady(on: queue) {
                guard !st.done else { return }
                let w = writerBox.value
                let inp = inBox.value
                if w.status != .writing || pumpErr.error != nil {
                    if w.status != .writing {
                        abortAll(w.error ?? NSError(domain: "StampingFixtureFactory.Meta", code: -3))
                    }
                    st.done = true
                    inp.markAsFinished()
                    group.leave()
                    return
                }
                if inp.isReadyForMoreMediaData {
                    if let g = grpBox.value {
                        _ = adBox.value.append(g)
                    }
                    st.done = true
                    inp.markAsFinished()
                    group.leave()
                }
            }
        }

        let deadlineItem = DispatchWorkItem {
            abortAll(
                writerBox.value.error
                    ?? NSError(domain: "StampingFixtureFactory.Timeout", code: -4, userInfo: [
                        NSLocalizedDescriptionKey: "Fixture AVAssetWriter stalled waiting for readiness.",
                    ])
            )
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(15), execute: deadlineItem)
        defer { deadlineItem.cancel() }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                    continuation.resume()
                }
            }
        } onCancel: {
            abortAll(CancellationError())
        }

        if let err = pumpErr.error {
            writer.cancelWriting()
            throw err
        }
        await writer.finishWriting()
        if let err = writer.error { throw err }
    }
}
#endif

// MARK: - Test Suite

@Suite("Issue #167 QuickTime .mov Stamping Engine (tmcd, chap, ProApps Studio Keys, Safety)", .serialized)
struct QuickTimeMovieStampingEngineTests {

    // MARK: 1. SMPTE Timecode Math, Fractional Rates & Midnight Rollover

    @Test("SMPTE timecode frame math handles 23.976, 25, 29.97 DF, 59.94 DF, forbidden DF labels, and midnight rollover")
    func smpteTimecodeMathAndMidnightRollover() throws {
        // 23.976 NDF
        let tc23976 = try QuickTimeSMPTETimecode(hours: 23, minutes: 59, seconds: 59, frames: 23, rate: .fps23976)
        #expect(tc23976.formatted == "23:59:59:23")
        #expect(tc23976.advancing(byFrames: 1, rate: .fps23976).formatted == "00:00:00:00")
        #expect(QuickTimeSMPTETimecode.fromFrameNumber(Int64(tc23976.frameNumber(for: .fps23976)), rate: .fps23976) == tc23976)

        // 25 NDF
        let tc25 = try QuickTimeSMPTETimecode(hours: 23, minutes: 59, seconds: 59, frames: 24, rate: .fps25)
        #expect(tc25.advancing(byFrames: 1, rate: .fps25).formatted == "00:00:00:00")

        // 29.97 DF: drops frames 00 and 01 at 00:01:00;xx, keeps 00:10:00;00
        let beforeDrop2997 = try QuickTimeSMPTETimecode(hours: 0, minutes: 0, seconds: 59, frames: 29, rate: .fps2997DropFrame)
        let afterDrop2997 = beforeDrop2997.advancing(byFrames: 1, rate: .fps2997DropFrame)
        #expect(afterDrop2997.formatted == "00:01:00;02")
        let tenthMin2997 = try QuickTimeSMPTETimecode(hours: 0, minutes: 9, seconds: 59, frames: 29, rate: .fps2997DropFrame)
        #expect(tenthMin2997.advancing(byFrames: 1, rate: .fps2997DropFrame).formatted == "00:10:00;00")
        #expect(throws: QuickTimeStampingError.self) {
            _ = try QuickTimeSMPTETimecode(hours: 0, minutes: 1, seconds: 0, frames: 0, rate: .fps2997DropFrame)
        }
        #expect(throws: QuickTimeStampingError.self) {
            _ = try QuickTimeSMPTETimecode(hours: 0, minutes: 1, seconds: 0, frames: 1, rate: .fps2997DropFrame)
        }
        let midnight2997 = try QuickTimeSMPTETimecode(hours: 23, minutes: 59, seconds: 59, frames: 29, rate: .fps2997DropFrame)
        #expect(midnight2997.frameNumber(for: .fps2997DropFrame) == Int32(QuickTimeTimecodeRate.fps2997DropFrame.framesPer24Hours - 1))
        #expect(midnight2997.advancing(byFrames: 1, rate: .fps2997DropFrame).formatted == "00:00:00;00")

        // 59.94 DF: drops frames 00, 01, 02, 03 at every non-10th minute, keeps 00:10:00;00
        let beforeDrop5994 = try QuickTimeSMPTETimecode(hours: 0, minutes: 0, seconds: 59, frames: 59, rate: .fps5994DropFrame)
        let afterDrop5994 = beforeDrop5994.advancing(byFrames: 1, rate: .fps5994DropFrame)
        #expect(afterDrop5994.formatted == "00:01:00;04")
        let tenthMin5994 = try QuickTimeSMPTETimecode(hours: 0, minutes: 9, seconds: 59, frames: 59, rate: .fps5994DropFrame)
        #expect(tenthMin5994.advancing(byFrames: 1, rate: .fps5994DropFrame).formatted == "00:10:00;00")
        for skipped in 0...3 {
            #expect(throws: QuickTimeStampingError.self) {
                _ = try QuickTimeSMPTETimecode(hours: 0, minutes: 1, seconds: 0, frames: skipped, rate: .fps5994DropFrame)
            }
        }
        let midnight5994 = try QuickTimeSMPTETimecode(hours: 23, minutes: 59, seconds: 59, frames: 59, rate: .fps5994DropFrame)
        #expect(midnight5994.frameNumber(for: .fps5994DropFrame) == Int32(QuickTimeTimecodeRate.fps5994DropFrame.framesPer24Hours - 1))
        #expect(midnight5994.advancing(byFrames: 1, rate: .fps5994DropFrame).formatted == "00:00:00;00")

        // Round-trip 1 hour mark at 29.97 DF (exact known SMPTE frame count: 107,892) and 59.94 DF (215,784)
        let oneHour2997 = try QuickTimeSMPTETimecode(hours: 1, minutes: 0, seconds: 0, frames: 0, rate: .fps2997DropFrame)
        #expect(oneHour2997.frameNumber(for: .fps2997DropFrame) == 107_892)
        #expect(QuickTimeSMPTETimecode.fromFrameNumber(107_892, rate: .fps2997DropFrame) == oneHour2997)
        let oneHour5994 = try QuickTimeSMPTETimecode(hours: 1, minutes: 0, seconds: 0, frames: 0, rate: .fps5994DropFrame)
        #expect(oneHour5994.frameNumber(for: .fps5994DropFrame) == 215_784)
        #expect(QuickTimeSMPTETimecode.fromFrameNumber(215_784, rate: .fps5994DropFrame) == oneHour5994)
    }

    // MARK: 2. Five-Profile Container Spike & Byte-Identical Sample Preservation

    #if canImport(AVFoundation) && canImport(CoreMedia)
    @Test("All 5 container/codec profiles (DJI H.264, DJI HEVC, .LRF proxy, fragmented iPhone .mov, Insta360 flat) stamp losslessly with byte-identical samples + .insv guard")
    func fiveContainerProfilesAndInsvRejectionGuard() async throws {
        let dir = try StampingFixtureFactory.makeTempDir(prefix: "stagecam-5profiles")
        defer { try? FileManager.default.removeItem(at: dir) }

        let profiles: [(name: String, fileName: String, video: StampingFixtureFactory.VideoProfile, fragmented: Bool, transform: CGAffineTransform)] = [
            ("DJI H.264 .mp4", "DJI_0001.MP4", .h264MP4, false, .identity),
            ("DJI HEVC .mp4", "DJI_0002_HEVC.MP4", .hevcMP4, false, .identity),
            ("DJI .LRF Proxy", "DJI_0003.LRF", .h264MP4, false, .identity),
            ("Fragmented iPhone .mov", "IMG_0004_FRAG.MOV", .bgraMOV, true, CGAffineTransform(rotationAngle: .pi / 2)),
            ("Insta360 Flat .mp4", "PRO_VID_20261224_001.mp4", .h264MP4, false, .identity),
        ]

        let startTC = try QuickTimeSMPTETimecode(hours: 1, minutes: 0, seconds: 0, frames: 0, rate: .fps2997DropFrame)
        let tcReq = QuickTimeTimecodeStampRequest(
            startTimecode: startTC,
            rate: .fps2997DropFrame,
            source: .hardwareVerified,
            uncertaintyMs: 8.5
        )
        let studio = QuickTimeStudioMetadata(
            reel: "WINTER_GALA_CAM_A",
            scene: "Act I",
            shot: "T004",
            angle: "Wide — Pocket 4P",
            cameraName: "Pocket 4P",
            cameraIdentifier: "CAM-A",
            originalFileName: "DJI_0001.MP4"
        )

        for entry in profiles {
            let src = dir.appendingPathComponent(entry.fileName)
            let dstMutable = dir.appendingPathComponent("mutable_\(entry.fileName).mov")
            try await StampingFixtureFactory.writeFixtureClip(
                to: src,
                profile: entry.video,
                frameCount: 30,
                frameDuration: CMTime(value: 1001, timescale: 30_000),
                fragmented: entry.fragmented,
                preferredTransform: entry.transform,
                includeAudio: true
            )

            // Preferred path: AVMutableMovie APFS clone header rewrite
            let result = try await QuickTimeMovieStampingEngine.stamp(
                sourceURL: src,
                destinationURL: dstMutable,
                request: QuickTimeStampRequest(
                    allowGPSInVideo: false,
                    timecode: tcReq,
                    chapters: [
                        QuickTimeChapterMarker(startSeconds: 0.0, title: "Song 1: Overture"),
                        QuickTimeChapterMarker(startSeconds: 0.5, title: "Highlight: Guitar Solo"),
                    ],
                    studioMetadata: studio,
                    verifyAllCompressedSamples: true
                )
            )
            #expect(result.strategyUsed == .mutableMovieClone)
            #expect(result.verification.compressedSamplesVerifiedByteIdentical == true)
            #expect(result.verification.firstFrameReadable == true)
            #expect(result.verification.lastFrameReadable == true)
            #expect(result.verification.timecodeTrackCount == 1)
            #expect(result.verification.readbackStartTimecodeFrame == 107_892)
            #expect(result.verification.readbackTimecodeDropFrame == true)
            #expect(result.verification.readbackChapterTitles == ["Song 1: Overture", "Highlight: Guitar Solo"])

            let readStudio = await QuickTimeMovieStampingEngine.readStudioMetadata(from: dstMutable)
            #expect(readStudio.reel == "WINTER_GALA_CAM_A")
            #expect(readStudio.scene == "Act I")
            #expect(readStudio.shot == "T004")
            #expect(readStudio.angle == "Wide — Pocket 4P")
            #expect(readStudio.cameraName == "Pocket 4P")
            #expect(readStudio.cameraIdentifier == "CAM-A")

            // Fallback path: Reader/Writer passthrough on H.264/HEVC MP4 clips also preserves samples identically
            if entry.video != .bgraMOV {
                let dstRW = dir.appendingPathComponent("rw_\(entry.fileName).mov")
                let rwResult = try await QuickTimeMovieStampingEngine.stamp(
                    sourceURL: src,
                    destinationURL: dstRW,
                    request: QuickTimeStampRequest(
                        allowGPSInVideo: false,
                        timecode: tcReq,
                        chapters: [QuickTimeChapterMarker(startSeconds: 0.0, title: "Song 1: Overture")],
                        studioMetadata: studio,
                        preferredStrategy: .readerWriterPassthrough,
                        verifyAllCompressedSamples: true
                    )
                )
                #expect(rwResult.strategyUsed == .readerWriterPassthrough)
                #expect(rwResult.verification.compressedSamplesVerifiedByteIdentical == true)
                #expect(rwResult.verification.readbackStartTimecodeFrame == 107_892)
                #expect(rwResult.verification.readbackChapterTitles == ["Song 1: Overture"])
            }
        }

        // Protected .insv extension MUST be rejected without modifying the file!
        let insvURL = dir.appendingPathComponent("VID_20261224_001.insv")
        let insvPayload = Data("synthetic-insv-360-master".utf8)
        try insvPayload.write(to: insvURL)
        let insvDest = dir.appendingPathComponent("VID_20261224_001.mov")
        do {
            _ = try await QuickTimeMovieStampingEngine.stamp(
                sourceURL: insvURL,
                destinationURL: insvDest,
                request: QuickTimeStampRequest()
            )
            Issue.record("Expected .insv rejection error")
        } catch let err as QuickTimeStampingError {
            let isProtected: Bool
            if case .unsupportedContainer360Protected = err { isProtected = true } else { isProtected = false }
            #expect(isProtected)
        }
        #expect(!FileManager.default.fileExists(atPath: insvDest.path))
        #expect(try Data(contentsOf: insvURL) == insvPayload)

        // Renamed .mp4 carrying Insta360 32-byte EOF trailer MUST also be rejected!
        let trailerMP4 = dir.appendingPathComponent("renamed_360.mp4")
        var trailerBytes = Data("mp4-body-placeholder".utf8)
        trailerBytes.append(QuickTimeContainerSafety.insta360TrailerASCIIMagic)
        try trailerBytes.write(to: trailerMP4)
        let trailerDest = dir.appendingPathComponent("renamed_360_out.mov")
        do {
            _ = try await QuickTimeMovieStampingEngine.stamp(
                sourceURL: trailerMP4,
                destinationURL: trailerDest,
                request: QuickTimeStampRequest()
            )
            Issue.record("Expected 360 EOF trailer rejection error")
        } catch let err as QuickTimeStampingError {
            let isProtected: Bool
            if case .unsupportedContainer360Protected = err { isProtected = true } else { isProtected = false }
            #expect(isProtected)
        }
        #expect(!FileManager.default.fileExists(atPath: trailerDest.path))
    }

    // MARK: 3. Native tmcd Preservation & Vendor IMU Track Preservation

    @Test("Existing native tmcd track is preserved intact (never overwritten or duplicated) and DJI Gyroflow vendor metadata track survives")
    func preservesNativeTimecodeAndVendorTracks() async throws {
        let dir = try StampingFixtureFactory.makeTempDir(prefix: "stagecam-native-tc-vendor")
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = dir.appendingPathComponent("DJI_WITH_TC_AND_IMU.MOV")
        let dst = dir.appendingPathComponent("DJI_STAMPED.mov")
        try await StampingFixtureFactory.writeFixtureClip(
            to: src,
            profile: .h264MOV,
            frameCount: 30,
            frameDuration: CMTime(value: 1, timescale: 30),
            includeAudio: true,
            includeVendorIMUTrack: true,
            nativeTimecodeFrame: 54_000 // 00:30:00:00 @ 30fps
        )

        // Supply a DIFFERENT requested timecode (02:00:00:00) — engine MUST keep native 54,000!
        let altTC = try QuickTimeSMPTETimecode(hours: 2, minutes: 0, seconds: 0, frames: 0, rate: .fps30)
        let result = try await QuickTimeMovieStampingEngine.stamp(
            sourceURL: src,
            destinationURL: dst,
            request: QuickTimeStampRequest(
                timecode: QuickTimeTimecodeStampRequest(
                    startTimecode: altTC,
                    rate: .fps30,
                    source: .hardwareVerified,
                    uncertaintyMs: 5.0
                ),
                chapters: [QuickTimeChapterMarker(startSeconds: 0.0, title: "Opening")],
                verifyAllCompressedSamples: true
            )
        )

        #expect(result.preservedNativeTimecode == true)
        #expect(result.timecodeOutcome == .preservedExistingNative(existingStartFrame: 54_000))
        #expect(result.verification.timecodeTrackCount == 1)
        #expect(result.verification.readbackStartTimecodeFrame == 54_000)
        #expect(result.preservedVendorTrackCount == 1)
        #expect(result.verification.compressedSamplesVerifiedByteIdentical == true)

        // Also verify vendor IMU payload bytes survived intact in output metadata track.
        let outAsset = AVURLAsset(url: dst)
        let metaTracks = try await outAsset.loadTracks(withMediaType: .metadata)
        #expect(metaTracks.count == 1)
        let reader = try AVAssetReader(asset: outAsset)
        let metaOutput = AVAssetReaderTrackOutput(track: metaTracks[0], outputSettings: nil)
        let adaptor = AVAssetReaderOutputMetadataAdaptor(assetReaderTrackOutput: metaOutput)
        reader.add(metaOutput)
        #expect(reader.startReading())
        let group = adaptor.nextTimedMetadataGroup()
        let rawPayload = try await group?.items.first?.load(.dataValue)
        #expect(rawPayload == Data([0xDE, 0xAD, 0xBE, 0xEF]))
    }

    // MARK: 4. Authored tmcd Readback Across 23.976, 25, 29.97 DF, 59.94 DF, Midnight Rollover & Uncertainty Refusal

    @Test("Authored tmcd passes readback across 23.976, 25, 29.97 DF, 59.94 DF, midnight rollover, and refuses embedding above uncertainty threshold")
    func authoredTimecodeRatesMidnightAndHonestyRefusal() async throws {
        let dir = try StampingFixtureFactory.makeTempDir(prefix: "stagecam-tc-rates")
        defer { try? FileManager.default.removeItem(at: dir) }

        let cases: [(label: String, rate: QuickTimeTimecodeRate, tcStr: String, crossesMidnight: Bool)] = [
            ("23976", .fps23976, "01:02:03:04", false),
            ("25", .fps25, "19:30:00:12", false),
            ("2997df", .fps2997DropFrame, "01:00:00;00", false),
            ("5994df", .fps5994DropFrame, "01:00:00;00", false),
            ("midnight_2997df", .fps2997DropFrame, "23:59:59;15", true),
            ("midnight_5994df", .fps5994DropFrame, "23:59:59;30", true),
        ]

        for c in cases {
            let src = dir.appendingPathComponent("src_\(c.label).mp4")
            let dst = dir.appendingPathComponent("dst_\(c.label).mov")
            try await StampingFixtureFactory.writeFixtureClip(
                to: src,
                profile: .h264MP4,
                frameCount: c.rate.nominalFramesPerSecond, // ~1.0 second clip
                frameDuration: c.rate.cmFrameDuration,
                includeAudio: false
            )
            let parsed = try QuickTimeSMPTETimecode.parse(c.tcStr, rate: c.rate)
            let res = try await QuickTimeMovieStampingEngine.stamp(
                sourceURL: src,
                destinationURL: dst,
                request: QuickTimeStampRequest(
                    timecode: QuickTimeTimecodeStampRequest(
                        startTimecode: parsed,
                        rate: c.rate,
                        source: .hardwareVerified,
                        uncertaintyMs: 12.0
                    ),
                    verifyAllCompressedSamples: true
                )
            )
            #expect(res.verification.timecodeTrackCount == 1)
            #expect(res.verification.readbackStartTimecodeFrame == Int64(parsed.frameNumber(for: c.rate)))
            #expect(res.verification.readbackTimecodeDropFrame == c.rate.isDropFrame)

            if c.crossesMidnight {
                // Verify second tmcd sample rolled over cleanly to frame 0 (00:00:00;00)!
                let outAsset = AVURLAsset(url: dst)
                let tcTrack = try #require(try await outAsset.loadTracks(withMediaType: .timecode).first)
                let reader = try AVAssetReader(asset: outAsset)
                let output = AVAssetReaderTrackOutput(track: tcTrack, outputSettings: nil)
                reader.add(output)
                #expect(reader.startReading())
                var readFrames: [Int32] = []
                while let sb = output.copyNextSampleBuffer() {
                    if let bb = CMSampleBufferGetDataBuffer(sb), CMBlockBufferGetDataLength(bb) >= 4 {
                        var raw = [UInt8](repeating: 0, count: 4)
                        _ = CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: 4, destination: &raw)
                        let val = (UInt32(raw[0]) << 24) | (UInt32(raw[1]) << 16) | (UInt32(raw[2]) << 8) | UInt32(raw[3])
                        readFrames.append(Int32(bitPattern: val))
                    }
                }
                #expect(readFrames.count == 2)
                #expect(readFrames.first == parsed.frameNumber(for: c.rate))
                #expect(readFrames.last == 0)
            }
        }

        // Timecode Honesty: uncertaintyMs > 50ms MUST refuse embedded tmcd and fall back to sidecar-only!
        let srcUnc = dir.appendingPathComponent("src_uncertain.mp4")
        let dstUnc = dir.appendingPathComponent("dst_uncertain.mov")
        try await StampingFixtureFactory.writeFixtureClip(to: srcUnc, profile: .h264MP4, frameCount: 30, includeAudio: false)
        let highUncReq = QuickTimeTimecodeStampRequest(
            startTimecode: try QuickTimeSMPTETimecode(hours: 1, minutes: 0, seconds: 0, frames: 0, rate: .fps30),
            rate: .fps30,
            source: .clockSynced,
            uncertaintyMs: 120.0,
            maxAllowedUncertaintyMs: 50.0
        )
        let uncResult = try await QuickTimeMovieStampingEngine.stamp(
            sourceURL: srcUnc,
            destinationURL: dstUnc,
            request: QuickTimeStampRequest(
                timecode: highUncReq,
                chapters: [QuickTimeChapterMarker(startSeconds: 0.0, title: "Intro")]
            )
        )
        let wasDeferred: Bool
        if case .deferredToSidecarOnly(let srcKind, let uncMs, _) = uncResult.timecodeOutcome {
            wasDeferred = (srcKind == .clockSynced && uncMs == 120.0)
        } else {
            wasDeferred = false
        }
        #expect(wasDeferred)
        #expect(uncResult.verification.timecodeTrackCount == 0)
        #expect(uncResult.verification.readbackChapterTitles == ["Intro"])
    }

    // MARK: 5. Split-Clip QuickTime `chap` Chapters & Zero Raw GPS Residue

    @Test("Split-clip QuickTime chap track drops out-of-range cues and GPS stripping leaves zero raw GPS bytes on disk")
    func splitClipChaptersAndRawGPSStripping() async throws {
        let dir = try StampingFixtureFactory.makeTempDir(prefix: "stagecam-split-chap-gps")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sourceGPS = AVMutableMetadataItem()
        sourceGPS.identifier = .commonIdentifierLocation
        sourceGPS.value = "+37.331820-122.031180+015.0/" as NSString
        let sourceMake = AVMutableMetadataItem()
        sourceMake.identifier = .commonIdentifierMake
        sourceMake.value = "DJI" as NSString

        let src = dir.appendingPathComponent("DJI_SPLIT_PART2.MP4")
        let dst = dir.appendingPathComponent("DJI_SPLIT_PART2_STAMPED.mov")
        try await StampingFixtureFactory.writeFixtureClip(
            to: src,
            profile: .h264MP4,
            frameCount: 60, // 2.0s clip
            frameDuration: CMTime(value: 1, timescale: 30),
            includeAudio: true,
            metadata: [sourceMake, sourceGPS]
        )

        let takeStart = Date(timeIntervalSince1970: 1_798_100_000)
        let clipStart = takeStart.addingTimeInterval(10.0) // split clip covers [10.0s, 12.0s)
        let cam = TakeCameraRecord(
            cameraID: UUID(),
            nickname: "Pocket 3",
            role: "Wide",
            modelName: "Osmo Pocket 3",
            frameRate: 30.0,
            startedAtUTC: takeStart,
            cameraAlias: "CAM-A"
        )
        let take = ShowTakeSidecar(
            showTitle: "Recital",
            startedAtUTC: takeStart,
            stoppedAtUTC: takeStart.addingTimeInterval(20.0),
            locationTaggingEnabled: false,
            cameras: [cam],
            markers: [
                ShowCueMarker.makeTyped(type: .segment, timestampUTC: takeStart.addingTimeInterval(5.0), elapsedSeconds: 5.0, label: "Before Clip"),
                ShowCueMarker.makeTyped(type: .segment, timestampUTC: takeStart.addingTimeInterval(10.4), elapsedSeconds: 10.4, label: "Song 2"),
                ShowCueMarker.makeTyped(type: .highlight, timestampUTC: takeStart.addingTimeInterval(11.2), elapsedSeconds: 11.2, label: "Cello Solo"),
                ShowCueMarker.makeTyped(type: .badTake, timestampUTC: takeStart.addingTimeInterval(11.5), elapsedSeconds: 11.5, label: "Mic Bump"),
                ShowCueMarker.makeTyped(type: .segment, timestampUTC: takeStart.addingTimeInterval(15.0), elapsedSeconds: 15.0, label: "After Clip"),
            ],
            takeNumber: 3,
            scene: "Act II"
        )

        let result = try await QuickTimeMovieStampingEngine.stamp(
            sourceURL: src,
            destinationURL: dst,
            request: QuickTimeStampRequest(
                take: take,
                camera: cam,
                clipContext: ClipMetadataContext(clipStartUTC: clipStart, clipDurationSeconds: 2.0),
                preferences: .nleMulticam,
                allowGPSInVideo: false,
                verifyAllCompressedSamples: true
            )
        )

        // Because source had GPS and allowGPSInVideo == false, engine routed via Reader/Writer passthrough
        // so ZERO raw ASCII GPS bytes survive anywhere on disk (not even in a QuickTime `free` atom!).
        #expect(result.strategyUsed == .readerWriterPassthrough)
        #expect(result.verification.locationMetadataPresent == false)
        let rawOutData = try Data(contentsOf: dst)
        let rawOutString = String(data: rawOutData, encoding: .isoLatin1) ?? ""
        #expect(!rawOutString.contains("37.331820"))
        #expect(!rawOutString.contains("-122.031180"))

        // Only in-range clip-relative song/highlight chapters survived (Before Clip, Bad Take, After Clip dropped)!
        #expect(result.verification.readbackChapterTitles == ["Song 2", "Highlight: Cello Solo"])
        let outAsset = AVURLAsset(url: dst)
        let groups = try await outAsset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: ["en"])
        #expect(groups.count == 2)
        #expect(abs(groups[0].timeRange.start.seconds - 0.4) < 0.05)
        #expect(abs(groups[1].timeRange.start.seconds - 1.2) < 0.05)
    }
    #endif

    // MARK: 6. FCPXML Exact Fractional Rates, ProApps Studio Keys, Real <asset> Refs, Human IDs & Filename Templates

    @Test("FCPXMLTakeExporter emits exact fractional rates (1001/30000s DF, 1001/24000s, 1001/60000s DF), ProApps Studio keys, real <asset> refs, and never UUIDs")
    func fcpxmlFractionalRatesStudioKeysAndRealAssets() {
        let start = Date(timeIntervalSince1970: 1_798_200_000)
        let camID = UUID()
        let cam2997 = TakeCameraRecord(
            cameraID: camID,
            nickname: "Pocket 4P",
            role: "Wide",
            modelName: "Osmo Pocket 4 Pro",
            frameRate: 29.97,
            timecodeAtStart: "01:00:00;00",
            startedAtUTC: start,
            confirmedStart: true,
            cameraAlias: "CAM-A",
            timecodeSource: .hardwareVerified,
            timecodeUncertaintyMs: 6.0,
            originalFileName: "DJI_20261224_001.MP4",
            clipFileURL: URL(fileURLWithPath: "/Volumes/ShowSSD/Show_T04_Wide_DJI_20261224_001.mov")
        )
        let take2997 = ShowTakeSidecar(
            showTitle: "Winter Gala",
            startedAtUTC: start,
            stoppedAtUTC: start.addingTimeInterval(10.0),
            locationTaggingEnabled: false,
            cameras: [cam2997],
            markers: [
                ShowCueMarker.makeTyped(type: .segment, timestampUTC: start.addingTimeInterval(2.0), elapsedSeconds: 2.0, label: "Song 1"),
            ],
            takeNumber: 4,
            scene: "Act I"
        )

        #expect(FCPXMLTakeExporter.resolvedFrameRate(for: take2997) == .fps2997DropFrame)
        let xml2997 = FCPXMLTakeExporter.render(take2997)
        #expect(xml2997.contains(#"frameDuration="1001/30000s""#))
        #expect(xml2997.contains(#"name="FFVideoFormat1080p2997""#))
        #expect(xml2997.contains(#"tcFormat="DF""#))
        // Real <asset> + <media-rep> + <asset-clip> replacing <gap>-only angle placeholders!
        #expect(xml2997.contains("<asset "))
        #expect(xml2997.contains(#"<media-rep kind="original-media" src="file:///Volumes/ShowSSD/Show_T04_Wide_DJI_20261224_001.mov"/>"#))
        #expect(xml2997.contains("<asset-clip "))
        // ProApps Studio keys present!
        #expect(xml2997.contains(#"key="com.apple.proapps.studio.reel" value="Winter_Gala_CAM-A""#))
        #expect(xml2997.contains(#"key="com.apple.proapps.studio.scene" value="Act I""#))
        #expect(xml2997.contains(#"key="com.apple.proapps.studio.shot" value="T004""#))
        #expect(xml2997.contains(#"key="com.apple.proapps.studio.angle" value="Wide — Pocket 4P""#))
        #expect(xml2997.contains(#"key="com.apple.proapps.mio.cameraName" value="Pocket 4P""#))
        // Camera UUID NEVER appears as cameraName/cameraIdentifier!
        #expect(!xml2997.contains(camID.uuidString))

        // Verify 23.976 NDF and 59.94 DF resolution & FCPXML output
        var cam23976 = cam2997
        cam23976.frameRate = 23.976
        cam23976.timecodeAtStart = "01:00:00:00"
        let take23976 = ShowTakeSidecar(showTitle: "Film Night", startedAtUTC: start, stoppedAtUTC: start.addingTimeInterval(5.0), locationTaggingEnabled: false, cameras: [cam23976])
        #expect(FCPXMLTakeExporter.resolvedFrameRate(for: take23976) == .fps23976)
        let xml23976 = FCPXMLTakeExporter.render(take23976)
        #expect(xml23976.contains(#"frameDuration="1001/24000s""#))
        #expect(xml23976.contains(#"tcFormat="NDF""#))

        var cam5994 = cam2997
        cam5994.frameRate = 59.94
        cam5994.timecodeAtStart = "01:00:00;00"
        let take5994 = ShowTakeSidecar(showTitle: "Sports Live", startedAtUTC: start, stoppedAtUTC: start.addingTimeInterval(5.0), locationTaggingEnabled: false, cameras: [cam5994])
        #expect(FCPXMLTakeExporter.resolvedFrameRate(for: take5994) == .fps5994DropFrame)
        let xml5994 = FCPXMLTakeExporter.render(take5994)
        #expect(xml5994.contains(#"frameDuration="1001/60000s""#))
        #expect(xml5994.contains(#"tcFormat="DF""#))

        // Human-readable cameraIdentifier guard rejects raw UUID strings
        #expect(QuickTimeStudioMetadata.sanitizeHumanReadableIdentifier(UUID().uuidString) == nil)
        #expect(QuickTimeStudioMetadata.sanitizeHumanReadableIdentifier("CAM-B") == "CAM-B")

        // Portable filename template produces clean cross-platform name + relink record with originalFileName
        let template = ClipFilenameTemplate.defaultPortable
        let (renderedName, relink) = template.render(
            originalFileName: "DJI_20261224_001.MP4",
            take: take2997,
            camera: cam2997
        )
        #expect(renderedName == "Winter_Gala_T04_Wide_DJI_20261224_001.mov")
        #expect(relink.originalFileName == "DJI_20261224_001.MP4")
        #expect(relink.stampedFileName == renderedName)
        #expect(relink.cameraAlias == "CAM-A")
    }

    // MARK: 7. Serial Queue, Recording Guard, Thermal Pacing & Crash Recovery

    @Test("QuickTimeStampingQueue runs serially, pauses during recording or .serious thermal state, and recovers after crash leaving raw clips untouched")
    func serialQueueThermalRecordingAndCrashRecovery() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-queue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let rawA = dir.appendingPathComponent("rawA.mp4")
        let rawB = dir.appendingPathComponent("rawB.mp4")
        let rawABytes = Data("raw-clip-a-archive-master".utf8)
        let rawBBytes = Data("raw-clip-b-archive-master".utf8)
        try rawABytes.write(to: rawA)
        try rawBBytes.write(to: rawB)

        // Simulate an unclean crash: an `.inProgress` entry + orphaned `.stagecam-stamp-crash.mov` on disk!
        let orphan = dir.appendingPathComponent(".stagecam-stamp-crash.mov")
        try Data("partial-junk".utf8).write(to: orphan)
        let preCrashStore = PendingStampIndexStore(baseDirectory: dir)
        try preCrashStore.save(
            PendingStampIndex(entries: [
                PendingStampEntry(
                    id: "job-a",
                    sourceRelativePath: "rawA.mp4",
                    destinationRelativePath: "stampedA.mov",
                    originalFileName: "rawA.mp4",
                    status: .inProgress
                ),
                PendingStampEntry(
                    id: "job-b",
                    sourceRelativePath: "rawB.mp4",
                    destinationRelativePath: "stampedB.mov",
                    originalFileName: "rawB.mp4",
                    status: .pending
                ),
            ])
        )

        final class QueueFlags: @unchecked Sendable {
            private let lock = NSLock()
            var recording = true
            var thermal: ProcessInfo.ThermalState = .serious
            var completedOrder: [String] = []
            func set(recording: Bool, thermal: ProcessInfo.ThermalState) {
                lock.withLock { self.recording = recording; self.thermal = thermal }
            }
            func isRec() -> Bool { lock.withLock { recording } }
            func getThermal() -> ProcessInfo.ThermalState { lock.withLock { thermal } }
            func recordDone(_ name: String) { lock.withLock { completedOrder.append(name) } }
            func doneList() -> [String] { lock.withLock { completedOrder } }
        }
        let flags = QueueFlags()

        let queue = try QuickTimeStampingQueue(
            baseDirectory: dir,
            isRecordingActive: { flags.isRec() },
            thermalStateProvider: { flags.getThermal() },
            executor: { src, dst, _ in
                try await Task.sleep(for: .milliseconds(15))
                let data = try Data(contentsOf: src)
                try data.write(to: dst)
                flags.recordDone(src.lastPathComponent)
                return QuickTimeStampResult(
                    destinationURL: dst,
                    strategyUsed: .mutableMovieClone,
                    usedAPFSClone: true,
                    timecodeOutcome: .noneRequested,
                    authoredChapterCount: 0,
                    preservedNativeTimecode: false,
                    preservedVendorTrackCount: 0,
                    verification: QuickTimeReadbackVerification(
                        sourceTrackCount: 1,
                        destinationTrackCount: 1,
                        sourceDurationSeconds: 1.0,
                        destinationDurationSeconds: 1.0,
                        videoSampleCount: 30,
                        audioSampleCount: 0,
                        firstFrameReadable: true,
                        lastFrameReadable: true,
                        compressedSamplesVerifiedByteIdentical: true,
                        preservedVendorTrackCount: 0,
                        timecodeTrackCount: 0,
                        readbackStartTimecodeFrame: nil,
                        readbackTimecodeDropFrame: nil,
                        readbackChapterTitles: [],
                        locationMetadataPresent: false
                    ),
                    elapsedMilliseconds: 15.0,
                    bytesDeltaFromSource: 0
                )
            }
        )

        // Crash recovery reset `.inProgress` -> `.pending` and purged orphaned staging file!
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        let recovered = await queue.pendingEntries()
        #expect(recovered.count == 2)
        #expect(recovered[0].status == .pending)

        // 1. Blocked while recording is active.
        let recOutcome = try await queue.processPending()
        #expect(recOutcome == .pausedForRecording(remainingCount: 2))
        #expect(flags.doneList().isEmpty)

        // 2. Recording stopped, but thermal state is `.serious` -> paused for thermal relief!
        flags.set(recording: false, thermal: .serious)
        let thermalOutcome = try await queue.processPending()
        #expect(thermalOutcome == .pausedForThermal(thermalState: .serious, remainingCount: 2))
        #expect(flags.doneList().isEmpty)

        // 3. Thermal state returns to `.nominal` -> drains both jobs strictly serially!
        flags.set(recording: false, thermal: .nominal)
        let finalOutcome = try await queue.processPending()
        #expect(finalOutcome == .completed(stampedCount: 2, failedCount: 0))
        #expect(await queue.peakObservedConcurrency() == 1)
        #expect(flags.doneList() == ["rawA.mp4", "rawB.mp4"])
        #expect(await queue.pendingEntries().isEmpty)

        // Raw archive originals remain completely untouched byte-for-byte on disk!
        #expect(try Data(contentsOf: rawA) == rawABytes)
        #expect(try Data(contentsOf: rawB) == rawBBytes)
    }
}
