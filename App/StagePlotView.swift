import StageCamKit
import SwiftUI

/// Dark-auditorium `#000000` interactive top-down Stage Plot with live zoom-responsive,
/// yaw-rotating FOV cones, translucent overlap shading, camera placement & heading calibration,
/// tap-stage-to-aim, live cone-drag slew, one-tap Vision "Aim All Gimbals", 1-tap Undo Aim,
/// and 1-tap save into `ShotRecallPresets`.
struct StagePlotView: View {
    enum InteractionMode: String, CaseIterable, Identifiable {
        case aim = "Aim"
        case place = "Place"
        case markers = "Markers"

        var id: String { rawValue }
    }

    let store: StageControllerStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.consoleAuditoriumDimActive) private var isDimmed

    @State private var mode: InteractionMode = .aim
    @State private var selectedCameraID: UUID?
    @State private var selectedMarkerID: UUID?
    @State private var lastTappedPoint: StagePlotPoint?
    @State private var lastAimedLabel: String?
    @State private var statusBanner: String?
    @State private var isShowingAddMarkerSheet = false
    @State private var newMarkerName = ""
    @State private var newMarkerSymbol = "mic.fill"
    @State private var dragCameraPositions: [UUID: StagePlotPoint] = [:]
    @State private var dragMarkerPositions: [UUID: StagePlotPoint] = [:]
    @State private var lastConeDragSlewAt: Date = .distantPast
    @State private var activeConeDragCameraID: UUID?
    @State private var coneDragInitialFraming: ShotRecallGimbalFraming?
    @State private var didCommitConeDragUndo = false
    @State private var aimFeedbackTrigger: Int = 0
    @State private var saveShotFeedbackTrigger: Int = 0
    @State private var addMarkerError: String?

    private var layout: StagePlotLayout {
        store.kit.stagePlot
    }

    private var allSessions: [ManagedCameraSession] {
        store.roster.controlsSessions
    }

    private var eligibleGimbalSessions: [DJIStationSession] {
        store.orderedSessions.filter { $0.featureProfile.supportsMotorizedGimbalAim }
    }

    private var effectiveSelectedCameraID: UUID? {
        if let selectedCameraID,
           allSessions.contains(where: { $0.cameraID == selectedCameraID })
        {
            return selectedCameraID
        }
        return eligibleGimbalSessions.first?.cameraID ?? allSessions.first?.cameraID
    }

    var body: some View {
        NavigationStack {
            ZStack {
                ConsolePalette.canvas.ignoresSafeArea()

                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    let renderItems = buildRenderItems()
                    let liveCones = renderItems.filter(\.isLiveForCoverage).map(\.cone)
                    let coverage = StagePlotFOVGeometry.coverageSummary(layout: layout, cones: liveCones)

                    VStack(spacing: 10) {
                        headerControlStrip(coverage: coverage)

                        if let message = statusBanner ?? store.gimbalAutoAim.lastResultSummary {
                            statusBannerView(message)
                        }

                        StagePlotFloorCanvas(
                            layout: layout,
                            renderItems: renderItems,
                            coverage: coverage,
                            mode: mode,
                            selectedCameraID: effectiveSelectedCameraID,
                            selectedMarkerID: selectedMarkerID,
                            lastTappedPoint: lastTappedPoint,
                            dragCameraPositions: $dragCameraPositions,
                            dragMarkerPositions: $dragMarkerPositions,
                            reduceMotion: reduceMotion,
                            onSelectCamera: { camID in
                                selectedCameraID = camID
                            },
                            onCommitCameraPosition: { camID, point in
                                commitCameraPlacement(cameraID: camID, point: point)
                            },
                            onTapStagePoint: { point in
                                handleTapStagePoint(point, label: nil)
                            },
                            onTapMarker: { marker in
                                handleTapMarker(marker)
                            },
                            onCommitMarkerPosition: { markerID, point in
                                commitMarkerPosition(markerID: markerID, point: point)
                            },
                            onDragConeHandleChanged: { item, targetPoint in
                                handleConeHandleDrag(item: item, targetPoint: targetPoint, isFinal: false)
                            },
                            onDragConeHandleEnded: { item, targetPoint in
                                handleConeHandleDrag(item: item, targetPoint: targetPoint, isFinal: true)
                            }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                        if mode == .place, let selectedItem = renderItems.first(where: { $0.cameraID == effectiveSelectedCameraID }) {
                            cameraPlacementInspectorBar(for: selectedItem)
                        } else if mode == .markers {
                            markerManagementBar
                        }

                        actionBar(renderItems: renderItems)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
            }
            .navigationTitle("Stage Plot")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if mode == .markers {
                        Button {
                            newMarkerName = ""
                            newMarkerSymbol = "mic.fill"
                            isShowingAddMarkerSheet = true
                        } label: {
                            Label("Add Marker", systemImage: "plus")
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel("Add stage marker")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .sheet(isPresented: $isShowingAddMarkerSheet) {
                addMarkerSheet
            }
            .sensoryFeedback(.impact(weight: .medium), trigger: aimFeedbackTrigger)
            .sensoryFeedback(.success, trigger: saveShotFeedbackTrigger)
        }
        .tint(ConsolePalette.interactiveTint(dimmed: isDimmed))
        .preferredColorScheme(.dark)
    }

    // MARK: - Data Assembly

    private func buildRenderItems() -> [StagePlotCameraRenderItem] {
        let sessions = allSessions
        let total = sessions.count
        return sessions.enumerated().map { index, managed in
            var placement = layout.resolvedPlacement(
                for: managed.cameraID,
                index: index,
                totalCount: total
            )
            if let dragged = dragCameraPositions[managed.cameraID] {
                placement.x = dragged.x
                placement.y = dragged.y
            }

            let profile = managed.featureProfile
            let zoomFactor: Double
            let liveYaw: Double
            let hasFreshAttitude: Bool
            let isPreviewStalled: Bool
            switch managed {
            case .dji(let dji):
                zoomFactor = dji.hasReportedZoomFactor ? dji.currentZoomFactor : 1.0
                if profile.supportsMotorizedGimbalAim {
                    if let fresh = dji.currentGimbalFramingSnapshot {
                        liveYaw = fresh.yawDeg
                        hasFreshAttitude = true
                    } else {
                        liveYaw = 0.0
                        hasFreshAttitude = false
                    }
                } else {
                    liveYaw = 0.0
                    hasFreshAttitude = true
                }
                isPreviewStalled = dji.liveVideo.state == .stalled || dji.liveVideo.state == .pausedForThermal
            case .phone(let phone):
                zoomFactor = phone.hasReportedZoomFactor ? phone.currentZoomFactor : 1.0
                liveYaw = 0.0
                hasFreshAttitude = true
                isPreviewStalled = phone.previewState == .stalled || phone.previewState == .pausedForThermal
            }

            let isLiveForCoverage = managed.linkStatus.isConnected && hasFreshAttitude
            let tally = StagePlotTallyKind.resolve(
                linkStatus: managed.linkStatus,
                recordingPhase: managed.presentation.rosterStatus.recordingPhase,
                isPreviewStalled: isPreviewStalled || (managed.linkStatus.isConnected && !hasFreshAttitude)
            )
            let cone = StagePlotFOVGeometry.cone(
                placement: placement,
                profile: profile,
                zoomFactor: zoomFactor,
                liveGimbalYawDegrees: liveYaw,
                venueWidthMeters: layout.venueWidthMeters,
                venueDepthMeters: layout.venueDepthMeters
            )
            return StagePlotCameraRenderItem(
                cameraID: managed.cameraID,
                nickname: managed.camera.nickname,
                role: managed.camera.role,
                modelName: managed.camera.modelName,
                placement: placement,
                cone: cone,
                tally: tally,
                zoomFactor: zoomFactor,
                liveGimbalYawDeg: liveYaw,
                hasFreshAttitude: hasFreshAttitude,
                isLiveForCoverage: isLiveForCoverage,
                isGimbalCapable: profile.supportsMotorizedGimbalAim,
                isConnected: managed.linkStatus.isConnected,
                isRecording: managed.presentation.rosterStatus.recordingPhase.isConfirmedRecording
            )
        }
    }

    // MARK: - Header & Mode Controls

    private func headerControlStrip(coverage: StagePlotCoverageSummary) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                modePicker
                Spacer(minLength: 4)
                coveragePills(coverage: coverage)
                safetyStatusPill
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    modePicker
                    Spacer(minLength: 4)
                    safetyStatusPill
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    coveragePills(coverage: coverage)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(ConsolePalette.cardFill(dimmed: isDimmed), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(ConsolePalette.cardBorder(contrast: colorSchemeContrast), lineWidth: 0.75)
        )
    }

    private var modePicker: some View {
        Picker("Mode", selection: $mode) {
            ForEach(InteractionMode.allCases) { item in
                Text(item.rawValue).tag(item)
            }
        }
        .pickerStyle(.segmented)
        .frame(maxWidth: 230)
        .accessibilityLabel("Stage Plot interaction mode")
    }

    private func coveragePills(coverage: StagePlotCoverageSummary) -> some View {
        HStack(spacing: 6) {
            coverageMetricPill(
                label: "\(coverage.coveredPercent)% Covered",
                tint: coverage.coveredPercent >= 75 ? ConsolePalette.emeraldText : ConsolePalette.steelHighlight
            )
            coverageMetricPill(
                label: "\(coverage.overlapPercent)% Overlap",
                tint: ConsolePalette.steelHighlight
            )
            coverageMetricPill(
                label: "\(coverage.blindSpotPercent)% Blind",
                tint: coverage.blindSpotPercent > 25 ? ConsolePalette.amberText : .secondary
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Stage coverage summary")
        .accessibilityValue(coverage.spokenSummary)
    }

    private func coverageMetricPill(label: String, tint: Color) -> some View {
        Text(label)
            .font(.caption2.weight(.semibold).monospacedDigit())
            .consoleSingleLinePill()
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.white.opacity(0.06), in: Capsule())
    }

    private var safetyStatusPill: some View {
        let unlocked = store.kit.preferences.allowAutoAimWhileRecording
        return HStack(spacing: 4) {
            Image(systemName: unlocked ? "lock.open.fill" : "lock.shield.fill")
                .font(.caption2.weight(.semibold))
            Text(unlocked ? "Live Aim Unlocked" : "Stopped Only")
                .font(.caption2.weight(.semibold))
                .consoleSingleLinePill()
        }
        .foregroundStyle(unlocked ? ConsolePalette.amberText : ConsolePalette.emeraldText)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            (unlocked ? ConsolePalette.amberWarning : ConsolePalette.emeraldReady).opacity(0.16),
            in: Capsule()
        )
        .accessibilityLabel(
            unlocked
                ? "Auto-aim unlocked while recording"
                : "Pre-show safety active: auto-aim moves stopped cameras only"
        )
    }

    private func statusBannerView(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: store.gimbalAutoAim.isAiming ? "scope" : "info.circle.fill")
                .font(.caption)
                .foregroundStyle(ConsolePalette.steelHighlight)
            Text(message)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(2)
            Spacer(minLength: 4)
            Button {
                statusBanner = nil
                store.gimbalAutoAim.clearLastResultSummary()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .consoleAccessibleHitTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss status message")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(ConsolePalette.elevatedSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(ConsolePalette.hairline, lineWidth: 0.75)
        )
    }

    // MARK: - Placement & Marker Inspector Bars

    private func cameraPlacementInspectorBar(for item: StagePlotCameraRenderItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.nickname)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .consoleTailTruncatingLabel()
                    Text(
                        item.isGimbalCapable
                            ? "Motorized Gimbal · \(Int(item.cone.horizontalFOVDegrees.rounded()))° HFOV · \(OpticalLens.formatZoomLabel(item.zoomFactor))"
                            : "Fixed Camera · \(Int(item.cone.horizontalFOVDegrees.rounded()))° HFOV · \(OpticalLens.formatZoomLabel(item.zoomFactor))"
                    )
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .consoleTailTruncatingLabel()
                }
                Spacer(minLength: 4)

                Menu {
                    ForEach(layout.markers) { marker in
                        Button {
                            alignCamera(item, toMarker: marker)
                        } label: {
                            Label("Align to \(marker.name)", systemImage: marker.symbolName)
                        }
                    }
                } label: {
                    Label("Align Heading", systemImage: "scope")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .padding(.horizontal, 10)
                        .frame(minHeight: 36)
                        .background(ConsolePalette.steelInteractive.opacity(0.24), in: Capsule())
                        .foregroundStyle(ConsolePalette.steelHighlight)
                        .consoleAccessibleHitTarget()
                }
                .accessibilityLabel("Calibrate base heading of \(item.nickname) to a stage marker")
            }

            HStack(spacing: 10) {
                Text("Base Heading")
                    .font(.caption2.smallCaps().weight(.semibold))
                    .foregroundStyle(.secondary)
                Button {
                    adjustBaseHeading(for: item, delta: -5)
                } label: {
                    Text("-5°")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .consoleSingleLinePill()
                        .padding(.horizontal, 8)
                        .frame(minHeight: 32)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        .consoleAccessibleHitTarget()
                }
                .buttonStyle(.plain)

                Slider(
                    value: Binding(
                        get: { item.placement.baseHeadingDegrees },
                        set: { newHeading in
                            var updated = item.placement
                            updated.baseHeadingDegrees = StagePlotFOVGeometry.wrapSignedDegrees(newHeading)
                            if !store.updateStagePlot({ $0.upsertPlacement(updated) }) {
                                statusBanner = store.lastError ?? "Could not save Stage Plot."
                            }
                        }
                    ),
                    in: -180.0...180.0,
                    step: 1.0
                )
                .accessibilityLabel("Base heading degrees for \(item.nickname)")

                Button {
                    adjustBaseHeading(for: item, delta: 5)
                } label: {
                    Text("+5°")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .consoleSingleLinePill()
                        .padding(.horizontal, 8)
                        .frame(minHeight: 32)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        .consoleAccessibleHitTarget()
                }
                .buttonStyle(.plain)

                Text("\(Int(item.placement.baseHeadingDegrees.rounded()))°")
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(width: 44, alignment: .trailing)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ConsolePalette.cardFill(dimmed: isDimmed), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(ConsolePalette.cardBorder(contrast: colorSchemeContrast), lineWidth: 0.75)
        )
    }

    private var markerManagementBar: some View {
        HStack(spacing: 8) {
            Text("Drag markers on stage or tap + to add performer spots.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 4)
            if let markerID = selectedMarkerID,
               let marker = layout.markers.first(where: { $0.id == markerID })
            {
                Button(role: .destructive) {
                    if store.updateStagePlot({ $0.removeMarker(id: marker.id) }) {
                        selectedMarkerID = nil
                        statusBanner = "Removed marker \(marker.name)."
                    } else {
                        statusBanner = store.lastError ?? "Could not remove marker \(marker.name)."
                    }
                } label: {
                    Label("Delete \(marker.name)", systemImage: "trash")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .padding(.horizontal, 10)
                        .frame(minHeight: 36)
                        .background(ConsolePalette.crimsonTally.opacity(0.24), in: Capsule())
                        .foregroundStyle(ConsolePalette.crimsonBadge)
                        .consoleAccessibleHitTarget()
                }
                .buttonStyle(.plain)
            }
            Button {
                newMarkerName = ""
                newMarkerSymbol = "mic.fill"
                isShowingAddMarkerSheet = true
            } label: {
                Label("Add Marker", systemImage: "plus")
                    .font(.caption.weight(.semibold))
                    .consoleSingleLinePill()
                    .padding(.horizontal, 10)
                    .frame(minHeight: 36)
                    .background(ConsolePalette.steelInteractive.opacity(0.24), in: Capsule())
                    .foregroundStyle(ConsolePalette.steelHighlight)
                    .consoleAccessibleHitTarget()
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ConsolePalette.cardFill(dimmed: isDimmed), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(ConsolePalette.cardBorder(contrast: colorSchemeContrast), lineWidth: 0.75)
        )
    }

    // MARK: - Bottom Action Bar

    private func actionBar(renderItems: [StagePlotCameraRenderItem]) -> some View {
        let hasUndo = store.gimbalAutoAim.hasUndoSnapshot()
        let selectedGimbalSession = effectiveSelectedCameraID.flatMap { store.sessions[$0] }
            .flatMap { $0.featureProfile.supportsMotorizedGimbalAim ? $0 : nil }
            ?? eligibleGimbalSessions.first

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    Task {
                        let result = await store.gimbalAutoAim.aimAllWithVision()
                        statusBanner = result.summary
                        if result.aimedCount > 0 { aimFeedbackTrigger &+= 1 }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if store.gimbalAutoAim.isAiming {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                        } else {
                            Image(systemName: "sparkles")
                                .font(.caption.weight(.semibold))
                        }
                        Text("Aim All Gimbals (Vision)")
                            .font(.caption.weight(.semibold))
                            .consoleSingleLinePill()
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .background(
                        eligibleGimbalSessions.isEmpty
                            ? ConsolePalette.offlineNeutral
                            : ConsolePalette.interactiveTint(dimmed: isDimmed),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .disabled(eligibleGimbalSessions.isEmpty || store.gimbalAutoAim.isAiming)
                .accessibilityLabel("Aim all connected gimbal cameras using on-device Vision")

                Button {
                    Task {
                        let result = await store.gimbalAutoAim.undoLastAim()
                        statusBanner = result.summary
                        if result.aimedCount > 0 { aimFeedbackTrigger &+= 1 }
                    }
                } label: {
                    Label("Undo Aim", systemImage: "arrow.uturn.backward")
                        .font(.caption.weight(.semibold))
                        .consoleSingleLinePill()
                        .foregroundStyle(hasUndo ? .white : .secondary)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(
                            hasUndo ? ConsolePalette.elevatedSurface : Color.white.opacity(0.05),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    hasUndo ? ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast) : Color.white.opacity(0.08),
                                    lineWidth: 0.75
                                )
                        )
                }
                .buttonStyle(.plain)
                .disabled(!hasUndo || store.gimbalAutoAim.isAiming)
                .accessibilityLabel("Undo last gimbal auto-aim")

                if let targetSession = selectedGimbalSession {
                    Button {
                        saveCurrentFramingToShotPreset(for: targetSession)
                    } label: {
                        Label("Save Shot (\(targetSession.camera.nickname))", systemImage: "bookmark.fill")
                            .font(.caption.weight(.semibold))
                            .consoleSingleLinePill()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .background(ConsolePalette.elevatedSurface, in: Capsule())
                            .overlay(
                                Capsule()
                                    .strokeBorder(ConsolePalette.hudHairline, lineWidth: 0.75)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!targetSession.linkStatus.isConnected)
                    .accessibilityLabel("Save current framing of \(targetSession.camera.nickname) to Shot Recall Presets")
                }
            }
            .padding(.horizontal, 2)
        }
    }

    // MARK: - Add Marker Sheet

    private var addMarkerSheet: some View {
        let symbolOptions = ["mic.fill", "guitars.fill", "pianokeys", "music.note", "star.fill", "person.fill"]
        return NavigationStack {
            Form {
                Section("Stage Marker") {
                    TextField("Name (e.g. Bass, Horns, Soloist)", text: $newMarkerName)
                        .autocorrectionDisabled()
                    HStack(spacing: 10) {
                        ForEach(symbolOptions, id: \.self) { symbol in
                            Button {
                                newMarkerSymbol = symbol
                            } label: {
                                Image(systemName: symbol)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(newMarkerSymbol == symbol ? .white : .secondary)
                                    .frame(width: 44, height: 44)
                                    .background(
                                        newMarkerSymbol == symbol ? ConsolePalette.steelInteractive : Color.white.opacity(0.08),
                                        in: RoundedRectangle(cornerRadius: 10)
                                    )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Symbol \(symbol)")
                        }
                    }
                }
                if let addMarkerError {
                    Section {
                        Text(addMarkerError)
                            .font(.caption)
                            .foregroundStyle(ConsolePalette.amberText)
                    }
                }
            }
            .consoleFormStyle(dimmed: isDimmed)
            .navigationTitle("Add Stage Marker")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        addMarkerError = nil
                        isShowingAddMarkerSheet = false
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        let cleaned = StagePlotMarker.sanitizeName(newMarkerName)
                        let center = layout.stageBounds.center
                        let marker = StagePlotMarker(
                            name: cleaned.isEmpty ? "Marker \(layout.markers.count + 1)" : cleaned,
                            x: center.x,
                            y: center.y,
                            symbolName: newMarkerSymbol
                        )
                        if store.updateStagePlot({ $0.upsertMarker(marker) }) {
                            selectedMarkerID = marker.id
                            statusBanner = "Added stage marker \(marker.name)."
                            addMarkerError = nil
                            isShowingAddMarkerSheet = false
                        } else {
                            addMarkerError = store.lastError ?? "Could not save stage marker."
                        }
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Actions

    private func commitCameraPlacement(cameraID: UUID, point: StagePlotPoint) {
        dragCameraPositions.removeValue(forKey: cameraID)
        let sessions = allSessions
        let idx = sessions.firstIndex(where: { $0.cameraID == cameraID }) ?? 0
        var placement = layout.resolvedPlacement(for: cameraID, index: idx, totalCount: sessions.count)
        placement.x = point.x
        placement.y = point.y
        if !store.updateStagePlot({ $0.upsertPlacement(placement) }) {
            statusBanner = store.lastError ?? "Could not save camera position."
        }
    }

    private func commitMarkerPosition(markerID: UUID, point: StagePlotPoint) {
        dragMarkerPositions.removeValue(forKey: markerID)
        guard var marker = layout.markers.first(where: { $0.id == markerID }) else { return }
        marker.x = point.x
        marker.y = point.y
        if !store.updateStagePlot({ $0.upsertMarker(marker) }) {
            statusBanner = store.lastError ?? "Could not save marker position."
        }
    }

    private func adjustBaseHeading(for item: StagePlotCameraRenderItem, delta: Double) {
        var updated = item.placement
        updated.baseHeadingDegrees = StagePlotFOVGeometry.wrapSignedDegrees(updated.baseHeadingDegrees + delta)
        if !store.updateStagePlot({ $0.upsertPlacement(updated) }) {
            statusBanner = store.lastError ?? "Could not save camera heading."
        }
    }

    private func alignCamera(_ item: StagePlotCameraRenderItem, toMarker marker: StagePlotMarker) {
        let verifiedYaw: Double
        if item.isGimbalCapable {
            guard let freshSnapshot = store.sessions[item.cameraID]?.currentGimbalFramingSnapshot else {
                statusBanner = "Waiting for fresh gimbal attitude telemetry from \(item.nickname) before calibrating heading."
                return
            }
            verifiedYaw = freshSnapshot.yawDeg
        } else {
            verifiedYaw = 0.0
        }

        let saved = store.updateStagePlot { draft in
            draft.upsertPlacement(item.placement)
            draft.alignCameraHeading(
                cameraID: item.cameraID,
                liveGimbalYawDeg: verifiedYaw,
                toAnchorPoint: marker.point
            )
        }
        statusBanner = saved
            ? "Aligned \(item.nickname) heading to \(marker.name)."
            : (store.lastError ?? "Could not save calibrated heading.")
    }

    private func handleTapMarker(_ marker: StagePlotMarker) {
        selectedMarkerID = marker.id
        if mode == .aim {
            handleTapStagePoint(marker.point, label: marker.name, targetHeightMeters: marker.heightMeters)
        }
    }

    private func handleTapStagePoint(
        _ point: StagePlotPoint,
        label: String?,
        targetHeightMeters: Double? = nil
    ) {
        lastTappedPoint = point
        lastAimedLabel = label

        let gimbals = eligibleGimbalSessions
        guard !gimbals.isEmpty else {
            statusBanner = "No motorized gimbal cameras in active kit to aim."
            return
        }

        let sessions = allSessions
        var targets: [UUID: (yawDeg: Double, pitchDeg: Double, durationSeconds: Double)] = [:]
        var clampedIDs: Set<UUID> = []
        for dji in gimbals {
            let idx = sessions.firstIndex(where: { $0.cameraID == dji.cameraID }) ?? 0
            let placement = layout.resolvedPlacement(for: dji.cameraID, index: idx, totalCount: sessions.count)
            let liveYaw = dji.currentGimbalFramingSnapshot?.yawDeg ?? 0.0
            let livePitch = dji.currentGimbalFramingSnapshot?.pitchDeg ?? 0.0
            let bearing = StagePlotFOVGeometry.bearingToTarget(
                from: placement,
                to: point,
                targetHeightMeters: targetHeightMeters,
                venueWidthMeters: layout.venueWidthMeters,
                venueDepthMeters: layout.venueDepthMeters,
                currentYawDeg: liveYaw,
                currentPitchDeg: livePitch,
                limits: dji.gimbalAimLimits
            )
            if bearing.wasClamped || !bearing.isWithinGimbalReach {
                clampedIDs.insert(dji.cameraID)
            }
            let delta = abs(bearing.targetYawDegrees - liveYaw)
            let duration = GimbalAimMath.recommendedDuration(forAngularDistanceDeg: delta)
            targets[dji.cameraID] = (bearing.targetYawDegrees, bearing.targetPitchDegrees, duration)
        }

        let title = label.map { "Aim at \($0)" } ?? "Stage Plot Aim"
        Task {
            let result = await store.gimbalAutoAim.aimCameras(
                targets: targets,
                title: title,
                recordUndo: true,
                clampedTargetCameraIDs: clampedIDs
            )
            statusBanner = result.summary
            if result.aimedCount > 0 { aimFeedbackTrigger &+= 1 }
        }
    }

    private func handleConeHandleDrag(
        item: StagePlotCameraRenderItem,
        targetPoint: StagePlotPoint,
        isFinal: Bool
    ) {
        guard item.isGimbalCapable, let dji = store.sessions[item.cameraID] else { return }
        if activeConeDragCameraID != item.cameraID {
            activeConeDragCameraID = item.cameraID
            coneDragInitialFraming = dji.currentGimbalFramingSnapshot
            didCommitConeDragUndo = false
        }
        let now = Date()
        if !isFinal && now.timeIntervalSince(lastConeDragSlewAt) < 0.16 {
            return
        }
        lastConeDragSlewAt = now

        let liveYaw = dji.currentGimbalFramingSnapshot?.yawDeg ?? 0.0
        let livePitch = dji.currentGimbalFramingSnapshot?.pitchDeg ?? 0.0
        let bearing = StagePlotFOVGeometry.bearingToTarget(
            from: item.placement,
            to: targetPoint,
            venueWidthMeters: layout.venueWidthMeters,
            venueDepthMeters: layout.venueDepthMeters,
            currentYawDeg: liveYaw,
            currentPitchDeg: livePitch,
            limits: dji.gimbalAimLimits
        )
        let clampedSet: Set<UUID> = (bearing.wasClamped || !bearing.isWithinGimbalReach) ? [item.cameraID] : []
        let shouldAttemptUndo = !didCommitConeDragUndo
        let capturedInitialFraming = coneDragInitialFraming
        let gestureCameraID = item.cameraID
        if isFinal {
            activeConeDragCameraID = nil
            coneDragInitialFraming = nil
            didCommitConeDragUndo = false
        }

        Task {
            let overrideUndo: [UUID: ShotRecallGimbalFraming] =
                (shouldAttemptUndo && capturedInitialFraming != nil)
                ? [gestureCameraID: capturedInitialFraming!]
                : [:]
            let result = await store.gimbalAutoAim.aimCameras(
                targets: [gestureCameraID: (bearing.targetYawDegrees, bearing.targetPitchDegrees, isFinal ? 0.35 : 0.2)],
                title: "Slew \(item.nickname)",
                recordUndo: shouldAttemptUndo,
                overrideUndoFramings: overrideUndo,
                clampedTargetCameraIDs: clampedSet
            )
            if result.aimedCount > 0 && activeConeDragCameraID == gestureCameraID {
                didCommitConeDragUndo = true
            }
            if isFinal || !result.results.allSatisfy(\.isSuccess) || !clampedSet.isEmpty {
                statusBanner = result.summary
            }
        }
    }

    private func saveCurrentFramingToShotPreset(for session: DJIStationSession) {
        let existing = store.shotPresets(for: session.cameraID)
        let suggestedName: String = {
            if let lastAimedLabel, !lastAimedLabel.isEmpty {
                return lastAimedLabel
            }
            return "Stage \(existing.count + 1)"
        }()
        guard let draft = session.captureCurrentShotPreset(name: suggestedName) else {
            statusBanner = "Waiting for live gimbal pose from \(session.camera.nickname) before saving Shot Recall preset."
            return
        }
        if store.saveShotPreset(draft, for: session.cameraID) {
            statusBanner = "Saved Shot Recall preset \"\(draft.name)\" for \(session.camera.nickname)."
            saveShotFeedbackTrigger &+= 1
        } else {
            statusBanner = store.lastError ?? "Could not save Shot Recall preset."
        }
    }
}

// MARK: - Tally Coloring & Render Data

private enum StagePlotTallyKind {
    case recording
    case warning
    case idle
    case offline

    static func resolve(
        linkStatus: CameraLinkStatus,
        recordingPhase: CameraRecordingPhase,
        isPreviewStalled: Bool
    ) -> StagePlotTallyKind {
        if recordingPhase.isConfirmedRecording {
            return .recording
        }
        if !linkStatus.isConnected {
            return .offline
        }
        if isPreviewStalled || recordingPhase == .unknown {
            return .warning
        }
        return .idle
    }

    var coneFillColor: Color {
        switch self {
        case .recording: ConsolePalette.crimsonBadge
        case .warning: ConsolePalette.amberWarning
        case .idle: ConsolePalette.steelHighlight
        case .offline: Color(white: 0.45)
        }
    }

    var badgeBorderColor: Color {
        switch self {
        case .recording: ConsolePalette.crimsonBadge
        case .warning: ConsolePalette.amberText
        case .idle: ConsolePalette.steelHighlight
        case .offline: Color.white.opacity(0.25)
        }
    }

    var accessibilityStateText: String {
        switch self {
        case .recording: "Recording"
        case .warning: "Warning"
        case .idle: "Ready"
        case .offline: "Offline"
        }
    }
}

private struct StagePlotCameraRenderItem: Identifiable {
    var id: UUID { cameraID }
    let cameraID: UUID
    let nickname: String
    let role: String
    let modelName: String
    let placement: StagePlotCameraPlacement
    let cone: StagePlotFOVCone
    let tally: StagePlotTallyKind
    let zoomFactor: Double
    let liveGimbalYawDeg: Double
    let hasFreshAttitude: Bool
    let isLiveForCoverage: Bool
    let isGimbalCapable: Bool
    let isConnected: Bool
    let isRecording: Bool
}

// MARK: - Interactive OLED Stage Plot Floor Canvas

private struct StagePlotFloorCanvas: View {
    let layout: StagePlotLayout
    let renderItems: [StagePlotCameraRenderItem]
    let coverage: StagePlotCoverageSummary
    let mode: StagePlotView.InteractionMode
    let selectedCameraID: UUID?
    let selectedMarkerID: UUID?
    let lastTappedPoint: StagePlotPoint?
    @Binding var dragCameraPositions: [UUID: StagePlotPoint]
    @Binding var dragMarkerPositions: [UUID: StagePlotPoint]
    let reduceMotion: Bool
    let onSelectCamera: (UUID) -> Void
    let onCommitCameraPosition: (UUID, StagePlotPoint) -> Void
    let onTapStagePoint: (StagePlotPoint) -> Void
    let onTapMarker: (StagePlotMarker) -> Void
    let onCommitMarkerPosition: (UUID, StagePlotPoint) -> Void
    let onDragConeHandleChanged: (StagePlotCameraRenderItem, StagePlotPoint) -> Void
    let onDragConeHandleEnded: (StagePlotCameraRenderItem, StagePlotPoint) -> Void

    var body: some View {
        let venueAspect = max(layout.venueWidthMeters / max(layout.venueDepthMeters, 1.0), 0.3)
        GeometryReader { proxy in
            let size = proxy.size
            ZStack {
                // Layer 1: OLED #000000 backdrop, architectural grid, stage deck, and translucent FOV cones.
                Canvas { context, canvasSize in
                    drawFloorAndStage(in: &context, size: canvasSize)
                    drawFOVCones(in: &context, size: canvasSize)
                    if let tapped = lastTappedPoint, mode == .aim {
                        drawAimReticle(at: tapped, in: &context, size: canvasSize)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { location in
                    guard mode == .aim, size.width > 1, size.height > 1 else { return }
                    let pt = StagePlotPoint(x: location.x / size.width, y: location.y / size.height)
                    onTapStagePoint(pt)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Top-down Stage Plot floor plan")
                .accessibilityValue(coverage.spokenSummary)

                // Layer 2: Interactive Stage Markers (`>= 44x44 pt` accessible buttons).
                ForEach(layout.markers) { marker in
                    let pt = dragMarkerPositions[marker.id] ?? marker.point
                    let hits = coverage.markerCoverageCounts[marker.id] ?? 0
                    markerNodeView(marker: marker, coverageCount: hits, size: size)
                        .position(x: pt.x * size.width, y: pt.y * size.height)
                }

                // Layer 3: Gimbal Cone Drag Handles (Aim mode only, motorized gimbals with fresh pose).
                if mode == .aim {
                    ForEach(renderItems.filter { $0.isGimbalCapable && $0.isLiveForCoverage }) { item in
                        let handlePt = item.cone.centerHandlePoint
                        coneDragHandleView(item: item, size: size)
                            .position(x: handlePt.x * size.width, y: handlePt.y * size.height)
                    }
                }

                // Layer 4: Camera Nodes (draggable in Place mode, selectable in Aim mode).
                ForEach(renderItems) { item in
                    cameraNodeView(item: item, size: size)
                        .position(x: item.placement.x * size.width, y: item.placement.y * size.height)
                }
            }
            .coordinateSpace(name: "stagePlotCanvas")
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(ConsolePalette.hudHairline, lineWidth: 1)
            )
        }
        .aspectRatio(venueAspect, contentMode: .fit)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: lastTappedPoint)
    }

    // MARK: - Canvas Drawing

    private func drawFloorAndStage(in context: inout GraphicsContext, size: CGSize) {
        // Pure OLED #000000 floor.
        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black))

        // Subtle architectural venue grid (10x8 divisions).
        var gridPath = Path()
        for col in 1..<10 {
            let x = size.width * CGFloat(col) / 10.0
            gridPath.move(to: CGPoint(x: x, y: 0))
            gridPath.addLine(to: CGPoint(x: x, y: size.height))
        }
        for row in 1..<8 {
            let y = size.height * CGFloat(row) / 8.0
            gridPath.move(to: CGPoint(x: 0, y: y))
            gridPath.addLine(to: CGPoint(x: size.width, y: y))
        }
        context.stroke(gridPath, with: .color(Color.white.opacity(0.05)), lineWidth: 0.75)

        // Stage deck surface.
        let stage = layout.stageBounds
        let stageRect = CGRect(
            x: stage.minX * size.width,
            y: stage.minY * size.height,
            width: stage.width * size.width,
            height: stage.height * size.height
        )
        let stageRounded = Path(roundedRect: stageRect, cornerRadius: 10)
        context.fill(stageRounded, with: .color(Color(red: 0.08, green: 0.09, blue: 0.115)))
        context.stroke(stageRounded, with: .color(Color.white.opacity(0.22)), lineWidth: 1.25)

        // Downstage lip highlight bar.
        var lipPath = Path()
        lipPath.move(to: CGPoint(x: stageRect.minX + 10, y: stageRect.maxY))
        lipPath.addLine(to: CGPoint(x: stageRect.maxX - 10, y: stageRect.maxY))
        context.stroke(lipPath, with: .color(ConsolePalette.steelHighlight.opacity(0.45)), lineWidth: 2.0)

        // Architectural labels.
        let stageLabel = Text("STAGE")
            .font(.caption2.smallCaps().weight(.semibold))
            .foregroundStyle(Color.white.opacity(0.42))
        context.draw(stageLabel, at: CGPoint(x: stageRect.midX, y: stageRect.minY + 12))

        let houseLabel = Text("HOUSE / FOH")
            .font(.caption2.smallCaps().weight(.semibold))
            .foregroundStyle(Color.white.opacity(0.28))
        context.draw(houseLabel, at: CGPoint(x: size.width * 0.5, y: size.height - 14))
    }

    private func drawFOVCones(in context: inout GraphicsContext, size: CGSize) {
        // Because the canvas preserves `venueWidthMeters / venueDepthMeters`, pointsPerMeter is
        // isotropic horizontally and vertically — matching `StagePlotFOVCone.contains` identically.
        let pointsPerMeter = size.width / max(layout.venueWidthMeters, 1.0)
        for item in renderItems where item.isLiveForCoverage {
            let origin = CGPoint(x: item.cone.origin.x * size.width, y: item.cone.origin.y * size.height)
            let radius = item.cone.rangeMeters * pointsPerMeter
            let halfAngle = item.cone.horizontalFOVDegrees * 0.5
            let heading = item.cone.worldHeadingDegrees

            // Convert top-down heading (0° = up/-Y, +90° = right/+X) to CoreGraphics radians (0 = +X, +pi/2 = +Y).
            let startRad = (heading - halfAngle - 90.0) * .pi / 180.0
            let endRad = (heading + halfAngle - 90.0) * .pi / 180.0

            var conePath = Path()
            conePath.move(to: origin)
            conePath.addArc(
                center: origin,
                radius: radius,
                startAngle: Angle(radians: startRad),
                endAngle: Angle(radians: endRad),
                clockwise: false
            )
            conePath.closeSubpath()

            // Translucent radial gradient naturally compounds where multiple cones overlap!
            let baseColor = item.tally.coneFillColor
            let innerOpacity = item.tally == .offline ? 0.10 : 0.26
            let outerOpacity = item.tally == .offline ? 0.02 : 0.06
            let gradient = Gradient(colors: [
                baseColor.opacity(innerOpacity),
                baseColor.opacity(outerOpacity),
            ])
            context.fill(
                conePath,
                with: .radialGradient(
                    gradient,
                    center: origin,
                    startRadius: 4,
                    endRadius: max(radius, 8)
                )
            )

            // Crisp FOV edge strokes.
            let isSelected = item.cameraID == selectedCameraID
            context.stroke(
                conePath,
                with: .color(baseColor.opacity(isSelected ? 0.85 : 0.45)),
                lineWidth: isSelected ? 1.5 : 1.0
            )

            // Subtle centerline bearing ray.
            let centerDir = StagePlotFOVGeometry.directionVector(forHeadingDegrees: heading)
            var rayPath = Path()
            rayPath.move(to: origin)
            rayPath.addLine(to: CGPoint(x: origin.x + centerDir.dx * radius * 0.82, y: origin.y + centerDir.dy * radius * 0.82))
            context.stroke(
                rayPath,
                with: .color(baseColor.opacity(isSelected ? 0.65 : 0.25)),
                style: StrokeStyle(lineWidth: 1, dash: [4, 4])
            )
        }
    }

    private func drawAimReticle(at point: StagePlotPoint, in context: inout GraphicsContext, size: CGSize) {
        let center = CGPoint(x: point.x * size.width, y: point.y * size.height)
        let ring = Path(ellipseIn: CGRect(x: center.x - 14, y: center.y - 14, width: 28, height: 28))
        context.stroke(ring, with: .color(ConsolePalette.steelHighlight.opacity(0.9)), lineWidth: 1.5)
        let dot = Path(ellipseIn: CGRect(x: center.x - 3, y: center.y - 3, width: 6, height: 6))
        context.fill(dot, with: .color(ConsolePalette.steelHighlight))
    }

    // MARK: - Interactive Overlay Nodes

    private func markerNodeView(marker: StagePlotMarker, coverageCount: Int, size: CGSize) -> some View {
        let isSelected = marker.id == selectedMarkerID
        let camWord = coverageCount == 1 ? "camera" : "cameras"

        return Button {
            onTapMarker(marker)
        } label: {
            VStack(spacing: 2) {
                HStack(spacing: 4) {
                    Image(systemName: marker.symbolName)
                        .font(.caption2.weight(.bold))
                    Text(marker.name)
                        .font(.caption2.weight(.semibold))
                        .consoleSingleLinePill()
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    isSelected ? ConsolePalette.steelInteractive : Color(white: 0.14).opacity(0.92),
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            coverageCount == 0
                                ? ConsolePalette.amberWarning.opacity(0.85)
                                : (isSelected ? Color.white.opacity(0.85) : Color.white.opacity(0.28)),
                            lineWidth: isSelected ? 1.5 : 0.9
                        )
                )
            }
            .consoleAccessibleHitTarget()
        }
        .buttonStyle(.plain)
        .gesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .named("stagePlotCanvas"))
                .onChanged { value in
                    guard mode == .markers, size.width > 1, size.height > 1 else { return }
                    let next = StagePlotPoint(
                        x: value.location.x / size.width,
                        y: value.location.y / size.height
                    )
                    dragMarkerPositions[marker.id] = next
                }
                .onEnded { _ in
                    guard mode == .markers, let final = dragMarkerPositions[marker.id] else { return }
                    onCommitMarkerPosition(marker.id, final)
                }
        )
        .accessibilityLabel(
            mode == .aim
                ? "Aim gimbals at \(marker.name)"
                : "Stage marker \(marker.name)"
        )
        .accessibilityHint("Covered by \(coverageCount) \(camWord)")
    }

    private func coneDragHandleView(item: StagePlotCameraRenderItem, size: CGSize) -> some View {
        Circle()
            .fill(item.tally.badgeBorderColor.opacity(0.9))
            .frame(width: 14, height: 14)
            .overlay(
                Circle()
                    .strokeBorder(.black, lineWidth: 2)
            )
            .consoleAccessibleHitTarget()
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .named("stagePlotCanvas"))
                    .onChanged { value in
                        guard size.width > 1, size.height > 1 else { return }
                        let target = StagePlotPoint(
                            x: value.location.x / size.width,
                            y: value.location.y / size.height
                        )
                        onDragConeHandleChanged(item, target)
                    }
                    .onEnded { value in
                        guard size.width > 1, size.height > 1 else { return }
                        let target = StagePlotPoint(
                            x: value.location.x / size.width,
                            y: value.location.y / size.height
                        )
                        onDragConeHandleEnded(item, target)
                    }
            )
            .accessibilityLabel("Drag to slew \(item.nickname) aim cone")
    }

    private func cameraNodeView(item: StagePlotCameraRenderItem, size: CGSize) -> some View {
        let isSelected = item.cameraID == selectedCameraID
        let hfovInt = Int(item.cone.horizontalFOVDegrees.rounded())

        return Button {
            onSelectCamera(item.cameraID)
        } label: {
            VStack(spacing: 2) {
                HStack(spacing: 4) {
                    Image(systemName: item.isGimbalCapable ? "scope" : "video.fill")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(item.tally.badgeBorderColor)
                    Text(item.nickname)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .consoleSingleLinePill()
                }
                Text(
                    item.isLiveForCoverage
                        ? "\(OpticalLens.formatZoomLabel(item.zoomFactor)) · \(hfovInt)°"
                        : (item.isConnected ? "No pose" : "Offline")
                )
                    .consoleMicroBadgeFont(.semibold, monospacedDigits: true)
                    .consoleSingleLinePill()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color(white: 0.10).opacity(0.95), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(
                        isSelected ? .white : item.tally.badgeBorderColor,
                        lineWidth: isSelected ? 1.8 : 1.1
                    )
            )
            .consoleAccessibleHitTarget()
        }
        .buttonStyle(.plain)
        .gesture(
            DragGesture(minimumDistance: 3, coordinateSpace: .named("stagePlotCanvas"))
                .onChanged { value in
                    guard mode == .place, size.width > 1, size.height > 1 else { return }
                    let next = StagePlotPoint(
                        x: value.location.x / size.width,
                        y: value.location.y / size.height
                    )
                    dragCameraPositions[item.cameraID] = next
                }
                .onEnded { _ in
                    guard mode == .place, let final = dragCameraPositions[item.cameraID] else { return }
                    onCommitCameraPosition(item.cameraID, final)
                }
        )
        .accessibilityLabel(
            "\(item.nickname), \(item.tally.accessibilityStateText), \(item.isGimbalCapable ? "motorized gimbal" : "fixed camera"), \(hfovInt) degrees field of view"
        )
    }
}
