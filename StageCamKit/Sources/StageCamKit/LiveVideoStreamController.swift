import Foundation
import Observation
import OpenCineCore
import OpenCineMedia
#if canImport(AVFoundation) && canImport(CoreMedia)
import AVFoundation
import CoreMedia
#endif
#if canImport(VideoToolbox)
import VideoToolbox
#endif

/// Pure thermal degradation policy for running 4 simultaneous HEVC/AVC previews on A12 iPads
/// without ever starving recording control.
public struct PreviewPanePolicy: Equatable, Hashable, Sendable {
    public let decodeEnabled: Bool
    public let keyframeOnly: Bool
    /// When `true` alongside `decodeEnabled == true`, keeps continuous warm hardware decoding
    /// alive in the background (preserving Pocket 3's H.264 DPB reference chain across `.serious`
    /// inline preview caps) while pausing on-screen presentation and surfacing `.pausedForThermal`.
    public let presentationPausedForThermal: Bool

    public init(
        decodeEnabled: Bool,
        keyframeOnly: Bool,
        presentationPausedForThermal: Bool = false
    ) {
        self.decodeEnabled = decodeEnabled
        self.keyframeOnly = keyframeOnly
        self.presentationPausedForThermal = presentationPausedForThermal
    }

    /// `true` when frames may actively decode AND present to screen.
    public var canPresentVideo: Bool {
        decodeEnabled && !presentationPausedForThermal
    }
}

public enum PreviewThermalPolicy {
    /// Decides whether pane `paneIndex` should decode full framerate, keyframes only, or pause.
    /// Never disconnects datalinks or affects recording commands.
    ///
    /// When `continuousDecode` is true (cameras without periodic GOPs such as Osmo Pocket 3),
    /// `.serious` thermal load keeps full-frame hardware decode active so the reference chain is
    /// not broken while secondary periodic-GOP panes drop to keyframes; `.critical` pauses all
    /// preview decoders to protect recording control.
    public static func policy(
        for thermal: PreviewThermalLevel,
        paneIndex: Int,
        continuousDecode: Bool = false
    ) -> PreviewPanePolicy {
        switch thermal {
        case .nominal, .fair:
            PreviewPanePolicy(decodeEnabled: true, keyframeOnly: false)
        case .serious:
            if continuousDecode {
                PreviewPanePolicy(decodeEnabled: true, keyframeOnly: false)
            } else {
                // Keep the primary hero pane smooth; drop non-keyframes on secondary panes.
                PreviewPanePolicy(decodeEnabled: true, keyframeOnly: paneIndex > 0)
            }
        case .critical:
            PreviewPanePolicy(decodeEnabled: false, keyframeOnly: true)
        }
    }
}

/// Platform-neutral Annex-B HEVC/AVC parser and strict random-access keyframe gate
/// (unit-testable on macOS host).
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

        public init(
            codec: Codec,
            parameterSets: ParameterSets,
            formatChanged: Bool,
            isKeyframe: Bool,
            vclNALs: [[UInt8]]
        ) {
            self.codec = codec
            self.parameterSets = parameterSets
            self.formatChanged = formatChanged
            self.isKeyframe = isKeyframe
            self.vclNALs = vclNALs
        }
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

    private enum CodecDetection {
        case detected(Codec)
        case none
        case mixed
    }

    /// True when `nal` carries a valid base-layer HEVC parameter-set header (`VPS`/`SPS`/`PPS`:
    /// `forbidden_zero_bit == 0`, `nuh_layer_id == 0`, `nuh_temporal_id_plus1 >= 1`, so byte 0 is
    /// strictly `0x40`/`0x42`/`0x44` and `nal.count >= 2`). Rejects AVC P-slices (`0x41`) whose
    /// shifted bits `(0x41 >> 1) & 0x3F == 32` would otherwise collide with HEVC VPS.
    private static func isValidHEVCParameterSetNAL(_ slice: ArraySlice<UInt8>) -> Bool {
        guard slice.count >= 2 else { return false }
        let b0 = slice[slice.startIndex]
        let b1 = slice[slice.index(after: slice.startIndex)]
        return (b0 == 0x40 || b0 == 0x42 || b0 == 0x44) && (b1 & 0x07) >= 1
    }

    private static func isValidHEVCParameterSetNAL(_ nal: [UInt8]) -> Bool {
        guard nal.count >= 2 else { return false }
        return (nal[0] == 0x40 || nal[0] == 0x42 || nal[0] == 0x44) && (nal[1] & 0x07) >= 1
    }

    /// Detects an unambiguous codec solely from parameter-set NAL headers (`0x40`/`0x42`/`0x44`
    /// with valid HEVC 2-byte header for HEVC; `0x67`/`0x68` for AVC). Distinguishes absent
    /// parameter sets (`.none`) from corrupted access units mixing codecs or placing AVC P-slices
    /// (`0x41`) / invalid VPS headers alongside HEVC parameter sets (`.mixed`).
    private static func detectCodec(in annexB: [UInt8], ranges: [Range<Int>]) -> CodecDetection {
        var sawHEVC = false
        var sawAVC = false
        var sawSuspiciousAVCSliceOrInvalidHEVCParam = false
        for range in ranges {
            let b0 = annexB[range.lowerBound]
            switch LiveVideo.codec(ofNAL: b0) {
            case .hevc:
                if isValidHEVCParameterSetNAL(annexB[range]) {
                    sawHEVC = true
                } else {
                    sawSuspiciousAVCSliceOrInvalidHEVCParam = true
                }
            case .avc:
                sawAVC = true
            case nil:
                // `0x41` is an AVC P-slice whose `(b0 >> 1) & 0x3F == 32` collides with HEVC VPS.
                if b0 == 0x41 || b0 == 0x43 || b0 == 0x45 {
                    sawSuspiciousAVCSliceOrInvalidHEVCParam = true
                }
            }
        }
        if sawHEVC && (sawAVC || sawSuspiciousAVCSliceOrInvalidHEVCParam) { return .mixed }
        if sawHEVC { return .detected(.hevc) }
        if sawAVC { return .detected(.avc) }
        return .none
    }

    private static func detectCodec(in nals: [[UInt8]]) -> CodecDetection {
        var sawHEVC = false
        var sawAVC = false
        var sawSuspiciousAVCSliceOrInvalidHEVCParam = false
        for nal in nals where !nal.isEmpty {
            let b0 = nal[0]
            switch LiveVideo.codec(ofNAL: b0) {
            case .hevc:
                if isValidHEVCParameterSetNAL(nal) {
                    sawHEVC = true
                } else {
                    sawSuspiciousAVCSliceOrInvalidHEVCParam = true
                }
            case .avc:
                sawAVC = true
            case nil:
                if b0 == 0x41 || b0 == 0x43 || b0 == 0x45 {
                    sawSuspiciousAVCSliceOrInvalidHEVCParam = true
                }
            }
        }
        if sawHEVC && (sawAVC || sawSuspiciousAVCSliceOrInvalidHEVCParam) { return .mixed }
        if sawHEVC { return .detected(.hevc) }
        if sawAVC { return .detected(.avc) }
        return .none
    }

    /// Passively extracts and caches codec + parameter sets (`VPS`/`SPS`/`PPS`) from an Annex-B
    /// access unit using zero-copy `Hevc.nalRanges` (never copies slice/picture bytes on A12).
    /// Resets cached parameter sets and keyframe gating on a genuine AVC <-> HEVC codec switch,
    /// and rejects mixed-codec corrupt units without mutating parser state.
    @discardableResult
    public mutating func latchParameterSets(from annexB: [UInt8]) -> Bool {
        let ranges = Hevc.nalRanges(annexB)
        guard !ranges.isEmpty else { return false }

        var changed = false
        switch Self.detectCodec(in: annexB, ranges: ranges) {
        case .mixed:
            return false
        case .detected(let detected):
            if codec == nil {
                codec = detected
            } else if codec != detected {
                resetAll()
                codec = detected
                changed = true
            }
        case .none:
            break
        }
        guard let activeCodec = codec else { return false }
        switch activeCodec {
        case .hevc:
            for range in ranges {
                let slice = annexB[range]
                switch Hevc.nalType(annexB[range.lowerBound]) {
                case Hevc.vps where Self.isValidHEVCParameterSetNAL(slice):
                    let nal = Array(slice)
                    if vps != nal { vps = nal; changed = true }
                case Hevc.sps where Self.isValidHEVCParameterSetNAL(slice):
                    let nal = Array(slice)
                    if sps != nal { sps = nal; changed = true }
                case Hevc.pps where Self.isValidHEVCParameterSetNAL(slice):
                    let nal = Array(slice)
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

    /// Parses one Annex-B access unit with strict random-access gating.
    /// Returns `nil` until parameter sets and a genuine IRAP/IDR keyframe arrive, or when
    /// `keyframeOnly` is true and this unit is an inter-frame.
    public mutating func parse(_ annexB: [UInt8], keyframeOnly: Bool = false) -> ParsedAccessUnit? {
        let nals = Hevc.nalUnits(annexB)
        guard !nals.isEmpty else { return nil }

        var formatChanged = false
        switch Self.detectCodec(in: nals) {
        case .mixed:
            return nil
        case .detected(let detected):
            if codec == nil {
                codec = detected
            } else if codec != detected {
                resetAll()
                codec = detected
                formatChanged = true
            }
        case .none:
            break
        }
        guard let activeCodec = codec else { return nil }

        var isKeyframe = false
        var vclNALs: [[UInt8]] = []
        vclNALs.reserveCapacity(nals.count)

        switch activeCodec {
        case .hevc:
            for nal in nals where !nal.isEmpty {
                let type = Hevc.nalType(nal[0])
                switch type {
                case Hevc.vps where Self.isValidHEVCParameterSetNAL(nal):
                    if vps != nal { vps = nal; formatChanged = true }
                case Hevc.sps where Self.isValidHEVCParameterSetNAL(nal):
                    if sps != nal { sps = nal; formatChanged = true }
                case Hevc.pps where Self.isValidHEVCParameterSetNAL(nal):
                    if pps != nal { pps = nal; formatChanged = true }
                case Hevc.vps, Hevc.sps, Hevc.pps:
                    // Ignore malformed/non-base-layer headers (e.g. AVC P-slice `0x41`) so they
                    // never overwrite valid HEVC parameter sets.
                    break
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

    /// Decodes `slice_type` from an H.264 NAL type 1/5 slice header (ITU-T H.264 §7.3.1 / §7.3.3),
    /// stripping `0x00 0x00 0x03` emulation-prevention bytes before reading `first_mb_in_slice`
    /// and `slice_type` via unsigned Exp-Golomb (`ue(v)`). Used for wire diagnostics.
    public static func avcSliceType(_ nal: [UInt8]) -> UInt32? {
        guard nal.count >= 2 else { return nil }
        let type = Avc.nalType(nal[0])
        guard type == 1 || type == 5 else { return nil }

        var rbsp: [UInt8] = []
        rbsp.reserveCapacity(12)
        var zeroCount = 0
        let limit = min(nal.count, 20)
        for i in 1..<limit {
            let byte = nal[i]
            if zeroCount >= 2 && byte == 0x03 {
                zeroCount = 0
                continue
            }
            rbsp.append(byte)
            if rbsp.count >= 12 { break }
            zeroCount = (byte == 0x00) ? (zeroCount + 1) : 0
        }

        var bitOffset = 0
        let totalBits = rbsp.count * 8
        func readBit() -> UInt32? {
            guard bitOffset < totalBits else { return nil }
            let byte = rbsp[bitOffset >> 3]
            let shift = 7 - (bitOffset & 7)
            bitOffset += 1
            return UInt32((byte >> shift) & 1)
        }
        func readUE() -> UInt32? {
            var leadingZeros = 0
            while let bit = readBit(), bit == 0 {
                leadingZeros += 1
                if leadingZeros > 31 { return nil }
            }
            if bitOffset > totalBits { return nil }
            if leadingZeros == 0 { return 0 }
            var suffix: UInt32 = 0
            for _ in 0..<leadingZeros {
                guard let bit = readBit() else { return nil }
                suffix = (suffix << 1) | bit
            }
            let base = UInt32(1) << leadingZeros
            return (base &- 1) &+ suffix
        }

        guard readUE() != nil else { return nil }
        return readUE()
    }

    /// Diagnostic NAL summary aware of the already-latched codec (unlike `LiveVideo.nalTypeSummary`,
    /// which falls back to HEVC NAL numbering when an AVC AU carries only AUD `0x09` + slice `0x61`).
    public static func diagnosticNALSummary(_ annexB: [UInt8], knownCodec: Codec?) -> String {
        let ranges = Hevc.nalRanges(annexB)
        guard !ranges.isEmpty else { return "" }
        let activeCodec: Codec
        if let knownCodec {
            activeCodec = knownCodec
        } else {
            let detected = LiveVideo.detect(annexB: annexB)
            activeCodec = (detected == .avc) ? .avc : .hevc
        }
        var labels: Set<String> = []
        for range in ranges {
            let first = annexB[range.lowerBound]
            switch activeCodec {
            case .hevc:
                labels.insert(String(Hevc.nalType(first)))
            case .avc:
                let type = Avc.nalType(first)
                if type == 1 {
                    let end = min(range.upperBound, range.lowerBound + 20)
                    let slice = Array(annexB[range.lowerBound..<end])
                    let tag: String
                    if let st = avcSliceType(slice), st <= 9 {
                        switch st % 5 {
                        case 0: tag = "P"
                        case 1: tag = "B"
                        case 2: tag = "I"
                        case 3: tag = "SP"
                        case 4: tag = "SI"
                        default: tag = "?"
                        }
                    } else {
                        tag = "?"
                    }
                    labels.insert("1(\(tag))")
                } else {
                    labels.insert(String(type))
                }
            }
        }
        return labels.sorted().joined(separator: ",")
    }

    /// Detects whether an Annex-B access unit explicitly declares HEVC or AVC via parameter sets
    /// or codec-specific NAL headers.
    public static func detectCodec(in annexB: [UInt8]) -> Codec? {
        let nals = Hevc.nalUnits(annexB)
        guard !nals.isEmpty else { return nil }
        switch LiveVideo.detect(nals: nals) {
        case .hevc: return .hevc
        case .avc: return .avc
        case nil: return nil
        }
    }

    /// Returns true if `annexB` contains an actual random-access IDR/IRAP slice, using `knownCodec`
    /// when the access unit carries no inline parameter sets (e.g. a standalone AVC `0x65` IDR).
    public static func containsRandomAccessKeyframe(_ annexB: [UInt8], knownCodec: Codec?) -> Bool {
        let nals = Hevc.nalUnits(annexB)
        guard !nals.isEmpty else { return false }
        let detected: Codec? = switch LiveVideo.detect(nals: nals) {
        case .hevc: .hevc
        case .avc: .avc
        case nil: nil
        }
        guard let resolved = detected ?? knownCodec else { return false }
        switch resolved {
        case .hevc:
            return nals.contains { nal in
                guard !nal.isEmpty else { return false }
                let type = Hevc.nalType(nal[0])
                return (16...21).contains(type)
            }
        case .avc:
            return nals.contains { nal in
                guard !nal.isEmpty else { return false }
                return Avc.nalType(nal[0]) == 5
            }
        }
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

/// Clean abstraction for warm continuous decoding so unit tests can verify decoded output
/// callbacks, presentation toggles, and stall detection deterministically without requiring
/// real hardware H.264 fixtures.
public protocol WarmVideoDecoding: AnyObject, Sendable {
    var onDeliverOutput: (@MainActor @Sendable (Bool) -> Void)? { get set }
    var onFirstOutput: (@MainActor @Sendable (Bool) -> Void)? { get set }
    var onDecodeError: (@MainActor @Sendable (Int32) -> Void)? { get set }
    func setPresenting(_ active: Bool)
    func reset()
    func submit(_ parsed: LiveVideoFrameParser.ParsedAccessUnit)
}

#if canImport(VideoToolbox) && canImport(AVFoundation) && canImport(CoreMedia)
/// Persistent hardware-accelerated `VTDecompressionSession` owned by `LiveVideoStreamController`
/// for cameras without periodic GOPs (Osmo Pocket 3).
///
/// Decodes compressed Annex-B AUs continuously on a dedicated serial queue from the first IDR
/// onward so VideoToolbox retains its internal DPB reference chain even while Woodstock is closed.
/// Decoded `CVPixelBuffer`s are released immediately while presentation is inactive, and only the
/// newest decoded frame is delivered to `AVSampleBufferDisplayLayer` when presentation is active.
internal final class WarmHardwareVideoDecoder: WarmVideoDecoding, @unchecked Sendable {
    private static let maxPendingSubmissions = 64
    private static let maxPendingBytes = 8 * 1024 * 1024

    private let decodeQueue = DispatchQueue(
        label: "com.littledoginds.stagecam.warm-vt",
        qos: .userInitiated
    )
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var presenting = false
    private var pendingSubmissions = 0
    private var pendingBytes = 0
    private var lastHiddenHeartbeatUptime: TimeInterval = 0
    private var latestPendingPixelBuffer: CVPixelBuffer?
    private var pendingDeliveryScheduled = false

    // Accessed strictly on `decodeQueue`:
    private var session: VTDecompressionSession?
    private var activeParameterSets: LiveVideoFrameParser.ParameterSets?
    private var formatDescription: CMVideoFormatDescription?
    private var frameCounter: Int64 = 0
    private var reportedFirstOutputForSession = false
    private var sessionUsingHardware = false

    var onDeliverPixelBuffer: (@MainActor @Sendable (CVPixelBuffer) -> Void)?
    var onDeliverOutput: (@MainActor @Sendable (Bool) -> Void)?
    var onFirstOutput: (@MainActor @Sendable (Bool) -> Void)?
    var onDecodeError: (@MainActor @Sendable (Int32) -> Void)?

    func setPresenting(_ active: Bool) {
        lock.lock()
        presenting = active
        if !active {
            latestPendingPixelBuffer = nil
        }
        lock.unlock()
    }

    func reset() {
        lock.lock()
        generation &+= 1
        pendingSubmissions = 0
        pendingBytes = 0
        lastHiddenHeartbeatUptime = 0
        latestPendingPixelBuffer = nil
        pendingDeliveryScheduled = false
        lock.unlock()
        decodeQueue.async { [weak self] in
            self?.teardownSessionOnQueue()
        }
    }

    func submit(_ parsed: LiveVideoFrameParser.ParsedAccessUnit) {
        let byteCount = parsed.vclNALs.reduce(0) { $0 + $1.count }
        lock.lock()
        if pendingSubmissions >= Self.maxPendingSubmissions
            || (pendingBytes + byteCount) > Self.maxPendingBytes
        {
            generation &+= 1
            let overflowGen = generation
            pendingSubmissions = 0
            pendingBytes = 0
            latestPendingPixelBuffer = nil
            pendingDeliveryScheduled = false
            lock.unlock()
            decodeQueue.async { [weak self] in
                self?.teardownSessionOnQueue()
            }
            notifyError(kVTVideoDecoderMalfunctionErr, generation: overflowGen)
            return
        }
        pendingSubmissions += 1
        pendingBytes += byteCount
        let expectedGen = generation
        lock.unlock()

        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let matches = (self.generation == expectedGen)
            if matches {
                self.pendingSubmissions = max(0, self.pendingSubmissions - 1)
                self.pendingBytes = max(0, self.pendingBytes - byteCount)
            }
            self.lock.unlock()
            guard matches else { return }
            self.decodeOnQueue(parsed, generation: expectedGen)
        }
    }

    deinit {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
    }

    private func isCurrentGeneration(_ expected: UInt64) -> Bool {
        lock.lock()
        let matches = (generation == expected)
        lock.unlock()
        return matches
    }

    private func teardownSessionOnQueue() {
        if let existing = session {
            VTDecompressionSessionInvalidate(existing)
            session = nil
        }
        activeParameterSets = nil
        formatDescription = nil
        frameCounter = 0
        reportedFirstOutputForSession = false
        sessionUsingHardware = false
    }

    private func decodeOnQueue(
        _ parsed: LiveVideoFrameParser.ParsedAccessUnit,
        generation expectedGen: UInt64
    ) {
        guard isCurrentGeneration(expectedGen) else { return }
        if session == nil || activeParameterSets != parsed.parameterSets {
            teardownSessionOnQueue()
            guard let format = LiveVideoStreamController.makeFormatDescription(from: parsed.parameterSets) else {
                notifyError(kVTParameterErr, generation: expectedGen)
                return
            }
            guard openHardwareSessionOnQueue(format: format, parameterSets: parsed.parameterSets) else {
                notifyError(kVTVideoDecoderNotAvailableNowErr, generation: expectedGen)
                return
            }
        }
        guard let session, let format = formatDescription else { return }

        let bytes = LiveVideoFrameParser.lengthPrefixedBytes(from: parsed.vclNALs)
        guard !bytes.isEmpty else { return }

        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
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
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else { return }

        let copyStatus = bytes.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: bytes.count
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        frameCounter &+= 1
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMTime(value: frameCounter, timescale: 30),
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
        guard sampleStatus == noErr, let sampleBuffer else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first,
           !parsed.isKeyframe
        {
            first[kCMSampleAttachmentKey_NotSync as String] = kCFBooleanTrue
        }

        let usingHW = sessionUsingHardware
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [._EnableAsynchronousDecompression],
            infoFlagsOut: nil
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard let self else { return }
            guard self.isCurrentGeneration(expectedGen) else { return }
            guard status == noErr else {
                self.notifyError(status, generation: expectedGen)
                return
            }
            // VideoToolbox permits `status == noErr` with a nil `imageBuffer` when a frame is
            // intentionally dropped or interrupted (`kVTDecodeInfo_FrameDropped` /
            // `kVTDecodeInfo_FrameInterrupted`). Preserve the active session and H.264 DPB
            // reference chain instead of resetting the decoder mid-recording.
            guard let pixelBuffer = imageBuffer else { return }
            self.handleDecodedOutput(pixelBuffer, usingHardware: usingHW, generation: expectedGen)
        }

        if decodeStatus != noErr {
            if isCurrentGeneration(expectedGen) {
                teardownSessionOnQueue()
                notifyError(decodeStatus, generation: expectedGen)
            }
        }
    }

    private func openHardwareSessionOnQueue(
        format: CMVideoFormatDescription,
        parameterSets: LiveVideoFrameParser.ParameterSets
    ) -> Bool {
        var specification: [CFString: Any] = [:]
        #if os(iOS) || os(macOS)
        if #available(iOS 17.0, macOS 10.13, *) {
            specification[kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder] = true
        }
        #endif
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
        ]

        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: format,
            decoderSpecification: specification.isEmpty ? nil : (specification as CFDictionary),
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &created
        )
        guard status == noErr, let created else {
            return false
        }
        _ = VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)

        var usingHW: Unmanaged<CFBoolean>?
        let propStatus = withUnsafeMutablePointer(to: &usingHW) { ptr in
            VTSessionCopyProperty(
                created,
                key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                allocator: kCFAllocatorDefault,
                valueOut: ptr
            )
        }
        let isHW: Bool
        if propStatus == noErr, let cfBool = usingHW?.takeRetainedValue() {
            isHW = CFBooleanGetValue(cfBool)
        } else {
            isHW = false
        }

        self.session = created
        self.formatDescription = format
        self.activeParameterSets = parameterSets
        self.sessionUsingHardware = isHW
        self.reportedFirstOutputForSession = false
        return true
    }

    private func handleDecodedOutput(
        _ pixelBuffer: CVPixelBuffer,
        usingHardware: Bool,
        generation expectedGen: UInt64
    ) {
        var shouldNotifyFirst = false
        var shouldScheduleDeliver = false
        var shouldNotifyHiddenHeartbeat = false
        let uptimeNow = ProcessInfo.processInfo.systemUptime

        lock.lock()
        guard generation == expectedGen else {
            lock.unlock()
            return
        }
        if !reportedFirstOutputForSession {
            reportedFirstOutputForSession = true
            shouldNotifyFirst = true
        }
        if presenting {
            // Coalesce so we always present only the newest decoded frame without backlog.
            latestPendingPixelBuffer = pixelBuffer
            if !pendingDeliveryScheduled {
                pendingDeliveryScheduled = true
                shouldScheduleDeliver = true
            }
        } else if (uptimeNow - lastHiddenHeartbeatUptime) >= 0.5 {
            lastHiddenHeartbeatUptime = uptimeNow
            shouldNotifyHiddenHeartbeat = true
        }
        // When `presenting == false`, `pixelBuffer` goes out of scope immediately (zero retained RAM)
        // while VideoToolbox retains its internal DPB reference chain for future P-frames.
        lock.unlock()

        if shouldNotifyFirst {
            let cb = onFirstOutput
            Task { @MainActor [weak self] in
                guard let self, self.isCurrentGeneration(expectedGen) else { return }
                cb?(usingHardware)
            }
        }
        if shouldScheduleDeliver {
            let deliver = onDeliverPixelBuffer
            Task { @MainActor [weak self] in
                guard let self, let frame = self.takePendingPixelBuffer(expectedGeneration: expectedGen) else {
                    return
                }
                deliver?(frame)
            }
        } else if shouldNotifyHiddenHeartbeat {
            let outputCb = onDeliverOutput
            Task { @MainActor [weak self] in
                guard let self, self.isCurrentGeneration(expectedGen) else { return }
                outputCb?(false)
            }
        }
    }

    internal func takePendingPixelBuffer(expectedGeneration expectedGen: UInt64) -> CVPixelBuffer? {
        lock.withLock {
            // N28: Return immediately BEFORE mutating pending pixel buffer / delivery state
            // when an async delivery belongs to an older generation.
            guard generation == expectedGen else {
                return nil
            }
            let frame = presenting ? latestPendingPixelBuffer : nil
            latestPendingPixelBuffer = nil
            pendingDeliveryScheduled = false
            return frame
        }
    }

    internal var currentGenerationForTesting: UInt64 {
        lock.withLock { generation }
    }

    internal var isPendingDeliveryScheduledForTesting: Bool {
        lock.withLock { pendingDeliveryScheduled }
    }

    internal func enqueueDecodedPixelBufferForTesting(_ pixelBuffer: CVPixelBuffer, generation expectedGen: UInt64) {
        lock.withLock {
            guard generation == expectedGen, presenting else { return }
            latestPendingPixelBuffer = pixelBuffer
            pendingDeliveryScheduled = true
        }
    }

    private func notifyError(_ status: OSStatus, generation expectedGen: UInt64) {
        let cb = onDecodeError
        Task { @MainActor [weak self] in
            guard let self, self.isCurrentGeneration(expectedGen) else { return }
            cb?(status)
        }
    }
}
#endif

/// Per-camera live video controller bridging OpenCine's Annex-B HEVC/AVC access units into
/// a retained `AVSampleBufferDisplayLayer` (zero-copy hardware decode on Apple silicon / A12).
///
/// Supports two lifecycles:
/// 1. **On-demand compressed decode** (`activate()` / `deactivate()`) for periodic-GOP cameras
///    (Pocket 4 Pro, Action 6, Osmo Nano).
/// 2. **Warm continuous hardware decode** (`startWarmDecoding()` / `setPresentationActive(_:)` /
///    `stopWarmDecoding()`) for no-periodic-GOP cameras (Osmo Pocket 3) so closing or delaying
///    Woodstock never discards the camera's initial IDR and H.264 reference chain.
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
    public private(set) var isWarmDecodingActive: Bool = false
    public private(set) var isPresentationActive: Bool = false
    public private(set) var hasWarmDecodedOutput: Bool = false

    @ObservationIgnored public var onFirstPictureRendered: (@MainActor () -> Void)?
    @ObservationIgnored public var onStreamRecoveredFromStall: (@MainActor () -> Void)?
    @ObservationIgnored public var onWarmDecoderFirstOutput: (@MainActor (Bool) -> Void)?
    @ObservationIgnored public var onWarmDecoderOutput: (@MainActor () -> Void)?
    @ObservationIgnored public var onWarmDecoderFailure: (@MainActor (Int32) -> Void)?
    @ObservationIgnored public var onWarmDecoderReset: (@MainActor () -> Void)?
    @ObservationIgnored private let now: @MainActor () -> MonotonicInstant
    @ObservationIgnored private let warmDecoderFactory: (@MainActor () -> any WarmVideoDecoding)?
    @ObservationIgnored private var warmDecoder: (any WarmVideoDecoding)?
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

    public init(
        now: @escaping @MainActor () -> MonotonicInstant = { .now() },
        warmDecoderFactory: (@MainActor () -> any WarmVideoDecoding)? = nil
    ) {
        self.now = now
        self.warmDecoderFactory = warmDecoderFactory
    }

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
        let previousCodec = parser.codec
        let changed = parser.latchParameterSets(from: annexB)
        if let previousCodec, let nextCodec = parser.codec, previousCodec != nextCodec {
            resetDecoderForCodecChange(newCodec: nextCodec)
        } else if let detected = parser.codec?.rawValue, codecLabel != detected {
            codecLabel = detected
        }
        return changed
    }

    private func resetDecoderForCodecChange(newCodec: LiveVideoFrameParser.Codec) {
        codecLabel = newCodec.rawValue
        hasWarmDecodedOutput = false
        hasRenderedPicture = false
        didNotifyFirstPicture = false
        warmDecoder?.reset()
        #if canImport(AVFoundation) && canImport(CoreMedia)
        formatDescription = nil
        activeParameterSets = nil
        _displayLayer?.sampleBufferRenderer.flush(removingDisplayedImage: false)
        #endif
        if (active || isPresentationActive) && policy.canPresentVideo {
            state = .waitingForKeyframe
        }
        if isWarmDecodingActive {
            onWarmDecoderReset?()
        }
    }

    public var hasLatchedParameterSets: Bool {
        parser.hasCompleteParameterSets
    }

    public var detectedCodec: LiveVideoFrameParser.Codec? {
        parser.codec
    }

    /// Starts continuous hardware decoding (without displaying yet) so cameras without periodic
    /// GOPs (Osmo Pocket 3) retain their initial IDR and reference chain across Woodstock toggles.
    public func startWarmDecoding() {
        isWarmDecodingActive = true
        hasWarmDecodedOutput = false
        parser.resetForDiscontinuity()
        if warmDecoder == nil {
            let decoder: (any WarmVideoDecoding)?
            if let factory = warmDecoderFactory {
                decoder = factory()
            } else {
                #if canImport(VideoToolbox) && canImport(AVFoundation) && canImport(CoreMedia)
                let hw = WarmHardwareVideoDecoder()
                hw.onDeliverPixelBuffer = { [weak self] pixelBuffer in
                    self?.presentDecodedPixelBuffer(pixelBuffer)
                }
                decoder = hw
                #else
                decoder = nil
                #endif
            }
            if let decoder {
                decoder.onFirstOutput = { [weak self] usingHardware in
                    guard let self, self.isWarmDecodingActive, self.policy.decodeEnabled else { return }
                    self.hasWarmDecodedOutput = true
                    self.lastFrameAt = self.now()
                    self.onWarmDecoderFirstOutput?(usingHardware)
                }
                decoder.onDeliverOutput = { [weak self] presented in
                    guard let self, self.isWarmDecodingActive, self.policy.decodeEnabled else { return }
                    self.hasWarmDecodedOutput = true
                    self.lastFrameAt = self.now()
                    if presented && self.isPresentationActive && !self.policy.presentationPausedForThermal {
                        self.confirmRenderedPicture()
                    }
                    self.onWarmDecoderOutput?()
                }
                decoder.onDecodeError = { [weak self] status in
                    self?.handleWarmDecodeError(status)
                }
                warmDecoder = decoder
            }
        }
        warmDecoder?.setPresenting(isPresentationActive && policy.canPresentVideo)
    }

    /// Toggles on-screen presentation for a warm continuous decoder WITHOUT flushing VideoToolbox
    /// or resetting the compressed reference chain.
    public func setPresentationActive(_ presenting: Bool) {
        isPresentationActive = presenting
        active = presenting
        warmDecoder?.setPresenting(presenting && policy.canPresentVideo)
        if presenting {
            didNotifyFirstPicture = false
            hasRenderedPicture = false
            if !policy.canPresentVideo {
                state = .pausedForThermal
            } else {
                state = .waitingForKeyframe
            }
        } else {
            hasRenderedPicture = false
            didNotifyFirstPicture = false
            state = .idle
            #if canImport(AVFoundation) && canImport(CoreMedia)
            _displayLayer?.sampleBufferRenderer.flush(removingDisplayedImage: true)
            #endif
        }
    }

    /// Stops warm continuous decoding completely (used on camera disconnect).
    public func stopWarmDecoding() {
        isWarmDecodingActive = false
        isPresentationActive = false
        hasWarmDecodedOutput = false
        warmDecoder?.reset()
        warmDecoder = nil
        deactivate(preserveParameterSets: false)
    }

    public func activate() {
        active = true
        isPresentationActive = true
        parser.resetForDiscontinuity()
        if !policy.canPresentVideo {
            state = .pausedForThermal
            return
        }
        if state == .idle || state == .pausedForThermal {
            state = .waitingForKeyframe
        }
    }

    public func deactivate(preserveParameterSets: Bool = false) {
        active = false
        isPresentationActive = false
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
        let wasDecodeDisabled = !policy.decodeEnabled
        let wasPresentationPaused = policy.presentationPausedForThermal
        let leavingKeyframeOnly = policy.keyframeOnly && !next.keyframeOnly
        policy = next
        if !next.decodeEnabled {
            let wasWarm = isWarmDecodingActive
            parser.resetForDiscontinuity()
            hasWarmDecodedOutput = false
            hasRenderedPicture = false
            didNotifyFirstPicture = false
            warmDecoder?.setPresenting(false)
            warmDecoder?.reset()
            if active || isPresentationActive {
                state = .pausedForThermal
            }
            #if canImport(AVFoundation) && canImport(CoreMedia)
            _displayLayer?.sampleBufferRenderer.flush(removingDisplayedImage: true)
            #endif
            if wasWarm {
                onWarmDecoderReset?()
            }
        } else if next.presentationPausedForThermal {
            // Pause on-screen presentation without resetting warm hardware decoding or its DPB
            // reference chain (protects Pocket 3 across `.serious` inline preview cap transitions).
            hasRenderedPicture = false
            didNotifyFirstPicture = false
            warmDecoder?.setPresenting(false)
            if active || isPresentationActive {
                state = .pausedForThermal
            }
            #if canImport(AVFoundation) && canImport(CoreMedia)
            _displayLayer?.sampleBufferRenderer.flush(removingDisplayedImage: true)
            #endif
        } else if (active || isPresentationActive) && (state == .pausedForThermal || wasDecodeDisabled || wasPresentationPaused) {
            if wasDecodeDisabled || !isWarmDecodingActive {
                parser.resetForDiscontinuity()
            }
            warmDecoder?.setPresenting(isPresentationActive)
            state = .waitingForKeyframe
        } else if leavingKeyframeOnly && !isWarmDecodingActive {
            // Inter-frames arriving after keyframe-only throttling may reference discarded frames.
            parser.resetForDiscontinuity()
            if active && state == .streaming {
                state = .waitingForKeyframe
            }
        }
    }

    public func noteDiscontinuity() {
        parser.resetForDiscontinuity()
        hasWarmDecodedOutput = false
        warmDecoder?.reset()
        #if canImport(AVFoundation) && canImport(CoreMedia)
        formatDescription = nil
        activeParameterSets = nil
        _displayLayer?.sampleBufferRenderer.flush(removingDisplayedImage: false)
        #endif
        if (active || isPresentationActive) && policy.canPresentVideo {
            state = .waitingForKeyframe
        }
        if isWarmDecodingActive {
            onWarmDecoderReset?()
        }
    }

    /// Resets the parser keyframe gate and any warm VideoToolbox decoder for stall recovery
    /// without invoking `onWarmDecoderReset` (so automatic stall recovery and manual refresh do
    /// not race with hidden-decoder warm priming). When `waitingSince` is supplied (manual refresh),
    /// clears `hasRenderedPicture` and enters `.waitingForKeyframe` with a fresh stall grace window.
    public func prepareForStallRecovery(resetToWaitingAt waitingSince: MonotonicInstant? = nil) {
        parser.resetForDiscontinuity()
        hasWarmDecodedOutput = false
        warmDecoder?.reset()
        #if canImport(AVFoundation) && canImport(CoreMedia)
        formatDescription = nil
        activeParameterSets = nil
        _displayLayer?.sampleBufferRenderer.flush(removingDisplayedImage: false)
        #endif
        if let waitingSince {
            hasRenderedPicture = false
            didNotifyFirstPicture = false
            lastFrameAt = waitingSince
            if (active || isPresentationActive) && policy.canPresentVideo {
                state = .waitingForKeyframe
            }
        }
    }

    public func markStalledIfNeeded(now: MonotonicInstant, stallThreshold: Duration = .seconds(5)) -> Bool {
        guard policy.decodeEnabled else { return false }
        if isWarmDecodingActive && (!isPresentationActive || policy.presentationPausedForThermal) {
            guard hasWarmDecodedOutput, let last = lastFrameAt else { return false }
            if (now - last) >= stallThreshold {
                hasWarmDecodedOutput = false
                return true
            }
            return false
        }
        guard !policy.presentationPausedForThermal else { return false }
        guard (active || isPresentationActive) else { return false }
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
        hasWarmDecodedOutput = false
        hasRenderedPicture = false
        decodedFrames = 0
        droppedFrames += 1
        warmDecoder?.reset()
        #if canImport(AVFoundation) && canImport(CoreMedia)
        formatDescription = nil
        activeParameterSets = nil
        _displayLayer?.sampleBufferRenderer.flush(removingDisplayedImage: false)
        #endif
        if (active || isPresentationActive) && policy.canPresentVideo {
            state = .stalled
        }
        if isWarmDecodingActive {
            onWarmDecoderReset?()
        }
    }

    private func handleWarmDecodeError(_ status: Int32) {
        parser.resetForDiscontinuity()
        hasWarmDecodedOutput = false
        hasRenderedPicture = false
        droppedFrames += 1
        warmDecoder?.reset()
        if isPresentationActive && policy.canPresentVideo {
            state = .stalled
        }
        onWarmDecoderFailure?(status)
        if isWarmDecodingActive {
            onWarmDecoderReset?()
        }
    }

    @discardableResult
    public func ingestAccessUnit(_ annexB: [UInt8], at now: MonotonicInstant) -> Bool {
        guard isWarmDecodingActive || active else { return false }
        guard policy.decodeEnabled else {
            // Still passively latch one-time parameter sets during thermal pause so resume decodes cleanly.
            _ = latchParameterSetsOnly(annexB)
            if active || isPresentationActive {
                state = .pausedForThermal
            }
            droppedFrames += 1
            return false
        }

        let effectiveKeyframeOnly = isWarmDecodingActive ? false : policy.keyframeOnly
        let previousCodec = parser.codec
        let parsed = parser.parse(annexB, keyframeOnly: effectiveKeyframeOnly)
        if let previousCodec, let nextCodec = parser.codec, previousCodec != nextCodec {
            resetDecoderForCodecChange(newCodec: nextCodec)
        }
        guard let parsed else {
            droppedFrames += 1
            return false
        }
        codecLabel = parsed.codec.rawValue

        if isWarmDecodingActive {
            if let warmDecoder {
                // Do NOT refresh `lastFrameAt` on submission alone — `lastFrameAt` updates only on
                // real decoded output/presentation so a frozen VT session is detected as stalled.
                warmDecoder.submit(parsed)
                enqueuedFrames += 1
                return true
            }
            enqueuedFrames += 1
            lastFrameAt = now
            hasWarmDecodedOutput = true
            if isPresentationActive && !policy.presentationPausedForThermal {
                confirmRenderedPicture()
            }
            onWarmDecoderOutput?()
            return true
        }

        guard !policy.presentationPausedForThermal else {
            if active || isPresentationActive {
                state = .pausedForThermal
            }
            droppedFrames += 1
            return false
        }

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

    #if canImport(AVFoundation) && canImport(CoreMedia)
    private func presentDecodedPixelBuffer(_ pixelBuffer: CVPixelBuffer) {
        guard isWarmDecodingActive, isPresentationActive, policy.canPresentVideo else { return }
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed {
            renderer.flush(removingDisplayedImage: false)
        }
        guard renderer.isReadyForMoreMediaData else { return }

        var imageFormat: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &imageFormat
        ) == noErr, let imageFormat else {
            return
        }

        frameIndex &+= 1
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMTime(value: frameIndex, timescale: 30),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: imageFormat,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sampleBuffer else {
            return
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first
        {
            first[kCMSampleAttachmentKey_DisplayImmediately as String] = kCFBooleanTrue
        }

        renderer.enqueue(sampleBuffer)
        hasWarmDecodedOutput = true
        lastFrameAt = now()
        if #available(macOS 14.4, iOS 17.4, *) {
            if displayLayer.isReadyForDisplay && renderer.status != .failed {
                confirmRenderedPicture()
            }
        }
        onWarmDecoderOutput?()
    }
    #endif

    private func handleDisplayLayerReadyChanged() {
        #if canImport(AVFoundation) && canImport(CoreMedia)
        guard (active || isPresentationActive), policy.canPresentVideo, enqueuedFrames > 0 else { return }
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
        let wasStalled = (state == .stalled)
        hasRenderedPicture = true
        decodedFrames += 1
        if state != .streaming {
            state = .streaming
        }
        if !didNotifyFirstPicture {
            didNotifyFirstPicture = true
            onFirstPictureRendered?()
        } else if wasStalled {
            onStreamRecoveredFromStall?()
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

    nonisolated static func makeFormatDescription(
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
