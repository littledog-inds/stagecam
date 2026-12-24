import Foundation
import OSLog

/// Unified `os.Logger` categories for StageCam diagnostics under subsystem `com.littledoginds.stagecam`.
public enum StageCamLogCategory: String, CaseIterable, Hashable, Sendable {
    case app
    case camera
    case video
    case audio
    case storage
    case sync

    /// Maps raw `SessionLogStore` category tags (and optional high-level `ActivityLogCategory`)
    /// onto one of StageCam's six structured `os.Logger` categories.
    public static func classify(
        rawCategory: String,
        activityCategory: ActivityLogCategory? = nil
    ) -> StageCamLogCategory {
        let normalized = rawCategory.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if normalized.hasPrefix("cam:")
            || normalized.hasPrefix("phone:")
            || normalized.hasPrefix("insta360:")
            || normalized.hasPrefix("insta360-luna:")
        {
            return .camera
        }

        switch normalized {
        case "video", "preview", "liveview", "woodstock", "director", "switcher":
            return .video
        case "audio", "ltc", "zoom", "zoom-bta1":
            return .audio
        case "storage", "offload", "media", "clips", "persistence", "sidecar":
            return .storage
        case "sync", "timecode", "clock":
            return .sync
        case "camera", "cameras", "dji", "phone", "phoneserver", "phonecamera",
             "connectall", "group", "recording", "marker", "cue", "take",
             "preset", "fps", "shotrecall", "stealth", "softap", "wifi",
             "insta360", "insta360-ble", "insta360-luna":
            return .camera
        case "app", "system", "metrickit", "metrics", "lifecycle":
            return .app
        default:
            break
        }

        if let activityCategory {
            switch activityCategory {
            case .recording, .cameras, .stealth:
                return .camera
            case .director:
                return .video
            case .offload:
                return .storage
            case .timecode:
                return .sync
            case .system:
                return .app
            }
        }
        return .app
    }
}

/// Unified Apple Unified Logging (`os.Logger`) facade for StageCam.
///
/// Privacy guarantees:
/// - Fixed subsystem (`com.littledoginds.stagecam`) and enum category/severity tags use `.public`.
/// - Dynamic messages and raw tags always pass through `redactSensitiveAndNetworkValues(_:)`
///   (stripping passwords, passcodes, tokens, GPS coordinates, and IPv4/IPv6 addresses) and are
///   emitted with `privacy: .private` so secrets and network addresses never leak to public logs.
public enum StageCamTelemetry {
    public static let subsystem = "com.littledoginds.stagecam"

    public static let app = Logger(subsystem: subsystem, category: StageCamLogCategory.app.rawValue)
    public static let camera = Logger(subsystem: subsystem, category: StageCamLogCategory.camera.rawValue)
    public static let video = Logger(subsystem: subsystem, category: StageCamLogCategory.video.rawValue)
    public static let audio = Logger(subsystem: subsystem, category: StageCamLogCategory.audio.rawValue)
    public static let storage = Logger(subsystem: subsystem, category: StageCamLogCategory.storage.rawValue)
    public static let sync = Logger(subsystem: subsystem, category: StageCamLogCategory.sync.rawValue)

    public static func logger(for category: StageCamLogCategory) -> Logger {
        switch category {
        case .app: app
        case .camera: camera
        case .video: video
        case .audio: audio
        case .storage: storage
        case .sync: sync
        }
    }

    /// Mirrors a structured `ActivityLogEntry` to the appropriate `os.Logger` category with strict
    /// `.public` / `.private` privacy annotations and secret/IP/GPS redaction.
    public static func emit(entry: ActivityLogEntry) {
        let category = StageCamLogCategory.classify(
            rawCategory: entry.rawCategory,
            activityCategory: entry.category
        )
        let log = logger(for: category)
        let safeTag = redactSensitiveAndNetworkValues(entry.rawCategory)
        let safeMessage = redactSensitiveAndNetworkValues(entry.message)
        let severityLabel = entry.severity.rawValue

        switch entry.severity {
        case .info:
            log.info("severity=\(severityLabel, privacy: .public) tag=\(safeTag, privacy: .private) msg=\(safeMessage, privacy: .private)")
        case .warning:
            log.warning("severity=\(severityLabel, privacy: .public) tag=\(safeTag, privacy: .private) msg=\(safeMessage, privacy: .private)")
        case .critical:
            log.error("severity=\(severityLabel, privacy: .public) tag=\(safeTag, privacy: .private) msg=\(safeMessage, privacy: .private)")
        }
    }

    /// Emits a structured event where the compile-time `event` identifier is `.public` and any
    /// runtime `detail` is redacted and logged `.private`.
    public static func log(
        _ category: StageCamLogCategory,
        severity: ActivityLogSeverity = .info,
        event: StaticString,
        detail: String? = nil
    ) {
        let log = logger(for: category)
        let safeDetail = detail.map { redactSensitiveAndNetworkValues($0) } ?? ""
        switch severity {
        case .info:
            log.info("event=\(event, privacy: .public) detail=\(safeDetail, privacy: .private)")
        case .warning:
            log.warning("event=\(event, privacy: .public) detail=\(safeDetail, privacy: .private)")
        case .critical:
            log.error("event=\(event, privacy: .public) detail=\(safeDetail, privacy: .private)")
        }
    }

    /// Redacts credentials, tokens, GPS coordinates, and IPv4/IPv6 network addresses while
    /// preserving non-sensitive broadcast data such as SMPTE timecodes (`01:02:03:24`) and
    /// ISO-8601 timestamps (`2026-12-23T21:00:00Z`).
    public static func redactSensitiveAndNetworkValues(_ text: String) -> String {
        redactNetworkAddresses(SessionLogStore.redactSensitiveContent(text))
    }

    /// Redacts IPv4 and IPv6 literals from an already secret-redacted string.
    public static func redactNetworkAddresses(_ text: String) -> String {
        var sanitized = text
        if sanitized.contains("."), let ipv4Regex = ipv4RedactionRegex {
            let fullRange = NSRange(sanitized.startIndex..<sanitized.endIndex, in: sanitized)
            sanitized = ipv4Regex.stringByReplacingMatches(
                in: sanitized,
                options: [],
                range: fullRange,
                withTemplate: "[REDACTED-IP]"
            )
        }
        if sanitized.contains(":") {
            for regex in ipv6RedactionRegexes {
                let fullRange = NSRange(sanitized.startIndex..<sanitized.endIndex, in: sanitized)
                sanitized = regex.stringByReplacingMatches(
                    in: sanitized,
                    options: [],
                    range: fullRange,
                    withTemplate: "[REDACTED-IP]"
                )
            }
        }
        return sanitized
    }

    private static let ipv4RedactionRegex: NSRegularExpression? = {
        // IPv4 octets 0..255 not adjacent to extra digits or dotted digits (redacts `192.168.8.101.`
        // at sentence boundaries while preserving firmware strings like `01.02.1149.1`).
        try? NSRegularExpression(
            pattern: #"(?<![0-9])(?<![0-9]\.)(?:(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\.){3}(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])(?![0-9]|\.[0-9])"#
        )
    }()

    private static let ipv6RedactionRegexes: [NSRegularExpression] = {
        let patterns = [
            // Full 8-group IPv6 addresses (optional %zone identifier).
            #"(?<![0-9A-Fa-f:])(?:[0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}(?:%[A-Za-z0-9._-]+)?(?![0-9A-Fa-f:])"#,
            // Compressed IPv6 addresses containing `::` (1..7 leading groups, e.g. `fe80::1%en0`, `2001:db8:1:2:3:4:5::`).
            #"(?<![0-9A-Fa-f:])(?:[0-9A-Fa-f]{1,4}:){1,7}:(?:[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4}){0,5})?(?:%[A-Za-z0-9._-]+)?(?![0-9A-Fa-f:])"#,
            #"(?<![0-9A-Fa-f:])::(?:[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4}){0,6})?(?:%[A-Za-z0-9._-]+)?(?![0-9A-Fa-f:])"#,
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }()
}

// MARK: - Local-Only MetricKit Summary Models & Redaction Bridge

/// Privacy-safe aggregate summary extracted from an `MXMetricPayload`.
/// Contains zero device identifiers, IP addresses, paths, or user data; never leaves the device.
public struct StageCamMetricSummarySnapshot: Equatable, Sendable {
    public let windowStart: Date
    public let windowEnd: Date
    public let peakMemoryMB: Double?
    public let abnormalExitCount: Int
    public let watchdogExitCount: Int
    public let memoryLimitExitCount: Int
    public let hangSampleCount: Int
    public let thermalSeriousSeconds: Double?
    public let thermalCriticalSeconds: Double?

    public init(
        windowStart: Date,
        windowEnd: Date,
        peakMemoryMB: Double? = nil,
        abnormalExitCount: Int = 0,
        watchdogExitCount: Int = 0,
        memoryLimitExitCount: Int = 0,
        hangSampleCount: Int = 0,
        thermalSeriousSeconds: Double? = nil,
        thermalCriticalSeconds: Double? = nil
    ) {
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.peakMemoryMB = peakMemoryMB
        self.abnormalExitCount = max(0, abnormalExitCount)
        self.watchdogExitCount = max(0, watchdogExitCount)
        self.memoryLimitExitCount = max(0, memoryLimitExitCount)
        self.hangSampleCount = max(0, hangSampleCount)
        self.thermalSeriousSeconds = thermalSeriousSeconds
        self.thermalCriticalSeconds = thermalCriticalSeconds
    }
}

/// Privacy-safe aggregate summary extracted from an `MXDiagnosticPayload`.
/// Contains only counts and redacted signal/exception descriptors; never leaves the device.
public struct StageCamDiagnosticSummarySnapshot: Equatable, Sendable {
    public let windowStart: Date
    public let windowEnd: Date
    public let crashCount: Int
    public let hangCount: Int
    public let cpuExceptionCount: Int
    public let diskWriteExceptionCount: Int
    public let appLaunchDiagnosticCount: Int
    public let signalSummaries: [String]

    public init(
        windowStart: Date,
        windowEnd: Date,
        crashCount: Int = 0,
        hangCount: Int = 0,
        cpuExceptionCount: Int = 0,
        diskWriteExceptionCount: Int = 0,
        appLaunchDiagnosticCount: Int = 0,
        signalSummaries: [String] = []
    ) {
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.crashCount = max(0, crashCount)
        self.hangCount = max(0, hangCount)
        self.cpuExceptionCount = max(0, cpuExceptionCount)
        self.diskWriteExceptionCount = max(0, diskWriteExceptionCount)
        self.appLaunchDiagnosticCount = max(0, appLaunchDiagnosticCount)
        self.signalSummaries = signalSummaries
    }

    public var totalDiagnosticCount: Int {
        crashCount + hangCount + cpuExceptionCount + diskWriteExceptionCount + appLaunchDiagnosticCount
    }
}

/// Formats and records local-only MetricKit summaries into `SessionLogStore` and `os.Logger`.
/// Strictly offline — zero network upload, honoring `PRIVACY.md`.
public enum StageCamMetricDiagnostics {
    public static func formatMetricSummary(_ snapshot: StageCamMetricSummarySnapshot) -> String? {
        var parts: [String] = []
        if let peakMemoryMB = snapshot.peakMemoryMB, peakMemoryMB.isFinite, peakMemoryMB > 0 {
            parts.append(String(format: "peakMemMB=%.1f", peakMemoryMB))
        }
        if snapshot.abnormalExitCount > 0 {
            parts.append("abnormalExits=\(snapshot.abnormalExitCount)")
        }
        if snapshot.watchdogExitCount > 0 {
            parts.append("watchdogExits=\(snapshot.watchdogExitCount)")
        }
        if snapshot.memoryLimitExitCount > 0 {
            parts.append("memoryLimitExits=\(snapshot.memoryLimitExitCount)")
        }
        if snapshot.hangSampleCount > 0 {
            parts.append("hangSamples=\(snapshot.hangSampleCount)")
        }
        if let serious = snapshot.thermalSeriousSeconds, serious.isFinite, serious > 0 {
            parts.append("thermalSeriousSec=\(Int(serious.rounded()))")
        }
        if let critical = snapshot.thermalCriticalSeconds, critical.isFinite, critical > 0 {
            parts.append("thermalCriticalSec=\(Int(critical.rounded()))")
        }
        guard !parts.isEmpty else { return nil }
        return "MetricKit summary (local-only): " + parts.joined(separator: " ")
    }

    public static func formatDiagnosticSummary(
        _ snapshot: StageCamDiagnosticSummarySnapshot
    ) -> (severity: ActivityLogSeverity, message: String)? {
        guard snapshot.totalDiagnosticCount > 0 else { return nil }
        var parts: [String] = []
        if snapshot.crashCount > 0 {
            parts.append("crashes=\(snapshot.crashCount)")
        }
        if snapshot.hangCount > 0 {
            parts.append("hangs=\(snapshot.hangCount)")
        }
        if snapshot.cpuExceptionCount > 0 {
            parts.append("cpuExceptions=\(snapshot.cpuExceptionCount)")
        }
        if snapshot.diskWriteExceptionCount > 0 {
            parts.append("diskWriteExceptions=\(snapshot.diskWriteExceptionCount)")
        }
        if snapshot.appLaunchDiagnosticCount > 0 {
            parts.append("launchDiagnostics=\(snapshot.appLaunchDiagnosticCount)")
        }
        let cleanedSignals = snapshot.signalSummaries
            .prefix(4)
            .map { StageCamTelemetry.redactSensitiveAndNetworkValues($0) }
            .filter { !$0.isEmpty }
        if !cleanedSignals.isEmpty {
            parts.append("signals=[\(cleanedSignals.joined(separator: ","))]")
        }
        // Prior-session MetricKit diagnostics use `.warning` so they surface in Activity Log and
        // the unread badge without raising a live-show critical top banner while recording.
        return (.warning, "MetricKit diagnostics (local-only): " + parts.joined(separator: " "))
    }

    @discardableResult
    public static func recordMetricSummary(
        _ snapshot: StageCamMetricSummarySnapshot,
        to logStore: SessionLogStore = .shared
    ) -> ActivityLogEntry? {
        guard let summary = formatMetricSummary(snapshot) else { return nil }
        let hasConcerningMetric = snapshot.abnormalExitCount > 0
            || snapshot.watchdogExitCount > 0
            || snapshot.memoryLimitExitCount > 0
            || (snapshot.thermalCriticalSeconds ?? 0) > 0
        let severity: ActivityLogSeverity = hasConcerningMetric ? .warning : .info
        return logStore.append("metrickit", summary, severity: severity)
    }

    @discardableResult
    public static func recordDiagnosticSummary(
        _ snapshot: StageCamDiagnosticSummarySnapshot,
        to logStore: SessionLogStore = .shared
    ) -> ActivityLogEntry? {
        guard let formatted = formatDiagnosticSummary(snapshot) else { return nil }
        return logStore.append("metrickit", formatted.message, severity: formatted.severity)
    }
}
