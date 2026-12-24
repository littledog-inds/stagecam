import Foundation
#if canImport(AVFoundation)
import AVFoundation
#endif
#if canImport(CoreMedia)
import CoreMedia
#endif

/// Severity tier returned by local device storage preflight checks.
public enum StoragePreflightSeverity: String, Equatable, Hashable, Sendable {
    case ok
    case warning
    case blocked
}

/// Result of preflight free-space evaluation before downloading one or more clips.
public struct StoragePreflightResult: Equatable, Sendable {
    public var availableBytes: UInt64?
    public var estimatedRequiredBytes: UInt64?
    public var severity: StoragePreflightSeverity
    public var message: String?
    public var suggestsProxy: Bool

    public init(
        availableBytes: UInt64?,
        estimatedRequiredBytes: UInt64?,
        severity: StoragePreflightSeverity,
        message: String? = nil,
        suggestsProxy: Bool = false
    ) {
        self.availableBytes = availableBytes
        self.estimatedRequiredBytes = estimatedRequiredBytes
        self.severity = severity
        self.message = message
        self.suggestsProxy = suggestsProxy
    }
}

/// Pure storage preflight evaluator protecting 64 GB iPads from filling local disk.
public enum DeviceStoragePreflight {
    /// Minimum free headroom always preserved on the iPad (1 GiB).
    public static let defaultMinimumHeadroomBytes: UInt64 = 1_073_741_824
    /// Tight-space warning threshold remaining after download (4 GiB).
    public static let defaultLowSpaceWarningBytes: UInt64 = 4_294_967_296

    /// Queries the iPad/Mac home volume using `volumeAvailableCapacityForImportantUsageKey`
    /// (falling back to `volumeAvailableCapacityKey` when unavailable).
    public static func systemAvailableCapacityBytes() -> UInt64? {
        let homeURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        guard let values = try? homeURL.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ]) else {
            return nil
        }
        if let important = values.volumeAvailableCapacityForImportantUsage, important >= 0 {
            return UInt64(important)
        }
        if let standard = values.volumeAvailableCapacity, standard >= 0 {
            return UInt64(standard)
        }
        return nil
    }

    /// Evaluates whether downloading `requiredBytes` at `quality` leaves safe headroom.
    public static func evaluate(
        availableBytes: UInt64?,
        requiredBytes: UInt64?,
        quality: OffloadQuality,
        willRemuxMetadata: Bool = false,
        minimumHeadroomBytes: UInt64 = defaultMinimumHeadroomBytes,
        lowSpaceWarningBytes: UInt64 = defaultLowSpaceWarningBytes
    ) -> StoragePreflightResult {
        // Lossless passthrough metadata remux writes a temporary sibling copy before replacing.
        let effectiveRequired: UInt64?
        if let requiredBytes {
            if willRemuxMetadata {
                let (doubled, overflow) = requiredBytes.multipliedReportingOverflow(by: 2)
                effectiveRequired = overflow ? UInt64.max : doubled
            } else {
                effectiveRequired = requiredBytes
            }
        } else {
            effectiveRequired = nil
        }

        guard let availableBytes else {
            return StoragePreflightResult(
                availableBytes: nil,
                estimatedRequiredBytes: effectiveRequired,
                severity: .ok,
                message: nil,
                suggestsProxy: false
            )
        }

        let suggestProxy = (quality == .original)

        if let effectiveRequired {
            let (neededWithHeadroom, overflow) = effectiveRequired.addingReportingOverflow(minimumHeadroomBytes)
            let floorBytes = overflow ? UInt64.max : neededWithHeadroom
            if availableBytes < floorBytes {
                let availStr = CameraMediaClip.formatByteCount(availableBytes)
                let reqStr = CameraMediaClip.formatByteCount(effectiveRequired)
                let tip = suggestProxy
                    ? "Switch to .LRF Proxy or export directly to a USB-C SSD."
                    : "Free space on this iPad or export to a USB-C SSD."
                return StoragePreflightResult(
                    availableBytes: availableBytes,
                    estimatedRequiredBytes: effectiveRequired,
                    severity: .blocked,
                    message: "Only \(availStr) free on iPad (need \(reqStr) + 1 GB headroom). \(tip)",
                    suggestsProxy: suggestProxy
                )
            }
            let remainingAfter = availableBytes - effectiveRequired
            if remainingAfter < lowSpaceWarningBytes {
                let remStr = CameraMediaClip.formatByteCount(remainingAfter)
                let tip = suggestProxy
                    ? "Consider .LRF Proxy to save space or move files to a USB-C SSD."
                    : "Consider exporting to Files / USB-C SSD and clearing local cache afterwards."
                return StoragePreflightResult(
                    availableBytes: availableBytes,
                    estimatedRequiredBytes: effectiveRequired,
                    severity: .warning,
                    message: "Storage is tight (\(remStr) would remain). \(tip)",
                    suggestsProxy: suggestProxy
                )
            }
            return StoragePreflightResult(
                availableBytes: availableBytes,
                estimatedRequiredBytes: effectiveRequired,
                severity: .ok,
                message: nil,
                suggestsProxy: false
            )
        } else {
            if availableBytes < minimumHeadroomBytes {
                let availStr = CameraMediaClip.formatByteCount(availableBytes)
                return StoragePreflightResult(
                    availableBytes: availableBytes,
                    estimatedRequiredBytes: nil,
                    severity: .blocked,
                    message: "Critically low iPad storage (\(availStr) free). Free space before offloading clips.",
                    suggestsProxy: suggestProxy
                )
            }
            if availableBytes < lowSpaceWarningBytes {
                let availStr = CameraMediaClip.formatByteCount(availableBytes)
                let tip = suggestProxy
                    ? "Use .LRF Proxy or offload to a USB-C SSD."
                    : "Export to Files / USB-C SSD and clear local cache afterwards."
                return StoragePreflightResult(
                    availableBytes: availableBytes,
                    estimatedRequiredBytes: nil,
                    severity: .warning,
                    message: "Low iPad storage (\(availStr) free). \(tip)",
                    suggestsProxy: suggestProxy
                )
            }
            return StoragePreflightResult(
                availableBytes: availableBytes,
                estimatedRequiredBytes: nil,
                severity: .ok,
                message: nil,
                suggestsProxy: false
            )
        }
    }
}

/// A candidate `ShowTakeSidecar` matched against a camera's recording interval for a clip.
public struct TakeSidecarMatchCandidate: Equatable, Identifiable, Sendable {
    public var id: UUID { take.id }
    public let take: ShowTakeSidecar
    public let camera: TakeCameraRecord
    public let intervalStart: Date
    public let intervalEnd: Date
    public let overlapSeconds: TimeInterval
    public let boundaryGapSeconds: TimeInterval

    public var isDirectIntervalMatch: Bool {
        boundaryGapSeconds == 0
    }

    public init(
        take: ShowTakeSidecar,
        camera: TakeCameraRecord,
        intervalStart: Date,
        intervalEnd: Date,
        overlapSeconds: TimeInterval,
        boundaryGapSeconds: TimeInterval
    ) {
        self.take = take
        self.camera = camera
        self.intervalStart = intervalStart
        self.intervalEnd = intervalEnd
        self.overlapSeconds = overlapSeconds
        self.boundaryGapSeconds = boundaryGapSeconds
    }
}

/// Resolution produced by `TakeSidecarMatcher.resolve(clip:in:toleranceSeconds:)`.
/// Ambiguous multi-take matches require explicit operator confirmation before metadata/GPS injection.
public enum TakeSidecarMatchResolution: Equatable, Sendable {
    case none
    case unambiguous(TakeSidecarMatchCandidate)
    case ambiguous(candidates: [TakeSidecarMatchCandidate])

    public var unambiguousCandidate: TakeSidecarMatchCandidate? {
        if case .unambiguous(let candidate) = self { return candidate }
        return nil
    }

    public var candidates: [TakeSidecarMatchCandidate] {
        switch self {
        case .none: []
        case .unambiguous(let candidate): [candidate]
        case .ambiguous(let candidates): candidates
        }
    }

    public var isAmbiguous: Bool {
        if case .ambiguous = self { return true }
        return false
    }
}

/// Matches an offloaded camera clip to its corresponding `ShowTakeSidecar` ONLY when both the
/// exact camera UUID AND per-camera recording interval (`startedAtUTC..stoppedAtUTC`) match.
/// Prefers direct interval overlap (accurately matching split clips inside long takes) over
/// tolerance-margin hits, and flags ambiguous multi-take matches so automatic GPS injection is
/// skipped until the operator explicitly confirms the take.
public enum TakeSidecarMatcher {
    public static func resolve(
        clip: CameraMediaClip,
        in takes: [ShowTakeSidecar],
        toleranceSeconds: TimeInterval = 120
    ) -> TakeSidecarMatchResolution {
        guard let clipDate = clip.createdAt, !takes.isEmpty else { return .none }
        let safeTolerance = max(0, toleranceSeconds.isFinite ? toleranceSeconds : 0)
        let clipDuration: TimeInterval
        if let rawDur = clip.durationSeconds, rawDur.isFinite, rawDur > 0 {
            clipDuration = rawDur
        } else {
            clipDuration = 0
        }
        let clipStart = clipDate
        let clipEnd = clipDate.addingTimeInterval(clipDuration)

        var directMatches: [TakeSidecarMatchCandidate] = []
        var marginMatches: [TakeSidecarMatchCandidate] = []

        for take in takes {
            guard let camRecord = take.cameras.first(where: { $0.cameraID == clip.cameraID }) else {
                continue
            }
            let intervalStart = camRecord.startedAtUTC ?? take.startedAtUTC
            let fallbackEnd = intervalStart.addingTimeInterval(max(clipDuration, 60))
            let rawIntervalEnd = camRecord.stoppedAtUTC ?? take.stoppedAtUTC ?? fallbackEnd
            let intervalEnd = max(intervalStart, rawIntervalEnd)

            let overlaps: Bool
            let overlapSeconds: TimeInterval
            let boundaryGapSeconds: TimeInterval
            if clipDuration > 0 && intervalEnd > intervalStart {
                let overlapStart = max(clipStart, intervalStart)
                let overlapEnd = min(clipEnd, intervalEnd)
                let duration = overlapEnd.timeIntervalSince(overlapStart)
                overlaps = duration > 0
                overlapSeconds = max(0, duration)
            } else {
                overlaps = (clipStart >= intervalStart && clipStart <= intervalEnd)
                overlapSeconds = 0
            }
            if overlaps {
                boundaryGapSeconds = 0
            } else if clipStart < intervalStart {
                // Non-overlapping pre-take clip: measure from clipStart so a long independent
                // earlier recording whose tail merely touches or ends near take start never attaches.
                boundaryGapSeconds = intervalStart.timeIntervalSince(clipStart)
            } else {
                boundaryGapSeconds = clipStart.timeIntervalSince(intervalEnd)
            }

            guard boundaryGapSeconds <= safeTolerance else { continue }

            let candidate = TakeSidecarMatchCandidate(
                take: take,
                camera: camRecord,
                intervalStart: intervalStart,
                intervalEnd: intervalEnd,
                overlapSeconds: overlapSeconds,
                boundaryGapSeconds: boundaryGapSeconds
            )
            if overlaps {
                directMatches.append(candidate)
            } else {
                marginMatches.append(candidate)
            }
        }

        if directMatches.count == 1 {
            return .unambiguous(directMatches[0])
        }
        if directMatches.count > 1 {
            let sorted = directMatches.sorted { lhs, rhs in
                if lhs.overlapSeconds != rhs.overlapSeconds {
                    return lhs.overlapSeconds > rhs.overlapSeconds
                }
                let lStartDist = abs(clipStart.timeIntervalSince(lhs.intervalStart))
                let rStartDist = abs(clipStart.timeIntervalSince(rhs.intervalStart))
                if lStartDist != rStartDist {
                    return lStartDist < rStartDist
                }
                if lhs.take.startedAtUTC != rhs.take.startedAtUTC {
                    return lhs.take.startedAtUTC < rhs.take.startedAtUTC
                }
                return lhs.take.id.uuidString < rhs.take.id.uuidString
            }
            return .ambiguous(candidates: sorted)
        }

        if marginMatches.count == 1 {
            return .unambiguous(marginMatches[0])
        }
        if marginMatches.count > 1 {
            let sorted = marginMatches.sorted { lhs, rhs in
                if lhs.boundaryGapSeconds != rhs.boundaryGapSeconds {
                    return lhs.boundaryGapSeconds < rhs.boundaryGapSeconds
                }
                let lStartDist = abs(clipStart.timeIntervalSince(lhs.intervalStart))
                let rStartDist = abs(clipStart.timeIntervalSince(rhs.intervalStart))
                if lStartDist != rStartDist {
                    return lStartDist < rStartDist
                }
                if lhs.take.startedAtUTC != rhs.take.startedAtUTC {
                    return lhs.take.startedAtUTC < rhs.take.startedAtUTC
                }
                return lhs.take.id.uuidString < rhs.take.id.uuidString
            }
            return .ambiguous(candidates: sorted)
        }

        return .none
    }

    /// Returns a matched `(take, camera)` pair ONLY when the match is unambiguous.
    /// Returns `nil` for `.none` or `.ambiguous` matches so automatic tagging/GPS never guesses.
    public static func match(
        clip: CameraMediaClip,
        in takes: [ShowTakeSidecar],
        toleranceSeconds: TimeInterval = 120
    ) -> (take: ShowTakeSidecar, camera: TakeCameraRecord?)? {
        switch resolve(clip: clip, in: takes, toleranceSeconds: toleranceSeconds) {
        case .unambiguous(let candidate):
            return (candidate.take, candidate.camera)
        case .none, .ambiguous:
            return nil
        }
    }
}

/// Metadata actually embedded inside a completed, ready-to-export local clip on disk.
/// Stored alongside the persisted ready index so UI badges always reflect the exported file

/// Named default lossless metadata injector (avoids `swiftlang/swift#92017` closure-literal async default).
public func defaultLosslessMediaMetadataInject(
    sourceURL: URL,
    destinationURL: URL,
    take: ShowTakeSidecar,
    camera: TakeCameraRecord?
) async throws {
    #if canImport(AVFoundation)
    try await LosslessVideoMetadataInjector.injectLosslessly(
        sourceURL: sourceURL,
        destinationURL: destinationURL,
        take: take,
        camera: camera,
        fileType: .mov
    )
    #else
    throw MediaOffloadError.transferFailed("AVFoundation is unavailable on this platform.")
    #endif
}

/// Named default context-aware lossless metadata injector (avoids Swift 6.2 closure-literal async defaults).
/// Routes through `QuickTimeMovieStampingEngine` so stamped `.mov` clips carry verified SMPTE `tmcd`
/// (only when policy allows AND uncertainty is within threshold), clip-relative QuickTime `chap`
/// chapter tracks, and ProApps studio metadata without re-encoding or breaking vendor tracks.
public func defaultContextualLosslessMediaMetadataInject(
    sourceURL: URL,
    destinationURL: URL,
    take: ShowTakeSidecar,
    camera: TakeCameraRecord?,
    clipContext: ClipMetadataContext,
    preferences: VideoMetadataPreferences?,
    allowGPSInVideo: Bool
) async throws {
    #if canImport(AVFoundation) && canImport(CoreMedia)
    let effectivePrefs = preferences ?? take.metadataPolicy?.asVideoMetadataPreferences ?? .nleMulticam
    let tcRequest = buildVerifiedTimecodeStampRequest(
        take: take,
        camera: camera,
        preferences: effectivePrefs
    )
    let studio = QuickTimeStudioMetadata.build(
        take: take,
        camera: camera,
        originalFileName: sourceURL.lastPathComponent
    )
    let request = QuickTimeStampRequest(
        take: take,
        camera: camera,
        clipContext: clipContext,
        preferences: effectivePrefs,
        allowGPSInVideo: allowGPSInVideo,
        timecode: tcRequest,
        chapters: [],
        studioMetadata: studio
    )
    _ = try await QuickTimeMovieStampingEngine.stamp(
        sourceURL: sourceURL,
        destinationURL: destinationURL,
        request: request
    )
    #else
    throw MediaOffloadError.transferFailed("AVFoundation is unavailable on this platform.")
    #endif
}

private func buildVerifiedTimecodeStampRequest(
    take: ShowTakeSidecar,
    camera: TakeCameraRecord?,
    preferences: VideoMetadataPreferences
) -> QuickTimeTimecodeStampRequest? {
    guard preferences.sync.timecodePolicy == .generateWhenVerified,
          let camera,
          let rawTC = camera.timecodeAtStart?.trimmingCharacters(in: .whitespacesAndNewlines),
          !rawTC.isEmpty
    else {
        return nil
    }
    let rate = camera.frameRate.map { QuickTimeTimecodeRate.resolve(fps: $0, preferDropFrame: rawTC.contains(";")) }
        ?? FCPXMLTakeExporter.resolvedFrameRate(for: take)
    guard let parsedTC = try? QuickTimeSMPTETimecode.parse(rawTC, rate: rate) else {
        return nil
    }
    let source: QuickTimeTimecodeSource
    let uncertaintyMs: Double
    if let explicitSource = camera.timecodeSource, let explicitUnc = camera.timecodeUncertaintyMs {
        source = explicitSource
        uncertaintyMs = explicitUnc
    } else if let jamCam = take.timecodeJam?.record(for: camera.cameraID),
              jamCam.status == .verified,
              let offsetMs = jamCam.offsetMilliseconds
    {
        source = .hardwareVerified
        uncertaintyMs = abs(offsetMs)
    } else {
        // Honest fallback: unverified timecode stays in sidecar only.
        source = .sidecarFallback
        uncertaintyMs = .infinity
    }
    return QuickTimeTimecodeStampRequest(
        startTimecode: parsedTC,
        rate: rate,
        source: source,
        uncertaintyMs: uncertaintyMs
    )
}

/// Coordinator enforcing recording-safety guardrails, preflight free-space checks, streaming
/// downloads with pause/cancel/resume, and optional lossless take-metadata tagging.
