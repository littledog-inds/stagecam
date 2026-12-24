import Observation
import StageCamKit
import SwiftUI
import UIKit

/// Isolated zoom state and serialized live-zoom command controller for `WoodstockMosaicView`.
/// Keeps pinch-to-zoom feedback, quick-zoom pill state, and serialized command queues out of
/// the root mosaic view so zooming one pane never invalidates sibling panes or HUD chrome.
@MainActor
@Observable
final class WoodstockZoomController {
    enum ZoomBadgeFeedback: Equatable {
        case active(Double)
        case rejected(confirmed: Double)
    }

    private(set) var zoomPillCameraID: UUID?
    private(set) var pinchFeedback: [UUID: ZoomBadgeFeedback] = [:]

    @ObservationIgnored var isDismissing = false
    @ObservationIgnored var suppressDragUntil: Date = .distantPast
    @ObservationIgnored var suppressTapUntil: Date = .distantPast
    @ObservationIgnored private var activePinchBase: [UUID: Double] = [:]
    @ObservationIgnored private var lastPinchEnqueuedTarget: [UUID: Double] = [:]
    @ObservationIgnored private var lastZoomFailedCameras: Set<UUID> = []
    @ObservationIgnored private var pinchBadgeHideTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var zoomSendTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingZoomTargets: [UUID: Double] = [:]
    @ObservationIgnored private var inFlightZoomTargets: [UUID: Double] = [:]
    @ObservationIgnored private var zoomPillAutoHideTask: Task<Void, Never>?

    func feedback(for cameraID: UUID) -> ZoomBadgeFeedback? {
        pinchFeedback[cameraID]
    }

    func preferredBaseZoom(for session: DJIStationSession) -> Double {
        pendingZoomTargets[session.cameraID]
            ?? inFlightZoomTargets[session.cameraID]
            ?? session.currentZoomFactor
    }

    func openQuickZoomPill(
        for session: DJIStationSession,
        reduceMotion: Bool,
        isVoiceOverRunning: Bool
    ) -> Bool {
        guard WoodstockZoomGestureMath.isZoomSupported(supportedStops: session.supportedZoomStops) else {
            return false
        }
        ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.18)) {
            zoomPillCameraID = session.cameraID
        }
        suppressTapUntil = Date().addingTimeInterval(0.6)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        scheduleZoomPillAutoHide(reduceMotion: reduceMotion, isVoiceOverRunning: isVoiceOverRunning)
        return true
    }

    func dismissQuickZoomPill(reduceMotion: Bool) {
        zoomPillAutoHideTask?.cancel()
        zoomPillAutoHideTask = nil
        guard zoomPillCameraID != nil else { return }
        ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.18)) {
            zoomPillCameraID = nil
        }
    }

    func reconcile(availableIDs: [UUID]) {
        if let pillID = zoomPillCameraID, !availableIDs.contains(pillID) {
            zoomPillCameraID = nil
            zoomPillAutoHideTask?.cancel()
            zoomPillAutoHideTask = nil
        }
    }

    func cancelZoomPillAutoHide() {
        zoomPillAutoHideTask?.cancel()
        zoomPillAutoHideTask = nil
    }

    func scheduleZoomPillAutoHide(reduceMotion: Bool, isVoiceOverRunning: Bool) {
        zoomPillAutoHideTask?.cancel()
        guard !isVoiceOverRunning else { return }
        zoomPillAutoHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self else { return }
            ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.2)) {
                self.zoomPillCameraID = nil
            }
        }
    }

    func handlePinchUpdated(
        cameraID: UUID,
        baseZoom: Double,
        targetZoom: Double,
        isNewGesture: Bool,
        store: StageControllerStore
    ) {
        suppressDragUntil = Date().addingTimeInterval(0.45)
        if isNewGesture {
            lastPinchEnqueuedTarget[cameraID] = nil
            lastZoomFailedCameras.remove(cameraID)
        }
        activePinchBase[cameraID] = baseZoom
        pinchBadgeHideTasks[cameraID]?.cancel()
        pinchBadgeHideTasks[cameraID] = nil
        pinchFeedback[cameraID] = .active(targetZoom)

        let baseline = lastPinchEnqueuedTarget[cameraID]
            ?? pendingZoomTargets[cameraID]
            ?? inFlightZoomTargets[cameraID]
            ?? store.sessions[cameraID]?.currentZoomFactor
            ?? baseZoom
        if abs(targetZoom - baseline) >= 0.1 {
            lastPinchEnqueuedTarget[cameraID] = targetZoom
            enqueueZoomSend(for: cameraID, factor: targetZoom, store: store)
        }
    }

    func handlePinchEnded(
        for session: DJIStationSession,
        magnification: Double,
        store: StageControllerStore,
        reduceMotion: Bool
    ) {
        suppressDragUntil = Date().addingTimeInterval(0.45)
        let cameraID = session.cameraID
        let base = activePinchBase.removeValue(forKey: cameraID)
            ?? pendingZoomTargets[cameraID]
            ?? inFlightZoomTargets[cameraID]
            ?? session.currentZoomFactor
        let lastEnqueued = lastPinchEnqueuedTarget.removeValue(forKey: cameraID)
        if let target = WoodstockZoomGestureMath.clampedPinchFactor(
            baseFactor: base,
            magnification: magnification,
            supportedStops: session.supportedZoomStops
        ) {
            let reference = lastEnqueued
                ?? pendingZoomTargets[cameraID]
                ?? inFlightZoomTargets[cameraID]
                ?? session.currentZoomFactor
            if abs(target - reference) >= 0.05 {
                lastZoomFailedCameras.remove(cameraID)
                pinchFeedback[cameraID] = .active(target)
                enqueueZoomSend(for: cameraID, factor: target, store: store)
            } else if lastZoomFailedCameras.contains(cameraID) {
                pinchFeedback[cameraID] = .rejected(confirmed: session.currentZoomFactor)
            } else if case .rejected = pinchFeedback[cameraID] {
                // Preserve rejection feedback instead of overwriting with an unapplied target.
            } else {
                pinchFeedback[cameraID] = .active(target)
            }
        }
        if case .rejected = pinchFeedback[cameraID] {
            schedulePinchBadgeHide(for: cameraID, delay: .seconds(1.5), reduceMotion: reduceMotion)
        } else {
            schedulePinchBadgeHide(for: cameraID, reduceMotion: reduceMotion)
        }
    }

    func handlePinchCancelled(cameraID: UUID, reduceMotion: Bool) {
        suppressDragUntil = Date().addingTimeInterval(0.45)
        activePinchBase[cameraID] = nil
        lastPinchEnqueuedTarget[cameraID] = nil
        schedulePinchBadgeHide(for: cameraID, reduceMotion: reduceMotion)
    }

    func stepZoomAccessibility(
        for session: DJIStationSession,
        increase: Bool,
        store: StageControllerStore,
        reduceMotion: Bool
    ) {
        let current = preferredBaseZoom(for: session)
        guard let next = WoodstockAccessibilityHelper.steppedZoomFactor(
            currentFactor: current,
            increase: increase,
            supportedStops: session.supportedZoomStops
        ) else {
            return
        }
        pinchFeedback[session.cameraID] = .active(next)
        enqueueZoomSend(for: session.cameraID, factor: next, store: store)
        schedulePinchBadgeHide(for: session.cameraID, reduceMotion: reduceMotion)
    }

    func enqueueZoomSend(for cameraID: UUID, factor: Double, store: StageControllerStore) {
        guard !isDismissing else { return }
        pendingZoomTargets[cameraID] = factor
        guard zoomSendTasks[cameraID] == nil else { return }
        zoomSendTasks[cameraID] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.inFlightZoomTargets[cameraID] = nil
                self.zoomSendTasks[cameraID] = nil
            }
            while !self.isDismissing, let next = self.pendingZoomTargets.removeValue(forKey: cameraID) {
                guard let session = store.sessions[cameraID], session.presentation.rosterStatus.isConnected else {
                    self.pendingZoomTargets[cameraID] = nil
                    let confirmed = store.sessions[cameraID]?.currentZoomFactor ?? 1.0
                    self.pinchFeedback[cameraID] = .rejected(confirmed: confirmed)
                    self.schedulePinchBadgeHide(for: cameraID, delay: .seconds(1.5), reduceMotion: false)
                    break
                }
                self.inFlightZoomTargets[cameraID] = next
                let ok = await store.setZoom(for: cameraID, factor: next)
                self.inFlightZoomTargets[cameraID] = nil
                guard !self.isDismissing else { break }
                if ok {
                    self.lastZoomFailedCameras.remove(cameraID)
                    if let confirmed = store.sessions[cameraID]?.currentZoomFactor,
                       self.pinchFeedback[cameraID] != nil
                    {
                        self.pinchFeedback[cameraID] = .active(confirmed)
                    }
                } else {
                    self.lastZoomFailedCameras.insert(cameraID)
                    let confirmed = store.sessions[cameraID]?.currentZoomFactor ?? 1.0
                    self.pinchFeedback[cameraID] = .rejected(confirmed: confirmed)
                    self.schedulePinchBadgeHide(for: cameraID, delay: .seconds(1.5), reduceMotion: false)
                }
                if self.pendingZoomTargets[cameraID] != nil {
                    try? await Task.sleep(for: .milliseconds(120))
                }
            }
        }
    }

    func schedulePinchBadgeHide(for cameraID: UUID, delay: Duration = .seconds(1.2), reduceMotion: Bool) {
        pinchBadgeHideTasks[cameraID]?.cancel()
        pinchBadgeHideTasks[cameraID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            ConsolePalette.withAccessibleAnimation(reduceMotion: reduceMotion, .easeInOut(duration: 0.2)) {
                self.pinchFeedback[cameraID] = nil
            }
        }
    }

    func cancelAllTransientTasks() {
        zoomPillAutoHideTask?.cancel()
        zoomPillAutoHideTask = nil
        for task in pinchBadgeHideTasks.values { task.cancel() }
        pinchBadgeHideTasks.removeAll()
        // Drop queued follow-up zoom commands while letting any already-transmitted zoom command
        // finish awaiting its camera ACK instead of spuriously reporting a timeout.
        pendingZoomTargets.removeAll()
        activePinchBase.removeAll()
        lastPinchEnqueuedTarget.removeAll()
        lastZoomFailedCameras.removeAll()
    }
}
