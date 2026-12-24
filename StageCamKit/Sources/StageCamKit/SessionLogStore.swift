import Foundation
import Observation

/// Severity level for structured Activity Log entries and UI notifications.
public enum ActivityLogSeverity: String, Codable, CaseIterable, Comparable, Hashable, Sendable {
    case info
    case warning
    case critical

    private var sortOrder: Int {
        switch self {
        case .info: 0
        case .warning: 1
        case .critical: 2
        }
    }

    public static func < (lhs: ActivityLogSeverity, rhs: ActivityLogSeverity) -> Bool {
        lhs.sortOrder < rhs.sortOrder
    }

    public var label: String {
        switch self {
        case .info: "Info"
        case .warning: "Warning"
        case .critical: "Critical"
        }
    }

    /// Warnings and critical errors stay pinned on screen and increment the unread alert badge.
    public var isHighPriority: Bool {
        self >= .warning
    }

    /// Infers severity for legacy 2-argument `SessionLogStore.append(_:_:)` callers without
    /// misclassifying zero-failure telemetry summaries (such as `failed=0` or `errors=0`).
    public static func infer(category: String, message: String) -> ActivityLogSeverity {
        let lowerCategory = category.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lower = message.lowercased()

        let criticalMarkers = [
            "storage full",
            "card full",
            "[critical]",
            "critical:",
            "critical error",
            "critical battery",
            "critical storage",
            "fatal:",
            "fatal error",
            "recording failed",
            "failed to start recording",
            "failed to stop recording",
            "disconnect during rec",
            "disconnected while recording",
            "lost connection while recording",
            "dropped while recording",
            "corrupt",
            "startrecording -> outcomeunknown",
            "stoprecording -> outcomeunknown",
            "startrecording -> timedout",
            "stoprecording -> timedout",
            "startrecording -> timeout",
            "stoprecording -> timeout",
            "startrecording -> notsent",
            "stoprecording -> notsent",
            "startrecording -> acceptedunconfirmed",
            "stoprecording -> acceptedunconfirmed",
            "startrecording -> rejected",
            "stoprecording -> rejected",
            "startrecording -> refused",
            "stoprecording -> refused",
        ]
        if criticalMarkers.contains(where: { lower.contains($0) }) {
            return .critical
        }

        if let failedCount = extractMetricCount(named: "failed", in: lower), failedCount > 0 {
            if lowerCategory == "group" || lowerCategory == "recording" {
                return .critical
            }
            return .warning
        }

        if lower.contains("persisted=false") {
            return .warning
        }

        let warningMarkers = [
            "warning",
            "warn:",
            "[warn]",
            "mismatch",
            "stale",
            "interrupted",
            "aborted",
            "timed out",
            "timedout",
            "timeout",
            "outcomeunknown",
            "notsent",
            "acceptedunconfirmed",
            "rejected",
            "refused",
            "could not",
            "unable to",
            "error:",
            "failed:",
            "failed to ",
            "download failed",
            "browse failed",
            "browse blocked",
            "download blocked",
            "storage preflight blocked",
            "playback failed",
            "listener failed",
            "start failed",
            "stop failed",
            "save failed",
            "wrong wi-fi",
            "subnet",
            "low battery",
            "low storage",
            "thermal throttle",
            "thermal pause",
        ]
        if warningMarkers.contains(where: { lower.contains($0) }) {
            return .warning
        }

        return .info
    }

    private static func extractMetricCount(named key: String, in lowercasedText: String) -> Int? {
        let token = "\(key)="
        var searchRange = lowercasedText.startIndex..<lowercasedText.endIndex
        while let matchRange = lowercasedText.range(of: token, range: searchRange) {
            let digitsStart = matchRange.upperBound
            var digitsEnd = digitsStart
            while digitsEnd < lowercasedText.endIndex, lowercasedText[digitsEnd].isNumber {
                digitsEnd = lowercasedText.index(after: digitsEnd)
            }
            if digitsEnd > digitsStart, let value = Int(lowercasedText[digitsStart..<digitsEnd]) {
                return value
            }
            searchRange = matchRange.upperBound..<lowercasedText.endIndex
        }
        return nil
    }
}

/// Quick severity filter chips for `ActivityLogView`.
public enum ActivityLogSeverityFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all
    case warningsAndErrors
    case info

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .all: "All"
        case .warningsAndErrors: "Warnings & Errors"
        case .info: "Info"
        }
    }

    public func matches(_ severity: ActivityLogSeverity) -> Bool {
        switch self {
        case .all: true
        case .warningsAndErrors: severity.isHighPriority
        case .info: severity == .info
        }
    }
}

/// High-level functional categories for filtering the in-app Activity Log.
public enum ActivityLogCategory: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case recording
    case cameras
    case stealth
    case offload
    case timecode
    case director
    case system

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .recording: "Recording"
        case .cameras: "Cameras"
        case .stealth: "Stealth"
        case .offload: "Offload"
        case .timecode: "Timecode"
        case .director: "Director"
        case .system: "System"
        }
    }

    public var systemImage: String {
        switch self {
        case .recording: "record.circle"
        case .cameras: "video"
        case .stealth: "moon.fill"
        case .offload: "tray.and.arrow.down"
        case .timecode: "clock"
        case .director: "rectangle.split.2x1"
        case .system: "gearshape"
        }
    }

    /// Maps raw `SessionLogStore` category tags (such as `"group"`, `"dji"`, `"ltc"`, `"cam:Wide"`,
    /// `"phone:Wide"`, `"insta360:Wide"`, `"insta360-luna:Wide"`, `"zoom-bta1"`) onto filter groups.
    public static func classify(rawCategory: String) -> ActivityLogCategory {
        let normalized = rawCategory.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasPrefix("cam:")
            || normalized.hasPrefix("phone:")
            || normalized.hasPrefix("insta360:")
            || normalized.hasPrefix("insta360-luna:")
        {
            return .cameras
        }
        switch normalized {
        case "group", "recording", "marker", "cue", "take":
            return .recording
        case "dji", "phone", "phoneserver", "phonecamera", "connectall",
             "preset", "fps", "shotrecall", "insta360", "insta360-ble", "insta360-luna",
             "zoom", "zoom-bta1", "woodstock", "camera", "cameras", "audio":
            return .cameras
        case "stealth":
            return .stealth
        case "offload", "media", "clips":
            return .offload
        case "timecode", "ltc":
            return .timecode
        case "director", "switcher":
            return .director
        default:
            return .system
        }
    }
}

/// Structured, immutable entry surfaced in the live in-app Activity Log.
public struct ActivityLogEntry: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let category: ActivityLogCategory
    public let rawCategory: String
    public let severity: ActivityLogSeverity
    public let message: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        category: ActivityLogCategory,
        rawCategory: String? = nil,
        severity: ActivityLogSeverity = .info,
        message: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.category = category
        self.rawCategory = rawCategory ?? category.rawValue
        self.severity = severity
        self.message = message
    }

    public func matches(
        severityFilter: ActivityLogSeverityFilter,
        categoryFilter: ActivityLogCategory?,
        searchText: String
    ) -> Bool {
        guard severityFilter.matches(severity) else { return false }
        if let categoryFilter, category != categoryFilter {
            return false
        }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return message.localizedCaseInsensitiveContains(query)
            || rawCategory.localizedCaseInsensitiveContains(query)
            || category.label.localizedCaseInsensitiveContains(query)
            || severity.label.localizedCaseInsensitiveContains(query)
    }

    public static func filter(
        _ entries: [ActivityLogEntry],
        severity: ActivityLogSeverityFilter = .all,
        category: ActivityLogCategory? = nil,
        searchText: String = ""
    ) -> [ActivityLogEntry] {
        entries.filter {
            $0.matches(severityFilter: severity, categoryFilter: category, searchText: searchText)
        }
    }
}

/// Rolling file log stored in `Application Support/StageCam/session.log` (secret-free) paired with
/// a bounded, observable in-memory ring buffer for live in-app Activity Log viewing.
@Observable
public final class SessionLogStore: @unchecked Sendable {
    public static let defaultMaxEntries = 500
    public static let shared = SessionLogStore(fileURL: defaultURL())

    /// O(1) circular ring buffer avoiding array-shift copies on steady-state appends.
    private struct EntryRingBuffer {
        private var slots: [(seq: UInt64, entry: ActivityLogEntry)?]
        private var head: Int = 0
        private(set) var count: Int = 0
        let capacity: Int

        init(capacity: Int) {
            self.capacity = max(1, capacity)
            self.slots = []
        }

        mutating func append(_ item: (seq: UInt64, entry: ActivityLogEntry)) {
            if slots.count < capacity {
                if head == 0 {
                    slots.append(item)
                    count += 1
                    return
                }
                // Normalize if previously trimmed with non-zero head.
                let ordered = snapshotItems()
                slots = ordered.map { Optional($0) }
                head = 0
                if slots.count < capacity {
                    slots.append(item)
                    count = slots.count
                    return
                }
            }
            if count < capacity {
                let tail = (head + count) % capacity
                slots[tail] = item
                count += 1
            } else {
                slots[head] = item
                head = (head + 1) % capacity
            }
        }

        mutating func removeAll() {
            slots.removeAll(keepingCapacity: true)
            head = 0
            count = 0
        }

        @discardableResult
        mutating func trim(keepingLatest keepCount: Int) -> Int {
            let clamped = max(0, keepCount)
            let overflow = max(0, count - clamped)
            guard overflow > 0 else { return 0 }
            if clamped == 0 {
                removeAll()
                return overflow
            }
            let slotCount = slots.count
            for _ in 0..<overflow {
                slots[head] = nil
                head = (head + 1) % slotCount
            }
            count = clamped
            return overflow
        }

        /// Replaces buffer contents with `[hydrated...] + [existing...]`, keeping the trailing `capacity`
        /// items so prior disk history merges chronologically ahead of entries appended after `init`.
        mutating func mergeHydrated(_ hydrated: [(seq: UInt64, entry: ActivityLogEntry)], cap: Int) {
            let effectiveCap = min(capacity, max(0, cap))
            guard effectiveCap > 0 else {
                removeAll()
                return
            }
            let existing = snapshotItems()
            var merged: [(seq: UInt64, entry: ActivityLogEntry)] = []
            let total = hydrated.count + existing.count
            let dropCount = max(0, total - effectiveCap)
            merged.reserveCapacity(min(total, effectiveCap))
            if dropCount < hydrated.count {
                merged.append(contentsOf: hydrated.dropFirst(dropCount))
                merged.append(contentsOf: existing)
            } else {
                merged.append(contentsOf: existing.dropFirst(dropCount - hydrated.count))
            }
            slots = merged.map { Optional($0) }
            head = 0
            count = merged.count
        }

        func snapshotItems() -> [(seq: UInt64, entry: ActivityLogEntry)] {
            guard count > 0, !slots.isEmpty else { return [] }
            let slotCount = slots.count
            var result: [(seq: UInt64, entry: ActivityLogEntry)] = []
            result.reserveCapacity(count)
            for offset in 0..<count {
                if let item = slots[(head + offset) % slotCount] {
                    result.append(item)
                }
            }
            return result
        }

        func snapshotEntries() -> [ActivityLogEntry] {
            guard count > 0, !slots.isEmpty else { return [] }
            let slotCount = slots.count
            var result: [ActivityLogEntry] = []
            result.reserveCapacity(count)
            for offset in 0..<count {
                if let item = slots[(head + offset) % slotCount] {
                    result.append(item.entry)
                }
            }
            return result
        }
    }

    /// Live chronological entries (oldest first, newest last) bounded to `maxEntries`.
    /// Updated synchronously when appended on `@MainActor` and asynchronously from background threads.
    @MainActor public private(set) var entries: [ActivityLogEntry] = []

    @ObservationIgnored public let fileURL: URL
    @ObservationIgnored public let maxEntries: Int
    @ObservationIgnored public let mirrorToOSLog: Bool
    @ObservationIgnored private let maxBytes: Int
    @ObservationIgnored private let keepBytes: Int
    @ObservationIgnored private let queue = DispatchQueue(label: "com.littledoginds.stagecam.sessionlog")
    @ObservationIgnored private let stateLock = NSLock()
    @ObservationIgnored private var ringBuffer: EntryRingBuffer
    @ObservationIgnored private var ringGeneration: UInt64 = 0
    @ObservationIgnored private var clearEpoch: UInt64 = 0
    @ObservationIgnored private var memoryTrimEpoch: UInt64 = 0
    @ObservationIgnored private var pendingMainDelivery: [(seq: UInt64, entry: ActivityLogEntry)] = []
    @ObservationIgnored private var nextSequence: UInt64 = 0
    @ObservationIgnored private var observers: [UUID: @MainActor (ActivityLogEntry) -> Void] = [:]
    @ObservationIgnored private var appliedFileAttributes = false
    @ObservationIgnored private var hasReportedDiskWriteFailure = false
    @ObservationIgnored private var _diskWriteFailureCount = 0
    @ObservationIgnored @MainActor private var lastDeliveredSequence: UInt64 = 0
    @ObservationIgnored @MainActor private var lastAppliedEntrySequence: UInt64 = 0
    @ObservationIgnored @MainActor private var syncedRingGeneration: UInt64 = 0
    @ObservationIgnored @MainActor private var isDrainingOnMain = false

    public init(
        fileURL: URL,
        maxBytes: Int = 256 * 1024,
        keepBytes: Int = 128 * 1024,
        maxEntries: Int = defaultMaxEntries,
        hydrateFromDisk: Bool = true,
        mirrorToOSLog: Bool = true
    ) {
        self.fileURL = fileURL
        self.maxBytes = maxBytes
        self.keepBytes = keepBytes
        let safeMax = max(1, maxEntries)
        self.maxEntries = safeMax
        self.mirrorToOSLog = mirrorToOSLog
        self.ringBuffer = EntryRingBuffer(capacity: safeMax)

        if hydrateFromDisk {
            // Hydrate prior disk history asynchronously on the serial log queue so `init` never
            // blocks the main thread; because `queue` is serial, hydration runs strictly ahead of
            // any subsequent `append` disk writes and merges chronologically by sequence order.
            queue.async { [weak self] in
                guard let self else { return }
                let hydrated = Self.loadExistingEntries(from: fileURL, limit: safeMax)
                guard !hydrated.isEmpty else { return }

                self.stateLock.lock()
                // Never resurrect erased or memory-trimmed disk history if clear/trim already ran.
                guard self.clearEpoch == 0 && self.memoryTrimEpoch == 0 else {
                    self.stateLock.unlock()
                    return
                }
                let taggedHydrated = hydrated.map { (seq: UInt64(0), entry: $0) }
                self.ringBuffer.mergeHydrated(taggedHydrated, cap: safeMax)
                self.ringGeneration &+= 1
                self.stateLock.unlock()

                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.drainPendingOnMain()
                    }
                }
            }
        }
    }

    public static func defaultURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base
            .appendingPathComponent("StageCam", isDirectory: true)
            .appendingPathComponent("session.log")
    }

    /// Thread-safe snapshot of retained in-memory entries (oldest first).
    public func currentEntries() -> [ActivityLogEntry] {
        stateLock.lock()
        let snapshot = ringBuffer.snapshotEntries()
        stateLock.unlock()
        return snapshot
    }

    /// Thread-safe count of retained in-memory entries.
    public var entryCount: Int {
        stateLock.lock()
        let count = ringBuffer.count
        stateLock.unlock()
        return count
    }

    /// Thread-safe count of persistent disk-write failures encountered by this store.
    public var diskWriteFailureCount: Int {
        stateLock.lock()
        let count = _diskWriteFailureCount
        stateLock.unlock()
        return count
    }

    /// Checks whether a persisted `session.log` file exists on disk strictly off `@MainActor`
    /// on the serial log queue so SwiftUI views never call `FileManager.fileExists` inside `body`.
    public func hasPersistedLogFileAsync() async -> Bool {
        let url = fileURL
        return await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: FileManager.default.fileExists(atPath: url.path))
            }
        }
    }

    /// Registers a `@MainActor` observer notified in arrival order for each appended entry.
    @discardableResult
    public func addObserver(_ handler: @escaping @MainActor (ActivityLogEntry) -> Void) -> UUID {
        let token = UUID()
        stateLock.lock()
        observers[token] = handler
        stateLock.unlock()
        return token
    }

    /// Removes a previously registered observer (safe to call from `nonisolated deinit`).
    public func removeObserver(_ token: UUID) {
        stateLock.lock()
        observers.removeValue(forKey: token)
        stateLock.unlock()
    }

    /// Appends a secret-redacted entry to the in-memory ring buffer and the persistent rolling log file.
    /// When `severity` is omitted (`nil`), severity is automatically inferred from the message.
    @discardableResult
    public func append(
        _ category: String,
        _ message: String,
        severity: ActivityLogSeverity? = nil,
        timestamp: Date? = nil,
        id: UUID = UUID()
    ) -> ActivityLogEntry {
        let now = timestamp ?? Date()
        let redactedCategory = Self.redactSensitiveContent(category)
        let redactedMessage = Self.redactSensitiveContent(message)
        let resolvedSeverity = severity ?? ActivityLogSeverity.infer(
            category: redactedCategory,
            message: redactedMessage
        )
        let resolvedCategory = ActivityLogCategory.classify(rawCategory: redactedCategory)
        let entry = ActivityLogEntry(
            id: id,
            timestamp: now,
            category: resolvedCategory,
            rawCategory: redactedCategory,
            severity: resolvedSeverity,
            message: redactedMessage
        )

        let escapedCategory = Self.escapeCategoryDelimiters(redactedCategory)
        let severityTag: String
        switch resolvedSeverity {
        case .info:
            severityTag = "[INFO]"
        case .warning:
            severityTag = "[WARN]"
        case .critical:
            severityTag = "[CRITICAL]"
        }

        // Enqueue the disk write while holding `stateLock` (queue.async is non-blocking and never
        // acquires `stateLock`) so disk order strictly matches ring-buffer sequence order even under
        // concurrent producers or re-entrant observers.
        stateLock.lock()
        nextSequence += 1
        let seq = nextSequence
        ringBuffer.append((seq, entry))
        pendingMainDelivery.append((seq, entry))
        trimPendingDeliveryLocked()
        queue.async { [self] in
            if self.mirrorToOSLog {
                StageCamTelemetry.emit(entry: entry)
            }
            let timestampString = ShowTakeISO8601Codec.formatFractional(now)
            let line = "\(timestampString) [\(escapedCategory)] \(severityTag) \(redactedMessage)\n"
            self.writeLineToDisk(line)
        }
        stateLock.unlock()

        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.drainPendingOnMain()
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.drainPendingOnMain()
                }
            }
        }

        return entry
    }

    /// Clears retained in-memory entries without touching the on-disk rolling log file.
    /// Synchronizes `@MainActor entries` from the live ring buffer so a delayed main-queue block
    /// can never erase newer entries appended after the clear.
    public func clearInMemoryEntries() {
        stateLock.lock()
        clearEpoch &+= 1
        ringBuffer.removeAll()
        pendingMainDelivery.removeAll(keepingCapacity: true)
        ringGeneration &+= 1
        stateLock.unlock()

        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.drainPendingOnMain()
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.drainPendingOnMain()
                }
            }
        }
    }

    /// Trims retained in-memory entries down to at most `count` most-recent entries without
    /// touching the on-disk rolling `session.log` file. Safe to call under iOS memory pressure.
    /// Returns the number of entries evicted from memory.
    @discardableResult
    public func trimInMemoryEntries(keepingLatest count: Int) -> Int {
        let keepCount = max(0, count)
        stateLock.lock()
        memoryTrimEpoch &+= 1
        let overflow = ringBuffer.trim(keepingLatest: keepCount)
        if overflow > 0 {
            ringGeneration &+= 1
        }
        if pendingMainDelivery.count > keepCount {
            // Preserve undelivered high-priority alerts while dropping stale info bursts.
            var infoToDrop = pendingMainDelivery.count - keepCount
            let beforePending = pendingMainDelivery.count
            pendingMainDelivery.removeAll { item in
                if infoToDrop > 0 && !item.entry.severity.isHighPriority {
                    infoToDrop -= 1
                    return true
                }
                return false
            }
            if pendingMainDelivery.count != beforePending {
                ringGeneration &+= 1
            }
        }
        stateLock.unlock()

        if overflow > 0 {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self.drainPendingOnMain()
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.drainPendingOnMain()
                    }
                }
            }
        }
        return overflow
    }

    /// Waits for all queued disk hydration and file writes to finish, and drains any newly
    /// hydrated/queued entries into `@MainActor entries` when invoked on the main thread
    /// (preserving deterministic tests).
    public func flush() {
        queue.sync {}
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.drainPendingOnMain()
            }
        }
    }

    /// Produces a fully secret- and coordinate-redacted plain-text export of the session log
    /// strictly off `@MainActor` on the log store's serial I/O queue.
    public func sanitizedExportTextAsync() async -> String {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: self.buildSanitizedExportTextOnQueue())
            }
        }
    }

    /// Produces a fully secret- and coordinate-redacted plain-text export of the session log,
    /// sanitizing even legacy pre-upgrade lines on disk so raw credentials or GPS coordinates
    /// can never leave the device via Share/Export.
    public func sanitizedExportText() -> String {
        queue.sync {
            buildSanitizedExportTextOnQueue()
        }
    }

    private func buildSanitizedExportTextOnQueue() -> String {
        if FileManager.default.fileExists(atPath: fileURL.path),
           let data = try? Data(contentsOf: fileURL),
           let rawText = String(data: data, encoding: .utf8)
        {
            let sanitizedLines = rawText
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { Self.redactSensitiveContent(String($0)) }
            let joined = sanitizedLines.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !joined.isEmpty {
                return joined + "\n"
            }
        }
        let snapshot = currentEntries()
        let lines = snapshot.map { entry in
            let ts = ShowTakeISO8601Codec.formatFractional(entry.timestamp)
            let escapedCategory = Self.escapeCategoryDelimiters(entry.rawCategory)
            let tag = "[\(entry.severity.label.uppercased())]"
            return "\(ts) [\(escapedCategory)] \(tag) \(Self.redactSensitiveContent(entry.message))"
        }
        return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    /// Redacts Wi-Fi passwords, passcodes, auth tokens, quoted/JSON secrets, and GPS coordinates
    /// so sensitive values never enter the persistent log file, in-app Activity Log, or exports.
    /// Uses a zero-allocation UTF-8 trigger pre-scan to skip regex passes on safe/static strings
    /// with 100% mathematical equivalence to evaluating all rules.
    public static func redactSensitiveContent(_ message: String) -> String {
        guard !message.isEmpty else { return message }
        let scan = scanRedactionTriggers(in: message)
        var sanitized = scan.hasLineBreak ? sanitizeSingleLine(message) : message
        guard scan.mayMatchSecret || scan.mayMatchCoordinate else {
            return sanitized
        }
        if scan.mayMatchSecret {
            for rule in secretRedactionRules {
                let fullRange = NSRange(sanitized.startIndex..<sanitized.endIndex, in: sanitized)
                sanitized = rule.regex.stringByReplacingMatches(
                    in: sanitized,
                    options: [],
                    range: fullRange,
                    withTemplate: rule.replacement
                )
            }
        }
        if scan.mayMatchCoordinate, let coordRule = coordinateRedactionRule {
            let fullRange = NSRange(sanitized.startIndex..<sanitized.endIndex, in: sanitized)
            sanitized = coordRule.regex.stringByReplacingMatches(
                in: sanitized,
                options: [],
                range: fullRange,
                withTemplate: coordRule.replacement
            )
        }
        return sanitized
    }

    private struct RedactionTriggerScan {
        let hasLineBreak: Bool
        let mayMatchSecret: Bool
        let mayMatchCoordinate: Bool
    }

    /// Single-pass zero-allocation UTF-8 pre-scan checking the exact ASCII literal triggers required
    /// by `secretRedactionRules` (`:`/`=` + `pass`/`psk`/`secret`/`auth`/`api`, or `bearer`) and
    /// `coordinateRedactionRule` (`:`/`=` + `lat`/`lon`/`lng`), plus `\r`/`\n` presence.
    private static func scanRedactionTriggers(in text: String) -> RedactionTriggerScan {
        if let result = text.utf8.withContiguousStorageIfAvailable({ scanRedactionTriggers(in: $0) }) {
            return result
        }
        let bytes = Array(text.utf8)
        return bytes.withUnsafeBufferPointer { scanRedactionTriggers(in: $0) }
    }

    private static func scanRedactionTriggers(in bytes: UnsafeBufferPointer<UInt8>) -> RedactionTriggerScan {
        var hasLineBreak = false
        var hasDelimiter = false
        var hasBearer = false
        var hasSecretKeyWord = false
        var hasCoordKeyWord = false

        let count = bytes.count

        @inline(__always)
        func lower(_ b: UInt8) -> UInt8 {
            (b >= 65 && b <= 90) ? (b &+ 32) : b
        }

        @inline(__always)
        func matches(_ i: Int, _ a: UInt8, _ b: UInt8, _ c: UInt8) -> Bool {
            i + 2 < count && lower(bytes[i]) == a && lower(bytes[i + 1]) == b && lower(bytes[i + 2]) == c
        }

        @inline(__always)
        func matches4(_ i: Int, _ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> Bool {
            i + 3 < count
                && lower(bytes[i]) == a
                && lower(bytes[i + 1]) == b
                && lower(bytes[i + 2]) == c
                && lower(bytes[i + 3]) == d
        }

        var i = 0
        while i < count {
            let raw = bytes[i]
            if raw == 0x0A || raw == 0x0D {
                hasLineBreak = true
            } else if raw == 0x3A || raw == 0x3D { // ':' or '='
                hasDelimiter = true
            } else {
                let ch = lower(raw)
                switch ch {
                case 0x70: // 'p': pass, psk
                    if !hasSecretKeyWord {
                        if matches4(i, 0x70, 0x61, 0x73, 0x73) || matches(i, 0x70, 0x73, 0x6B) {
                            hasSecretKeyWord = true
                        }
                    }
                case 0x73: // 's': secret
                    if !hasSecretKeyWord,
                       i + 5 < count,
                       matches4(i, 0x73, 0x65, 0x63, 0x72),
                       lower(bytes[i + 4]) == 0x65,
                       lower(bytes[i + 5]) == 0x74
                    {
                        hasSecretKeyWord = true
                    }
                case 0x61: // 'a': auth, api
                    if !hasSecretKeyWord {
                        if matches4(i, 0x61, 0x75, 0x74, 0x68) || matches(i, 0x61, 0x70, 0x69) {
                            hasSecretKeyWord = true
                        }
                    }
                case 0x62: // 'b': bearer
                    if !hasBearer,
                       i + 5 < count,
                       matches4(i, 0x62, 0x65, 0x61, 0x72),
                       lower(bytes[i + 4]) == 0x65,
                       lower(bytes[i + 5]) == 0x72
                    {
                        hasBearer = true
                    }
                case 0x6C: // 'l': lat, lon, lng
                    if !hasCoordKeyWord {
                        if matches(i, 0x6C, 0x61, 0x74)
                            || matches(i, 0x6C, 0x6F, 0x6E)
                            || matches(i, 0x6C, 0x6E, 0x67)
                        {
                            hasCoordKeyWord = true
                        }
                    }
                default:
                    break
                }
            }
            i += 1
        }

        return RedactionTriggerScan(
            hasLineBreak: hasLineBreak,
            mayMatchSecret: hasBearer || (hasDelimiter && hasSecretKeyWord),
            mayMatchCoordinate: hasDelimiter && hasCoordKeyWord
        )
    }

    private struct RedactionRule {
        let regex: NSRegularExpression
        let replacement: String
    }

    private static let secretRedactionRules: [RedactionRule] = {
        let specs: [(String, String)] = [
            // Quoted JSON / double-quoted key-value secrets (preserves surrounding quotes, strips full value including spaces).
            (#"(?i)("?(?:wifi_?)?(?:password|passcode|psk|secret|auth_?token|api_?key|authorization)"?\s*[:=]\s*)"(?:[^"\\]|\\.)*""#, #"$1"[REDACTED]""#),
            // Single-quoted key-value secrets (strips full value including spaces).
            (#"(?i)('?(?:wifi_?)?(?:password|passcode|psk|secret|auth_?token|api_?key|authorization)'?\s*[:=]\s*)'(?:[^'\\]|\\.)*'"#, #"$1'[REDACTED]'"#),
            // Authorization headers with scheme + credential (e.g. `Authorization: Basic dXNlcjpwYXNz`, `Authorization: Bearer tok`).
            (#"(?i)\b(authorization\s*[:=]\s*(?:basic|bearer|digest)\s+)(?!\[REDACTED\])\S+"#, "$1[REDACTED]"),
            // Bearer tokens (quoted or unquoted).
            (#"(?i)\b(bearer\s+)"(?:[^"\\]|\\.)*""#, #"$1"[REDACTED]""#),
            (#"(?i)\b(bearer\s+)(?!["']|\[REDACTED\])\S+"#, "$1[REDACTED]"),
            // Unquoted key-value secrets (redacts full value including spaces up to the next `key=`, delimiter, or end of line).
            (#"(?i)\b((?:wifi_?)?(?:password|passcode|psk|secret|auth_?token|api_?key|authorization)\s*[:=]\s*+)(?!["']|\[REDACTED\]|(?:basic|bearer|digest)\s+\[REDACTED\])(?:(?!(?:\s+(?:"?[A-Za-z0-9_.-]+"?\s*[:=]|\{)|[,;}\]])).)+"#, "$1[REDACTED]"),
        ]
        return specs.compactMap { pattern, replacement in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return RedactionRule(regex: regex, replacement: replacement)
        }
    }()

    private static let coordinateRedactionRule: RedactionRule? = {
        // Quoted or unquoted JSON/key-value GPS coordinates (handles both `+` and `-` signs).
        guard let regex = try? NSRegularExpression(
            pattern: #"(?i)("?(?:lat|latitude|lon|lng|longitude)"?\s*[:=]\s*)"?[+-]?\d+(?:\.\d+)?"?"#
        ) else { return nil }
        return RedactionRule(regex: regex, replacement: "$1[REDACTED]")
    }()

    private static func sanitizeSingleLine(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    private static func escapeCategoryDelimiters(_ category: String) -> String {
        category
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "]", with: "\\]")
    }

    private static func unescapeCategoryDelimiters(_ escaped: String) -> String {
        var result = ""
        result.reserveCapacity(escaped.count)
        var idx = escaped.startIndex
        while idx < escaped.endIndex {
            let ch = escaped[idx]
            if ch == "\\" {
                let next = escaped.index(after: idx)
                if next < escaped.endIndex, escaped[next] == "]" || escaped[next] == "\\" {
                    result.append(escaped[next])
                    idx = escaped.index(after: next)
                    continue
                }
            }
            result.append(ch)
            idx = escaped.index(after: idx)
        }
        return result
    }

    /// Keeps pending main-actor delivery bounded for `.info` bursts without ever evicting
    /// undelivered `.warning` or `.critical` alerts before observers receive them.
    private func trimPendingDeliveryLocked() {
        let infoLimit = max(maxEntries, 256)
        let infoCount = pendingMainDelivery.reduce(into: 0) { count, item in
            if !item.entry.severity.isHighPriority {
                count += 1
            }
        }
        guard infoCount > infoLimit else { return }
        var toDrop = infoCount - infoLimit
        let beforeCount = pendingMainDelivery.count
        pendingMainDelivery.removeAll { item in
            if toDrop > 0 && !item.entry.severity.isHighPriority {
                toDrop -= 1
                return true
            }
            return false
        }
        if pendingMainDelivery.count != beforeCount {
            ringGeneration &+= 1
        }
    }

    private func writeLineToDisk(_ line: String) {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        do {
            try StorageProtection.ensureDirectory(at: dir, excludeFromBackup: false, protect: true)
            let data = Data(line.utf8)
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: fileURL.path, isDirectory: &isDirectory) {
                if isDirectory.boolValue {
                    throw CocoaError(.fileWriteUnknown)
                }
                let attrs = try? fm.attributesOfItem(atPath: fileURL.path)
                if let size = attrs?[.size] as? Int,
                   size >= maxBytes,
                   let existing = try? Data(contentsOf: fileURL)
                {
                    let retained = Self.trimmedToLineBoundary(existing, keepBytes: keepBytes)
                    try StorageProtection.writeProtectedAtomically(
                        retained + data,
                        to: fileURL,
                        excludeFromBackup: true
                    )
                    appliedFileAttributes = true
                    hasReportedDiskWriteFailure = false
                    return
                }
                if !appliedFileAttributes {
                    do {
                        try StorageProtection.applyFileProtection(at: fileURL)
                        try StorageProtection.setExcludedFromBackup(true, at: fileURL)
                        appliedFileAttributes = true
                    } catch {
                        appliedFileAttributes = false
                    }
                }
                let handle = try FileHandle(forWritingTo: fileURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try StorageProtection.writeProtectedAtomically(
                    data,
                    to: fileURL,
                    excludeFromBackup: true
                )
                appliedFileAttributes = true
            }
            hasReportedDiskWriteFailure = false
        } catch {
            appliedFileAttributes = false
            reportDiskWriteFailureIfNeeded(error)
        }
    }

    /// Reports persistent disk-write failures once per failure episode into memory and `os.Logger`
    /// without re-enqueuing another disk write (preventing infinite recursion on full/read-only disks).
    private func reportDiskWriteFailureIfNeeded(_ error: any Error) {
        let nsError = error as NSError
        let shouldReportEpisode = !hasReportedDiskWriteFailure
        hasReportedDiskWriteFailure = true

        stateLock.lock()
        _diskWriteFailureCount += 1
        guard shouldReportEpisode else {
            stateLock.unlock()
            return
        }
        let message = "Session log disk write failed (\(nsError.domain) code=\(nsError.code)); events remain in memory"
        let entry = ActivityLogEntry(
            category: .system,
            rawCategory: "storage",
            severity: .warning,
            message: message
        )
        nextSequence += 1
        let seq = nextSequence
        ringBuffer.append((seq, entry))
        pendingMainDelivery.append((seq, entry))
        trimPendingDeliveryLocked()
        stateLock.unlock()

        if mirrorToOSLog {
            StageCamTelemetry.storage.error(
                "session-log-write-failed domain=\(nsError.domain, privacy: .public) code=\(nsError.code, privacy: .public)"
            )
        }

        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.drainPendingOnMain()
            }
        }
    }

    @MainActor
    private func drainPendingOnMain() {
        // Prevent reentrant observer appends from advancing `lastDeliveredSequence` ahead of the
        // outer batch; newly queued entries are drained on the next loop iteration in strict FIFO order.
        guard !isDrainingOnMain else { return }
        isDrainingOnMain = true
        defer { isDrainingOnMain = false }

        while true {
            stateLock.lock()
            let currentGen = ringGeneration
            let needsFullSync = (currentGen != syncedRingGeneration)
            let fullSnapshot: [ActivityLogEntry]? = needsFullSync ? ringBuffer.snapshotEntries() : nil
            let latestSeq = nextSequence
            let pending = pendingMainDelivery
            pendingMainDelivery.removeAll(keepingCapacity: true)
            let activeObservers = Array(observers.values)
            stateLock.unlock()

            if let fullSnapshot {
                entries = fullSnapshot
                syncedRingGeneration = currentGen
                lastAppliedEntrySequence = max(lastAppliedEntrySequence, latestSeq)
            } else if !pending.isEmpty {
                // Incremental in-place append + trim on `_entries` without copying the full 500-entry ring.
                let newItems = pending.filter { $0.seq > lastAppliedEntrySequence }
                if !newItems.isEmpty {
                    withMutation(keyPath: \.entries) {
                        for item in newItems {
                            _entries.append(item.entry)
                        }
                        if _entries.count > maxEntries {
                            _entries.removeFirst(_entries.count - maxEntries)
                        }
                    }
                    if let lastSeq = newItems.last?.seq {
                        lastAppliedEntrySequence = lastSeq
                    }
                }
            }

            guard !pending.isEmpty else { return }

            for item in pending where item.seq > lastDeliveredSequence {
                lastDeliveredSequence = item.seq
                for observer in activeObservers {
                    observer(item.entry)
                }
            }
        }
    }

    private static func loadExistingEntries(from url: URL, limit: Int) -> [ActivityLogEntry] {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8)
        else {
            return []
        }
        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: true)
        let tailLines = rawLines.suffix(limit)
        var parsed: [ActivityLogEntry] = []
        parsed.reserveCapacity(tailLines.count)

        for rawLine in tailLines {
            guard let entry = parseLine(String(rawLine)) else { continue }
            parsed.append(entry)
        }
        return parsed
    }

    private static func parseLine(_ line: String) -> ActivityLogEntry? {
        guard let firstSpace = line.firstIndex(of: " ") else { return nil }
        let timestampToken = String(line[..<firstSpace])
        guard let timestamp = ShowTakeISO8601Codec.parse(timestampToken) else {
            return nil
        }

        let afterTimestamp = line.index(after: firstSpace)
        guard afterTimestamp < line.endIndex, line[afterTimestamp] == "[" else {
            return nil
        }

        let categoryStart = line.index(after: afterTimestamp)
        guard let closingBracket = findUnescapedClosingBracket(in: line, from: categoryStart) else {
            return nil
        }

        let escapedCategory = String(line[categoryStart..<closingBracket])
        let rawCategory = redactSensitiveContent(unescapeCategoryDelimiters(escapedCategory))
        var messageStart = line.index(after: closingBracket)
        if messageStart < line.endIndex, line[messageStart] == " " {
            messageStart = line.index(after: messageStart)
        }

        var remainder = String(line[messageStart...])
        var explicitSeverity: ActivityLogSeverity?
        if remainder.hasPrefix("[CRITICAL] ") {
            explicitSeverity = .critical
            remainder.removeFirst("[CRITICAL] ".count)
        } else if remainder.hasPrefix("[WARN] ") {
            explicitSeverity = .warning
            remainder.removeFirst("[WARN] ".count)
        } else if remainder.hasPrefix("[INFO] ") {
            explicitSeverity = .info
            remainder.removeFirst("[INFO] ".count)
        }

        let redacted = redactSensitiveContent(remainder)
        let severity = explicitSeverity ?? ActivityLogSeverity.infer(
            category: rawCategory,
            message: redacted
        )
        return ActivityLogEntry(
            timestamp: timestamp,
            category: ActivityLogCategory.classify(rawCategory: rawCategory),
            rawCategory: rawCategory,
            severity: severity,
            message: redacted
        )
    }

    private static func findUnescapedClosingBracket(in text: String, from start: String.Index) -> String.Index? {
        var idx = start
        var escaped = false
        while idx < text.endIndex {
            let ch = text[idx]
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "]" {
                return idx
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    /// Slices the trailing `keepBytes` and advances past the first newline so rotation never
    /// splits a multibyte UTF-8 sequence or leaves a truncated first log entry.
    private static func trimmedToLineBoundary(_ existing: Data, keepBytes: Int) -> Data {
        guard keepBytes > 0 else { return Data() }
        guard existing.count > keepBytes else { return existing }
        let tail = existing.suffix(keepBytes)
        if let newlineIndex = tail.firstIndex(of: UInt8(ascii: "\n")) {
            let nextIndex = tail.index(after: newlineIndex)
            return Data(tail[nextIndex...])
        }
        return Data()
    }
}
