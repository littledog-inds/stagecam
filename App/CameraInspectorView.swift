import StageCamKit
import SwiftUI

/// Compact dark-auditorium per-camera DJI inspector sheet exposing capability-gated OpenCine
/// controls grouped into Exposure & WB, Focus & Audio, and Gimbal (hidden when unsupported).
struct CameraInspectorView: View {
    let store: StageControllerStore
    let session: DJIStationSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var draftCustomKelvin: Int = 5600
    @State private var draftTint: Int = 0
    @State private var didSeedWBDraft = false
    @State private var lastActionNote: String?

    private var controls: DJICameraControls { session.controls }
    private var capabilities: DJICameraControlCapabilities { session.controlCapabilities }
    private var state: DJICameraControlState { session.controlState }
    private var stealthCapability: DJIStealthCapability { session.stealthCapability }
    private var stealthState: DJIStealthState { session.stealthState }
    private var voiceControlCapability: DJIVoiceControlCapability { session.voiceControlCapability }
    private var voiceControlState: DJIVoiceControlState? { session.voiceControlState }
    private var isConnected: Bool { session.linkStatus.isConnected }
    private var isRecording: Bool { session.telemetry.recording.isConfirmedRecording }
    private var isStopped: Bool { session.telemetry.recording.isConfirmedStopped }
    private var canPreRoll: Bool { controls.isAllowed(safety: .preRollOnly) }
    private var canLiveSafe: Bool { controls.isAllowed(safety: .liveSafe) }
    private var isInSavedKit: Bool { store.kit.cameras.contains(where: { $0.id == session.cameraID }) }

    var body: some View {
        NavigationStack {
            Form {
                statusHeaderSection

                if !capabilities.isSupportedBody {
                    Section {
                        Label(
                            "\(session.camera.modelName) does not expose Osmo camera controls.",
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    }
                } else {
                    if session.featureProfile.lensAndZoom.hasSelectableStops {
                        lensAndZoomSection
                    }
                    if capabilities.hasExposureSection {
                        exposureAndWhiteBalanceSection
                    }
                    if capabilities.hasFocusOrAudioSection {
                        focusAndAudioSection
                    }
                    if capabilities.supportsGimbal {
                        gimbalSection
                    }
                    if isInSavedKit && session.shotRecallCapability.isSupported {
                        ShotRecallInspectorSection(
                            store: store,
                            session: session,
                            onStatusNote: { note in
                                lastActionNote = note
                            }
                        )
                    }
                    if voiceControlCapability.isSupported {
                        action6VoiceControlSection
                    }
                    auditoriumStealthSection
                }

                CameraCapabilitiesSectionView(profile: session.featureProfile)
            }
            .consoleFormStyle(dimmed: store.isAuditoriumDimActive)
            .navigationTitle(session.camera.nickname)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await refreshInspectorState() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(!isConnected || controls.isBusy)
                    .accessibilityLabel("Refresh camera control state")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                seedWhiteBalanceDraft()
                await refreshInspectorState()
                seedWhiteBalanceDraft()
            }
            .onChange(of: state.whiteBalance) { _, _ in
                seedWhiteBalanceDraft()
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Status Header

    private var statusHeaderSection: some View {
        Section {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.camera.modelName)
                        .font(.subheadline.weight(.semibold))
                        .consoleTailTruncatingLabel()
                    Text(connectionSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .consoleTailTruncatingLabel()
                }
                Spacer()
                recordingBadge
            }

            if !isConnected {
                noticeRow(
                    "Camera offline — connect before adjusting controls.",
                    icon: "wifi.slash",
                    tint: .orange
                )
            } else if isRecording {
                noticeRow(
                    "Recording active — pre-roll settings locked; live-safe controls active.",
                    icon: "lock.fill",
                    tint: .red
                )
            } else if !isStopped {
                noticeRow(
                    "Recording state unknown — pre-roll settings locked until camera reports stopped.",
                    icon: "questionmark.circle.fill",
                    tint: .orange
                )
            }

            if session.isControlCommandInFlight || session.isZoomCommandInFlight {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Waiting for camera ACK…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let error = session.controlError ?? session.lastError {
                noticeRow(error, icon: "exclamationmark.triangle.fill", tint: .orange)
            } else if let pendingZoom = session.requestedControlState.zoomFactor {
                noticeRow(
                    "Requested zoom \(OpticalLens.formatZoomLabel(pendingZoom)) — awaiting camera readback…",
                    icon: "clock",
                    tint: ConsolePalette.amberText
                )
            } else if let note = lastActionNote {
                noticeRow(note, icon: "checkmark.circle.fill", tint: .green)
            }
        }
    }

    private var connectionSubtitle: String {
        switch session.linkStatus {
        case .connected(let host):
            return "Connected · \(host)"
        case .connecting(let phase):
            return phase
        case .reconnecting(let attempt, let maxAttempts):
            return "Reconnecting (\(attempt)/\(maxAttempts))…"
        case .disconnected:
            return "Offline"
        }
    }

    private var recordingBadge: some View {
        let label: String
        let icon: String
        let color: Color
        switch session.telemetry.recording {
        case .recording:
            label = "REC"
            icon = "record.circle.fill"
            color = .red
        case .stopped:
            label = "STOPPED"
            icon = "stop.circle"
            color = .green
        case .unknown:
            label = "UNKNOWN"
            icon = "questionmark.circle.fill"
            color = .orange
        }
        return HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2.weight(.bold))
            Text(label)
                .font(.caption2.weight(.bold).monospacedDigit())
                .consoleSingleLinePill()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(color.opacity(0.22), in: Capsule())
        .foregroundStyle(color)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .combine)
    }

    private func noticeRow(_ text: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .font(.caption)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Section 0: Optical & Digital Zoom

    private var lensAndZoomSection: some View {
        let lensAndZoom = session.featureProfile.lensAndZoom
        return Section {
            OpticalLensPillBar(
                cameraName: session.camera.nickname,
                lensAndZoom: lensAndZoom,
                currentZoomFactor: session.currentZoomFactor,
                hasReportedZoomFactor: session.hasReportedZoomFactor,
                pendingStopID: session.pendingZoomStopID ?? session.pendingOpticalLensID,
                isZoomBusy: session.isZoomCommandInFlight,
                isInteractive: isConnected
                    && !session.isInPlaybackMode
                    && !session.isPlaybackExitUncertain,
                showCameraLabel: false,
                showRestrictionCaption: true,
                onSelect: { stop in
                    Task {
                        let ok = await session.selectZoomStop(stop)
                        if !ok {
                            lastActionNote = nil
                        } else if session.requestedControlState.zoomFactor != nil {
                            lastActionNote = nil
                        } else if session.hasReportedZoomFactor,
                                  session.featureProfile.lensAndZoom.matchingStop(forZoomFactor: session.currentZoomFactor)?.id == stop.id
                        {
                            lastActionNote = "Zoom \(stop.displayLabel) confirmed"
                        } else {
                            lastActionNote = nil
                        }
                    }
                }
            )
            .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
        } header: {
            Text("Lens & Zoom")
        } footer: {
            Text("Solid capsules are native optical lenses; outlined chips are digital/hybrid zoom stops. Safe during active recording.")
        }
    }

    // MARK: - Section 1: Exposure & WB

    private var exposureAndWhiteBalanceSection: some View {
        Section {
            if capabilities.supportsExposureMode {
                VStack(alignment: .leading, spacing: 6) {
                    rowHeader("Exposure Mode", preRollLocked: true, detail: state.expoMode?.label ?? "—")
                    HStack(spacing: 8) {
                        ForEach(DJICameraControls.exposureModes, id: \.rawValue) { mode in
                            let selected = state.expoMode == mode
                            choiceButton(mode.label, selected: selected, disabled: !canPreRoll) {
                                runControl("Exposure \(mode.label)") {
                                    await controls.setExposureMode(mode)
                                }
                            }
                        }
                    }
                }
            }

            if capabilities.supportsEVCompensation, state.expoMode != .manual {
                evCompensationRow
            }

            if capabilities.supportsISOCeiling,
               state.expoMode != .manual,
               !state.offeredIsoLimits.isEmpty
            {
                HStack {
                    rowTitle("Auto ISO Ceiling", preRollLocked: true)
                    Spacer()
                    Menu {
                        ForEach(state.offeredIsoLimits, id: \.rawValue) { limit in
                            Button {
                                runControl("ISO ceiling \(limit.label(base: state.isoAutoBase))") {
                                    await controls.setISOCeiling(limit)
                                }
                            } label: {
                                if state.isoLimit == limit {
                                    Label(limit.label(base: state.isoAutoBase), systemImage: "checkmark")
                                } else {
                                    Text(limit.label(base: state.isoAutoBase))
                                }
                            }
                        }
                    } label: {
                        consolePickerPill(state.isoLimit?.label(base: state.isoAutoBase) ?? "Select", monospaced: true)
                    }
                    .disabled(!canPreRoll)
                }
            }

            if state.expoMode == .manual {
                if capabilities.supportsShutter {
                    HStack {
                        rowTitle("Shutter Speed", preRollLocked: true)
                        Spacer()
                        Menu {
                            ForEach(state.offeredShutterDenoms, id: \.self) { denom in
                                Button {
                                    let label = DJICameraControls.shutterLabel(denom)
                                    runControl("Shutter \(label)") {
                                        await controls.setShutter(denom: denom)
                                    }
                                } label: {
                                    let label = DJICameraControls.shutterLabel(denom)
                                    if state.shutterDenom == denom {
                                        Label(label, systemImage: "checkmark")
                                    } else {
                                        Text(label)
                                    }
                                }
                            }
                        } label: {
                            consolePickerPill(state.shutterDenom.map(DJICameraControls.shutterLabel) ?? "Select", monospaced: true)
                        }
                        .disabled(!canPreRoll)
                    }
                }

                if capabilities.supportsISO {
                    HStack {
                        rowTitle("ISO", preRollLocked: true)
                        Spacer()
                        Menu {
                            ForEach(state.offeredIsoIndices, id: \.rawValue) { iso in
                                Button {
                                    runControl("ISO \(iso.label)") {
                                        await controls.setISO(iso)
                                    }
                                } label: {
                                    if state.isoIndex == iso {
                                        Label(iso.label, systemImage: "checkmark")
                                    } else {
                                        Text(iso.label)
                                    }
                                }
                            }
                        } label: {
                            consolePickerPill(state.isoIndex?.label ?? state.liveISO.map(String.init) ?? "Select", monospaced: true)
                        }
                        .disabled(!canPreRoll)
                    }
                }
            }

            if capabilities.supportsApertureStrategy {
                VStack(alignment: .leading, spacing: 6) {
                    let irisSuffix = state.irisLabel.map { " (\($0))" } ?? ""
                    rowHeader(
                        "Aperture Strategy",
                        preRollLocked: true,
                        detail: (state.apertureStrategy?.label ?? "—") + irisSuffix
                    )
                    HStack(spacing: 6) {
                        ForEach(state.offeredApertureStrategies, id: \.rawValue) { strategy in
                            choiceButton(
                                strategy.label,
                                selected: state.apertureStrategy == strategy,
                                disabled: !canPreRoll
                            ) {
                                runControl("Aperture \(strategy.label)") {
                                    await controls.setApertureStrategy(strategy)
                                }
                            }
                        }
                    }
                }
            }

            if capabilities.supportsWhiteBalance {
                whiteBalanceBlock
            }
        } header: {
            Text("Exposure & White Balance")
        } footer: {
            Text("EV and White Balance remain live-safe during recording. Exposure mode, shutter, ISO, and aperture lock while rolling.")
        }
    }

    private var evCompensationRow: some View {
        let currentThirds = state.evComp?.thirds ?? 0
        let displayLabel = state.evComp?.label ?? "0.0"
        return VStack(alignment: .leading, spacing: 6) {
            rowHeader("EV Compensation", preRollLocked: false, detail: "\(displayLabel) EV")
            HStack(spacing: 8) {
                Button {
                    let next = DJICameraControls.evComp(thirds: currentThirds - 1)
                    runControl("EV \(next.label)") { await controls.setEVCompensation(next) }
                } label: {
                    Image(systemName: "minus")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .disabled(!canLiveSafe || currentThirds <= -9)
                .accessibilityLabel("Decrease EV by one third stop")

                Button {
                    runControl("EV 0.0") { await controls.setEVCompensation(DJICameraControls.zeroEV) }
                } label: {
                    Text(displayLabel)
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .contentTransition(.numericText())
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .disabled(!canLiveSafe)
                .accessibilityLabel("Reset EV compensation to zero")

                Button {
                    let next = DJICameraControls.evComp(thirds: currentThirds + 1)
                    runControl("EV \(next.label)") { await controls.setEVCompensation(next) }
                } label: {
                    Image(systemName: "plus")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .disabled(!canLiveSafe || currentThirds >= 9)
                .accessibilityLabel("Increase EV by one third stop")
            }
        }
    }

    private var whiteBalanceBlock: some View {
        let isCustom = state.whiteBalance?.mode == .custom
        let wbDetail: String = {
            if let wb = state.whiteBalance {
                if wb.mode == .custom {
                    return "\(wb.kelvin)K · Tint \(wb.tint)"
                }
                if let autoK = state.autoWhiteBalanceKelvin {
                    return "Auto (\(autoK)K) · Tint \(wb.tint)"
                }
                return "Auto · Tint \(wb.tint)"
            }
            return "—"
        }()

        return VStack(alignment: .leading, spacing: 8) {
            rowHeader("White Balance", preRollLocked: false, detail: wbDetail)

            HStack(spacing: 8) {
                choiceButton("Auto", selected: state.whiteBalance?.mode == .auto, disabled: !canLiveSafe) {
                    let wb = DJICameraControls.whiteBalanceAuto(tint: draftTint)
                    runControl("WB Auto") { await controls.setWhiteBalance(wb) }
                }
                choiceButton("Custom", selected: isCustom, disabled: !canLiveSafe) {
                    let wb = DJICameraControls.whiteBalanceCustom(kelvin: draftCustomKelvin, tint: draftTint)
                    runControl("WB \(draftCustomKelvin)K") { await controls.setWhiteBalance(wb) }
                }
            }

            if isCustom {
                let confirmedKelvin = state.whiteBalance?.kelvin
                HStack(spacing: 6) {
                    ForEach([3200, 4200, 5600, 6500], id: \.self) { kelvin in
                        choiceButton("\(kelvin)K", selected: confirmedKelvin == kelvin, disabled: !canLiveSafe) {
                            let tintToSend = state.whiteBalance?.tint ?? draftTint
                            let wb = DJICameraControls.whiteBalanceCustom(kelvin: kelvin, tint: tintToSend)
                            runControl("WB \(kelvin)K", onComplete: { outcome in
                                if outcome.isSuccess {
                                    draftCustomKelvin = kelvin
                                } else {
                                    seedWhiteBalanceDraft()
                                }
                            }) {
                                await controls.setWhiteBalance(wb)
                            }
                        }
                    }
                }

                let isKelvinDirty = confirmedKelvin != draftCustomKelvin
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Text("Kelvin: \(draftCustomKelvin)K")
                            .font(.caption.monospacedDigit().weight(isKelvinDirty ? .semibold : .regular))
                            .foregroundStyle(isKelvinDirty ? ConsolePalette.amberText : .secondary)
                            .contentTransition(.numericText(value: Double(draftCustomKelvin)))
                            .consoleSingleLinePill()
                        Spacer(minLength: 6)
                        kelvinStepperAndApply(isKelvinDirty: isKelvinDirty)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Kelvin: \(draftCustomKelvin)K")
                            .font(.caption.monospacedDigit().weight(isKelvinDirty ? .semibold : .regular))
                            .foregroundStyle(isKelvinDirty ? ConsolePalette.amberText : .secondary)
                            .contentTransition(.numericText(value: Double(draftCustomKelvin)))
                            .consoleSingleLinePill()
                        HStack(spacing: 8) {
                            kelvinStepperAndApply(isKelvinDirty: isKelvinDirty)
                        }
                    }
                }
            }

            let canAdjustTint = canLiveSafe && (!session.resolvedModel.isPocket3 || state.whiteBalance != nil)
            let isTintDirty = (state.whiteBalance?.tint ?? 0) != draftTint
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text("Tint: \(draftTint)")
                        .font(.caption.monospacedDigit().weight(isTintDirty ? .semibold : .regular))
                        .foregroundStyle(isTintDirty ? ConsolePalette.amberText : .secondary)
                        .contentTransition(.numericText(value: Double(draftTint)))
                        .consoleSingleLinePill()
                    Spacer(minLength: 6)
                    tintStepperAndApply(isCustom: isCustom, canAdjustTint: canAdjustTint, isTintDirty: isTintDirty)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Tint: \(draftTint)")
                        .font(.caption.monospacedDigit().weight(isTintDirty ? .semibold : .regular))
                        .foregroundStyle(isTintDirty ? ConsolePalette.amberText : .secondary)
                        .contentTransition(.numericText(value: Double(draftTint)))
                        .consoleSingleLinePill()
                    HStack(spacing: 8) {
                        tintStepperAndApply(isCustom: isCustom, canAdjustTint: canAdjustTint, isTintDirty: isTintDirty)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func kelvinStepperAndApply(isKelvinDirty: Bool) -> some View {
        Stepper("Kelvin", value: $draftCustomKelvin, in: 2000...10000, step: 100)
            .labelsHidden()
            .disabled(!canLiveSafe)
        Button {
            let requestedKelvin = draftCustomKelvin
            let tintToSend = state.whiteBalance?.tint ?? draftTint
            let wb = DJICameraControls.whiteBalanceCustom(kelvin: requestedKelvin, tint: tintToSend)
            runControl("WB \(requestedKelvin)K", onComplete: { outcome in
                if !outcome.isSuccess {
                    seedWhiteBalanceDraft()
                }
            }) {
                await controls.setWhiteBalance(wb)
            }
        } label: {
            Text("Set")
                .consoleSingleLinePill()
                .frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .tint(isKelvinDirty ? ConsolePalette.amberWarning : ConsolePalette.elevatedSurface)
        .disabled(!canLiveSafe || !isKelvinDirty)
    }

    @ViewBuilder
    private func tintStepperAndApply(isCustom: Bool, canAdjustTint: Bool, isTintDirty: Bool) -> some View {
        Stepper("Tint", value: $draftTint, in: -100...100, step: 5)
            .labelsHidden()
            .disabled(!canAdjustTint)
        Button {
            let requestedTint = draftTint
            let confirmedKelvin = state.whiteBalance?.kelvin ?? state.lastCustomKelvin
            let wb = isCustom
                ? DJICameraControls.whiteBalanceCustom(kelvin: confirmedKelvin, tint: requestedTint)
                : DJICameraControls.whiteBalanceAuto(tint: requestedTint)
            runControl("WB Tint \(requestedTint)", onComplete: { outcome in
                if !outcome.isSuccess {
                    seedWhiteBalanceDraft()
                }
            }) {
                await controls.setWhiteBalance(wb)
            }
        } label: {
            Text("Apply")
                .consoleSingleLinePill()
                .frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .tint(isTintDirty ? ConsolePalette.amberWarning : ConsolePalette.elevatedSurface)
        .disabled(!canAdjustTint || !isTintDirty)
    }

    // MARK: - Section 2: Focus & Audio

    private var focusAndAudioSection: some View {
        Section {
            if capabilities.supportsFocusMode {
                HStack {
                    rowTitle("Focus Mode", preRollLocked: true)
                    Spacer()
                    Menu {
                        ForEach(DJICameraControls.focusOptions, id: \.chip) { option in
                            Button {
                                runControl("Focus \(option.label)") {
                                    await controls.setFocusOption(option)
                                }
                            } label: {
                                if state.resolvedFocusOption == option {
                                    Label(option.label, systemImage: "checkmark")
                                } else {
                                    Text(option.label)
                                }
                            }
                        }
                    } label: {
                        consolePickerPill(state.resolvedFocusOption?.label ?? state.focusMode?.label ?? "Select", monospaced: false)
                    }
                    .disabled(!canPreRoll)
                }
            }

            if capabilities.supportsTapFocus {
                tapFocusPadRow
            }

            if capabilities.supportsSubjectTracking {
                VStack(alignment: .leading, spacing: 6) {
                    let trackingLabel = state.trackingActive
                        ? "ActiveTrack Locked"
                        : (state.trackingSearching ? "Searching…" : "Idle")
                    rowHeader(
                        "Subject Tracking",
                        preRollLocked: false,
                        detail: trackingLabel
                    )
                    HStack(spacing: 8) {
                        Button {
                            runControl("Track Center") { await controls.trackCenterSubject() }
                        } label: {
                            Label("Track Center", systemImage: "viewfinder")
                                .font(.caption.weight(.semibold))
                                .consoleSingleLinePill()
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(ConsolePalette.steelInteractive)
                        .disabled(!canLiveSafe)

                        Button {
                            runControl("Tracking Cleared") { await controls.clearSubjectTracking() }
                        } label: {
                            Label("Clear", systemImage: "xmark.circle")
                                .font(.caption.weight(.semibold))
                                .consoleSingleLinePill()
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .disabled(!canLiveSafe)
                    }
                }
            }

            if capabilities.supportsFOV {
                VStack(alignment: .leading, spacing: 6) {
                    rowHeader("FOV / Stabilization", preRollLocked: true, detail: state.fov?.label ?? "—")
                    HStack(spacing: 8) {
                        ForEach(DJICameraControls.fovSettings, id: \.rawValue) { fov in
                            choiceButton(fov.label, selected: state.fov == fov, disabled: !canPreRoll) {
                                runControl("FOV \(fov.label)") { await controls.setFOV(fov) }
                            }
                        }
                    }
                }
            }

            if capabilities.supportsAudioChannel {
                VStack(alignment: .leading, spacing: 6) {
                    rowHeader("Audio Channel", preRollLocked: true, detail: state.audioChannel?.label ?? "—")
                    HStack(spacing: 6) {
                        ForEach(DJICameraControls.audioChannels, id: \.rawValue) { channel in
                            choiceButton(
                                channel.label,
                                selected: state.audioChannel == channel,
                                disabled: !canPreRoll
                            ) {
                                runControl("Audio \(channel.label)") {
                                    await controls.setAudioChannel(channel)
                                }
                            }
                        }
                    }
                }
            }

            if capabilities.supportsVocalBoost {
                VStack(alignment: .leading, spacing: 6) {
                    rowHeader("Vocal Boost", preRollLocked: true, detail: state.vocalBoost?.label ?? "—")
                    HStack(spacing: 8) {
                        ForEach(DJICameraControls.vocalBoostChoices, id: \.rawValue) { boost in
                            choiceButton(
                                boost.label,
                                selected: state.vocalBoost == boost,
                                disabled: !canPreRoll
                            ) {
                                runControl("Vocal Boost \(boost.label)") {
                                    await controls.setVocalBoost(boost)
                                }
                            }
                        }
                    }
                }
            }

            if capabilities.supportsWindNoiseReduction {
                VStack(alignment: .leading, spacing: 6) {
                    rowHeader(
                        "Wind Noise Reduction",
                        preRollLocked: true,
                        detail: state.windNoiseReduction?.label ?? "—"
                    )
                    HStack(spacing: 8) {
                        ForEach(DJICameraControls.windNoiseChoices, id: \.rawValue) { wind in
                            choiceButton(
                                wind.label,
                                selected: state.windNoiseReduction == wind,
                                disabled: !canPreRoll
                            ) {
                                runControl("Wind NR \(wind.label)") {
                                    await controls.setWindNoiseReduction(wind)
                                }
                            }
                        }
                    }
                }
            }

            if capabilities.supportsDirectionalAudio || state.directionalAudio != nil {
                VStack(alignment: .leading, spacing: 6) {
                    rowHeader(
                        "Directional Mic",
                        preRollLocked: true,
                        detail: state.directionalAudio?.label ?? "—"
                    )
                    HStack(spacing: 6) {
                        ForEach(DJICameraControls.directionalAudioChoices, id: \.rawValue) { pattern in
                            choiceButton(
                                pattern.label,
                                selected: state.directionalAudio == pattern,
                                disabled: !canPreRoll
                            ) {
                                runControl("Mic \(pattern.label)") {
                                    await controls.setDirectionalAudio(pattern)
                                }
                            }
                        }
                    }
                }
            }
        } header: {
            Text("Focus & Audio")
        } footer: {
            Text("Tap-to-focus and subject tracking remain live-safe. Focus mode, FOV, and audio DSP settings require the camera to be stopped.")
        }
    }

    private var tapFocusPadRow: some View {
        let confirmedPoint = state.focusPoint
        let pendingPoint = session.requestedControlState.focusPoint
        let pt = pendingPoint ?? confirmedPoint
        let isPendingReadback = pendingPoint != nil
        let hasFocusPosition = isPendingReadback || state.hasCameraFocusPoint
        let label: String = {
            if isPendingReadback {
                return String(format: "Pending %.0f%%, %.0f%%", pt.x * 100, pt.y * 100)
            }
            if state.hasCameraFocusPoint {
                return String(format: "%.0f%%, %.0f%%", pt.x * 100, pt.y * 100)
            }
            return "Unreported"
        }()
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                rowTitle("Tap-to-Focus", preRollLocked: false)
                Spacer()
                Text(label)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button {
                    runControl("Focus Center") { await controls.tapToFocus(x: 0.5, y: 0.5) }
                } label: {
                    Text("Center")
                        .font(.caption.weight(.semibold))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .disabled(!canLiveSafe)
                .accessibilityLabel("Focus Center")
            }

            GeometryReader { geo in
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.black.opacity(0.90))

                    if session.liveVideo.state == .streaming {
                        LiveSampleBufferVideoView(
                            displayLayer: session.liveVideo.displayLayer,
                            videoGravity: .resizeAspectFill
                        )
                        .allowsHitTesting(false)
                    }

                    // Rule-of-thirds guides
                    Path { path in
                        let w = geo.size.width
                        let h = geo.size.height
                        path.move(to: CGPoint(x: w / 3, y: 0))
                        path.addLine(to: CGPoint(x: w / 3, y: h))
                        path.move(to: CGPoint(x: 2 * w / 3, y: 0))
                        path.addLine(to: CGPoint(x: 2 * w / 3, y: h))
                        path.move(to: CGPoint(x: 0, y: h / 3))
                        path.addLine(to: CGPoint(x: w, y: h / 3))
                        path.move(to: CGPoint(x: 0, y: 2 * h / 3))
                        path.addLine(to: CGPoint(x: w, y: 2 * h / 3))
                    }
                    .stroke(Color.white.opacity(session.liveVideo.state == .streaming ? 0.16 : 0.08), lineWidth: 1)

                    // Display P3 focus reticle (dashed when awaiting readback confirmation)
                    if hasFocusPosition {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(
                                Color(.displayP3, red: 1.0, green: 0.85, blue: 0.0),
                                style: isPendingReadback
                                    ? StrokeStyle(lineWidth: 2, dash: [4, 3])
                                    : StrokeStyle(lineWidth: 2)
                            )
                            .frame(width: 30, height: 30)
                            .position(
                                x: pt.x * geo.size.width,
                                y: pt.y * geo.size.height
                            )
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: pt)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            ConsolePalette.hudBorder(reduceTransparency: false, contrast: colorSchemeContrast),
                            lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                        )
                )
                .contentShape(Rectangle())
                .onTapGesture { location in
                    guard canLiveSafe, geo.size.width > 0, geo.size.height > 0 else { return }
                    let nx = min(max(Double(location.x / geo.size.width), 0.0), 1.0)
                    let ny = min(max(Double(location.y / geo.size.height), 0.0), 1.0)
                    runControl(String(format: "Tap Focus (%.0f%%, %.0f%%)", nx * 100, ny * 100)) {
                        await controls.tapToFocus(x: nx, y: ny)
                    }
                }
                .sensoryFeedback(.selection, trigger: pt)
            }
            .frame(height: session.liveVideo.state == .streaming ? 156 : 112)
            .opacity(canLiveSafe ? 1.0 : 0.45)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("Tap-to-focus pad")
            .accessibilityValue(
                TapFocusAccessibilityHelper.accessibilityValue(
                    x: pt.x,
                    y: pt.y,
                    isPending: isPendingReadback,
                    hasConfirmedPoint: state.hasCameraFocusPoint
                )
            )
            .accessibilityHint("Swipe up or down to move focus across nine frame zones, or activate to focus center.")
            .accessibilityAdjustableAction { direction in
                guard canLiveSafe else { return }
                let target: TapFocusPresetPoint
                switch direction {
                case .increment:
                    target = TapFocusAccessibilityHelper.steppedPreset(fromX: pt.x, y: pt.y, increment: true)
                case .decrement:
                    target = TapFocusAccessibilityHelper.steppedPreset(fromX: pt.x, y: pt.y, increment: false)
                @unknown default:
                    return
                }
                runControl("Focus \(target.displayName)") {
                    await controls.tapToFocus(x: target.x, y: target.y)
                }
            }
            .accessibilityAction {
                guard canLiveSafe else { return }
                runControl("Focus Center") { await controls.tapToFocus(x: 0.5, y: 0.5) }
            }
            .accessibilityAction(named: Text("Focus Center")) {
                guard canLiveSafe else { return }
                runControl("Focus Center") { await controls.tapToFocus(x: 0.5, y: 0.5) }
            }
        }
    }

    // MARK: - Section 3: Gimbal (Pocket 4 Pro / Pocket 3 only)

    private var gimbalSection: some View {
        let faceLabel: String = switch state.gimbalFace {
        case .front: "Front"
        case .selfie: "Selfie"
        case nil: "—"
        }

        return Section {
            let gimbalActionLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 8))
                : AnyLayout(HStackLayout(spacing: 8))
            gimbalActionLayout {
                Button {
                    runControl("Gimbal Recentered") { await controls.recenterGimbal() }
                } label: {
                    Label("Recenter", systemImage: "scope")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(white: 0.22))
                .disabled(!canLiveSafe)

                Button {
                    runControl("Gimbal Flipped") { await controls.flipGimbal() }
                } label: {
                    Label("Flip (\(faceLabel))", systemImage: "arrow.triangle.2.circlepath.camera")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(white: 0.22))
                .disabled(!canLiveSafe)
            }

            VStack(alignment: .leading, spacing: 6) {
                rowHeader("Gimbal Mode", preRollLocked: false, detail: state.gimbalMode?.label ?? "—")
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    ForEach(DJICameraControls.gimbalModes, id: \.rawValue) { mode in
                        choiceButton(mode.label, selected: state.gimbalMode == mode, disabled: !canLiveSafe) {
                            runControl("Gimbal \(mode.label)") { await controls.setGimbalMode(mode) }
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                rowHeader("Follow Speed", preRollLocked: false, detail: state.gimbalSpeed?.label ?? "—")
                HStack(spacing: 6) {
                    ForEach(DJICameraControls.gimbalSpeeds, id: \.rawValue) { speed in
                        choiceButton(speed.label, selected: state.gimbalSpeed == speed, disabled: !canLiveSafe) {
                            runControl("Gimbal Speed \(speed.label)") { await controls.setGimbalSpeed(speed) }
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                rowHeader("Pan / Tilt Nudge", preRollLocked: false, detail: "Live-safe")
                VStack(spacing: 6) {
                    nudgeButton(.up, icon: "chevron.up")
                    HStack(spacing: 12) {
                        nudgeButton(.left, icon: "chevron.left")
                        Button {
                            runControl("Gimbal Recentered") { await controls.recenterGimbal() }
                        } label: {
                            Image(systemName: "scope")
                                .frame(width: 48, height: 44)
                        }
                        .buttonStyle(.bordered)
                        .disabled(!canLiveSafe)
                        .accessibilityLabel("Recenter gimbal")
                        nudgeButton(.right, icon: "chevron.right")
                    }
                    nudgeButton(.down, icon: "chevron.down")
                }
                .frame(maxWidth: .infinity)
            }
        } header: {
            Text("Gimbal")
        } footer: {
            Text("All gimbal controls remain live-safe during recording and never affect active takes.")
        }
    }

    private func nudgeButton(_ direction: DJIGimbalNudgeDirection, icon: String) -> some View {
        Button {
            runControl(direction.label) { await controls.nudgeGimbal(direction: direction) }
        } label: {
            Image(systemName: icon)
                .font(.headline)
                .frame(width: 56, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderedProminent)
        .tint(Color(white: 0.20))
        .disabled(!canLiveSafe)
        .accessibilityLabel(direction.label)
        .accessibilityHint("Nudges camera gimbal \(direction.label.lowercased())")
    }

    // MARK: - Section 4: Action 6 Voice Control Pre-Show Safety (separate from LED/beep stealth)

    @ViewBuilder
    private var action6VoiceControlSection: some View {
        Section {
            action6VoiceControlStatusRow
            action6VoiceControlActionButtons
        } header: {
            Text("Voice Control Pre-Show Safety")
        } footer: {
            Text("Action 6 (0x0018) safety kill-switch (0x02/0x8E PID 0x000A = 00). Prevents 'Stop Recording' or 'Shut Down' voice triggers in loud auditoriums. Separate from LED/beep stealth; strictly pre-roll only (requires confirmed STOPPED).")
        }
    }

    @ViewBuilder
    private var action6VoiceControlStatusRow: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                rowTitle("Voice Control (PID 0x000A)", preRollLocked: true)
                Text("Prevents 'Stop Recording'/'Shut Down' voice triggers")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            voiceControlStatusBadge
        }
    }

    @ViewBuilder
    private var voiceControlStatusBadge: some View {
        let label: String = switch voiceControlState {
        case .off: "Off (Safe)"
        case .on: "On (Risk)"
        case nil: "Unverified"
        }
        let icon: String = switch voiceControlState {
        case .off: "checkmark.shield.fill"
        case .on: "exclamationmark.triangle.fill"
        case nil: "questionmark.circle"
        }
        let tint: Color = switch voiceControlState {
        case .off: .green
        case .on: .red
        case nil: .orange
        }
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2.weight(.bold))
            Text(label)
                .font(.caption2.weight(.bold))
                .consoleSingleLinePill()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint.opacity(0.22), in: Capsule())
        .foregroundStyle(tint)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var action6VoiceControlActionButtons: some View {
        let isVerifiedOff = voiceControlState == .off
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))
        layout {
            Button {
                runVoiceControlDisable()
            } label: {
                Label(
                    isVerifiedOff ? "Voice Control Verified Off" : "Disable Voice Control",
                    systemImage: isVerifiedOff ? "checkmark.shield.fill" : "mic.slash.fill"
                )
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(isVerifiedOff ? ConsolePalette.emeraldReady : ConsolePalette.amberWarning)
            .disabled(!canPreRoll)
            .accessibilityLabel("Disable Action 6 Voice Control on \(session.camera.nickname)")

            Button {
                runVoiceControlQuery()
            } label: {
                Label("Check", systemImage: "magnifyingglass")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .disabled(!canPreRoll)
            .accessibilityLabel("Query Action 6 Voice Control status on \(session.camera.nickname)")
        }
    }

    // MARK: - Section 5: Auditorium Stealth (LEDs & Sounds)

    @ViewBuilder
    private var auditoriumStealthSection: some View {
        Section {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("DUML Verification")
                        .font(.subheadline)
                    Text(stealthCapability.statusExplanation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                stealthVerificationBadge
            }

            stealthTallyLEDRow
            stealthBeepVolumeRow

            if stealthCapability.supportsAuditoriumStealth {
                stealthOneTapRow
            } else {
                noticeRow(
                    stealthCapability.onboardGuidance,
                    icon: "hand.tap",
                    tint: .secondary
                )
            }
        } header: {
            Text("Auditorium Stealth (LEDs & Sounds)")
        } footer: {
            Text("Strictly pre-roll only (requires confirmed STOPPED). StageCam never sends unverified DUML bytes and only confirms stealth state after a positive camera ACK.")
        }
    }

    @ViewBuilder
    private var stealthVerificationBadge: some View {
        let tint: Color = switch stealthCapability.overallStatus {
        case .verified: .green
        case .unverifiedDUML: .orange
        case .unsupported: .secondary
        }
        Text(stealthCapability.statusBadgeText)
            .font(.caption2.weight(.bold))
            .consoleSingleLinePill()
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(tint.opacity(0.22), in: Capsule())
            .foregroundStyle(tint)
    }

    @ViewBuilder
    private var stealthTallyLEDRow: some View {
        let enabled = stealthCapability.supportsTallyLED && canPreRoll
        let detail = stealthCapability.supportsTallyLED
            ? (stealthState.tallyLED?.label ?? "—")
            : stealthCapability.tallyLEDStatus.badgeLabel
        VStack(alignment: .leading, spacing: 6) {
            rowHeader("Tally / Status LEDs", preRollLocked: true, detail: detail)
            HStack(spacing: 8) {
                ForEach(DJITallyLEDState.allCases, id: \.rawValue) { ledState in
                    choiceButton(
                        ledState.label,
                        selected: stealthState.tallyLED == ledState,
                        disabled: !enabled
                    ) {
                        runStealth("Tally LED \(ledState.label)") {
                            await session.setTallyLED(ledState)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var stealthBeepVolumeRow: some View {
        let enabled = stealthCapability.supportsBeepVolume && canPreRoll
        let detail = stealthCapability.supportsBeepVolume
            ? (stealthState.beepVolume?.label ?? "—")
            : stealthCapability.beepVolumeStatus.badgeLabel
        let choices = stealthCapability.supportsBeepVolume
            ? stealthCapability.offeredBeepVolumes
            : [.muted, .high]
        VStack(alignment: .leading, spacing: 6) {
            rowHeader("System Beeps / Sounds", preRollLocked: true, detail: detail)
            HStack(spacing: 6) {
                ForEach(choices, id: \.rawValue) { volume in
                    choiceButton(
                        volume.label,
                        selected: stealthState.beepVolume == volume,
                        disabled: !enabled
                    ) {
                        runStealth("Beep \(volume.label)") {
                            await session.setBeepVolume(volume)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var stealthOneTapRow: some View {
        let hasLED = stealthCapability.wireProfile.setCommand(for: .tallyLED(.off)) != nil
        let hasBeep = stealthCapability.wireProfile.setCommand(for: .beepVolume(.muted)) != nil
        let fullConfirmed = stealthState.isAuditoriumStealthConfirmed(for: stealthCapability)
        let title: String = {
            if fullConfirmed {
                return "Auditorium Stealth Confirmed"
            }
            switch (hasLED, hasBeep) {
            case (true, true):
                return "Apply Stealth (LEDs Off + Mute)"
            case (true, false):
                return stealthState.tallyLED == .off
                    ? "Tally LEDs Off (Beeps Unverified)"
                    : "Turn Tally LEDs Off"
            case (false, true):
                return stealthState.beepVolume == .muted
                    ? "Beeps Muted (LEDs Unverified)"
                    : "Mute System Beeps"
            case (false, false):
                return "Auditorium Stealth"
            }
        }()
            Button {
                runCameraStealthPreset()
            } label: {
                Label(
                    title,
                    systemImage: fullConfirmed ? "moon.stars.fill" : "moon.fill"
                )
                .contentTransition(.symbolEffect(.replace))
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
            }
        .buttonStyle(.borderedProminent)
        .tint(fullConfirmed ? ConsolePalette.emeraldReady : ConsolePalette.steelInteractive)
        .disabled(!canPreRoll)
        .accessibilityLabel("Apply Auditorium Stealth Mode to \(session.camera.nickname)")
    }

    // MARK: - Helpers

    private func rowTitle(_ title: String, preRollLocked: Bool) -> some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.subheadline)
            if preRollLocked && !isStopped {
                Image(systemName: "lock.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .accessibilityLabel("Locked until stopped")
            }
        }
    }

    private func rowHeader(_ title: String, preRollLocked: Bool, detail: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                rowTitle(title, preRollLocked: preRollLocked)
                Spacer()
                Text(detail)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 2) {
                rowTitle(title, preRollLocked: preRollLocked)
                Text(detail)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func consolePickerPill(_ label: String, monospaced: Bool) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(monospaced ? .subheadline.monospacedDigit().weight(.medium) : .subheadline.weight(.medium))
                .foregroundStyle(.white)
                .consoleSingleLinePill()
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .frame(minWidth: 44, minHeight: 44)
        .background(ConsolePalette.elevatedSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    ConsolePalette.cardBorder(contrast: colorSchemeContrast),
                    lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                )
        )
        .contentShape(Rectangle())
    }

    private func choiceButton(
        _ title: String,
        selected: Bool,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(selected ? .bold : .medium))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderedProminent)
        .tint(selected ? ConsolePalette.steelInteractive : ConsolePalette.elevatedSurface)
        .disabled(disabled)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func seedWhiteBalanceDraft() {
        let targetK = state.lastCustomKelvin
        let targetTint = state.whiteBalance?.tint ?? 0
        if !didSeedWBDraft || state.whiteBalance != nil {
            draftCustomKelvin = min(max(targetK, 2000), 10000)
            draftTint = min(max(targetTint, -100), 100)
            didSeedWBDraft = true
        }
    }

    private func runControl(
        _ label: String,
        onComplete: ((DJICameraControlOutcome) -> Void)? = nil,
        operation: @escaping () async -> DJICameraControlOutcome
    ) {
        Task {
            let outcome = await operation()
            if outcome.isSuccess {
                lastActionNote = label
            } else {
                lastActionNote = nil
            }
            onComplete?(outcome)
        }
    }

    private func runStealth(
        _ label: String,
        operation: @escaping () async -> DJIStealthOutcome
    ) {
        Task {
            let outcome = await operation()
            if outcome.isSuccess {
                lastActionNote = label
            } else {
                lastActionNote = nil
            }
        }
    }

    private func runCameraStealthPreset() {
        Task {
            let result = await session.applyAuditoriumStealthMode()
            if result.status.isFullSuccess {
                lastActionNote = "Auditorium Stealth (\(result.status.shortDescription))"
            } else {
                // `applyAuditoriumStealthMode()` records partial/unverified/failure explanations
                // into `session.controlError`, which takes precedence in the status header.
                lastActionNote = nil
            }
        }
    }

    private func refreshInspectorState() async {
        await controls.refreshState()
        if voiceControlCapability.isSupported,
           session.linkStatus.isConnected,
           session.telemetry.recording.isConfirmedStopped,
           !controls.isBusy
        {
            _ = await session.queryVoiceControlState()
        }
    }

    private func runVoiceControlDisable() {
        Task {
            let outcome = await session.disableVoiceControl()
            if outcome == .confirmedOff {
                lastActionNote = "Voice Control Verified Off"
            } else {
                lastActionNote = nil
            }
        }
    }

    private func runVoiceControlQuery() {
        Task {
            let outcome = await session.queryVoiceControlState()
            if case .readState(let reported) = outcome {
                lastActionNote = "Voice Control: \(reported.label)"
            } else {
                lastActionNote = nil
            }
        }
    }
}
