import OpenCineMulticam
import StageCamKit
import SwiftUI

/// Standalone dark-auditorium sheet for Phase 3 pre-roll OpenCine `TimecodeJam` and the
/// guardrailed `LiveDirectorService`. Never exposes any stop-recording control.
struct LiveDirectorSheet: View {
    let store: StageControllerStore
    var onOpenWoodstockDirector: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    @State private var selectedMode: TimecodeJamMode = .freeRun
    @State private var selectedStartIndex: Int = TimecodeJamStart.presets.count - 1
    @State private var switchReason: String = "Stage cue"

    private var jamService: TimecodeJamService { store.timecodeJam }
    private var director: LiveDirectorService { store.liveDirector }

    var body: some View {
        NavigationStack {
            Form {
                timecodeJamSection
                liveDirectorSection
                if !director.loggedCues.isEmpty {
                    cueLogSection
                }
            }
            .consoleFormStyle(dimmed: store.isAuditoriumDimActive)
            .navigationTitle("Timecode Jam & Director Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                selectedMode = jamService.mode
                if let idx = TimecodeJamStart.presets.firstIndex(of: jamService.start) {
                    selectedStartIndex = idx
                }
                await jamService.refreshReadiness()
            }
        }
        .preferredColorScheme(.dark)
    }

    private var timecodeJamSection: some View {
        Section {
            Picker("Run Mode", selection: $selectedMode) {
                ForEach(TimecodeJamMode.allCases, id: \.self) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            Picker("Start Origin", selection: $selectedStartIndex) {
                ForEach(Array(TimecodeJamStart.presets.enumerated()), id: \.offset) { idx, preset in
                    Text(preset.label).tag(idx)
                }
            }

            if !jamService.lastReadiness.isEmpty {
                ForEach(jamService.lastReadiness) { snapshot in
                    HStack {
                        Text(snapshot.camera.name)
                            .font(.caption.weight(.medium))
                            .consoleTailTruncatingLabel()
                        Spacer()
                        Text(snapshot.detail ?? (snapshot.camera.readiness.reason ?? "Ready"))
                            .font(.caption2)
                            .foregroundStyle(snapshot.camera.readiness == .ready ? .green : .secondary)
                    }
                }
            }

            Button {
                let chosenStart = TimecodeJamStart.presets[selectedStartIndex]
                Task {
                    jamService.mode = selectedMode
                    jamService.start = chosenStart
                    _ = await jamService.jamAllReady(mode: selectedMode, start: chosenStart)
                }
            } label: {
                HStack {
                    Spacer()
                    Label(
                        jamService.isJamming ? "Jamming Cameras…" : "Pre-Roll Timecode Jam",
                        systemImage: "clock.arrow.2.circlepath"
                    )
                    .font(.subheadline.weight(.bold))
                    Spacer()
                }
                .frame(minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(ConsolePalette.steelInteractive)
            .disabled(jamService.isJamming)

            if let record = jamService.lastSidecarRecord {
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.summary)
                        .font(.subheadline.weight(.semibold))
                    ForEach(record.cameras) { cam in
                        HStack {
                            Text(cam.nickname)
                                .font(.caption.weight(.medium))
                                .consoleTailTruncatingLabel()
                            Spacer()
                            Text(cam.detail)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(cam.status == .verified ? .green : .secondary)
                        }
                    }
                }
            }

            if let drift = jamService.lastDriftSummary {
                HStack {
                    Label("Drift", systemImage: "waveform.path.ecg")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Text(drift.summaryLine)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(drift.worstSeverity == .nominal ? .green : .orange)
                }
            }
        } header: {
            Text("Pre-Roll Timecode Jam (OpenCine)")
        } footer: {
            Text("Blocked automatically on recording, unknown-state, offline, or unverified cameras.")
        }
        .consoleFormRow()
    }

    private var liveDirectorSection: some View {
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(director.isActive ? (director.isPaused ? "Paused" : "Active") : "Standby")
                        .font(.headline)
                        .foregroundStyle(
                            director.isActive
                                ? (director.isPaused ? ConsolePalette.amberText : ConsolePalette.emeraldText)
                                : .secondary
                        )
                    if let safety = director.safetyWideEndpoint {
                        Text("Safety Wide Lock: \(safety.angleDisplayName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Designate a healthy wide safety angle before enabling.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if director.isActive {
                    Button {
                        if director.isPaused {
                            director.resume()
                        } else {
                            director.pause()
                        }
                    } label: {
                        Text(director.isPaused ? "Resume" : "Pause")
                            .consoleSingleLinePill()
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    Button {
                        director.deactivate()
                    } label: {
                        Text("Disable")
                            .consoleSingleLinePill()
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button {
                        _ = director.activate()
                    } label: {
                        Text("Enable")
                            .consoleSingleLinePill()
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(ConsolePalette.steelInteractive)
                }
            }

            if let onOpenWoodstockDirector, !director.endpoints.isEmpty {
                Button {
                    if !director.isActive {
                        _ = director.activate()
                    }
                    store.virtualSwitcher.setDirectorModeActive(true)
                    dismiss()
                    onOpenWoodstockDirector()
                } label: {
                    Label("Open Live Switcher in Woodstock", systemImage: "rectangle.split.2x2.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(ConsolePalette.crimsonTally)
            }

            if !director.endpoints.isEmpty {
                Picker(
                    "Wide Safety Angle",
                    selection: Binding<UUID?>(
                        get: { director.safetyWideCameraID },
                        set: { newID in
                            _ = director.setSafetyWideCamera(newID)
                        }
                    )
                ) {
                    if !director.isActive {
                        Text("Auto-select Wide").tag(Optional<UUID>.none)
                    }
                    ForEach(director.endpoints, id: \.cameraID) { endpoint in
                        Text(endpoint.angleDisplayName).tag(Optional(endpoint.cameraID))
                    }
                }
            }

            if director.isActive {
                Toggle(
                    "Hold on Wide Safety Angle",
                    isOn: Binding(
                        get: { director.isSafetyLockEngaged },
                        set: { engaged in
                            _ = director.setSafetyLockEngaged(engaged)
                        }
                    )
                )

                TextField("Cue Reason", text: $switchReason)

                ForEach(director.endpoints, id: \.cameraID) { endpoint in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(endpoint.angleDisplayName)
                                    .font(.subheadline.weight(.medium))
                                    .consoleTailTruncatingLabel()
                                if endpoint.cameraID == director.safetyWideCameraID {
                                    Text("SAFETY")
                                        .font(.caption2.weight(.bold))
                                        .consoleSingleLinePill()
                                        .foregroundStyle(ConsolePalette.steelHighlight)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(ConsolePalette.steelInteractive.opacity(0.26), in: Capsule())
                                }
                                if endpoint.cameraID == director.activeProgramCameraID {
                                    Text("PGM")
                                        .font(.caption2.weight(.bold))
                                        .consoleSingleLinePill()
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(ConsolePalette.crimsonTally, in: Capsule())
                                } else if endpoint.cameraID == store.virtualSwitcher.previewCameraID {
                                    Text("PVW")
                                        .font(.caption2.weight(.bold))
                                        .consoleSingleLinePill()
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(ConsolePalette.emeraldReady, in: Capsule())
                                }
                            }
                            Text(endpoint.linkStatus.isConnected ? "Connected · \(endpoint.linkHealth.rawValue)" : "Offline")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            Task {
                                _ = await director.requestAngleSwitch(
                                    to: endpoint.cameraID,
                                    reason: switchReason
                                )
                            }
                        } label: {
                            Text("Cut")
                                .consoleSingleLinePill()
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .disabled(director.isPaused || director.isSwitchInFlight)
                    }
                }
            }

            if let outcome = director.lastOutcome, let reason = outcome.blockReason {
                Text(reason.summary)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("Guardrailed Live Director")
        } footer: {
            Text("Structurally incapable of stopping recording. Keeps a locked wide safety angle and logs every cut to take.fcpxml.")
        }
        .consoleFormRow()
    }

    private var cueLogSection: some View {
        Section {
            ForEach(director.loggedCues.reversed()) { cue in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(cue.fcpxmlMarkerValue)
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Text(String(format: "%.1fs", cue.elapsedSeconds))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Text(cue.reason)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Logged Switching Cues (\(director.loggedCues.count))")
                .monospacedDigit()
        }
        .consoleFormRow()
    }
}
