import Foundation
import Observation
import OpenCineCore

/// Operator preference controlling how long non-critical (`.info`) notifications remain visible
/// on the main Controls and Woodstock screens before dismissing into the Activity Log.
/// Defaults to `.off` (Log Only) so routine info and warning logs stay on the Activity Log page;
/// only `.critical` alerts stay pinned at the top of the screen regardless of this setting.
public enum NotificationLifespan: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case off
    case threeSeconds = "3s"
    case fiveSeconds = "5s"
    case tenSeconds = "10s"
    case stay

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .off: "Off (Log Only)"
        case .threeSeconds: "3 sec"
        case .fiveSeconds: "5 sec"
        case .tenSeconds: "10 sec"
        case .stay: "Stay"
        }
    }

    /// Whether `.info` notices are shown as a temporary toast on Controls/Woodstock.
    public var showsInfoToastOnMainScreen: Bool {
        self != .off
    }

    /// Auto-dismiss duration for `.info` toasts, or `nil` for `.off` and `.stay`.
    public var autoDismissDuration: Duration? {
        switch self {
        case .off, .stay: nil
        case .threeSeconds: .seconds(3)
        case .fiveSeconds: .seconds(5)
        case .tenSeconds: .seconds(10)
        }
    }

    /// Numeric auto-dismiss duration in seconds, or `nil` for `.off` and `.stay`.
    public var autoDismissSeconds: TimeInterval? {
        switch self {
        case .off, .stay: nil
        case .threeSeconds: 3
        case .fiveSeconds: 5
        case .tenSeconds: 10
        }
    }
}

/// Optional `UserDefaults` persistence seam for `NotificationLifespan`.
public enum NotificationLifespanStore {
    public static let defaultsKey = "com.littledoginds.stagecam.notificationLifespan"

    public static func load(defaults: UserDefaults = .standard) -> NotificationLifespan {
        guard let raw = defaults.string(forKey: defaultsKey),
              let parsed = NotificationLifespan(rawValue: raw)
        else {
            return .off
        }
        return parsed
    }

    public static func save(_ lifespan: NotificationLifespan, defaults: UserDefaults = .standard) {
        defaults.set(lifespan.rawValue, forKey: defaultsKey)
    }
}

/// User-facing notification routed through `ActivityNotificationController`.
public struct ActivityNotification: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let entryID: UUID?
    public let timestamp: Date
    public let category: ActivityLogCategory
    public let severity: ActivityLogSeverity
    public let message: String
    public let detail: String?
    public let dedupeKey: String?

    public init(
        id: UUID = UUID(),
        entryID: UUID? = nil,
        timestamp: Date = Date(),
        category: ActivityLogCategory,
        severity: ActivityLogSeverity,
        message: String,
        detail: String? = nil,
        dedupeKey: String? = nil
    ) {
        self.id = id
        self.entryID = entryID
        self.timestamp = timestamp
        self.category = category
        self.severity = severity
        self.message = message
        self.detail = detail
        self.dedupeKey = dedupeKey
    }
}

/// Deterministic `@MainActor` controller governing main-screen notification presentation:
/// - `.info` notices obey `NotificationLifespan` (default `.off` / Log Only; optional `3s`/`5s`/`10s`
///   auto-dismiss or `.stay`) and always remain browsable on the dedicated Activity Log page.
/// - `.warning` entries remain on the Activity Log page without pinning banners at the top of
///   Controls or Woodstock, while still incrementing `unreadAlertCount` until the operator opens the log.
/// - `.critical` alerts ALWAYS stay pinned at the top of the screen until acknowledged or resolved
///   regardless of `NotificationLifespan`, never silently evicting unresolved critical alerts, and
///   increment `unreadAlertCount` once per entry until the operator opens the Activity Log.
@MainActor
@Observable
public final class ActivityNotificationController {
    /// Maximum pinned banners rendered simultaneously so transport controls stay visible.
    /// All unresolved alerts remain retained in `pinnedAlerts` until dismissed.
    public static let maxVisiblePinnedBanners = 2

    public private(set) var lifespan: NotificationLifespan
    public private(set) var activeInfoToast: ActivityNotification?
    public private(set) var pinnedAlerts: [ActivityNotification] = []
    public private(set) var unreadAlertCount: Int = 0
    public private(set) var isActivityLogPresented: Bool = false

    /// Prioritized slice of unresolved alerts for inline display (critical alerts first, newest first)
    /// while keeping all remaining unresolved alerts retained in `pinnedAlerts`.
    public var visiblePinnedAlerts: [ActivityNotification] {
        let prioritized = pinnedAlerts.sorted { lhs, rhs in
            if lhs.severity != rhs.severity {
                return lhs.severity > rhs.severity
            }
            return lhs.timestamp > rhs.timestamp
        }
        return Array(prioritized.prefix(Self.maxVisiblePinnedBanners))
    }

    /// Number of additional unresolved safety alerts retained beyond `visiblePinnedAlerts`.
    public var hiddenPinnedAlertCount: Int {
        max(0, pinnedAlerts.count - visiblePinnedAlerts.count)
    }

    @ObservationIgnored public let logStore: SessionLogStore
    @ObservationIgnored private let dateNow: @Sendable () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored nonisolated(unsafe) private var infoDismissTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var logObserverToken: UUID?
    @ObservationIgnored private var handledPresentationEntryIDs: Set<UUID> = []
    @ObservationIgnored private var handledPresentationOrder: [UUID] = []
    @ObservationIgnored private var countedUnreadEntryIDs: Set<UUID> = []
    @ObservationIgnored private var countedUnreadOrder: [UUID] = []

    public init(
        logStore: SessionLogStore = .shared,
        lifespan: NotificationLifespan = .off,
        dateNow: @escaping @Sendable () -> Date = Date.init,
        // Named `hostSleep(for:)` avoids Swift 6.2 cross-module closure-literal async default bug.
        sleep: @escaping @Sendable (Duration) async throws -> Void = hostSleep(for:)
    ) {
        self.logStore = logStore
        self.lifespan = lifespan
        self.dateNow = dateNow
        self.sleep = sleep
        self.logObserverToken = logStore.addObserver { [weak self] entry in
            self?.handleObservedLogEntry(entry)
        }
    }

    deinit {
        infoDismissTask?.cancel()
        if let token = logObserverToken {
            logStore.removeObserver(token)
        }
    }

    /// Updates the active main-screen `.info` notification lifespan without touching pinned safety alerts.
    public func updateLifespan(_ next: NotificationLifespan) {
        lifespan = next
        infoDismissTask?.cancel()
        infoDismissTask = nil

        guard let currentToast = activeInfoToast else { return }
        if !next.showsInfoToastOnMainScreen {
            activeInfoToast = nil
            return
        }
        if let duration = next.autoDismissDuration {
            scheduleInfoAutoDismiss(for: currentToast.id, duration: duration)
        }
    }

    /// Posts a notification, recording it in `logStore` when `logToStore` is `true` and routing it
    /// according to severity and `lifespan`.
    @discardableResult
    public func post(
        category: String,
        message: String,
        severity: ActivityLogSeverity = .info,
        detail: String? = nil,
        dedupeKey: String? = nil,
        logToStore: Bool = true
    ) -> ActivityNotification {
        let now = dateNow()
        let entryID: UUID?
        let resolvedCategory: ActivityLogCategory
        let redactedMessage: String

        if logToStore {
            let preallocatedID = UUID()
            markPresentationHandled(preallocatedID)
            let entry = logStore.append(
                category,
                message,
                severity: severity,
                timestamp: now,
                id: preallocatedID
            )
            entryID = entry.id
            resolvedCategory = entry.category
            redactedMessage = entry.message
        } else {
            entryID = nil
            resolvedCategory = ActivityLogCategory.classify(rawCategory: category)
            redactedMessage = SessionLogStore.redactSensitiveContent(message)
        }

        let redactedDetail = detail.map { SessionLogStore.redactSensitiveContent($0) }
        let notification = ActivityNotification(
            entryID: entryID,
            timestamp: now,
            category: resolvedCategory,
            severity: severity,
            message: redactedMessage,
            detail: redactedDetail,
            dedupeKey: dedupeKey
        )

        route(notification, countUnread: true)
        return notification
    }

    /// Routes an already-logged `ActivityLogEntry` to the main-screen toast or pinned alert list
    /// without creating a duplicate log line or double-counting `unreadAlertCount`.
    @discardableResult
    public func routeExistingEntry(
        _ entry: ActivityLogEntry,
        detail: String? = nil,
        dedupeKey: String? = nil
    ) -> ActivityNotification {
        markPresentationHandled(entry.id)
        let redactedDetail = detail.map { SessionLogStore.redactSensitiveContent($0) }
        let notification = ActivityNotification(
            entryID: entry.id,
            timestamp: entry.timestamp,
            category: entry.category,
            severity: entry.severity,
            message: entry.message,
            detail: redactedDetail,
            dedupeKey: dedupeKey
        )
        route(notification, countUnread: true)
        return notification
    }

    /// Marks an already-logged entry as handled by a dedicated inline banner (such as
    /// `lastGroupSummary` or `lastPresetSummary`) so the log observer still counts the unread badge
    /// once without pinning a duplicate banner.
    public func markEntryHandledByDedicatedBanner(_ entryID: UUID) {
        markPresentationHandled(entryID)
    }

    public func dismissInfoToast() {
        infoDismissTask?.cancel()
        infoDismissTask = nil
        activeInfoToast = nil
    }

    public func dismissPinnedAlert(id: UUID) {
        pinnedAlerts.removeAll { $0.id == id }
    }

    public func dismissPinnedAlerts(dedupeKey: String) {
        pinnedAlerts.removeAll { $0.dedupeKey == dedupeKey }
    }

    public func dismissAllPinnedAlerts() {
        pinnedAlerts.removeAll()
    }

    public func setActivityLogPresented(_ presented: Bool) {
        isActivityLogPresented = presented
        if presented {
            unreadAlertCount = 0
        }
    }

    public func markAlertsRead() {
        unreadAlertCount = 0
    }

    private func route(_ notification: ActivityNotification, countUnread: Bool) {
        if notification.severity == .critical {
            // Clear any stale `.info` toast so an earlier success notice never contradicts a new critical alert.
            dismissInfoToast()

            if let entryID = notification.entryID {
                pinnedAlerts.removeAll { $0.entryID == entryID }
            }
            if let key = notification.dedupeKey {
                pinnedAlerts.removeAll { $0.dedupeKey == key }
            } else {
                pinnedAlerts.removeAll {
                    $0.category == notification.category
                        && $0.severity == notification.severity
                        && $0.message == notification.message
                }
            }
            pinnedAlerts.append(notification)

            if countUnread {
                incrementUnreadIfNeeded(entryID: notification.entryID)
            }
            return
        }

        if notification.severity == .warning {
            // Non-critical warnings stay on the Activity Log page instead of pinning banners at
            // the top of Controls or Woodstock, while still incrementing the unread log badge.
            if countUnread {
                incrementUnreadIfNeeded(entryID: notification.entryID)
            }
            return
        }

        // `.info` notification follows `NotificationLifespan` (default `.off`, Log Only).
        infoDismissTask?.cancel()
        infoDismissTask = nil
        guard lifespan.showsInfoToastOnMainScreen else {
            activeInfoToast = nil
            return
        }

        activeInfoToast = notification
        if let duration = lifespan.autoDismissDuration {
            scheduleInfoAutoDismiss(for: notification.id, duration: duration)
        }
    }

    private func scheduleInfoAutoDismiss(for toastID: UUID, duration: Duration) {
        let sleepFn = sleep
        infoDismissTask = Task { @MainActor [weak self] in
            do {
                try await sleepFn(duration)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            if self.activeInfoToast?.id == toastID {
                self.activeInfoToast = nil
                self.infoDismissTask = nil
            }
        }
    }

    private func handleObservedLogEntry(_ entry: ActivityLogEntry) {
        guard entry.severity.isHighPriority else { return }
        incrementUnreadIfNeeded(entryID: entry.id)

        // Only `.critical` entries auto-pin at the top of Controls and Woodstock.
        // `.warning` entries remain browsable on the Activity Log page with the unread badge.
        guard entry.severity == .critical else { return }

        // If the caller did not already present this entry via `post`, `routeExistingEntry`, or a
        // dedicated safety banner, pin unhandled `.critical` subsystem entries automatically so
        // critical alerts stay visible and clear stale info toasts.
        if !handledPresentationEntryIDs.contains(entry.id) {
            markPresentationHandled(entry.id)
            let alert = ActivityNotification(
                entryID: entry.id,
                timestamp: entry.timestamp,
                category: entry.category,
                severity: entry.severity,
                message: entry.message,
                dedupeKey: "log-\(entry.rawCategory)-\(entry.message)"
            )
            route(alert, countUnread: false)
        }
    }

    private func incrementUnreadIfNeeded(entryID: UUID?) {
        if let entryID {
            guard countedUnreadEntryIDs.insert(entryID).inserted else { return }
            countedUnreadOrder.append(entryID)
            if countedUnreadOrder.count > 1_000 {
                let evicted = countedUnreadOrder.removeFirst()
                countedUnreadEntryIDs.remove(evicted)
            }
        }
        if !isActivityLogPresented {
            unreadAlertCount += 1
        }
    }

    private func markPresentationHandled(_ id: UUID) {
        guard handledPresentationEntryIDs.insert(id).inserted else { return }
        handledPresentationOrder.append(id)
        if handledPresentationOrder.count > 1_000 {
            let evicted = handledPresentationOrder.removeFirst()
            handledPresentationEntryIDs.remove(evicted)
        }
    }
}
