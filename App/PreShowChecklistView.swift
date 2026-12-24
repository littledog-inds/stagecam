import StageCamKit
import SwiftUI

/// Dark-auditorium Pre-Show Kit Readiness Checklist & SMPTE 12M LTC Audio Sync Chirp generator.
/// Strictly advisory: surfaces unready cameras and manual checks clearly without ever blocking
/// manual or group recording.
struct PreShowChecklistView: View {
    let store: StageControllerStore
    let checklistSession: PreShowChecklistSession = .shared

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var selectedFrameRate: LTCFrameRate = .fps30
    @State private var chirpDurationSeconds: Double = LTCGenerator.defaultDurationSeconds
    @State private var operatorSelectedFrameRate = false
    @State private var ltcPlayer = LTCAudioPlayer()
    @State private var voiceControlOutcomeMessages: [UUID: String] = [:]
    @State private var showingVenueSoundCheckSheet = false

    private var currentCameraIDs: Set<UUID> {
        Set(store.orderedSessions.map(\.cameraID))
    }

    private var action6Sessions: [DJIStationSession] {
        store.action6Sessions
    }

    private var hasEligibleAction6ForVoiceControl: Bool {
        action6Sessions.contains { session in
            session.linkStatus.isConnected
                && session.telemetry.recording.isConfirmedStopped
                && !session.isCommandInFlight
                && !session.isControlCommandInFlight
                && !session.isTestingCapabilities
        }
    }

    private var activeManualChecks: Set<PreShowManualCheck> {
        checklistSession.activeConfirmations(for: currentCameraIDs)
    }

    private var frameRateBinding: Binding<LTCFrameRate> {
        Binding(
            get: { selectedFrameRate },
            set: { newValue in
                operatorSelectedFrameRate = true
                selectedFrameRate = newValue
            }
        )
    }

    private var report: PreShowChecklistReport {
        PreShowChecklistEvaluator.evaluate(
            store: store,
            confirmedManualChecks: activeManualChecks
        )
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    statusIcon(for: report.overallStatus)
                        .font(.title2)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(bannerTitle(for: report.overallStatus))
                            .font(.headline)
                        Text(report.summaryLine)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    statusPill(for: report.overallStatus)
                }
                .padding(.vertical, 4)
            } footer: {
                Text("Advisory only — never blocks emergency manual or group recording.")
            }

            Section {
                TimelineView(.periodic(from: .now, by: 1.0 / 15.0)) { context in
                    let liveTC = SMPTETimecode.fromDate(context.date, frameRate: selectedFrameRate)
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("LIVE TIME-OF-DAY LTC")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(liveTC.formatted)
                                .font(.title2.monospacedDigit().weight(.bold))
                                .foregroundStyle(ltcPlayer.isPlaying ? .green : .primary)
                        }
                        Spacer()
                        Text(selectedFrameRate.displayLabel)
                            .font(.caption.monospaced().weight(.semibold))
                            .consoleSingleLinePill()
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.08), in: Capsule())
                    }
                }

                Picker("Frame Rate", selection: frameRateBinding) {
                    ForEach(LTCFrameRate.allCases) { rate in
                        Text(rate.displayLabel).tag(rate)
                    }
                }
                .pickerStyle(.segmented)

                Picker("Chirp Duration", selection: $chirpDurationSeconds) {
                    Text("2s").tag(2.0)
                    Text("3s").tag(3.0)
                    Text("5s").tag(5.0)
                }
                .pickerStyle(.segmented)

                Button {
                    if ltcPlayer.isPlaying {
                        ltcPlayer.stop()
                    } else {
                        ltcPlayer.playChirp(
                            frameRate: selectedFrameRate,
                            durationSeconds: chirpDurationSeconds
                        )
                    }
                } label: {
                    HStack {
                        Spacer()
                        Label(
                            ltcPlayer.isPlaying
                                ? "Stop LTC Sync Chirp"
                                : "Play \(Int(chirpDurationSeconds))s LTC Sync Chirp",
                            systemImage: ltcPlayer.isPlaying ? "stop.fill" : "waveform.circle.fill"
                        )
                        .font(.headline)
                        Spacer()
                    }
                    .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(ltcPlayer.isPlaying ? .red : .indigo)

                LabeledContent("Audio Output", value: ltcPlayer.activeOutputRouteDescription)
                    .font(.caption)

                if let start = ltcPlayer.lastChirpStartTimecode,
                   let end = ltcPlayer.lastChirpEndTimecode,
                   let rate = ltcPlayer.lastChirpFrameRate
                {
                    let statusTag: String = if ltcPlayer.isPlaying {
                        "Playing…"
                    } else if ltcPlayer.lastChirpDidComplete {
                        "Completed"
                    } else {
                        "Stopped"
                    }
                    LabeledContent("Last Chirp (\(statusTag))") {
                        Text("\(start.formatted) → \(end.formatted) (\(rate.displayLabel))")
                            .font(.caption.monospaced())
                            .foregroundStyle(ltcPlayer.lastChirpDidComplete ? Color.secondary : Color.orange)
                    }
                }

                if let err = ltcPlayer.lastError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            } header: {
                Text("SMPTE 12M LTC Audio Sync Chirp")
            } footer: {
                Text("Synthesizes 48 kHz biphase-mark SMPTE 12M audio at −12 dBFS headroom. Play before the first piece and after bows while the auditorium is quiet.")
            }

            Section {
                Button {
                    ltcPlayer.stop()
                    showingVenueSoundCheckSheet = true
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "waveform.and.mic")
                            .font(.title3)
                            .foregroundStyle(ConsolePalette.steelHighlight)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Sound Check & Venue Audio Presets")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(
                                store.kit.venueAudioPresets.isEmpty
                                    ? "Measure room dB, check camera PPM meters, and save venue presets."
                                    : "\(store.kit.venueAudioPresets.count) saved venue preset\(store.kit.venueAudioPresets.count == 1 ? "" : "s") · live iPad dB & camera PPM check"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.forward")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .consoleAccessibleRowHitTarget()
                }
                .buttonStyle(.plain)
            } header: {
                Text("Venue Audio & Sound Check")
            }

            Section("Automated Kit Checks") {
                ForEach(report.automatedItems) { item in
                    HStack(alignment: .top, spacing: 10) {
                        statusIcon(for: item.status)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.subheadline.weight(.semibold))
                            Text(item.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        statusPill(for: item.status)
                    }
                    .padding(.vertical, 2)
                }
            }

            if !action6Sessions.isEmpty {
                action6VoiceControlSection
            }

            if !report.cameraStatuses.isEmpty {
                Section {
                    ForEach(report.cameraStatuses) { cam in
                        HStack(alignment: .top, spacing: 10) {
                            statusIcon(for: cam.status)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(cam.nickname)
                                        .font(.subheadline.weight(.semibold))
                                        .consoleTailTruncatingLabel()
                                    Text(cam.modelName)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .consoleTailTruncatingLabel()
                                }
                                Text(cam.issues.isEmpty ? "Connected, verified, battery & storage healthy." : cam.issues.joined(separator: " · "))
                                    .font(.caption)
                                    .foregroundStyle(cam.issues.isEmpty ? .secondary : statusColor(for: cam.status))
                            }
                            Spacer(minLength: 8)
                            statusPill(for: cam.status)
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("Camera Readiness (\(report.cameraStatuses.count))")
                        .monospacedDigit()
                }
            }

            Section {
                ForEach(PreShowManualCheck.allCases) { check in
                    let isConfirmed = activeManualChecks.contains(check)
                    Button {
                        checklistSession.toggle(check, for: currentCameraIDs)
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: isConfirmed ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isConfirmed ? .green : .orange)
                                .font(.title3)
                                .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(check.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text(check.guidance)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 4)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isConfirmed ? .isSelected : [])
                    .accessibilityValue(isConfirmed ? "Confirmed" : "Not confirmed")
                }

                if !activeManualChecks.isEmpty {
                    Button(role: .destructive) {
                        checklistSession.reset()
                    } label: {
                        Text("Reset Manual Checks")
                            .font(.caption.weight(.semibold))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                }
            } header: {
                Text("Operator Physical Checks")
            } footer: {
                Text("Confirm physical items StageCam cannot read over Wi-Fi or Bluetooth.")
            }
        }
        .consoleFormStyle(dimmed: store.isAuditoriumDimActive)
        .navigationTitle("Pre-Show & Sync")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            ltcPlayer.refreshOutputRoute()
            if !operatorSelectedFrameRate {
                selectedFrameRate = LTCFrameRate.recommended(for: store.frameRateAudit)
            }
        }
        .onChange(of: store.frameRateAudit) { _, newAudit in
            if !operatorSelectedFrameRate {
                selectedFrameRate = LTCFrameRate.recommended(for: newAudit)
            }
        }
        .onDisappear {
            ltcPlayer.stop()
        }
        .sheet(isPresented: $showingVenueSoundCheckSheet) {
            VenueSoundCheckView(store: store)
        }
        .preferredColorScheme(.dark)
    }

    private func bannerTitle(for status: PreShowCheckStatus) -> String {
        switch status {
        case .ready: "Ready for Showtime"
        case .warning: "Review Before Showtime"
        case .notReady: "Action Recommended"
        }
    }

    private func statusColor(for status: PreShowCheckStatus) -> Color {
        switch status {
        case .ready: .green
        case .warning: .orange
        case .notReady: .red
        }
    }

    @ViewBuilder
    private func statusIcon(for status: PreShowCheckStatus) -> some View {
        switch status {
        case .ready:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .warning:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        case .notReady:
            Image(systemName: "xmark.octagon.fill")
                .foregroundStyle(.red)
        }
    }

    private func statusPill(for status: PreShowCheckStatus) -> some View {
        Text(status.badgeLabel)
            .font(.caption2.weight(.semibold))
            .consoleSingleLinePill()
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(statusColor(for: status).opacity(0.18), in: Capsule())
            .foregroundStyle(statusColor(for: status))
    }

    // MARK: - Action 6 Voice Control Pre-Show Safety (separate from LED/beep stealth)

    @ViewBuilder
    private var action6VoiceControlSection: some View {
        Section {
            ForEach(action6Sessions) { session in
                action6VoiceControlRow(for: session)
            }
            action6VoiceControlControlsRow
            if let summary = store.lastVoiceControlSummary {
                action6VoiceControlSummaryRow(summary)
            }
        } header: {
            Text("Action 6 Voice Control Safety")
        } footer: {
            Text("Wire-confirmed Action 6 (0x0018) kill-switch (0x02/0x8E PID 0x000A = 00). Prevents 'Stop Recording' or 'Shut Down' voice triggers during a show. Separate from LED/beep stealth; strictly pre-roll only (requires STOPPED).")
        }
    }

    @ViewBuilder
    private func action6VoiceControlRow(for session: DJIStationSession) -> some View {
        let canDisable = session.linkStatus.isConnected
            && session.telemetry.recording.isConfirmedStopped
            && !session.isCommandInFlight
            && !session.isControlCommandInFlight
            && !session.isTestingCapabilities
            && !store.isApplyingVoiceControlKillSwitch
        let errorMessage = voiceControlOutcomeMessages[session.cameraID] ?? session.controlError

        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.camera.nickname)
                            .font(.subheadline.weight(.semibold))
                            .consoleTailTruncatingLabel()
                        Text("Prevents 'Stop Recording'/'Shut Down' voice triggers")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    voiceControlStatusPill(for: session)
                    action6DisableButton(for: session, canDisable: canDisable)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(session.camera.nickname)
                            .font(.subheadline.weight(.semibold))
                            .consoleTailTruncatingLabel()
                        Spacer(minLength: 6)
                        voiceControlStatusPill(for: session)
                    }
                    Text("Prevents 'Stop Recording'/'Shut Down' voice triggers")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    action6DisableButton(for: session, canDisable: canDisable)
                }
            }

            if let errorMessage, !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 2)
    }

    private func action6DisableButton(for session: DJIStationSession, canDisable: Bool) -> some View {
        Button {
            Task {
                let outcome = await session.disableVoiceControl()
                if outcome == .confirmedOff {
                    voiceControlOutcomeMessages.removeValue(forKey: session.cameraID)
                } else if let msg = outcome.userMessage {
                    voiceControlOutcomeMessages[session.cameraID] = msg
                }
            }
        } label: {
            Text("Disable")
                .font(.caption.weight(.semibold))
                .consoleSingleLinePill()
                .frame(minWidth: 44, minHeight: 44)
                .padding(.horizontal, 6)
        }
        .buttonStyle(.bordered)
        .disabled(!canDisable)
        .accessibilityLabel("Disable Voice Control on \(session.camera.nickname)")
    }

    @ViewBuilder
    private func voiceControlStatusPill(for session: DJIStationSession) -> some View {
        let (label, color): (String, Color) = {
            if !session.linkStatus.isConnected {
                return ("Offline", .secondary)
            }
            if session.telemetry.recording.isConfirmedRecording {
                return ("REC Locked", .red)
            }
            if !session.telemetry.recording.isConfirmedStopped {
                return ("State Unknown", .orange)
            }
            switch session.voiceControlState {
            case .off:
                return ("Off (Safe)", .green)
            case .on:
                return ("On (Risk)", .red)
            case nil:
                return ("Unverified", .orange)
            }
        }()

        Text(label)
            .font(.caption2.weight(.semibold))
            .consoleSingleLinePill()
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    @ViewBuilder
    private var action6VoiceControlControlsRow: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))
        layout {
            Button {
                Task {
                    voiceControlOutcomeMessages.removeAll()
                    _ = await store.disableAction6VoiceControl()
                }
            } label: {
                Label(
                    store.isApplyingVoiceControlKillSwitch
                        ? "Disabling Voice Control…"
                        : "Disable Voice Control on Action 6",
                    systemImage: "mic.slash.fill"
                )
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .disabled(store.isApplyingVoiceControlKillSwitch || !hasEligibleAction6ForVoiceControl)

            Button {
                Task {
                    voiceControlOutcomeMessages.removeAll()
                    await store.queryAction6VoiceControl()
                }
            } label: {
                Label("Check", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.semibold))
                    .consoleSingleLinePill()
                    .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .disabled(store.isApplyingVoiceControlKillSwitch || !hasEligibleAction6ForVoiceControl)
        }
    }

    @ViewBuilder
    private func action6VoiceControlSummaryRow(_ summary: DJIVoiceControlBatchSummary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(summary.summaryText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(summary.isFullSuccess ? .green : .orange)
                Spacer()
                Button {
                    store.dismissVoiceControlSummary()
                } label: {
                    Text("Dismiss")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .consoleAccessibleHitTarget()
                }
            }
            if let detail = summary.detailText {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
