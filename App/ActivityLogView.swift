import StageCamKit
import SwiftUI
import UniformTypeIdentifiers

/// Transferable sanitized Activity Log snapshot ensuring raw credentials or GPS coordinates
/// from legacy pre-upgrade `session.log` files are never exported via ShareLink.
struct SanitizedActivityLogExport: Transferable {
    let logStore: SessionLogStore

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText) { export in
            let text = await export.logStore.sanitizedExportTextAsync()
            let payload = text.isEmpty ? "StageCam Activity Log (empty)\n" : text
            return Data(payload.utf8)
        }
    }
}

/// Dark-auditorium palette constants shared by Activity Log and main-screen notification views.
private enum ActivityLogPalette {
    static let surface = ConsolePalette.cardSurface
    static let dimmedSurface = ConsolePalette.cardSurfaceDimmed
    static let chipSurface = Color.white.opacity(0.08)
    static let chipSelectedSurface = Color.white.opacity(0.18)
    static let crimsonAccent = ConsolePalette.crimsonBadge
    static let amberAccent = ConsolePalette.amberWarning
    static let infoAccent = ConsolePalette.steelHighlight
    static let dimmedInfoAccent = Color(white: 0.56)
}

/// Full-screen page wrapper presenting `ActivityLogView` from full-screen `WoodstockMosaicView`.
/// `ControllerView` and `PreferencesView` push `ActivityLogView` directly inside their `NavigationStack`.
struct ActivityLogPageView: View {
    let store: StageControllerStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ActivityLogView(store: store)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            dismiss()
                        } label: {
                            Label("Back", systemImage: "chevron.backward")
                        }
                    }
                }
        }
        .preferredColorScheme(.dark)
    }
}

/// Scrollable, searchable, filterable Activity Log page backed by `SessionLogStore`.
/// Pushed directly in `ControllerView` / `PreferencesView` or shown full-screen via `ActivityLogPageView`.
struct ActivityLogView: View {
    let store: StageControllerStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var selectedSeverity: ActivityLogSeverityFilter = .all
    @State private var selectedCategory: ActivityLogCategory?
    @State private var searchText: String = ""
    @State private var didPerformInitialScroll = false
    @State private var hasPersistedLogFile = false

    private let topAnchorID = "activity-log-top"
    private let bottomAnchorID = "activity-log-bottom"

    private var isDimmed: Bool {
        store.isAuditoriumDimActive
    }

    private var allEntries: [ActivityLogEntry] {
        store.activityLog.entries
    }

    private var filteredEntries: [ActivityLogEntry] {
        ActivityLogEntry.filter(
            allEntries,
            severity: selectedSeverity,
            category: selectedCategory,
            searchText: searchText
        )
    }

    private var warningAndErrorCount: Int {
        allEntries.filter { $0.severity.isHighPriority }.count
    }

    private var hasActiveFilters: Bool {
        selectedSeverity != .all
            || selectedCategory != nil
            || !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let entries = filteredEntries
        ZStack {
            Color.black.ignoresSafeArea()
            ScrollViewReader { proxy in
                VStack(spacing: 8) {
                    searchBar
                    if horizontalSizeClass != .regular {
                        severityFilterRow
                        categoryFilterRow
                    } else {
                        HStack(spacing: 10) {
                            severityFilterRow
                                .fixedSize(horizontal: true, vertical: false)
                            Rectangle()
                                .fill(ConsolePalette.hairline)
                                .frame(width: 1, height: 22)
                            categoryFilterRow
                        }
                    }
                    navigationControlRow(
                        filteredCount: entries.count,
                        totalCount: allEntries.count,
                        proxy: proxy
                    )
                    logScrollContent(entries: entries, proxy: proxy)
                }
                .frame(maxWidth: horizontalSizeClass == .regular ? 860 : .infinity)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
        .navigationTitle("Activity Log")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                exportLogButton
            }
        }
        .onAppear {
            hasPersistedLogFile = FileManager.default.fileExists(atPath: store.activityLog.fileURL.path)
            store.notifications.setActivityLogPresented(true)
        }
        .onDisappear {
            store.notifications.setActivityLogPresented(false)
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var exportLogButton: some View {
        ShareLink(
            item: SanitizedActivityLogExport(logStore: store.activityLog),
            preview: SharePreview("StageCam Activity Log")
        ) {
            Label("Export Log", systemImage: "square.and.arrow.up")
        }
        .disabled(!hasPersistedLogFile && allEntries.isEmpty)
        .accessibilityLabel("Share or export sanitized activity log")
    }

    @ViewBuilder
    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            TextField("Search messages, cameras, categories…", text: $searchText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.subheadline)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, searchText.isEmpty ? 12 : 2)
        .frame(minHeight: 44)
        .background(
            isDimmed ? ActivityLogPalette.dimmedSurface : ActivityLogPalette.surface,
            in: RoundedRectangle(cornerRadius: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private var severityFilterRow: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(ActivityLogSeverityFilter.allCases) { filter in
                    severityChip(filter)
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    @ViewBuilder
    private func severityChip(_ filter: ActivityLogSeverityFilter) -> some View {
        let isSelected = selectedSeverity == filter
        let accent: Color = {
            switch filter {
            case .all: return .white
            case .warningsAndErrors: return ActivityLogPalette.amberAccent
            case .info: return isDimmed ? ActivityLogPalette.dimmedInfoAccent : ActivityLogPalette.infoAccent
            }
        }()
        Button {
            selectedSeverity = filter
        } label: {
            HStack(spacing: 5) {
                if filter == .warningsAndErrors {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(accent)
                }
                Text(filter.label)
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
                if filter == .warningsAndErrors && warningAndErrorCount > 0 {
                    Text("\(warningAndErrorCount)")
                        .font(.caption2.monospacedDigit().weight(.bold))
                        .consoleSingleLinePill()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(accent.opacity(0.22), in: Capsule())
                        .foregroundStyle(accent)
                }
            }
            .foregroundStyle(isSelected ? .white : .secondary)
            .padding(.horizontal, 11)
            .frame(minHeight: 36)
            .background(
                isSelected ? ActivityLogPalette.chipSelectedSurface : ActivityLogPalette.chipSurface,
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isSelected ? accent.opacity(0.65) : Color.white.opacity(0.08),
                        lineWidth: isSelected ? 1 : 0.75
                    )
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private var categoryFilterRow: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                categoryChip(title: "All", systemImage: "line.3.horizontal.decrease.circle", category: nil)
                ForEach(ActivityLogCategory.allCases) { category in
                    categoryChip(
                        title: category.label,
                        systemImage: category.systemImage,
                        category: category
                    )
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    @ViewBuilder
    private func categoryChip(
        title: String,
        systemImage: String,
        category: ActivityLogCategory?
    ) -> some View {
        let isSelected = selectedCategory == category
        Button {
            selectedCategory = category
        } label: {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
                Text(title)
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
            }
            .foregroundStyle(isSelected ? .white : .secondary)
            .padding(.horizontal, 10)
            .frame(minHeight: 36)
            .background(
                isSelected ? ActivityLogPalette.chipSelectedSurface : ActivityLogPalette.chipSurface,
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isSelected ? Color.white.opacity(0.32) : Color.white.opacity(0.07),
                        lineWidth: 0.75
                    )
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private func navigationControlRow(
        filteredCount: Int,
        totalCount: Int,
        proxy: ScrollViewProxy
    ) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                navigationCountCluster(filteredCount: filteredCount, totalCount: totalCount)
                Spacer(minLength: 6)
                navigationJumpButtons(filteredCount: filteredCount, proxy: proxy)
            }
            VStack(alignment: .leading, spacing: 4) {
                navigationCountCluster(filteredCount: filteredCount, totalCount: totalCount)
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    navigationJumpButtons(filteredCount: filteredCount, proxy: proxy)
                }
            }
        }
    }

    @ViewBuilder
    private func navigationCountCluster(filteredCount: Int, totalCount: Int) -> some View {
        let countText = hasActiveFilters
            ? "Showing \(filteredCount) of \(totalCount)"
            : "\(totalCount) event\(totalCount == 1 ? "" : "s")"
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Text(countText)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .consoleSingleLinePill()

                if hasActiveFilters {
                    clearFiltersButton
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(countText)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if hasActiveFilters {
                    clearFiltersButton
                }
            }
        }
    }

    private var clearFiltersButton: some View {
        Button {
            selectedSeverity = .all
            selectedCategory = nil
            searchText = ""
        } label: {
            Text("Clear Filters")
                .font(.caption2.weight(.semibold))
                .consoleSingleLinePill()
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.06), in: Capsule())
                .consoleAccessibleHitTarget()
        }
        .buttonStyle(.plain)
        .foregroundStyle(isDimmed ? ActivityLogPalette.dimmedInfoAccent : ActivityLogPalette.infoAccent)
    }

    @ViewBuilder
    private func navigationJumpButtons(filteredCount: Int, proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 6) {
            Button {
                if reduceMotion {
                    proxy.scrollTo(topAnchorID, anchor: .top)
                } else {
                    withAnimation(.snappy(duration: 0.24)) {
                        proxy.scrollTo(topAnchorID, anchor: .top)
                    }
                }
            } label: {
                Label("Top", systemImage: "arrow.up.to.line")
                    .font(.caption2.weight(.semibold))
                    .consoleSingleLinePill()
                    .padding(.horizontal, 10)
                    .frame(minHeight: 36)
                    .background(ActivityLogPalette.chipSurface, in: Capsule())
                    .consoleAccessibleHitTarget()
            }
            .buttonStyle(.plain)
            .disabled(filteredCount == 0)
            .accessibilityLabel("Jump to Top")

            Button {
                if reduceMotion {
                    proxy.scrollTo(bottomAnchorID, anchor: .bottom)
                } else {
                    withAnimation(.snappy(duration: 0.24)) {
                        proxy.scrollTo(bottomAnchorID, anchor: .bottom)
                    }
                }
            } label: {
                Label("Latest", systemImage: "arrow.down.to.line")
                    .font(.caption2.weight(.semibold))
                    .consoleSingleLinePill()
                    .padding(.horizontal, 10)
                    .frame(minHeight: 36)
                    .background(ActivityLogPalette.chipSurface, in: Capsule())
                    .consoleAccessibleHitTarget()
            }
            .buttonStyle(.plain)
            .disabled(filteredCount == 0)
            .accessibilityLabel("Jump to Latest")
        }
    }

    @ViewBuilder
    private func logScrollContent(
        entries: [ActivityLogEntry],
        proxy: ScrollViewProxy
    ) -> some View {
        if entries.isEmpty {
            emptyLogState(hasActiveFilters: hasActiveFilters)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    Color.clear
                        .frame(height: 1)
                        .id(topAnchorID)

                    ForEach(entries) { entry in
                        ActivityLogRowView(entry: entry, isDimmed: isDimmed)
                            .id(entry.id)
                    }

                    Color.clear
                        .frame(height: 1)
                        .id(bottomAnchorID)
                }
                .padding(.vertical, 2)
            }
            .onAppear {
                if !didPerformInitialScroll {
                    didPerformInitialScroll = true
                    proxy.scrollTo(bottomAnchorID, anchor: .bottom)
                }
            }
        }
    }

    @ViewBuilder
    private func emptyLogState(hasActiveFilters: Bool) -> some View {
        VStack(spacing: 10) {
            Spacer(minLength: 24)
            Image(systemName: hasActiveFilters ? "line.3.horizontal.decrease.circle" : "list.bullet.rectangle")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(hasActiveFilters ? "No matching events" : "No activity recorded yet")
                .font(.headline)
            Text(
                hasActiveFilters
                    ? "Try clearing search or filter chips to view all session activity."
                    : "Recording commands, camera status updates, stealth runs, offload events, and safety warnings appear here live."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 320)
            if hasActiveFilters {
                Button {
                    selectedSeverity = .all
                    selectedCategory = nil
                    searchText = ""
                } label: {
                    Text("Reset Filters")
                        .frame(minHeight: 44)
                        .padding(.horizontal, 8)
                }
                .buttonStyle(.bordered)
            }
            Spacer(minLength: 24)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Single structured Activity Log row tuned for low-glare dark-auditorium legibility.
private struct ActivityLogRowView: View {
    let entry: ActivityLogEntry
    let isDimmed: Bool

    private static let timestampFormat = Date.VerbatimFormatStyle(
        format: "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits).\(secondFraction: .fractional(1))",
        locale: Locale(identifier: "en_US_POSIX"),
        timeZone: .current,
        calendar: Calendar(identifier: .gregorian)
    )

    private var accentColor: Color {
        switch entry.severity {
        case .critical:
            ActivityLogPalette.crimsonAccent
        case .warning:
            ActivityLogPalette.amberAccent
        case .info:
            isDimmed ? ActivityLogPalette.dimmedInfoAccent : ActivityLogPalette.infoAccent
        }
    }

    private var severityIcon: String {
        switch entry.severity {
        case .critical: "exclamationmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .info: entry.category.systemImage
        }
    }

    private var categoryBadgeText: String {
        let rawLower = entry.rawCategory.lowercased()
        let catLower = entry.category.label.lowercased()
        if rawLower.isEmpty || rawLower == catLower || rawLower == entry.category.rawValue {
            return entry.category.label
        }
        return "\(entry.category.label) · \(entry.rawCategory)"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 2)
                .fill(accentColor.opacity(entry.severity.isHighPriority ? 0.9 : 0.45))
                .frame(width: 3)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: severityIcon)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(accentColor)

                    Text(entry.timestamp, format: Self.timestampFormat)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .consoleSingleLinePill()

                    Text(categoryBadgeText)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.06), in: Capsule())
                        .consoleTailTruncatingLabel()

                    Spacer(minLength: 4)

                    if entry.severity.isHighPriority {
                        Text(entry.severity.label.uppercased())
                            .font(.caption2.weight(.bold))
                            .consoleSingleLinePill()
                            .foregroundStyle(accentColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(accentColor.opacity(0.16), in: Capsule())
                    }
                }

                Text(entry.message)
                    .font(.caption)
                    .foregroundStyle(isDimmed && !entry.severity.isHighPriority ? .secondary : .primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            isDimmed ? ActivityLogPalette.dimmedSurface : ActivityLogPalette.surface,
            in: RoundedRectangle(cornerRadius: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    entry.severity.isHighPriority
                        ? accentColor.opacity(0.32)
                        : Color.white.opacity(0.06),
                    lineWidth: 0.75
                )
        )
    }
}

/// Compact, non-blocking `.info` toast pill displayed briefly on Controls and Woodstock
/// according to `NotificationLifespan`. Tapping opens the Activity Log; swipe or × dismisses.
struct ActivityToastPillView: View {
    let notification: ActivityNotification
    let isDimmed: Bool
    let onOpenLog: () -> Void
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var dragOffset: CGSize = .zero

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onOpenLog) {
                HStack(spacing: 7) {
                    Image(systemName: notification.category.systemImage)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(
                            isDimmed
                                ? ActivityLogPalette.dimmedInfoAccent
                                : ActivityLogPalette.infoAccent
                        )
                    Text(notification.message)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isDimmed ? Color(white: 0.80) : .white)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Image(systemName: "chevron.forward")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(notification.message). Open Activity Log.")

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss notification")
        }
        .padding(.leading, 12)
        .padding(.trailing, 2)
        .padding(.vertical, 2)
        .background(
            reduceTransparency
                ? ConsolePalette.opaqueHUDSurface
                : Color(white: isDimmed ? 0.08 : 0.13).opacity(0.95),
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    ConsolePalette.hudBorder(
                        reduceTransparency: reduceTransparency,
                        contrast: colorSchemeContrast,
                        defaultOpacity: isDimmed ? 0.12 : 0.20
                    ),
                    lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast, defaultWidth: 0.75)
                )
        )
        .shadow(color: .black.opacity(0.45), radius: 8, y: 3)
        .offset(x: dragOffset.width * 0.35, y: min(0, dragOffset.height))
        .gesture(
            DragGesture(minimumDistance: 12)
                .onChanged { value in
                    dragOffset = value.translation
                }
                .onEnded { value in
                    if value.translation.height < -20 || abs(value.translation.width) > 48 {
                        onDismiss()
                    } else {
                        ConsolePalette.withAccessibleAnimation(
                            reduceMotion: reduceMotion,
                            .spring(duration: 0.32, bounce: 0.18)
                        ) {
                            dragOffset = .zero
                        }
                    }
                }
        )
    }
}

/// Pinned critical alert banner routed through `ActivityNotificationController`.
struct ActivityPinnedAlertBanner: View {
    let alert: ActivityNotification
    let onOpenLog: () -> Void
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var tint: Color {
        alert.severity == .critical ? ActivityLogPalette.crimsonAccent : ActivityLogPalette.amberAccent
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Button(action: onOpenLog) {
                HStack(alignment: .top, spacing: 8) {
                    Image(
                        systemName: alert.severity == .critical
                            ? "exclamationmark.octagon.fill"
                            : "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(alert.message)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.leading)
                        if let detail = alert.detail, !detail.isEmpty {
                            Text(detail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: 4)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss critical alert")
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .background(
            reduceTransparency ? ConsolePalette.opaqueHUDSurface : tint.opacity(0.16),
            in: RoundedRectangle(cornerRadius: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    tint.opacity(colorSchemeContrast == .increased ? 0.95 : 0.45),
                    lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                )
        )
    }
}

/// Compact overflow indicator surfacing unresolved critical alerts retained beyond the visible banner cap.
struct ActivityHiddenAlertsChip: View {
    let hiddenCount: Int
    let onOpenLog: () -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        Button(action: onOpenLog) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(ActivityLogPalette.crimsonAccent)
                Text("+\(hiddenCount) more critical alert\(hiddenCount == 1 ? "" : "s") — Open Activity Log")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                Spacer(minLength: 4)
                Image(systemName: "chevron.forward")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
            .background(
                reduceTransparency ? ConsolePalette.opaqueHUDSurface : ActivityLogPalette.crimsonAccent.opacity(0.14),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(
                        ActivityLogPalette.crimsonAccent.opacity(colorSchemeContrast == .increased ? 0.95 : 0.42),
                        lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast, defaultWidth: 0.75)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(hiddenCount) additional unresolved critical alerts. Open Activity Log.")
    }
}

/// Compact Activity Log toolbar icon with an optional unread warning/critical badge.
struct ActivityLogBadgeIcon: View {
    let unreadCount: Int

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Image(systemName: "list.bullet.rectangle")
                .font(.body)
                .frame(minWidth: 28, minHeight: 28)
            if unreadCount > 0 {
                Text(unreadCount > 99 ? "99+" : "\(unreadCount)")
                    .consoleMicroBadgeFont(.bold, monospacedDigits: true)
                    .consoleSingleLinePill()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(ActivityLogPalette.amberAccent, in: Capsule())
                    .offset(x: 6, y: -4)
            }
        }
    }
}
