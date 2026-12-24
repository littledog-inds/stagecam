import StageCamKit
import SwiftUI

// MARK: - WoodstockStatusOverlay (HUD, Alerts, Corner REC Timer)

/// Isolated sibling overlay rendering the auto-hiding Woodstock HUD, critical battery/storage
/// banners, solo/swap hints, and 1 Hz corner REC runtime timer without ever invalidating
/// `WoodstockStage` or live video panes.
struct WoodstockStatusOverlay: View {
    let store: StageControllerStore
    let sessions: [ManagedCameraSession]
    let overlayState: WoodstockOverlayState
    let zoomController: WoodstockZoomController
    let demoMode: Bool
    let onDismiss: () -> Void
    let onOpenActivityLog: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) var reduceTransparency
    @Environment(\.colorSchemeContrast) var colorSchemeContrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverRunning

    @State private var focusedShotRecallCameraID: UUID?

    private var shownSessions: [ManagedCameraSession] {
        let orderedIDs = sessions.map(\.cameraID)
        let visibleIDs = overlayState.interaction.visibleCameraIDs(orderedIDs: orderedIDs)
        let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.cameraID, $0) })
        return visibleIDs.compactMap { byID[$0] }
    }

    private var recordingCount: Int {
        sessions.filter { $0.presentation.rosterStatus.recordingPhase.isConfirmedRecording }.count
    }

    private var streamingCount: Int {
        sessions.filter { managed in
            switch managed {
            case .dji(let s):
                s.liveVideo.state == .streaming || (demoMode && s.presentation.rosterStatus.isConnected)
            case .phone(let s):
                s.previewState == .streaming || (demoMode && s.presentation.rosterStatus.isConnected)
            }
        }.count
    }

    var woodstockCriticalBatteryMessage: String? {
        let items = CameraAlertSummaryFormatter.batteryAlertItems(from: store.cameraAlertSnapshots)
        return CameraAlertSummaryFormatter.criticalBatteryBannerMessage(from: items)
    }

    var woodstockCriticalStorageBanner: (message: String, hasFull: Bool)? {
        let items = CameraAlertSummaryFormatter.storageAlertItems(from: store.cameraAlertSnapshots)
        guard let message = CameraAlertSummaryFormatter.criticalStorageBannerMessage(from: items) else {
            return nil
        }
        return (message, items.contains { $0.level == .full })
    }

    private var hasPersistentWarningBanner: Bool {
        woodstockCriticalBatteryMessage != nil
            || woodstockCriticalStorageBanner != nil
            || (store.lastGroupSummary != nil && !store.lastGroupOutcomeSucceeded)
            || (store.lastPresetSummary != nil && !store.lastPresetOutcomeSucceeded)
            || !store.notifications.visiblePinnedAlerts.isEmpty
    }

    func scheduleHUDAutoHide() {
        overlayState.scheduleHUDAutoHide(
            store: store,
            reduceMotion: reduceMotion,
            isVoiceOverRunning: isVoiceOverRunning
        )
    }

    var body: some View {
        ZStack {
            if let swapErrorMessage = overlayState.swapErrorMessage {
                VStack {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(swapErrorMessage)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.9))
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.80), in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(
                            Color.orange.opacity(colorSchemeContrast == .increased ? 0.95 : 0.65),
                            lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                        )
                    )
                    .padding(.top, 14)
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            } else if overlayState.soloHintVisible,
                      !overlayState.hudVisible,
                      let soloID = overlayState.interaction.soloCameraID,
                      let soloSession = sessions.first(where: { $0.cameraID == soloID })
            {
                VStack {
                    Text("Solo · \(soloSession.presentation.rosterStatus.nickname) · Double-tap to return")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.55), in: Capsule())
                        .overlay(
                            Capsule().strokeBorder(
                                ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast),
                                lineWidth: reduceTransparency || colorSchemeContrast == .increased ? ConsolePalette.borderWidth(contrast: colorSchemeContrast) : 0
                            )
                        )
                        .padding(.top, 14)
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            if store.kit.preferences.woodstockCornerRecTimerEnabled && !overlayState.hudVisible && recordingCount > 0 {
                WoodstockCornerRecTimerOverlay(
                    store: store,
                    sessions: sessions,
                    demoMode: demoMode
                )
            }

            if demoMode {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text("DEMO · AI-GENERATED STILLS")
                            .font(.caption2.monospaced().weight(.semibold))
                            .foregroundStyle(.white.opacity(0.82))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.62), in: Capsule())
                            .padding(10)
                    }
                }
                .allowsHitTesting(false)
            }

            if overlayState.hudVisible {
                floatingHUD
                    .transition(.opacity)
            } else if hasPersistentWarningBanner {
                VStack {
                    persistentWarningBannerView
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                    Spacer()
                }
            }
        }
    }


    private var floatingHUD: some View {
        let shown = shownSessions
        let shownDJISessions: [DJIStationSession] = shown.compactMap {
            if case .dji(let s) = $0 { return s }
            return nil
        }
        return VStack {
            hudTopBar
            hudStatusBanners
            Spacer()
            hudMultiLensStrip(shownDJISessions: shownDJISessions)
            if !store.virtualSwitcher.isDirectorModeActive {
                hudTypedCuePad
            }
            hudShotRecallStrip(shownSessions: shown)
            hudBottomControlBar(shownDJISessions: shownDJISessions)
        }
    }

    @ViewBuilder
    private var hudTopBar: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                Button {
                    onDismiss()
                } label: {
                    Label("Controls", systemImage: "chevron.backward")
                        .font(.subheadline.weight(.semibold))
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(.white)

                if overlayState.interaction.isSoloActive {
                    Button {
                        overlayState.exitSolo(store: store, reduceMotion: reduceMotion)
                        scheduleHUDAutoHide()
                    } label: {
                        Label("Mosaic", systemImage: "square.grid.2x2")
                            .font(.subheadline.weight(.semibold))
                            .consoleSingleLinePill()
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(ConsolePalette.steelInteractive)
                }

                HStack(spacing: 10) {
                    WoodstockWordmarkView(fontSize: 13, isActive: true, isDimmed: false)
                    Text("\(streamingCount)/\(sessions.count) live")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .consoleSingleLinePill()
                        .foregroundStyle(.white.opacity(0.85))
                    if recordingCount > 0 {
                        HStack(spacing: 4) {
                            if differentiateWithoutColor {
                                Image(systemName: "record.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(ConsolePalette.crimsonBadge)
                            } else {
                                Circle().fill(ConsolePalette.crimsonBadge).frame(width: 7, height: 7)
                            }
                            Text("\(recordingCount) REC")
                                .font(.caption.weight(.bold).monospacedDigit())
                                .consoleSingleLinePill()
                                .contentTransition(.numericText(value: Double(recordingCount)))
                                .foregroundStyle(ConsolePalette.crimsonBadge)
                        }
                    }
                    if store.thermalLevel >= .serious {
                        Label(
                            store.thermalLevel == .critical ? "Thermal pause" : "Thermal throttle",
                            systemImage: "thermometer.high"
                        )
                        .font(.caption2.weight(.semibold))
                        .consoleSingleLinePill()
                        .foregroundStyle(ConsolePalette.amberText)
                    }
                }
                .padding(.horizontal, 6)

                Button {
                    _ = store.updatePreferences { prefs in
                        prefs.woodstockCornerRecTimerEnabled.toggle()
                    }
                    scheduleHUDAutoHide()
                } label: {
                    Image(
                        systemName: store.kit.preferences.woodstockCornerRecTimerEnabled
                            ? "timer.circle.fill"
                            : "timer"
                    )
                    .contentTransition(.symbolEffect(.replace))
                    .font(.subheadline)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .tint(store.kit.preferences.woodstockCornerRecTimerEnabled ? ConsolePalette.crimsonBadge : .white)
                .accessibilityLabel(
                    store.kit.preferences.woodstockCornerRecTimerEnabled
                        ? "Hide corner REC timer"
                        : "Show corner REC timer"
                )
                .accessibilityAddTraits(store.kit.preferences.woodstockCornerRecTimerEnabled ? .isSelected : [])

                Button {
                    ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .smooth(duration: 0.28)) {
                        store.virtualSwitcher.toggleDirectorMode()
                    }
                    scheduleHUDAutoHide()
                } label: {
                    Label(
                        "Director",
                        systemImage: store.virtualSwitcher.isDirectorModeActive
                            ? "rectangle.split.2x1.fill"
                            : "rectangle.split.2x1"
                    )
                    .contentTransition(.symbolEffect(.replace))
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
                    .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(store.virtualSwitcher.isDirectorModeActive ? ConsolePalette.crimsonBadge : .white)
                .accessibilityLabel(
                    store.virtualSwitcher.isDirectorModeActive
                        ? "Hide Director Mode switcher"
                        : "Show Director Mode switcher"
                )
                .accessibilityAddTraits(store.virtualSwitcher.isDirectorModeActive ? .isSelected : [])

                Button {
                    overlayState.showSubtleLabels.toggle()
                    scheduleHUDAutoHide()
                } label: {
                    Image(systemName: overlayState.showSubtleLabels ? "tag.fill" : "tag")
                        .contentTransition(.symbolEffect(.replace))
                        .font(.subheadline)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .tint(overlayState.showSubtleLabels ? ConsolePalette.steelHighlight : .white)
                .accessibilityLabel(overlayState.showSubtleLabels ? "Hide camera labels" : "Show camera labels")
                .accessibilityAddTraits(overlayState.showSubtleLabels ? .isSelected : [])

                Button {
                    onOpenActivityLog()
                } label: {
                    ActivityLogBadgeIcon(unreadCount: store.notifications.unreadAlertCount)
                        .font(.subheadline)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .tint(store.notifications.unreadAlertCount > 0 ? ConsolePalette.amberText : .white)
                .accessibilityLabel(
                    store.notifications.unreadAlertCount > 0
                        ? "Activity Log, \(store.notifications.unreadAlertCount) unread warning\(store.notifications.unreadAlertCount == 1 ? "" : "s")"
                        : "Activity Log"
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .scrollIndicators(.hidden)
        .background(ConsolePalette.hudSurface(reduceTransparency: reduceTransparency), in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast),
                lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
            )
        )
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }


    @ViewBuilder
    private func hudMultiLensStrip(shownDJISessions: [DJIStationSession]) -> some View {
        let zoomCapableSessions = shownDJISessions.filter { $0.featureProfile.lensAndZoom.hasSelectableStops }
        if !zoomCapableSessions.isEmpty {
            VStack(spacing: 6) {
                if let failedSession = zoomCapableSessions.first(where: { $0.lastError != nil }),
                   let error = failedSession.lastError
                {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.84), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.orange.opacity(colorSchemeContrast == .increased ? 0.95 : 0.55), lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast))
                    )
                    .padding(.horizontal, 16)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(zoomCapableSessions, id: \.cameraID) { session in
                            OpticalLensPillBar(
                                cameraName: session.presentation.rosterStatus.nickname,
                                lensAndZoom: session.featureProfile.lensAndZoom,
                                currentZoomFactor: session.currentZoomFactor,
                                hasReportedZoomFactor: session.hasReportedZoomFactor,
                                pendingStopID: session.pendingZoomStopID ?? session.pendingOpticalLensID,
                                isZoomBusy: session.isZoomCommandInFlight,
                                isInteractive: session.presentation.rosterStatus.isConnected
                                    && !session.isInPlaybackMode
                                    && !session.isPlaybackExitUncertain,
                                showCameraLabel: true,
                                showRestrictionCaption: false,
                                onSelect: { stop in
                                    Task { _ = await session.selectZoomStop(stop) }
                                    scheduleHUDAutoHide()
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
    }

    @ViewBuilder
    private var hudTypedCuePad: some View {
        if recordingCount > 0 || (store.activeTake != nil && store.activeTake?.stoppedAtUTC == nil) {
            TypedCuePadView(
                style: .woodstockHUD,
                markerCount: store.activeTake?.markers.count ?? 0,
                sloMoCameraSummary: store.sloMoCandidateCameraSummary,
                notificationLifespan: store.kit.preferences.notificationLifespan,
                onTapCue: { cueType in
                    let result = store.addCueMarkerWithOutcome(type: cueType)
                    scheduleHUDAutoHide()
                    return result
                }
            )
            .padding(.horizontal, 16)
        }
    }

    @ViewBuilder
    private func hudShotRecallStrip(shownSessions: [ManagedCameraSession]) -> some View {
        WoodstockShotRecallHUDStrip(
            store: store,
            shownSessions: shownSessions,
            soloCameraID: overlayState.interaction.soloCameraID,
            selectedCameraID: $focusedShotRecallCameraID,
            onInteraction: {
                scheduleHUDAutoHide()
            }
        )
    }

    @ViewBuilder
    private func hudBottomControlBar(shownDJISessions: [DJIStationSession]) -> some View {
        let eligibility = store.groupEligibility
        let zoomSessions = shownDJISessions.filter {
            WoodstockZoomGestureMath.isZoomSupported(supportedStops: $0.supportedZoomStops)
        }
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                if store.disconnectedCount > 0 || store.isConnectingAll {
                    Button {
                        Task { await store.connectAllOffline() }
                        scheduleHUDAutoHide()
                    } label: {
                        Label(
                            store.isConnectingAll ? "Connecting…" : "Connect All (\(store.disconnectedCount))",
                            systemImage: "bolt.horizontal.fill"
                        )
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(ConsolePalette.steelInteractive)
                    .disabled(store.isConnectingAll || store.commissioningStatus != nil)
                }

                Button {
                    Task { await store.startAllEligible() }
                    scheduleHUDAutoHide()
                } label: {
                    Label("Start All (\(eligibility.startCount))", systemImage: "record.circle.fill")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(ConsolePalette.crimsonTally)
                .disabled(eligibility.startCount == 0 || store.isGroupCommandInFlight)

                Button {
                    overlayState.cancelHUDAutoHide()
                    store.prepareStopAll(presenter: .woodstock)
                } label: {
                    Label("Stop All (\(eligibility.stopCount))", systemImage: "stop.fill")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .disabled(eligibility.stopCount == 0 || store.isGroupCommandInFlight)

                Menu {
                    ForEach(store.kit.presets) { preset in
                        Button {
                            Task { _ = await store.applyPresetToAllIdle(preset) }
                            scheduleHUDAutoHide()
                        } label: {
                            Text("\(preset.name) (\(preset.summary))")
                        }
                    }
                } label: {
                    Label("Presets", systemImage: "slider.horizontal.3")
                        .font(.subheadline.weight(.medium))
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .disabled(store.isGroupCommandInFlight)

                if zoomSessions.count == 1, let singleZoom = zoomSessions.first {
                    Button {
                        if zoomController.openQuickZoomPill(
                            for: singleZoom,
                            reduceMotion: reduceMotion,
                            isVoiceOverRunning: isVoiceOverRunning
                        ) {
                            overlayState.hideHUDIfNotVoiceOver(
                                reduceMotion: reduceMotion,
                                isVoiceOverRunning: isVoiceOverRunning
                            )
                        }
                    } label: {
                        Label("Zoom", systemImage: "plus.magnifyingglass")
                            .font(.subheadline.weight(.medium))
                            .consoleSingleLinePill()
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                } else if zoomSessions.count > 1 {
                    Menu {
                        ForEach(zoomSessions, id: \.cameraID) { session in
                            Button {
                                if zoomController.openQuickZoomPill(
                                    for: session,
                                    reduceMotion: reduceMotion,
                                    isVoiceOverRunning: isVoiceOverRunning
                                ) {
                                    overlayState.hideHUDIfNotVoiceOver(
                                        reduceMotion: reduceMotion,
                                        isVoiceOverRunning: isVoiceOverRunning
                                    )
                                }
                            } label: {
                                Text("\(session.presentation.rosterStatus.nickname) (\(WoodstockZoomGestureMath.formatZoom(session.currentZoomFactor)))")
                            }
                        }
                    } label: {
                        Label("Zoom", systemImage: "plus.magnifyingglass")
                            .font(.subheadline.weight(.medium))
                            .consoleSingleLinePill()
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .scrollIndicators(.hidden)
        .background(ConsolePalette.hudSurface(reduceTransparency: reduceTransparency), in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast),
                lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
            )
        )
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }
}
