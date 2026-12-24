import StageCamKit
import SwiftUI

struct ControllerGlobalTransportBar: View {
    let store: StageControllerStore
    let isDimmed: Bool

    private var recordingCount: Int {
        store.roster.controlsSessions.filter { $0.presentation.rosterStatus.recordingPhase.isConfirmedRecording }.count
    }

    var body: some View {
        let eligibility = store.groupEligibility
        let startCount = eligibility.startCount
        let stopCount = eligibility.stopCount
        let transportBorder = recordingCount > 0
            ? (isDimmed ? AuditoriumPalette.crimsonBorder.opacity(0.45) : AuditoriumPalette.crimsonBorder.opacity(0.75))
            : Color.white.opacity(0.10)
        VStack(spacing: 8) {
            if recordingCount > 0 || (store.activeTake != nil && store.activeTake?.stoppedAtUTC == nil) {
                TypedCuePadView(
                    style: .controlsBar,
                    markerCount: store.activeTake?.markers.count ?? 0,
                    sloMoCameraSummary: store.sloMoCandidateCameraSummary,
                    isDimmed: isDimmed,
                    notificationLifespan: store.kit.preferences.notificationLifespan,
                    onTapCue: { cueType in
                        store.addCueMarkerWithOutcome(type: cueType)
                    }
                )
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    transportButtons(startCount: startCount, stopCount: stopCount, singleLineLabels: true)
                }

                VStack(spacing: 8) {
                    transportButtons(startCount: startCount, stopCount: stopCount, singleLineLabels: false)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .consoleHUDGlass(
            in: RoundedRectangle(cornerRadius: 12, style: .continuous),
            dimmed: isDimmed,
            strokeColor: transportBorder,
            strokeWidth: 1
        )
    }

    @ViewBuilder
    private func transportButtons(
        startCount: Int,
        stopCount: Int,
        singleLineLabels: Bool
    ) -> some View {
        Button {
            Task { await store.startAllEligible() }
        } label: {
            Label(
                store.isGroupCommandInFlight ? "Working…" : "Start All (\(startCount))",
                systemImage: "record.circle.fill"
            )
            .font(.subheadline.weight(.bold).monospacedDigit())
            .lineLimit(singleLineLabels ? 1 : 2)
            .fixedSize(horizontal: singleLineLabels, vertical: false)
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.roundedRectangle(radius: 10))
        .tint(isDimmed ? Color(red: 0.36, green: 0.10, blue: 0.10) : AuditoriumPalette.crimsonTransportTint)
        .hoverEffect(.highlight)
        .disabled(store.isGroupCommandInFlight || startCount == 0)
        .accessibilityLabel(
            String(AttributedString(localized: "Start recording on ^[\(startCount) eligible camera](inflect: true)").characters)
        )

        Button {
            _ = store.prepareStopAll(presenter: .controller)
        } label: {
            Label("Stop All (\(stopCount))", systemImage: "stop.fill")
                .font(.subheadline.weight(.bold).monospacedDigit())
                .lineLimit(singleLineLabels ? 1 : 2)
                .fixedSize(horizontal: singleLineLabels, vertical: false)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.roundedRectangle(radius: 10))
        .tint(Color(white: isDimmed ? 0.20 : 0.24))
        .hoverEffect(.highlight)
        .disabled(store.isGroupCommandInFlight || stopCount == 0)
        .accessibilityLabel(
            String(AttributedString(localized: "Stop recording on ^[\(stopCount) rolling camera](inflect: true)").characters)
        )
    }
}

