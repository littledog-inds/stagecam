import StageCamKit
import SwiftUI

/// Dark-auditorium Pre-Show Kit Readiness Checklist & SMPTE 12M LTC Audio Sync Chirp generator.
/// Strictly advisory: surfaces unready cameras and manual checks clearly without ever blocking
/// manual or group recording.
struct PreShowChecklistView: View {
    let store: StageControllerStore
    let checklistSession: PreShowChecklistSession = .shared

    @State private var selectedFrameRate: LTCFrameRate = .fps30
    @State private var chirpDurationSeconds: Double = LTCGenerator.defaultDurationSeconds
    @State private var operatorSelectedFrameRate = false
    @State private var ltcPlayer = LTCAudioPlayer()

    private var currentCameraIDs: Set<UUID> {
        Set(store.orderedSessions.map(\.cameraID))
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

                if let start = ltcPlayer.lastChirpStartTimecode,
                   let end = ltcPlayer.lastChirpEndTimecode,
                   let rate = ltcPlayer.lastChirpFrameRate
                {
                    LabeledContent("Last Chirp") {
                        Text("\(start.formatted) → \(end.formatted) (\(rate.displayLabel))")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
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

            if !report.cameraStatuses.isEmpty {
                Section("Camera Readiness (\(report.cameraStatuses.count))") {
                    ForEach(report.cameraStatuses) { cam in
                        HStack(alignment: .top, spacing: 10) {
                            statusIcon(for: cam.status)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(cam.nickname)
                                        .font(.subheadline.weight(.semibold))
                                    Text(cam.modelName)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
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
                        .padding(.vertical, 2)
                    }
                    .buttonStyle(.plain)
                }

                if !activeManualChecks.isEmpty {
                    Button("Reset Manual Checks", role: .destructive) {
                        checklistSession.reset()
                    }
                    .font(.caption.weight(.semibold))
                }
            } header: {
                Text("Operator Physical Checks")
            } footer: {
                Text("Confirm physical items StageCam cannot read over Wi-Fi or Bluetooth.")
            }
        }
        .navigationTitle("Pre-Show & Sync")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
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
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(statusColor(for: status).opacity(0.18), in: Capsule())
            .foregroundStyle(statusColor(for: status))
    }
}
