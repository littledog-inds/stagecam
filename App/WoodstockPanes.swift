import StageCamKit
import SwiftUI

// MARK: - Accessibility Actions Modifier

/// Isolates VoiceOver pane label & storage value observation so storage alerts and (when
/// VoiceOver is active) 1 Hz recording duration never invalidate `WoodstockStage` or live video panes.
struct WoodstockPaneAccessibilityLabelModifier: ViewModifier {
    let presentation: CameraPresentationState
    let activeLensLabel: String?
    let isSolo: Bool
    let paneIndex: Int
    let totalPanes: Int
    let directorRole: WoodstockDirectorPaneRole
    let isSafetyLocked: Bool
    let previewStatusWarning: String?

    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverRunning

    func body(content: Content) -> some View {
        let status = presentation.rosterStatus
        let recordingState: RecordingState = switch status.recordingPhase {
        case .unknown: .unknown
        case .stopped: .stopped
        case .recording:
            .recording(elapsedSeconds: isVoiceOverRunning ? presentation.recordingElapsedSeconds : nil)
        }
        let label = WoodstockAccessibilityHelper.paneAccessibilityLabel(
            nickname: status.nickname,
            role: status.role,
            activeLensLabel: activeLensLabel,
            isConnected: status.isConnected,
            recordingState: recordingState,
            isSolo: isSolo,
            paneIndex: paneIndex,
            totalPanes: totalPanes,
            directorRole: directorRole,
            isSafetyLocked: isSafetyLocked
        )
        let storage = presentation.storage
        let value = WoodstockAccessibilityHelper.paneAccessibilityValue(
            storageAlertLevel: status.isConnected ? storage.alertLevel : .normal,
            formattedStorageCompact: status.isConnected ? storage.formattedCompact : nil,
            previewStatusWarning: previewStatusWarning
        )
        content
            .accessibilityLabel(label)
            .accessibilityValue(value)
    }
}

/// Attaches conditional VoiceOver rotor actions for zoom and pane reordering to a Woodstock pane.
struct WoodstockPaneAccessibilityActionsModifier: ViewModifier {
    let canToggleSolo: Bool
    let soloActionName: String
    let canZoom: Bool
    let canPinchZoom: Bool
    let canMoveEarlier: Bool
    let canMoveLater: Bool
    let canPromoteHero: Bool
    let onToggleSolo: () -> Void
    let onAdjustZoom: () -> Void
    let onZoomIn: () -> Void
    let onZoomOut: () -> Void
    let onMoveEarlier: () -> Void
    let onMoveLater: () -> Void
    let onPromoteHero: () -> Void

    func body(content: Content) -> some View {
        content
            .modifier(OptionalNamedAction(isEnabled: canToggleSolo, name: soloActionName, action: onToggleSolo))
            .modifier(OptionalNamedAction(isEnabled: canZoom, name: "Adjust Zoom", action: onAdjustZoom))
            .modifier(OptionalNamedAction(isEnabled: canPinchZoom, name: "Zoom In", action: onZoomIn))
            .modifier(OptionalNamedAction(isEnabled: canPinchZoom, name: "Zoom Out", action: onZoomOut))
            .modifier(OptionalNamedAction(isEnabled: canMoveEarlier, name: "Move Pane Earlier", action: onMoveEarlier))
            .modifier(OptionalNamedAction(isEnabled: canMoveLater, name: "Move Pane Later", action: onMoveLater))
            .modifier(OptionalNamedAction(isEnabled: canPromoteHero, name: "Promote to Hero Pane", action: onPromoteHero))
    }
}

private struct OptionalNamedAction: ViewModifier {
    let isEnabled: Bool
    let name: String
    let action: () -> Void

    func body(content: Content) -> some View {
        if isEnabled {
            content.accessibilityAction(named: Text(name), action)
        } else {
            content
        }
    }
}

// MARK: - Isolated Pane Overlays & Video Panes

/// Isolated top-leading tally + label pill for one Woodstock pane.
struct WoodstockPaneTallyOverlay: View {
    let presentation: CameraPresentationState
    let lensSuffix: String
    let overlayState: WoodstockOverlayState

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        let status = presentation.rosterStatus
        let showLabel = overlayState.showSubtleLabels
        let trimmedRole = status.role.trimmingCharacters(in: .whitespacesAndNewlines)
        let isUnknownState = status.isConnected && status.recordingPhase.isUnknown
        let isRecording = status.recordingPhase.isConfirmedRecording
        let isOffline = !status.isConnected
        let showPillChrome = showLabel || isUnknownState || isRecording || isOffline

        HStack(spacing: 5) {
            if isRecording {
                if differentiateWithoutColor {
                    Image(systemName: "record.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.red)
                    Text("REC")
                        .font(.caption2.weight(.heavy))
                        .foregroundStyle(.red)
                        .consoleSingleLinePill()
                } else {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                }
            } else if isUnknownState {
                Image(systemName: "questionmark.circle.fill")
                    .font(.caption2.weight(.heavy))
                    .foregroundStyle(.orange)
                if differentiateWithoutColor {
                    Text("UNKNOWN")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.orange)
                        .consoleSingleLinePill()
                }
            } else if isOffline {
                if differentiateWithoutColor {
                    Image(systemName: "wifi.slash")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("OFFLINE")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .consoleSingleLinePill()
                } else {
                    Circle()
                        .fill(Color.secondary.opacity(0.65))
                        .frame(width: 6, height: 6)
                }
            }
            if showLabel || isUnknownState {
                if !trimmedRole.isEmpty {
                    Text(trimmedRole)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .consoleTailTruncatingLabel()
                    Text("·")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.45))
                    Text("\(status.nickname)\(lensSuffix)")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .consoleTailTruncatingLabel()
                } else {
                    Text("\(status.nickname)\(lensSuffix)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .consoleTailTruncatingLabel()
                }
            }
        }
        .lineLimit(1)
        .padding(.horizontal, (showLabel || isUnknownState || differentiateWithoutColor) ? 8 : 6)
        .padding(.vertical, (showLabel || isUnknownState || differentiateWithoutColor) ? 4 : 5)
        .background(
            showPillChrome
                ? ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: (showLabel || isUnknownState) ? 0.72 : 0.50)
                : Color.clear,
            in: Capsule()
        )
        .overlay(
            Capsule().strokeBorder(
                ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast),
                lineWidth: (showPillChrome && (reduceTransparency || colorSchemeContrast == .increased)) ? ConsolePalette.borderWidth(contrast: colorSchemeContrast) : 0
            )
        )
        .padding(8)
    }
}

/// Isolated top-trailing battery and storage alert pill for one Woodstock pane.
/// Observes ONLY `presentation.battery`, `presentation.storage`, `presentation.rosterStatus.isConnected`,
/// and `overlayState.showSubtleLabels` (never `recordingElapsedSeconds` or preview frames).
struct WoodstockPaneAlertOverlay: View {
    let presentation: CameraPresentationState
    let preferences: ControllerPreferences
    let overlayState: WoodstockOverlayState

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        let status = presentation.rosterStatus
        let showLabel = overlayState.showSubtleLabels
        let battery = presentation.battery
        let storage = presentation.storage
        let batteryAlert = status.isConnected
            ? battery.alertLevel(preferences: preferences)
            : .normal
        let storageAlert = status.isConnected
            ? storage.alertLevel
            : .normal
        let shouldShowStorage = status.isConnected
            && (storageAlert >= .critical || (showLabel && storage.formattedCompact != nil) || storageAlert == .warning)

        if batteryAlert != .normal || (shouldShowStorage && storage.formattedCompact != nil) {
            HStack(spacing: 5) {
                if batteryAlert != .normal, let pct = battery.percent {
                    let battTint: Color = batteryAlert == .critical
                        ? ConsolePalette.crimsonBadge
                        : ConsolePalette.amberText
                    HStack(spacing: 3) {
                        Image(systemName: "battery.25")
                        Text("\(max(0, pct))%")
                            .consoleSingleLinePill()
                    }
                    .font(.caption2.monospacedDigit().weight(.bold))
                    .foregroundStyle(battTint)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(
                        ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: batteryAlert == .critical ? 0.78 : 0.62),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast),
                            lineWidth: (reduceTransparency || colorSchemeContrast == .increased) ? ConsolePalette.borderWidth(contrast: colorSchemeContrast) : 0
                        )
                    )
                    .accessibilityLabel("\(status.nickname) \(batteryAlert == .critical ? "critical" : "low") battery \(max(0, pct)) percent")
                }
                if shouldShowStorage, let summary = storage.formattedCompact {
                    let tint: Color = switch storageAlert {
                    case .full, .critical: ConsolePalette.crimsonBadge
                    case .warning: ConsolePalette.amberText
                    case .normal: .white.opacity(0.85)
                    }
                    HStack(spacing: 4) {
                        Image(systemName: storageAlert == .full ? "internaldrive.fill" : "internaldrive")
                        Text(storageAlert == .full ? "FULL" : summary)
                            .consoleSingleLinePill()
                    }
                    .font(.caption2.monospacedDigit().weight(storageAlert >= .warning ? .bold : .medium))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(
                        ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: storageAlert >= .critical ? 0.78 : 0.55),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast),
                            lineWidth: (reduceTransparency || colorSchemeContrast == .increased) ? ConsolePalette.borderWidth(contrast: colorSchemeContrast) : 0
                        )
                    )
                }
            }
            .padding(8)
        }
    }
}

/// One pure-video pane in the Woodstock mosaic for an iPhone Camera Node receiving low-bitrate
/// JPEG preview frames over LAN. Delegates the rendered picture strictly to `PhonePreviewSurface`.
struct WoodstockPhoneVideoPane: View {
    let session: PhoneCameraSession
    let preferences: ControllerPreferences
    let paneIndex: Int
    let overlayState: WoodstockOverlayState
    let demoMode: Bool

    var body: some View {
        ZStack {
            Color(white: 0.05)

            if demoMode {
                DemoStageAnglePreview(
                    paneIndex: paneIndex,
                    cameraName: session.presentation.rosterStatus.nickname,
                    role: session.presentation.rosterStatus.role
                )
            } else if session.previewState == .streaming {
                PhonePreviewSurface(
                    previewPicture: session.previewPicture,
                    contentMode: .fill,
                    waitingMessage: session.presentation.rosterStatus.nickname
                )
            } else {
                PaneStatusOverlay(
                    state: session.previewState,
                    nickname: session.presentation.rosterStatus.nickname,
                    isConnected: session.presentation.rosterStatus.isConnected,
                    idleIcon: "iphone",
                    stalledShowsSpinner: true
                )
            }
        }
        .clipped()
        .overlay(alignment: .topLeading) {
            WoodstockPaneTallyOverlay(
                presentation: session.presentation,
                lensSuffix: session.activeLens.map { " · \($0.shortLabel)" } ?? "",
                overlayState: overlayState
            )
        }
        .overlay(alignment: .topTrailing) {
            WoodstockPaneAlertOverlay(
                presentation: session.presentation,
                preferences: preferences,
                overlayState: overlayState
            )
        }
    }
}

/// One pure-video pane in the Woodstock mosaic. No buttons or control chrome — only the live
/// hardware-decoded video layer, a subtle persistent view + camera label, a red tally dot when
/// actively recording, and critical/full storage alerts.
struct WoodstockVideoPane: View {
    let session: DJIStationSession
    let preferences: ControllerPreferences
    let paneIndex: Int
    let overlayState: WoodstockOverlayState
    let demoMode: Bool

    var body: some View {
        ZStack {
            Color(white: 0.05)

            if demoMode {
                DemoStageAnglePreview(
                    paneIndex: paneIndex,
                    cameraName: session.presentation.rosterStatus.nickname,
                    role: session.presentation.rosterStatus.role
                )
            } else {
                LiveSampleBufferVideoView(
                    displayLayer: session.liveVideo.displayLayer,
                    videoGravity: .resizeAspectFill
                )

                if session.liveVideo.state != .streaming {
                    PaneStatusOverlay(
                        state: session.liveVideo.state,
                        nickname: session.presentation.rosterStatus.nickname,
                        isConnected: session.presentation.rosterStatus.isConnected,
                        idleIcon: "video",
                        canRefresh: session.canRefreshLivePreview,
                        onRefresh: {
                            _ = session.refreshLivePreviewIfSafe()
                        }
                    )
                }
            }
        }
        .clipped()
        .overlay(alignment: .topLeading) {
            WoodstockPaneTallyOverlay(
                presentation: session.presentation,
                lensSuffix: "",
                overlayState: overlayState
            )
        }
        .overlay(alignment: .topTrailing) {
            WoodstockPaneAlertOverlay(
                presentation: session.presentation,
                preferences: preferences,
                overlayState: overlayState
            )
        }
    }
}
