import Foundation
import Testing
@testable import StageCamKit

@Suite("Accessibility Policy & VoiceOver Helpers")
struct AccessibilityPolicyTests {
    // MARK: - Contrast & Transparency Policy

    @Test("Reduce Transparency enforces opaque HUD and pill backgrounds with crisper borders")
    func reduceTransparencyPolicy() {
        let standard = AccessibilityContrastPolicy(
            reduceTransparency: false,
            isHighContrast: false,
            differentiateWithoutColor: false
        )
        #expect(standard.hudBackgroundOpacity() == 0.92)
        #expect(standard.pillBackgroundOpacity(defaultOpacity: 0.72) == 0.72)
        #expect(standard.hudBorderOpacity() == 0.16)
        #expect(standard.borderLineWidth() == 1.0)
        #expect(!standard.requiresExplicitStatusGlyph)

        let opaque = AccessibilityContrastPolicy(
            reduceTransparency: true,
            isHighContrast: false,
            differentiateWithoutColor: false
        )
        #expect(opaque.hudBackgroundOpacity() == 1.0)
        #expect(opaque.pillBackgroundOpacity(defaultOpacity: 0.55) == 1.0)
        #expect(opaque.hudBorderOpacity() >= 0.34)

        let highContrast = AccessibilityContrastPolicy(
            reduceTransparency: false,
            isHighContrast: true,
            differentiateWithoutColor: true
        )
        #expect(highContrast.hudBorderOpacity() >= 0.55)
        #expect(highContrast.cardBorderOpacity() >= 0.38)
        #expect(highContrast.borderLineWidth() >= 1.5)
        #expect(highContrast.requiresExplicitStatusGlyph)
    }

    // MARK: - Woodstock VoiceOver Labels, Swapping, Zoom Stepping & HUD Persistence

    @Test("Woodstock pane label includes role, slot position, recording state, and director status")
    func woodstockPaneLabel() {
        let heroLabel = WoodstockAccessibilityHelper.paneAccessibilityLabel(
            nickname: "Pocket 4 Pro",
            role: "Wide",
            activeLensLabel: "1x",
            isConnected: true,
            recordingState: .recording(elapsedSeconds: 83),
            isSolo: false,
            paneIndex: 0,
            totalPanes: 4,
            directorRole: .programAndSafety,
            isSafetyLocked: true
        )
        #expect(heroLabel == "Pocket 4 Pro, Wide, 1x lens, Hero pane 1 of 4, Recording 01:23, Program, Safety wide locked")

        let unknownLabel = WoodstockAccessibilityHelper.paneAccessibilityLabel(
            nickname: "Action 6",
            role: " ",
            isConnected: true,
            recordingState: .unknown,
            isSolo: false,
            paneIndex: 2,
            totalPanes: 4,
            directorRole: .preview
        )
        #expect(unknownLabel == "Action 6, Pane 3 of 4, Recording state unknown, Preview")

        let offlineSolo = WoodstockAccessibilityHelper.paneAccessibilityLabel(
            nickname: "Nano",
            role: "Drums",
            isConnected: false,
            recordingState: .stopped,
            isSolo: true,
            paneIndex: 0,
            totalPanes: 4,
            directorRole: .none
        )
        #expect(offlineSolo == "Nano, Drums, Solo view, Offline")

        let previewHint = WoodstockAccessibilityHelper.paneAccessibilityHint(
            isSolo: false,
            canZoom: true,
            canSwap: true,
            isDirectorMode: true,
            directTapToCutEnabled: false
        )
        #expect(previewHint == "Double-tap to select camera on Preview. Actions available: solo, adjust zoom, reorder pane.")

        let directCutHint = WoodstockAccessibilityHelper.paneAccessibilityHint(
            isSolo: false,
            canZoom: false,
            canSwap: true,
            isDirectorMode: true,
            directTapToCutEnabled: true
        )
        #expect(directCutHint == "Double-tap to cut camera to Program. Actions available: solo, reorder pane.")

        let zoomOpenHint = WoodstockAccessibilityHelper.paneAccessibilityHint(
            isSolo: false,
            canZoom: true,
            canSwap: false,
            isDirectorMode: true,
            directTapToCutEnabled: true,
            isZoomPillOpen: true
        )
        #expect(zoomOpenHint == "Double-tap to dismiss quick zoom controls. Actions available: solo, adjust zoom.")

        let singleCameraHint = WoodstockAccessibilityHelper.paneAccessibilityHint(
            isSolo: false,
            canToggleSolo: false,
            canZoom: false,
            canSwap: false,
            isDirectorMode: false
        )
        #expect(singleCameraHint == "Double-tap to toggle controls HUD.")

        let paneValue = WoodstockAccessibilityHelper.paneAccessibilityValue(
            storageAlertLevel: .full,
            formattedStorageCompact: "0 MB",
            previewStatusWarning: "Preview paused due to thermal state"
        )
        #expect(paneValue == "Storage full, Preview paused due to thermal state")
    }

    @Test("Woodstock pane swap helpers resolve adjacent targets and respect bounds and solo state")
    func woodstockPaneSwapTargets() {
        let a = UUID()
        let b = UUID()
        let c = UUID()
        let order = [a, b, c]

        #expect(!WoodstockAccessibilityHelper.canMoveEarlier(paneIndex: 0, totalPanes: 3, isSolo: false))
        #expect(WoodstockAccessibilityHelper.canMoveLater(paneIndex: 0, totalPanes: 3, isSolo: false))
        #expect(!WoodstockAccessibilityHelper.canPromoteToHero(paneIndex: 0, isSolo: false))

        #expect(WoodstockAccessibilityHelper.canMoveEarlier(paneIndex: 1, totalPanes: 3, isSolo: false))
        #expect(WoodstockAccessibilityHelper.canMoveLater(paneIndex: 1, totalPanes: 3, isSolo: false))
        #expect(WoodstockAccessibilityHelper.canPromoteToHero(paneIndex: 1, isSolo: false))

        #expect(WoodstockAccessibilityHelper.canMoveEarlier(paneIndex: 2, totalPanes: 3, isSolo: false))
        #expect(!WoodstockAccessibilityHelper.canMoveLater(paneIndex: 2, totalPanes: 3, isSolo: false))

        #expect(!WoodstockAccessibilityHelper.canMoveEarlier(paneIndex: 1, totalPanes: 3, isSolo: true))
        #expect(!WoodstockAccessibilityHelper.canMoveLater(paneIndex: 1, totalPanes: 3, isSolo: true))
        #expect(!WoodstockAccessibilityHelper.canPromoteToHero(paneIndex: 1, isSolo: true))

        #expect(WoodstockAccessibilityHelper.swapTargetID(for: a, direction: .earlier, orderedIDs: order) == nil)
        #expect(WoodstockAccessibilityHelper.swapTargetID(for: a, direction: .later, orderedIDs: order) == b)
        #expect(WoodstockAccessibilityHelper.swapTargetID(for: b, direction: .earlier, orderedIDs: order) == a)
        #expect(WoodstockAccessibilityHelper.swapTargetID(for: b, direction: .later, orderedIDs: order) == c)
        #expect(WoodstockAccessibilityHelper.swapTargetID(for: c, direction: .later, orderedIDs: order) == nil)
    }

    @Test("Woodstock HUD stays visible and suppresses auto-hide when VoiceOver is running")
    func woodstockVoiceOverHUDPersistence() {
        #expect(WoodstockAccessibilityHelper.shouldShowHUDInitially(isVoiceOverRunning: true))
        #expect(!WoodstockAccessibilityHelper.shouldShowHUDInitially(isVoiceOverRunning: false))

        #expect(!WoodstockAccessibilityHelper.shouldAutoHideHUD(isVoiceOverRunning: true, hasPendingStopAll: false))
        #expect(!WoodstockAccessibilityHelper.shouldAutoHideHUD(isVoiceOverRunning: false, hasPendingStopAll: true))
        #expect(WoodstockAccessibilityHelper.shouldAutoHideHUD(isVoiceOverRunning: false, hasPendingStopAll: false))
    }

    @Test("Woodstock stepped zoom moves cleanly across supported stops and respects bounds")
    func woodstockSteppedZoom() {
        let stops = [1.0, 2.0, 3.0]
        #expect(WoodstockAccessibilityHelper.steppedZoomFactor(currentFactor: 1.0, increase: true, supportedStops: stops) == 2.0)
        #expect(WoodstockAccessibilityHelper.steppedZoomFactor(currentFactor: 2.0, increase: true, supportedStops: stops) == 3.0)
        #expect(WoodstockAccessibilityHelper.steppedZoomFactor(currentFactor: 3.0, increase: true, supportedStops: stops) == nil)
        #expect(WoodstockAccessibilityHelper.steppedZoomFactor(currentFactor: 3.0, increase: false, supportedStops: stops) == 2.0)
        #expect(WoodstockAccessibilityHelper.steppedZoomFactor(currentFactor: 1.0, increase: false, supportedStops: stops) == nil)
        #expect(WoodstockAccessibilityHelper.steppedZoomFactor(currentFactor: 1.0, increase: true, supportedStops: [1.0]) == nil)
    }

    // MARK: - Tap-to-Focus 9-Zone Stepping

    @Test("Tap-to-focus helper maps coordinates to 9 zones and steps cleanly for VoiceOver")
    func tapFocusZoneStepping() {
        #expect(TapFocusAccessibilityHelper.nearestPreset(x: 0.5, y: 0.5) == .center)
        #expect(TapFocusAccessibilityHelper.nearestPreset(x: 0.1, y: 0.1) == .topLeft)
        #expect(TapFocusAccessibilityHelper.nearestPreset(x: 0.9, y: 0.9) == .bottomRight)

        let next = TapFocusAccessibilityHelper.steppedPreset(fromX: 0.5, y: 0.5, increment: true)
        #expect(next == .middleRight)
        let prev = TapFocusAccessibilityHelper.steppedPreset(fromX: 0.5, y: 0.5, increment: false)
        #expect(prev == .middleLeft)

        let clampedTop = TapFocusAccessibilityHelper.steppedPreset(fromX: 0.0, y: 0.0, increment: false)
        #expect(clampedTop == .topLeft)
        let clampedBottom = TapFocusAccessibilityHelper.steppedPreset(fromX: 1.0, y: 1.0, increment: true)
        #expect(clampedBottom == .bottomRight)

        let value = TapFocusAccessibilityHelper.accessibilityValue(x: 0.5, y: 0.5)
        #expect(value == "Center, 50 percent horizontal, 50 percent vertical")
        let pendingValue = TapFocusAccessibilityHelper.accessibilityValue(x: 5.0 / 6.0, y: 0.5, isPending: true, hasConfirmedPoint: false)
        #expect(pendingValue == "Pending Middle Right, 83 percent horizontal, 50 percent vertical")
        let unreportedValue = TapFocusAccessibilityHelper.accessibilityValue(x: 0.5, y: 0.5, isPending: false, hasConfirmedPoint: false)
        #expect(unreportedValue == "Focus point not reported")
    }

    // MARK: - VoiceOver Announcements & Audio Meter Formatting

    @Test("Recording transitions and critical alerts produce one-shot VoiceOver announcements without guessing unknown or disconnected state")
    func voiceOverAnnouncementFormatting() {
        let cam1 = UUID()
        let cam2 = UUID()
        let cam3 = UUID()

        #expect(
            AccessibilityAnnouncementFormatter.controllerRecordingTransition(
                previous: ControllerRecordingAnnouncementSnapshot(),
                current: ControllerRecordingAnnouncementSnapshot()
            ) == nil
        )
        #expect(
            AccessibilityAnnouncementFormatter.controllerRecordingTransition(
                previous: ControllerRecordingAnnouncementSnapshot(confirmedStoppedCameraIDs: [cam1, cam2, cam3]),
                current: ControllerRecordingAnnouncementSnapshot(recordingCameraIDs: [cam1, cam2, cam3])
            ) == "Recording started on 3 cameras."
        )
        #expect(
            AccessibilityAnnouncementFormatter.controllerRecordingTransition(
                previous: ControllerRecordingAnnouncementSnapshot(recordingCameraIDs: [cam1, cam2, cam3]),
                current: ControllerRecordingAnnouncementSnapshot(recordingCameraIDs: [cam1], confirmedStoppedCameraIDs: [cam2, cam3])
            ) == "1 camera still recording."
        )
        #expect(
            AccessibilityAnnouncementFormatter.controllerRecordingTransition(
                previous: ControllerRecordingAnnouncementSnapshot(recordingCameraIDs: [cam1]),
                current: ControllerRecordingAnnouncementSnapshot(confirmedStoppedCameraIDs: [cam1])
            ) == "All cameras stopped recording."
        )
        // Disconnected/reconnecting phone or stale telemetry drop leaves cam1 absent from confirmedStoppedCameraIDs -> MUST NOT claim stopped.
        #expect(
            AccessibilityAnnouncementFormatter.controllerRecordingTransition(
                previous: ControllerRecordingAnnouncementSnapshot(recordingCameraIDs: [cam1]),
                current: ControllerRecordingAnnouncementSnapshot(recordingCameraIDs: [], confirmedStoppedCameraIDs: [])
            ) == "Recording state unknown on 1 camera. Verify camera status."
        )
        #expect(
            AccessibilityAnnouncementFormatter.controllerRecordingTransition(
                previous: ControllerRecordingAnnouncementSnapshot(recordingCameraIDs: [cam1, cam2]),
                current: ControllerRecordingAnnouncementSnapshot(recordingCameraIDs: [cam1], confirmedStoppedCameraIDs: [])
            ) == "1 camera recording, 1 camera state unknown."
        )

        // Multi-step safety tracker: A and B record -> A disconnects -> B stops -> MUST retain A as unresolved.
        let kitIDs: Set<UUID> = [cam1, cam2]
        var tracker = ControllerRecordingAnnouncementTracker(
            initialSnapshot: ControllerRecordingAnnouncementSnapshot(
                recordingCameraIDs: [cam1, cam2],
                confirmedStoppedCameraIDs: [],
                configuredCameraIDs: kitIDs
            )
        )
        let afterADisconnects = tracker.update(
            with: ControllerRecordingAnnouncementSnapshot(
                recordingCameraIDs: [cam2],
                confirmedStoppedCameraIDs: [],
                configuredCameraIDs: kitIDs
            )
        )
        #expect(afterADisconnects == "1 camera recording, 1 camera state unknown.")

        let afterBStops = tracker.update(
            with: ControllerRecordingAnnouncementSnapshot(
                recordingCameraIDs: [],
                confirmedStoppedCameraIDs: [cam2],
                configuredCameraIDs: kitIDs
            )
        )
        #expect(afterBStops == "Recording state unknown on 1 camera. Verify camera status.")

        // Once A reconnects and confirms still recording, report current count rather than "Recording started".
        let afterAReconnectsRecording = tracker.update(
            with: ControllerRecordingAnnouncementSnapshot(
                recordingCameraIDs: [cam1],
                confirmedStoppedCameraIDs: [cam2],
                configuredCameraIDs: kitIDs
            )
        )
        #expect(afterAReconnectsRecording == "1 camera recording.")

        // Once A finally confirms stopped, now it is safe to announce all cameras stopped.
        let afterAStops = tracker.update(
            with: ControllerRecordingAnnouncementSnapshot(
                recordingCameraIDs: [],
                confirmedStoppedCameraIDs: [cam1, cam2],
                configuredCameraIDs: kitIDs
            )
        )
        #expect(afterAStops == "All cameras stopped recording.")

        // Verified stopped -> recording transition announces "Recording started" ONLY when every camera started from stopped.
        let verifiedStart = tracker.update(
            with: ControllerRecordingAnnouncementSnapshot(
                recordingCameraIDs: [cam1, cam2],
                confirmedStoppedCameraIDs: [],
                configuredCameraIDs: kitIDs
            )
        )
        #expect(verifiedStart == "Recording started on 2 cameras.")

        // Simultaneous start of cam1 (was stopped) + reconnect of cam3 (was already rolling) must NOT claim both started.
        var mixedTracker = ControllerRecordingAnnouncementTracker(
            initialSnapshot: ControllerRecordingAnnouncementSnapshot(
                recordingCameraIDs: [],
                confirmedStoppedCameraIDs: [cam1],
                configuredCameraIDs: [cam1, cam3]
            )
        )
        let mixedStartAndReconnect = mixedTracker.update(
            with: ControllerRecordingAnnouncementSnapshot(
                recordingCameraIDs: [cam1, cam3],
                confirmedStoppedCameraIDs: [],
                configuredCameraIDs: [cam1, cam3]
            )
        )
        #expect(mixedStartAndReconnect == "2 cameras recording.")

        // Removing the last recording camera NEVER announces "All cameras stopped recording."
        var removeActiveTracker = ControllerRecordingAnnouncementTracker(
            initialSnapshot: ControllerRecordingAnnouncementSnapshot(
                recordingCameraIDs: [cam1],
                confirmedStoppedCameraIDs: [],
                configuredCameraIDs: [cam1]
            )
        )
        let afterRemoveActive = removeActiveTracker.update(
            with: ControllerRecordingAnnouncementSnapshot(
                recordingCameraIDs: [],
                confirmedStoppedCameraIDs: [],
                configuredCameraIDs: []
            )
        )
        #expect(afterRemoveActive == "Recording camera removed. Verify recording status on the camera.")

        // Removing the last unresolved disconnected camera NEVER announces "All cameras stopped recording."
        var removeUnresolvedTracker = ControllerRecordingAnnouncementTracker(
            initialSnapshot: ControllerRecordingAnnouncementSnapshot(
                recordingCameraIDs: [cam1],
                confirmedStoppedCameraIDs: [],
                configuredCameraIDs: [cam1]
            )
        )
        _ = removeUnresolvedTracker.update(
            with: ControllerRecordingAnnouncementSnapshot(
                recordingCameraIDs: [],
                confirmedStoppedCameraIDs: [],
                configuredCameraIDs: [cam1]
            )
        )
        let afterRemoveUnresolved = removeUnresolvedTracker.update(
            with: ControllerRecordingAnnouncementSnapshot(
                recordingCameraIDs: [],
                confirmedStoppedCameraIDs: [],
                configuredCameraIDs: []
            )
        )
        #expect(afterRemoveUnresolved == nil)

        let alertA = ActivityNotification(category: .recording, severity: .critical, message: "Cam 1 card full")
        let alertB = ActivityNotification(category: .recording, severity: .critical, message: "Cam 2 thermal halt")
        let combined = AccessibilityAnnouncementFormatter.combinedNewlyAddedCriticalAlertAnnouncement(
            previousIDs: [],
            currentAlerts: [alertA, alertB]
        )
        #expect(combined == "Critical alert: Cam 1 card full Critical alert: Cam 2 thermal halt")
        // Dismissing B must never re-announce A.
        let afterDismissB = AccessibilityAnnouncementFormatter.combinedNewlyAddedCriticalAlertAnnouncement(
            previousIDs: [alertA.id, alertB.id],
            currentAlerts: [alertA]
        )
        #expect(afterDismissB == nil)

        #expect(
            AccessibilityAnnouncementFormatter.phoneNodeRecordingTransition(
                wasRecording: false,
                isRecording: true
            ) == "Recording started."
        )
        #expect(
            AccessibilityAnnouncementFormatter.phoneNodeRecordingTransition(
                wasRecording: true,
                isRecording: false
            ) == "Recording stopped."
        )
        #expect(
            AccessibilityAnnouncementFormatter.phoneNodeRecordingTransition(
                wasRecording: true,
                isRecording: true
            ) == nil
        )

        #expect(
            AccessibilityAnnouncementFormatter.criticalAlert(
                message: "SD card full on Cam 2",
                detail: "Recording stopped unexpectedly"
            ) == "Critical alert: SD card full on Cam 2. Recording stopped unexpectedly"
        )
        #expect(AccessibilityAnnouncementFormatter.criticalAlert(message: "   ") == nil)
        #expect(
            AccessibilityAnnouncementFormatter.groupOutcomeFailure(summary: "Started 2 of 3 cameras")
                == "Recording warning: Started 2 of 3 cameras"
        )

        // Repeated stale Stop All / Start All failures with identical summary text still announce because sequence increments.
        let firstFailure = GroupCommandAnnouncementState(
            sequence: 1,
            summary: "Cameras changed — review tiles and tap Stop All again.",
            succeeded: false
        )
        let secondIdenticalFailure = GroupCommandAnnouncementState(
            sequence: 2,
            summary: "Cameras changed — review tiles and tap Stop All again.",
            succeeded: false
        )
        #expect(
            AccessibilityAnnouncementFormatter.groupOutcomeTransition(
                previous: firstFailure,
                current: secondIdenticalFailure
            ) == "Recording warning: Cameras changed — review tiles and tap Stop All again."
        )
        #expect(
            AccessibilityAnnouncementFormatter.groupOutcomeTransition(
                previous: secondIdenticalFailure,
                current: secondIdenticalFailure
            ) == nil
        )
        let successOutcome = GroupCommandAnnouncementState(
            sequence: 3,
            summary: "Stopped 2 of 2 cameras",
            succeeded: true
        )
        #expect(
            AccessibilityAnnouncementFormatter.groupOutcomeTransition(
                previous: secondIdenticalFailure,
                current: successOutcome
            ) == nil
        )
    }

    @Test("Audio meter accessibility formatter handles silence, dBFS levels, clipping, and throttling")
    func audioMeterAccessibilityFormatting() {
        #expect(AudioMeterAccessibilityFormatter.label(peakDBFS: nil, isClipping: false) == "Audio meter silent")
        #expect(AudioMeterAccessibilityFormatter.label(peakDBFS: -72.0, isClipping: false) == "Audio meter silent")
        #expect(AudioMeterAccessibilityFormatter.label(peakDBFS: -12.4, isClipping: false) == "Audio peak minus 12 decibels")
        #expect(AudioMeterAccessibilityFormatter.label(peakDBFS: -0.2, isClipping: true) == "Audio clipping, peak 0 decibels")

        let t0 = Date(timeIntervalSince1970: 1_000)
        #expect(
            AudioMeterAccessibilityFormatter.shouldAnnounceUpdate(
                previousTimestamp: t0,
                now: t0.addingTimeInterval(0.2),
                wasClipping: false,
                isClipping: false
            ) == false
        )
        #expect(
            AudioMeterAccessibilityFormatter.shouldAnnounceUpdate(
                previousTimestamp: t0,
                now: t0.addingTimeInterval(0.2),
                wasClipping: false,
                isClipping: true
            ) == true
        )
        #expect(
            AudioMeterAccessibilityFormatter.shouldAnnounceUpdate(
                previousTimestamp: t0,
                now: t0.addingTimeInterval(0.8),
                wasClipping: false,
                isClipping: false
            ) == true
        )
    }
}
