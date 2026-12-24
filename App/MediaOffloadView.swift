import Photos
import StageCamKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Dark-auditorium wireless clip and proxy offload sheet.
/// Enforces hard recording-safety guardrails, displays local iPad free-space warnings,
/// streams `.LRF` proxies or full `.MP4` clips directly to disk, and exports to the local Apple
/// Photos library, Files / iCloud Drive, or an external USB-C SSD.
struct MediaOffloadView: View {
    let store: StageControllerStore
    var initialCameraID: UUID? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var selectedCameraID: UUID?
    @State private var showingDirectSoftAPSheet = false
    @State private var exportingFileURL: URL?
    @State private var photosFeedback: String?
    @State private var photosFeedbackIsError = false
    @State private var isSavingToPhotos = false
    @State private var confirmClearCache = false
    @State private var isBatchPullingProxies = false
    @State private var batchPullStoppedByBackground = false

    private var offload: MediaOffloadCoordinator { store.mediaOffload }
    private var availableSessions: [DJIStationSession] { store.mediaOffloadSessions }

    private var selectedSession: DJIStationSession? {
        if let selectedCameraID,
           let match = availableSessions.first(where: { $0.cameraID == selectedCameraID })
        {
            return match
        }
        return store.activeDirectDJISession
            ?? availableSessions.first(where: { $0.linkStatus.isConnected })
            ?? availableSessions.first
    }

    private var currentClips: [CameraMediaClip] {
        guard let id = selectedSession?.cameraID else { return [] }
        let listed = offload.clipsByCameraID[id] ?? []
        var seenIDs = Set(listed.map(\.id))
        var completedOffline: [CameraMediaClip] = []
        let sortedRecords = offload.transfers.values.sorted { lhs, rhs in
            if lhs.clip.createdAt != rhs.clip.createdAt {
                return (lhs.clip.createdAt ?? .distantPast) > (rhs.clip.createdAt ?? .distantPast)
            }
            return lhs.id < rhs.id
        }
        for record in sortedRecords {
            guard record.clip.cameraID == id,
                  record.status.completedFileURL != nil,
                  seenIDs.insert(record.clip.id).inserted
            else { continue }
            completedOffline.append(record.clip)
        }
        return listed + completedOffline
    }

    private var hasCompletedForSelectedCamera: Bool {
        guard let id = selectedSession?.cameraID else { return false }
        return offload.transfers.values.contains { $0.clip.cameraID == id && $0.status.completedFileURL != nil }
    }

    private var orphanedCompletedTransfers: [MediaOffloadTransferRecord] {
        let activeIDs = Set(availableSessions.map(\.cameraID))
        return offload.completedTransfersNotIn(cameraIDs: activeIDs)
    }

    private var blockReason: MediaOffloadBlockReason? {
        offload.recordingBlockReason()
    }

    private var qualityBinding: Binding<OffloadQuality> {
        Binding(
            get: { offload.selectedQuality },
            set: { offload.selectedQuality = $0 }
        )
    }

    private var embedMetadataBinding: Binding<Bool> {
        Binding(
            get: { offload.embedTakeMetadata },
            set: { offload.embedTakeMetadata = $0 }
        )
    }

    private var overallPreflight: StoragePreflightResult {
        DeviceStoragePreflight.evaluate(
            availableBytes: offload.availableStorageBytes,
            requiredBytes: nil,
            quality: offload.selectedQuality
        )
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                VStack(spacing: 10) {
                    headerControls

                    directSoftAPBanner

                    if let block = blockReason {
                        banner(
                            block.message,
                            icon: "record.circle.fill",
                            tint: .red
                        )
                    }

                    if overallPreflight.severity != .ok, let warning = overallPreflight.message {
                        banner(
                            warning,
                            icon: "internaldrive.fill",
                            tint: overallPreflight.severity == .blocked ? .red : .orange
                        )
                    }

                    if let notice = offload.lastNotice {
                        banner(notice, icon: "info.circle.fill", tint: .blue)
                    }

                    if let feedback = photosFeedback {
                        banner(
                            feedback,
                            icon: photosFeedbackIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                            tint: photosFeedbackIsError ? .orange : .green
                        )
                    }

                    if let error = offload.lastError {
                        banner(error, icon: "exclamationmark.triangle.fill", tint: .orange)
                    }

                    clipListContent
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .navigationTitle("Wireless Clip Offload")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button("Clear Cache") {
                        confirmClearCache = true
                    }
                    .disabled(offload.hasActiveTransfers || completedCachedCount == 0)

                    Button {
                        showingDirectSoftAPSheet = true
                    } label: {
                        Label("Direct Wi-Fi", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .accessibilityLabel("Open Direct Camera Wi-Fi SoftAP setup")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog(
                "Clear \(completedCachedCount) Downloaded Clip\(completedCachedCount == 1 ? "" : "s")?",
                isPresented: $confirmClearCache,
                titleVisibility: .visible
            ) {
                Button("Delete Cached Files", role: .destructive) {
                    offload.clearDownloadedCache()
                    photosFeedback = nil
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Removes temporary downloaded clips from StageCam storage on this iPad. Original clips on camera SD cards stay untouched.")
            }
            .onAppear {
                if selectedCameraID == nil {
                    selectedCameraID = initialCameraID ?? selectedSession?.cameraID
                }
                offload.refreshAvailableStorage()
            }
            .onChange(of: scenePhase) { _, nextPhase in
                if nextPhase != .active {
                    batchPullStoppedByBackground = true
                }
            }
            .onDisappear {
                batchPullStoppedByBackground = true
            }
            .onChange(of: availableSessions.map(\.cameraID)) { _, ids in
                if let directID = store.activeDirectDJISession?.cameraID, ids.contains(directID) {
                    selectedCameraID = directID
                } else if let current = selectedCameraID, !ids.contains(current) {
                    selectedCameraID = ids.first
                } else if selectedCameraID == nil {
                    selectedCameraID = ids.first
                }
            }
            .sheet(isPresented: $showingDirectSoftAPSheet) {
                DirectSoftAPSheet(
                    store: store,
                    onOpenMediaOffload: {
                        showingDirectSoftAPSheet = false
                        if let directID = store.activeDirectDJISession?.cameraID {
                            selectedCameraID = directID
                        }
                    }
                )
            }
            #if canImport(UIKit)
            .sheet(
                isPresented: Binding(
                    get: { exportingFileURL != nil },
                    set: { presented in
                        if !presented { exportingFileURL = nil }
                    }
                )
            ) {
                if let url = exportingFileURL {
                    DocumentExportSheet(url: url) { completed in
                        exportingFileURL = nil
                        if completed {
                            photosFeedbackIsError = false
                            photosFeedback = "Exported \(url.lastPathComponent) to Files / iCloud Drive / external drive."
                        }
                    }
                    .ignoresSafeArea()
                }
            }
            #endif
        }
        .preferredColorScheme(.dark)
    }

    private var headerControls: some View {
        VStack(spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    cameraSelectionMenu
                    Spacer(minLength: 4)
                    freeSpaceBadge
                    browseClipsButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        cameraSelectionMenu
                        Spacer(minLength: 4)
                        browseClipsButton
                    }
                    freeSpaceBadge
                }
            }

            let pendingProxies = pendingProxyClips
            if !pendingProxies.isEmpty {
                Button {
                    Task { await pullAllPendingProxies() }
                } label: {
                    Label(
                        isBatchPullingProxies
                            ? "Pulling .LRF Proxies…"
                            : "Pull All .LRF Proxies (\(pendingProxies.count))",
                        systemImage: "arrow.down.circle.fill"
                    )
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(ConsolePalette.steelInteractive)
                .disabled(
                    isBatchPullingProxies
                        || offload.hasActiveTransfers
                        || selectedSession?.linkStatus.isConnected != true
                        || blockReason != nil
                        || overallPreflight.severity == .blocked
                )
                .accessibilityLabel("Download all \(pendingProxies.count) remaining LRF proxy clips")
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    qualityPicker
                    embedMetadataToggle
                }
                VStack(alignment: .leading, spacing: 8) {
                    qualityPicker
                    embedMetadataToggle
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(offload.selectedQuality.detailLabel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .consoleSingleLinePill()
                    Spacer(minLength: 8)
                    Text(
                        offload.embedTakeMetadata
                            ? "Lossless QuickTime metadata (GPS opt-in only)"
                            : "Raw camera file (no metadata remux)"
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .consoleSingleLinePill()
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(offload.selectedQuality.detailLabel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(
                        offload.embedTakeMetadata
                            ? "Lossless QuickTime metadata (GPS opt-in only)"
                            : "Raw camera file (no metadata remux)"
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private var cameraSelectionMenu: some View {
        if !availableSessions.isEmpty {
            Menu {
                ForEach(availableSessions, id: \.cameraID) { session in
                    Button {
                        selectedCameraID = session.cameraID
                    } label: {
                        let isDirect = (session.cameraID == store.activeDirectDJISession?.cameraID)
                        let status = session.linkStatus.isConnected ? (isDirect ? "Direct Wi-Fi" : "Online") : "Offline"
                        Text("\(session.camera.nickname) (\(status))")
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "video.fill")
                        .foregroundStyle(.secondary)
                    Text(selectedSession?.camera.nickname ?? "Select Camera")
                        .font(.subheadline.weight(.semibold))
                        .consoleTailTruncatingLabel()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Select camera to browse clips")
        }
    }

    private var browseClipsButton: some View {
        Button {
            guard let id = selectedSession?.cameraID else { return }
            Task { _ = await offload.browseClips(for: id) }
        } label: {
            if offload.browsingCameraID == selectedSession?.cameraID {
                ProgressView()
                    .controlSize(.small)
                    .frame(minWidth: 76, minHeight: 44)
            } else {
                Label("Browse", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.semibold))
                    .consoleSingleLinePill()
                    .frame(minWidth: 44, minHeight: 44)
                    .padding(.horizontal, 6)
            }
        }
        .buttonStyle(.borderedProminent)
        .tint(ConsolePalette.steelInteractive)
        .disabled(
            selectedSession == nil
                || selectedSession?.linkStatus.isConnected != true
                || blockReason != nil
                || offload.browsingCameraID != nil
        )
        .accessibilityLabel("Browse recorded clips on selected camera")
    }

    private var qualityPicker: some View {
        Picker("Quality", selection: qualityBinding) {
            ForEach(OffloadQuality.allCases) { quality in
                Text(quality.label).tag(quality)
            }
        }
        .pickerStyle(.segmented)
        .accessibilityLabel("Download quality")
    }

    private var embedMetadataToggle: some View {
        Toggle(isOn: embedMetadataBinding) {
            Text("Tag Take Info")
                .font(.caption.weight(.semibold))
                .consoleSingleLinePill()
                .frame(minHeight: 36)
        }
        .toggleStyle(.button)
        .tint(.blue)
        .frame(minHeight: 44)
        .accessibilityLabel("Embed lossless show take metadata when matching sidecar exists")
    }

    private var freeSpaceBadge: some View {
        let severity = overallPreflight.severity
        let tint: Color = switch severity {
        case .ok: .secondary
        case .warning: .orange
        case .blocked: .red
        }
        let labelText: String
        if let free = offload.availableStorageBytes {
            labelText = "\(CameraMediaClip.formatByteCount(free)) free"
        } else {
            labelText = "Storage —"
        }
        return Label(labelText, systemImage: "internaldrive")
            .font(.caption.weight(.semibold).monospacedDigit())
            .consoleSingleLinePill()
            .foregroundStyle(tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                (severity == .ok ? Color.white.opacity(0.08) : tint.opacity(0.18)),
                in: Capsule()
            )
            .accessibilityLabel("Available iPad storage \(labelText)")
    }

    @ViewBuilder
    private var directSoftAPBanner: some View {
        if let direct = store.directSoftAP.activeSession {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    directSoftAPBannerInfo(direct)
                    Spacer(minLength: 4)
                    directSoftAPDisconnectButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    directSoftAPBannerInfo(direct)
                    directSoftAPDisconnectButton
                }
            }
            .padding(10)
            .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.green.opacity(0.35), lineWidth: 1)
            )
        }
    }

    private func directSoftAPBannerInfo(_ direct: DirectSoftAPSession) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text("Direct Wi-Fi: \(direct.cameraName) (\(direct.gatewayHost))")
                    .font(.caption.weight(.semibold))
                    .consoleTailTruncatingLabel()
                Text(direct.joinPath.displayLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .consoleTailTruncatingLabel()
            }
        }
    }

    private var directSoftAPDisconnectButton: some View {
        Button(role: .destructive) {
            Task { await store.directSoftAP.disconnectDirectSoftAP() }
        } label: {
            Text("Disconnect")
                .font(.caption.weight(.semibold))
                .consoleSingleLinePill()
                .frame(minWidth: 44, minHeight: 44)
                .padding(.horizontal, 4)
        }
        .buttonStyle(.bordered)
        .disabled(store.directSoftAP.state.isBusy)
    }

    @ViewBuilder
    private var clipListContent: some View {
        if availableSessions.isEmpty && orphanedCompletedTransfers.isEmpty {
            emptyPlaceholder(
                icon: "video.slash",
                title: "No cameras configured",
                detail: "Add a camera on your show Wi-Fi or tap Direct Wi-Fi above to connect directly to a camera SoftAP."
            )
        } else if availableSessions.isEmpty {
            ScrollView {
                orphanedCompletedSection
                    .padding(.bottom, 12)
            }
        } else if let session = selectedSession, !session.linkStatus.isConnected, currentClips.isEmpty, orphanedCompletedTransfers.isEmpty {
            emptyPlaceholder(
                icon: "wifi.slash",
                title: "\(session.camera.nickname) is offline",
                detail: "Connect \(session.camera.nickname) on show Wi-Fi to browse and pull recorded takes."
            )
        } else if currentClips.isEmpty && orphanedCompletedTransfers.isEmpty {
            emptyPlaceholder(
                icon: "film.stack",
                title: offload.browsingCameraID != nil ? "Loading camera clips…" : "No clips loaded",
                detail: "Tap Browse when all cameras are confirmed STOPPED to list clips and .LRF proxies."
            )
        } else {
            VStack(spacing: 8) {
                if let session = selectedSession, !session.linkStatus.isConnected {
                    banner(
                        "\(session.camera.nickname) is offline. Already downloaded clips remain available below for Photos, Files / SSD, or Share export.",
                        icon: "wifi.slash",
                        tint: .secondary
                    )
                }
                ScrollView {
                    LazyVStack(spacing: 8) {
                        if !orphanedCompletedTransfers.isEmpty {
                            orphanedCompletedSection
                        }
                        ForEach(currentClips) { clip in
                            clipRow(
                                clip,
                                cameraOnline: selectedSession?.linkStatus.isConnected == true,
                                inCurrentManifest: offload.isClipInCurrentManifest(clip, session: selectedSession)
                            )
                        }
                    }
                    .padding(.bottom, 12)
                }
            }
        }
    }

    @ViewBuilder
    private var orphanedCompletedSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("Downloaded Clips Ready to Export")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            ForEach(orphanedCompletedTransfers) { record in
                orphanedCompletedRow(record)
            }
        }
    }

    @ViewBuilder
    private func orphanedCompletedRow(_ record: MediaOffloadTransferRecord) -> some View {
        if case .completed(let localURL, let tagged) = record.status {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(record.clip.fileName)
                        .font(.subheadline.weight(.semibold).monospaced())
                        .consoleTailTruncatingLabel()
                    Text(record.clip.cameraNickname)
                        .font(.caption2.weight(.semibold))
                        .consoleTailTruncatingLabel()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.10), in: Capsule())
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button {
                        offload.cancelTransfer(for: record.clip, quality: record.quality)
                    } label: {
                        Image(systemName: "trash")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                    .accessibilityLabel("Remove temporary downloaded copy of \(record.clip.fileName)")
                }

                completedClipExportRow(
                    localURL: localURL,
                    isVideo: record.clip.isVideo,
                    fileName: record.clip.fileName,
                    tagged: tagged,
                    completedMetadata: offload.completedMetadata(for: record)
                )
            }
            .padding(12)
            .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.green.opacity(0.30), lineWidth: 1)
            )
        }
    }

    private func clipRow(_ clip: CameraMediaClip, cameraOnline: Bool, inCurrentManifest: Bool) -> some View {
        let quality = offload.selectedQuality
        let record = offload.transferRecord(for: clip, quality: quality)
        let status = record?.status ?? .idle
        // Resolve take sidecar matching ONCE per clip & take revision via `ClipMatchSnapshot`.
        let matchSnapshot = offload.clipMatchSnapshot(for: clip)
        // Use side-effect-free cached storage snapshot during SwiftUI body evaluation.
        let preflight = offload.cachedPreflightStorage(
            for: clip,
            quality: quality,
            matchSnapshot: matchSnapshot
        )
        let proxyMissing = (quality == .proxyLRF && !clip.hasProxy)
        let canPullFromCamera = cameraOnline && inCurrentManifest && blockReason == nil && !proxyMissing && preflight.severity != .blocked
        let canRePullTagged = canPullFromCamera && offload.embedTakeMetadata && clip.isVideo

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(clip.fileName)
                            .font(.subheadline.weight(.semibold).monospaced())
                            .consoleTailTruncatingLabel()
                        Text(clip.storageLabel)
                            .font(.caption2.weight(.semibold))
                            .consoleSingleLinePill()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.white.opacity(0.10), in: Capsule())
                            .foregroundStyle(.secondary)
                        if clip.hasProxy {
                            Text(".LRF")
                                .font(.caption2.weight(.bold))
                                .consoleSingleLinePill()
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.blue.opacity(0.24), in: Capsule())
                                .foregroundStyle(.blue)
                        }
                    }

                    HStack(spacing: 8) {
                        if let duration = clip.formattedDuration {
                            Label(duration, systemImage: "clock")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Text(clip.formattedSize(for: quality))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if let created = clip.createdAt {
                            Text(created.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    sidecarMatchBadge(
                        clip: clip,
                        quality: quality,
                        status: status,
                        completedMetadata: offload.completedMetadata(for: clip, quality: quality),
                        resolution: matchSnapshot.resolution,
                        resolvedMatch: matchSnapshot.matchedPair,
                        hasStaleConfirmedTake: matchSnapshot.hasStaleConfirmedTake,
                        canRePullTagged: canRePullTagged
                    )
                }

                Spacer(minLength: 4)

                clipPrimaryAction(
                    clip: clip,
                    quality: quality,
                    status: status,
                    cameraOnline: cameraOnline,
                    inCurrentManifest: inCurrentManifest,
                    proxyMissing: proxyMissing,
                    storageBlocked: preflight.severity == .blocked
                )
            }

            if !inCurrentManifest && status.completedFileURL == nil && !status.isInFlight {
                Text("Saved copy is for another quality. Tap Browse to verify this clip is still on the camera before pulling \(quality.label).")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if preflight.severity != .ok, !status.isInFlight, status.completedFileURL == nil,
               let msg = preflight.message
            {
                Text(msg)
                    .font(.caption2)
                    .foregroundStyle(preflight.severity == .blocked ? .red : .orange)
            }

            switch status {
            case .downloading(let initialProgress):
                TransferProgressSectionView(
                    progressModel: offload.transferProgress(for: clip, quality: quality),
                    fallbackProgress: initialProgress,
                    fileName: clip.fileName,
                    onPause: { offload.pauseTransfer(for: clip, quality: quality) },
                    onCancel: { offload.cancelTransfer(for: clip, quality: quality) }
                )

            case .taggingMetadata:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Embedding lossless take metadata…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

            case .paused(let resumeBytes, let reason):
                HStack(spacing: 8) {
                    Image(systemName: "pause.circle.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(reason)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                        if resumeBytes > 0 {
                            Text("\(CameraMediaClip.formatByteCount(resumeBytes)) saved for resume")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Will restart from beginning on resume")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button(role: .destructive) {
                        offload.cancelTransfer(for: clip, quality: quality)
                    } label: {
                        Text("Discard")
                            .font(.caption.weight(.semibold))
                            .consoleSingleLinePill()
                            .frame(minWidth: 44, minHeight: 44)
                            .padding(.horizontal, 6)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Discard partial download of \(clip.fileName)")
                }

            case .completed(let localURL, let tagged):
                completedClipExportRow(
                    localURL: localURL,
                    isVideo: clip.isVideo,
                    fileName: clip.fileName,
                    tagged: tagged,
                    completedMetadata: offload.completedMetadata(for: clip, quality: quality)
                )

            case .failed(let message):
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.orange)

            case .idle:
                EmptyView()
            }
        }
        .padding(12)
        .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func clipPrimaryAction(
        clip: CameraMediaClip,
        quality: OffloadQuality,
        status: MediaOffloadTransferStatus,
        cameraOnline: Bool,
        inCurrentManifest: Bool,
        proxyMissing: Bool,
        storageBlocked: Bool
    ) -> some View {
        switch status {
        case .downloading, .taggingMetadata:
            Button(role: .destructive) {
                offload.cancelTransfer(for: clip, quality: quality)
            } label: {
                Label("Cancel", systemImage: "xmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.bordered)

        case .paused:
            Button {
                Task { _ = await offload.downloadClip(clip, quality: quality) }
            } label: {
                Label("Resume", systemImage: "play.fill")
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(ConsolePalette.steelInteractive)
            .disabled(!cameraOnline || !inCurrentManifest || blockReason != nil || storageBlocked)

        case .completed:
            Button {
                offload.cancelTransfer(for: clip, quality: quality)
            } label: {
                Image(systemName: "trash")
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Remove temporary downloaded copy of \(clip.fileName)")

        case .idle, .failed:
            Button {
                Task { _ = await offload.downloadClip(clip, quality: quality) }
            } label: {
                Label(
                    quality == .proxyLRF ? "Pull .LRF" : "Pull Full",
                    systemImage: "arrow.down.circle.fill"
                )
                .font(.caption.weight(.semibold))
                .consoleSingleLinePill()
                .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint((proxyMissing || !inCurrentManifest) ? .gray : ConsolePalette.steelInteractive)
            .disabled(!cameraOnline || !inCurrentManifest || blockReason != nil || proxyMissing || storageBlocked)
        }
    }

    private var completedCachedCount: Int {
        offload.transfers.values.filter { $0.status.completedFileURL != nil }.count
    }

    private var pendingProxyClips: [CameraMediaClip] {
        offload.pendingProxyClips(for: selectedSession)
    }

    private func pullAllPendingProxies() async {
        guard !isBatchPullingProxies else { return }
        isBatchPullingProxies = true
        batchPullStoppedByBackground = (scenePhase != .active)
        defer { isBatchPullingProxies = false }
        let clipsToPull = pendingProxyClips
        for clip in clipsToPull {
            guard let session = selectedSession,
                  session.linkStatus.isConnected,
                  offload.isClipInCurrentManifest(clip, session: session),
                  blockReason == nil,
                  !batchPullStoppedByBackground
            else { break }
            _ = await offload.downloadClip(clip, quality: .proxyLRF)
            if offload.lastTransferPausedByBackgroundExpiration || batchPullStoppedByBackground {
                break
            }
        }
    }

    @ViewBuilder
    private func completedClipExportRow(
        localURL: URL,
        isVideo: Bool,
        fileName: String,
        tagged: Bool,
        completedMetadata: CompletedClipMetadata?
    ) -> some View {
        let readyLabel: String = {
            if tagged {
                return completedMetadata?.embeddedGPS == true
                    ? "Ready (tagged · GPS)"
                    : "Ready (tagged · no StageCam GPS)"
            }
            return "Ready on iPad (raw)"
        }()
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Label(
                    readyLabel,
                    systemImage: "checkmark.circle.fill"
                )
                .font(.caption2.weight(.semibold))
                .foregroundStyle(ConsolePalette.emeraldText)
                .consoleSingleLinePill()

                Spacer(minLength: 6)

                completedExportButtons(
                    localURL: localURL,
                    isVideo: isVideo,
                    fileName: fileName,
                    filesTitle: "Files / SSD",
                    expandButtons: false
                )
            }

            VStack(alignment: .leading, spacing: 8) {
                Label(
                    readyLabel,
                    systemImage: "checkmark.circle.fill"
                )
                .font(.caption2.weight(.semibold))
                .foregroundStyle(ConsolePalette.emeraldText)

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        completedExportButtons(
                            localURL: localURL,
                            isVideo: isVideo,
                            fileName: fileName,
                            filesTitle: "Files",
                            expandButtons: true
                        )
                    }
                    VStack(spacing: 6) {
                        completedExportButtons(
                            localURL: localURL,
                            isVideo: isVideo,
                            fileName: fileName,
                            filesTitle: "Files / SSD",
                            expandButtons: true
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func completedExportButtons(
        localURL: URL,
        isVideo: Bool,
        fileName: String,
        filesTitle: String,
        expandButtons: Bool
    ) -> some View {
        Button {
            Task { await saveToPhotos(url: localURL, isVideo: isVideo, fileName: fileName) }
        } label: {
            Label("Photos", systemImage: "photo.on.rectangle.angled")
                .font(.caption.weight(.semibold))
                .consoleSingleLinePill()
                .frame(minWidth: 44, maxWidth: expandButtons ? .infinity : nil, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .tint(ConsolePalette.steelInteractive)
        .disabled(isSavingToPhotos)
        .accessibilityLabel("Save \(fileName) to Apple Photos")

        Button {
            exportingFileURL = localURL
        } label: {
            Label(filesTitle, systemImage: "externaldrive.badge.plus")
                .font(.caption.weight(.semibold))
                .consoleSingleLinePill()
                .frame(minWidth: 44, maxWidth: expandButtons ? .infinity : nil, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel("Export \(fileName) to Files, iCloud Drive, or USB-C SSD")

        ShareLink(item: localURL) {
            Label("Share", systemImage: "square.and.arrow.up")
                .font(.caption.weight(.semibold))
                .consoleSingleLinePill()
                .frame(minWidth: 44, maxWidth: expandButtons ? .infinity : nil, minHeight: 44)
        }
        .buttonStyle(.bordered)
    }

    @ViewBuilder
    private func sidecarMatchBadge(
        clip: CameraMediaClip,
        quality: OffloadQuality,
        status: MediaOffloadTransferStatus,
        completedMetadata: CompletedClipMetadata?,
        resolution: TakeSidecarMatchResolution,
        resolvedMatch: (take: ShowTakeSidecar, camera: TakeCameraRecord?)?,
        hasStaleConfirmedTake: Bool,
        canRePullTagged: Bool
    ) -> some View {
        let candidates = resolution.candidates
        let needsTakeConfirmation = (resolution.isAmbiguous || hasStaleConfirmedTake) && !candidates.isEmpty

        if case .completed(_, let tagged) = status {
            if tagged {
                let title = completedMetadata?.takeTitle ?? "Take metadata"
                let gpsLabel = completedMetadata?.embeddedGPS == true ? "GPS embedded" : "no StageCam GPS"
                Label(
                    "Export file tagged: \(title) (\(gpsLabel))",
                    systemImage: "tag.fill"
                )
                .font(.caption2)
                .foregroundStyle(.blue)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Label(
                        "Export file raw (no StageCam tags added)",
                        systemImage: "doc.fill"
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                    if needsTakeConfirmation || (resolvedMatch != nil && canRePullTagged) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 6) {
                                completedTakeRePullControls(
                                    clip: clip,
                                    quality: quality,
                                    candidates: candidates,
                                    needsTakeConfirmation: needsTakeConfirmation,
                                    resolvedMatch: resolvedMatch,
                                    hasStaleConfirmedTake: hasStaleConfirmedTake,
                                    canRePullTagged: canRePullTagged
                                )
                            }
                            VStack(alignment: .leading, spacing: 6) {
                                completedTakeRePullControls(
                                    clip: clip,
                                    quality: quality,
                                    candidates: candidates,
                                    needsTakeConfirmation: needsTakeConfirmation,
                                    resolvedMatch: resolvedMatch,
                                    hasStaleConfirmedTake: hasStaleConfirmedTake,
                                    canRePullTagged: canRePullTagged
                                )
                            }
                        }
                    }
                }
            }
        } else if let resolvedMatch {
            HStack(spacing: 6) {
                Label(
                    "Matches take: \(resolvedMatch.take.displayTitle)\(resolvedMatch.take.locationTaggingEnabled ? " (GPS opt-in)" : "")",
                    systemImage: "tag.fill"
                )
                .font(.caption2)
                .foregroundStyle(.blue)

                if resolution.isAmbiguous {
                    Menu {
                        ForEach(candidates) { candidate in
                            Button {
                                offload.confirmTakeMatch(candidate.take.id, for: clip)
                            } label: {
                                Text(takeCandidateLabel(candidate))
                            }
                        }
                        Divider()
                        Button("Skip Take Tagging", role: .destructive) {
                            offload.clearConfirmedTakeMatch(for: clip)
                        }
                    } label: {
                        Text("Change")
                            .font(.caption2.weight(.semibold))
                            .consoleSingleLinePill()
                            .consoleAccessibleHitTarget()
                    }
                    .disabled(status.isInFlight)
                }
            }
        } else if needsTakeConfirmation {
            HStack(spacing: 6) {
                Label(
                    hasStaleConfirmedTake
                        ? "Previously confirmed take removed — confirm take to tag"
                        : "Ambiguous take (\(candidates.count) matches) — GPS skipped for next pull",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption2)
                .foregroundStyle(.orange)

                Menu {
                    ForEach(candidates) { candidate in
                        Button {
                            offload.confirmTakeMatch(candidate.take.id, for: clip)
                        } label: {
                            Text(takeCandidateLabel(candidate))
                        }
                    }
                    if hasStaleConfirmedTake {
                        Divider()
                        Button("Clear Take Selection", role: .destructive) {
                            offload.clearConfirmedTakeMatch(for: clip)
                        }
                    }
                } label: {
                    Text("Confirm Take")
                        .font(.caption2.weight(.semibold))
                        .consoleSingleLinePill()
                        .consoleAccessibleHitTarget()
                }
                .disabled(status.isInFlight)
                .accessibilityLabel("Confirm matching take for \(clip.fileName)")
            }
        }
    }

    @ViewBuilder
    private func completedTakeRePullControls(
        clip: CameraMediaClip,
        quality: OffloadQuality,
        candidates: [TakeSidecarMatchCandidate],
        needsTakeConfirmation: Bool,
        resolvedMatch: (take: ShowTakeSidecar, camera: TakeCameraRecord?)?,
        hasStaleConfirmedTake: Bool,
        canRePullTagged: Bool
    ) -> some View {
        if needsTakeConfirmation {
            Menu {
                ForEach(candidates) { candidate in
                    Button {
                        offload.confirmTakeMatch(candidate.take.id, for: clip)
                    } label: {
                        Text(takeCandidateLabel(candidate))
                    }
                }
                if resolvedMatch != nil || hasStaleConfirmedTake {
                    Divider()
                    Button("Clear Take Selection", role: .destructive) {
                        offload.clearConfirmedTakeMatch(for: clip)
                    }
                }
            } label: {
                Text(resolvedMatch == nil ? "Confirm Take" : "Take: \(resolvedMatch!.take.displayTitle)")
                    .font(.caption2.weight(.semibold))
                    .consoleTailTruncatingLabel()
                    .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
        }

        if resolvedMatch != nil, canRePullTagged {
            Button {
                Task { _ = await offload.downloadClip(clip, quality: quality) }
            } label: {
                Text("Re-pull Tagged")
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
                    .frame(minWidth: 44, minHeight: 44)
                    .padding(.horizontal, 6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
            .accessibilityLabel("Re-pull \(clip.fileName) with embedded take metadata")
        }
    }

    private func takeCandidateLabel(_ candidate: TakeSidecarMatchCandidate) -> String {
        let start = candidate.intervalStart.formatted(date: .omitted, time: .standard)
        let end = candidate.intervalEnd.formatted(date: .omitted, time: .standard)
        let shortID = String(candidate.take.id.uuidString.prefix(4))
        let gpsSuffix = candidate.take.locationTaggingEnabled ? " · GPS" : ""
        return "\(candidate.take.displayTitle) #\(shortID) (\(start)–\(end))\(gpsSuffix)"
    }

    private enum PhotosExportError: LocalizedError {
        case fileMissing(fileName: String)
        case assetCreationFailed(fileName: String)

        var errorDescription: String? {
            switch self {
            case .fileMissing(let fileName):
                "\(fileName) is no longer present on this iPad."
            case .assetCreationFailed(let fileName):
                "Photos rejected \(fileName). The file may be unreadable or in an unsupported format."
            }
        }
    }

    private func saveToPhotos(url: URL, isVideo: Bool, fileName: String) async {
        isSavingToPhotos = true
        defer { isSavingToPhotos = false }
        let auth = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard auth == .authorized || auth == .limited else {
            photosFeedbackIsError = true
            photosFeedback = "Photos permission denied. Enable Add Photos Only in iPad Settings to save clips."
            return
        }
        do {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw PhotosExportError.fileMissing(fileName: fileName)
            }
            let createdFlag = LockedBoolBox()
            try await PHPhotoLibrary.shared().performChanges {
                let request: PHAssetChangeRequest?
                if isVideo {
                    request = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                } else {
                    request = PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
                }
                createdFlag.set(request != nil)
            }
            guard createdFlag.get() else {
                throw PhotosExportError.assetCreationFailed(fileName: fileName)
            }
            photosFeedbackIsError = false
            photosFeedback = "Saved \(fileName) locally to the Photos library on this iPad."
        } catch {
            photosFeedbackIsError = true
            photosFeedback = "Could not save \(fileName) to Photos: \(error.localizedDescription)"
        }
    }

    private func banner(_ text: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
            Text(text)
                .font(.caption)
            Spacer()
        }
        .padding(10)
        .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(tint.opacity(0.35), lineWidth: 1)
        )
    }

    private func emptyPlaceholder(icon: String, title: String, detail: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(28)
        .background(Color(white: 0.08), in: RoundedRectangle(cornerRadius: 14))
    }
}

#if canImport(UIKit)
/// Native streaming document exporter (`UIDocumentPickerViewController(forExporting:asCopy:)`)
/// so large 4K clips copy directly to Files, iCloud Drive, or an external USB-C SSD without
/// loading file bytes into RAM.
private struct DocumentExportSheet: UIViewControllerRepresentable {
    let url: URL
    let onFinish: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onFinish: onFinish)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onFinish: (Bool) -> Void

        init(onFinish: @escaping (Bool) -> Void) {
            self.onFinish = onFinish
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onFinish(!urls.isEmpty)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onFinish(false)
        }
    }
}
#endif

private final class LockedBoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set(_ next: Bool) {
        lock.withLock { value = next }
    }

    func get() -> Bool {
        lock.withLock { value }
    }
}

/// Isolated progress view observing only a single active transfer's `MediaOffloadTransferProgress`
/// so throttled byte-progress ticks never invalidate sibling clip rows or header controls.
private struct TransferProgressSectionView: View {
    let progressModel: MediaOffloadTransferProgress?
    let fallbackProgress: MediaTransferProgress
    let fileName: String
    let onPause: () -> Void
    let onCancel: () -> Void

    var body: some View {
        let progress = progressModel?.progress ?? fallbackProgress
        VStack(alignment: .leading, spacing: 4) {
            if let fraction = progress.fractionCompleted {
                ProgressView(value: fraction)
                    .tint(.blue)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(.blue)
            }
            HStack {
                let written = CameraMediaClip.formatByteCount(progress.bytesWritten)
                if let total = progress.totalBytesExpected {
                    let pct = Int(((progress.fractionCompleted ?? 0) * 100).rounded())
                    Text("\(written) / \(CameraMediaClip.formatByteCount(total)) (\(pct)%)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(written) downloaded…")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: onPause) {
                    Text("Pause")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                        .padding(.horizontal, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Pause download of \(fileName)")

                Button(role: .destructive, action: onCancel) {
                    Text("Cancel")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .frame(minWidth: 44, minHeight: 44)
                        .padding(.horizontal, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Cancel download of \(fileName)")
            }
        }
    }
}
