import StageCamKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Broadcast-style M/E Virtual Live Switcher strip mounted below `WoodstockMosaicView` when
/// Director Mode is enabled (Issue #64).
///
/// Hard safety invariants:
/// - Exposes ZERO recording stop controls.
/// - Preserves wide-angle safety lock from `LiveDirectorService`.
/// - Toggling or closing Director Mode never interrupts active recordings.
struct VirtualLiveSwitcherView: View {
    let store: StageControllerStore
    let sessions: [ManagedCameraSession]
    let onToggleHUD: () -> Void
    let onExitDirectorMode: () -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var markFeedback: ShowCueAddResult?
    @State private var markFeedbackTask: Task<Void, Never>?

    private var switcher: VirtualLiveSwitcherService {
        store.virtualSwitcher
    }

    var body: some View {
        VStack(spacing: 8) {
            headerBar
            if horizontalSizeClass != .regular || dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 8) {
                    busRowsSection
                    actionBankSection
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    busRowsSection
                    actionBankSection
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(reduceTransparency ? ConsolePalette.opaqueHUDSurface : Color(white: 0.06))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast, defaultOpacity: 0.14))
                .frame(height: ConsolePalette.borderWidth(contrast: colorSchemeContrast))
        }
        .onAppear {
            switcher.reconcileCameras()
        }
        .onDisappear {
            markFeedbackTask?.cancel()
            markFeedbackTask = nil
            markFeedback = nil
        }
    }

    // MARK: - Header Bar

    @ViewBuilder
    private var headerBar: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 6) {
                headerStatusCluster
                headerControlsCluster
            }
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    headerStatusCluster
                    Spacer(minLength: 6)
                    HStack(spacing: 6) {
                        headerControlItems
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }

                VStack(alignment: .leading, spacing: 6) {
                    headerStatusCluster
                    headerControlsCluster
                }
            }
        }
    }

    @ViewBuilder
    private var headerStatusCluster: some View {
        HStack(spacing: 6) {
            Text("DIRECTOR")
                .font(.caption2.weight(.heavy).monospaced())
                .foregroundStyle(.white.opacity(0.92))
                .consoleSingleLinePill()
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color(red: 0.72, green: 0.14, blue: 0.14), in: Capsule())
                .layoutPriority(1)

            Text("\(switcher.loggedCutCount) cuts")
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.white.opacity(0.70))
                .consoleSingleLinePill()
                .layoutPriority(1)

            if let feedback = markFeedback {
                cueFeedbackBadge(for: feedback)
            } else if let status = switcher.lastStatusMessage {
                let isBlocked: Bool = {
                    if case .blocked = switcher.lastOutcome { return true }
                    return false
                }()
                Text(status)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(isBlocked ? Color.orange : Color.white.opacity(0.75))
                    .consoleTailTruncatingLabel()
            }
        }
    }

    @ViewBuilder
    private var headerControlsCluster: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                headerControlItems
            }
        }
        .scrollIndicators(.hidden)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var headerControlItems: some View {
        Text(switcher.directTapToCutEnabled ? "Tap pane: Cut" : "Tap pane: Preview")
            .font(.caption2.weight(.medium))
            .foregroundStyle(.white.opacity(0.62))
            .consoleSingleLinePill()
            .padding(.trailing, 2)
        safetyLockChip
        directTapChip
        latencyStepperPill
        dissolveDurationMenu
        hudToggleButton
        exitDirectorButton
    }

    @ViewBuilder
    private var safetyLockChip: some View {
        let locked = switcher.isSafetyLockEngaged
        Button {
            let ok = switcher.setSafetyLockEngaged(!locked)
            triggerHaptic(ok ? .medium : .error)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: locked ? "lock.shield.fill" : "lock.shield")
                    .font(.caption2.weight(.semibold))
                    .contentTransition(.symbolEffect(.replace))
                Text(locked ? "SAFE LOCK" : "Safe")
                    .font(.caption2.weight(.semibold))
                    .consoleSingleLinePill()
            }
            .foregroundStyle(locked ? Color.white : Color.white.opacity(0.84))
            .padding(.horizontal, 10)
            .frame(minHeight: 34)
            .background(
                locked ? ConsolePalette.steelInteractive : Color.white.opacity(0.10),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    locked ? ConsolePalette.steelHighlight : Color.white.opacity(0.18),
                    lineWidth: 1
                )
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(locked ? "Release wide safety lock" : "Engage wide safety lock")
    }

    @ViewBuilder
    private var directTapChip: some View {
        let enabled = switcher.directTapToCutEnabled
        Button {
            switcher.setDirectTapToCutEnabled(!enabled)
            triggerHaptic(.light)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: enabled ? "hand.tap.fill" : "hand.tap")
                    .font(.caption2.weight(.semibold))
                    .contentTransition(.symbolEffect(.replace))
                Text(enabled ? "Tap Cut ON" : "Tap Cut")
                    .font(.caption2.weight(.semibold))
                    .consoleSingleLinePill()
            }
            .foregroundStyle(enabled ? Color.black : Color.white.opacity(0.84))
            .padding(.horizontal, 10)
            .frame(minHeight: 34)
            .background(
                enabled ? ConsolePalette.amberWarning : Color.white.opacity(0.10),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    enabled ? ConsolePalette.amberText : Color.white.opacity(0.18),
                    lineWidth: 1
                )
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Direct tap-to-cut mode")
        .accessibilityValue(enabled ? "On" : "Off")
    }

    @ViewBuilder
    private var latencyStepperPill: some View {
        let presets: [Double] = [0.0, 0.10, 0.15, 0.20, 0.25, 0.35, 0.50, 0.75, 1.00]
        Menu {
            Button {
                switcher.adjustPreviewLatencyOffset(by: -0.05)
                triggerHaptic(.light)
            } label: {
                Label("Decrease 0.05s", systemImage: "minus.circle")
            }
            .disabled(switcher.previewLatencyOffsetSeconds <= VirtualLiveSwitcherService.previewLatencyOffsetRange.lowerBound)

            Button {
                switcher.adjustPreviewLatencyOffset(by: 0.05)
                triggerHaptic(.light)
            } label: {
                Label("Increase 0.05s", systemImage: "plus.circle")
            }
            .disabled(switcher.previewLatencyOffsetSeconds >= VirtualLiveSwitcherService.previewLatencyOffsetRange.upperBound)

            Divider()

            ForEach(presets, id: \.self) { seconds in
                Button {
                    let delta = seconds - switcher.previewLatencyOffsetSeconds
                    switcher.adjustPreviewLatencyOffset(by: delta)
                    triggerHaptic(.light)
                } label: {
                    let isSelected = abs(switcher.previewLatencyOffsetSeconds - seconds) < 0.01
                    let label = String(format: "-%.2fs offset", locale: Locale(identifier: "en_US_POSIX"), seconds)
                    if isSelected {
                        Label(label, systemImage: "checkmark")
                    } else {
                        Text(label)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(String(format: "-%.2fs", locale: Locale(identifier: "en_US_POSIX"), switcher.previewLatencyOffsetSeconds))
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .consoleSingleLinePill()
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
            }
            .foregroundStyle(.white.opacity(0.88))
            .padding(.horizontal, 10)
            .frame(minHeight: 34)
            .background(Color.white.opacity(0.10), in: Capsule())
            .overlay(
                Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Preview latency offset")
        .accessibilityValue(String(format: "-%.2f seconds", locale: Locale(identifier: "en_US_POSIX"), switcher.previewLatencyOffsetSeconds))
    }

    @ViewBuilder
    private var dissolveDurationMenu: some View {
        Menu {
            ForEach(VirtualLiveSwitcherService.dissolveDurationPresets, id: \.self) { seconds in
                Button {
                    switcher.setAutoDissolveDuration(seconds)
                } label: {
                    let isSelected = abs(switcher.autoDissolveDurationSeconds - seconds) < 0.01
                    let label = String(format: "%.2gs Dissolve", locale: Locale(identifier: "en_US_POSIX"), seconds)
                    if isSelected {
                        Label(label, systemImage: "checkmark")
                    } else {
                        Text(label)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(String(format: "Mix %.2gs", locale: Locale(identifier: "en_US_POSIX"), switcher.autoDissolveDurationSeconds))
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .consoleSingleLinePill()
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
            }
            .foregroundStyle(.white.opacity(0.88))
            .padding(.horizontal, 10)
            .frame(minHeight: 34)
            .background(Color.white.opacity(0.10), in: Capsule())
            .overlay(
                Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("AUTO dissolve duration")
    }

    @ViewBuilder
    private var hudToggleButton: some View {
        Button {
            onToggleHUD()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "slider.horizontal.3")
                    .font(.caption2.weight(.semibold))
                Text("HUD")
                    .font(.caption2.weight(.semibold))
                    .consoleSingleLinePill()
            }
            .foregroundStyle(.white.opacity(0.88))
            .padding(.horizontal, 10)
            .frame(minHeight: 34)
            .background(Color.white.opacity(0.10), in: Capsule())
            .overlay(
                Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Toggle Woodstock HUD")
    }

    @ViewBuilder
    private var exitDirectorButton: some View {
        Button {
            onExitDirectorMode()
        } label: {
            Image(systemName: "xmark")
                .font(.caption.weight(.bold))
                .foregroundStyle(.white.opacity(0.88))
                .frame(minWidth: 34, minHeight: 34)
                .background(Color.white.opacity(0.12), in: Capsule())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Close Director Mode")
    }

    @ViewBuilder
    private func cueFeedbackBadge(for result: ShowCueAddResult) -> some View {
        HStack(spacing: 4) {
            Image(systemName: result.persisted ? result.marker.effectiveCueType.systemImage : "exclamationmark.triangle.fill")
                .font(.caption2)
            Text(result.persisted ? "\(result.marker.label) \(result.marker.formattedTimeSummary)" : "Cue save failed")
                .font(.caption2.monospacedDigit().weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(result.persisted ? Color(red: 0.50, green: 0.78, blue: 1.0) : Color.orange)
    }

    // MARK: - M/E Program & Preview Camera Bus Rows

    @ViewBuilder
    private var busRowsSection: some View {
        VStack(spacing: 6) {
            SwitcherBusRowView(
                busTitle: "PGM",
                activeTint: Color(red: 0.78, green: 0.14, blue: 0.14),
                borderTint: Color(red: 0.94, green: 0.24, blue: 0.24),
                sessions: sessions,
                selectedCameraID: switcher.programCameraID,
                safetyWideCameraID: switcher.safetyWideCameraID,
                onSelect: { cameraID in
                    let outcome = switcher.cutDirectly(to: cameraID, transitionStyle: .cut, reason: "PGM bus cut")
                    handleOutcomeHaptic(outcome)
                }
            )
            SwitcherBusRowView(
                busTitle: "PVW",
                activeTint: Color(red: 0.12, green: 0.56, blue: 0.26),
                borderTint: Color(red: 0.22, green: 0.80, blue: 0.40),
                sessions: sessions,
                selectedCameraID: switcher.previewCameraID,
                safetyWideCameraID: switcher.safetyWideCameraID,
                onSelect: { cameraID in
                    let outcome = switcher.selectPreview(cameraID)
                    handleOutcomeHaptic(outcome)
                }
            )
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Transition & Cue Action Bank

    @ViewBuilder
    private var actionBankSection: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                cutButton
                autoButton
                undoButton
                markButton
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    cutButton
                    autoButton
                    undoButton
                    markButton
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var cutButton: some View {
        let canCut = switcher.previewCameraID != nil && switcher.previewCameraID != switcher.programCameraID
        Button {
            let outcome = switcher.performCut()
            handleOutcomeHaptic(outcome)
        } label: {
            VStack(spacing: 2) {
                Text("CUT")
                    .font(.subheadline.weight(.heavy).monospaced())
                    .consoleSingleLinePill()
                Text("Hard")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.72))
                    .consoleSingleLinePill()
            }
            .foregroundStyle(.white)
            .frame(minWidth: 64, minHeight: 54)
            .padding(.horizontal, 8)
            .background(
                canCut ? Color(red: 0.80, green: 0.14, blue: 0.14) : Color.white.opacity(0.10),
                in: RoundedRectangle(cornerRadius: 10)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(canCut ? Color(red: 1.0, green: 0.34, blue: 0.34) : Color.white.opacity(0.16), lineWidth: 1.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canCut)
        .accessibilityLabel("Cut Preview to Program")
    }

    @ViewBuilder
    private var autoButton: some View {
        let canAuto = switcher.previewCameraID != nil && switcher.previewCameraID != switcher.programCameraID
        Button {
            let outcome = switcher.performAuto()
            handleOutcomeHaptic(outcome)
        } label: {
            VStack(spacing: 2) {
                Text("AUTO")
                    .font(.subheadline.weight(.heavy).monospaced())
                    .consoleSingleLinePill()
                Text(String(format: "%.2gs", locale: Locale(identifier: "en_US_POSIX"), switcher.autoDissolveDurationSeconds))
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.78))
                    .consoleSingleLinePill()
            }
            .foregroundStyle(.white)
            .frame(minWidth: 64, minHeight: 54)
            .padding(.horizontal, 8)
            .background(
                canAuto ? Color(red: 0.78, green: 0.44, blue: 0.10) : Color.white.opacity(0.10),
                in: RoundedRectangle(cornerRadius: 10)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(canAuto ? Color.orange : Color.white.opacity(0.16), lineWidth: 1.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canAuto)
        .accessibilityLabel("Auto dissolve Preview to Program")
    }

    @ViewBuilder
    private var undoButton: some View {
        Button {
            let outcome = switcher.undoLastCut()
            handleOutcomeHaptic(outcome)
        } label: {
            VStack(spacing: 2) {
                Image(systemName: "arrow.uturn.backward")
                    .font(.subheadline.weight(.bold))
                Text("UNDO")
                    .font(.caption2.weight(.bold).monospaced())
                    .consoleSingleLinePill()
            }
            .foregroundStyle(switcher.canUndo ? .white : .white.opacity(0.38))
            .frame(minWidth: 54, minHeight: 54)
            .padding(.horizontal, 6)
            .background(Color.white.opacity(switcher.canUndo ? 0.14 : 0.06), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.white.opacity(switcher.canUndo ? 0.28 : 0.10), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!switcher.canUndo)
        .accessibilityLabel("Undo last cut")
    }

    @ViewBuilder
    private var markButton: some View {
        let markerCount = store.activeTake?.markers.count ?? 0
        HStack(spacing: 2) {
            Menu {
                ForEach(ShowCueType.allCases) { cueType in
                    Button {
                        triggerTypedCue(cueType)
                    } label: {
                        Label(cueType.displayName, systemImage: cueType.systemImage)
                    }
                }
            } label: {
                VStack(spacing: 2) {
                    HStack(spacing: 3) {
                        Image(systemName: "bookmark.fill")
                            .font(.subheadline.weight(.bold))
                        Image(systemName: "chevron.up")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    Text(markerCount > 0 ? "MARK \(markerCount)" : "MARK")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .contentTransition(.numericText(value: Double(markerCount)))
                        .consoleSingleLinePill()
                }
                .foregroundStyle(.white)
                .frame(minWidth: 68, minHeight: 54)
                .padding(.horizontal, 8)
                .background(ConsolePalette.steelInteractive, in: RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(ConsolePalette.steelHighlight, lineWidth: 1.2)
                )
                .contentShape(Rectangle())
            } primaryAction: {
                triggerTypedCue(.mark)
            }
            .accessibilityLabel("Drop live Mark cue; press and hold for typed cues")
        }
    }

    // MARK: - Helpers

    private func triggerTypedCue(_ cueType: ShowCueType) {
        guard let result = store.addCueMarkerWithOutcome(type: cueType) else {
            triggerHaptic(.error)
            return
        }
        triggerHaptic(result.persisted ? .light : .error)
        ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.16)) {
            markFeedback = result
        }
        markFeedbackTask?.cancel()
        markFeedbackTask = Task {
            try? await Task.sleep(for: .seconds(result.persisted ? 2.4 : 4.0))
            guard !Task.isCancelled else { return }
            ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeOut(duration: 0.2)) {
                markFeedback = nil
            }
        }
    }

    private enum HapticStyle { case light, medium, error }

    private func handleOutcomeHaptic(_ outcome: VirtualSwitcherActionOutcome) {
        switch outcome {
        case .switched(_, let persisted):
            triggerHaptic(persisted ? .medium : .light)
        case .previewSelected, .undone, .alreadyOnProgram:
            triggerHaptic(.light)
        case .nothingToUndo, .blocked:
            triggerHaptic(.error)
        }
    }

    private func triggerHaptic(_ style: HapticStyle) {
        #if canImport(UIKit)
        switch style {
        case .light:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .medium:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case .error:
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        }
        #endif
    }
}

/// One horizontal M/E camera bus row (`PGM` red or `PVW` green).
private struct SwitcherBusRowView: View {
    let busTitle: String
    let activeTint: Color
    let borderTint: Color
    let sessions: [ManagedCameraSession]
    let selectedCameraID: UUID?
    let safetyWideCameraID: UUID?
    let onSelect: (UUID) -> Void

    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        HStack(spacing: 6) {
            Text(busTitle)
                .font(.caption2.weight(.heavy).monospaced())
                .foregroundStyle(borderTint)
                .consoleSingleLinePill()
                .frame(minWidth: 34, alignment: .leading)

            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(Array(sessions.enumerated()), id: \.element.cameraID) { idx, managed in
                        busButton(managed: managed, number: idx + 1)
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
    }

    @ViewBuilder
    private func busButton(managed: ManagedCameraSession, number: Int) -> some View {
        let isSelected = managed.cameraID == selectedCameraID
        let isSafety = managed.cameraID == safetyWideCameraID
        let isRecording = managed.telemetry.recording.isConfirmedRecording
        let labelText = managed.camera.role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? managed.camera.nickname
            : managed.camera.role

        Button {
            onSelect(managed.cameraID)
        } label: {
            HStack(spacing: 5) {
                Text("\(number)")
                    .font(.caption2.monospacedDigit().weight(.heavy))
                    .foregroundStyle(isSelected ? .white : .white.opacity(0.65))
                    .consoleSingleLinePill()
                Text(labelText)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(isSelected ? 0.98 : 0.80))
                    .consoleTailTruncatingLabel()
                if isSafety {
                    Image(systemName: "shield.fill")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(isSelected ? .white.opacity(0.9) : .blue.opacity(0.85))
                }
                if isRecording {
                    if differentiateWithoutColor {
                        Image(systemName: "record.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.red)
                    } else {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 5, height: 5)
                    }
                }
            }
            .padding(.horizontal, 12)
            .frame(minWidth: 56, minHeight: 44)
            .background(
                isSelected ? activeTint : Color.white.opacity(0.10),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(
                        isSelected ? borderTint : ConsolePalette.hudBorder(reduceTransparency: false, contrast: colorSchemeContrast),
                        lineWidth: isSelected ? max(1.5, ConsolePalette.borderWidth(contrast: colorSchemeContrast)) : ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(busTitle) \(managed.camera.nickname)\(isRecording ? ", recording" : "")\(isSafety ? ", safety wide" : "")")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
