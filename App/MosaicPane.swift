import StageCamKit
import SwiftUI
import UIKit

// MARK: - WoodstockStage (Video Panes + Gestures)

/// Isolated video stage owning `WoodstockCinemaLayout`, drag-to-swap geometry, and pane gesture
/// routing so HUD toggles, REC timers, and alert banners never invalidate the live video stage.
struct WoodstockStage: View {
    let store: StageControllerStore
    let sessions: [ManagedCameraSession]
    let sessionIDs: [UUID]
    let overlayState: WoodstockOverlayState
    let zoomController: WoodstockZoomController
    let demoMode: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverRunning

    // Drag-to-swap geometry and transient drag overlay state.
    @State private var paneFrames: [UUID: CGRect] = [:]
    @GestureState private var activeDrag: ActivePaneDrag?
    @State private var cleanDragSourceID: UUID?

    // Two-finger pinch tracking local to stage gesture coordination.
    @GestureState private var isTwoFingerPinching = false
    @GestureState private var activePinch: ActivePanePinch?

    private struct ActivePaneDrag: Equatable {
        let sourceID: UUID
        let targetID: UUID?
        let location: CGPoint
        let isBlockedByPinch: Bool
    }

    private struct ActivePanePinch: Equatable {
        let cameraID: UUID
        let baseZoom: Double
        let targetZoom: Double
    }

    private var shownSessions: [ManagedCameraSession] {
        let visibleIDs = overlayState.interaction.visibleCameraIDs(orderedIDs: sessionIDs)
        let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.cameraID, $0) })
        return visibleIDs.compactMap { byID[$0] }
    }

    var body: some View {
        ZStack {
            WoodstockCinemaLayout(gutter: 2) {
                ForEach(Array(shownSessions.enumerated()), id: \.element.cameraID) { index, managed in
                    paneContainer(
                        managed: managed,
                        paneIndex: index,
                        totalCount: sessions.count
                    )
                }
            }
            .ignoresSafeArea(edges: store.virtualSwitcher.isDirectorModeActive ? [.top, .horizontal] : .all)

            if let drag = activeDrag,
               !drag.isBlockedByPinch,
               let sourceSession = sessions.first(where: { $0.cameraID == drag.sourceID })
            {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.caption2.weight(.semibold))
                    Text(sourceSession.presentation.rosterStatus.nickname)
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.78), in: Capsule())
                .overlay(
                    Capsule().strokeBorder(
                        ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast, defaultOpacity: 0.35),
                        lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
                    )
                )
                .position(x: drag.location.x, y: max(36, drag.location.y - 36))
                .allowsHitTesting(false)
            }
        }
        .coordinateSpace(.named("woodstockMosaic"))
        .onChange(of: sessionIDs) { _, newIDs in
            let validSet = Set(newIDs)
            paneFrames = paneFrames.filter { validSet.contains($0.key) }
        }
        .onChange(of: activeDrag) { previous, current in
            if let current {
                if previous == nil && !current.isBlockedByPinch && !isTwoFingerPinching && activePinch == nil && Date() >= zoomController.suppressDragUntil {
                    cleanDragSourceID = current.sourceID
                } else if current.isBlockedByPinch {
                    cleanDragSourceID = nil
                }
            } else {
                cleanDragSourceID = nil
            }
        }
        .onChange(of: isTwoFingerPinching) { _, pinching in
            // Block drag-to-swap across ALL panes whenever a two-finger pinch is active or just ended.
            cleanDragSourceID = nil
            zoomController.suppressDragUntil = Date().addingTimeInterval(0.45)
            if !pinching {
                cleanDragSourceID = nil
            }
        }
        .onChange(of: activePinch) { previous, current in
            if let current {
                cleanDragSourceID = nil
                let isNew = previous == nil || previous?.cameraID != current.cameraID
                zoomController.handlePinchUpdated(
                    cameraID: current.cameraID,
                    baseZoom: current.baseZoom,
                    targetZoom: current.targetZoom,
                    isNewGesture: isNew,
                    store: store
                )
            } else if let previous {
                cleanDragSourceID = nil
                zoomController.handlePinchCancelled(cameraID: previous.cameraID, reduceMotion: reduceMotion)
            }
        }
        .onDisappear {
            cleanDragSourceID = nil
        }
    }

    @ViewBuilder
    private func paneContainer(
        managed: ManagedCameraSession,
        paneIndex: Int,
        totalCount: Int
    ) -> some View {
        let rosterStatus = managed.presentation.rosterStatus
        let djiSession: DJIStationSession? = {
            if case .dji(let s) = managed { return s }
            return nil
        }()
        let supportedStops = djiSession?.supportedZoomStops ?? []
        let canZoom = djiSession != nil && WoodstockZoomGestureMath.isZoomSupported(supportedStops: supportedStops)
        let canPinchZoom = canZoom && rosterStatus.isConnected
        let isDraggedSource = activeDrag?.isBlockedByPinch == false && activeDrag?.sourceID == managed.cameraID
        let isDropTarget = activeDrag?.isBlockedByPinch == false && activeDrag?.targetID == managed.cameraID
        let canDragSwap = !overlayState.interaction.isSoloActive && totalCount > 1 && zoomController.zoomPillCameraID == nil

        let tapGestures = TapGesture(count: 2)
            .onEnded {
                handleDoubleTap(on: managed.cameraID)
            }
            .exclusively(
                before: TapGesture(count: 1).onEnded {
                    handleSingleTap(on: managed.cameraID)
                }
            )

        let longPressGesture = LongPressGesture(minimumDuration: 0.4, maximumDistance: 10)
            .onEnded { _ in
                guard let djiSession, canZoom, activeDrag == nil, !isTwoFingerPinching, activePinch == nil else { return }
                openQuickZoomPill(for: djiSession)
            }

        let dragSwapGesture = DragGesture(minimumDistance: 24, coordinateSpace: .named("woodstockMosaic"))
            .updating($activeDrag) { value, state, _ in
                guard canDragSwap else { return }
                let blocked = (state?.isBlockedByPinch == true)
                    || isTwoFingerPinching
                    || activePinch != nil
                    || Date() < zoomController.suppressDragUntil
                if blocked {
                    state = ActivePaneDrag(
                        sourceID: managed.cameraID,
                        targetID: nil,
                        location: value.location,
                        isBlockedByPinch: true
                    )
                    return
                }
                let target = WoodstockPaneOrdering.hitTestTargetPane(
                    at: value.location,
                    paneFrames: paneFrames,
                    excluding: managed.cameraID
                )
                state = ActivePaneDrag(
                    sourceID: managed.cameraID,
                    targetID: target,
                    location: value.location,
                    isBlockedByPinch: false
                )
            }
            .onEnded { value in
                let allowSwap = canDragSwap
                    && cleanDragSourceID == managed.cameraID
                    && !isTwoFingerPinching
                    && activePinch == nil
                    && Date() >= zoomController.suppressDragUntil
                cleanDragSourceID = nil
                guard allowSwap else { return }
                zoomController.suppressTapUntil = Date().addingTimeInterval(0.35)
                if let target = WoodstockPaneOrdering.hitTestTargetPane(
                    at: value.location,
                    paneFrames: paneFrames,
                    excluding: managed.cameraID
                ) {
                    let swapped = ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.22)) {
                        store.swapWoodstockPanes(managed.cameraID, with: target)
                    }
                    if swapped {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    } else {
                        UINotificationFeedbackGenerator().notificationOccurred(.error)
                        overlayState.showSwapError(store.lastError ?? "Could not save pane order.", reduceMotion: reduceMotion)
                    }
                }
            }

        let pinchZoomGesture = MagnifyGesture()
            .updating($isTwoFingerPinching) { _, state, _ in
                state = true
            }
            .updating($activePinch) { value, state, _ in
                guard let djiSession, canPinchZoom else { return }
                let base = (state?.cameraID == djiSession.cameraID ? state?.baseZoom : nil)
                    ?? zoomController.preferredBaseZoom(for: djiSession)
                guard let target = WoodstockZoomGestureMath.clampedPinchFactor(
                    baseFactor: base,
                    magnification: Double(value.magnification),
                    supportedStops: djiSession.supportedZoomStops
                ) else {
                    return
                }
                state = ActivePanePinch(
                    cameraID: djiSession.cameraID,
                    baseZoom: base,
                    targetZoom: target
                )
            }
            .onEnded { value in
                cleanDragSourceID = nil
                guard let djiSession, canPinchZoom else {
                    zoomController.suppressDragUntil = Date().addingTimeInterval(0.45)
                    return
                }
                zoomController.handlePinchEnded(
                    for: djiSession,
                    magnification: Double(value.magnification),
                    store: store,
                    reduceMotion: reduceMotion
                )
            }

        let directorRole = directorPaneRole(for: managed.cameraID)
        let isSoloThisPane = overlayState.interaction.soloCameraID == managed.cameraID
        let canToggleSolo = totalCount > 1 || overlayState.interaction.isSoloActive
        let canMoveEarlier = canDragSwap
            && WoodstockAccessibilityHelper.canMoveEarlier(paneIndex: paneIndex, totalPanes: totalCount, isSolo: overlayState.interaction.isSoloActive)
        let canMoveLater = canDragSwap
            && WoodstockAccessibilityHelper.canMoveLater(paneIndex: paneIndex, totalPanes: totalCount, isSolo: overlayState.interaction.isSoloActive)
        let canPromoteHero = canDragSwap
            && WoodstockAccessibilityHelper.canPromoteToHero(paneIndex: paneIndex, isSolo: overlayState.interaction.isSoloActive)
        let activeLensLabel: String? = {
            switch managed {
            case .dji(let session):
                return session.activeOpticalLens?.displayLabel
            case .phone(let session):
                return session.activeLens?.shortLabel
            }
        }()
        let paneA11yHint = WoodstockAccessibilityHelper.paneAccessibilityHint(
            isSolo: isSoloThisPane,
            canToggleSolo: canToggleSolo,
            canZoom: canZoom,
            canSwap: canDragSwap,
            isDirectorMode: store.virtualSwitcher.isDirectorModeActive,
            directTapToCutEnabled: store.virtualSwitcher.directTapToCutEnabled,
            isZoomPillOpen: zoomController.zoomPillCameraID != nil
        )
        let previewWarning = panePreviewStatusWarning(for: managed)

        ZStack {
            Group {
                switch managed {
                case .dji(let session):
                    WoodstockVideoPane(
                        session: session,
                        preferences: store.kit.preferences,
                        paneIndex: paneIndex,
                        overlayState: overlayState,
                        demoMode: demoMode
                    )
                case .phone(let session):
                    WoodstockPhoneVideoPane(
                        session: session,
                        preferences: store.kit.preferences,
                        paneIndex: paneIndex,
                        overlayState: overlayState,
                        demoMode: demoMode
                    )
                }
            }
            .opacity(isDraggedSource ? 0.58 : 1.0)
            .overlay {
                if isDraggedSource {
                    Rectangle()
                        .strokeBorder(Color.white.opacity(0.55), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                        .allowsHitTesting(false)
                } else if isDropTarget {
                    Rectangle()
                        .strokeBorder(Color.blue.opacity(0.9), lineWidth: 3)
                        .background(Color.blue.opacity(0.14))
                        .overlay {
                            Text(paneIndex == 0 ? "Swap with Hero" : "Swap Pane")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.75), in: Capsule())
                        }
                        .allowsHitTesting(false)
                } else if store.virtualSwitcher.isDirectorModeActive {
                    WoodstockDirectorPaneOverlay(switcher: store.virtualSwitcher, cameraID: managed.cameraID)
                }
            }
            .contentShape(Rectangle())
            .gesture(tapGestures)
            .simultaneousGesture(longPressGesture)
            .simultaneousGesture(dragSwapGesture)
            .simultaneousGesture(pinchZoomGesture)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .modifier(
                WoodstockPaneAccessibilityLabelModifier(
                    presentation: managed.presentation,
                    activeLensLabel: activeLensLabel,
                    isSolo: isSoloThisPane,
                    paneIndex: paneIndex,
                    totalPanes: totalCount,
                    directorRole: directorRole,
                    isSafetyLocked: store.virtualSwitcher.isSafetyLockEngaged,
                    previewStatusWarning: previewWarning
                )
            )
            .accessibilityHint(paneA11yHint)
            .accessibilityAction {
                handleSingleTap(on: managed.cameraID)
            }
            .accessibilityAction(named: Text(overlayState.hudVisible ? "Hide Controls HUD" : "Show Controls HUD")) {
                overlayState.toggleHUD(store: store, reduceMotion: reduceMotion, isVoiceOverRunning: isVoiceOverRunning)
            }
            .modifier(
                WoodstockPaneAccessibilityActionsModifier(
                    canToggleSolo: canToggleSolo,
                    soloActionName: isSoloThisPane ? "Exit Solo View" : "Solo Camera",
                    canZoom: canZoom,
                    canPinchZoom: canPinchZoom,
                    canMoveEarlier: canMoveEarlier,
                    canMoveLater: canMoveLater,
                    canPromoteHero: canPromoteHero,
                    onToggleSolo: {
                        handleDoubleTap(on: managed.cameraID)
                    },
                    onAdjustZoom: {
                        if let djiSession {
                            openQuickZoomPill(for: djiSession)
                        }
                    },
                    onZoomIn: {
                        if let djiSession {
                            zoomController.stepZoomAccessibility(
                                for: djiSession,
                                increase: true,
                                store: store,
                                reduceMotion: reduceMotion
                            )
                        }
                    },
                    onZoomOut: {
                        if let djiSession {
                            zoomController.stepZoomAccessibility(
                                for: djiSession,
                                increase: false,
                                store: store,
                                reduceMotion: reduceMotion
                            )
                        }
                    },
                    onMoveEarlier: {
                        swapPaneAccessibility(managed.cameraID, direction: .earlier)
                    },
                    onMoveLater: {
                        swapPaneAccessibility(managed.cameraID, direction: .later)
                    },
                    onPromoteHero: {
                        promotePaneToHeroAccessibility(managed.cameraID)
                    }
                )
            )

            if let djiSession {
                WoodstockPaneZoomOverlay(
                    store: store,
                    session: djiSession,
                    zoomController: zoomController,
                    canZoom: canZoom
                )
            }
        }
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("woodstockMosaic"))
        } action: { rect in
            paneFrames[managed.cameraID] = rect
        }
    }

    private func handleSingleTap(on cameraID: UUID) {
        guard Date() >= zoomController.suppressTapUntil else { return }
        if zoomController.zoomPillCameraID != nil {
            zoomController.dismissQuickZoomPill(reduceMotion: reduceMotion)
            return
        }
        if store.virtualSwitcher.isDirectorModeActive {
            let outcome = store.virtualSwitcher.handlePaneTap(cameraID: cameraID)
            switch outcome {
            case .switched:
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            case .previewSelected, .alreadyOnProgram:
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            case .blocked, .nothingToUndo:
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            case .undone:
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            return
        }
        overlayState.toggleHUD(store: store, reduceMotion: reduceMotion, isVoiceOverRunning: isVoiceOverRunning)
    }

    private func handleDoubleTap(on cameraID: UUID) {
        guard Date() >= zoomController.suppressTapUntil else { return }
        zoomController.dismissQuickZoomPill(reduceMotion: reduceMotion)
        overlayState.toggleSolo(
            cameraID: cameraID,
            orderedIDs: sessionIDs,
            store: store,
            reduceMotion: reduceMotion
        )
    }

    private func openQuickZoomPill(for session: DJIStationSession) {
        let opened = zoomController.openQuickZoomPill(
            for: session,
            reduceMotion: reduceMotion,
            isVoiceOverRunning: isVoiceOverRunning
        )
        if opened {
            overlayState.hideHUDIfNotVoiceOver(reduceMotion: reduceMotion, isVoiceOverRunning: isVoiceOverRunning)
        }
    }

    private func swapPaneAccessibility(_ cameraID: UUID, direction: WoodstockPaneSwapDirection) {
        guard let target = WoodstockAccessibilityHelper.swapTargetID(
            for: cameraID,
            direction: direction,
            orderedIDs: sessionIDs
        ) else {
            return
        }
        let swapped = ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.22)) {
            store.swapWoodstockPanes(cameraID, with: target)
        }
        if swapped {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } else {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            overlayState.showSwapError(store.lastError ?? "Could not save pane order.", reduceMotion: reduceMotion)
        }
    }

    private func promotePaneToHeroAccessibility(_ cameraID: UUID) {
        guard let heroID = sessionIDs.first, heroID != cameraID else { return }
        let swapped = ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.22)) {
            store.swapWoodstockPanes(cameraID, with: heroID)
        }
        if swapped {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } else {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            overlayState.showSwapError(store.lastError ?? "Could not save pane order.", reduceMotion: reduceMotion)
        }
    }

    private func panePreviewStatusWarning(for managed: ManagedCameraSession) -> String? {
        guard !demoMode else { return nil }
        switch managed {
        case .dji(let session):
            switch session.liveVideo.state {
            case .pausedForThermal:
                return "Preview paused due to thermal state"
            case .stalled:
                return "Reconnecting video"
            case .waitingForKeyframe:
                return "Waiting for video frame"
            case .idle, .streaming:
                return nil
            }
        case .phone(let session):
            switch session.previewState {
            case .pausedForThermal:
                return "Preview paused due to thermal state"
            case .stalled:
                return "Reconnecting video"
            case .waitingForKeyframe:
                return "Waiting for video frame"
            case .idle, .streaming:
                return nil
            }
        }
    }

    private func directorPaneRole(for cameraID: UUID) -> WoodstockDirectorPaneRole {
        guard store.virtualSwitcher.isDirectorModeActive else { return .none }
        let isProgram = store.virtualSwitcher.programCameraID == cameraID
        let isPreview = store.virtualSwitcher.previewCameraID == cameraID && !isProgram
        let isSafety = store.virtualSwitcher.safetyWideCameraID == cameraID
        switch (isProgram, isPreview, isSafety) {
        case (true, _, true): return .programAndSafety
        case (true, _, false): return .program
        case (false, true, true): return .previewAndSafety
        case (false, true, false): return .preview
        case (false, false, true): return .safetyWide
        case (false, false, false): return .none
        }
    }
}

/// Isolated zoom badge + quick-zoom stop pill overlay for one DJI pane so pinch/zoom updates on
/// one camera never invalidate sibling panes.
struct WoodstockPaneZoomOverlay: View {
    let store: StageControllerStore
    let session: DJIStationSession
    let zoomController: WoodstockZoomController
    let canZoom: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverRunning

    var body: some View {
        let isZoomPillOpen = zoomController.zoomPillCameraID == session.cameraID && canZoom
        let activeFeedback = zoomController.feedback(for: session.cameraID)

        ZStack {
            if let feedback = activeFeedback {
                VStack {
                    Spacer()
                    Group {
                        switch feedback {
                        case .active(let zoomValue):
                            Text(WoodstockZoomGestureMath.formatZoom(zoomValue))
                                .foregroundStyle(.white.opacity(0.9))
                        case .rejected(let confirmed):
                            Text("Zoom failed · \(WoodstockZoomGestureMath.formatZoom(confirmed))")
                                .foregroundStyle(.orange.opacity(0.95))
                        }
                    }
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(ConsolePalette.pillSurface(reduceTransparency: reduceTransparency, opacity: 0.72), in: Capsule())
                    .padding(.bottom, isZoomPillOpen ? 56 : 14)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            if isZoomPillOpen {
                VStack {
                    Spacer()
                    inlineQuickZoomPill
                        .padding(.horizontal, 10)
                        .padding(.bottom, 12)
                }
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.95)))
            }
        }
    }

    private var inlineQuickZoomPill: some View {
        let stops = session.supportedZoomStops
        let canSend = session.presentation.rosterStatus.isConnected
            && !session.isInPlaybackMode
            && !session.isPlaybackExitUncertain
            && session.opticalLensProfile.zoomWriteBlockReason(in: session.opticalCaptureContext) == nil
        return HStack(spacing: 6) {
            Text(session.presentation.rosterStatus.nickname)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white.opacity(0.75))
                .consoleTailTruncatingLabel()

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(stops, id: \.self) { stop in
                        let isSelected = abs(session.currentZoomFactor - stop) < 0.05
                        Button {
                            zoomController.scheduleZoomPillAutoHide(
                                reduceMotion: reduceMotion,
                                isVoiceOverRunning: isVoiceOverRunning
                            )
                            zoomController.enqueueZoomSend(for: session.cameraID, factor: stop, store: store)
                        } label: {
                            Text(WoodstockZoomGestureMath.formatZoom(stop))
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .consoleSingleLinePill()
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .frame(minWidth: 44, minHeight: 36)
                                .background(
                                    isSelected ? ConsolePalette.steelInteractive : Color.white.opacity(0.16),
                                    in: Capsule()
                                )
                                .consoleAccessibleHitTarget()
                        }
                        .buttonStyle(.plain)
                        .disabled(!canSend)
                        .accessibilityLabel("\(session.presentation.rosterStatus.nickname) zoom \(WoodstockZoomGestureMath.formatZoom(stop))")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            Button {
                zoomController.dismissQuickZoomPill(reduceMotion: reduceMotion)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white.opacity(0.80))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss quick zoom controls")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(ConsolePalette.hudSurface(reduceTransparency: reduceTransparency), in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                ConsolePalette.hudBorder(reduceTransparency: reduceTransparency, contrast: colorSchemeContrast),
                lineWidth: ConsolePalette.borderWidth(contrast: colorSchemeContrast)
            )
        )
    }
}

/// Isolated PGM / PVW / SAFE Director Mode border and badge overlay for one Woodstock pane.
struct WoodstockDirectorPaneOverlay: View {
    let switcher: VirtualLiveSwitcherService
    let cameraID: UUID
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let isProgram = switcher.programCameraID == cameraID
        let isPreview = switcher.previewCameraID == cameraID && !isProgram
        let isSafety = switcher.safetyWideCameraID == cameraID

        ZStack(alignment: .bottomLeading) {
            if isProgram {
                Rectangle()
                    .strokeBorder(Color(red: 0.92, green: 0.18, blue: 0.18), lineWidth: 3.5)
            } else if isPreview {
                Rectangle()
                    .strokeBorder(Color(red: 0.18, green: 0.78, blue: 0.36), lineWidth: 3.0)
            }

            if isProgram || isPreview || isSafety {
                HStack(spacing: 4) {
                    if isProgram {
                        Text("PGM")
                            .font(.caption2.weight(.heavy).monospaced())
                            .consoleSingleLinePill()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color(red: 0.84, green: 0.14, blue: 0.14), in: Capsule())
                    } else if isPreview {
                        Text("PVW")
                            .font(.caption2.weight(.heavy).monospaced())
                            .consoleSingleLinePill()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color(red: 0.12, green: 0.60, blue: 0.28), in: Capsule())
                    }
                    if isSafety {
                        Text(switcher.isSafetyLockEngaged ? "SAFE LOCK" : "SAFE")
                            .font(.caption2.weight(.bold).monospaced())
                            .consoleSingleLinePill()
                            .foregroundStyle(.white.opacity(0.92))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(
                                reduceTransparency
                                    ? Color(red: 0.14, green: 0.38, blue: 0.74)
                                    : Color(red: 0.14, green: 0.38, blue: 0.74).opacity(0.88),
                                in: Capsule()
                            )
                    }
                }
                .padding(8)
            }
        }
        .allowsHitTesting(false)
    }
}
