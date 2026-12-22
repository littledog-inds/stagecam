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
    @State private var markFeedback: ShowCueAddResult?
    @State private var markFeedbackTask: Task<Void, Never>?

    private var switcher: VirtualLiveSwitcherService {
        store.virtualSwitcher
    }

    var body: some View {
        VStack(spacing: 8) {
            headerBar
            if horizontalSizeClass == .compact {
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
        .background(Color(white: 0.06))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.white.opacity(0.14))
                .frame(height: 1)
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
        HStack(spacing: 8) {
            headerStatusCluster
            Spacer(minLength: 6)
            headerControlsCluster
        }
    }

    @ViewBuilder
    private var headerStatusCluster: some View {
        HStack(spacing: 6) {
            Text("DIRECTOR")
                .font(.caption2.weight(.heavy).monospaced())
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color(red: 0.72, green: 0.14, blue: 0.14), in: Capsule())

            Text("\(switcher.loggedCutCount) cuts")
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.white.opacity(0.70))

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
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private var headerControlsCluster: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                safetyLockChip
                directTapChip
                latencyStepperPill
                dissolveDurationMenu
                hudToggleButton
                exitDirectorButton
            }
        }
        .fixedSize(horizontal: true, vertical: true)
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
                Text(locked ? "SAFE LOCK" : "Safe")
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(locked ? Color.white : Color.white.opacity(0.82))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                locked ? Color(red: 0.16, green: 0.44, blue: 0.80) : Color.white.opacity(0.10),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    locked ? Color.blue.opacity(0.85) : Color.white.opacity(0.18),
                    lineWidth: 1
                )
            )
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
                Text(enabled ? "Tap Cut ON" : "Tap Cut")
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(enabled ? Color.black : Color.white.opacity(0.82))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                enabled ? Color(red: 0.90, green: 0.62, blue: 0.16) : Color.white.opacity(0.10),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    enabled ? Color.orange : Color.white.opacity(0.18),
                    lineWidth: 1
                )
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Direct tap-to-cut mode")
        .accessibilityValue(enabled ? "On" : "Off")
    }

    @ViewBuilder
    private var latencyStepperPill: some View {
        HStack(spacing: 4) {
            Button {
                switcher.adjustPreviewLatencyOffset(by: -0.05)
                triggerHaptic(.light)
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .disabled(switcher.previewLatencyOffsetSeconds <= VirtualLiveSwitcherService.previewLatencyOffsetRange.lowerBound)
            .accessibilityLabel("Decrease preview latency offset")

            Text(String(format: "-%.2fs", locale: Locale(identifier: "en_US_POSIX"), switcher.previewLatencyOffsetSeconds))
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.white.opacity(0.88))

            Button {
                switcher.adjustPreviewLatencyOffset(by: 0.05)
                triggerHaptic(.light)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .disabled(switcher.previewLatencyOffsetSeconds >= VirtualLiveSwitcherService.previewLatencyOffsetRange.upperBound)
            .accessibilityLabel("Increase preview latency offset")
        }
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.white.opacity(0.10), in: Capsule())
        .overlay(
            Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
        )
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
            Text(String(format: "Mix %.2gs", locale: Locale(identifier: "en_US_POSIX"), switcher.autoDissolveDurationSeconds))
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.10), in: Capsule())
                .overlay(
                    Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                )
        }
        .accessibilityLabel("AUTO dissolve duration")
    }

    @ViewBuilder
    private var hudToggleButton: some View {
        Button {
            onToggleHUD()
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.10), in: Capsule())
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
                .font(.caption2.weight(.bold))
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.12), in: Capsule())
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
        HStack(spacing: 6) {
            cutButton
            autoButton
            undoButton
            markButton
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
                Text("Hard")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.72))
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
                Text(String(format: "%.2gs", locale: Locale(identifier: "en_US_POSIX"), switcher.autoDissolveDurationSeconds))
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.78))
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
                    .font(.system(size: 10, weight: .bold).monospaced())
            }
            .foregroundStyle(switcher.canUndo ? .white : .white.opacity(0.38))
            .frame(minWidth: 54, minHeight: 54)
            .padding(.horizontal, 6)
            .background(Color.white.opacity(switcher.canUndo ? 0.14 : 0.06), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.white.opacity(switcher.canUndo ? 0.28 : 0.10), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(!switcher.canUndo)
        .accessibilityLabel("Undo last cut")
    }

    @ViewBuilder
    private var markButton: some View {
        let markerCount = store.activeTake?.markers.count ?? 0
        HStack(spacing: 2) {
            Button {
                triggerTypedCue(.mark)
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "bookmark.fill")
                        .font(.subheadline.weight(.bold))
                    Text(markerCount > 0 ? "MARK \(markerCount)" : "MARK")
                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .frame(minWidth: 58, minHeight: 54)
                .padding(.horizontal, 6)
                .background(Color(red: 0.20, green: 0.44, blue: 0.78), in: RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color(red: 0.40, green: 0.66, blue: 1.0), lineWidth: 1.2)
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Drop live Mark cue")

            Menu {
                ForEach(ShowCueType.allCases) { cueType in
                    Button {
                        triggerTypedCue(cueType)
                    } label: {
                        Label(cueType.displayName, systemImage: cueType.systemImage)
                    }
                }
            } label: {
                Image(systemName: "chevron.up")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 24, height: 54)
                    .background(Color(red: 0.16, green: 0.34, blue: 0.62), in: RoundedRectangle(cornerRadius: 8))
            }
            .accessibilityLabel("More typed cue markers")
        }
    }

    // MARK: - Helpers

    private func triggerTypedCue(_ cueType: ShowCueType) {
        guard let result = store.addCueMarkerWithOutcome(type: cueType) else {
            triggerHaptic(.error)
            return
        }
        triggerHaptic(result.persisted ? .light : .error)
        withAnimation(.easeInOut(duration: 0.16)) {
            markFeedback = result
        }
        markFeedbackTask?.cancel()
        markFeedbackTask = Task {
            try? await Task.sleep(for: .seconds(result.persisted ? 2.4 : 4.0))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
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

    var body: some View {
        HStack(spacing: 6) {
            Text(busTitle)
                .font(.caption2.weight(.heavy).monospaced())
                .foregroundStyle(borderTint)
                .frame(width: 34, alignment: .leading)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(sessions.enumerated()), id: \.element.cameraID) { idx, managed in
                        busButton(managed: managed, number: idx + 1)
                    }
                }
            }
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
                Text(labelText)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(isSelected ? 0.98 : 0.80))
                    .lineLimit(1)
                if isSafety {
                    Image(systemName: "shield.fill")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(isSelected ? .white.opacity(0.9) : .blue.opacity(0.85))
                }
                if isRecording {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 5, height: 5)
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 30)
            .background(
                isSelected ? activeTint : Color.white.opacity(0.10),
                in: RoundedRectangle(cornerRadius: 7)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(
                        isSelected ? borderTint : Color.white.opacity(0.16),
                        lineWidth: isSelected ? 1.5 : 1
                    )
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(busTitle) \(managed.camera.nickname)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
