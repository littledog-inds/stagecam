import StageCamKit
import SwiftUI

struct WoodstockPhoneCameraTile: View {
    let store: StageControllerStore
    let commandRouter: StageCamCommandRouter
    let session: PhoneCameraSession
    var compactVertical: Bool = false
    let isDimmed: Bool
    let onExpandPreview: () -> Void
    let onEdit: () -> Void
    let onShowWireLog: () -> Void

    @State private var stopGuard = StopRecordingApprovalGuard()
    @State private var confirmRemove = false
    @State private var showingPhoneShotRecallSheet = false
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
    private var isBusy: Bool { rosterStatus.isCommandInFlight || rosterStatus.isTestingCapabilities }

    private var currentStopSnapshot: StopRecordingGuardSnapshot {
        StopRecordingGuardSnapshot(
            isConfirmedRecording: isRecording,
            connectionGeneration: session.connectionGeneration,
            recordingEpoch: session.recordingEpoch,
            activeTakeID: session.activeTakeID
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
            phoneTileHeader
        } content: {
            phoneCardBody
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
                    activeTakeID: session.activeTakeID
                )
            }
        ) { approved in
            Task {
                await session.stopRecording(
                    expectedToken: approved.token,
                    expectedTakeID: approved.takeID
                )
            }
        }
        .confirmationDialog(
            "Remove \(session.camera.nickname) from show kit?",
            isPresented: $confirmRemove,
            titleVisibility: .visible
        ) {
            Button("Remove from Kit", role: .destructive) {
                Task { await store.removeCamera(session.cameraID, restoreAccessPoint: false) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Disconnects locally; any active recording on the iPhone keeps running.")
        }
        .sheet(isPresented: $showingPhoneShotRecallSheet) {
            PhoneShotRecallSheet(store: store, session: session)
        }
        .onChange(of: showingPhoneShotRecallSheet) { _, presented in
            commandRouter.setModalPresentation(
                id: "phone-shot-recall-\(session.cameraID.uuidString)",
                isPresented: presented
            )
        }
        .onDisappear {
            commandRouter.setModalPresentation(
                id: "phone-shot-recall-\(session.cameraID.uuidString)",
                isPresented: false
            )
        }
    }

    private var phoneTileHeader: some View {
        CameraCardHeader(
            presentation: session.presentation,
            isDimmed: isDimmed,
            showSecondaryRowWhenIdle: isInlinePreviewVisible || phoneHasHeaderBadges
        ) {
            CameraBrandBadge(family: .iPhoneCamera, modelName: session.camera.modelName, dimmed: isDimmed)
        } nicknameLabel: {
            CameraNicknameLabel(presentation: session.presentation, isDimmed: isDimmed)
        } wideTitleBadges: {
            phoneHeaderMicroBadges
        } narrowTitleBadges: {
            EmptyView()
        } secondaryBadges: {
            phoneHeaderMicroBadges
        } alertBadge: {
            phoneAlertBadgeControl
        } primaryAction: {
            phoneTitlePrimaryAction
        } secondaryControls: {
            phoneInfoToggleControl
        } overflowMenu: {
            phoneOverflowMenu
        }
    }

    private var phoneHasHeaderBadges: Bool {
        (!isDimmed && session.activeLens != nil)
            || (visibility.showFormatAndZoom && !isDimmed && rosterStatus.formattedFrameRate != nil)
            || !rosterStatus.isHardwareVerified
    }

    @ViewBuilder
    private var phoneHeaderMicroBadges: some View {
        if !isDimmed, let lens = session.activeLens {
            ConsolePill(
                text: lens.shortLabel,
                useMicroBadgeFont: true,
                microWeight: .bold,
                microMonospacedDigits: true,
                foreground: .mint,
                fill: Color.mint.opacity(0.18),
                horizontalPadding: 5,
                verticalPadding: 2
            )
        }
        if visibility.showFormatAndZoom, !isDimmed, let fpsLabel = rosterStatus.formattedFrameRate {
            ConsolePill(
                text: rosterStatus.allowMixedFrameRateOverride ? "\(fpsLabel) OVR" : fpsLabel,
                useMicroBadgeFont: true,
                microWeight: .semibold,
                microMonospacedDigits: true,
                foreground: .secondary,
                fill: Color.white.opacity(0.10),
                horizontalPadding: 5,
                verticalPadding: 2
            )
        }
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
    private var phoneAlertBadgeControl: some View {
        CameraCardAlertBadgeObserver(
            presentation: session.presentation,
            preferences: store.kit.preferences,
            isDimmed: isDimmed,
            canRevealInfoOverlay: isInlinePreviewVisible && !isInfoOverlayExpanded && phoneHasVisibleTelemetry,
            onInspect: nil,
            onRevealInfoOverlay: {
                infoOverlayOverride = true
            },
            onEdit: onEdit
        )
    }

    @ViewBuilder
    private var phoneInfoToggleControl: some View {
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

    private var phoneTitlePrimaryAction: some View {
        CardPrimaryAction(
            cameraNickname: session.camera.nickname,
            linkStatus: session.linkStatus,
            recordingPhase: rosterStatus.recordingPhase,
            isCommandInFlight: session.isCommandInFlight,
            isStopBlockedByCommandInFlight: session.isStopBlockedByCommandInFlight,
            isShutterDisabled: session.isTestingCapabilities,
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

    private var phoneOverflowMenu: some View {
        Menu {
            Button { onEdit() } label: {
                Label("Edit Name / Role / IP", systemImage: "pencil")
            }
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
                .disabled(!session.linkStatus.isConnected)
                Button {
                    onExpandPreview()
                } label: {
                    Label("Open Large Preview", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .disabled(!session.linkStatus.isConnected)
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
            if session.availableLenses.count > 1 {
                Menu {
                    ForEach(session.availableLenses) { descriptor in
                        Button {
                            Task { _ = await session.selectLens(descriptor.lens) }
                        } label: {
                            if session.activeLens == descriptor.lens {
                                Label("\(descriptor.displayLabel) \(descriptor.lens.displayName)", systemImage: "checkmark")
                            } else {
                                Text("\(descriptor.displayLabel) \(descriptor.lens.displayName)")
                            }
                        }
                    }
                } label: {
                    Label("Select Lens", systemImage: "camera.aperture")
                }
                .disabled(!session.linkStatus.isConnected || !isStopped || isBusy)
            }
            if session.shotRecallCapability.isSupported {
                Button {
                    showingPhoneShotRecallSheet = true
                } label: {
                    Label("Shot Recall Presets", systemImage: "scope")
                }
            }
            Menu {
                ForEach(store.kit.presets) { preset in
                    Button {
                        Task { _ = await session.applyPreset(preset) }
                    } label: {
                        Text("\(preset.name) (\(preset.resolution.label) · \(preset.frameRate.label))")
                    }
                }
            } label: {
                Label("Format Preset", systemImage: "slider.horizontal.3")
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
            }

            Button(role: .destructive) { confirmRemove = true } label: {
                Label("Remove from Kit", systemImage: "trash")
            }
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
    private var phoneCardBody: some View {
        VStack(alignment: .leading, spacing: compactVertical ? 5 : 8) {
            if isInlinePreviewVisible {
                CameraCardPreviewWithInfoOverlay(
                    cameraNickname: session.camera.nickname,
                    isInfoExpanded: infoOverlayBinding,
                    hasAnyTelemetryEnabled: phoneHasVisibleTelemetry,
                    isDimmed: isDimmed
                ) {
                    InlinePhoneCameraPreviewSection(
                        store: store,
                        session: session,
                        isDimmed: isDimmed,
                        showToggleBar: false,
                        onExpand: onExpandPreview
                    )
                } infoContent: {
                    phoneTelemetryRows
                }
            } else {
                phoneTelemetryRows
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
                    .tint(.mint)
                    .frame(minHeight: 44)
                }
            }
            if session.linkStatus.isConnected && session.featureProfile.lensAndZoom.hasSelectableStops {
                phoneLensRow
            }
        }
    }

    private var phoneHasThermalWarning: Bool {
        if let thermal = session.thermalState, thermal >= .serious { return true }
        return false
    }

    private var phoneHasVisibleTelemetry: Bool {
        visibility.showRecordingBanner
            || visibility.showBatteryAndStorage
            || visibility.showFirmwareBadge
            || phoneHasThermalWarning
            || visibility.showIPAddress
            || visibility.showWiFiPerformance
    }

    @ViewBuilder
    private var phoneTelemetryRows: some View {
        VStack(alignment: .leading, spacing: compactVertical ? 5 : 8) {
            if visibility.showRecordingBanner {
                phoneRecordingBanner
            }
            if visibility.showIPAddress || visibility.showWiFiPerformance {
                CameraLinkStatusView(
                    presentation: session.presentation,
                    kind: .phone(defaultPort: PhoneCameraProtocol.defaultPort),
                    showIP: visibility.showIPAddress,
                    showPerf: visibility.showWiFiPerformance,
                    isDimmed: isDimmed
                )
            }
            if visibility.showBatteryAndStorage || visibility.showFirmwareBadge || phoneHasThermalWarning {
                PhoneBatteryStorageStripView(
                    session: session,
                    preferences: store.kit.preferences,
                    showBatteryAndStorage: visibility.showBatteryAndStorage,
                    showFirmwareBadge: visibility.showFirmwareBadge
                )
            }
        }
    }

    @ViewBuilder
    private var phoneLensRow: some View {
        let lensAndZoom = session.featureProfile.lensAndZoom
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                phoneOpticalLensBar(lensAndZoom)
                phoneFragmentBadge
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    phoneOpticalLensBar(lensAndZoom)
                    phoneFragmentBadge
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func phoneOpticalLensBar(_ lensAndZoom: LensAndZoomCapabilities) -> some View {
        OpticalLensPillBar(
            cameraName: session.camera.nickname,
            lensAndZoom: lensAndZoom,
            currentZoomFactor: session.currentZoomFactor,
            hasReportedZoomFactor: session.hasReportedZoomFactor,
            pendingStopID: session.pendingZoomStopID,
            isZoomBusy: isBusy,
            isInteractive: session.linkStatus.isConnected,
            showCameraLabel: false,
            showRestrictionCaption: true,
            isDimmed: isDimmed,
            onSelect: { stop in
                Task { _ = await session.selectZoomStop(stop) }
            }
        )
    }

    @ViewBuilder
    private var phoneFragmentBadge: some View {
        if let frag = session.movieFragmentIntervalSeconds {
            Text("\(Int(frag))s frag")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()
        }
    }

    private var phoneRecordingBanner: some View {
        RecStateBanner(
            presentation: session.presentation,
            isDimmed: isDimmed,
            unknownColor: ConsolePalette.amberText,
            combineAccessibility: false
        ) {
            PhoneTimecodeBadge(session: session)
        }
    }
}

/// Flattened single-surface camera tally card for dark-auditorium legibility.
/// Uses a clean left-edge tally accent bar, broadcast crimson for confirmed REC,
/// a live metadata pill row (format, color, interactive zoom), optical lens switcher,
/// and bottom-aligned controls.
