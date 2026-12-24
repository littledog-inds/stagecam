import Foundation

/// Unified alert severity for camera battery and storage indicators across the top bar,
/// camera cards, popovers, and banners.
public enum CameraAlertSeverity: Int, Comparable, Equatable, Hashable, Sendable {
    case warning = 1
    case critical = 2

    public static func < (lhs: CameraAlertSeverity, rhs: CameraAlertSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var label: String {
        switch self {
        case .warning: "Warning"
        case .critical: "Critical"
        }
    }
}

/// Storage medium backing a camera so full-storage alerts give accurate operator guidance
/// (swapping an SD card on SD-only cameras vs freeing device storage on iPhone/Android nodes,
/// or neutral guidance when aggregate telemetry does not distinguish SD vs internal storage).
public enum CameraStorageMedium: String, Equatable, Hashable, Sendable {
    case sdCard
    case internalStorage
    case unknown
}

/// Pure telemetry snapshot for evaluating named battery and storage alerts for one camera.
public struct CameraAlertSnapshot: Equatable, Hashable, Sendable {
    public let cameraID: UUID
    public let nickname: String
    public let role: String
    public let isConnected: Bool
    public let telemetry: CameraTelemetry
    public let batteryAlertLevel: BatteryAlertLevel
    public let storageAlertLevel: StorageAlertLevel
    public let batteryWarningThresholdPercent: Int
    public let storageMedium: CameraStorageMedium

    public init(
        cameraID: UUID,
        nickname: String,
        role: String = "",
        isConnected: Bool,
        battery: CameraBatteryPresentation,
        storage: CameraStoragePresentation,
        preferences: ControllerPreferences
    ) {
        self.init(
            cameraID: cameraID,
            nickname: nickname,
            role: role,
            isConnected: isConnected,
            telemetry: CameraTelemetry(
                recording: .unknown,
                batteryPercent: battery.percent,
                isCharging: battery.isCharging,
                batteryMilliVolts: battery.milliVolts,
                batteryEstimatedMinutesRemaining: battery.estimatedMinutesRemaining,
                storageFreeMB: storage.freeMB,
                storageTotalMB: storage.totalMB,
                recordRemainingSeconds: storage.recordRemainingSeconds
            ),
            preferences: preferences,
            storageMedium: storage.medium
        )
    }

    public init(
        cameraID: UUID,
        nickname: String,
        role: String = "",
        isConnected: Bool,
        telemetry: CameraTelemetry,
        preferences: ControllerPreferences,
        storageMedium: CameraStorageMedium = .sdCard
    ) {
        let normalizedPrefs = preferences.normalized()
        self.cameraID = cameraID
        self.nickname = CameraAlertSummaryFormatter.cleanNickname(nickname)
        self.role = role.trimmingCharacters(in: .whitespacesAndNewlines)
        self.isConnected = isConnected
        self.telemetry = telemetry
        self.batteryAlertLevel = isConnected
            ? telemetry.batteryAlertLevel(preferences: normalizedPrefs)
            : .normal
        self.storageAlertLevel = isConnected
            ? telemetry.storageAlertLevel
            : .normal
        self.batteryWarningThresholdPercent = normalizedPrefs.lowBatteryWarningPercent
        self.storageMedium = storageMedium
    }
}

/// Lightweight equatable transition key so SwiftUI views only re-evaluate alert log transitions
/// when connectivity, alert thresholds, or recovery hysteresis boundaries actually change
/// (never on steady normal telemetry ticks).
public struct CameraAlertTransitionKey: Equatable, Hashable, Sendable {
    public let cameraID: UUID
    public let isConnected: Bool
    public let batteryAlertLevel: BatteryAlertLevel
    public let storageAlertLevel: StorageAlertLevel
    public let isBatteryClearOfHysteresis: Bool
    public let isStorageClearOfHysteresis: Bool

    public init(
        cameraID: UUID,
        isConnected: Bool,
        batteryAlertLevel: BatteryAlertLevel,
        storageAlertLevel: StorageAlertLevel,
        isBatteryClearOfHysteresis: Bool = true,
        isStorageClearOfHysteresis: Bool = true
    ) {
        self.cameraID = cameraID
        self.isConnected = isConnected
        self.batteryAlertLevel = batteryAlertLevel
        self.storageAlertLevel = storageAlertLevel
        self.isBatteryClearOfHysteresis = isBatteryClearOfHysteresis
        self.isStorageClearOfHysteresis = isStorageClearOfHysteresis
    }
}

/// Named battery alert item for a single affected camera.
public struct CameraBatteryAlertItem: Identifiable, Equatable, Hashable, Sendable {
    public let cameraID: UUID
    public let nickname: String
    public let role: String
    public let level: BatteryAlertLevel
    public let batteryPercent: Int?
    public let estimatedMinutesRemaining: Int?

    public var id: UUID { cameraID }

    public init(
        cameraID: UUID,
        nickname: String,
        role: String = "",
        level: BatteryAlertLevel,
        batteryPercent: Int?,
        estimatedMinutesRemaining: Int? = nil
    ) {
        self.cameraID = cameraID
        self.nickname = CameraAlertSummaryFormatter.cleanNickname(nickname)
        self.role = role.trimmingCharacters(in: .whitespacesAndNewlines)
        self.level = level
        self.batteryPercent = batteryPercent
        self.estimatedMinutesRemaining = estimatedMinutesRemaining
    }

    public var severity: CameraAlertSeverity {
        level == .critical ? .critical : .warning
    }

    public var severityTitle: String {
        switch level {
        case .critical: "Critical Battery"
        case .warning: "Low Battery"
        case .normal: "Battery Normal"
        }
    }

    /// Compact numeric battery reading (e.g. `"18%"`).
    public var readingLabel: String {
        if let pct = batteryPercent {
            return "\(max(0, pct))%"
        }
        return "Low"
    }

    /// Detailed battery reading including ETA when available (e.g. `"18% (~24m)"`).
    public var detailReadingLabel: String {
        guard let pct = batteryPercent else { return "Low" }
        let base = "\(max(0, pct))%"
        if let mins = estimatedMinutesRemaining, mins > 0 {
            return "\(base) (~\(CameraAlertSummaryFormatter.formatMinutes(mins)))"
        }
        return base
    }
}

/// Named storage alert item for a single affected camera.
public struct CameraStorageAlertItem: Identifiable, Equatable, Hashable, Sendable {
    public let cameraID: UUID
    public let nickname: String
    public let role: String
    public let level: StorageAlertLevel
    public let storageFreeMB: Int?
    public let recordRemainingSeconds: Int?
    public let formattedStorageCompact: String?
    public let storageMedium: CameraStorageMedium

    public var id: UUID { cameraID }

    public init(
        cameraID: UUID,
        nickname: String,
        role: String = "",
        level: StorageAlertLevel,
        storageFreeMB: Int? = nil,
        recordRemainingSeconds: Int? = nil,
        formattedStorageCompact: String? = nil,
        storageMedium: CameraStorageMedium = .sdCard
    ) {
        self.cameraID = cameraID
        self.nickname = CameraAlertSummaryFormatter.cleanNickname(nickname)
        self.role = role.trimmingCharacters(in: .whitespacesAndNewlines)
        self.level = level
        self.storageFreeMB = storageFreeMB
        self.recordRemainingSeconds = recordRemainingSeconds
        self.formattedStorageCompact = formattedStorageCompact
        self.storageMedium = storageMedium
    }

    public var severity: CameraAlertSeverity {
        level >= .critical ? .critical : .warning
    }

    public var severityTitle: String {
        switch level {
        case .full:
            storageMedium == .sdCard ? "SD Card Full" : "Storage Full"
        case .critical: "Critical Storage"
        case .warning: "Low Storage"
        case .normal: "Storage Normal"
        }
    }

    /// Ultra-compact reading for top-bar chips (e.g. `"9m"`, `"480 MB"`, `"FULL"`).
    public var shortReadingLabel: String {
        if level == .full {
            return "FULL"
        }
        if let seconds = recordRemainingSeconds {
            return CameraAlertSummaryFormatter.formatDurationCompact(seconds: seconds)
        }
        if let free = storageFreeMB {
            return CameraAlertSummaryFormatter.formatStorageSize(freeMB: free)
        }
        return "LOW"
    }

    /// Detailed reading for popovers, tooltips, and VoiceOver (e.g. `"9m left"`, `"480 MB · 4m left"`, `"SD Card Full"`, `"Storage Full"`).
    public var detailReadingLabel: String {
        if level == .full {
            let fullTitle = storageMedium == .sdCard ? "SD Card Full" : "Storage Full"
            if let free = storageFreeMB, free > 0 {
                return "\(fullTitle) (\(CameraAlertSummaryFormatter.formatStorageSize(freeMB: free)))"
            }
            return fullTitle
        }
        if let compact = formattedStorageCompact, !compact.isEmpty {
            return "\(compact) left"
        }
        return "\(shortReadingLabel) left"
    }
}

/// Formatted summary for an interactive top-bar alert chip (battery or storage).
public struct CameraAlertChipSummary: Equatable, Hashable, Sendable {
    public let chipLabel: String
    public let severity: CameraAlertSeverity
    public let hasFullStorage: Bool
    public let accessibilityLabel: String
    public let detailSummary: String
    public let itemCount: Int

    public init(
        chipLabel: String,
        severity: CameraAlertSeverity,
        hasFullStorage: Bool = false,
        accessibilityLabel: String,
        detailSummary: String,
        itemCount: Int
    ) {
        self.chipLabel = chipLabel
        self.severity = severity
        self.hasFullStorage = hasFullStorage
        self.accessibilityLabel = accessibilityLabel
        self.detailSummary = detailSummary
        self.itemCount = itemCount
    }
}

/// One active battery or storage alert entry displayed inside a camera card's `!` alert popover.
public struct CameraCardAlertEntry: Identifiable, Equatable, Hashable, Sendable {
    public enum Kind: String, Equatable, Hashable, Sendable {
        case battery
        case storage
    }

    public let kind: Kind
    public let severity: CameraAlertSeverity
    public let title: String
    public let reading: String
    public let shortBadgeText: String
    public let systemImage: String

    public var id: String { kind.rawValue }

    public init(
        kind: Kind,
        severity: CameraAlertSeverity,
        title: String,
        reading: String,
        shortBadgeText: String,
        systemImage: String
    ) {
        self.kind = kind
        self.severity = severity
        self.title = title
        self.reading = reading
        self.shortBadgeText = shortBadgeText
        self.systemImage = systemImage
    }
}

/// Per-camera active alert summary backing the clickable `!` safety badge and its detail popover.
public struct CameraCardAlertSummary: Equatable, Hashable, Sendable {
    public let cameraID: UUID
    public let nickname: String
    public let role: String
    public let entries: [CameraCardAlertEntry]

    public init(
        cameraID: UUID,
        nickname: String,
        role: String = "",
        entries: [CameraCardAlertEntry]
    ) {
        self.cameraID = cameraID
        self.nickname = CameraAlertSummaryFormatter.cleanNickname(nickname)
        self.role = role.trimmingCharacters(in: .whitespacesAndNewlines)
        self.entries = entries
    }

    public var hasAlerts: Bool { !entries.isEmpty }

    public var worstSeverity: CameraAlertSeverity? {
        entries.map(\.severity).max()
    }

    public var badgeSymbolName: String {
        worstSeverity == .critical ? "exclamationmark.circle.fill" : "exclamationmark.triangle.fill"
    }

    public var accessibilityLabel: String {
        guard !entries.isEmpty else { return "\(nickname), no active alerts" }
        let details = entries.map { "\($0.title), \($0.reading)" }.joined(separator: "; ")
        let severityWord = worstSeverity == .critical ? "Critical alert" : "Warning alert"
        return "\(severityWord) on \(nickname): \(details)"
    }

    public var accessibilityHint: String {
        "Opens alert details for \(nickname)"
    }
}

/// Deterministic priority hierarchy for Controls camera card border treatment.
/// Strictly preserves safety tally hierarchy:
/// `offline` (disconnected) / `recording` (crimson) > `storageCritical` > `batteryCritical`/`batteryWarning` >
/// `unknownRecording` > `charging` (emerald green) > `neutral`.
public enum CameraCardBorderState: String, Equatable, Hashable, Sendable {
    case recording
    case offline
    case storageCritical
    case batteryCritical
    case batteryWarning
    case unknownRecording
    case charging
    case neutral

    public static func resolve(
        isConnected: Bool,
        recordingPhase: CameraRecordingPhase,
        battery: CameraBatteryPresentation,
        storage: CameraStoragePresentation,
        preferences: ControllerPreferences
    ) -> CameraCardBorderState {
        guard isConnected else { return .offline }
        if recordingPhase.isConfirmedRecording {
            return .recording
        }
        if storage.alertLevel >= .critical {
            return .storageCritical
        }
        switch battery.alertLevel(preferences: preferences) {
        case .critical:
            return .batteryCritical
        case .warning:
            return .batteryWarning
        case .normal:
            break
        }
        if recordingPhase.isUnknown {
            return .unknownRecording
        }
        if battery.isCharging == true {
            return .charging
        }
        return .neutral
    }

    public static func resolve(
        linkStatus: CameraLinkStatus,
        telemetry: CameraTelemetry,
        preferences: ControllerPreferences
    ) -> CameraCardBorderState {
        guard linkStatus.isConnected else { return .offline }
        if telemetry.recording.isConfirmedRecording {
            return .recording
        }
        if telemetry.storageAlertLevel >= .critical {
            return .storageCritical
        }
        switch telemetry.batteryAlertLevel(preferences: preferences) {
        case .critical:
            return .batteryCritical
        case .warning:
            return .batteryWarning
        case .normal:
            break
        }
        if telemetry.recording == .unknown {
            return .unknownRecording
        }
        if telemetry.isCharging == true {
            return .charging
        }
        return .neutral
    }
}

/// Pure, unit-tested formatter for named low-battery and low/full-storage alert chips,
/// per-camera `!` alert popovers, critical status banners, and Activity Log messages.
public enum CameraAlertSummaryFormatter: Sendable {
    public static let defaultMaxVisibleNames = 2

    public static func cleanNickname(_ nickname: String) -> String {
        let trimmed = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Camera" : trimmed
    }

    public static func formatMinutes(_ minutes: Int) -> String {
        let clamped = max(0, minutes)
        if clamped >= 60 {
            let h = clamped / 60
            let m = clamped % 60
            return m == 0 ? "\(h)h" : "\(h)h\(m)m"
        }
        return "\(clamped)m"
    }

    public static func formatDurationCompact(seconds: Int) -> String {
        let s = max(0, seconds)
        if s < 60 { return "\(s)s" }
        let h = s / 3600
        let m = (s % 3600) / 60
        return h > 0 ? "\(h)h \(m)m" : "\(m)m"
    }

    public static func formatStorageSize(freeMB: Int) -> String {
        let clamped = max(0, freeMB)
        return clamped < 1024
            ? "\(clamped) MB"
            : String(format: "%.1f GB", Double(clamped) / 1024.0)
    }

    /// Extracts connected cameras with active battery warnings/criticals, sorted worst-severity-first
    /// while preserving original show-kit camera order on ties.
    public static func batteryAlertItems(from snapshots: [CameraAlertSnapshot]) -> [CameraBatteryAlertItem] {
        snapshots.enumerated()
            .filter { $0.element.isConnected && $0.element.batteryAlertLevel != .normal }
            .sorted { lhs, rhs in
                if lhs.element.batteryAlertLevel != rhs.element.batteryAlertLevel {
                    return lhs.element.batteryAlertLevel > rhs.element.batteryAlertLevel
                }
                return lhs.offset < rhs.offset
            }
            .map { _, snap in
                CameraBatteryAlertItem(
                    cameraID: snap.cameraID,
                    nickname: snap.nickname,
                    role: snap.role,
                    level: snap.batteryAlertLevel,
                    batteryPercent: snap.telemetry.batteryPercent,
                    estimatedMinutesRemaining: snap.telemetry.batteryEstimatedMinutesRemaining
                )
            }
    }

    /// Extracts connected cameras with active storage warnings/criticals/full, sorted worst-severity-first
    /// (`.full` > `.critical` > `.warning`) while preserving original show-kit camera order on ties.
    public static func storageAlertItems(from snapshots: [CameraAlertSnapshot]) -> [CameraStorageAlertItem] {
        snapshots.enumerated()
            .filter { $0.element.isConnected && $0.element.storageAlertLevel != .normal }
            .sorted { lhs, rhs in
                if lhs.element.storageAlertLevel != rhs.element.storageAlertLevel {
                    return lhs.element.storageAlertLevel > rhs.element.storageAlertLevel
                }
                return lhs.offset < rhs.offset
            }
            .map { _, snap in
                CameraStorageAlertItem(
                    cameraID: snap.cameraID,
                    nickname: snap.nickname,
                    role: snap.role,
                    level: snap.storageAlertLevel,
                    storageFreeMB: snap.telemetry.storageFreeMB,
                    recordRemainingSeconds: snap.telemetry.recordRemainingSeconds,
                    formattedStorageCompact: snap.telemetry.formattedStorageCompact,
                    storageMedium: snap.storageMedium
                )
            }
    }

    /// Formats the named top-bar battery alert chip summary.
    /// - 1 camera: `"Pocket 3 18%"`
    /// - 2 cameras: `"2 low batt: Pocket 3, Nano"`
    /// - 3+ cameras: `"3 low batt: Pocket 3, Nano +1"`
    public static func formatBatteryChip(
        _ items: [CameraBatteryAlertItem],
        maxVisibleNames: Int = defaultMaxVisibleNames
    ) -> CameraAlertChipSummary? {
        let sorted = sortBatteryItems(items)
        guard !sorted.isEmpty else { return nil }

        let worstSeverity: CameraAlertSeverity = sorted.contains(where: { $0.level == .critical })
            ? .critical
            : .warning
        let detailSummary = sorted
            .map { "\($0.nickname) \($0.detailReadingLabel)" }
            .joined(separator: ", ")

        if sorted.count == 1, let only = sorted.first {
            let chipLabel = "\(only.nickname) \(only.readingLabel)"
            let voiceOver = "\(only.severityTitle) on \(only.nickname): \(only.detailReadingLabel)"
            return CameraAlertChipSummary(
                chipLabel: chipLabel,
                severity: worstSeverity,
                hasFullStorage: false,
                accessibilityLabel: voiceOver,
                detailSummary: detailSummary,
                itemCount: 1
            )
        }

        let visibleNames = formatTruncatedNames(sorted.map(\.nickname), maxVisible: maxVisibleNames)
        let chipLabel = "\(sorted.count) low batt: \(visibleNames)"
        let severityHeader = worstSeverity == .critical ? "Critical battery alert" : "Low battery alert"
        let voiceOverList = sorted
            .map { item in
                let tier = item.level == .critical ? "critical" : "warning"
                return "\(item.nickname) \(item.detailReadingLabel) (\(tier))"
            }
            .joined(separator: ", ")
        let voiceOver = "\(severityHeader) on \(sorted.count) cameras: \(voiceOverList)"

        return CameraAlertChipSummary(
            chipLabel: chipLabel,
            severity: worstSeverity,
            hasFullStorage: false,
            accessibilityLabel: voiceOver,
            detailSummary: detailSummary,
            itemCount: sorted.count
        )
    }

    /// Formats the named top-bar storage alert chip summary.
    /// - 1 camera: `"Action 6 9m"` or `"Action 6 FULL"`
    /// - 2+ cameras: `"2 low card: Action 6, Pocket 3"`, `"2 cards full: Action 6, Nano"`,
    ///   or `"2 card alerts: Action 6, Pocket 3"` when full and low alerts are mixed,
    ///   truncating 3+ names with `"+N"`.
    public static func formatStorageChip(
        _ items: [CameraStorageAlertItem],
        maxVisibleNames: Int = defaultMaxVisibleNames
    ) -> CameraAlertChipSummary? {
        let sorted = sortStorageItems(items)
        guard !sorted.isEmpty else { return nil }

        let hasFull = sorted.contains(where: { $0.level == .full })
        let allFull = sorted.allSatisfy { $0.level == .full }
        let worstSeverity: CameraAlertSeverity = sorted.contains(where: { $0.level >= .critical })
            ? .critical
            : .warning
        let detailSummary = sorted
            .map { "\($0.nickname) \($0.detailReadingLabel)" }
            .joined(separator: ", ")

        if sorted.count == 1, let only = sorted.first {
            let chipLabel = "\(only.nickname) \(only.shortReadingLabel)"
            let voiceOver = "\(only.severityTitle) on \(only.nickname): \(only.detailReadingLabel)"
            return CameraAlertChipSummary(
                chipLabel: chipLabel,
                severity: worstSeverity,
                hasFullStorage: hasFull,
                accessibilityLabel: voiceOver,
                detailSummary: detailSummary,
                itemCount: 1
            )
        }

        let visibleNames = formatTruncatedNames(sorted.map(\.nickname), maxVisible: maxVisibleNames)
        let allSDCard = sorted.allSatisfy { $0.storageMedium == .sdCard }
        let prefix: String
        if allFull {
            prefix = allSDCard ? "\(sorted.count) cards full" : "\(sorted.count) storage full"
        } else if hasFull {
            prefix = allSDCard ? "\(sorted.count) card alerts" : "\(sorted.count) storage alerts"
        } else {
            prefix = allSDCard ? "\(sorted.count) low card" : "\(sorted.count) low storage"
        }
        let chipLabel = "\(prefix): \(visibleNames)"

        let severityHeader: String
        if hasFull {
            severityHeader = "Storage full alert"
        } else if worstSeverity == .critical {
            severityHeader = "Critical storage alert"
        } else {
            severityHeader = "Low storage alert"
        }
        let voiceOverList = sorted
            .map { "\($0.nickname) \($0.severityTitle.lowercased()), \($0.detailReadingLabel)" }
            .joined(separator: ", ")
        let voiceOver = "\(severityHeader) on \(sorted.count) cameras: \(voiceOverList)"

        return CameraAlertChipSummary(
            chipLabel: chipLabel,
            severity: worstSeverity,
            hasFullStorage: hasFull,
            accessibilityLabel: voiceOver,
            detailSummary: detailSummary,
            itemCount: sorted.count
        )
    }

    /// Formats the named critical battery banner shown above the camera wall when any camera
    /// crosses into `.critical` battery.
    public static func criticalBatteryBannerMessage(from items: [CameraBatteryAlertItem]) -> String? {
        let critical = items.filter { $0.level == .critical }
        guard !critical.isEmpty else { return nil }
        let details = critical
            .map { "\($0.nickname) (\($0.readingLabel))" }
            .joined(separator: ", ")
        return "Critical camera battery: \(details)."
    }

    /// Formats the named critical/full storage banner shown above the camera wall when any camera
    /// has `.critical` or `.full` storage.
    public static func criticalStorageBannerMessage(from items: [CameraStorageAlertItem]) -> String? {
        let urgent = sortStorageItems(items.filter { $0.level >= .critical })
        guard !urgent.isEmpty else { return nil }

        let full = urgent.filter { $0.level == .full }
        let criticalOnly = urgent.filter { $0.level == .critical }

        var sentences: [String] = []
        if !full.isEmpty {
            let names = full.map(\.nickname).joined(separator: ", ")
            let allInternal = full.allSatisfy { $0.storageMedium == .internalStorage }
            let allSDCard = full.allSatisfy { $0.storageMedium == .sdCard }
            let actionText: String
            if allInternal {
                actionText = "free device storage before recording."
            } else if allSDCard {
                actionText = "swap SD card or free space before recording."
            } else {
                actionText = "free space or swap SD card before recording."
            }
            sentences.append("\(names): storage full — \(actionText)")
        }
        if !criticalOnly.isEmpty {
            let details = criticalOnly.map { item in
                if let compact = item.formattedStorageCompact, !compact.isEmpty {
                    return "\(item.nickname) (\(compact))"
                }
                return "\(item.nickname) (\(item.shortReadingLabel))"
            }.joined(separator: ", ")
            sentences.append("Critical camera storage: \(details).")
        }
        return sentences.joined(separator: " ")
    }

    /// Builds the per-camera alert summary from isolated presentation slices without observing
    /// `recordingElapsedSeconds` or `linkMetrics`.
    public static func cardAlertSummary(
        cameraID: UUID,
        nickname: String,
        role: String = "",
        isConnected: Bool,
        battery: CameraBatteryPresentation,
        storage: CameraStoragePresentation,
        preferences: ControllerPreferences
    ) -> CameraCardAlertSummary {
        cardAlertSummary(
            cameraID: cameraID,
            nickname: nickname,
            role: role,
            isConnected: isConnected,
            telemetry: CameraTelemetry(
                recording: .unknown,
                batteryPercent: battery.percent,
                isCharging: battery.isCharging,
                batteryMilliVolts: battery.milliVolts,
                batteryEstimatedMinutesRemaining: battery.estimatedMinutesRemaining,
                storageFreeMB: storage.freeMB,
                storageTotalMB: storage.totalMB,
                recordRemainingSeconds: storage.recordRemainingSeconds
            ),
            preferences: preferences,
            storageMedium: storage.medium
        )
    }

    /// Builds the per-camera alert summary driving the clickable `!` card badge and its popover.
    public static func cardAlertSummary(
        cameraID: UUID,
        nickname: String,
        role: String = "",
        isConnected: Bool,
        telemetry: CameraTelemetry,
        preferences: ControllerPreferences,
        storageMedium: CameraStorageMedium = .sdCard
    ) -> CameraCardAlertSummary {
        let cleanName = cleanNickname(nickname)
        guard isConnected else {
            return CameraCardAlertSummary(cameraID: cameraID, nickname: cleanName, role: role, entries: [])
        }

        var entries: [CameraCardAlertEntry] = []

        let batteryLevel = telemetry.batteryAlertLevel(preferences: preferences)
        if batteryLevel != .normal {
            let item = CameraBatteryAlertItem(
                cameraID: cameraID,
                nickname: cleanName,
                role: role,
                level: batteryLevel,
                batteryPercent: telemetry.batteryPercent,
                estimatedMinutesRemaining: telemetry.batteryEstimatedMinutesRemaining
            )
            entries.append(
                CameraCardAlertEntry(
                    kind: .battery,
                    severity: item.severity,
                    title: item.severityTitle,
                    reading: item.detailReadingLabel,
                    shortBadgeText: item.readingLabel,
                    systemImage: "battery.25"
                )
            )
        }

        let storageLevel = telemetry.storageAlertLevel
        if storageLevel != .normal {
            let item = CameraStorageAlertItem(
                cameraID: cameraID,
                nickname: cleanName,
                role: role,
                level: storageLevel,
                storageFreeMB: telemetry.storageFreeMB,
                recordRemainingSeconds: telemetry.recordRemainingSeconds,
                formattedStorageCompact: telemetry.formattedStorageCompact,
                storageMedium: storageMedium
            )
            entries.append(
                CameraCardAlertEntry(
                    kind: .storage,
                    severity: item.severity,
                    title: item.severityTitle,
                    reading: item.detailReadingLabel,
                    shortBadgeText: item.shortReadingLabel,
                    systemImage: storageLevel == .full ? "internaldrive.fill" : "internaldrive"
                )
            )
        }

        // Order critical alerts first, keeping battery before storage on ties.
        let ordered = entries.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.severity != rhs.element.severity {
                    return lhs.element.severity > rhs.element.severity
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)

        return CameraCardAlertSummary(
            cameraID: cameraID,
            nickname: cleanName,
            role: role,
            entries: ordered
        )
    }

    /// Formats a named Activity Log message when a camera newly crosses a battery alert threshold.
    public static func formatBatteryLogMessage(for item: CameraBatteryAlertItem) -> String {
        switch item.level {
        case .critical:
            return "Critical battery on \(item.nickname) (\(item.detailReadingLabel))."
        case .warning:
            return "Low battery on \(item.nickname) (\(item.detailReadingLabel))."
        case .normal:
            return "Battery normal on \(item.nickname) (\(item.detailReadingLabel))."
        }
    }

    /// Formats a named Activity Log message when a camera newly crosses a storage alert threshold.
    public static func formatStorageLogMessage(for item: CameraStorageAlertItem) -> String {
        switch item.level {
        case .full:
            let guidance: String
            switch item.storageMedium {
            case .sdCard:
                guidance = "swap SD card or free space before recording."
            case .internalStorage:
                guidance = "free device storage before recording."
            case .unknown:
                guidance = "free space or swap SD card before recording."
            }
            return "Storage full on \(item.nickname) — \(guidance)"
        case .critical:
            if let compact = item.formattedStorageCompact, !compact.isEmpty {
                return "Critical storage on \(item.nickname) (\(compact) left)."
            }
            return "Critical storage on \(item.nickname) (\(item.shortReadingLabel) left)."
        case .warning:
            if let compact = item.formattedStorageCompact, !compact.isEmpty {
                return "Low storage on \(item.nickname) (\(compact) left)."
            }
            return "Low storage on \(item.nickname) (\(item.shortReadingLabel) left)."
        case .normal:
            return "Storage normal on \(item.nickname)."
        }
    }

    // MARK: - Private Helpers

    private static func sortBatteryItems(_ items: [CameraBatteryAlertItem]) -> [CameraBatteryAlertItem] {
        items.enumerated()
            .filter { $0.element.level != .normal }
            .sorted { lhs, rhs in
                if lhs.element.level != rhs.element.level {
                    return lhs.element.level > rhs.element.level
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    private static func sortStorageItems(_ items: [CameraStorageAlertItem]) -> [CameraStorageAlertItem] {
        items.enumerated()
            .filter { $0.element.level != .normal }
            .sorted { lhs, rhs in
                if lhs.element.level != rhs.element.level {
                    return lhs.element.level > rhs.element.level
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    private static func formatTruncatedNames(_ names: [String], maxVisible: Int) -> String {
        let limit = max(1, maxVisible)
        let visible = names.prefix(limit).joined(separator: ", ")
        let overflow = names.count - min(names.count, limit)
        if overflow > 0 {
            return "\(visible) +\(overflow)"
        }
        return visible
    }
}

/// Structured Activity Log alert event produced by `CameraAlertTransitionTracker` on threshold escalations.
public struct CameraAlertLogEvent: Equatable, Hashable, Sendable {
    public let cameraID: UUID
    public let nickname: String
    public let kind: CameraCardAlertEntry.Kind
    public let rawCategory: String
    public let severity: ActivityLogSeverity
    public let message: String
    public let dedupeKey: String

    public init(
        cameraID: UUID,
        nickname: String,
        kind: CameraCardAlertEntry.Kind,
        rawCategory: String,
        severity: ActivityLogSeverity,
        message: String,
        dedupeKey: String
    ) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.kind = kind
        self.rawCategory = rawCategory
        self.severity = severity
        self.message = message
        self.dedupeKey = dedupeKey
    }
}

/// Tracks per-camera battery and storage alert levels so Activity Log entries and haptics only fire
/// when a camera newly escalates into `.warning`, `.critical`, or `.full`, never spamming on steady
/// telemetry ticks or boundary-wobble fluctuations, and resetting cleanly once the camera recovers
/// beyond the hysteresis margin (or plugs into power / disconnects).
public struct CameraAlertTransitionTracker: Equatable, Sendable {
    /// Percentage points above `lowBatteryWarningPercent` required before a non-charging battery
    /// clears its warning latch (prevents 25% <-> 26% voltage-bounce alert spam).
    public static let batteryRecoveryHysteresisPercent = 3
    /// Extra free MB above the 5120 MB warning threshold required before clearing a storage latch.
    public static let storageRecoveryHysteresisMB = 512
    /// Extra remaining seconds above the 900 s (15 m) warning threshold required before clearing a storage latch.
    public static let storageRecoveryHysteresisSeconds = 120
    public struct TransitionResult: Equatable, Sendable {
        public let events: [CameraAlertLogEvent]
        public let worstNewBatteryAlert: BatteryAlertLevel
        public let worstNewStorageAlert: StorageAlertLevel
        public let recoveredBatteryCameraIDs: [UUID]
        public let recoveredStorageCameraIDs: [UUID]

        public init(
            events: [CameraAlertLogEvent] = [],
            worstNewBatteryAlert: BatteryAlertLevel = .normal,
            worstNewStorageAlert: StorageAlertLevel = .normal,
            recoveredBatteryCameraIDs: [UUID] = [],
            recoveredStorageCameraIDs: [UUID] = []
        ) {
            self.events = events
            self.worstNewBatteryAlert = worstNewBatteryAlert
            self.worstNewStorageAlert = worstNewStorageAlert
            self.recoveredBatteryCameraIDs = recoveredBatteryCameraIDs
            self.recoveredStorageCameraIDs = recoveredStorageCameraIDs
        }
    }

    public struct StorageAlertSources: Equatable, Hashable, Sendable {
        public var fromCapacity: Bool
        public var fromRemainingTime: Bool

        public init(fromCapacity: Bool = false, fromRemainingTime: Bool = false) {
            self.fromCapacity = fromCapacity
            self.fromRemainingTime = fromRemainingTime
        }
    }

    public private(set) var lastBatteryLevels: [UUID: BatteryAlertLevel] = [:]
    public private(set) var lastStorageLevels: [UUID: StorageAlertLevel] = [:]
    private var lastStorageAlertSources: [UUID: StorageAlertSources] = [:]

    public init() {}

    /// Evaluates the latest camera snapshots and returns only newly escalated alert events.
    public mutating func update(snapshots: [CameraAlertSnapshot]) -> TransitionResult {
        var events: [CameraAlertLogEvent] = []
        var worstNewBattery: BatteryAlertLevel = .normal
        var worstNewStorage: StorageAlertLevel = .normal
        var recoveredBattery: [UUID] = []
        var recoveredStorage: [UUID] = []

        let activeIDs = Set(snapshots.map(\.cameraID))

        // Prune removed cameras and report recovery if they previously had an active alert.
        for (id, prevBattery) in lastBatteryLevels where !activeIDs.contains(id) {
            if prevBattery != .normal {
                recoveredBattery.append(id)
            }
            lastBatteryLevels.removeValue(forKey: id)
        }
        for (id, prevStorage) in lastStorageLevels where !activeIDs.contains(id) {
            if prevStorage != .normal {
                recoveredStorage.append(id)
            }
            lastStorageLevels.removeValue(forKey: id)
            lastStorageAlertSources.removeValue(forKey: id)
        }

        for snap in snapshots {
            let id = snap.cameraID
            let currentBattery: BatteryAlertLevel = snap.isConnected ? snap.batteryAlertLevel : .normal
            let previousBattery = lastBatteryLevels[id] ?? .normal

            if currentBattery == .normal {
                let recoveredBatteryClearly = Self.hasBatteryRecoveredClearly(snapshot: snap)
                if previousBattery != .normal && recoveredBatteryClearly {
                    recoveredBattery.append(id)
                    lastBatteryLevels[id] = .normal
                } else if previousBattery == .normal {
                    lastBatteryLevels[id] = .normal
                }
            } else if currentBattery > previousBattery {
                lastBatteryLevels[id] = currentBattery
                if currentBattery > worstNewBattery {
                    worstNewBattery = currentBattery
                }
                let item = CameraBatteryAlertItem(
                    cameraID: id,
                    nickname: snap.nickname,
                    role: snap.role,
                    level: currentBattery,
                    batteryPercent: snap.telemetry.batteryPercent,
                    estimatedMinutesRemaining: snap.telemetry.batteryEstimatedMinutesRemaining
                )
                let severity: ActivityLogSeverity = currentBattery == .critical ? .critical : .warning
                events.append(
                    CameraAlertLogEvent(
                        cameraID: id,
                        nickname: item.nickname,
                        kind: .battery,
                        rawCategory: "cam:\(item.nickname)",
                        severity: severity,
                        message: CameraAlertSummaryFormatter.formatBatteryLogMessage(for: item),
                        dedupeKey: "alert-battery-\(id.uuidString)"
                    )
                )
            }
            // Note: If `currentBattery < previousBattery` while still above `.normal`
            // (e.g. 15% <-> 16% wobble), retain `previousBattery` as high-water mark
            // until the camera fully recovers beyond the hysteresis margin or starts charging.

            let currentStorage: StorageAlertLevel = snap.isConnected ? snap.storageAlertLevel : .normal
            let previousStorage = lastStorageLevels[id] ?? .normal

            if currentStorage == .normal {
                let requiredSources = lastStorageAlertSources[id] ?? StorageAlertSources()
                let recoveredStorageClearly = Self.hasStorageRecoveredClearly(
                    snapshot: snap,
                    requiredSources: requiredSources
                )
                if previousStorage != .normal && recoveredStorageClearly {
                    recoveredStorage.append(id)
                    lastStorageLevels[id] = .normal
                    lastStorageAlertSources.removeValue(forKey: id)
                } else if previousStorage == .normal {
                    lastStorageLevels[id] = .normal
                    lastStorageAlertSources.removeValue(forKey: id)
                }
            } else {
                var mergedSources = lastStorageAlertSources[id] ?? StorageAlertSources()
                if let freeMB = snap.telemetry.storageFreeMB, freeMB < 5120 {
                    mergedSources.fromCapacity = true
                }
                // Treat remainingSec == 0 paired with freeMB == 0 as capacity-derived (DJI synthesizes
                // 0s when freeMB == 0) so capacity-only recovery frames (e.g. 0x02/0xDC after SD swap)
                // clear the latch even when remaining time is unreported.
                let isCapacitySynthesizedZero = (snap.telemetry.storageFreeMB == 0 && snap.telemetry.recordRemainingSeconds == 0)
                if !isCapacitySynthesizedZero,
                   let remainSec = snap.telemetry.recordRemainingSeconds,
                   remainSec < 900
                {
                    mergedSources.fromRemainingTime = true
                }
                lastStorageAlertSources[id] = mergedSources

                if currentStorage > previousStorage {
                    lastStorageLevels[id] = currentStorage
                    if currentStorage > worstNewStorage {
                        worstNewStorage = currentStorage
                    }
                    let item = CameraStorageAlertItem(
                        cameraID: id,
                        nickname: snap.nickname,
                        role: snap.role,
                        level: currentStorage,
                        storageFreeMB: snap.telemetry.storageFreeMB,
                        recordRemainingSeconds: snap.telemetry.recordRemainingSeconds,
                        formattedStorageCompact: snap.telemetry.formattedStorageCompact,
                        storageMedium: snap.storageMedium
                    )
                    let severity: ActivityLogSeverity = currentStorage >= .critical ? .critical : .warning
                    events.append(
                        CameraAlertLogEvent(
                            cameraID: id,
                            nickname: item.nickname,
                            kind: .storage,
                            rawCategory: "cam:\(item.nickname)",
                            severity: severity,
                            message: CameraAlertSummaryFormatter.formatStorageLogMessage(for: item),
                            dedupeKey: "alert-storage-\(id.uuidString)"
                        )
                    )
                }
            }
        }

        return TransitionResult(
            events: events,
            worstNewBatteryAlert: worstNewBattery,
            worstNewStorageAlert: worstNewStorage,
            recoveredBatteryCameraIDs: recoveredBattery,
            recoveredStorageCameraIDs: recoveredStorage
        )
    }

    public static func hasBatteryRecoveredClearly(snapshot: CameraAlertSnapshot) -> Bool {
        if !snapshot.isConnected || snapshot.telemetry.isCharging == true {
            return true
        }
        // Preserve previous alert latch when battery telemetry is temporarily unavailable while connected.
        guard let pct = snapshot.telemetry.batteryPercent else {
            return false
        }
        return pct >= snapshot.batteryWarningThresholdPercent + batteryRecoveryHysteresisPercent
    }

    public static func hasStorageRecoveredClearly(
        snapshot: CameraAlertSnapshot,
        requiredSources: StorageAlertSources = StorageAlertSources()
    ) -> Bool {
        if !snapshot.isConnected {
            return true
        }
        let freeMB = snapshot.telemetry.storageFreeMB
        let remainingSec = snapshot.telemetry.recordRemainingSeconds
        // Preserve previous alert latch if stale storage telemetry expired to nil while still connected.
        guard freeMB != nil || remainingSec != nil else {
            return false
        }
        if requiredSources.fromCapacity {
            guard let freeMB, freeMB >= 5120 + storageRecoveryHysteresisMB else {
                return false
            }
        } else if let freeMB, freeMB < 5120 + storageRecoveryHysteresisMB {
            return false
        }
        if requiredSources.fromRemainingTime {
            guard let remainingSec, remainingSec >= 900 + storageRecoveryHysteresisSeconds else {
                return false
            }
        } else if let remainingSec, remainingSec < 900 + storageRecoveryHysteresisSeconds {
            return false
        }
        return true
    }

    /// Rebases latched battery levels downward when the operator changes alert thresholds in
    /// Preferences (e.g. lowering critical from 15% to 5%) so future threshold crossings still fire.
    public mutating func rebaseBatteryLevels(snapshots: [CameraAlertSnapshot]) {
        for snap in snapshots {
            let current: BatteryAlertLevel = snap.isConnected ? snap.batteryAlertLevel : .normal
            if let existing = lastBatteryLevels[snap.cameraID], current < existing {
                lastBatteryLevels[snap.cameraID] = current
            }
        }
    }

    /// Resets all tracked camera alert state.
    public mutating func reset() {
        lastBatteryLevels.removeAll()
        lastStorageLevels.removeAll()
        lastStorageAlertSources.removeAll()
    }
}
