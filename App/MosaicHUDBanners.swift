import StageCamKit
import SwiftUI

extension WoodstockStatusOverlay {
    func woodstockCriticalCameraBanner(_ message: String, systemImage: String) -> some View {
        ConsoleBanner(
            systemImage: systemImage,
            iconTint: ConsolePalette.crimsonBadge,
            message: message,
            messageFont: .caption.weight(.semibold).monospacedDigit(),
            messageColor: .white,
            surfaceStyle: .hud(
                reduceTransparency: reduceTransparency,
                contrast: colorSchemeContrast,
                borderTint: ConsolePalette.crimsonBadge,
                fillOpacity: 0.92,
                borderOpacity: 0.75,
                cornerRadius: 12
            ),
            horizontalPadding: 12,
            verticalPadding: 8
        )
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    var persistentWarningBannerView: some View {
        VStack(spacing: 6) {
            if let criticalBattery = woodstockCriticalBatteryMessage {
                woodstockCriticalCameraBanner(criticalBattery, systemImage: "battery.25")
            }
            if let criticalStorage = woodstockCriticalStorageBanner {
                woodstockCriticalCameraBanner(
                    criticalStorage.message,
                    systemImage: criticalStorage.hasFull ? "internaldrive.fill" : "internaldrive"
                )
            }
            if let alertSummary = store.lastGroupSummary, !store.lastGroupOutcomeSucceeded {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(ConsolePalette.amberText)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(alertSummary)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                        if let firstExclusion = store.lastGroupExclusions.first {
                            Text("\(firstExclusion.nickname): \(firstExclusion.reason)")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.8))
                        }
                    }
                    Spacer()
                    Button {
                        onDismiss()
                    } label: {
                        Text("Controls")
                            .font(.caption.weight(.semibold))
                            .consoleSingleLinePill()
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .tint(ConsolePalette.amberWarning)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(ConsolePalette.hudSurface(reduceTransparency: reduceTransparency), in: RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(
                            ConsolePalette.amberWarning.opacity(colorSchemeContrast == .increased ? 0.95 : 0.75),
                            lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                        )
                )
            } else if let presetSummary = store.lastPresetSummary, !store.lastPresetOutcomeSucceeded {
                ConsoleBanner(
                    systemImage: "exclamationmark.triangle.fill",
                    iconTint: ConsolePalette.amberText,
                    message: presetSummary,
                    messageFont: .caption.weight(.semibold),
                    messageColor: .white,
                    messageLineLimit: 3,
                    surfaceStyle: .hud(
                        reduceTransparency: reduceTransparency,
                        contrast: colorSchemeContrast,
                        borderTint: ConsolePalette.amberWarning,
                        fillOpacity: 0.92,
                        borderOpacity: 0.75,
                        cornerRadius: 12
                    ),
                    horizontalPadding: 12,
                    verticalPadding: 4,
                    trailingPadding: 4
                ) {
                    Button {
                        store.dismissPresetSummary()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(ConsolePalette.amberText)
                    .accessibilityLabel("Dismiss preset warning")
                }
            } else if let pinnedAlert = store.notifications.visiblePinnedAlerts.first {
                let overflow = max(0, store.notifications.pinnedAlerts.count - 1)
                VStack(spacing: 6) {
                    ActivityPinnedAlertBanner(
                        alert: pinnedAlert,
                        onOpenLog: onOpenActivityLog,
                        onDismiss: { store.notifications.dismissPinnedAlert(id: pinnedAlert.id) }
                    )
                    if overflow > 0 {
                        ActivityHiddenAlertsChip(
                            hiddenCount: overflow,
                            onOpenLog: onOpenActivityLog
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder
    var hudStatusBanners: some View {
        if let criticalBattery = woodstockCriticalBatteryMessage {
            woodstockCriticalCameraBanner(criticalBattery, systemImage: "battery.25")
                .padding(.horizontal, 16)
        }

        if let criticalStorage = woodstockCriticalStorageBanner {
            woodstockCriticalCameraBanner(
                criticalStorage.message,
                systemImage: criticalStorage.hasFull ? "internaldrive.fill" : "internaldrive"
            )
            .padding(.horizontal, 16)
        }

        if let alertSummary = store.lastGroupSummary, !store.lastGroupOutcomeSucceeded {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(alertSummary)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                    if let firstExclusion = store.lastGroupExclusions.first {
                        Text("\(firstExclusion.nickname): \(firstExclusion.reason)")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.8))
                    }
                }
                Spacer()
                Button {
                    onDismiss()
                } label: {
                    Text("Controls")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(.orange)
                Button {
                    store.dismissGroupSummary()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(0.75))
                .accessibilityLabel("Dismiss group recording warning")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.84), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(
                        Color.orange.opacity(colorSchemeContrast == .increased ? 0.95 : 0.75),
                        lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                    )
            )
            .padding(.horizontal, 16)
        }

        ForEach(store.notifications.visiblePinnedAlerts) { alert in
            ActivityPinnedAlertBanner(
                alert: alert,
                onOpenLog: onOpenActivityLog,
                onDismiss: {
                    store.notifications.dismissPinnedAlert(id: alert.id)
                }
            )
            .padding(.horizontal, 16)
        }

        if store.notifications.hiddenPinnedAlertCount > 0 {
            ActivityHiddenAlertsChip(
                hiddenCount: store.notifications.hiddenPinnedAlertCount,
                onOpenLog: onOpenActivityLog
            )
            .padding(.horizontal, 16)
        }

        if let presetSummary = store.lastPresetSummary, !store.lastPresetOutcomeSucceeded {
            ConsoleBanner(
                systemImage: "exclamationmark.triangle.fill",
                iconTint: .orange,
                message: presetSummary,
                messageFont: .caption.weight(.medium),
                messageColor: .white,
                messageLineLimit: 2,
                surfaceStyle: .hud(
                    reduceTransparency: reduceTransparency,
                    contrast: colorSchemeContrast,
                    borderTint: .orange,
                    fillOpacity: 0.78,
                    borderOpacity: 0.65,
                    cornerRadius: 10
                ),
                horizontalPadding: 12,
                verticalPadding: 4,
                trailingPadding: 4
            ) {
                Button {
                    store.dismissPresetSummary()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(0.75))
                .accessibilityLabel("Dismiss preset warning")
            }
            .padding(.horizontal, 16)
        }

        if let subnetWarning = store.showSubnetAudit.warningMessage(showSSID: store.kit.showNetworkSSID) {
            ConsoleBanner(
                systemImage: "wifi.exclamationmark",
                iconTint: .orange,
                message: subnetWarning,
                messageFont: .caption.weight(.medium),
                messageColor: .white,
                messageLineLimit: 2,
                surfaceStyle: .hud(
                    reduceTransparency: reduceTransparency,
                    contrast: colorSchemeContrast,
                    borderTint: .orange,
                    fillOpacity: 0.84,
                    borderOpacity: 0.55,
                    cornerRadius: 10
                ),
                horizontalPadding: 12,
                verticalPadding: 6
            )
            .padding(.horizontal, 16)
        }

        let fpsAudit = store.frameRateAudit
        if fpsAudit.isWarning {
            let tint: Color = .orange
            let suggestedFPS = fpsAudit.suggestedAlignmentFPS ?? .fps30
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    hudFPSMismatchInfo(fpsAudit, tint: tint)
                    Spacer(minLength: 4)
                    hudFPSMismatchButtons(suggestedFPS: suggestedFPS, tint: tint)
                }
                VStack(alignment: .leading, spacing: 6) {
                    hudFPSMismatchInfo(fpsAudit, tint: tint)
                    HStack(spacing: 8) {
                        hudFPSMismatchButtons(suggestedFPS: suggestedFPS, tint: tint)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.84), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(
                        tint.opacity(colorSchemeContrast == .increased ? 0.95 : 0.55),
                        lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                    )
            )
            .padding(.horizontal, 16)
        } else if fpsAudit.isOverrideActive {
            HStack(spacing: 6) {
                Image(systemName: "film.stack")
                    .foregroundStyle(.white.opacity(0.7))
                Text("Mixed FPS (Override)")
                    .font(.caption2.weight(.semibold))
                    .consoleSingleLinePill()
                    .foregroundStyle(.white.opacity(0.8))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.72), in: Capsule())
        }
    }

    private func hudFPSMismatchInfo(_ fpsAudit: FrameRateAudit, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 1) {
                Text("FPS mismatch")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .consoleSingleLinePill()
                Text(fpsAudit.breakdownSummary)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.8))
                    .consoleTailTruncatingLabel()
            }
        }
    }

    @ViewBuilder
    private func hudFPSMismatchButtons(suggestedFPS: PresetFrameRate, tint: Color) -> some View {
        Button {
            Task { _ = await store.alignIdleCamerasToFrameRate(suggestedFPS) }
            scheduleHUDAutoHide()
        } label: {
            Text("Align \(suggestedFPS.label)")
                .font(.caption.weight(.semibold).monospacedDigit())
                .consoleSingleLinePill()
                .frame(minWidth: 44, minHeight: 44)
                .padding(.horizontal, 4)
        }
        .buttonStyle(.borderedProminent)
        .tint(tint.opacity(0.85))
        .disabled(store.isGroupCommandInFlight)

        Button {
            _ = store.setGlobalMixedFrameRateOverride(true)
            scheduleHUDAutoHide()
        } label: {
            Text("Override")
                .font(.caption.weight(.semibold))
                .consoleSingleLinePill()
                .frame(minWidth: 44, minHeight: 44)
                .padding(.horizontal, 4)
        }
        .buttonStyle(.bordered)
        .tint(.white)
    }
}

/// Isolated 1 Hz corner REC runtime overlay observing ONLY `presentation.recordingElapsedSeconds`
/// (never invalidating `WoodstockStatusOverlay` or `WoodstockStage`).
struct WoodstockCornerRecTimerOverlay: View {
    let store: StageControllerStore
    let sessions: [ManagedCameraSession]
    let demoMode: Bool

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let elapsedSamples = sessions.compactMap { session -> Int? in
                guard session.presentation.rosterStatus.recordingPhase.isConfirmedRecording else {
                    return nil
                }
                return session.presentation.recordingElapsedSeconds
            }
            let hasConfirmedRecording = sessions.contains {
                $0.presentation.rosterStatus.recordingPhase.isConfirmedRecording
            }
            let elapsed = WoodstockRecTimerFormatting.resolvedElapsedSeconds(
                recordingElapsedSamples: elapsedSamples,
                activeTakeStartUTC: store.currentTakeStartUTCForActiveRecording,
                now: context.date,
                hasConfirmedRecording: hasConfirmedRecording
            )
            let anchorTop = demoMode || store.virtualSwitcher.isDirectorModeActive
            VStack {
                if !anchorTop { Spacer() }
                HStack {
                    Spacer()
                    HStack(spacing: 5) {
                        if differentiateWithoutColor {
                            Image(systemName: "record.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(ConsolePalette.crimsonBadge)
                        } else {
                            Circle()
                                .fill(ConsolePalette.crimsonBadge.opacity(0.75))
                                .frame(width: 6, height: 6)
                        }
                        Text(elapsed.map { differentiateWithoutColor ? "REC \(WoodstockRecTimerFormatting.formatElapsed($0))" : WoodstockRecTimerFormatting.formatElapsed($0) } ?? "REC")
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .consoleSingleLinePill()
                            .contentTransition(.numericText())
                            .foregroundStyle(.white.opacity(reduceTransparency || colorSchemeContrast == .increased ? 0.92 : 0.62))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.55), in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(
                            ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast),
                            lineWidth: reduceTransparency || colorSchemeContrast == .increased ? ConsolePalette.borderWidth(contrast: colorSchemeContrast) : 0
                        )
                    )
                    .padding(.trailing, 12)
                    .padding(anchorTop ? .top : .bottom, 12)
                }
                if anchorTop { Spacer() }
            }
            .allowsHitTesting(false)
        }
    }
}
