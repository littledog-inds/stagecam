import StageCamKit
import SwiftUI

struct WoodstockCameraTile: View {
    let store: StageControllerStore
    let session: DJIStationSession
    var compactVertical: Bool = false
    let onInspect: () -> Void
    let isDimmed: Bool
    let isPreviewLayerCovered: Bool
    let onExpandPreview: () -> Void
    let onEdit: () -> Void
    let onShowWireLog: () -> Void

    @State private var stopGuard = StopRecordingApprovalGuard()
    @State private var confirmRestoreAP = false
    @State private var confirmRemove = false
    @State private var infoOverlayOverride: Bool?

    private var visibility: CameraCardTelemetryVisibility {
        store.kit.preferences.cardTelemetryVisibility
    }

    private var isInfoOverlayExpanded: Bool {
        infoOverlayOverride ?? visibility.defaultInfoExpanded
    }

    private var infoOverlayBinding: Binding<Bool> {
        Binding(
            get: { infoOverlayOverride ?? visibility.defaultInfoExpanded },
            set: { infoOverlayOverride = $0 }
        )
    }

    private var isInlinePreviewVisible: Bool {
        session.linkStatus.isConnected
            && store.isInlinePreviewSupported(for: session.cameraID)
            && store.isInlinePreviewEnabled(for: session.cameraID)
    }

    private var rosterStatus: CameraRosterStatus { session.presentation.rosterStatus }
    private var isRecording: Bool { rosterStatus.recordingPhase.isConfirmedRecording }
    private var isStopped: Bool { rosterStatus.recordingPhase.isConfirmedStopped }
    private var isRestoring: Bool { store.isRestoringCamera(session.cameraID) }
    private var isBusy: Bool { rosterStatus.isCommandInFlight || rosterStatus.isTestingCapabilities || isRestoring }

    private var currentStopSnapshot: StopRecordingGuardSnapshot {
        StopRecordingGuardSnapshot(
            isConfirmedRecording: isRecording,
            connectionGeneration: session.connectionGeneration,
            recordingEpoch: session.recordingEpoch,
            activeTakeID: nil
        )
    }

    private var metadataPills: CameraMetadataPillModel {
        CameraMetadataPillModel.make(
            rosterStatus: rosterStatus,
            reportedZoomFactor: session.reportedZoomFactor,
            supportedZoomStops: session.supportedZoomStops
        )
    }

    var body: some View {
        CameraCardShell(
            presentation: session.presentation,
            preferences: store.kit.preferences,
            compactVertical: compactVertical,
            isDimmed: isDimmed,
            statusMessage: session.commandStatusMessage ?? session.lastError
        ) {
            tileHeader
        } content: {
            djiCardBody
            opticalLensRow
        }
        .stopRecordingDialog(
            cameraName: session.camera.nickname,
            approvalGuard: $stopGuard,
            currentSnapshot: currentStopSnapshot,
            liveSnapshot: {
                StopRecordingGuardSnapshot(
                    isConfirmedRecording: session.presentation.rosterStatus.recordingPhase.isConfirmedRecording,
                    connectionGeneration: session.connectionGeneration,
                    recordingEpoch: session.recordingEpoch,
                    activeTakeID: nil
                )
            }
        ) { approved in
            Task { await session.stopRecording(expectedToken: approved.token) }
        }
        .confirmationDialog(
            "Return \(session.camera.nickname) to its own Wi-Fi AP?",
            isPresented: $confirmRestoreAP,
            titleVisibility: .visible
        ) {
            Button("Restore Camera AP", role: .destructive) {
                Task { await store.restoreAccessPoint(for: session.cameraID) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Disconnects from your show Wi-Fi so DJI Mimo can connect directly. Active recording is never stopped.")
        }
        .confirmationDialog(
            "Remove \(session.camera.nickname) from show kit?",
            isPresented: $confirmRemove,
            titleVisibility: .visible
        ) {
            if session.camera.bleIdentifier != nil {
                Button("Restore Camera AP & Remove", role: .destructive) {
                    Task { await store.removeCamera(session.cameraID, restoreAccessPoint: true) }
                }
            }
            Button("Remove Without AP Restore", role: .destructive) {
                Task { await store.removeCamera(session.cameraID, restoreAccessPoint: false) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Active recording is never stopped. If Restore AP fails, the camera stays in your kit so you can retry.")
        }
    }

    private var tileHeader: some View {
        CameraCardHeader(
            presentation: session.presentation,
            isDimmed: isDimmed,
            showSecondaryRowWhenIdle: isInlinePreviewVisible || (rosterStatus.isConnected && !isRestoring)
        ) {
            CameraBrandBadge(family: session.camera.family, modelName: session.camera.modelName, dimmed: isDimmed)
        } nicknameLabel: {
            CameraNicknameLabel(presentation: session.presentation, isDimmed: isDimmed)
        } wideTitleBadges: {
            djiUnverifiedBadge
        } narrowTitleBadges: {
            djiUnverifiedBadge
        } secondaryBadges: {
            EmptyView()
        } alertBadge: {
            djiAlertBadgeControl
        } primaryAction: {
            djiTitlePrimaryAction
        } secondaryControls: {
            djiInfoToggleControl
            djiInspectorControl
        } overflowMenu: {
            tileOverflowMenu
        }
    }

    @ViewBuilder
    private var djiUnverifiedBadge: some View {
        if !rosterStatus.isHardwareVerified {
            Button {
                Task { await session.runCapabilityTest() }
            } label: {
                ConsolePill(
                    text: session.isTestingCapabilities ? "Testing…" : "Unverified",
                    useMicroBadgeFont: true,
                    microWeight: .semibold,
                    foreground: .orange,
                    fill: Color.orange.opacity(0.22),
                    horizontalPadding: 6,
                    verticalPadding: 2
                )
                .consoleAccessibleHitTarget()
            }
            .buttonStyle(.plain)
            .contentShape(.hoverEffect, Capsule())
            .hoverEffect(.highlight)
            .disabled(!rosterStatus.isConnected || !isStopped || isBusy)
            .accessibilityLabel("Verify \(rosterStatus.nickname) with 3 second test")
        }
    }

    @ViewBuilder
    private var djiAlertBadgeControl: some View {
        CameraCardAlertBadgeObserver(
            presentation: session.presentation,
            preferences: store.kit.preferences,
            isDimmed: isDimmed,
            canRevealInfoOverlay: isInlinePreviewVisible && !isInfoOverlayExpanded && visibility.hasAnyTelemetryEnabled,
            onInspect: (rosterStatus.isConnected && !isRestoring) ? onInspect : nil,
            onRevealInfoOverlay: {
                infoOverlayOverride = true
            },
            onEdit: nil
        )
    }

    @ViewBuilder
    private var djiInfoToggleControl: some View {
        if isInlinePreviewVisible {
            Button {
                infoOverlayOverride = !isInfoOverlayExpanded
            } label: {
                Image(systemName: isInfoOverlayExpanded ? "info.circle.fill" : "info.circle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(
                        isInfoOverlayExpanded
                            ? ConsolePalette.steelHighlight
                            : Color.white.opacity(isDimmed ? 0.45 : 0.72)
                    )
                    .consoleAccessibleHitTarget()
            }
            .buttonStyle(.plain)
            .contentShape(.hoverEffect, Circle())
            .hoverEffect(.highlight)
            .accessibilityLabel(
                isInfoOverlayExpanded
                    ? "Hide camera info overlay for \(session.camera.nickname)"
                    : "Show camera info overlay for \(session.camera.nickname)"
            )
        }
    }

    @ViewBuilder
    private var djiInspectorControl: some View {
        if session.linkStatus.isConnected && !isRestoring {
            Button {
                onInspect()
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isDimmed ? .secondary : ConsolePalette.steelHighlight)
                    .consoleAccessibleHitTarget()
            }
            .buttonStyle(.plain)
            .contentShape(.hoverEffect, Circle())
            .hoverEffect(.highlight)
            .accessibilityLabel("Open camera controls for \(session.camera.nickname)")
        }
    }

    private var djiTitlePrimaryAction: some View {
        CardPrimaryAction(
            cameraNickname: session.camera.nickname,
            linkStatus: session.linkStatus,
            recordingPhase: rosterStatus.recordingPhase,
            isCommandInFlight: session.isCommandInFlight,
            isStopBlockedByCommandInFlight: session.isStopBlockedByCommandInFlight,
            isShutterDisabled: session.isTestingCapabilities || isRestoring,
            connectButtonTitle: isRestoring ? "Restoring…" : "Connect",
            isConnectDisabled: isRestoring,
            isDimmed: isDimmed,
            onStartRecording: {
                Task { await session.startRecording() }
            },
            onRequestStopRecording: {
                stopGuard.arm(snapshot: currentStopSnapshot)
            },
            onCancelConnect: {
                session.disconnect()
            },
            onConnect: {
                Task { await store.connectCamera(session.cameraID) }
            }
        )
    }

    private var tileOverflowMenu: some View {
        Menu {
            Button { onInspect() } label: {
                Label("Camera Controls…", systemImage: "dial.medium")
            }
            .disabled(isRestoring)
            Button { onEdit() } label: {
                Label("Edit Name / Role / IP", systemImage: "pencil")
            }
            .disabled(isRestoring)
            if store.isInlinePreviewSupported(for: session.cameraID) {
                let isInlineOn = store.isInlinePreviewEnabled(for: session.cameraID)
                Button {
                    _ = store.toggleInlinePreview(for: session.cameraID)
                } label: {
                    Label(
                        isInlineOn ? "Hide Live Preview" : "Show Live Preview",
                        systemImage: isInlineOn ? "video.slash" : "video.fill"
                    )
                }
                .disabled(!session.linkStatus.isConnected || isRestoring)
                Button {
                    onExpandPreview()
                } label: {
                    Label("Open Large Preview", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .disabled(!session.linkStatus.isConnected || isRestoring)
                if session.canRefreshLivePreview {
                    Button {
                        _ = session.refreshLivePreviewIfSafe()
                    } label: {
                        Label("Refresh Preview", systemImage: "arrow.clockwise")
                    }
                    .disabled(isRestoring)
                }
                if isInlineOn {
                    Button {
                        infoOverlayOverride = !isInfoOverlayExpanded
                    } label: {
                        Label(
                            isInfoOverlayExpanded ? "Hide Camera Info" : "Show Camera Info",
                            systemImage: isInfoOverlayExpanded ? "sidebar.right" : "info.circle"
                        )
                    }
                }
            }
            if !session.supportedZoomStops.isEmpty {
                Menu {
                    ForEach(session.supportedZoomStops, id: \.self) { factor in
                        Button {
                            Task { _ = await session.setZoom(factor: factor) }
                        } label: {
                            let label = CameraMetadataPillModel.formatZoomFactor(factor)
                            if let reported = session.reportedZoomFactor, abs(reported - factor) < 0.05 {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    let zoomSummary = session.reportedZoomFactor
                        .map(CameraMetadataPillModel.formatZoomFactor) ?? "Select"
                    Label(
                        "Live Zoom (\(zoomSummary))",
                        systemImage: "plus.magnifyingglass"
                    )
                }
                .disabled(
                    !session.linkStatus.isConnected
                        || session.isZoomCommandInFlight
                        || session.isInPlaybackMode
                        || session.isPlaybackExitUncertain
                )
            }

            Menu {
                ForEach(store.kit.presets) { preset in
                    Button {
                        Task { _ = await session.applyPreset(preset) }
                    } label: {
                        Text("\(preset.name) (\(preset.summary))")
                    }
                }
            } label: {
                Label("Pre-Roll Preset", systemImage: "slider.horizontal.3")
            }
            .disabled(!session.linkStatus.isConnected || !isStopped || isBusy)

            Button {
                Task { await session.runCapabilityTest() }
            } label: {
                Label("Run 3 s Capability Test", systemImage: "checkmark.seal")
            }
            .disabled(!session.linkStatus.isConnected || !isStopped || isBusy)

            Button { onShowWireLog() } label: {
                Label("Wire Log (\(session.commandLog.count))", systemImage: "list.bullet.rectangle")
            }

            Divider()

            if session.linkStatus.isConnected || session.linkStatus.isAttemptingConnection {
                Button { store.disconnectCamera(session.cameraID) } label: {
                    Label("Disconnect (Keeps Recording)", systemImage: "bolt.slash")
                }
            } else {
                Button { Task { await store.connectCamera(session.cameraID) } } label: {
                    Label("Connect", systemImage: "bolt.fill")
                }
                .disabled(isRestoring)
            }

            if session.camera.bleIdentifier != nil {
                Button(role: .destructive) { confirmRestoreAP = true } label: {
                    Label("Restore Camera Wi-Fi AP", systemImage: "wifi.exclamationmark")
                }
                .disabled(isRestoring)
            }
            Button(role: .destructive) { confirmRemove = true } label: {
                Label("Remove from Kit", systemImage: "trash")
            }
            .disabled(isRestoring)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Options for \(session.camera.nickname)")
    }

    @ViewBuilder
    private var djiCardBody: some View {
        if isInlinePreviewVisible {
            CameraCardPreviewWithInfoOverlay(
                cameraNickname: session.camera.nickname,
                isInfoExpanded: infoOverlayBinding,
                hasAnyTelemetryEnabled: visibility.hasAnyTelemetryEnabled,
                isDimmed: isDimmed
            ) {
                InlineDJICameraPreviewSection(
                    store: store,
                    session: session,
                    isDimmed: isDimmed,
                    isCoveredByModal: isPreviewLayerCovered,
                    showToggleBar: false,
                    showCodecBadge: visibility.showFormatAndZoom,
                    onExpand: onExpandPreview
                )
            } infoContent: {
                stageBox
            }
        } else {
            VStack(alignment: .leading, spacing: compactVertical ? 5 : 8) {
                stageBox
                if session.linkStatus.isConnected && store.isInlinePreviewSupported(for: session.cameraID) {
                    Button {
                        _ = store.setInlinePreviewEnabled(true, for: session.cameraID)
                    } label: {
                        Label("Show Live Preview", systemImage: "video.fill")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .frame(minHeight: 34)
                    }
                    .buttonStyle(.bordered)
                    .tint(.cyan)
                    .frame(minHeight: 44)
                }
            }
        }
    }

    private var stageBox: some View {
        let fwStatus = store.firmwareStatus(for: session)
        let fwChanged = store.hasFirmwareChangedSinceTest(for: session)
        let showFirmware = visibility.showFirmwareBadge && (!isDimmed || fwChanged) && fwStatus != .unknown
        let showFormatPills = visibility.showFormatAndZoom && !metadataPills.isEmpty
        let showWifi = visibility.showIPAddress || visibility.showWiFiPerformance

        return VStack(alignment: .leading, spacing: compactVertical ? 5 : 9) {
            if visibility.showRecordingBanner {
                recordingBanner
            }

            if showFormatPills || showFirmware {
                metadataAndFirmwareRow(
                    pills: showFormatPills ? metadataPills : CameraMetadataPillModel(
                        formatLabel: nil,
                        colorLabel: nil,
                        zoomLabel: nil,
                        zoomStops: []
                    ),
                    fwStatus: showFirmware ? fwStatus : .unknown,
                    fwChanged: fwChanged
                )
            }

            // Live Wi-Fi connection health & speed row (isolated leaf; handles Dim Mode internally)
            if showWifi {
                CameraLinkStatusView(
                    presentation: session.presentation,
                    kind: .dji,
                    showIP: visibility.showIPAddress,
                    showPerf: visibility.showWiFiPerformance,
                    isDimmed: isDimmed
                )
            }

            // Isolated battery, ETA, and storage/remaining record time row
            if visibility.showBatteryAndStorage {
                DJIBatteryStorageStripView(
                    presentation: session.presentation,
                    preferences: store.kit.preferences
                )
            }

            // Isolated stereo audio level meters (zero re-render cost on parent tile)
            if visibility.showAudioLevels {
                AudioMeterBar(session: session, dimmed: isDimmed)
            }
        }
    }

    @ViewBuilder
    private var opticalLensRow: some View {
        let lensAndZoom = session.featureProfile.lensAndZoom
        if lensAndZoom.hasSelectableStops {
            OpticalLensPillBar(
                cameraName: session.camera.nickname,
                lensAndZoom: lensAndZoom,
                currentZoomFactor: session.currentZoomFactor,
                hasReportedZoomFactor: session.hasReportedZoomFactor,
                pendingStopID: session.pendingZoomStopID ?? session.pendingOpticalLensID,
                isZoomBusy: session.isZoomCommandInFlight,
                isInteractive: session.linkStatus.isConnected
                    && !session.isInPlaybackMode
                    && !session.isPlaybackExitUncertain,
                showCameraLabel: false,
                showRestrictionCaption: true,
                isDimmed: isDimmed,
                onSelect: { stop in
                    Task { _ = await session.selectZoomStop(stop) }
                }
            )
        }
    }

    private var recordingBanner: some View {
        RecStateBanner(
            presentation: session.presentation,
            isDimmed: isDimmed,
            unknownColor: AuditoriumPalette.amberTally,
            combineAccessibility: true
        ) {
            TimecodeBadge(session: session)
        }
    }

    /// Scannable live metadata pill row (e.g., `4K30 · D-Log M · 1.0x`) paired with the
    /// right-aligned firmware badge so narrow 45% columns keep firmware on a single crisp line.
    /// Zoom pill is strictly gated by `DJICaptureCapabilityProfile` (`session.supportedZoomStops`):
    /// tapping cycles to the next supported zoom stop and long-pressing opens the full stop picker,
    /// without disrupting active recording.
    private func metadataAndFirmwareRow(
        pills: CameraMetadataPillModel,
        fwStatus: FirmwareStatus,
        fwChanged: Bool
    ) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                metadataPillCluster(pills: pills)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 4)
                firmwareBadge(status: fwStatus, changedSinceTest: fwChanged)
                    .fixedSize(horizontal: true, vertical: false)
            }

            VStack(alignment: .leading, spacing: 4) {
                if !pills.isEmpty {
                    metadataPillCluster(pills: pills)
                }
                firmwareBadge(status: fwStatus, changedSinceTest: fwChanged)
            }
        }
    }

    private func metadataPillCluster(pills: CameraMetadataPillModel) -> some View {
        HStack(spacing: 5) {
            if let format = pills.formatLabel {
                Text(format)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .consoleSingleLinePill()
                    .foregroundStyle(Color(white: 0.88))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(AuditoriumPalette.pillSurface, in: Capsule())
            }

            if let color = pills.colorLabel {
                Text(color)
                    .font(.caption2.weight(.medium))
                    .consoleSingleLinePill()
                    .foregroundStyle(Color(white: 0.78))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(AuditoriumPalette.pillSurface, in: Capsule())
            }

            if pills.canCycleZoom, let zoom = pills.zoomLabel {
                Menu {
                    ForEach(pills.zoomStops, id: \.self) { stop in
                        Button {
                            Task { _ = await session.setZoom(factor: stop) }
                        } label: {
                            let label = CameraMetadataPillModel.formatZoomFactor(stop)
                            if let reported = session.reportedZoomFactor, abs(reported - stop) < 0.05 {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    zoomPillLabel(text: zoom)
                } primaryAction: {
                    guard let reported = session.reportedZoomFactor,
                          let nextStop = CameraMetadataPillModel.nextZoomStop(
                              current: reported,
                              supportedStops: pills.zoomStops,
                              lastAcceptedRequest: session.lastAcceptedZoomRequest
                          )
                    else { return }
                    Task { _ = await session.setZoom(factor: nextStop) }
                }
                .disabled(
                    session.isZoomCommandInFlight
                        || !session.linkStatus.isConnected
                        || session.isInPlaybackMode
                        || session.isPlaybackExitUncertain
                )
                .accessibilityLabel(
                    "Zoom \(zoom) on \(session.camera.nickname). Tap to cycle supported zoom stops or press and hold to choose."
                )
            } else if pills.isZoomInteractive {
                // Zoom-capable camera connected without fresh zoom feedback yet: open stop picker
                // directly rather than cycling blindly from an unreported or stale factor.
                Menu {
                    ForEach(pills.zoomStops, id: \.self) { stop in
                        Button {
                            Task { _ = await session.setZoom(factor: stop) }
                        } label: {
                            Text(CameraMetadataPillModel.formatZoomFactor(stop))
                        }
                    }
                } label: {
                    zoomPillLabel(text: "Zoom")
                }
                .disabled(
                    session.isZoomCommandInFlight
                        || !session.linkStatus.isConnected
                        || session.isInPlaybackMode
                        || session.isPlaybackExitUncertain
                )
                .accessibilityLabel(
                    "Choose zoom stop on \(session.camera.nickname). Live zoom factor not yet reported."
                )
            }
        }
    }

    private func zoomPillLabel(text: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "plus.magnifyingglass")
                .consoleMicroBadgeFont(.semibold)
            Text(text)
                .font(.caption2.weight(.semibold).monospacedDigit())
                .consoleSingleLinePill()
        }
        .foregroundStyle(ConsolePalette.steelHighlight)
        .padding(.horizontal, 10)
        .frame(minWidth: 44, minHeight: 32)
        .background(AuditoriumPalette.zoomPillSurface, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(AuditoriumPalette.zoomPillBorder, lineWidth: 0.75)
        )
        .consoleAccessibleHitTarget()
        .contentShape(.hoverEffect, Capsule())
        .hoverEffect(.highlight)
    }

    @ViewBuilder
    private func firmwareBadge(status: FirmwareStatus, changedSinceTest: Bool) -> some View {
        let driftSuffix = changedSinceTest ? " · Re-test" : ""
        switch status {
        case .unknown:
            EmptyView()
        case .unlisted(let reported):
            Text("FW \(reported)\(driftSuffix)")
                .font(.caption2.monospaced().weight(changedSinceTest ? .semibold : .regular))
                .foregroundStyle(changedSinceTest ? .orange : .secondary)
                .lineLimit(1)
        case .current(let reported):
            Text("FW \(reported)\(changedSinceTest ? driftSuffix : " ✓")")
                .font(.caption2.monospaced().weight(changedSinceTest ? .semibold : .regular))
                .foregroundStyle(changedSinceTest ? .orange : .secondary)
                .lineLimit(1)
        case .downlevel(let reported, let latest):
            Text("FW \(reported) ↓\(driftSuffix)")
                .font(.caption2.monospaced().weight(.semibold))
                .foregroundStyle(.orange)
                .lineLimit(1)
                .accessibilityLabel(
                    changedSinceTest
                        ? "Firmware \(reported), update available \(latest), changed since last test"
                        : "Firmware \(reported), update available \(latest)"
                )
        }
    }
}

/// Isolated camera nickname leaf observing `rosterStatus.nickname` and `battery.isCharging` for
/// VoiceOver charging announcement without invalidating parent tiles on power-plug changes.
