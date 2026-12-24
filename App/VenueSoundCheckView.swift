import StageCamKit
import SwiftUI

/// Dark-auditorium Sound Check & Named Venue Audio Presets sheet combining:
/// 1. Opt-in on-iPad Ambient Decibel Reader (`AVAudioEngine` `.measurement` mode, in-memory only)
/// 2. 10–15 second multi-camera live PPM Sound Check sampler & normalizer
/// 3. One-tap verified DJI pre-roll audio DSP push with hard recording-safety guard & readback
/// 4. Named Venue Audio Presets persisted in `ShowKit` (e.g., `"Belching Beaver"`)
struct VenueSoundCheckView: View {
    let store: StageControllerStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    @State private var ambientMonitor = AmbientDecibelMonitor()
    @State private var sampleDurationSeconds: Int = 12
    @State private var isSamplingCameras = false
    @State private var samplingElapsedSeconds: Double = 0
    @State private var samplingTask: Task<Void, Never>?
    @State private var sampler = VenueSoundCheckSampler()
    @State private var recommendation: SoundCheckRecommendation?
    @State private var editingPreset: VenueAudioPreset?
    @State private var pendingDeletePreset: VenueAudioPreset?

    private var isDimmed: Bool { store.isAuditoriumDimActive }

    private var connectedCameras: [ManagedCameraSession] {
        store.allOrderedSessions.filter { $0.linkStatus.isConnected }
    }

    private var connectedRecordingOrUnknownNames: [String] {
        connectedCameras.compactMap { session in
            if session.telemetry.recording.isConfirmedRecording {
                return "\(session.camera.nickname) (REC)"
            }
            if !session.telemetry.recording.isConfirmedStopped {
                return "\(session.camera.nickname) (State Unknown)"
            }
            return nil
        }
    }

    private var canApplyVerifiedAudio: Bool {
        !store.isApplyingVenueAudioPreset
            && !store.isGroupCommandInFlight
            && connectedRecordingOrUnknownNames.isEmpty
            && connectedCameras.contains {
                if case .dji = $0 { return true }
                return false
            }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    ambientDecibelCard
                    cameraSoundCheckCard
                    if let activeRec = effectiveRecommendation {
                        recommendationCard(activeRec)
                    }
                    if let applyResult = store.lastVenueAudioPresetResult {
                        applyResultBanner(applyResult)
                    }
                    venuePresetsCard
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(ConsolePalette.canvas.ignoresSafeArea())
            .tint(ConsolePalette.interactiveTint(dimmed: isDimmed))
            .navigationTitle("Sound Check & Audio Presets")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $editingPreset) { draft in
                VenueAudioPresetEditorSheet(store: store, initialPreset: draft)
            }
            .confirmationDialog(
                "Delete Venue Audio Preset?",
                isPresented: Binding(
                    get: { pendingDeletePreset != nil },
                    set: { if !$0 { pendingDeletePreset = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let target = pendingDeletePreset {
                    Button("Delete \"\(target.name)\"", role: .destructive) {
                        _ = store.deleteVenueAudioPreset(target.id)
                        pendingDeletePreset = nil
                    }
                }
                Button("Cancel", role: .cancel) {
                    pendingDeletePreset = nil
                }
            } message: {
                if let target = pendingDeletePreset {
                    Text("Removes \"\(target.name)\" and its saved gain notes from this show kit.")
                }
            }
        }
        .preferredColorScheme(.dark)
        .onChange(of: ambientMonitor.isListening || isSamplingCameras) { _, active in
            store.setSoundCheckActive(active)
        }
        .onChange(of: scenePhase) { _, newPhase in
            // Only stop on true background transition — `.inactive` occurs transiently while iOS
            // displays the first-run Microphone permission alert and must not cancel `start()`.
            if newPhase == .background {
                ambientMonitor.handleEnteredBackground()
                stopCameraSampling(produceRecommendation: false)
                store.setSoundCheckActive(false)
            }
        }
        .onDisappear {
            ambientMonitor.stop()
            stopCameraSampling(produceRecommendation: false)
            store.setSoundCheckActive(false)
        }
    }

    /// Returns the explicit sampled recommendation, or synthesizes a live ambient-only preview
    /// strictly while the iPad Ambient Decibel Reader is actively listening.
    private var effectiveRecommendation: SoundCheckRecommendation? {
        if let recommendation { return recommendation }
        if ambientMonitor.isListening, let ambient = ambientMonitor.currentReading {
            return VenueAudioSoundCheckAdvisor.recommend(
                cameras: [],
                ambientReading: ambient,
                windRumbleDetected: ambient.windRumbleDetected
            )
        }
        return nil
    }

    // MARK: - 1. iPad Ambient Decibel Reader Card

    @ViewBuilder
    private var ambientDecibelCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Label("IPAD AMBIENT DECIBEL READER", systemImage: "waveform.and.mic")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .tracking(0.6)
                Spacer()
                ambientStateBadge
            }

            ambientReadoutHero
            ambientMeterBar
            ambientControlsRow
            ambientCalibrationRow
            ambientStateNotice

            Text(AmbientDecibelMonitor.estimatedDisclosure)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .background(
            ConsolePalette.cardFill(dimmed: isDimmed),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(ConsolePalette.hairline, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var ambientStateBadge: some View {
        if let reading = ambientMonitor.currentReading, ambientMonitor.isListening {
            loudnessPill(reading.loudnessClass)
        } else {
            let (label, color): (String, Color) = {
                switch ambientMonitor.state {
                case .idle: ("Standby", .secondary)
                case .starting: ("Starting…", ConsolePalette.steelHighlight)
                case .listening: ("Listening", ConsolePalette.emeraldText)
                case .pausedForLTC: ("Paused for LTC", ConsolePalette.amberText)
                case .permissionDenied: ("Mic Off", ConsolePalette.amberText)
                case .unavailable: ("Unavailable", ConsolePalette.amberText)
                }
            }()
            Text(label)
                .font(.caption2.weight(.semibold))
                .consoleSingleLinePill()
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(color.opacity(0.18), in: Capsule())
                .foregroundStyle(color)
        }
    }

    @ViewBuilder
    private var ambientReadoutHero: some View {
        let reading = ambientMonitor.currentReading
        let splText = reading.map { String(format: "%.1f", $0.estimatedSPLdB) } ?? "--.-"
        let peakText = ambientMonitor.peakHoldSPLdB.map { String(format: "%.1f dB", $0) } ?? "--.- dB"

        HStack(alignment: .lastTextBaseline, spacing: 12) {
            HStack(alignment: .lastTextBaseline, spacing: 6) {
                Text(splText)
                    .font(.system(size: 42, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: splText)
                    .foregroundStyle(reading.map { loudnessColor($0.loudnessClass) } ?? .secondary)
                Text("dB SPL (est.)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Estimated ambient room level")
            .accessibilityValue(
                reading.map {
                    "\(String(format: "%.0f", $0.estimatedSPLdB)) decibels, \($0.loudnessClass.label)"
                } ?? "Not measuring"
            )

            Spacer()

            VStack(alignment: .trailing, spacing: 6) {
                HStack(spacing: 6) {
                    Text("PEAK")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                    Text(peakText)
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                }
                if reading?.windRumbleDetected == true {
                    Label("Wind / Rumble", systemImage: "wind")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(ConsolePalette.amberWarning.opacity(0.2), in: Capsule())
                        .foregroundStyle(ConsolePalette.amberText)
                }
            }
        }
    }

    @ViewBuilder
    private var ambientMeterBar: some View {
        let spl = ambientMonitor.currentReading?.estimatedSPLdB ?? 30.0
        let peak = ambientMonitor.peakHoldSPLdB
        let normalizedLevel = min(max((spl - 30.0) / 85.0, 0.0), 1.0)
        let normalizedPeak = peak.map { min(max(($0 - 30.0) / 85.0, 0.0), 1.0) }
        let barColor = ambientMonitor.currentReading.map { loudnessColor($0.loudnessClass) }
            ?? ConsolePalette.offlineNeutral

        VStack(spacing: 4) {
            GeometryReader { geo in
                let width = geo.size.width
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(ConsolePalette.elevatedSurface)
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(barColor)
                        .frame(width: max(4, width * normalizedLevel))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: normalizedLevel)

                    if let peakFrac = normalizedPeak, peakFrac > 0.02 {
                        Rectangle()
                            .fill(Color.white.opacity(0.85))
                            .frame(width: 2)
                            .offset(x: max(0, min(width - 2, width * peakFrac)))
                    }
                }
            }
            .frame(height: 10)
            .accessibilityHidden(true)

            HStack {
                Text("30 dB")
                Spacer()
                Text("60")
                Spacer()
                Text("80")
                Spacer()
                Text("96")
                Spacer()
                Text("115+")
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var ambientControlsRow: some View {
        HStack(spacing: 10) {
            Button {
                if ambientMonitor.isListening || ambientMonitor.state == .starting {
                    ambientMonitor.stop()
                } else {
                    Task { await ambientMonitor.start() }
                }
            } label: {
                Label(
                    ambientMonitor.isListening ? "Stop Listening" : "Start Listening",
                    systemImage: ambientMonitor.isListening ? "mic.slash.fill" : "mic.fill"
                )
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(
                ambientMonitor.isListening
                    ? ConsolePalette.neutralTransportFill
                    : ConsolePalette.interactiveTint(dimmed: isDimmed)
            )
            .accessibilityLabel(ambientMonitor.isListening ? "Stop iPad ambient decibel reader" : "Start iPad ambient decibel reader")

            Button {
                ambientMonitor.resetPeakHold()
            } label: {
                Label("Reset Peak", systemImage: "arrow.counterclockwise")
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44)
            }
            .buttonStyle(.bordered)
            .disabled(ambientMonitor.peakHoldSPLdB == nil)
            .accessibilityLabel("Reset ambient peak hold")
        }
    }

    @ViewBuilder
    private var ambientCalibrationRow: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Calibration Offset")
                    .font(.caption.weight(.semibold))
                Text(String(format: "%+.1f dB", ambientMonitor.calibrationOffsetDB))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Stepper(
                "Calibration Offset",
                value: $ambientMonitor.calibrationOffsetDB,
                in: AmbientDecibelMonitor.minCalibrationOffsetDB...AmbientDecibelMonitor.maxCalibrationOffsetDB,
                step: 0.5
            )
            .labelsHidden()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            ConsolePalette.elevatedSurface,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }

    @ViewBuilder
    private var ambientStateNotice: some View {
        switch ambientMonitor.state {
        case .permissionDenied:
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(ConsolePalette.amberText)
                Text("iPad microphone access is off. Camera-meter Sound Check and Venue Audio Presets remain fully available, or enable Microphone in iPad Settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .pausedForLTC:
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "waveform.circle.fill")
                    .foregroundStyle(ConsolePalette.amberText)
                Text("Paused while SMPTE LTC sync chirp plays so audio sessions never collide. Resumes automatically when finished.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .unavailable(let detail):
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(ConsolePalette.amberText)
                Text("Ambient mic unavailable (\(detail)). Using camera PPM meters only.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        default:
            EmptyView()
        }
    }

    // MARK: - 2. Camera-Meter Sound Check Section

    @ViewBuilder
    private var cameraSoundCheckCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Label("CAMERA-METER SOUND CHECK", systemImage: "dial.medium.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .tracking(0.6)
                Spacer()
                if isSamplingCameras {
                    let remaining = max(0, sampleDurationSeconds - Int(samplingElapsedSeconds.rounded(.down)))
                    Text("Sampling · \(remaining)s")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .consoleSingleLinePill()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(ConsolePalette.steelInteractive.opacity(0.24), in: Capsule())
                        .foregroundStyle(ConsolePalette.steelHighlight)
                } else {
                    Text("\(connectedCameras.count) online")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .consoleSingleLinePill()
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 10) {
                Picker("Window", selection: $sampleDurationSeconds) {
                    Text("10s").tag(10)
                    Text("12s").tag(12)
                    Text("15s").tag(15)
                }
                .pickerStyle(.segmented)
                .disabled(isSamplingCameras)
                .frame(maxWidth: 180)

                Button {
                    if isSamplingCameras {
                        stopCameraSampling(produceRecommendation: true)
                    } else {
                        startCameraSampling()
                    }
                } label: {
                    Label(
                        isSamplingCameras ? "Finish & Analyze" : "Sample \(sampleDurationSeconds)s Check",
                        systemImage: isSamplingCameras ? "checkmark.circle.fill" : "waveform.path.ecg"
                    )
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(
                    isSamplingCameras
                        ? ConsolePalette.emeraldReady
                        : ConsolePalette.interactiveTint(dimmed: isDimmed)
                )
                .disabled(connectedCameras.isEmpty && !ambientMonitor.isListening)
            }

            if isSamplingCameras {
                ProgressView(value: min(samplingElapsedSeconds / Double(sampleDurationSeconds), 1.0))
                    .tint(ConsolePalette.steelHighlight)
            }

            if connectedCameras.isEmpty {
                Text("No cameras connected yet. Start the iPad Ambient Decibel Reader above to measure room loudness and build a venue preset before load-in.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                cameraSoundCheckRows
            }
        }
        .padding(16)
        .background(
            ConsolePalette.cardFill(dimmed: isDimmed),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(ConsolePalette.hairline, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var cameraSoundCheckRows: some View {
        let assessmentByID: [UUID: CameraMeterSampleSummary] = Dictionary(
            uniqueKeysWithValues: (recommendation?.cameraAssessments ?? []).map { ($0.cameraID, $0) }
        )

        VStack(spacing: 8) {
            ForEach(connectedCameras) { session in
                let assessment = assessmentByID[session.cameraID]
                let livePeak = [
                    session.audioLevels?.leftDBFS,
                    session.audioLevels?.rightDBFS,
                    session.audioLevels?.leftPeakDBFS,
                    session.audioLevels?.rightPeakDBFS,
                ].compactMap { $0 }.max()

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(session.camera.nickname)
                                .font(.subheadline.weight(.semibold))
                                .consoleTailTruncatingLabel()
                            Text(session.camera.modelName)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .consoleTailTruncatingLabel()
                        }
                        Spacer()
                        if let assessment {
                            if let peak = assessment.peakDBFS {
                                Text(String(format: "Peak %.1f dBFS", peak))
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.primary)
                            }
                            cameraStatusPill(assessment.status)
                        } else if let livePeak {
                            Text(String(format: "%.1f dBFS", livePeak))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            Text("No PPM")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let assessment {
                        Text(assessment.gainGuidance)
                            .font(.caption)
                            .foregroundStyle(assessment.status == .optimal ? .secondary : cameraStatusColor(assessment.status))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(12)
                .background(
                    ConsolePalette.elevatedSurface,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
            }
        }
    }

    // MARK: - 3. Suggest & Normalize Card

    @ViewBuilder
    private func recommendationCard(_ rec: SoundCheckRecommendation) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label("SUGGEST & NORMALIZE", systemImage: "wand.and.stars")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .tracking(0.6)
                Spacer()
                loudnessPill(rec.overallLoudness)
            }

            Text(rec.rationale)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            recommendationDSPPills(rec)

            if !connectedRecordingOrUnknownNames.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(ConsolePalette.crimsonBadge)
                    Text("Pre-roll apply locked while connected cameras are recording or unknown: \(connectedRecordingOrUnknownNames.joined(separator: ", ")).")
                        .font(.caption)
                        .foregroundStyle(ConsolePalette.amberText)
                }
            }

            HStack(spacing: 10) {
                Button {
                    let transientPreset = rec.makePreset(name: "Sound Check")
                    Task { _ = await store.applyVenueAudioPreset(transientPreset) }
                } label: {
                    Label(
                        store.isApplyingVenueAudioPreset ? "Applying…" : "Suggest & Apply Audio Settings",
                        systemImage: "slider.horizontal.3"
                    )
                    .font(.subheadline.weight(.bold))
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(ConsolePalette.emeraldReady)
                .disabled(!canApplyVerifiedAudio)

                Button {
                    editingPreset = rec.makePreset(name: "")
                } label: {
                    Label("Save Venue…", systemImage: "bookmark.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(16)
        .background(
            ConsolePalette.cardFill(dimmed: isDimmed),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(ConsolePalette.emeraldBorder.opacity(0.45), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func recommendationDSPPills(_ rec: SoundCheckRecommendation) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                dspChip("Channel", rec.audioChannel.label)
                dspChip("Vocal Boost", rec.vocalBoostEnabled ? "On" : "Off")
                dspChip("Wind NR", rec.windNoiseReductionEnabled ? "On" : "Off")
                if let dir = rec.directionalAudio {
                    dspChip("Directional", dir.label)
                }
                if let amb = rec.observedAmbientDB {
                    dspChip("Ambient", String(format: "%.0f dB est.", amb))
                }
            }
        }
    }

    private func dspChip(_ title: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .consoleSingleLinePill()
            Text(value)
                .font(.caption2.weight(.bold))
                .foregroundStyle(.primary)
                .consoleSingleLinePill()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(ConsolePalette.elevatedSurface, in: Capsule())
    }

    // MARK: - 4. Apply Result Banner

    @ViewBuilder
    private func applyResultBanner(_ result: VenueAudioPresetApplyResult) -> some View {
        let accent: Color = result.isFullConfirmedSuccess
            ? ConsolePalette.emeraldText
            : (result.refusedReason != nil ? ConsolePalette.crimsonBadge : ConsolePalette.amberText)

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(result.summary)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(accent)
                Spacer()
                Button {
                    store.dismissVenueAudioPresetResult()
                } label: {
                    Text("Dismiss")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .consoleAccessibleHitTarget()
                }
            }

            ForEach(result.outcomes) { outcome in
                HStack(alignment: .top, spacing: 8) {
                    Text(outcome.nickname)
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Text(applyStatusText(outcome.status))
                        .font(.caption)
                        .foregroundStyle(applyStatusColor(outcome.status))
                        .multilineTextAlignment(.trailing)
                }
            }
        }
        .padding(14)
        .background(
            ConsolePalette.cardFill(dimmed: isDimmed),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(accent.opacity(0.45), lineWidth: 1)
        )
    }

    // MARK: - 5. Saved Venue Audio Presets Section

    @ViewBuilder
    private var venuePresetsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("VENUE AUDIO PRESETS", systemImage: "music.note.house.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .tracking(0.6)
                Spacer()
                Button {
                    editingPreset = VenueAudioPreset(
                        name: "",
                        audioChannel: .stereo,
                        vocalBoostEnabled: false,
                        windNoiseReductionEnabled: false
                    )
                } label: {
                    Label("New Preset", systemImage: "plus")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Create new venue audio preset")
            }

            if store.kit.venueAudioPresets.isEmpty {
                Text("No saved venue audio presets yet. Run a Sound Check or tap New Preset to save room settings (for example, \"Belching Beaver\") with per-camera manual gain notes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                VStack(spacing: 10) {
                    ForEach(store.kit.venueAudioPresets) { preset in
                        venuePresetRow(preset)
                    }
                }
            }
        }
        .padding(16)
        .background(
            ConsolePalette.cardFill(dimmed: isDimmed),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(ConsolePalette.hairline, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func venuePresetRow(_ preset: VenueAudioPreset) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(preset.name)
                    .font(.headline)
                Spacer()
                if let cls = preset.observedLoudnessClass {
                    loudnessPill(cls)
                }
                if let amb = preset.observedAmbientDB {
                    Text(String(format: "%.0f dB", amb))
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }

            Text(preset.dspSummary)
                .font(.caption.weight(.semibold))
                .foregroundStyle(ConsolePalette.steelHighlight)

            if !preset.notes.isEmpty {
                Text(preset.notes)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }

            if !preset.perCameraGainNotes.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(resolvedGainNotes(for: preset), id: \.label) { entry in
                        Text("• \(entry.label): \(entry.note)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            HStack(spacing: 8) {
                Button {
                    Task { _ = await store.applyVenueAudioPreset(preset) }
                } label: {
                    Label("Apply", systemImage: "paperplane.fill")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(ConsolePalette.interactiveTint(dimmed: isDimmed))
                .disabled(!canApplyVerifiedAudio || !preset.hasVerifiedDSPSettings)

                Button {
                    editingPreset = preset
                } label: {
                    Label("Edit", systemImage: "pencil")
                        .font(.caption.weight(.semibold))
                        .frame(minWidth: 72, minHeight: 44)
                }
                .buttonStyle(.bordered)

                Button(role: .destructive) {
                    pendingDeletePreset = preset
                } label: {
                    Image(systemName: "trash")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Delete \(preset.name)")
            }
        }
        .padding(12)
        .background(
            ConsolePalette.elevatedSurface,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }

    // MARK: - Sampling Control

    private func startCameraSampling() {
        stopCameraSampling(produceRecommendation: false)
        recommendation = nil
        sampler.reset()
        for session in connectedCameras {
            sampler.registerCamera(
                id: session.cameraID,
                nickname: session.camera.nickname,
                modelName: session.camera.modelName
            )
        }
        samplingElapsedSeconds = 0
        isSamplingCameras = true

        let targetDuration = Double(sampleDurationSeconds)
        samplingTask = Task { @MainActor in
            let tickInterval: Double = 0.1
            while !Task.isCancelled && samplingElapsedSeconds < targetDuration {
                for session in connectedCameras {
                    sampler.recordCameraLevel(
                        cameraID: session.cameraID,
                        nickname: session.camera.nickname,
                        modelName: session.camera.modelName,
                        level: session.audioLevels
                    )
                }
                if let ambient = ambientMonitor.currentReading, ambientMonitor.isListening {
                    sampler.recordAmbientReading(ambient)
                }
                if sampler.hasAnySamples {
                    recommendation = sampler.makeRecommendation()
                }
                try? await Task.sleep(for: .milliseconds(100))
                samplingElapsedSeconds += tickInterval
            }
            if !Task.isCancelled {
                if sampler.hasAnySamples {
                    recommendation = sampler.makeRecommendation()
                }
                isSamplingCameras = false
                samplingTask = nil
            }
        }
    }

    private func stopCameraSampling(produceRecommendation: Bool) {
        samplingTask?.cancel()
        samplingTask = nil
        if produceRecommendation && sampler.hasAnySamples {
            recommendation = sampler.makeRecommendation()
        }
        isSamplingCameras = false
    }

    // MARK: - Helpers & Styling

    private func resolvedGainNotes(for preset: VenueAudioPreset) -> [(label: String, note: String)] {
        let nameByID = Dictionary(
            uniqueKeysWithValues: store.kit.cameras.map { ($0.id.uuidString, $0.nickname) }
        )
        return preset.perCameraGainNotes
            .sorted { $0.key < $1.key }
            .map { key, value in
                (label: nameByID[key] ?? "Camera", note: value)
            }
    }

    private func loudnessColor(_ cls: AmbientLoudnessClass) -> Color {
        switch cls {
        case .quiet: ConsolePalette.steelHighlight
        case .moderate: ConsolePalette.emeraldText
        case .loud: ConsolePalette.amberText
        case .veryLoud: ConsolePalette.crimsonBadge
        }
    }

    private func loudnessPill(_ cls: AmbientLoudnessClass) -> some View {
        let color = loudnessColor(cls)
        return Text(cls.label)
            .font(.caption2.weight(.bold))
            .consoleSingleLinePill()
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(color.opacity(0.20), in: Capsule())
            .foregroundStyle(color)
    }

    private func cameraStatusColor(_ status: CameraMeterLoudnessStatus) -> Color {
        switch status {
        case .noSignal: .secondary
        case .quiet: ConsolePalette.steelHighlight
        case .optimal: ConsolePalette.emeraldText
        case .hot: ConsolePalette.amberText
        case .clipping: ConsolePalette.crimsonBadge
        }
    }

    private func cameraStatusPill(_ status: CameraMeterLoudnessStatus) -> some View {
        let color = cameraStatusColor(status)
        return Text(status.label)
            .font(.caption2.weight(.bold))
            .consoleSingleLinePill()
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.20), in: Capsule())
            .foregroundStyle(color)
    }

    private func applyStatusText(_ status: VenueAudioCameraApplyStatus) -> String {
        switch status {
        case .confirmed(let controls, let notes):
            let base = "Confirmed: \(controls.joined(separator: ", "))"
            return notes.isEmpty ? base : "\(base) (\(notes.joined(separator: "; ")))"
        case .acceptedAwaitingReadback(let controls, let notes):
            let base = "Awaiting readback: \(controls.joined(separator: ", "))"
            return notes.isEmpty ? base : "\(base) (\(notes.joined(separator: "; ")))"
        case .skipped(let reason):
            return "Skipped: \(reason)"
        case .failed(let reason):
            return reason
        }
    }

    private func applyStatusColor(_ status: VenueAudioCameraApplyStatus) -> Color {
        switch status {
        case .confirmed: ConsolePalette.emeraldText
        case .acceptedAwaitingReadback: ConsolePalette.amberText
        case .skipped: .secondary
        case .failed: ConsolePalette.crimsonBadge
        }
    }
}

/// Modal form for creating or editing a named `VenueAudioPreset` (e.g., `"Belching Beaver"`).
private struct VenueAudioPresetEditorSheet: View {
    let store: StageControllerStore
    let initialPreset: VenueAudioPreset
    @Environment(\.dismiss) private var dismiss

    @State private var name: String = ""
    @State private var notes: String = ""
    @State private var audioChannelChoice: String = "none"
    @State private var vocalBoostChoice: String = "none"
    @State private var windNRChoice: String = "none"
    @State private var directionalChoice: String = "none"
    @State private var cameraGainNotes: [String: String] = [:]

    private var candidate: VenueAudioPreset {
        var preset = initialPreset
        preset.name = name
        preset.notes = notes
        preset.audioChannel = CameraAudioChannel(rawValue: audioChannelChoice)
        preset.vocalBoostEnabled = vocalBoostChoice == "on" ? true : (vocalBoostChoice == "off" ? false : nil)
        preset.windNoiseReductionEnabled = windNRChoice == "on" ? true : (windNRChoice == "off" ? false : nil)
        preset.directionalAudio = CameraDirectionalAudio(rawValue: directionalChoice)
        preset.perCameraGainNotes = cameraGainNotes
        preset.updatedAtUTC = Date()
        return preset
    }

    private var validationError: String? {
        store.validateVenueAudioPreset(candidate)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Venue Identity") {
                    TextField("Venue Name (e.g. Belching Beaver)", text: $name)
                    TextField("Room & mic notes", text: $notes, axis: .vertical)
                        .lineLimit(2...5)
                }

                Section {
                    Picker("Audio Channel", selection: $audioChannelChoice) {
                        Text("Unchanged").tag("none")
                        ForEach(CameraAudioChannel.allCases, id: \.rawValue) { ch in
                            Text(ch.label).tag(ch.rawValue)
                        }
                    }

                    Picker("Vocal Boost", selection: $vocalBoostChoice) {
                        Text("Unchanged").tag("none")
                        Text("Off").tag("off")
                        Text("On").tag("on")
                    }

                    Picker("Wind Noise Reduction", selection: $windNRChoice) {
                        Text("Unchanged").tag("none")
                        Text("Off").tag("off")
                        Text("On").tag("on")
                    }

                    Picker("Directional Mic (Pocket)", selection: $directionalChoice) {
                        Text("Unchanged").tag("none")
                        ForEach(CameraDirectionalAudio.allCases, id: \.rawValue) { dir in
                            Text(dir.label).tag(dir.rawValue)
                        }
                    }
                    .disabled(windNRChoice == "off")
                } header: {
                    Text("Verified DJI Pre-Roll DSP")
                } footer: {
                    Text("Only verified DUML pre-roll DSP controls are pushed to idle cameras. On DJI Pocket bodies, Directional Mic couples with Wind NR On.")
                }

                if !store.kit.cameras.isEmpty {
                    Section {
                        ForEach(store.kit.cameras) { camera in
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(camera.nickname) (\(camera.modelName))")
                                    .font(.caption.weight(.semibold))
                                TextField(
                                    "Manual on-body gain note (e.g. -6 dB)",
                                    text: Binding(
                                        get: { cameraGainNotes[camera.id.uuidString] ?? "" },
                                        set: { cameraGainNotes[camera.id.uuidString] = $0 }
                                    )
                                )
                                .font(.caption)
                            }
                        }
                    } header: {
                        Text("Per-Camera Manual Gain Notes")
                    } footer: {
                        Text("Advisory notes for manual on-body dB gain adjustment (never transmitted over unverified wire bytes).")
                    }
                }

                if let err = validationError {
                    Section {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(ConsolePalette.amberText)
                    }
                }
            }
            .consoleFormStyle(dimmed: store.isAuditoriumDimActive)
            .navigationTitle(store.kit.venueAudioPresets.contains(where: { $0.id == initialPreset.id }) ? "Edit Venue Preset" : "Save Venue Preset")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if store.saveVenueAudioPreset(candidate) {
                            dismiss()
                        }
                    }
                    .disabled(validationError != nil)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            name = initialPreset.name
            notes = initialPreset.notes
            audioChannelChoice = initialPreset.audioChannel?.rawValue ?? "none"
            vocalBoostChoice = initialPreset.vocalBoostEnabled.map { $0 ? "on" : "off" } ?? "none"
            windNRChoice = initialPreset.windNoiseReductionEnabled.map { $0 ? "on" : "off" } ?? "none"
            directionalChoice = initialPreset.directionalAudio?.rawValue ?? "none"
            cameraGainNotes = initialPreset.perCameraGainNotes
        }
    }
}
