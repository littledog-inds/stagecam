import StageCamKit
import SwiftUI

/// Shared camera card container providing the full-height broadcast tally accent stripe,
/// header/divider/body/error stack, low-glare surface fill with crimson recording wash,
/// rounded clipping, and isolated `CameraCardBorderOverlay`.
struct CameraCardShell<Header: View, Content: View>: View {
    let presentation: CameraPresentationState
    let preferences: ControllerPreferences
    let compactVertical: Bool
    let isDimmed: Bool
    let statusMessage: String?
    @ViewBuilder let header: () -> Header
    @ViewBuilder let content: () -> Content

    private var rosterStatus: CameraRosterStatus { presentation.rosterStatus }
    private var isRecording: Bool { rosterStatus.recordingPhase.isConfirmedRecording }

    private var tallyAccentColor: Color {
        let tone = ControlsTallyTone.resolve(
            linkStatus: rosterStatus.linkStatus,
            recordingPhase: rosterStatus.recordingPhase
        )
        let base: Color = switch tone {
        case .recording: AuditoriumPalette.crimsonTally
        case .unknown: AuditoriumPalette.amberTally
        case .stopped: AuditoriumPalette.slateTally
        case .offline: AuditoriumPalette.offlineTally
        }
        return isDimmed ? base.opacity(0.65) : base
    }

    var body: some View {
        HStack(spacing: 0) {
            Rectangle()
                .fill(tallyAccentColor)
                .frame(width: 4)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: compactVertical ? 6 : 12) {
                header()

                Rectangle()
                    .fill(Color.white.opacity(0.07))
                    .frame(height: 1)

                content()

                if let statusMessage {
                    Text(statusMessage)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(compactVertical ? 1 : 2)
                }

                Spacer(minLength: 0)
            }
            .padding(.leading, 12)
            .padding(.trailing, 12)
            .padding(.vertical, compactVertical ? 8 : 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            ZStack {
                isDimmed ? Color(white: 0.05) : AuditoriumPalette.cardSurface
                if isRecording {
                    AuditoriumPalette.crimsonFillTint
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay {
            CameraCardBorderOverlay(
                presentation: presentation,
                preferences: preferences,
                isDimmed: isDimmed
            )
        }
    }
}

/// Shared adaptive camera card header (`ViewThatFits`) supporting wide single-row and narrow
/// two-row layouts while preserving #173 isolated nickname & recording duration leaves.
struct CameraCardHeader<
    BrandBadge: View,
    NicknameLabel: View,
    WideTitleBadges: View,
    NarrowTitleBadges: View,
    SecondaryBadges: View,
    AlertBadge: View,
    PrimaryAction: View,
    SecondaryControls: View,
    OverflowMenu: View
>: View {
    let presentation: CameraPresentationState
    let isDimmed: Bool
    let showSecondaryRowWhenIdle: Bool
    @ViewBuilder let brandBadge: () -> BrandBadge
    @ViewBuilder let nicknameLabel: () -> NicknameLabel
    @ViewBuilder let wideTitleBadges: () -> WideTitleBadges
    @ViewBuilder let narrowTitleBadges: () -> NarrowTitleBadges
    @ViewBuilder let secondaryBadges: () -> SecondaryBadges
    @ViewBuilder let alertBadge: () -> AlertBadge
    @ViewBuilder let primaryAction: () -> PrimaryAction
    @ViewBuilder let secondaryControls: () -> SecondaryControls
    @ViewBuilder let overflowMenu: () -> OverflowMenu

    private var rosterStatus: CameraRosterStatus { presentation.rosterStatus }
    private var isRecording: Bool { rosterStatus.recordingPhase.isConfirmedRecording }

    private var subtitleText: String {
        if isDimmed {
            return rosterStatus.role
        }
        return [rosterStatus.role, rosterStatus.modelName]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 4) {
                brandBadge()
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        nicknameLabel()
                        wideTitleBadges()
                    }
                    identityStatusRow
                }
                .frame(minWidth: 112, maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 4) {
                    alertBadge()
                    primaryAction()
                    secondaryControls()
                    overflowMenu()
                }
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .center, spacing: 4) {
                    brandBadge()
                    HStack(spacing: 5) {
                        nicknameLabel()
                        narrowTitleBadges()
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 4) {
                        alertBadge()
                        primaryAction()
                        overflowMenu()
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                }
                if isRecording || !subtitleText.isEmpty || showSecondaryRowWhenIdle {
                    HStack(alignment: .center, spacing: 5) {
                        identityStatusRow
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                        secondaryBadges()
                        secondaryControls()
                    }
                }
            }
        }
    }

    private var identityStatusRow: some View {
        HStack(spacing: 6) {
            RecordingDurationLabel(
                presentation: presentation,
                style: .compactHeaderPill(badgeColor: AuditoriumPalette.crimsonBadge)
            )
            if !subtitleText.isEmpty {
                Text(subtitleText)
                    .font(.caption2)
                    .foregroundStyle(isDimmed ? Color(white: 0.42) : .secondary)
                    .consoleTailTruncatingLabel()
                    .layoutPriority(0)
            }
        }
    }
}

/// Shared primary header action for DJI and Phone camera cards:
/// - Connected + confirmed recording/stopped: `RecordShutterButton` (honoring `isStopBlockedByCommandInFlight`)
/// - Connected + unknown state: single-line `Sync…` status pill
/// - Connecting/reconnecting: spinner + `Cancel` (`>= 44×44 pt`)
/// - Disconnected: `Connect` capsule pill (`36 pt` inner height, `>= 44×44 pt` hit target).
struct CardPrimaryAction: View {
    let cameraNickname: String
    let linkStatus: CameraLinkStatus
    let recordingPhase: CameraRecordingPhase
    let isCommandInFlight: Bool
    let isStopBlockedByCommandInFlight: Bool
    let isShutterDisabled: Bool
    var connectButtonTitle: String = "Connect"
    var isConnectDisabled: Bool = false
    let isDimmed: Bool
    let onStartRecording: () -> Void
    let onRequestStopRecording: () -> Void
    let onCancelConnect: () -> Void
    let onConnect: () -> Void

    private var isRecording: Bool { recordingPhase.isConfirmedRecording }
    private var isStopped: Bool { recordingPhase.isConfirmedStopped }

    var body: some View {
        switch linkStatus {
        case .connected:
            if isRecording || isStopped {
                RecordShutterButton(
                    isRecording: isRecording,
                    isBusy: isRecording ? isStopBlockedByCommandInFlight : isCommandInFlight,
                    isDisabled: isShutterDisabled,
                    isDimmed: isDimmed,
                    size: .compact,
                    accessibilityTitle: isRecording
                        ? "Stop recording on \(cameraNickname)"
                        : "Start recording on \(cameraNickname)"
                ) {
                    if isRecording {
                        onRequestStopRecording()
                    } else {
                        onStartRecording()
                    }
                }
            } else {
                ConsolePill(
                    text: "Sync…",
                    systemImage: "exclamationmark.triangle.fill",
                    font: .caption2.weight(.semibold),
                    foreground: .orange,
                    fill: Color.orange.opacity(0.16),
                    horizontalPadding: 8,
                    verticalPadding: 5
                )
                .layoutPriority(1)
            }

        case .connecting, .reconnecting:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Button(action: onCancelConnect) {
                    Text("Cancel")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)

        case .disconnected:
            Button(action: onConnect) {
                Label(connectButtonTitle, systemImage: "bolt.fill")
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
                    .frame(minHeight: 36)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .tint(isDimmed ? Color(red: 0.22, green: 0.38, blue: 0.56) : ConsolePalette.steelInteractive)
            .disabled(isConnectDisabled)
            .consoleAccessibleHitTarget()
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
            .hoverEffect(.highlight)
            .accessibilityLabel("Connect \(cameraNickname)")
        }
    }
}

/// Shared adaptive recording-state banner wrapping the #173 isolated `RecordingDurationLabel`
/// (`RecElapsedText` leaf) alongside an isolated trailing timecode leaf.
struct RecStateBanner<Trailing: View>: View {
    let presentation: CameraPresentationState
    let isDimmed: Bool
    var unknownColor: Color = AuditoriumPalette.amberTally
    var combineAccessibility: Bool = true
    @ViewBuilder let trailing: () -> Trailing

    private var recBadgeColor: Color {
        isDimmed ? AuditoriumPalette.crimsonBadge.opacity(0.78) : AuditoriumPalette.crimsonBadge
    }

    private var timerColor: Color {
        isDimmed ? Color(white: 0.78) : AuditoriumPalette.timerText
    }

    var body: some View {
        let content = ViewThatFits(in: .horizontal) {
            HStack(spacing: 7) {
                RecordingDurationLabel(
                    presentation: presentation,
                    style: .cardBanner(
                        isDimmed: isDimmed,
                        recBadgeColor: recBadgeColor,
                        timerColor: timerColor,
                        unknownColor: unknownColor
                    )
                )
                Spacer(minLength: 4)
                trailing()
            }
            VStack(alignment: .leading, spacing: 3) {
                RecordingDurationLabel(
                    presentation: presentation,
                    style: .cardBanner(
                        isDimmed: isDimmed,
                        recBadgeColor: recBadgeColor,
                        timerColor: timerColor,
                        unknownColor: unknownColor
                    )
                )
                trailing()
            }
        }
        if combineAccessibility {
            content.accessibilityElement(children: .combine)
        } else {
            content
        }
    }
}
