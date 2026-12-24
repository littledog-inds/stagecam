import StageCamKit
import SwiftUI

/// Capability-gated **Shot Recall Presets** section embedded in `CameraInspectorView`.
///
/// Supports saving (from live pose or manual framing), recalling with one tap, renaming,
/// reordering (up/down), and deleting up to 5 named shots per camera. Gimbal framing controls
/// are hidden completely on non-gimbal cameras.
struct ShotRecallInspectorSection: View {
    let store: StageControllerStore
    let session: DJIStationSession
    let onStatusNote: (String?) -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var editorDraft: ShotRecallEditorContext?
    @State private var renamingPreset: ShotRecallPreset?
    @State private var renameText = ""
    @State private var captureNotice: String?

    private var capability: ShotRecallCapability { session.shotRecallCapability }
    private var presets: [ShotRecallPreset] { store.shotPresets(for: session.cameraID) }
    private var isConnected: Bool { session.linkStatus.isConnected }
    private var isBusy: Bool {
        session.isCommandInFlight
            || session.isControlCommandInFlight
            || session.isZoomCommandInFlight
            || session.isTestingCapabilities
            || session.pendingShotPresetID != nil
    }
    private var canAddMore: Bool {
        presets.count < ShotRecallPreset.maxPresetsPerCamera
    }

    var body: some View {
        Section {
            if presets.isEmpty {
                emptyStateRow
            } else {
                numberedPresetButtons
            }

            actionButtonsRow

            if let captureNotice {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                    Text(captureNotice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }

            if let result = session.lastShotRecallResult {
                recallResultBanner(result)
            }
        } header: {
            HStack {
                Text("Shot Recall Presets")
                Spacer()
                Text("\(presets.count)/\(ShotRecallPreset.maxPresetsPerCamera)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        } footer: {
            Text(footerText)
        }
        .sheet(item: $editorDraft) { context in
            ShotRecallPresetEditorSheet(
                store: store,
                session: session,
                initialPreset: context.preset,
                isEditingExisting: context.isEditingExisting
            ) { savedName in
                onStatusNote("Saved shot \(savedName)")
            }
        }
        .alert(
            "Rename Shot Preset",
            isPresented: Binding(
                get: { renamingPreset != nil },
                set: { if !$0 { renamingPreset = nil } }
            )
        ) {
            TextField("Shot Name", text: $renameText)
            Button("Save") {
                if let target = renamingPreset {
                    if store.renameShotPreset(target.id, to: renameText, for: session.cameraID) {
                        onStatusNote("Renamed shot to \(ShotRecallPreset.sanitizeName(renameText))")
                    }
                }
                renamingPreset = nil
            }
            Button("Cancel", role: .cancel) {
                renamingPreset = nil
            }
        } message: {
            Text("Enter a short stage cue name (e.g. Wide, Lead Vocal, Keys, Audience).")
        }
    }

    @ViewBuilder
    private var emptyStateRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("No shot presets saved yet.")
                .font(.subheadline.weight(.medium))
            Text(
                capability.supportsGimbalFraming
                    ? "Frame the camera and tap Save Current to store 3–5 numbered shots for one-tap recall."
                    : "Save optical lens or zoom stops for one-tap recall."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var numberedPresetButtons: some View {
        let columns = dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible())]
            : [GridItem(.flexible()), GridItem(.flexible())]
        LazyVGrid(columns: columns, spacing: 8) {
            ForEach(Array(presets.enumerated()), id: \.element.id) { index, preset in
                shotRecallButton(slotNumber: index + 1, index: index, preset: preset)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func shotRecallButton(slotNumber: Int, index: Int, preset: ShotRecallPreset) -> some View {
        let isActive = session.activeShotPresetID == preset.id
        let isPending = session.pendingShotPresetID == preset.id

        HStack(spacing: 0) {
            Button {
                Task {
                    let result = await store.recallShotPreset(preset.id, for: session.cameraID)
                    onStatusNote(result.isSuccess ? result.summaryMessage : nil)
                }
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text("\(slotNumber)")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .consoleSingleLinePill()
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(
                                isActive ? Color.white.opacity(0.24) : Color.white.opacity(0.12),
                                in: Capsule()
                            )
                        Text(preset.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .consoleTailTruncatingLabel()
                        Spacer(minLength: 2)
                        if isPending {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                        } else if isActive {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.white)
                        }
                    }
                    Text(preset.summary(lensProfile: session.opticalLensProfile))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(isActive ? Color.white.opacity(0.88) : Color.secondary)
                        .consoleTailTruncatingLabel()
                }
                .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                .padding(.leading, 10)
                .padding(.trailing, 4)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!isConnected || isBusy || session.isInPlaybackMode || session.isPlaybackExitUncertain)
            .accessibilityLabel("Shot \(slotNumber): \(preset.name)")
            .accessibilityHint(preset.summary(lensProfile: session.opticalLensProfile))
            .accessibilityAddTraits(isActive ? .isSelected : [])

            Menu {
                shotManageMenuItems(index: index, preset: preset)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isActive ? Color.white.opacity(0.90) : .secondary)
                    .frame(minWidth: 44, minHeight: 50)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Manage shot \(preset.name)")
        }
        .background(
            isActive ? ConsolePalette.steelInteractive : ConsolePalette.elevatedSurface,
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isActive ? ConsolePalette.steelHighlight.opacity(0.65) : ConsolePalette.hairline,
                    lineWidth: 1
                )
        )
        .contextMenu {
            shotManageMenuItems(index: index, preset: preset)
        }
    }

    @ViewBuilder
    private func shotManageMenuItems(index: Int, preset: ShotRecallPreset) -> some View {
        Button {
            renameText = preset.name
            renamingPreset = preset
        } label: {
            Label("Rename", systemImage: "pencil")
        }
        Button {
            editorDraft = ShotRecallEditorContext(
                preset: preset,
                isEditingExisting: true
            )
        } label: {
            Label("Edit Framing", systemImage: "slider.horizontal.3")
        }
        if index > 0 {
            Button {
                _ = store.moveShotPreset(preset.id, offset: -1, for: session.cameraID)
            } label: {
                Label("Move Earlier", systemImage: "chevron.up")
            }
        }
        if index < presets.count - 1 {
            Button {
                _ = store.moveShotPreset(preset.id, offset: 1, for: session.cameraID)
            } label: {
                Label("Move Later", systemImage: "chevron.down")
            }
        }
        Divider()
        Button(role: .destructive) {
            _ = store.deleteShotPreset(preset.id, for: session.cameraID)
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    @ViewBuilder
    private var actionButtonsRow: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))
        layout {
            Button {
                let suggested = nextSuggestedName()
                if let draft = session.captureCurrentShotPreset(name: suggested) {
                    captureNotice = nil
                    editorDraft = ShotRecallEditorContext(preset: draft, isEditingExisting: false)
                } else {
                    captureNotice = capability.supportsGimbalFraming
                        ? "Waiting for fresh gimbal pose telemetry from \(session.camera.nickname) before saving current framing."
                        : "Waiting for live lens or zoom telemetry from \(session.camera.nickname)."
                }
            } label: {
                Label("Save Current", systemImage: "camera.viewfinder")
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue.opacity(0.85))
            .disabled(!isConnected || !canAddMore)

            Button {
                let suggested = nextSuggestedName()
                let draft = makeBlankDraft(name: suggested)
                editorDraft = ShotRecallEditorContext(preset: draft, isEditingExisting: false)
            } label: {
                Label("Add Preset", systemImage: "plus")
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .disabled(!canAddMore)
        }
    }

    @ViewBuilder
    private func recallResultBanner(_ result: ShotRecallResult) -> some View {
        HStack(spacing: 8) {
            Image(systemName: result.isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(result.isSuccess ? .green : .orange)
                .font(.caption)
            Text(result.summaryMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
        }
    }

    private var footerText: String {
        if capability.supportsGimbalFraming {
            return "Shot Recall executes serially through the live-safe gimbal/lens gate and never interrupts active recording."
        }
        return capability.summaryReason
    }

    private func nextSuggestedName() -> String {
        let existing = Set(presets.map { $0.name.lowercased() })
        for suggestion in ShotRecallPreset.suggestedNames where !existing.contains(suggestion.lowercased()) {
            return suggestion
        }
        return "Shot \(presets.count + 1)"
    }

    private func makeBlankDraft(name: String) -> ShotRecallPreset {
        ShotRecallPreset(
            name: name,
            gimbalFraming: capability.supportsGimbalFraming ? ShotRecallGimbalFraming(yawDeg: 0, pitchDeg: 0) : nil,
            opticalLensID: capability.supportsOpticalLens ? session.opticalLensProfile.lenses.first?.id : nil,
            zoomFactor: capability.supportsDigitalZoom ? 1.0 : nil,
            transitionDurationSeconds: ShotRecallPreset.defaultTransitionDurationSeconds
        )
    }
}

private struct ShotRecallEditorContext: Identifiable {
    let id = UUID()
    let preset: ShotRecallPreset
    let isEditingExisting: Bool
}

/// Modal sheet for creating or editing one `ShotRecallPreset` with strict per-model capability
/// gating (gimbal framing controls are hidden completely on non-gimbal cameras).
struct ShotRecallPresetEditorSheet: View {
    let store: StageControllerStore
    let session: DJIStationSession
    let initialPreset: ShotRecallPreset
    let isEditingExisting: Bool
    let onSaved: (String) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var includeGimbal: Bool
    @State private var useRecenterCommand: Bool
    @State private var yawDeg: Double
    @State private var pitchDeg: Double
    @State private var capturedNativePitchDeg: Double?
    @State private var selectedOpticalLensID: String?
    @State private var includeZoom: Bool
    @State private var zoomFactor: Double
    @State private var transitionDurationSeconds: Double
    @State private var validationMessage: String?

    private var capability: ShotRecallCapability { session.shotRecallCapability }
    private var lensProfile: OpticalLensProfile { session.opticalLensProfile }
    private var availableZoomStops: [Double] {
        let stops = lensProfile.zoomStops.filter { $0 >= 1.0 }
        return stops.isEmpty ? [1.0] : stops
    }

    init(
        store: StageControllerStore,
        session: DJIStationSession,
        initialPreset: ShotRecallPreset,
        isEditingExisting: Bool,
        onSaved: @escaping (String) -> Void
    ) {
        self.store = store
        self.session = session
        self.initialPreset = initialPreset
        self.isEditingExisting = isEditingExisting
        self.onSaved = onSaved

        let cap = session.shotRecallCapability
        _name = State(initialValue: initialPreset.name)
        _includeGimbal = State(initialValue: cap.supportsGimbalFraming && initialPreset.gimbalFraming != nil)
        _useRecenterCommand = State(initialValue: initialPreset.gimbalFraming?.useRecenterCommand ?? false)
        _yawDeg = State(initialValue: initialPreset.gimbalFraming?.yawDeg ?? 0)
        _pitchDeg = State(initialValue: initialPreset.gimbalFraming?.pitchDeg ?? 0)
        _capturedNativePitchDeg = State(initialValue: initialPreset.gimbalFraming?.nativePitchDeg)
        _selectedOpticalLensID = State(initialValue: cap.supportsOpticalLens ? initialPreset.opticalLensID : nil)
        _includeZoom = State(initialValue: cap.supportsDigitalZoom && initialPreset.zoomFactor != nil)
        _zoomFactor = State(initialValue: initialPreset.zoomFactor ?? 1.0)
        _transitionDurationSeconds = State(initialValue: initialPreset.transitionDurationSeconds)
    }

    var body: some View {
        NavigationStack {
            Form {
                nameSection

                if capability.supportsGimbalFraming {
                    gimbalSection
                }

                if capability.supportsOpticalLens || capability.supportsDigitalZoom {
                    lensAndZoomSection
                }

                if let validationMessage {
                    Section {
                        Label(validationMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .consoleFormStyle()
            .navigationTitle(isEditingExisting ? "Edit Shot Preset" : "New Shot Preset")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { savePreset() }
                        .fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var nameSection: some View {
        Section("Shot Name") {
            TextField("e.g. Wide, Lead Vocal, Keys, Audience", text: $name)
                .autocorrectionDisabled()
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ShotRecallPreset.suggestedNames, id: \.self) { suggestion in
                        Button {
                            name = suggestion
                        } label: {
                            Text(suggestion)
                                .font(.caption.weight(.semibold))
                                .consoleSingleLinePill()
                                .frame(minWidth: 44, minHeight: 44)
                                .padding(.horizontal, 6)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var gimbalSection: some View {
        Section {
            Toggle("Recall Gimbal Position", isOn: $includeGimbal)

            if includeGimbal {
                Toggle("Use Hardware Recenter (Home)", isOn: $useRecenterCommand)

                if !useRecenterCommand {
                    if session.linkStatus.isConnected {
                        Button {
                            captureLivePose()
                        } label: {
                            Label("Capture Live Gimbal Angle", systemImage: "scope")
                        }
                    }

                    HStack {
                        Text("Pan (Yaw)")
                        Spacer()
                        Text(String(format: "%.1f°", locale: Locale(identifier: "en_US_POSIX"), yawDeg))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Stepper(
                            "",
                            value: $yawDeg,
                            in: session.gimbalPanRange,
                            step: 5
                        )
                        .labelsHidden()
                    }

                    HStack {
                        Text("Tilt (Pitch)")
                        Spacer()
                        Text(String(format: "%.1f°", locale: Locale(identifier: "en_US_POSIX"), pitchDeg))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Stepper(
                            "",
                            value: Binding(
                                get: { pitchDeg },
                                set: { newValue in
                                    pitchDeg = newValue
                                    // Manual tilt edits compute native pitch dynamically from live attitude.
                                    capturedNativePitchDeg = nil
                                }
                            ),
                            in: ShotRecallGimbalFraming.tiltMinDeg...ShotRecallGimbalFraming.tiltMaxDeg,
                            step: 5
                        )
                        .labelsHidden()
                    }

                    HStack {
                        Text("Move Duration")
                        Spacer()
                        Text(String(format: "%.1fs", locale: Locale(identifier: "en_US_POSIX"), transitionDurationSeconds))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Stepper(
                            "",
                            value: $transitionDurationSeconds,
                            in: ShotRecallPreset.minTransitionDurationSeconds...ShotRecallPreset.maxTransitionDurationSeconds,
                            step: 0.2
                        )
                        .labelsHidden()
                    }
                }
            }
        } header: {
            Text("Gimbal Framing")
        } footer: {
            if includeGimbal && !useRecenterCommand && capturedNativePitchDeg != nil {
                Text("Locked to live camera native pitch telemetry for exact motor recall.")
            }
        }
    }

    @ViewBuilder
    private var lensAndZoomSection: some View {
        Section("Optical Lens & Zoom") {
            if capability.supportsOpticalLens {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Optical Lens")
                        .font(.subheadline)
                    HStack(spacing: 6) {
                        lensChoiceButton(title: "Keep", selected: selectedOpticalLensID == nil) {
                            selectedOpticalLensID = nil
                        }
                        ForEach(lensProfile.lenses) { lens in
                            lensChoiceButton(
                                title: lens.displayLabel,
                                selected: selectedOpticalLensID == lens.id
                            ) {
                                selectedOpticalLensID = lens.id
                                zoomFactor = lens.zoomFactor
                            }
                        }
                    }
                }
            }

            if capability.supportsDigitalZoom {
                Toggle(
                    "Set Zoom Stop",
                    isOn: Binding(
                        get: { includeZoom },
                        set: { enabled in
                            includeZoom = enabled
                            if enabled,
                               let lensID = selectedOpticalLensID,
                               let matched = lensProfile.lenses.first(where: { $0.id == lensID }),
                               zoomFactor < matched.zoomFactor
                            {
                                zoomFactor = matched.zoomFactor
                            }
                        }
                    )
                )
                if includeZoom {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(availableZoomStops, id: \.self) { stop in
                                let selected = abs(zoomFactor - stop) < 0.05
                                Button {
                                    zoomFactor = stop
                                    if capability.supportsOpticalLens,
                                       let matched = lensProfile.activeLens(forZoomFactor: stop)
                                    {
                                        selectedOpticalLensID = matched.id
                                    }
                                } label: {
                                    Text(OpticalLens.formatZoomLabel(stop))
                                        .font(.caption.weight(selected ? .bold : .semibold).monospacedDigit())
                                        .consoleSingleLinePill()
                                        .frame(minWidth: 44, minHeight: 44)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(selected ? .blue : Color(white: 0.2))
                            }
                        }
                    }
                }
            }
        }
    }

    private func lensChoiceButton(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(selected ? .bold : .medium))
                .consoleSingleLinePill()
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .tint(selected ? Color.blue.opacity(0.85) : Color(white: 0.2))
    }

    private func captureLivePose() {
        guard let live = session.currentGimbalFramingSnapshot else {
            validationMessage = "Waiting for live gimbal attitude telemetry from \(session.camera.nickname)."
            return
        }
        yawDeg = live.yawDeg
        pitchDeg = live.pitchDeg
        capturedNativePitchDeg = live.nativePitchDeg
        useRecenterCommand = false
        validationMessage = nil
    }

    private func savePreset() {
        let framing: ShotRecallGimbalFraming?
        if capability.supportsGimbalFraming && includeGimbal {
            let panRange = session.gimbalPanRange
            let clampedYaw = min(max(yawDeg, panRange.lowerBound), panRange.upperBound)
            framing = useRecenterCommand
                ? .recenter
                : ShotRecallGimbalFraming(
                    yawDeg: clampedYaw,
                    pitchDeg: pitchDeg,
                    nativePitchDeg: capturedNativePitchDeg,
                    useRecenterCommand: false
                )
        } else {
            framing = nil
        }

        let resolvedOpticalLensID = capability.supportsOpticalLens ? selectedOpticalLensID : nil
        let resolvedZoomFactor: Double?
        if capability.supportsDigitalZoom && includeZoom {
            if let lensID = resolvedOpticalLensID,
               let matchedLens = lensProfile.lenses.first(where: { $0.id == lensID })
            {
                resolvedZoomFactor = max(matchedLens.zoomFactor, zoomFactor)
            } else {
                resolvedZoomFactor = zoomFactor
            }
        } else {
            resolvedZoomFactor = nil
        }

        let candidate = ShotRecallPreset(
            id: initialPreset.id,
            name: name,
            gimbalFraming: framing,
            opticalLensID: resolvedOpticalLensID,
            zoomFactor: resolvedZoomFactor,
            transitionDurationSeconds: transitionDurationSeconds
        )

        if store.saveShotPreset(candidate, for: session.cameraID) {
            onSaved(candidate.name)
            dismiss()
        } else {
            validationMessage = store.lastError ?? "Could not save shot preset."
        }
    }
}

/// Compact numbered Shot Recall HUD strip for `WoodstockMosaicView`.
///
/// Renders numbered shot pills (`1: Wide`, `2: Lead Vocal`, …) for the focused or soloed
/// shot-capable camera so operators can jump framings with one tap during live monitoring.
/// Hides completely when no visible camera has saved shot presets.
struct WoodstockShotRecallHUDStrip: View {
    let store: StageControllerStore
    let shownSessions: [ManagedCameraSession]
    let soloCameraID: UUID?
    @Binding var selectedCameraID: UUID?
    let onInteraction: () -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var candidateSessions: [ManagedCameraSession] {
        shownSessions.filter { managed in
            managed.shotRecallCapability.isSupported
                && !store.shotPresets(for: managed.cameraID).isEmpty
        }
    }

    private var focusedSession: ManagedCameraSession? {
        let candidates = candidateSessions
        if let soloCameraID, let soloMatch = candidates.first(where: { $0.cameraID == soloCameraID }) {
            return soloMatch
        }
        if let selectedCameraID, let selectedMatch = candidates.first(where: { $0.cameraID == selectedCameraID }) {
            return selectedMatch
        }
        return candidates.first
    }

    var body: some View {
        if let target = focusedSession {
            let presets = store.shotPresets(for: target.cameraID)
            VStack(spacing: 6) {
                if let result = target.lastShotRecallResult, !result.isSuccess {
                    errorPill(result.summaryMessage)
                }
                stripRow(target: target, presets: presets)
            }
            .padding(.horizontal, 16)
        }
    }

    @ViewBuilder
    private func errorPill(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.white)
                .lineLimit(2)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.black.opacity(0.84), in: Capsule())
        .overlay(
            Capsule().strokeBorder(Color.orange.opacity(0.55), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func stripRow(target: ManagedCameraSession, presets: [ShotRecallPreset]) -> some View {
        let candidates = candidateSessions
        let canRecall = isRecallInteractive(for: target)

        HStack(spacing: 8) {
            if candidates.count > 1 && soloCameraID == nil {
                Menu {
                    ForEach(candidates, id: \.cameraID) { candidate in
                        Button {
                            selectedCameraID = candidate.cameraID
                            onInteraction()
                        } label: {
                            if candidate.cameraID == target.cameraID {
                                Label(candidate.camera.nickname, systemImage: "checkmark")
                            } else {
                                Text(candidate.camera.nickname)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: target.shotRecallCapability.isGimbalCapable ? "video.bubble" : "camera.aperture")
                            .font(.caption2)
                        Text(target.camera.nickname)
                            .font(.caption2.weight(.semibold))
                            .consoleTailTruncatingLabel()
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Select camera for shot presets, current \(target.camera.nickname)")
            } else {
                HStack(spacing: 4) {
                    Image(systemName: target.shotRecallCapability.isGimbalCapable ? "scope" : "camera.aperture")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.75))
                    Text(target.camera.nickname)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.88))
                        .consoleTailTruncatingLabel()
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(presets.enumerated()), id: \.element.id) { index, preset in
                        hudPresetPill(
                            slotNumber: index + 1,
                            preset: preset,
                            target: target,
                            canRecall: canRecall
                        )
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(ConsolePalette.hudSurface(reduceTransparency: reduceTransparency), in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast),
                lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
            )
        )
    }

    @ViewBuilder
    private func hudPresetPill(
        slotNumber: Int,
        preset: ShotRecallPreset,
        target: ManagedCameraSession,
        canRecall: Bool
    ) -> some View {
        let isActive = target.activeShotPresetID == preset.id
        let isPending = target.pendingShotPresetID == preset.id

        Button {
            Task { _ = await store.recallShotPreset(preset.id, for: target.cameraID) }
            onInteraction()
        } label: {
            HStack(spacing: 4) {
                if isPending {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                }
                Text("\(slotNumber): \(preset.name)")
                    .font(.caption.weight(isActive ? .bold : .semibold).monospacedDigit())
                    .consoleSingleLinePill()
            }
            .foregroundStyle(canRecall ? Color.white : Color.white.opacity(0.45))
            .padding(.horizontal, 11)
            .frame(minHeight: 36)
            .background(
                isActive ? ConsolePalette.steelInteractive : Color.white.opacity(canRecall ? 0.14 : 0.06),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    Color.white.opacity(isActive ? 0.30 : 0.10),
                    lineWidth: isActive ? 1 : 0.8
                )
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canRecall)
        .accessibilityLabel("\(target.camera.nickname) shot \(slotNumber): \(preset.name)")
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private func isRecallInteractive(for target: ManagedCameraSession) -> Bool {
        guard target.linkStatus.isConnected,
              !target.isCommandInFlight,
              !target.isTestingCapabilities,
              target.pendingShotPresetID == nil
        else { return false }

        switch target {
        case .dji(let session):
            return !session.isInPlaybackMode
                && !session.isPlaybackExitUncertain
                && !session.isControlCommandInFlight
                && !session.isZoomCommandInFlight
        case .phone(let session):
            return session.telemetry.recording.isConfirmedStopped
        }
    }
}

/// Lens-only Shot Recall Preset management sheet for multi-lens iPhone Camera Nodes.
///
/// Gimbal framing controls are intentionally omitted because phones have no motorized gimbal.
/// Presets persist per camera inside `show-kit.json` and appear in `WoodstockShotRecallHUDStrip`.
struct PhoneShotRecallSheet: View {
    let store: StageControllerStore
    let session: PhoneCameraSession
    @Environment(\.dismiss) private var dismiss

    @State private var editingPreset: ShotRecallPreset?
    @State private var draftName = ""
    @State private var draftLensID = ""
    @State private var showingEditor = false
    @State private var validationMessage: String?

    private var presets: [ShotRecallPreset] { store.shotPresets(for: session.cameraID) }
    private var canAddMore: Bool { presets.count < ShotRecallPreset.maxPresetsPerCamera }
    private var isStopped: Bool { session.telemetry.recording.isConfirmedStopped }
    private var canRecall: Bool {
        session.linkStatus.isConnected
            && isStopped
            && !session.isCommandInFlight
            && !session.isTestingCapabilities
            && session.pendingShotPresetID == nil
    }

    private var lensChoices: [(id: String, label: String)] {
        if !session.availableLenses.isEmpty {
            return session.availableLenses.map { desc in
                (
                    id: OpticalLens.defaultID(forZoomFactor: desc.zoomFactor),
                    label: "\(desc.displayLabel) \(desc.lens.displayName)"
                )
            }
        }
        return [
            (id: "ultrawide-0.5x", label: "0.5x Ultra Wide"),
            (id: "wide-1x", label: "1x Wide"),
            (id: "tele-3x", label: "3x Telephoto"),
            (id: "tele-5x", label: "5x Super Telephoto"),
        ]
    }

    var body: some View {
        NavigationStack {
            Form {
                statusSection
                presetsSection
                actionsSection
            }
            .consoleFormStyle(dimmed: store.isAuditoriumDimActive)
            .navigationTitle("\(session.camera.nickname) Shots")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $showingEditor) {
                phonePresetEditorSheet
            }
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var statusSection: some View {
        Section {
            HStack {
                Text(session.camera.modelName)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(session.activeLens?.displayName ?? "Lens unknown")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !isStopped && session.linkStatus.isConnected {
                Label("Stop recording before switching iPhone lenses.", systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let result = session.lastShotRecallResult {
                Label(
                    result.summaryMessage,
                    systemImage: result.isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(result.isSuccess ? .green : .orange)
            }
        } footer: {
            Text("Multi-lens iPhone nodes support optical lens shot stops while stopped (no motorized gimbal).")
        }
    }

    @ViewBuilder
    private var presetsSection: some View {
        Section {
            if presets.isEmpty {
                Text("No lens shot presets saved yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(presets.enumerated()), id: \.element.id) { index, preset in
                    phonePresetRow(slot: index + 1, preset: preset, index: index)
                }
            }
        } header: {
            HStack {
                Text("Lens Shot Stops")
                Spacer()
                Text("\(presets.count)/\(ShotRecallPreset.maxPresetsPerCamera)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func phonePresetRow(slot: Int, preset: ShotRecallPreset, index: Int) -> some View {
        let isActive = session.activeShotPresetID == preset.id
        let isPending = session.pendingShotPresetID == preset.id
        HStack(spacing: 8) {
            Button {
                Task { _ = await store.recallShotPreset(preset.id, for: session.cameraID) }
            } label: {
                HStack(spacing: 6) {
                    Text("\(slot): \(preset.name)")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .consoleTailTruncatingLabel()
                    Text(preset.summary())
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .consoleSingleLinePill()
                    if isPending {
                        ProgressView().controlSize(.mini)
                    } else if isActive {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.blue)
                            .font(.caption)
                    }
                }
                .consoleAccessibleRowHitTarget()
            }
            .buttonStyle(.plain)
            .disabled(!canRecall)

            Spacer()

            Button {
                _ = store.moveShotPreset(preset.id, offset: -1, for: session.cameraID)
            } label: {
                Image(systemName: "chevron.up")
                    .font(.caption.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
            .disabled(index == 0)
            .accessibilityLabel("Move \(preset.name) earlier")

            Button {
                _ = store.moveShotPreset(preset.id, offset: 1, for: session.cameraID)
            } label: {
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
            .disabled(index >= presets.count - 1)
            .accessibilityLabel("Move \(preset.name) later")

            Menu {
                Button("Edit") {
                    editingPreset = preset
                    draftName = preset.name
                    draftLensID = preset.opticalLensID ?? lensChoices.first?.id ?? "wide-1x"
                    validationMessage = nil
                    showingEditor = true
                }
                Button("Delete", role: .destructive) {
                    _ = store.deleteShotPreset(preset.id, for: session.cameraID)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Manage shot \(preset.name)")
        }
    }

    @ViewBuilder
    private var actionsSection: some View {
        Section {
            HStack(spacing: 8) {
                Button {
                    let activeZoom = session.availableLenses.first(where: { $0.lens == session.activeLens })?.zoomFactor
                        ?? session.activeLens?.defaultZoomFactor
                    editingPreset = nil
                    draftName = nextSuggestedName()
                    draftLensID = activeZoom.map(OpticalLens.defaultID(forZoomFactor:))
                        ?? lensChoices.first?.id
                        ?? "wide-1x"
                    validationMessage = nil
                    showingEditor = true
                } label: {
                    Label("Save Current Lens", systemImage: "camera.aperture")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canAddMore || session.activeLens == nil)

                Button {
                    editingPreset = nil
                    draftName = nextSuggestedName()
                    draftLensID = lensChoices.first?.id ?? "wide-1x"
                    validationMessage = nil
                    showingEditor = true
                } label: {
                    Label("Add Preset", systemImage: "plus")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(!canAddMore)
            }
        }
    }

    @ViewBuilder
    private var phonePresetEditorSheet: some View {
        NavigationStack {
            Form {
                Section("Shot Name") {
                    TextField("e.g. Wide, Tight, Crowd", text: $draftName)
                        .autocorrectionDisabled()
                }
                Section("Optical Lens") {
                    ForEach(lensChoices, id: \.id) { choice in
                        Button {
                            draftLensID = choice.id
                        } label: {
                            HStack {
                                Text(choice.label)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if draftLensID == choice.id {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.blue)
                                }
                            }
                        }
                    }
                }
                if let validationMessage {
                    Section {
                        Label(validationMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .consoleFormStyle()
            .navigationTitle(editingPreset == nil ? "New Lens Preset" : "Edit Lens Preset")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showingEditor = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let candidate = ShotRecallPreset(
                            id: editingPreset?.id ?? UUID(),
                            name: draftName,
                            gimbalFraming: nil,
                            opticalLensID: draftLensID,
                            zoomFactor: nil
                        )
                        if store.saveShotPreset(candidate, for: session.cameraID) {
                            showingEditor = false
                        } else {
                            validationMessage = store.lastError ?? "Could not save lens preset."
                        }
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func nextSuggestedName() -> String {
        let existing = Set(presets.map { $0.name.lowercased() })
        for suggestion in ShotRecallPreset.suggestedNames where !existing.contains(suggestion.lowercased()) {
            return suggestion
        }
        return "Shot \(presets.count + 1)"
    }
}
