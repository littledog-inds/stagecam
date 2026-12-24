import Foundation
import AVFoundation
import CoreMedia

/// Multi-vendor camera and audio recorder classification supported by StageCamSync.
public enum MediaVendor: String, Codable, Equatable, Hashable, Sendable {
    case dji
    case insta360
    case apple
    case android
    case zoom
    case unknown

    public var displayName: String {
        switch self {
        case .dji: "DJI"
        case .insta360: "Insta360"
        case .apple: "Apple iPhone"
        case .android: "Android"
        case .zoom: "Zoom"
        case .unknown: "Camera"
        }
    }
}

/// Optional per-clip sidecar timecode (`<clip>.tc.json` or `<stem>.tc.json`).
public struct ClipTimecodeSidecar: Codable, Equatable, Sendable {
    public var startTimecode: String
    public var frameRate: String?
    public var angleName: String?
    public var cameraID: UUID?
    public var vendor: MediaVendor?

    public init(
        startTimecode: String,
        frameRate: String? = nil,
        angleName: String? = nil,
        cameraID: UUID? = nil,
        vendor: MediaVendor? = nil
    ) {
        self.startTimecode = startTimecode
        self.frameRate = frameRate
        self.angleName = angleName
        self.cameraID = cameraID
        self.vendor = vendor
    }
}

/// Embedded container or sidecar timecode discovered on a media file.
public struct EmbeddedTimecodeInfo: Codable, Equatable, Sendable {
    public enum Source: String, Codable, Equatable, Sendable {
        case quickTimeTrack = "quicktime_tmcd"
        case broadcastWaveBEXT = "bwf_bext"
        case clipSidecarFile = "clip_sidecar"
    }

    public let source: Source
    public let timecode: SMPTETimecode
    public let frameRate: LTCFrameRate
    /// Exact rational start time in seconds derived from container/sidecar timecode.
    public let startTime: RationalTime
    /// Exact continuous seconds since midnight computed using the native container clock
    /// (e.g., 60 fps `tmcd` frame duration or BWF `TimeReference / sampleRate`).
    public let exactSecondsSinceMidnight: Double

    public init(
        source: Source,
        timecode: SMPTETimecode,
        frameRate: LTCFrameRate,
        startTime: RationalTime,
        exactSecondsSinceMidnight: Double? = nil
    ) {
        self.source = source
        self.timecode = timecode
        self.frameRate = frameRate
        self.startTime = startTime
        self.exactSecondsSinceMidnight = exactSecondsSinceMidnight ?? startTime.seconds
    }
}

/// Extracted multi-channel PCM audio buffer for LTC decoding and waveform cross-correlation.
public struct ExtractedAudioBuffer: Sendable {
    public let sampleRate: Int
    public let channels: [[Float]]

    public init(sampleRate: Int, channels: [[Float]]) {
        self.sampleRate = sampleRate
        self.channels = channels
    }

    public var frameCount: Int {
        channels.first?.count ?? 0
    }

    public var durationSeconds: Double {
        guard sampleRate > 0 else { return 0 }
        return Double(frameCount) / Double(sampleRate)
    }

    /// Deterministic mono mixdown across all channels.
    public func monoMix() -> [Float] {
        guard !channels.isEmpty else { return [] }
        if channels.count == 1 { return channels[0] }
        let count = channels.map(\.count).min() ?? 0
        guard count > 0 else { return [] }
        var mono = [Float](repeating: 0, count: count)
        let scale = 1.0 / Float(channels.count)
        for ch in channels {
            for i in 0..<count {
                mono[i] += ch[i] * scale
            }
        }
        return mono
    }

    /// Deterministically linearly resamples `mono` from `sourceRate` to `targetRate`.
    public static func resampleLinear(
        _ samples: [Float],
        from sourceRate: Int,
        to targetRate: Int
    ) -> [Float] {
        guard !samples.isEmpty, sourceRate > 0, targetRate > 0 else { return [] }
        if sourceRate == targetRate { return samples }
        let ratio = Double(sourceRate) / Double(targetRate)
        let outCount = max(1, Int((Double(samples.count) / ratio).rounded()))
        var out = [Float](repeating: 0, count: outCount)
        let maxIdx = samples.count - 1
        for i in 0..<outCount {
            let srcPos = Double(i) * ratio
            let idx0 = min(Int(floor(srcPos)), maxIdx)
            let idx1 = min(idx0 + 1, maxIdx)
            let frac = Float(srcPos - Double(idx0))
            out[i] = samples[idx0] * (1.0 - frac) + samples[idx1] * frac
        }
        return out
    }
}

/// Complete inspected metadata for one video or audio clip on disk.
public struct InspectedMediaClip: Codable, Equatable, Sendable {
    public let url: URL
    public let fileName: String
    public let vendor: MediaVendor
    public let make: String?
    public let model: String?
    public let titleMetadata: String?
    public let descriptionMetadata: String?
    public let creationDateUTC: Date?
    public let durationSeconds: Double
    public let hasVideo: Bool
    public let videoWidth: Int?
    public let videoHeight: Int?
    public let nominalFrameRate: Double?
    public let hasAudio: Bool
    public let audioSampleRate: Int?
    public let audioChannelCount: Int?
    public let embeddedTimecode: EmbeddedTimecodeInfo?
    public let sidecarAngleHint: String?
    public let sidecarCameraIDHint: UUID?
    public let studioReel: String?
    public let studioScene: String?
    public let studioShot: String?
    public let studioAngle: String?
    public let studioCameraName: String?
    public let cameraIdentifier: String?
    public let chapterTitles: [String]

    public init(
        url: URL,
        fileName: String,
        vendor: MediaVendor,
        make: String? = nil,
        model: String? = nil,
        titleMetadata: String? = nil,
        descriptionMetadata: String? = nil,
        creationDateUTC: Date? = nil,
        durationSeconds: Double,
        hasVideo: Bool,
        videoWidth: Int? = nil,
        videoHeight: Int? = nil,
        nominalFrameRate: Double? = nil,
        hasAudio: Bool,
        audioSampleRate: Int? = nil,
        audioChannelCount: Int? = nil,
        embeddedTimecode: EmbeddedTimecodeInfo? = nil,
        sidecarAngleHint: String? = nil,
        sidecarCameraIDHint: UUID? = nil,
        studioReel: String? = nil,
        studioScene: String? = nil,
        studioShot: String? = nil,
        studioAngle: String? = nil,
        studioCameraName: String? = nil,
        cameraIdentifier: String? = nil,
        chapterTitles: [String] = []
    ) {
        self.url = url
        self.fileName = fileName
        self.vendor = vendor
        self.make = make
        self.model = model
        self.titleMetadata = titleMetadata
        self.descriptionMetadata = descriptionMetadata
        self.creationDateUTC = creationDateUTC
        self.durationSeconds = durationSeconds
        self.hasVideo = hasVideo
        self.videoWidth = videoWidth
        self.videoHeight = videoHeight
        self.nominalFrameRate = nominalFrameRate
        self.hasAudio = hasAudio
        self.audioSampleRate = audioSampleRate
        self.audioChannelCount = audioChannelCount
        self.embeddedTimecode = embeddedTimecode
        self.sidecarAngleHint = sidecarAngleHint
        self.sidecarCameraIDHint = sidecarCameraIDHint
        self.studioReel = studioReel
        self.studioScene = studioScene
        self.studioShot = studioShot
        self.studioAngle = studioAngle
        self.studioCameraName = studioCameraName
        self.cameraIdentifier = cameraIdentifier
        self.chapterTitles = chapterTitles
    }

    public var isAudioOnly: Bool {
        hasAudio && !hasVideo
    }
}

public enum MediaInspectorError: Error, LocalizedError, Equatable, Sendable {
    case fileNotFound(String)
    case unreadableMedia(String)
    case invalidWAV(String)
    case audioExtractionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            "Media file not found: \(path)"
        case .unreadableMedia(let detail):
            "Unable to inspect media file: \(detail)"
        case .invalidWAV(let detail):
            "Invalid WAV file: \(detail)"
        case .audioExtractionFailed(let detail):
            "Audio extraction failed: \(detail)"
        }
    }
}

/// Inspects QuickTime/MP4/INSV video clips and Broadcast Wave / audio recorder files locally on macOS.
public enum MediaInspector {
    public static let supportedExtensions: Set<String> = [
        "mov", "mp4", "m4v", "insv", "wav", "wave", "aif", "aiff", "m4a", "caf",
    ]

    /// Discovers supported media files from a mix of direct file paths and directories, deterministically sorted.
    public static func discoverClips(at urls: [URL]) throws -> [URL] {
        let fm = FileManager.default
        var discovered: [URL] = []
        var seen: Set<String> = []

        for rawURL in urls {
            let url = rawURL.standardizedFileURL
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
                throw MediaInspectorError.fileNotFound(url.path)
            }
            if isDir.boolValue {
                // If this directory is an Android Camera Node take folder (`manifest.json`),
                // prefer its resolved consolidated primary file or manifest-ordered legacy segments.
                if let androidManifest = AndroidTakeImporter.loadManifestIfPresent(in: url),
                   let resolved = try? AndroidTakeImporter.resolveMedia(for: androidManifest, in: url)
                {
                    for entry in resolved.allSourceURLs {
                        let canonical = entry.standardizedFileURL.resolvingSymlinksInPath().path
                        if seen.insert(canonical).inserted {
                            discovered.append(entry.standardizedFileURL)
                        }
                    }
                    continue
                }

                let entries = try fm.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                )
                for entry in entries.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                    let ext = entry.pathExtension.lowercased()
                    if supportedExtensions.contains(ext) {
                        let canonical = entry.standardizedFileURL.resolvingSymlinksInPath().path
                        if seen.insert(canonical).inserted {
                            discovered.append(entry.standardizedFileURL)
                        }
                    }
                }
            } else {
                let canonical = url.resolvingSymlinksInPath().path
                if seen.insert(canonical).inserted {
                    discovered.append(url)
                }
            }
        }

        return discovered.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                || ($0.lastPathComponent == $1.lastPathComponent && $0.path < $1.path)
        }
    }

    /// Inspects metadata, container timecode (`tmcd`/`tc64` or BWF `bext`), sidecar `.tc.json`, and tracks.
    public static func inspect(
        url rawURL: URL,
        fallbackFrameRate: LTCFrameRate = .fps30
    ) async throws -> InspectedMediaClip {
        let url = rawURL.standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MediaInspectorError.fileNotFound(url.path)
        }

        let sidecar = loadClipSidecarIfPresent(for: url)
        let ext = url.pathExtension.lowercased()
        if ext == "wav" || ext == "wave" {
            return try inspectWAV(url: url, sidecar: sidecar, fallbackFrameRate: fallbackFrameRate)
        }
        return try await inspectAVAsset(url: url, sidecar: sidecar, fallbackFrameRate: fallbackFrameRate)
    }

    /// Extracts uncompressed Float32 multi-channel PCM audio from a clip.
    /// `maxDurationSeconds` caps reading if only the opening window is needed; pass `nil` for full clip.
    public static func extractAudio(
        from rawURL: URL,
        maxDurationSeconds: Double? = nil
    ) async throws -> ExtractedAudioBuffer? {
        let url = rawURL.standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MediaInspectorError.fileNotFound(url.path)
        }
        let ext = url.pathExtension.lowercased()
        if ext == "wav" || ext == "wave" {
            let parsed = try parseWAVFile(at: url, decodePCM: true, maxDurationSeconds: maxDurationSeconds)
            return ExtractedAudioBuffer(sampleRate: parsed.sampleRate, channels: parsed.channels)
        }
        return try await extractAVAssetAudio(url: url, maxDurationSeconds: maxDurationSeconds)
    }

    /// Classifies camera/recorder vendor from container metadata, BWF originator, and filename patterns.
    public static func detectVendor(
        fileName: String,
        make: String?,
        model: String?,
        software: String?,
        description: String?,
        originator: String?,
        isAudioOnly: Bool
    ) -> MediaVendor {
        let combined = [make, model, software, description, originator]
            .compactMap { $0 }
            .joined(separator: " ")
            .lowercased()
        let lowerName = fileName.lowercased()

        if combined.contains("dji") || combined.contains("osmo") || combined.contains("pocket 3")
            || combined.contains("pocket 4") || lowerName.hasPrefix("dji_") || lowerName.hasPrefix("osmo_")
        {
            return .dji
        }
        if combined.contains("insta360") || combined.contains("arashi")
            || lowerName.hasSuffix(".insv") || lowerName.contains("insta360")
            || lowerName.contains("go3s") || lowerName.contains("go_3s")
            || lowerName.hasPrefix("pro_vid_") || lowerName.hasPrefix("lrv_")
        {
            return .insta360
        }
        if combined.contains("zoom") || lowerName.contains("zoom")
            || lowerName.hasPrefix("h4") || lowerName.hasPrefix("h6")
            || lowerName.hasPrefix("f3") || lowerName.hasPrefix("f6")
            || lowerName.hasPrefix("q8n")
        {
            return .zoom
        }
        if combined.contains("apple") || combined.contains("iphone") || combined.contains("ipad")
            || lowerName.hasPrefix("img_") || lowerName.contains("iphone")
        {
            return .apple
        }
        if combined.contains("android") || combined.contains("samsung") || combined.contains("galaxy")
            || combined.contains("pixel") || combined.contains("stagecam android")
        {
            return .android
        }
        if isAudioOnly && (lowerName.hasSuffix(".wav") || lowerName.hasSuffix(".wave")) {
            return .zoom
        }
        return .unknown
    }

    // MARK: - AVFoundation Inspection

    private static func inspectAVAsset(
        url: URL,
        sidecar: ClipTimecodeSidecar?,
        fallbackFrameRate: LTCFrameRate
    ) async throws -> InspectedMediaClip {
        let asset = AVURLAsset(url: url)
        let durationCM = try await asset.load(.duration)
        let durationSeconds = durationCM.isNumeric && durationCM.seconds.isFinite ? max(0, durationCM.seconds) : 0

        let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        let timecodeTracks = (try? await asset.loadTracks(withMediaType: .timecode)) ?? []

        var videoWidth: Int?
        var videoHeight: Int?
        var nominalFPS: Double?

        if let vTrack = videoTracks.first {
            if let naturalSize = try? await vTrack.load(.naturalSize),
               let transform = try? await vTrack.load(.preferredTransform)
            {
                let transformed = naturalSize.applying(transform)
                let w = Int(abs(transformed.width).rounded())
                let h = Int(abs(transformed.height).rounded())
                if w > 0, h > 0 {
                    videoWidth = w
                    videoHeight = h
                }
            }
            if let rate = try? await vTrack.load(.nominalFrameRate), rate.isFinite, rate > 0 {
                nominalFPS = Double(rate)
            }
        }

        var audioSampleRate: Int?
        var audioChannels: Int?
        if let aTrack = audioTracks.first,
           let descs = try? await aTrack.load(.formatDescriptions)
        {
            for desc in descs {
                if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                    if asbd.mSampleRate > 0 {
                        audioSampleRate = Int(asbd.mSampleRate.rounded())
                    }
                    if asbd.mChannelsPerFrame > 0 {
                        audioChannels = Int(asbd.mChannelsPerFrame)
                    }
                    break
                }
            }
        }

        var make: String?
        var model: String?
        var software: String?
        var titleMeta: String?
        var descMeta: String?
        var creationDateUTC: Date?
        var studioReel: String?
        var studioScene: String?
        var studioShot: String?
        var studioAngle: String?
        var studioCameraName: String?
        var cameraIdentifier: String?

        if let creationItem = try? await asset.load(.creationDate) {
            creationDateUTC = try? await creationItem.load(.dateValue)
        }
        let commonMeta = (try? await asset.load(.commonMetadata)) ?? []
        let allMeta = (try? await asset.load(.metadata)) ?? []
        for item in commonMeta + allMeta {
            let strVal = (try? await item.load(.stringValue))?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let strVal, !strVal.isEmpty else { continue }
            if item.commonKey == .commonKeyMake || item.identifier == .quickTimeMetadataMake {
                if make == nil { make = strVal }
            } else if item.commonKey == .commonKeyModel || item.identifier == .quickTimeMetadataModel {
                if model == nil { model = strVal }
            } else if item.commonKey == .commonKeySoftware || item.identifier == .quickTimeMetadataSoftware {
                if software == nil { software = strVal }
            } else if item.commonKey == .commonKeyTitle || item.identifier == .commonIdentifierTitle {
                if titleMeta == nil { titleMeta = strVal }
            } else if item.commonKey == .commonKeyDescription || item.identifier == .commonIdentifierDescription {
                if descMeta == nil { descMeta = strVal }
            } else if creationDateUTC == nil,
                      item.commonKey == .commonKeyCreationDate || item.identifier == .commonIdentifierCreationDate
            {
                creationDateUTC = parseISO8601(strVal)
            } else if item.keySpace == .quickTimeMetadata, let qtKey = item.key as? String {
                switch qtKey {
                case "com.apple.proapps.studio.reel":
                    if studioReel == nil { studioReel = strVal }
                case "com.apple.proapps.studio.scene":
                    if studioScene == nil { studioScene = strVal }
                case "com.apple.proapps.studio.shot":
                    if studioShot == nil { studioShot = strVal }
                case "com.apple.proapps.studio.angle":
                    if studioAngle == nil { studioAngle = strVal }
                case "com.apple.proapps.mio.cameraName":
                    if studioCameraName == nil { studioCameraName = strVal }
                case "com.apple.quicktime.camera.identifier":
                    if cameraIdentifier == nil, UUID(uuidString: strVal) == nil {
                        cameraIdentifier = strVal
                    }
                default:
                    break
                }
            }
        }

        var chapterTitles: [String] = []
        if let groups = try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: ["en"]) {
            for group in groups {
                if let first = group.items.first,
                   let title = (try? await first.load(.stringValue))?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !title.isEmpty
                {
                    chapterTitles.append(title)
                }
            }
        }

        let effectiveRate = nominalFPS.map { LTCFrameRate.recommended(for: $0) } ?? fallbackFrameRate
        var embeddedTC = try await readQuickTimeTimecode(
            asset: asset,
            tracks: timecodeTracks,
            fallbackRate: effectiveRate
        )
        if embeddedTC == nil, let sidecar {
            embeddedTC = resolveSidecarTimecode(sidecar, fallbackRate: effectiveRate)
        }

        let detectedVendor = sidecar?.vendor ?? detectVendor(
            fileName: url.lastPathComponent,
            make: make,
            model: model,
            software: software,
            description: descMeta,
            originator: nil,
            isAudioOnly: !audioTracks.isEmpty && videoTracks.isEmpty
        )

        return InspectedMediaClip(
            url: url,
            fileName: url.lastPathComponent,
            vendor: detectedVendor,
            make: make,
            model: model,
            titleMetadata: titleMeta,
            descriptionMetadata: descMeta,
            creationDateUTC: creationDateUTC,
            durationSeconds: durationSeconds,
            hasVideo: !videoTracks.isEmpty,
            videoWidth: videoWidth,
            videoHeight: videoHeight,
            nominalFrameRate: nominalFPS,
            hasAudio: !audioTracks.isEmpty,
            audioSampleRate: audioSampleRate,
            audioChannelCount: audioChannels,
            embeddedTimecode: embeddedTC,
            sidecarAngleHint: sidecar?.angleName ?? studioAngle,
            sidecarCameraIDHint: sidecar?.cameraID,
            studioReel: studioReel,
            studioScene: studioScene,
            studioShot: studioShot,
            studioAngle: studioAngle,
            studioCameraName: studioCameraName,
            cameraIdentifier: cameraIdentifier,
            chapterTitles: chapterTitles
        )
    }

    private static func readQuickTimeTimecode(
        asset: AVURLAsset,
        tracks: [AVAssetTrack],
        fallbackRate: LTCFrameRate
    ) async throws -> EmbeddedTimecodeInfo? {
        guard let tcTrack = tracks.first else { return nil }
        guard let formatDescs = try? await tcTrack.load(.formatDescriptions),
              let firstDesc = formatDescs.first
        else { return nil }

        let tcDesc: CMTimeCodeFormatDescription = firstDesc
        let subType = CMFormatDescriptionGetMediaSubType(tcDesc)
        let flags = CMTimeCodeFormatDescriptionGetTimeCodeFlags(tcDesc)
        let isDropFrame = (flags & kCMTimeCodeFlag_DropFrame) != 0
        let frameQuanta = Int(CMTimeCodeFormatDescriptionGetFrameQuanta(tcDesc))
        let frameDurCM = CMTimeCodeFormatDescriptionGetFrameDuration(tcDesc)

        // Preserve the track's native timecode frame rate/duration (e.g. 60 fps = 1/60s,
        // 59.94 DF = 1001/60000s) so 60 fps `tmcd` frame counts are converted accurately
        // before mapping to a standard LTC sync rate.
        let nativeFrameDuration: RationalTime
        let nativeExactFPS: Double
        let nativeNominalQuanta: Int
        if frameDurCM.isValid && frameDurCM.value > 0 && frameDurCM.timescale > 0 {
            nativeFrameDuration = RationalTime(numerator: frameDurCM.value, denominator: Int64(frameDurCM.timescale))
            nativeExactFPS = Double(frameDurCM.timescale) / Double(frameDurCM.value)
            nativeNominalQuanta = frameQuanta > 0 ? frameQuanta : max(1, Int(nativeExactFPS.rounded()))
        } else if frameQuanta > 0 {
            if isDropFrame && (frameQuanta == 30 || frameQuanta == 60) {
                let den: Int64 = frameQuanta == 60 ? 60_000 : 30_000
                nativeFrameDuration = RationalTime(numerator: 1_001, denominator: den)
                nativeExactFPS = Double(den) / 1_001.0
            } else {
                nativeFrameDuration = RationalTime(numerator: 1, denominator: Int64(frameQuanta))
                nativeExactFPS = Double(frameQuanta)
            }
            nativeNominalQuanta = frameQuanta
        } else {
            nativeFrameDuration = fallbackRate.frameDuration
            nativeExactFPS = fallbackRate.exactFramesPerSecond
            nativeNominalQuanta = fallbackRate.nominalFramesPerSecond
        }

        let tcFrameRate: LTCFrameRate
        if isDropFrame {
            tcFrameRate = .fps2997DropFrame
        } else {
            tcFrameRate = LTCFrameRate.recommended(for: nativeExactFPS)
        }

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            return nil
        }
        let output = AVAssetReaderTrackOutput(track: tcTrack, outputSettings: nil)
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        defer { reader.cancelReading() }

        var firstValidBuffer: (sampleBuffer: CMSampleBuffer, blockBuffer: CMBlockBuffer, byteLength: Int)?
        while let sampleBuffer = output.copyNextSampleBuffer() {
            if let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) {
                let len = CMBlockBufferGetDataLength(blockBuffer)
                if len >= 4 {
                    firstValidBuffer = (sampleBuffer, blockBuffer, len)
                    break
                }
            }
        }
        guard let (sampleBuffer, blockBuffer, byteLength) = firstValidBuffer else {
            return nil
        }
        var rawBytes = [UInt8](repeating: 0, count: byteLength)
        let status = CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: byteLength, destination: &rawBytes)
        guard status == kCMBlockBufferNoErr else { return nil }

        let rawFrameNumber: Int64
        if subType == kCMTimeCodeFormatType_TimeCode64 && byteLength >= 8 {
            var val: UInt64 = 0
            for i in 0..<8 {
                val = (val << 8) | UInt64(rawBytes[i])
            }
            rawFrameNumber = Int64(bitPattern: val)
        } else {
            let b0 = UInt32(rawBytes[0]) << 24
            let b1 = UInt32(rawBytes[1]) << 16
            let b2 = UInt32(rawBytes[2]) << 8
            let b3 = UInt32(rawBytes[3])
            let val: UInt32 = b0 | b1 | b2 | b3
            rawFrameNumber = Int64(Int32(bitPattern: val))
        }

        // Adjust back to media t=0 using the track's native frame rate if PTS > 0.
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsOffsetFrames: Int64
        if pts.isNumeric && pts.seconds.isFinite && pts.seconds > 0 {
            ptsOffsetFrames = Int64((pts.seconds * nativeExactFPS).rounded())
        } else {
            ptsOffsetFrames = 0
        }
        let nativeStartFrames = rawFrameNumber - ptsOffsetFrames
        let nativeStartRational = RationalTime(frames: nativeStartFrames, frameDuration: nativeFrameDuration)
        let exactSeconds = Double(nativeStartFrames) / nativeExactFPS

        // Convert exact native seconds into a validated SMPTETimecode at `tcFrameRate`.
        // Note: when native quanta equals tcFrameRate nominal (e.g. 24/25/29.97/30), this preserves exact frames.
        let mappedFrameIdx: Int
        if nativeNominalQuanta == tcFrameRate.nominalFramesPerSecond
            && abs(nativeExactFPS - tcFrameRate.exactFramesPerSecond) < 0.05
        {
            mappedFrameIdx = Int(nativeStartFrames)
        } else {
            mappedFrameIdx = Int((exactSeconds * tcFrameRate.exactFramesPerSecond).rounded())
        }
        let tc = SMPTETimecode.fromFrameIndex(mappedFrameIdx, frameRate: tcFrameRate)
        return EmbeddedTimecodeInfo(
            source: .quickTimeTrack,
            timecode: tc,
            frameRate: tcFrameRate,
            startTime: nativeStartRational,
            exactSecondsSinceMidnight: exactSeconds
        )
    }

    private static func extractAVAssetAudio(
        url: URL,
        maxDurationSeconds: Double?
    ) async throws -> ExtractedAudioBuffer? {
        let asset = AVURLAsset(url: url)
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        guard let audioTrack = audioTracks.first else { return nil }

        var targetRate = 48_000
        var channelCount = 1
        if let descs = try? await audioTrack.load(.formatDescriptions) {
            for desc in descs {
                if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                    if asbd.mSampleRate >= 8_000 && asbd.mSampleRate <= 192_000 {
                        targetRate = Int(asbd.mSampleRate.rounded())
                    }
                    if asbd.mChannelsPerFrame > 0 {
                        channelCount = min(Int(asbd.mChannelsPerFrame), 8)
                    }
                    break
                }
            }
        }

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw MediaInspectorError.audioExtractionFailed(error.localizedDescription)
        }

        if let maxDur = maxDurationSeconds, maxDur.isFinite, maxDur > 0 {
            let clampedDur = min(maxDur, 86_400.0)
            let endCM = CMTime(seconds: clampedDur, preferredTimescale: Int32(targetRate))
            reader.timeRange = CMTimeRange(start: .zero, duration: endCM)
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetRate,
            AVNumberOfChannelsKey: channelCount,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw MediaInspectorError.audioExtractionFailed("Cannot attach audio reader output")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw MediaInspectorError.audioExtractionFailed(reader.error?.localizedDescription ?? "startReading failed")
        }

        var channels = Array(repeating: [Float](), count: channelCount)
        let maxFrames: Int? = maxDurationSeconds.flatMap { dur in
            guard dur.isFinite, dur > 0 else { return nil }
            let clamped = min(dur, 86_400.0)
            return Int((clamped * Double(targetRate)).rounded())
        }

        while reader.status == .reading {
            guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let byteLen = CMBlockBufferGetDataLength(blockBuffer)
            guard byteLen >= 4 else { continue }

            // Preserve sample buffer presentation timestamps relative to the asset timeline (t = 0).
            // If audio starts after video (e.g., +500 ms) or has edit-list gaps, zero-pad up to PTS.
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            var trimLeadingFrames = 0
            if pts.isNumeric && pts.seconds.isFinite {
                let ptsSampleIndex = Int((pts.seconds * Double(targetRate)).rounded())
                let currentCount = channels[0].count
                if ptsSampleIndex > currentCount {
                    let targetPadEnd = maxFrames.map { min($0, ptsSampleIndex) } ?? ptsSampleIndex
                    let gapCount = targetPadEnd - currentCount
                    if gapCount > 0 {
                        let zeros = [Float](repeating: 0, count: gapCount)
                        for ch in 0..<channelCount {
                            channels[ch].append(contentsOf: zeros)
                        }
                    }
                    if let maxFrames, channels[0].count >= maxFrames {
                        reader.cancelReading()
                        break
                    }
                } else if ptsSampleIndex < currentCount {
                    trimLeadingFrames = currentCount - ptsSampleIndex
                }
            }

            var data = Data(count: byteLen)
            let status = data.withUnsafeMutableBytes { ptr in
                CMBlockBufferCopyDataBytes(
                    blockBuffer,
                    atOffset: 0,
                    dataLength: byteLen,
                    destination: ptr.baseAddress!
                )
            }
            guard status == kCMBlockBufferNoErr else { continue }
            let floatCount = byteLen / MemoryLayout<Float>.size
            let framesInBuffer = floatCount / channelCount
            if trimLeadingFrames >= framesInBuffer {
                continue
            }
            data.withUnsafeBytes { raw in
                let floats = raw.bindMemory(to: Float.self)
                for f in trimLeadingFrames..<framesInBuffer {
                    if let maxFrames, channels[0].count >= maxFrames { break }
                    for ch in 0..<channelCount {
                        channels[ch].append(floats[f * channelCount + ch])
                    }
                }
            }
            if let maxFrames, channels[0].count >= maxFrames {
                reader.cancelReading()
                break
            }
        }

        if reader.status == .failed {
            throw MediaInspectorError.audioExtractionFailed(reader.error?.localizedDescription ?? "AVAssetReader failed")
        }

        return ExtractedAudioBuffer(sampleRate: targetRate, channels: channels)
    }

    // MARK: - Broadcast Wave / WAV Inspection & Fast-Path PCM Reader

    private struct ParsedWAV {
        let sampleRate: Int
        let channelCount: Int
        let frameCount: Int
        let bwfTimeReferenceSamples: UInt64?
        let bwfOriginator: String?
        let channels: [[Float]]
    }

    private static func inspectWAV(
        url: URL,
        sidecar: ClipTimecodeSidecar?,
        fallbackFrameRate: LTCFrameRate
    ) throws -> InspectedMediaClip {
        let parsed = try parseWAVFile(at: url, decodePCM: false, maxDurationSeconds: nil)
        let durationSeconds = parsed.sampleRate > 0 ? Double(parsed.frameCount) / Double(parsed.sampleRate) : 0

        var embeddedTC: EmbeddedTimecodeInfo?
        if let timeRef = parsed.bwfTimeReferenceSamples, parsed.sampleRate > 0 {
            let secondsSinceMidnight = Double(timeRef) / Double(parsed.sampleRate)
            let frameIndex = Int((secondsSinceMidnight * fallbackFrameRate.exactFramesPerSecond).rounded())
            let tc = SMPTETimecode.fromFrameIndex(frameIndex, frameRate: fallbackFrameRate)
            embeddedTC = EmbeddedTimecodeInfo(
                source: .broadcastWaveBEXT,
                timecode: tc,
                frameRate: fallbackFrameRate,
                startTime: RationalTime(numerator: Int64(timeRef), denominator: Int64(parsed.sampleRate)),
                exactSecondsSinceMidnight: secondsSinceMidnight
            )
        } else if let sidecar {
            embeddedTC = resolveSidecarTimecode(sidecar, fallbackRate: fallbackFrameRate)
        }

        let vendor = sidecar?.vendor ?? detectVendor(
            fileName: url.lastPathComponent,
            make: nil,
            model: nil,
            software: nil,
            description: nil,
            originator: parsed.bwfOriginator,
            isAudioOnly: true
        )

        return InspectedMediaClip(
            url: url,
            fileName: url.lastPathComponent,
            vendor: vendor,
            make: parsed.bwfOriginator,
            model: nil,
            titleMetadata: nil,
            descriptionMetadata: parsed.bwfOriginator,
            creationDateUTC: nil,
            durationSeconds: durationSeconds,
            hasVideo: false,
            videoWidth: nil,
            videoHeight: nil,
            nominalFrameRate: nil,
            hasAudio: true,
            audioSampleRate: parsed.sampleRate,
            audioChannelCount: parsed.channelCount,
            embeddedTimecode: embeddedTC,
            sidecarAngleHint: sidecar?.angleName,
            sidecarCameraIDHint: sidecar?.cameraID
        )
    }

    private static func parseWAVFile(
        at url: URL,
        decodePCM: Bool,
        maxDurationSeconds: Double?
    ) throws -> ParsedWAV {
        // Stream chunk headers via FileHandle so multi-GB Broadcast Wave files never load full PCM
        // during metadata inspection or bounded-window audio extraction.
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let fileSize = try handle.seekToEnd()
        guard fileSize >= 44 else {
            throw MediaInspectorError.invalidWAV("WAV file smaller than 44 bytes in \(url.lastPathComponent)")
        }
        try handle.seek(toOffset: 0)
        guard let header = try handle.read(upToCount: 12), header.count == 12,
              String(data: header[0..<4], encoding: .ascii) == "RIFF",
              String(data: header[8..<12], encoding: .ascii) == "WAVE"
        else {
            throw MediaInspectorError.invalidWAV("Missing RIFF/WAVE header in \(url.lastPathComponent)")
        }

        var offset: UInt64 = 12
        var audioFormat: UInt16?
        var channelCount: Int?
        var sampleRate: Int?
        var bitsPerSample: Int?
        var bwfTimeRef: UInt64?
        var bwfOriginator: String?
        var pcmOffset: UInt64?
        var pcmSize: UInt64?

        while offset + 8 <= fileSize {
            try handle.seek(toOffset: offset)
            guard let chunkHeader = try handle.read(upToCount: 8), chunkHeader.count == 8 else {
                break
            }
            let chunkID = String(data: chunkHeader[0..<4], encoding: .ascii) ?? ""
            let chunkSize = UInt64(readUInt32LE(chunkHeader, at: 4))
            let bodyStart = offset + 8
            let bodyEnd = bodyStart + chunkSize
            guard bodyEnd <= fileSize else {
                throw MediaInspectorError.invalidWAV("Truncated chunk '\(chunkID)' in \(url.lastPathComponent)")
            }

            if chunkID == "fmt " {
                guard chunkSize >= 16 else {
                    throw MediaInspectorError.invalidWAV("fmt chunk smaller than 16 bytes")
                }
                let readLen = Int(min(chunkSize, 64))
                guard let body = try handle.read(upToCount: readLen), body.count >= 16 else {
                    throw MediaInspectorError.invalidWAV("Unable to read fmt chunk")
                }
                var fmt = readUInt16LE(body, at: 0)
                let ch = Int(readUInt16LE(body, at: 2))
                let sr = Int(readUInt32LE(body, at: 4))
                let bps = Int(readUInt16LE(body, at: 14))
                if fmt == 0xFFFE && body.count >= 40 {
                    fmt = readUInt16LE(body, at: 24)
                }
                audioFormat = fmt
                channelCount = ch
                sampleRate = sr
                bitsPerSample = bps
            } else if chunkID == "bext" && chunkSize >= 346 {
                let readLen = Int(min(chunkSize, 360))
                if let body = try handle.read(upToCount: readLen), body.count >= 346 {
                    let low = UInt64(readUInt32LE(body, at: 338))
                    let high = UInt64(readUInt32LE(body, at: 342))
                    bwfTimeRef = (high << 32) | low
                    let origSlice = body[256..<288]
                    let trimmed = origSlice.prefix(while: { $0 != 0 })
                    if let s = String(data: Data(trimmed), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !s.isEmpty
                    {
                        bwfOriginator = s
                    }
                }
            } else if chunkID == "data" {
                pcmOffset = bodyStart
                pcmSize = chunkSize
            }

            offset = bodyEnd + (chunkSize % 2)
        }

        guard let fmt = audioFormat, (fmt == 1 || fmt == 3),
              let ch = channelCount, ch > 0, ch <= 16,
              let sr = sampleRate, sr > 0,
              let bps = bitsPerSample, (bps == 16 || bps == 24 || bps == 32),
              let dataStart = pcmOffset,
              let dataByteCount = pcmSize
        else {
            throw MediaInspectorError.invalidWAV("Unsupported WAV encoding in \(url.lastPathComponent)")
        }

        let bytesPerSample = bps / 8
        let bytesPerFrame = ch * bytesPerSample
        guard bytesPerFrame > 0 else {
            throw MediaInspectorError.invalidWAV("Invalid bytesPerFrame")
        }
        let totalFrames = Int(min(UInt64(Int.max), dataByteCount / UInt64(bytesPerFrame)))
        guard decodePCM else {
            return ParsedWAV(
                sampleRate: sr,
                channelCount: ch,
                frameCount: totalFrames,
                bwfTimeReferenceSamples: bwfTimeRef,
                bwfOriginator: bwfOriginator,
                channels: []
            )
        }

        let frameLimit: Int
        if let maxDur = maxDurationSeconds, maxDur.isFinite, maxDur > 0 {
            let clamped = min(maxDur, 86_400.0)
            frameLimit = min(totalFrames, Int((clamped * Double(sr)).rounded()))
        } else {
            frameLimit = totalFrames
        }

        let bytesToRead = frameLimit * bytesPerFrame
        try handle.seek(toOffset: dataStart)
        let pcmData = (try handle.read(upToCount: bytesToRead)) ?? Data()
        let actualFrames = pcmData.count / bytesPerFrame

        var channels = Array(repeating: [Float](repeating: 0, count: actualFrames), count: ch)
        pcmData.withUnsafeBytes { raw in
            for frame in 0..<actualFrames {
                let frameOffset = frame * bytesPerFrame
                for c in 0..<ch {
                    let pos = frameOffset + c * bytesPerSample
                    let val: Float
                    if fmt == 3 && bps == 32 {
                        let bits = Self.readUInt32LE(raw, at: pos)
                        val = Float(bitPattern: bits)
                    } else if bps == 16 {
                        let lo = UInt16(raw[pos])
                        let hi = UInt16(raw[pos + 1]) << 8
                        let signed = Int16(bitPattern: lo | hi)
                        val = Float(signed) / 32_768.0
                    } else if bps == 24 {
                        let b0 = Int32(raw[pos])
                        let b1 = Int32(raw[pos + 1]) << 8
                        let b2 = Int32(raw[pos + 2]) << 16
                        var v: Int32 = b0 | b1 | b2
                        if (v & 0x0080_0000) != 0 { v |= Int32(bitPattern: 0xFF00_0000) }
                        val = Float(v) / 8_388_608.0
                    } else {
                        let bits = Self.readUInt32LE(raw, at: pos)
                        val = Float(Int32(bitPattern: bits)) / 2_147_483_648.0
                    }
                    channels[c][frame] = val.isFinite ? val : 0
                }
            }
        }

        return ParsedWAV(
            sampleRate: sr,
            channelCount: ch,
            frameCount: totalFrames,
            bwfTimeReferenceSamples: bwfTimeRef,
            bwfOriginator: bwfOriginator,
            channels: channels
        )
    }

    // MARK: - Sidecar Helpers

    /// Candidate per-clip `.tc.json` sidecar paths supported for `clipURL`.
    public static func sidecarCandidateURLs(for clipURL: URL) -> [URL] {
        [
            clipURL.appendingPathExtension("tc.json"),
            clipURL.deletingPathExtension().appendingPathExtension("tc.json"),
        ]
    }

    private static func loadClipSidecarIfPresent(for clipURL: URL) -> ClipTimecodeSidecar? {
        for candidate in sidecarCandidateURLs(for: clipURL) where FileManager.default.fileExists(atPath: candidate.path) {
            if let data = try? Data(contentsOf: candidate),
               let decoded = try? JSONDecoder().decode(ClipTimecodeSidecar.self, from: data)
            {
                return decoded
            }
        }
        return nil
    }

    private static func resolveSidecarTimecode(
        _ sidecar: ClipTimecodeSidecar,
        fallbackRate: LTCFrameRate
    ) -> EmbeddedTimecodeInfo? {
        let rate = sidecar.frameRate.flatMap { LTCFrameRate.parse($0) } ?? fallbackRate
        guard let tc = try? SMPTETimecode.parse(sidecar.startTimecode, frameRate: rate) else {
            return nil
        }
        return EmbeddedTimecodeInfo(
            source: .clipSidecarFile,
            timecode: tc,
            frameRate: rate,
            startTime: tc.rationalTime(for: rate)
        )
    }

    private static func parseISO8601(_ str: String) -> Date? {
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = frac.date(from: str) { return d }
        let std = ISO8601DateFormatter()
        std.formatOptions = [.withInternetDateTime]
        return std.date(from: str)
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        let lo = UInt16(data[offset])
        let hi = UInt16(data[offset + 1]) << 8
        return lo | hi
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        let b0 = UInt32(data[offset])
        let b1 = UInt32(data[offset + 1]) << 8
        let b2 = UInt32(data[offset + 2]) << 16
        let b3 = UInt32(data[offset + 3]) << 24
        return b0 | b1 | b2 | b3
    }

    private static func readUInt32LE(_ raw: UnsafeRawBufferPointer, at offset: Int) -> UInt32 {
        let b0 = UInt32(raw[offset])
        let b1 = UInt32(raw[offset + 1]) << 8
        let b2 = UInt32(raw[offset + 2]) << 16
        let b3 = UInt32(raw[offset + 3]) << 24
        return b0 | b1 | b2 | b3
    }
}
