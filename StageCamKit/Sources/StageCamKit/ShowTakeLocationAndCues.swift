import Foundation

/// Validated WGS-84 location fix captured ONLY when the operator explicitly opts into location tagging.
public struct LocationSample: Codable, Equatable, Hashable, Sendable {
    public var timestampUTC: Date
    public var latitude: Double
    public var longitude: Double
    public var altitudeMeters: Double?
    public var horizontalAccuracyMeters: Double?
    public var speedMetersPerSecond: Double?
    public var courseDegrees: Double?

    public init?(
        timestampUTC: Date,
        latitude: Double,
        longitude: Double,
        altitudeMeters: Double? = nil,
        horizontalAccuracyMeters: Double? = nil,
        speedMetersPerSecond: Double? = nil,
        courseDegrees: Double? = nil
    ) {
        guard latitude.isFinite, longitude.isFinite,
              (-90.0...90.0).contains(latitude),
              (-180.0...180.0).contains(longitude)
        else { return nil }
        self.timestampUTC = timestampUTC
        self.latitude = latitude
        self.longitude = longitude
        self.altitudeMeters = altitudeMeters.flatMap { $0.isFinite ? $0 : nil }
        self.horizontalAccuracyMeters = horizontalAccuracyMeters.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        self.speedMetersPerSecond = speedMetersPerSecond.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        self.courseDegrees = courseDegrees.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
    }

    /// Formats coordinates as an ISO-6709 string for QuickTime / MP4 `commonIdentifierLocation`
    /// (e.g., `+37.331820-122.031180+015.0/`).
    public var iso6709String: String {
        let latSign = latitude >= 0 ? "+" : "-"
        let lonSign = longitude >= 0 ? "+" : "-"
        let latMag = String(format: "%09.6f", abs(latitude))
        let lonMag = String(format: "%010.6f", abs(longitude))
        if let alt = altitudeMeters {
            let altSign = alt >= 0 ? "+" : "-"
            let altMag = String(format: "%.1f", abs(alt))
            return "\(latSign)\(latMag)\(lonSign)\(lonMag)\(altSign)\(altMag)/"
        }
        return "\(latSign)\(latMag)\(lonSign)\(lonMag)/"
    }
}

/// Operator cue category tapped live during a take on the EVS-style Typed Cue Pad.
public enum ShowCueType: String, Codable, CaseIterable, Equatable, Hashable, Identifiable, Sendable {
    case mark
    case highlight
    case sloMo
    case segment
    case badTake

    public var id: String { rawValue }

    /// Full operator-facing title.
    public var displayName: String {
        switch self {
        case .mark: "Mark"
        case .highlight: "Highlight"
        case .sloMo: "Slo-Mo"
        case .segment: "Song / Segment"
        case .badTake: "Mistake / Bad Take"
        }
    }

    /// Compact button label for dark-auditorium cue pads.
    public var shortLabel: String {
        switch self {
        case .mark: "Mark"
        case .highlight: "Highlight"
        case .sloMo: "Slo-Mo"
        case .segment: "Segment"
        case .badTake: "Bad Take"
        }
    }

    /// Default numbered label prefix when the operator taps one-touch cues without custom text.
    public var defaultLabelPrefix: String {
        switch self {
        case .mark: "Cue"
        case .highlight: "Highlight"
        case .sloMo: "Slo-Mo"
        case .segment: "Segment"
        case .badTake: "Bad Take"
        }
    }

    /// SF Symbol icon name for cue pad buttons.
    public var systemImage: String {
        switch self {
        case .mark: "bookmark.fill"
        case .highlight: "star.fill"
        case .sloMo: "slowmo"
        case .segment: "music.note.list"
        case .badTake: "exclamationmark.triangle.fill"
        }
    }

    /// Automatic pre-/post-roll clip window for ranged cue types (`nil` for point cues).
    public var defaultWindow: ShowCueRangeWindow? {
        switch self {
        case .highlight:
            ShowCueRangeWindow(preRollSeconds: 10, postRollSeconds: 5)
        case .sloMo:
            ShowCueRangeWindow(preRollSeconds: 5, postRollSeconds: 5)
        case .mark, .segment, .badTake:
            nil
        }
    }

    /// Final Cut Pro FCPXML `<keyword value="..."/>` tag name for ranged cues.
    public var fcpxmlKeywordValue: String {
        switch self {
        case .mark: "Cue"
        case .highlight: "Highlight"
        case .sloMo: "Slo-Mo"
        case .segment: "Segment"
        case .badTake: "Bad Take"
        }
    }
}

/// Pre-/post-roll window around a live cue tap, clamped cleanly to take start (`>= 0`).
public struct ShowCueRangeWindow: Codable, Equatable, Hashable, Sendable {
    public let preRollSeconds: Double
    public let postRollSeconds: Double

    public init(preRollSeconds: Double, postRollSeconds: Double) {
        self.preRollSeconds = max(0, preRollSeconds.isFinite ? preRollSeconds : 0)
        self.postRollSeconds = max(0, postRollSeconds.isFinite ? postRollSeconds : 0)
    }

    /// Computes `[start, end]` offsets in seconds from take start, clamping `start >= 0`.
    public func clampedRange(around elapsedSeconds: Double) -> (start: Double, end: Double) {
        let safeElapsed = max(0, elapsedSeconds.isFinite ? elapsedSeconds : 0)
        let start = max(0, safeElapsed - preRollSeconds)
        let end = max(start, safeElapsed + postRollSeconds)
        return (start, end)
    }

    /// Compact range label such as `-10/+5s`.
    public var compactBadge: String {
        "-\(Self.formatSeconds(preRollSeconds))/+\(Self.formatSeconds(postRollSeconds))s"
    }

    private static func formatSeconds(_ value: Double) -> String {
        let rounded = value.rounded()
        if abs(value - rounded) < 0.05 {
            return String(Int(rounded))
        }
        return String(format: "%.1f", value)
    }
}

/// Result of dropping a live cue marker, distinguishing durable sidecar saves from in-memory-only
/// cues when disk persistence fails so Controls and Woodstock HUD can warn the operator immediately.
public struct ShowCueAddResult: Equatable, Sendable {
    public let marker: ShowCueMarker
    public let persisted: Bool
    public let errorMessage: String?

    public init(marker: ShowCueMarker, persisted: Bool, errorMessage: String? = nil) {
        self.marker = marker
        self.persisted = persisted
        self.errorMessage = errorMessage
    }
}

/// Live cue/chapter marker tapped by the operator during a take.
public struct ShowCueMarker: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var timestampUTC: Date
    public var elapsedSeconds: Double
    public var label: String
    public var note: String?
    /// Optional cue category (`nil` in legacy `show-take.json` files, treated as `.mark`).
    public var cueType: ShowCueType?
    /// Optional ranged clip start offset in seconds from take start (clamped `>= 0`).
    public var rangeStartOffsetSeconds: Double?
    /// Optional ranged clip end offset in seconds from take start (`>= rangeStartOffsetSeconds`).
    public var rangeEndOffsetSeconds: Double?

    public init(
        id: UUID = UUID(),
        timestampUTC: Date,
        elapsedSeconds: Double,
        label: String,
        note: String? = nil,
        cueType: ShowCueType? = nil,
        rangeStartOffsetSeconds: Double? = nil,
        rangeEndOffsetSeconds: Double? = nil
    ) {
        self.id = id
        self.timestampUTC = timestampUTC
        self.elapsedSeconds = max(0, elapsedSeconds.isFinite ? elapsedSeconds : 0)
        self.label = label
        self.note = note
        self.cueType = cueType
        let sanitizedStart = rangeStartOffsetSeconds.flatMap { $0.isFinite ? max(0, $0) : nil }
        let sanitizedEnd = rangeEndOffsetSeconds.flatMap { $0.isFinite ? max(0, $0) : nil }
        if let start = sanitizedStart, let end = sanitizedEnd {
            self.rangeStartOffsetSeconds = start
            self.rangeEndOffsetSeconds = max(start, end)
        } else {
            self.rangeStartOffsetSeconds = sanitizedStart
            self.rangeEndOffsetSeconds = sanitizedEnd
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, timestampUTC, elapsedSeconds, label, note
        case cueType, rangeStartOffsetSeconds, rangeEndOffsetSeconds
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(UUID.self, forKey: .id)
        let timestampUTC = try c.decode(Date.self, forKey: .timestampUTC)
        let elapsedSeconds = try c.decode(Double.self, forKey: .elapsedSeconds)
        let label = try c.decode(String.self, forKey: .label)
        let note = try c.decodeIfPresent(String.self, forKey: .note)
        // Forward-compatible decoding: unknown future cueType raw strings fall back cleanly to nil.
        let rawCueType = try c.decodeIfPresent(String.self, forKey: .cueType)
        let cueType = rawCueType.flatMap(ShowCueType.init(rawValue:))
        let rangeStart = try c.decodeIfPresent(Double.self, forKey: .rangeStartOffsetSeconds)
        let rangeEnd = try c.decodeIfPresent(Double.self, forKey: .rangeEndOffsetSeconds)
        self.init(
            id: id,
            timestampUTC: timestampUTC,
            elapsedSeconds: elapsedSeconds,
            label: label,
            note: note,
            cueType: cueType,
            rangeStartOffsetSeconds: rangeStart,
            rangeEndOffsetSeconds: rangeEnd
        )
    }

    /// Creates a typed cue marker, automatically applying and clamping its range window when applicable.
    public static func makeTyped(
        id: UUID = UUID(),
        type: ShowCueType,
        timestampUTC: Date,
        elapsedSeconds: Double,
        label: String,
        note: String? = nil,
        window: ShowCueRangeWindow? = nil
    ) -> ShowCueMarker {
        let effectiveWindow = window ?? type.defaultWindow
        let range = effectiveWindow?.clampedRange(around: elapsedSeconds)
        return ShowCueMarker(
            id: id,
            timestampUTC: timestampUTC,
            elapsedSeconds: elapsedSeconds,
            label: label,
            note: note,
            cueType: type,
            rangeStartOffsetSeconds: range?.start,
            rangeEndOffsetSeconds: range?.end
        )
    }

    /// Resolved cue type, defaulting legacy markers without `cueType` to `.mark`.
    public var effectiveCueType: ShowCueType {
        cueType ?? .mark
    }

    /// True when both start and end range offsets are present.
    public var hasRange: Bool {
        rangeStartOffsetSeconds != nil && rangeEndOffsetSeconds != nil
    }

    /// Formatted `MM:SS–MM:SS` clip range if ranged, or `MM:SS` tap timecode otherwise.
    public var formattedTimeSummary: String {
        if let start = rangeStartOffsetSeconds, let end = rangeEndOffsetSeconds {
            return "\(Self.formatClock(start))–\(Self.formatClock(end))"
        }
        return Self.formatClock(elapsedSeconds)
    }

    private static func formatClock(_ seconds: Double) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        let mins = clamped / 60
        let secs = clamped % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}

/// Per-camera metadata captured across a take for lossless video tagging and FCPXML angle sync.
