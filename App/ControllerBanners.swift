import StageCamKit
import SwiftUI

extension ControllerView {
    @ViewBuilder
    func showKitLockedBanner(_ errorText: String) -> some View {
        ConsoleBanner(
            systemImage: "exclamationmark.triangle.fill",
            iconTint: .orange,
            title: "Saved Show Kit Locked",
            titleTint: .orange,
            message: errorText,
            messageFont: .caption2,
            messageLineLimit: 3,
            detail: "Saving is paused to protect show-kit.json. Retry loading or explicitly reset to a blank kit.",
            surfaceStyle: .tinted(.orange, fillOpacity: 0.16, borderOpacity: 0.55),
            verticalPadding: 10
        ) {
            EmptyView()
        } bottom: {
            HStack(spacing: 8) {
                Button {
                    _ = store.retryLoadShowKit()
                } label: {
                    Text("Retry Load")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                Button(role: .destructive) {
                    confirmResetShowKit = true
                } label: {
                    Text("Reset Show Kit")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    @ViewBuilder
    var pendingTakeSaveBanner: some View {
        let isGPSBlock = !store.gpsCleanupBlockedTakeIDs.isEmpty
        let tint: Color = isGPSBlock ? .red : .orange
        let title = isGPSBlock
            ? "Take GPS Cleanup Required (Export Blocked)"
            : "Take Sidecar Save Failed"
        let detail = store.gpsCleanupError
            ?? store.takeSidecarSaveError
            ?? "One or more take sidecar files could not be written to disk."
        ConsoleBanner(
            systemImage: isGPSBlock ? "hand.raised.fill" : "exclamationmark.triangle.fill",
            iconTint: tint,
            title: title,
            titleTint: tint,
            message: detail,
            messageFont: .caption2,
            messageLineLimit: 3,
            surfaceStyle: .tinted(tint, fillOpacity: 0.16, borderOpacity: 0.55),
            verticalPadding: 10
        ) {
            Button {
                _ = store.retryFailedTakeSaves()
            } label: {
                Text(isGPSBlock ? "Retry Cleanup" : "Retry Save")
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(tint)
        }
    }


    @ViewBuilder
    var directSoftAPBanner: some View {
        if let direct = store.directSoftAP.activeSession {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    directSoftAPBannerHeader(direct)
                    Spacer(minLength: 4)
                    directSoftAPBannerButtons
                }

                VStack(alignment: .leading, spacing: 8) {
                    directSoftAPBannerHeader(direct)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            directSoftAPBannerButtons
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.green.opacity(0.35), lineWidth: 1)
            )
        }
    }

    private func directSoftAPBannerHeader(_ direct: DirectSoftAPSession) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 1) {
                Text("Direct Wi-Fi: \(direct.cameraName) (\(direct.gatewayHost))")
                    .font(.caption.weight(.semibold))
                    .consoleTailTruncatingLabel()
                Text("SHOW kit credentials untouched")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .consoleTailTruncatingLabel()
            }
        }
    }

    @ViewBuilder
    private var directSoftAPBannerButtons: some View {
        if store.activeDirectDJISession != nil {
            Button {
                activeSheet = .mediaOffload
            } label: {
                Text("Clips")
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)
        }
        Button {
            activeSheet = .directSoftAP
        } label: {
            Text("Manage")
                .font(.caption.weight(.semibold))
                .consoleSingleLinePill()
                .frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.bordered)
        Button(role: .destructive) {
            Task { await store.directSoftAP.disconnectDirectSoftAP() }
        } label: {
            Text("Disconnect")
                .font(.caption.weight(.semibold))
                .consoleSingleLinePill()
                .frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .disabled(store.directSoftAP.state.isBusy)
    }

}

/// Isolated alert observer for Controller top-bar battery/storage chips and critical banners so
/// battery % / storage MB ticks invalidate only alert chrome instead of `ControllerView.body`.
struct CameraAlertObserver: View {
    enum Mode {
        case topBarChips
        case compactTopBarChipsRow
        case criticalBanners
    }

    let store: StageControllerStore
    let mode: Mode
    let isCompactWidth: Bool
    let isDimmed: Bool
    let onOpenCamera: (UUID) -> Void

    @State private var showingBatteryAlertPopover = false
    @State private var showingStorageAlertPopover = false

    private var snapshots: [CameraAlertSnapshot] { store.cameraAlertSnapshots }
    private var batteryAlertItems: [CameraBatteryAlertItem] {
        CameraAlertSummaryFormatter.batteryAlertItems(from: snapshots)
    }
    private var storageAlertItems: [CameraStorageAlertItem] {
        CameraAlertSummaryFormatter.storageAlertItems(from: snapshots)
    }
    private var batteryChipSummary: CameraAlertChipSummary? {
        CameraAlertSummaryFormatter.formatBatteryChip(batteryAlertItems)
    }
    private var storageChipSummary: CameraAlertChipSummary? {
        CameraAlertSummaryFormatter.formatStorageChip(storageAlertItems)
    }

    private func canDirectlyInspectCamera(_ cameraID: UUID) -> Bool {
        store.sessions[cameraID] != nil && !store.isRestoringCamera(cameraID)
    }

    private func handleTopBarBatteryChipTap() {
        if batteryAlertItems.count == 1,
           let only = batteryAlertItems.first,
           canDirectlyInspectCamera(only.cameraID)
        {
            onOpenCamera(only.cameraID)
        } else {
            showingBatteryAlertPopover = true
        }
    }

    private func handleTopBarStorageChipTap() {
        if storageAlertItems.count == 1,
           let only = storageAlertItems.first,
           canDirectlyInspectCamera(only.cameraID)
        {
            onOpenCamera(only.cameraID)
        } else {
            showingStorageAlertPopover = true
        }
    }

    private func topBarAlertChipAccessibilityHint(
        count: Int,
        singleCameraID: UUID?,
        singleNickname: String?,
        alertKindPlural: String
    ) -> String {
        if count == 1, let id = singleCameraID, let nickname = singleNickname {
            if canDirectlyInspectCamera(id) {
                return "Opens camera inspector for \(nickname)"
            }
            return "Shows alert details for \(nickname)"
        }
        return "Shows all \(count) cameras with \(alertKindPlural) alerts"
    }

    private func alertPopoverActionMeta(for cameraID: UUID) -> (title: String, icon: String, disabled: Bool) {
        if store.isRestoringCamera(cameraID) {
            return ("Restoring…", "wifi.exclamationmark", true)
        }
        if store.sessions[cameraID] != nil {
            return ("Inspect", "slider.horizontal.3", false)
        }
        if let managed = store.roster.controlsSessions.first(where: { $0.cameraID == cameraID }),
           managed.presentation.rosterStatus.isConnected,
           store.isInlinePreviewSupported(for: cameraID)
        {
            return ("Preview", "video.fill", false)
        }
        return ("Edit", "pencil", false)
    }

    private func makePopoverItems(
        from items: [(cameraID: UUID, nickname: String, role: String, severity: CameraAlertSeverity, severityTitle: String, reading: String)]
    ) -> [CameraAlertPopoverItem] {
        items.map { item in
            let meta = alertPopoverActionMeta(for: item.cameraID)
            return CameraAlertPopoverItem(
                id: item.cameraID,
                nickname: item.nickname,
                role: item.role,
                severity: item.severity,
                severityTitle: item.severityTitle,
                reading: item.reading,
                actionTitle: meta.title,
                actionIcon: meta.icon,
                isActionDisabled: meta.disabled,
                onAction: {
                    showingBatteryAlertPopover = false
                    showingStorageAlertPopover = false
                    onOpenCamera(item.cameraID)
                }
            )
        }
    }

    var body: some View {
        switch mode {
        case .topBarChips:
            chipsContent
                .onChange(of: batteryAlertItems.isEmpty) { _, isEmpty in
                    if isEmpty { showingBatteryAlertPopover = false }
                }
                .onChange(of: storageAlertItems.isEmpty) { _, isEmpty in
                    if isEmpty { showingStorageAlertPopover = false }
                }

        case .compactTopBarChipsRow:
            if batteryChipSummary != nil || storageChipSummary != nil {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        chipsContent
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .onChange(of: batteryAlertItems.isEmpty) { _, isEmpty in
                    if isEmpty { showingBatteryAlertPopover = false }
                }
                .onChange(of: storageAlertItems.isEmpty) { _, isEmpty in
                    if isEmpty { showingStorageAlertPopover = false }
                }
            }

        case .criticalBanners:
            Group {
                if let batteryWarning = CameraAlertSummaryFormatter.criticalBatteryBannerMessage(from: batteryAlertItems) {
                    criticalAlertBanner(
                        batteryWarning,
                        systemImage: "battery.25",
                        tint: ConsolePalette.crimsonBadge
                    )
                }
                if let storageWarning = CameraAlertSummaryFormatter.criticalStorageBannerMessage(from: storageAlertItems) {
                    let hasFull = storageAlertItems.contains { $0.level == .full }
                    criticalAlertBanner(
                        storageWarning,
                        systemImage: hasFull ? "internaldrive.fill" : "internaldrive",
                        tint: ConsolePalette.crimsonBadge
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var chipsContent: some View {
        let chipMaxWidth: CGFloat = isCompactWidth ? 260 : 195
        if let batterySummary = batteryChipSummary {
            let items = batteryAlertItems
            TopBarAlertChipButton(
                label: batterySummary.chipLabel,
                systemImage: "battery.25",
                severity: batterySummary.severity,
                isDimmed: isDimmed,
                maxWidth: chipMaxWidth,
                accessibilityLabelText: batterySummary.accessibilityLabel,
                accessibilityHintText: topBarAlertChipAccessibilityHint(
                    count: items.count,
                    singleCameraID: items.first?.cameraID,
                    singleNickname: items.first?.nickname,
                    alertKindPlural: "battery"
                )
            ) {
                handleTopBarBatteryChipTap()
            }
            .popover(isPresented: $showingBatteryAlertPopover, arrowEdge: .top) {
                CameraAlertGroupPopoverView(
                    title: "Battery Alerts",
                    systemImage: "battery.25",
                    worstSeverity: batterySummary.severity,
                    items: makePopoverItems(
                        from: items.map { ($0.cameraID, $0.nickname, $0.role, $0.severity, $0.severityTitle, $0.detailReadingLabel) }
                    )
                )
            }
        }

        if let storageSummary = storageChipSummary {
            let items = storageAlertItems
            TopBarAlertChipButton(
                label: storageSummary.chipLabel,
                systemImage: storageSummary.hasFullStorage ? "internaldrive.fill" : "internaldrive",
                severity: storageSummary.severity,
                isDimmed: isDimmed,
                maxWidth: chipMaxWidth,
                accessibilityLabelText: storageSummary.accessibilityLabel,
                accessibilityHintText: topBarAlertChipAccessibilityHint(
                    count: items.count,
                    singleCameraID: items.first?.cameraID,
                    singleNickname: items.first?.nickname,
                    alertKindPlural: "storage"
                )
            ) {
                handleTopBarStorageChipTap()
            }
            .popover(isPresented: $showingStorageAlertPopover, arrowEdge: .top) {
                CameraAlertGroupPopoverView(
                    title: "Storage Alerts",
                    systemImage: storageSummary.hasFullStorage ? "internaldrive.fill" : "internaldrive",
                    worstSeverity: storageSummary.severity,
                    items: makePopoverItems(
                        from: items.map { ($0.cameraID, $0.nickname, $0.role, $0.severity, $0.severityTitle, $0.detailReadingLabel) }
                    )
                )
            }
        }
    }

    private func criticalAlertBanner(_ text: String, systemImage: String, tint: Color) -> some View {
        ConsoleBanner(
            systemImage: systemImage,
            iconTint: tint,
            message: text,
            messageFont: .caption.weight(.semibold).monospacedDigit(),
            surfaceStyle: .tinted(tint, fillOpacity: 0.18, borderOpacity: 0.45),
            horizontalPadding: 10,
            verticalPadding: 9
        )
        .accessibilityElement(children: .combine)
    }
}


/// Isolated non-critical status banner slot so transient errors, FPS audits, and preset summaries
/// do not invalidate the camera wall.
struct ControllerPriorityNonCriticalBanner: View {
    let store: StageControllerStore

    var body: some View {
        if let status = store.commissioningStatus {
            statusBanner(status, tint: ConsolePalette.steelInteractive)
        } else if let groupSummary = store.lastGroupSummary, !store.lastGroupOutcomeSucceeded {
            groupSummaryBanner(
                groupSummary,
                exclusions: store.lastGroupExclusions
            )
        } else if let error = store.lastError,
                  error != store.showKitLoadError,
                  error != store.takeSidecarSaveError,
                  error != store.gpsCleanupError
        {
            dismissibleStatusBanner(error, tint: ConsolePalette.amberWarning, dismissLabel: "Dismiss error") {
                store.dismissLastError()
            }
        } else if !store.directSoftAP.isDirectModeActive,
                  let subnetWarning = store.showSubnetAudit.warningMessage(showSSID: store.kit.showNetworkSSID)
        {
            statusBanner(subnetWarning, tint: ConsolePalette.amberWarning)
        } else if store.frameRateAudit.isWarning {
            frameRateAuditBanner
        } else if let presetSummary = store.lastPresetSummary, !store.lastPresetOutcomeSucceeded {
            dismissibleStatusBanner(presetSummary, tint: ConsolePalette.amberWarning, dismissLabel: "Dismiss preset warning") {
                store.dismissPresetSummary()
            }
        } else if let stealthSummary = store.lastStealthSummary, !stealthSummary.isFullSuccess {
            stealthSummaryBanner(stealthSummary)
        }
    }

    private func groupSummaryBanner(_ text: String, exclusions: [GroupExclusion]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(text)
                    .font(.caption.weight(.semibold))
                Spacer()
                Button {
                    store.dismissGroupSummary()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss group recording warning")
            }
            if !exclusions.isEmpty {
                Text(exclusions.map { "\($0.nickname): \($0.reason)" }.joined(separator: " · "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(9)
        .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private func stealthSummaryBanner(_ summary: AuditoriumStealthSummary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Image(systemName: "moon.fill")
                    .foregroundStyle(.orange)
                Text(summary.summaryText)
                    .font(.caption.weight(.semibold))
                Spacer()
                Button {
                    store.dismissStealthSummary()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss Auditorium Stealth summary")
            }
            if let detail = summary.detailText {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(9)
        .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private var frameRateAuditBanner: some View {
        let audit = store.frameRateAudit
        if audit.isWarning {
            let tint: Color = .orange
            let headline = "Frame rate mismatch across connected cameras"
            let suggestedFPS = audit.suggestedAlignmentFPS ?? .fps30
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(headline)
                            .font(.caption.weight(.semibold))
                        Text(audit.breakdownSummary)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 6)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        frameRateAuditButtons(suggestedFPS: suggestedFPS, tint: tint, expandWidth: false)
                    }
                    VStack(spacing: 8) {
                        frameRateAuditButtons(suggestedFPS: suggestedFPS, tint: tint, expandWidth: true)
                    }
                }
            }
            .padding(9)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(tint.opacity(0.35), lineWidth: 1)
            )
        }
    }

    @ViewBuilder
    private func frameRateAuditButtons(
        suggestedFPS: PresetFrameRate,
        tint: Color,
        expandWidth: Bool
    ) -> some View {
        Button {
            Task { _ = await store.alignIdleCamerasToFrameRate(suggestedFPS) }
        } label: {
            Label("Align All Idle (\(suggestedFPS.label))", systemImage: "slider.horizontal.3")
                .font(.caption.weight(.semibold).monospacedDigit())
                .consoleSingleLinePill()
                .frame(minWidth: 44, maxWidth: expandWidth ? .infinity : nil, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .tint(tint.opacity(0.85))
        .disabled(store.isGroupCommandInFlight)

        Button {
            _ = store.setGlobalMixedFrameRateOverride(true)
        } label: {
            Text("Allow Intentional Override")
                .font(.caption.weight(.semibold))
                .consoleSingleLinePill()
                .frame(minWidth: 44, maxWidth: expandWidth ? .infinity : nil, minHeight: 44)
        }
        .buttonStyle(.bordered)
    }

    private func statusBanner(_ text: String, tint: Color) -> some View {
        ConsoleBanner(
            systemImage: "info.circle.fill",
            iconTint: tint,
            message: text,
            surfaceStyle: .tinted(tint, fillOpacity: 0.16),
            verticalPadding: 10
        )
    }

    private func dismissibleStatusBanner(
        _ text: String,
        tint: Color,
        dismissLabel: String,
        onDismiss: @escaping () -> Void
    ) -> some View {
        ConsoleBanner(
            systemImage: "exclamationmark.triangle.fill",
            iconTint: tint,
            message: text,
            surfaceStyle: .tinted(tint, fillOpacity: 0.16),
            horizontalPadding: 10,
            verticalPadding: 4,
            trailingPadding: 4
        ) {
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(dismissLabel)
        }
    }
}
