import Foundation
import Observation
import OpenCineCore
import OpenCineMedia
#if canImport(AVFoundation) && canImport(CoreMedia)
import AVFoundation
import CoreMedia
#endif

/// Pure thermal degradation policy for running 4 simultaneous HEVC previews on A12 iPads
/// without ever starving recording control.
public struct PreviewPanePolicy: Equatable, Sendable {
    public let decodeEnabled: Bool
    public let keyframeOnly: Bool

    public init(decodeEnabled: Bool, keyframeOnly: Bool) {
        self.decodeEnabled = decodeEnabled
        self.keyframeOnly = keyframeOnly
    }
}

public enum PreviewThermalPolicy {
    /// Decides whether pane `paneIndex` should decode full framerate, keyframes only, or pause.
    /// Never disconnects datalinks or affects recording commands.
    public static func policy(for thermal: PreviewThermalLevel, paneIndex: Int) -> PreviewPanePolicy {
        switch thermal {
        case .nominal, .fair:
            PreviewPanePolicy(decodeEnabled: true, keyframeOnly: false)
        case .serious:
            // Keep the primary hero pane smooth; drop non-keyframes on secondary panes.
            PreviewPanePolicy(decodeEnabled: true, keyframeOnly: paneIndex > 0)
        case .critical:
            PreviewPanePolicy(decodeEnabled: false, keyframeOnly: true)
        }
    }
}

/// Platform-neutral Annex-B HEVC/AVC parser and keyframe gate (unit-testable on macOS host).
public struct LiveVideoFrameParser: Sendable {
    public enum Codec: String, Equatable, Sendable {
        case hevc = "HEVC"
        case avc = "AVC"
    }

    public struct ParameterSets: Equatable, Sendable {
        public let codec: Codec
        public let vps: [UInt8]?
        public let sps: [UInt8]
        public let pps: [UInt8]

        public init(codec: Codec, vps: [UInt8]?, sps: [UInt8], pps: [UInt8]) {
            self.codec = codec
            self.vps = vps
            self.sps = sps
            self.pps = pps
        }
    }

    public struct ParsedAccessUnit: Equatable, Sendable {
        public let codec: Codec
        public let parameterSets: ParameterSets
        public let formatChanged: Bool
        public let isKeyframe: Bool
        public let vclNALs: [[UInt8]]
    }

    public private(set) var codec: Codec?
    public private(set) var vps: [UInt8]?
    public private(set) var sps: [UInt8]?
    public private(set) var pps: [UInt8]?
    public private(set) var awaitingKeyframe = true

    public init() {}

    public mutating func resetForDiscontinuity() {
        awaitingKeyframe = true
    }

    public mutating func resetAll() {
        codec = nil
        vps = nil
        sps = nil
        pps = nil
        awaitingKeyframe = true
    }

    /// Passively extracts and caches codec + parameter sets (`VPS`/`SPS`/`PPS`) from an Annex-B
    /// access unit using zero-copy `Hevc.nalRanges` (never copies slice/picture bytes on A12).
    /// Used while Woodstock preview is closed or thermally paused so cameras like Osmo Pocket 3
    /// that send parameter sets once at handshake decode immediately on the next keyframe.
    @discardableResult
    public mutating func latchParameterSets(from annexB: [UInt8]) -> Bool {
        let ranges = Hevc.nalRanges(annexB)
        guard !ranges.isEmpty else { return false }

        if codec == nil {
            var detected: LiveVideoCodec?
            for range in ranges {
                if let candidate = LiveVideo.codec(ofNAL: annexB[range.lowerBound]) {
                    detected = candidate
                    break
                }
            }
            switch detected {
            case .hevc: codec = .hevc
            case .avc: codec = .avc
            case nil: return false
            }
        }
        guard let activeCodec = codec else { return false }

        var changed = false
        switch activeCodec {
        case .hevc:
            for range in ranges {
                switch Hevc.nalType(annexB[range.lowerBound]) {
                case Hevc.vps:
                    let nal = Array(annexB[range])
                    if vps != nal { vps = nal; changed = true }
                case Hevc.sps:
                    let nal = Array(annexB[range])
                    if sps != nal { sps = nal; changed = true }
                case Hevc.pps:
                    let nal = Array(annexB[range])
                    if pps != nal { pps = nal; changed = true }
                default:
                    break
                }
            }
        case .avc:
            for range in ranges {
                switch Avc.nalType(annexB[range.lowerBound]) {
                case 7:
                    let nal = Array(annexB[range])
                    if sps != nal { sps = nal; changed = true }
                case 8:
                    let nal = Array(annexB[range])
                    if pps != nal { pps = nal; changed = true }
                default:
                    break
                }
            }
        }
        return changed
    }

    public var hasCompleteParameterSets: Bool {
        switch codec {
        case .hevc: vps != nil && sps != nil && pps != nil
        case .avc: sps != nil && pps != nil
        case nil: false
        }
    }

    /// Parses one Annex-B access unit. Returns `nil` until parameter sets and the first IRAP/IDR
    /// keyframe arrive, or when `keyframeOnly` is true and this unit is an inter-frame.
    public mutating func parse(_ annexB: [UInt8], keyframeOnly: Bool = false) -> ParsedAccessUnit? {
        let nals = Hevc.nalUnits(annexB)
        guard !nals.isEmpty else { return nil }

        if codec == nil {
            switch LiveVideo.detect(nals: nals) {
            case .hevc: codec = .hevc
            case .avc: codec = .avc
            case nil: return nil
            }
        }
        guard let activeCodec = codec else { return nil }

        var formatChanged = false
        var isKeyframe = false
        var vclNALs: [[UInt8]] = []
        vclNALs.reserveCapacity(nals.count)

        switch activeCodec {
        case .hevc:
            for nal in nals where !nal.isEmpty {
                let type = Hevc.nalType(nal[0])
                switch type {
                case Hevc.vps:
                    if vps != nal { vps = nal; formatChanged = true }
                case Hevc.sps:
                    if sps != nal { sps = nal; formatChanged = true }
                case Hevc.pps:
                    if pps != nal { pps = nal; formatChanged = true }
                default:
                    if Hevc.isVCL(type) {
                        if Hevc.isIRAP(type) { isKeyframe = true }
                        vclNALs.append(nal)
                    }
                }
            }
        case .avc:
            for nal in nals where !nal.isEmpty {
                let type = Avc.nalType(nal[0])
                switch type {
                case 7: // SPS
                    if sps != nal { sps = nal; formatChanged = true }
                case 8: // PPS
                    if pps != nal { pps = nal; formatChanged = true }
                case 5: // IDR slice
                    isKeyframe = true
                    vclNALs.append(nal)
                case 1: // non-IDR slice
                    vclNALs.append(nal)
                default:
                    break
                }
            }
        }

        // Preserve format changes across parameter-set-only AUs so the next inter-frame never
        // decodes under a new format before a matching keyframe lands.
        if formatChanged {
            awaitingKeyframe = true
        }
        guard !vclNALs.isEmpty else { return nil }
        guard let currentSPS = sps, let currentPPS = pps else { return nil }
        if activeCodec == .hevc && vps == nil { return nil }

        if awaitingKeyframe {
            guard isKeyframe else { return nil }
            awaitingKeyframe = false
        } else if keyframeOnly && !isKeyframe {
            return nil
        }

        let params = ParameterSets(
            codec: activeCodec,
            vps: activeCodec == .hevc ? vps : nil,
            sps: currentSPS,
            pps: currentPPS
        )
        return ParsedAccessUnit(
            codec: activeCodec,
            parameterSets: params,
            formatChanged: formatChanged,
            isKeyframe: isKeyframe,
            vclNALs: vclNALs
        )
    }

    /// Packs NAL units with 4-byte big-endian length prefixes (HVCC/AVCC sample buffer layout).
    public static func lengthPrefixedBytes(from nals: [[UInt8]]) -> [UInt8] {
        let total = nals.reduce(0) { $0 + 4 + $1.count }
        var out: [UInt8] = []
        out.reserveCapacity(total)
        for nal in nals {
            var length = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
            out.append(contentsOf: nal)
        }
        return out
    }
}

/// Per-camera live video controller bridging OpenCine's Annex-B HEVC/AVC access units directly
/// into a retained `AVSampleBufferDisplayLayer` (zero-copy hardware decode on Apple silicon / A12).
@MainActor
@Observable
public final class LiveVideoStreamController {
    public private(set) var state: LivePreviewState = .idle
    public private(set) var enqueuedFrames: Int = 0
    public private(set) var decodedFrames: Int = 0
    public private(set) var hasRenderedPicture: Bool = false
    public private(set) var droppedFrames: Int = 0
    public private(set) var codecLabel: String?
    public private(set) var lastFrameAt: MonotonicInstant?
    public private(set) var policy = PreviewPanePolicy(decodeEnabled: true, keyframeOnly: false)

    @ObservationIgnored public var onFirstPictureRendered: (@MainActor () -> Void)?
    @ObservationIgnored private var parser = LiveVideoFrameParser()
    @ObservationIgnored private var frameIndex: Int64 = 0
    @ObservationIgnored private var active = false
    @ObservationIgnored private var didNotifyFirstPicture = false

    #if canImport(AVFoundation) && canImport(CoreMedia)
    @ObservationIgnored private var _displayLayer: AVSampleBufferDisplayLayer?
    /// Lazily created `AVSampleBufferDisplayLayer` so cameras that never open Woodstock preview
    /// (and non-preview unit tests) do not allocate CoreAnimation/AVFoundation decode layers.
    public var displayLayer: AVSampleBufferDisplayLayer {
        ensureDisplayLayer()
    }
    @ObservationIgnored private var formatDescription: CMVideoFormatDescription?
    @ObservationIgnored private var activeParameterSets: LiveVideoFrameParser.ParameterSets?
    @ObservationIgnored nonisolated(unsafe) private var notificationTokens: [NSObjectProtocol] = []
    #endif

    public init() {}

    deinit {
        #if canImport(AVFoundation) && canImport(CoreMedia)
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
        #endif
    }

    #if canImport(AVFoundation) && canImport(CoreMedia)
    private func ensureDisplayLayer() -> AVSampleBufferDisplayLayer {
        if let existing = _displayLayer {
            return existing
        }
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspectFill
        _displayLayer = layer
        let center = NotificationCenter.default
        var tokens: [NSObjectProtocol] = []
        if #available(macOS 14.4, iOS 17.4, *) {
            let readyToken = center.addObserver(
                forName: .AVSampleBufferDisplayLayerReadyForDisplayDidChange,
                object: layer,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleDisplayLayerReadyChanged()
                }
            }
            tokens.append(readyToken)
        }
        let failedToken = center.addObserver(
            forName: .AVSampleBufferDisplayLayerFailedToDecode,
            object: layer,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleDecodeFailure()
            }
        }
        tokens.append(failedToken)
        notificationTokens = tokens
        return layer
    }
    #endif

    /// Passively latches codec + parameter sets (`VPS`/`SPS`/`PPS`) while preview decoding is
    /// inactive (zero `AVSampleBufferDisplayLayer` allocation or VideoToolbox CPU/GPU work).
    @discardableResult
    public func latchParameterSetsOnly(_ annexB: [UInt8]) -> Bool {
        let changed = parser.latchParameterSets(from: annexB)
        if let detected = parser.codec?.rawValue, codecLabel != detected {
            codecLabel = detected
        }
        return changed
    }

    public var hasLatchedParameterSets: Bool {
        parser.hasCompleteParameterSets
    }

    public func activate() {
        active = true
        parser.resetForDiscontinuity()
        if !policy.decodeEnabled {
            state = .pausedForThermal
            return
        }
        if state == .idle || state == .pausedForThermal {
            state = .waitingForKeyframe
        }
    }

    public func deactivate(preserveParameterSets: Bool = false) {
        active = false
        if preserveParameterSets {
            parser.resetForDiscontinuity()
        } else {
            parser.resetAll()
            codecLabel = nil
        }
        frameIndex = 0
        enqueuedFrames = 0
        decodedFrames = 0
        hasRenderedPicture = false
        didNotifyFirstPicture = false
        lastFrameAt = nil
        state = .idle
        #if canImport(AVFoundation) && canImport(CoreMedia)
        formatDescription = nil
        activeParameterSets = nil
        _displayLayer?.sampleBufferRenderer.flush(removingDisplayedImage: true)
        #endif
    }

    public func applyPolicy(_ next: PreviewPanePolicy) {
        guard next != policy else { return }
        let leavingKeyframeOnly = policy.keyframeOnly && !next.keyframeOnly
        policy = next
        if !next.decodeEnabled {
            parser.resetForDiscontinuity()
            if active {
                state = .pausedForThermal
            }
            #if canImport(AVFoundation) && canImport(CoreMedia)
            _displayLayer?.sampleBufferRenderer.flush(removingDisplayedImage: false)
            #endif
        } else if active && state == .pausedForThermal {
            parser.resetForDiscontinuity()
            state = .waitingForKeyframe
        } else if leavingKeyframeOnly {
            // Inter-frames arriving after keyframe-only throttling may reference discarded frames.
            parser.resetForDiscontinuity()
            if active && state == .streaming {
                state = .waitingForKeyframe
            }
        }
    }

    public func noteDiscontinuity() {
        parser.resetForDiscontinuity()
        #if canImport(AVFoundation) && canImport(CoreMedia)
        _displayLayer?.sampleBufferRenderer.flush(removingDisplayedImage: false)
        #endif
        if active && policy.decodeEnabled {
            state = .waitingForKeyframe
        }
    }

    public func markStalledIfNeeded(now: MonotonicInstant, stallThreshold: Duration = .seconds(5)) -> Bool {
        guard active, policy.decodeEnabled else { return false }
        if !hasRenderedPicture {
            if let last = lastFrameAt, (now - last) >= stallThreshold, state != .stalled {
                state = .stalled
            }
            return true
        }
        if let last = lastFrameAt {
            if (now - last) >= stallThreshold {
                if state != .stalled { state = .stalled }
                return true
            }
            return false
        }
        return state == .waitingForKeyframe || state == .stalled
    }

    /// Invoked when the hardware display layer reports an asynchronous decode failure.
    public func handleDecodeFailure() {
        parser.resetForDiscontinuity()
        hasRenderedPicture = false
        decodedFrames = 0
        droppedFrames += 1
        #if canImport(AVFoundation) && canImport(CoreMedia)
        _displayLayer?.sampleBufferRenderer.flush(removingDisplayedImage: false)
        #endif
        if active && policy.decodeEnabled {
            state = .stalled
        }
    }

    @discardableResult
    public func ingestAccessUnit(_ annexB: [UInt8], at now: MonotonicInstant) -> Bool {
        guard active else { return false }
        guard policy.decodeEnabled else {
            // Still passively latch one-time parameter sets during thermal pause so resume decodes cleanly.
            _ = latchParameterSetsOnly(annexB)
            state = .pausedForThermal
            droppedFrames += 1
            return false
        }
        guard let parsed = parser.parse(annexB, keyframeOnly: policy.keyframeOnly) else {
            droppedFrames += 1
            return false
        }
        codecLabel = parsed.codec.rawValue

        #if canImport(AVFoundation) && canImport(CoreMedia)
        guard enqueueToDisplayLayer(parsed) else {
            // If the renderer drops a frame (backpressure/error), require a fresh keyframe so
            // dependent inter-frames never corrupt or freeze the display layer.
            parser.resetForDiscontinuity()
            droppedFrames += 1
            return false
        }
        enqueuedFrames += 1
        lastFrameAt = now
        if #available(macOS 14.4, iOS 17.4, *) {
            if displayLayer.isReadyForDisplay && displayLayer.sampleBufferRenderer.status != .failed {
                confirmRenderedPicture()
            }
        }
        return true
        #else
        enqueuedFrames += 1
        lastFrameAt = now
        confirmRenderedPicture()
        return true
        #endif
    }

    private func handleDisplayLayerReadyChanged() {
        #if canImport(AVFoundation) && canImport(CoreMedia)
        guard active, policy.decodeEnabled, enqueuedFrames > 0 else { return }
        if #available(macOS 14.4, iOS 17.4, *) {
            if displayLayer.isReadyForDisplay && displayLayer.sampleBufferRenderer.status != .failed {
                confirmRenderedPicture()
            } else if !displayLayer.isReadyForDisplay {
                hasRenderedPicture = false
                if state == .streaming {
                    state = .waitingForKeyframe
                }
            }
        }
        #endif
    }

    private func confirmRenderedPicture() {
        hasRenderedPicture = true
        decodedFrames += 1
        if state != .streaming {
            state = .streaming
        }
        if !didNotifyFirstPicture {
            didNotifyFirstPicture = true
            onFirstPictureRendered?()
        }
    }

    #if canImport(AVFoundation) && canImport(CoreMedia)
    private func enqueueToDisplayLayer(_ parsed: LiveVideoFrameParser.ParsedAccessUnit) -> Bool {
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed {
            renderer.flush(removingDisplayedImage: false)
            parser.resetForDiscontinuity()
            guard parsed.isKeyframe else { return false }
        }

        if formatDescription == nil || activeParameterSets != parsed.parameterSets {
            guard let nextFormat = Self.makeFormatDescription(from: parsed.parameterSets) else {
                return false
            }
            formatDescription = nextFormat
            activeParameterSets = parsed.parameterSets
        }
        guard let format = formatDescription else { return false }

        let bytes = LiveVideoFrameParser.lengthPrefixedBytes(from: parsed.vclNALs)
        guard !bytes.isEmpty else { return false }

        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: bytes.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: bytes.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let blockBuffer else { return false }

        let copyStatus = bytes.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: bytes.count
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return false }

        frameIndex += 1
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMTime(value: frameIndex, timescale: 30),
            decodeTimeStamp: .invalid
        )
        var sampleSize = bytes.count
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { return false }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first
        {
            first[kCMSampleAttachmentKey_DisplayImmediately as String] = kCFBooleanTrue
            if !parsed.isKeyframe {
                first[kCMSampleAttachmentKey_NotSync as String] = kCFBooleanTrue
            }
        }

        if renderer.isReadyForMoreMediaData {
            renderer.enqueue(sampleBuffer)
            return true
        }
        return false
    }

    private static func makeFormatDescription(
        from params: LiveVideoFrameParser.ParameterSets
    ) -> CMVideoFormatDescription? {
        var fmt: CMVideoFormatDescription?
        switch params.codec {
        case .hevc:
            guard let vps = params.vps else { return nil }
            let status: OSStatus = vps.withUnsafeBufferPointer { v in
                params.sps.withUnsafeBufferPointer { s in
                    params.pps.withUnsafeBufferPointer { p in
                        let ptrs: [UnsafePointer<UInt8>] = [v.baseAddress!, s.baseAddress!, p.baseAddress!]
                        let sizes = [vps.count, params.sps.count, params.pps.count]
                        return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 3,
                            parameterSetPointers: ptrs,
                            parameterSetSizes: sizes,
                            nalUnitHeaderLength: 4,
                            extensions: nil,
                            formatDescriptionOut: &fmt
                        )
                    }
                }
            }
            return status == noErr ? fmt : nil

        case .avc:
            let status: OSStatus = params.sps.withUnsafeBufferPointer { s in
                params.pps.withUnsafeBufferPointer { p in
                    let ptrs: [UnsafePointer<UInt8>] = [s.baseAddress!, p.baseAddress!]
                    let sizes = [params.sps.count, params.pps.count]
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 2,
                        parameterSetPointers: ptrs,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        formatDescriptionOut: &fmt
                    )
                }
            }
            return status == noErr ? fmt : nil
        }
    }
    #endif
}
