import StageCamKit
import SwiftUI

/// Grouped Video & Show Metadata preferences screen.
/// Organizes metadata into selectable profiles (Minimal, NLE Multicam, Broadcast, derived Custom),
/// persisted offload/sidecar output controls, grouped metadata disclosures, clearly badged
/// sensitive opt-ins, and an honest per-camera capability matrix ("Review This Kit").
struct VideoMetadataPreferencesView: View {
    let store: StageControllerStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var isIdentityExpanded = false
    @State private var isSyncExpanded = false
    @State private var isCuesExpanded = false
    @State private var isCameraAudioExpanded = false
    @State private var sceneDraft = ""
    @State private var venueLabelDraft = ""
    @State private var draftSaveTask: Task<Void, Never>?
    @State private var hydrated = false
    @State private var confirmResetShowNumbering = false
    @State private var profileSelectionHapticTrigger = 0

    private var prefs: VideoMetadataPreferences {
        store.kit.preferences.videoMetadata
    }

    private var resolvedProfile: VideoMetadataProfile {
        prefs.resolvedProfile
    }

    private var offloadModeBinding: Binding<VideoOffloadMode> {
        Binding(
            get: { prefs.output.offloadMode },
            set: { nextMode in
                _ = store.updatePreferences { p in
                    p.videoMetadata.output.offloadMode = nextMode
                }
            }
        )
    }

    private var exportJSONBinding: Binding<Bool> {
        Binding(
            get: { prefs.output.exportJSON },
            set: { next in
                _ = store.updatePreferences { $0.videoMetadata.output.exportJSON = next }
            }
        )
    }

    private var exportFCPXMLBinding: Binding<Bool> {
        Binding(
            get: { prefs.output.exportFCPXML },
            set: { next in
                _ = store.updatePreferences { $0.videoMetadata.output.exportFCPXML = next }
            }
        )
    }

    private var exportGPXBinding: Binding<Bool> {
        Binding(
            get: { prefs.output.exportGPX },
            set: { next in
                _ = store.updatePreferences { $0.videoMetadata.output.exportGPX = next }
            }
        )
    }

    private var locationTaggingBinding: Binding<Bool> {
        Binding(
            get: { store.kit.preferences.locationTaggingEnabled },
            set: { next in
                _ = store.updatePreferences { p in
                    p.locationTaggingEnabled = next
                }
            }
        )
    }

    private var embedGPSInVideoBinding: Binding<Bool> {
        Binding(
            get: { prefs.sensitive.embedGPSInVideo },
            set: { next in
                _ = store.updatePreferences { p in
                    p.videoMetadata.sensitive.embedGPSInVideo = next
                }
            }
        )
    }

    private var venueNameBinding: Binding<Bool> {
        Binding(
            get: { prefs.sensitive.venueName },
            set: { next in
                _ = store.updatePreferences { p in
                    p.videoMetadata.sensitive.venueName = next
                }
            }
        )
    }

    private var canResetShowNumbering: Bool {
        store.activeTake == nil && !store.allOrderedSessions.contains { $0.telemetry.recording.isConfirmedRecording }
    }

    var body: some View {
        Form {
            profileSection
            showSlateSection
            outputSection
            metadataGroupsSection
            locationAndMotionSection
            reviewThisKitSection
        }
        .consoleFormStyle(dimmed: store.isAuditoriumDimActive)
        .navigationTitle("Video & Show Metadata")
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.selection, trigger: profileSelectionHapticTrigger)
        .confirmationDialog(
            "Start a new show numbering session?",
            isPresented: $confirmResetShowNumbering,
            titleVisibility: .visible
        ) {
            Button("Reset to Take #1", role: .destructive) {
                _ = store.resetShowTakeNumbering()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Assigns a fresh Show ID, resets the next take number to #1, and clears show-scoped camera aliases. Previously saved take sidecars are never modified or deleted.")
        }
        .onAppear {
            sceneDraft = prefs.scene
            venueLabelDraft = prefs.sensitive.manualVenueLabel
            hydrated = true
        }
        .onChange(of: sceneDraft) { _, _ in
            scheduleDebouncedDraftSave()
        }
        .onChange(of: venueLabelDraft) { _, _ in
            scheduleDebouncedDraftSave()
        }
        .onChange(of: prefs.scene) { _, persisted in
            if draftSaveTask == nil && persisted != sceneDraft {
                sceneDraft = persisted
            }
        }
        .onChange(of: prefs.sensitive.manualVenueLabel) { _, persisted in
            if draftSaveTask == nil && persisted != venueLabelDraft {
                venueLabelDraft = persisted
            }
        }
        .onDisappear {
            commitDraftTextFields()
        }
    }

    // MARK: - 1. Profile Section

    @ViewBuilder
    private var profileSection: some View {
        let presetLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))
        Section {
            presetLayout {
                ForEach(VideoMetadataProfile.selectablePresets) { preset in
                    let isSelected = (resolvedProfile == preset)
                    Button {
                        _ = store.updatePreferences { p in
                            p.videoMetadata.apply(profile: preset)
                        }
                        profileSelectionHapticTrigger += 1
                    } label: {
                        Text(preset.displayName)
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .padding(.horizontal, 6)
                            .background(
                                isSelected
                                    ? ConsolePalette.interactiveTint(dimmed: store.isAuditoriumDimActive)
                                    : ConsolePalette.elevatedSurface,
                                in: RoundedRectangle(cornerRadius: 8)
                            )
                            .foregroundStyle(isSelected ? Color.white : Color.primary)
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(
                                        isSelected ? Color.white.opacity(0.24) : ConsolePalette.hairline,
                                        lineWidth: 1
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Metadata profile \(preset.displayName)")
                    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                }
            }
            .padding(.vertical, 2)

            HStack(alignment: .top, spacing: 8) {
                Text(resolvedProfile.displayName)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (resolvedProfile == .custom
                            ? ConsolePalette.amberWarning
                            : ConsolePalette.steelInteractive
                        ).opacity(0.20),
                        in: Capsule()
                    )
                    .foregroundStyle(
                        resolvedProfile == .custom
                            ? ConsolePalette.amberText
                            : ConsolePalette.steelHighlight
                    )

                Text(resolvedProfile.shortDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Metadata Profile")
        } footer: {
            Text("Custom is derived automatically when you adjust individual fields below. Switching profiles never enables GPS, venue labels, compass heading, or motion logs.")
        }
    }

    // MARK: - 2. Show Slate & Persistent Take Numbering

    @ViewBuilder
    private var showSlateSection: some View {
        Section {
            LabeledContent("Next Take") {
                Text("#\(store.kit.nextTakeNumber)")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(ConsolePalette.steelHighlight)
            }

            TextField("Scene / Act Label (optional)", text: $sceneDraft)
                .autocorrectionDisabled()
                .onSubmit { commitDraftTextFields() }

            if store.kit.nextTakeNumber > 1 || store.kit.showID != nil {
                Button("Start New Show (Reset Take #1)") {
                    confirmResetShowNumbering = true
                }
                .disabled(!canResetShowNumbering)
            }
        } header: {
            Text("Take Numbering & Scene")
        } footer: {
            Text("Each take snapshots its Show ID, monotonic Take Number, optional Scene, stable show-scoped camera aliases (CAM-A, CAM-B…), and active metadata policy at take start.")
        }
    }

    // MARK: - 3. Output & Sidecar Exports

    @ViewBuilder
    private var outputSection: some View {
        Section {
            Picker("Offload Video Mode", selection: offloadModeBinding) {
                ForEach(VideoOffloadMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }

            Text(prefs.output.offloadMode.detailDescription)
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("Export show-take.json", isOn: exportJSONBinding)
            Toggle("Export Final Cut Pro XML (take.fcpxml)", isOn: exportFCPXMLBinding)
            Toggle("Export GPX Track (track.gpx)", isOn: exportGPXBinding)
                .disabled(!store.kit.preferences.locationTaggingEnabled)
        } header: {
            Text("Output & Sidecars")
        } footer: {
            Text("Internal show-take.json is always kept on device for take recovery even when JSON export is turned off. Offload Video Mode stays synced with the Tag Take Info toggle in Wireless Clip Offload.")
        }
    }

    // MARK: - 4. Grouped Metadata Disclosures

    @ViewBuilder
    private var metadataGroupsSection: some View {
        Section {
            DisclosureGroup(isExpanded: $isIdentityExpanded) {
                Toggle("Show Title", isOn: metadataBoolBinding(\.identity.showTitle))
                Toggle("Take Number", isOn: metadataBoolBinding(\.identity.takeNumber))
                Toggle("Camera Name", isOn: metadataBoolBinding(\.identity.cameraName))
                Toggle("Camera Role", isOn: metadataBoolBinding(\.identity.role))
                Toggle("Camera Model", isOn: metadataBoolBinding(\.identity.model))
                Toggle("Firmware Version", isOn: metadataBoolBinding(\.identity.firmware))
                Toggle("Editor Tags & Camera Alias", isOn: metadataBoolBinding(\.identity.editorTags))
            } label: {
                groupDisclosureLabel(
                    title: "Identity",
                    systemImage: "person.text.rectangle",
                    summary: "\(prefs.identity.enabledCount) of 7"
                )
            }

            DisclosureGroup(isExpanded: $isSyncExpanded) {
                Toggle("Clip Creation UTC Timestamp", isOn: metadataBoolBinding(\.sync.creationUTC))
                Toggle("Clock Offset Estimate", isOn: metadataBoolBinding(\.sync.clockEstimate))
                Picker("Timecode Policy", selection: Binding(
                    get: { prefs.sync.timecodePolicy },
                    set: { next in
                        _ = store.updatePreferences { $0.videoMetadata.sync.timecodePolicy = next }
                    }
                )) {
                    ForEach(VideoTimecodePolicy.allCases) { policy in
                        Text(policy.displayName).tag(policy)
                    }
                }
                Text(prefs.sync.timecodePolicy.detailDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Timecode Drift Summary", isOn: metadataBoolBinding(\.sync.driftSummary))
            } label: {
                groupDisclosureLabel(
                    title: "Sync & Timecode",
                    systemImage: "clock.arrow.2.circlepath",
                    summary: prefs.sync.timecodePolicy.displayName
                )
            }

            DisclosureGroup(isExpanded: $isCuesExpanded) {
                Toggle("Song / Segment Cues", isOn: metadataBoolBinding(\.cues.songs))
                Toggle("Highlight & Slo-Mo Cues", isOn: metadataBoolBinding(\.cues.highlights))
                Toggle("Virtual Switcher Director Cuts", isOn: metadataBoolBinding(\.cues.directorCuts))
                upcomingCapabilityRow(
                    title: "QuickTime Playback Chapters",
                    detail: "Dedicated QuickTime chapter track writing is planned; cues currently tag clip-relative descriptions and FCPXML."
                )
                upcomingCapabilityRow(
                    title: "Live Timed Metadata Track",
                    detail: "Per-frame QuickTime timed metadata tracks are planned for a future release."
                )
            } label: {
                let implementedCues = [prefs.cues.songs, prefs.cues.highlights, prefs.cues.directorCuts].filter { $0 }.count
                groupDisclosureLabel(
                    title: "Cues & Chapters",
                    systemImage: "bookmark.fill",
                    summary: "\(implementedCues) of 3 active"
                )
            }

            DisclosureGroup(isExpanded: $isCameraAudioExpanded) {
                Picker("Optics & Color", selection: Binding(
                    get: { prefs.cameraAudio.optics },
                    set: { next in
                        _ = store.updatePreferences { $0.videoMetadata.cameraAudio.optics = next }
                    }
                )) {
                    ForEach(VideoOpticsMetadataLevel.allCases) { level in
                        Text(level.displayName).tag(level)
                    }
                }

                Picker("Audio Context", selection: Binding(
                    get: { prefs.cameraAudio.audioContext },
                    set: { next in
                        _ = store.updatePreferences { $0.videoMetadata.cameraAudio.audioContext = next }
                    }
                )) {
                    ForEach(VideoAudioContextLevel.allCases) { level in
                        Text(level.displayName).tag(level)
                    }
                }

                if prefs.cameraAudio.audioContext == .sourceAndSPL {
                    Label(
                        "Ambient Sound Check room levels are stored strictly as uncalibrated relative estimates (dBFS, calibrated: false).",
                        systemImage: "waveform"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            } label: {
                groupDisclosureLabel(
                    title: "Camera & Audio",
                    systemImage: "camera.aperture",
                    summary: "\(prefs.cameraAudio.optics.displayName) · \(prefs.cameraAudio.audioContext.displayName)"
                )
            }
        } header: {
            Text("Metadata Fields")
        } footer: {
            Text("Split clips from long takes carry each clip's actual start UTC timestamp and clip-relative cue offsets, dropping cues outside that clip's window.")
        }
    }

    // MARK: - 5. Sensitive Opt-Ins (Location & Motion)

    @ViewBuilder
    private var locationAndMotionSection: some View {
        Section {
            Toggle("Tag Takes with GPS Location", isOn: locationTaggingBinding)

            if store.kit.preferences.locationTaggingEnabled,
               let gpsWarning = store.locationTaggingWarning
            {
                Label(gpsWarning, systemImage: "location.slash.fill")
                    .font(.caption)
                    .foregroundStyle(ConsolePalette.amberText)
            }

            Toggle("Embed GPS Coordinates in Exported Videos", isOn: embedGPSInVideoBinding)
                .disabled(!store.kit.preferences.locationTaggingEnabled)

            Text(
                store.kit.preferences.locationTaggingEnabled && prefs.sensitive.embedGPSInVideo
                    ? "GPS coordinates will be embedded only when both the take policy AND current preferences allow it. Turning either off mid-download blocks embedding and strips any source location keys."
                    : "Video files stay GPS-free. During lossless QuickTime remux, StageCam preserves camera metadata while stripping any source location keys."
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            Toggle("Local Venue Label (Manual Only)", isOn: venueNameBinding)

            if prefs.sensitive.venueName {
                TextField("Venue Name (local label only)", text: $venueLabelDraft)
                    .autocorrectionDisabled()
                    .onSubmit { commitDraftTextFields() }

                if !store.kit.venueAudioPresets.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(store.kit.venueAudioPresets) { preset in
                                Button {
                                    venueLabelDraft = preset.name
                                    _ = store.updatePreferences { p in
                                        p.videoMetadata.sensitive.manualVenueLabel = preset.name
                                    }
                                } label: {
                                    Text(preset.name)
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(ConsolePalette.elevatedSurface, in: Capsule())
                                        .overlay(Capsule().strokeBorder(ConsolePalette.hairline, lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                Label(
                    "Stored locally from your manual entry or saved Venue Audio Presets. StageCam never uses Apple reverse geocoding or external servers.",
                    systemImage: "lock.shield"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            upcomingCapabilityRow(
                title: "Compass Heading",
                detail: "Strictly opt-in and off by default; heading capture is not yet implemented."
            )
            upcomingCapabilityRow(
                title: "Motion / IMU Log",
                detail: "Strictly opt-in and off by default; motion logging is not yet implemented."
            )

            Label(
                "Raw hardware identifiers (BLE UUID, Phone Node ID, MAC, IP address, Wi-Fi SSID, and serial numbers) are never embedded in video or take metadata.",
                systemImage: "checkmark.shield.fill"
            )
            .font(.caption)
            .foregroundStyle(ConsolePalette.emeraldText)
        } header: {
            HStack(spacing: 6) {
                Text("Location & Motion")
                Text("OPT-IN")
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(ConsolePalette.amberWarning.opacity(0.22), in: Capsule())
                    .foregroundStyle(ConsolePalette.amberText)
            }
        } footer: {
            Text("All sensitive options default to off and are never enabled by changing Metadata Profiles. Revoking GPS mid-take or mid-download immediately takes precedence.")
        }
    }

    // MARK: - 6. Review This Kit (Honest Per-Camera Capability Matrix)

    @ViewBuilder
    private var reviewThisKitSection: some View {
        let summaries = CameraMetadataCapabilityMatrix.summaries(for: store.kit)
        Section {
            if summaries.isEmpty {
                ContentUnavailableView(
                    "No Cameras in Kit",
                    systemImage: "video.slash",
                    description: Text("Add cameras to your show kit to review per-camera metadata delivery.")
                )
            } else {
                ForEach(summaries) { cameraSummary in
                    CameraMetadataCapabilityCard(summary: cameraSummary)
                }
            }
        } header: {
            Text("Review This Kit")
        } footer: {
            Text("Reflects actual verified capabilities for each camera in your kit: Supported (native/verified), On Offload (lossless QuickTime remux), Sidecar Only (show-take.json / FCPXML / GPX), or Unavailable.")
        }
    }

    // MARK: - Helpers

    private func metadataBoolBinding(_ keyPath: WritableKeyPath<VideoMetadataPreferences, Bool>) -> Binding<Bool> {
        Binding(
            get: { prefs[keyPath: keyPath] },
            set: { next in
                _ = store.updatePreferences { p in
                    p.videoMetadata[keyPath: keyPath] = next
                }
            }
        )
    }

    private func scheduleDebouncedDraftSave() {
        guard hydrated else { return }
        draftSaveTask?.cancel()
        let trimmedScene = sceneDraft.trimmingCharacters(in: .newlines)
        let trimmedVenue = venueLabelDraft.trimmingCharacters(in: .newlines)
        guard trimmedScene != prefs.scene || trimmedVenue != prefs.sensitive.manualVenueLabel else {
            draftSaveTask = nil
            return
        }
        draftSaveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            commitDraftTextFields()
        }
    }

    private func commitDraftTextFields() {
        draftSaveTask?.cancel()
        draftSaveTask = nil
        guard hydrated else { return }
        let trimmedScene = sceneDraft.trimmingCharacters(in: .newlines)
        let trimmedVenue = venueLabelDraft.trimmingCharacters(in: .newlines)
        guard trimmedScene != prefs.scene || trimmedVenue != prefs.sensitive.manualVenueLabel else { return }
        _ = store.updatePreferences { p in
            p.videoMetadata.scene = trimmedScene
            p.videoMetadata.sensitive.manualVenueLabel = trimmedVenue
        }
    }

    @ViewBuilder
    private func groupDisclosureLabel(title: String, systemImage: String, summary: String) -> some View {
        HStack {
            Label(title, systemImage: systemImage)
            Spacer()
            Text(summary)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private func upcomingCapabilityRow(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Upcoming")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.white.opacity(0.08), in: Capsule())
                    .foregroundStyle(.secondary)
            }
            Text(detail)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// Focused subview rendering one camera's honest metadata capability matrix.
private struct CameraMetadataCapabilityCard: View {
    let summary: CameraMetadataCapabilitySummary
    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            ForEach(summary.rows) { row in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(row.feature)
                            .font(.caption.weight(.semibold))
                        Spacer()
                        supportBadge(row.support)
                    }
                    Text(row.detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 3)
                .accessibilityElement(children: .combine)
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(summary.displayHeader)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if let alias = summary.cameraAlias {
                        Text(alias)
                            .font(.caption2.weight(.semibold).monospaced())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(ConsolePalette.elevatedSurface, in: Capsule())
                            .foregroundStyle(ConsolePalette.steelHighlight)
                    }
                }
                Text(summary.modelName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func supportBadge(_ support: MetadataCapabilitySupport) -> some View {
        let tint: Color = switch support {
        case .supported: ConsolePalette.emeraldText
        case .onOffload: ConsolePalette.steelHighlight
        case .sidecarOnly: ConsolePalette.amberText
        case .unavailable: .secondary
        }
        let bg: Color = switch support {
        case .supported: ConsolePalette.emeraldReady.opacity(0.22)
        case .onOffload: ConsolePalette.steelInteractive.opacity(0.22)
        case .sidecarOnly: ConsolePalette.amberWarning.opacity(0.18)
        case .unavailable: Color.white.opacity(0.08)
        }
        Text(support.label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(bg, in: Capsule())
            .foregroundStyle(tint)
    }
}
