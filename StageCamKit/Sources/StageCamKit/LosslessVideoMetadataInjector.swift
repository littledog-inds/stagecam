import Foundation
#if canImport(AVFoundation)
import AVFoundation
#endif

/// take each carry their true clip start UTC timestamp and clip-relative cue offsets (dropping
/// any cues outside `[clipStartUTC, clipEndUTC]`).
public struct ClipMetadataContext: Equatable, Hashable, Sendable {
    public var clipStartUTC: Date?
    public var clipDurationSeconds: Double?

    public init(clipStartUTC: Date? = nil, clipDurationSeconds: Double? = nil) {
        self.clipStartUTC = clipStartUTC
        if let dur = clipDurationSeconds, dur.isFinite, dur > 0 {
            self.clipDurationSeconds = dur
        } else {
            self.clipDurationSeconds = nil
        }
    }

    /// Upper bound of the clip window (`clipStartUTC + clipDurationSeconds`), when both are known.
    public var clipEndUTC: Date? {
        guard let clipStartUTC, let clipDurationSeconds else { return nil }
        return clipStartUTC.addingTimeInterval(clipDurationSeconds)
    }
}

/// A cue marker projected into a specific clip's relative timeline (`markerUTC - clipStartUTC`).
public struct ClipRelativeCue: Equatable, Hashable, Sendable {
    public let offsetSeconds: Double
    public let marker: ShowCueMarker

    public init(offsetSeconds: Double, marker: ShowCueMarker) {
        self.offsetSeconds = offsetSeconds
        self.marker = marker
    }
}

#if canImport(AVFoundation)
/// Losslessly remuxes an existing `.mov` or `.mp4` clip using `AVAssetExportPresetPassthrough`
/// (zero video/audio re-encoding) to embed QuickTime/MP4 show title, camera angle/model/firmware,
/// clip-relative creation date, clip-relative cue markers summary, and opt-in ISO-6709 GPS location
/// while merging existing source camera metadata (and stripping source location keys when GPS is off).
public enum LosslessVideoMetadataInjector {
    public enum InjectionError: LocalizedError, Equatable {
        case sameSourceAndDestination
        case cannotCreateExportSession
        case unsupportedFileType
        case exportFailed(String)

        public var errorDescription: String? {
            switch self {
            case .sameSourceAndDestination:
                "Destination must be a separate file path from the source clip."
            case .cannotCreateExportSession:
                "Could not initialize lossless passthrough export session."
            case .unsupportedFileType:
                "Output container type is not supported for passthrough export."
            case .exportFailed(let reason):
                "Lossless metadata injection failed: \(reason)"
            }
        }
    }

    /// Computes clip-relative cue offsets (`marker.timestampUTC - clipStartUTC`), strictly dropping
    /// any cue that occurred before `clipStartUTC` or after `clipEndUTC` (when known) as well as
    /// cue categories filtered out by `cuePreferences`.
    public static func clipRelativeCues(
        for take: ShowTakeSidecar,
        clipStartUTC: Date,
        clipEndUTC: Date? = nil,
        cuePreferences: VideoMetadataCuePreferences? = nil
    ) -> [ClipRelativeCue] {
        var results: [ClipRelativeCue] = []
        for marker in take.markers {
            if let cuePreferences, !cuePreferences.includes(cueType: marker.effectiveCueType) {
                continue
            }
            let offset = marker.timestampUTC.timeIntervalSince(clipStartUTC)
            guard offset.isFinite, offset >= 0 else { continue }
            if let clipEndUTC, marker.timestampUTC > clipEndUTC {
                continue
            }
            results.append(ClipRelativeCue(offsetSeconds: offset, marker: marker))
        }
        return results
    }

    /// Identifies any AVFoundation metadata item carrying GPS coordinates, location names/notes,
    /// or compass/direction metadata so source location atoms are stripped whenever GPS video
    /// embedding is disabled.
    public static func isLocationMetadataItem(_ item: AVMetadataItem) -> Bool {
        if item.commonKey == .commonKeyLocation {
            return true
        }
        if let identifier = item.identifier {
            switch identifier {
            case .commonIdentifierLocation,
                 .quickTimeMetadataLocationISO6709,
                 .quickTimeMetadataLocationName,
                 .quickTimeMetadataLocationNote,
                 .quickTimeMetadataLocationRole,
                 .quickTimeMetadataLocationBody,
                 .quickTimeMetadataLocationDate,
                 .quickTimeMetadataLocationHorizontalAccuracyInMeters,
                 .quickTimeUserDataLocationISO6709,
                 .quickTimeMetadataDirectionFacing,
                 .quickTimeMetadataDirectionMotion:
                return true
            default:
                let raw = identifier.rawValue.lowercased()
                if raw.contains("location")
                    || raw.contains("gps")
                    || raw.contains("loci")
                    || raw.contains("©xyz")
                    || raw.contains("%a9xyz")
                    || raw.contains("+xyz")
                    || raw.contains("direction.facing")
                    || raw.contains("direction.motion")
                {
                    return true
                }
            }
        }
        if let metadataKey = item.key as? AVMetadataKey {
            switch metadataKey {
            case .commonKeyLocation,
                 .quickTimeMetadataKeyLocationISO6709,
                 .quickTimeMetadataKeyLocationName,
                 .quickTimeMetadataKeyLocationNote,
                 .quickTimeMetadataKeyLocationRole,
                 .quickTimeMetadataKeyLocationBody,
                 .quickTimeMetadataKeyLocationDate,
                 .quickTimeUserDataKeyLocationISO6709,
                 .quickTimeMetadataKeyDirectionFacing,
                 .quickTimeMetadataKeyDirectionMotion:
                return true
            default:
                break
            }
        }
        if let fourCC = item.key as? NSNumber {
            let code = fourCC.uint32Value
            // QuickTime `©xyz` (0xA978797A) and ISO 14496-12 `loci` (0x6C6F6369) location atoms.
            if code == 0xA978797A || code == 0x6C6F6369 {
                return true
            }
        }
        if let stringKey = item.key as? String {
            let lower = stringKey.lowercased()
            if lower.contains("location") || lower.contains("©xyz") || lower.contains("loci") || lower.contains("gps") {
                return true
            }
        }
        return false
    }

    /// Merges existing source camera metadata items with newly generated StageCam metadata items:
    /// - Preserves unrelated source camera metadata (make, model, software, vendor tags).
    /// - Replaces source items whose identifier or common key collides with `newItems`.
    /// - Strictly strips ALL source and new location metadata items when `allowLocation == false`.
    public static func mergedMetadataItems(
        existing sourceItems: [AVMetadataItem],
        adding newItems: [AVMetadataItem],
        allowLocation: Bool
    ) -> [AVMetadataItem] {
        let safeNewItems = allowLocation
            ? newItems
            : newItems.filter { !isLocationMetadataItem($0) }

        let newIdentifiers = Set(safeNewItems.compactMap(\.identifier))
        let newCommonKeys = Set(safeNewItems.compactMap(\.commonKey))

        var merged: [AVMetadataItem] = []
        merged.reserveCapacity(sourceItems.count + safeNewItems.count)

        for item in sourceItems {
            if !allowLocation && isLocationMetadataItem(item) {
                continue
            }
            if let id = item.identifier, newIdentifiers.contains(id) {
                continue
            }
            if let commonKey = item.commonKey, newCommonKeys.contains(commonKey) {
                continue
            }
            // When writing a fresh location atom, drop legacy location variants so only the
            // vetted StageCam ISO-6709 coordinate remains.
            if allowLocation && newCommonKeys.contains(.commonKeyLocation) && isLocationMetadataItem(item) {
                continue
            }
            merged.append(item)
        }

        merged.append(contentsOf: safeNewItems)
        return merged
    }

    /// Builds the `AVMetadataItem` array from a `ShowTakeSidecar`, optional `TakeCameraRecord`,
    /// optional `ClipMetadataContext` (for split-clip creation date and clip-relative cues), and
    /// optional `VideoMetadataPreferences`.
    ///
    /// Hard privacy gate: NEVER emits a location atom unless GPS embedding is permitted by take
    /// policy AND current preference AND explicit video-embed consent (when preferences are supplied)
    /// AND a valid location sample exists. Raw hardware identifiers are never emitted.
    public static func makeMetadataItems(
        take: ShowTakeSidecar,
        camera: TakeCameraRecord? = nil,
        clipContext: ClipMetadataContext? = nil,
        preferences: VideoMetadataPreferences? = nil,
        allowGPSInVideo: Bool? = nil
    ) -> [AVMetadataItem] {
        let effectivePrefs = preferences ?? take.metadataPolicy?.asVideoMetadataPreferences ?? .nleMulticam
        let effectiveAllowGPS: Bool = {
            guard take.locationTaggingEnabled else { return false }
            if let policy = take.metadataPolicy {
                guard policy.locationTaggingEnabled && policy.embedGPSInVideo else { return false }
            }
            if let preferences, !preferences.sensitive.embedGPSInVideo {
                return false
            }
            if let explicitAllow = allowGPSInVideo, !explicitAllow {
                return false
            }
            return true
        }()

        let effectiveClipStartUTC = clipContext?.clipStartUTC ?? camera?.startedAtUTC ?? take.startedAtUTC
        let effectiveClipEndUTC = clipContext?.clipEndUTC

        var items: [AVMetadataItem] = []

        // 1. Title
        var titleParts: [String] = []
        if effectivePrefs.identity.showTitle {
            titleParts.append(take.displayTitle)
        }
        if effectivePrefs.identity.takeNumber, let takeNum = take.takeNumber {
            titleParts.append("Take \(takeNum)")
        }
        if let camera {
            let trimmedRole = camera.role.trimmingCharacters(in: .whitespacesAndNewlines)
            if effectivePrefs.identity.role && effectivePrefs.identity.cameraName {
                titleParts.append(camera.angleDisplayName)
            } else if effectivePrefs.identity.cameraName {
                titleParts.append(camera.nickname)
            } else if effectivePrefs.identity.role && !trimmedRole.isEmpty {
                titleParts.append(trimmedRole)
            }
        }
        if !titleParts.isEmpty {
            let title = AVMutableMetadataItem()
            title.identifier = .commonIdentifierTitle
            title.value = titleParts.joined(separator: " — ") as NSString
            items.append(title)
        }

        // 2. Description (camera/angle details, scene, timecode/drift, clip-relative cues, opt-in manual venue)
        var descParts: [String] = []
        if effectivePrefs.identity.takeNumber, let takeNum = take.takeNumber {
            descParts.append("Take: \(takeNum)")
        }
        if let scene = take.scene?.trimmingCharacters(in: .whitespacesAndNewlines), !scene.isEmpty {
            descParts.append("Scene: \(scene)")
        }
        if let camera {
            let trimmedRole = camera.role.trimmingCharacters(in: .whitespacesAndNewlines)
            if effectivePrefs.identity.role && effectivePrefs.identity.cameraName {
                descParts.append("Angle: \(camera.angleDisplayName)")
            } else if effectivePrefs.identity.cameraName {
                descParts.append("Angle: \(camera.nickname)")
            } else if effectivePrefs.identity.role && !trimmedRole.isEmpty {
                descParts.append("Angle: \(trimmedRole)")
            }
            if effectivePrefs.identity.editorTags, let alias = camera.cameraAlias, !alias.isEmpty {
                descParts.append("Camera Alias: \(alias)")
            }
            if effectivePrefs.identity.model {
                descParts.append("Camera: \(camera.modelName)")
            }
            if effectivePrefs.identity.firmware, let fw = camera.firmwareVersion {
                descParts.append("Firmware: \(fw)")
            }
            if let tc = camera.timecodeAtStart {
                descParts.append("Start TC: \(tc)")
            }
            if effectivePrefs.sync.driftSummary,
               let drift = take.timecodeDrift?.record(for: camera.cameraID)
            {
                descParts.append(
                    String(
                        format: "TC Drift: %+.2ff",
                        locale: Locale(identifier: "en_US_POSIX"),
                        drift.driftFrames
                    )
                )
            }
        }

        // Clip-relative cue offsets (markerUTC - clipStartUTC), dropping cues outside [clipStartUTC, clipEndUTC].
        let relativeCues = clipRelativeCues(
            for: take,
            clipStartUTC: effectiveClipStartUTC,
            clipEndUTC: effectiveClipEndUTC,
            cuePreferences: effectivePrefs.cues
        )
        if !relativeCues.isEmpty {
            let summary = relativeCues.map { cue in
                let sec = max(0, Int(cue.offsetSeconds.rounded()))
                return String(format: "%02d:%02d %@", sec / 60, sec % 60, cue.marker.label)
            }.joined(separator: "; ")
            descParts.append("Cues: \(summary)")
        }

        // Clip-relative director cuts when enabled.
        if effectivePrefs.cues.directorCuts, let directorCues = take.directorCues, !directorCues.isEmpty {
            let inWindowCuts = directorCues.compactMap { cue -> String? in
                let offset = cue.timestampUTC.timeIntervalSince(effectiveClipStartUTC)
                guard offset.isFinite, offset >= 0 else { return nil }
                if let effectiveClipEndUTC, cue.timestampUTC > effectiveClipEndUTC {
                    return nil
                }
                let sec = max(0, Int(offset.rounded()))
                return String(format: "%02d:%02d %@", sec / 60, sec % 60, cue.targetAngleName)
            }
            if !inWindowCuts.isEmpty {
                descParts.append("Cuts: \(inWindowCuts.joined(separator: "; "))")
            }
        }

        // Opt-in local manual venue label ONLY (never reverse geocoded).
        if let venueLabel = VideoMetadataEffectivePolicy.effectiveManualVenueLabel(
            take: take,
            currentPreferences: effectivePrefs
        ) {
            descParts.append("Venue: \(venueLabel)")
        }

        if !descParts.isEmpty {
            let desc = AVMutableMetadataItem()
            desc.identifier = .commonIdentifierDescription
            desc.value = descParts.joined(separator: " | ") as NSString
            items.append(desc)
        }

        // 3. Creation Date: stamp actual clip start UTC (NOT take.startedAtUTC for split clips).
        if effectivePrefs.sync.creationUTC {
            let created = AVMutableMetadataItem()
            created.identifier = .commonIdentifierCreationDate
            created.value = ShowTakeISO8601Codec.formatWholeSeconds(effectiveClipStartUTC) as NSString
            items.append(created)
        }

        // 4. Hard privacy gate: write ISO-6709 location ONLY when explicitly opted in.
        if effectiveAllowGPS, let location = take.startLocation ?? take.locationTrack.first {
            let locItem = AVMutableMetadataItem()
            locItem.identifier = .commonIdentifierLocation
            locItem.value = location.iso6709String as NSString
            items.append(locItem)
        }

        return items
    }

    /// Writes a lossless passthrough copy of `sourceURL` to `destinationURL` with metadata merged
    /// onto existing source camera metadata (stripping source location keys when GPS is off).
    /// Exports to a staging file first and atomically replaces `destinationURL` only on success so
    /// original footage and existing exports are never lost on error.
    public static func injectLosslessly(
        sourceURL: URL,
        destinationURL: URL,
        take: ShowTakeSidecar,
        camera: TakeCameraRecord? = nil,
        clipContext: ClipMetadataContext? = nil,
        preferences: VideoMetadataPreferences? = nil,
        allowGPSInVideo: Bool? = nil,
        fileType: AVFileType = .mov,
        backgroundTaskDriver: any BackgroundTaskDriver = SystemBackgroundTaskDriver.shared
    ) async throws {
        let canonicalSource = sourceURL.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalDest = destinationURL.standardizedFileURL.resolvingSymlinksInPath()
        guard canonicalSource != canonicalDest else {
            throw InjectionError.sameSourceAndDestination
        }

        let effectiveAllowGPS: Bool = {
            guard take.locationTaggingEnabled else { return false }
            if let policy = take.metadataPolicy {
                guard policy.locationTaggingEnabled && policy.embedGPSInVideo else { return false }
            }
            if let preferences, !preferences.sensitive.embedGPSInVideo {
                return false
            }
            if let explicitAllow = allowGPSInVideo, !explicitAllow {
                return false
            }
            return true
        }()

        let ext = destinationURL.pathExtension.isEmpty ? "mov" : destinationURL.pathExtension
        let stagingURL = destinationURL
            .deletingLastPathComponent()
            .appendingPathComponent(".stagecam-remux-\(UUID().uuidString).\(ext)")
        defer {
            if FileManager.default.fileExists(atPath: stagingURL.path) {
                try? FileManager.default.removeItem(at: stagingURL)
            }
        }

        let exportTask = Task<Void, Error> {
            let asset = AVURLAsset(url: canonicalSource)
            guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
                throw InjectionError.cannotCreateExportSession
            }
            guard session.supportedFileTypes.contains(fileType) else {
                throw InjectionError.unsupportedFileType
            }
            let existingItems = (try? await asset.load(.metadata)) ?? []
            let newItems = makeMetadataItems(
                take: take,
                camera: camera,
                clipContext: clipContext,
                preferences: preferences,
                allowGPSInVideo: effectiveAllowGPS
            )
            session.metadata = mergedMetadataItems(
                existing: existingItems,
                adding: newItems,
                allowLocation: effectiveAllowGPS
            )
            try await session.export(to: stagingURL, as: fileType)
        }

        let bgTask = BackgroundTaskAssertion.begin(
            name: "StageCam.MetadataRemux.\(destinationURL.lastPathComponent)",
            driver: backgroundTaskDriver
        ) {
            exportTask.cancel()
        }
        defer { bgTask.end() }

        try await withTaskCancellationHandler {
            try await exportTask.value
        } onCancel: {
            exportTask.cancel()
        }

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: stagingURL)
        } else {
            try FileManager.default.moveItem(at: stagingURL, to: destinationURL)
        }
        try? StorageProtection.applyFileProtection(at: destinationURL)
    }
}
#endif

