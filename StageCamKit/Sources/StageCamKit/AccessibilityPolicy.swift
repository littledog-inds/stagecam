import Foundation

/// Pure contrast, transparency, and color-differentiation policy for StageCam's dark-auditorium UI.
/// Keeps surface opacity and border weight decisions deterministic and testable across macOS and iOS.
public struct AccessibilityContrastPolicy: Equatable, Hashable, Sendable {
    public let reduceTransparency: Bool
    public let isHighContrast: Bool
    public let differentiateWithoutColor: Bool
    public let isDimmed: Bool

    public init(
        reduceTransparency: Bool = false,
        isHighContrast: Bool = false,
        differentiateWithoutColor: Bool = false,
        isDimmed: Bool = false
    ) {
        self.reduceTransparency = reduceTransparency
        self.isHighContrast = isHighContrast
        self.differentiateWithoutColor = differentiateWithoutColor
        self.isDimmed = isDimmed
    }

    /// Background opacity for HUD capsules and floating chrome.
    /// Switches to fully opaque (`1.0`) when Reduce Transparency is enabled.
    public func hudBackgroundOpacity(defaultOpacity: Double = 0.92) -> Double {
        reduceTransparency ? 1.0 : min(1.0, max(0.0, defaultOpacity))
    }

    /// Background opacity for compact pills and overlays over live video.
    /// Switches to fully opaque (`1.0`) when Reduce Transparency is enabled.
    public func pillBackgroundOpacity(defaultOpacity: Double = 0.78) -> Double {
        reduceTransparency ? 1.0 : min(1.0, max(0.0, defaultOpacity))
    }

    /// Border opacity for HUD capsules and floating overlays.
    public func hudBorderOpacity(defaultOpacity: Double = 0.16) -> Double {
        if isHighContrast {
            return max(0.55, defaultOpacity)
        }
        if reduceTransparency {
            return max(0.34, defaultOpacity)
        }
        return min(1.0, max(0.0, defaultOpacity))
    }

    /// Border opacity for standard console cards and form surfaces.
    public func cardBorderOpacity(defaultOpacity: Double = 0.11) -> Double {
        if isHighContrast {
            return max(0.38, defaultOpacity)
        }
        return min(1.0, max(0.0, defaultOpacity))
    }

    /// Stroke width for cards and floating HUD borders.
    public func borderLineWidth(defaultWidth: Double = 1.0) -> Double {
        isHighContrast ? max(1.5, defaultWidth) : max(0.5, defaultWidth)
    }

    /// Whether status badges must render an explicit symbol or text cue alongside color.
    public var requiresExplicitStatusGlyph: Bool {
        differentiateWithoutColor || isHighContrast
    }
}

/// Direction for VoiceOver pane-reordering actions in Woodstock mosaic.
public enum WoodstockPaneSwapDirection: Equatable, Hashable, Sendable {
    case earlier
    case later
}

/// Director switcher role displayed on a Woodstock video pane.
public enum WoodstockDirectorPaneRole: Equatable, Hashable, Sendable {
    case none
    case program
    case preview
    case safetyWide
    case programAndSafety
    case previewAndSafety

    public func accessibilityDescription(isSafetyLocked: Bool = false) -> String? {
        let safetyText = isSafetyLocked ? "Safety wide locked" : "Safety wide"
        switch self {
        case .none: return nil
        case .program: return "Program"
        case .preview: return "Preview"
        case .safetyWide: return safetyText
        case .programAndSafety: return "Program, \(safetyText)"
        case .previewAndSafety: return "Preview, \(safetyText)"
        }
    }
}

/// Pure VoiceOver and Switch Control accessibility helpers for `WoodstockMosaicView`.
public enum WoodstockAccessibilityHelper {
    /// Builds a descriptive VoiceOver label combining camera identity, optional active lens,
    /// mosaic position, recording state, and optional Director switcher role.
    public static func paneAccessibilityLabel(
        nickname: String,
        role: String,
        activeLensLabel: String? = nil,
        isConnected: Bool,
        recordingState: RecordingState,
        isSolo: Bool,
        paneIndex: Int,
        totalPanes: Int,
        directorRole: WoodstockDirectorPaneRole = .none,
        isSafetyLocked: Bool = false
    ) -> String {
        var parts: [String] = []
        let trimmedRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedRole.isEmpty {
            parts.append(nickname)
        } else {
            parts.append("\(nickname), \(trimmedRole)")
        }

        if let activeLensLabel, !activeLensLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append("\(activeLensLabel) lens")
        }

        if isSolo {
            parts.append("Solo view")
        } else if totalPanes > 1 {
            let slotNumber = max(1, paneIndex + 1)
            if paneIndex == 0 {
                parts.append("Hero pane 1 of \(totalPanes)")
            } else {
                parts.append("Pane \(slotNumber) of \(totalPanes)")
            }
        }

        if !isConnected {
            parts.append("Offline")
        } else {
            switch recordingState {
            case .recording(let elapsed):
                if let elapsed, elapsed >= 0 {
                    parts.append("Recording \(WoodstockRecTimerFormatting.formatElapsed(elapsed))")
                } else {
                    parts.append("Recording")
                }
            case .stopped:
                parts.append("Stopped")
            case .unknown:
                parts.append("Recording state unknown")
            }
        }

        if let directorDesc = directorRole.accessibilityDescription(isSafetyLocked: isSafetyLocked) {
            parts.append(directorDesc)
        }

        return parts.joined(separator: ", ")
    }

    /// Builds a concise VoiceOver hint explaining default tap and rotor actions on a Woodstock pane.
    public static func paneAccessibilityHint(
        isSolo: Bool,
        canToggleSolo: Bool = true,
        canZoom: Bool,
        canSwap: Bool,
        isDirectorMode: Bool,
        directTapToCutEnabled: Bool = false,
        isZoomPillOpen: Bool = false
    ) -> String {
        let primary: String
        if isZoomPillOpen {
            primary = "Double-tap to dismiss quick zoom controls."
        } else if isDirectorMode {
            primary = directTapToCutEnabled
                ? "Double-tap to cut camera to Program."
                : "Double-tap to select camera on Preview."
        } else {
            primary = "Double-tap to toggle controls HUD."
        }
        var extras: [String] = []
        if canToggleSolo {
            extras.append(isSolo ? "exit solo" : "solo")
        }
        if canZoom {
            extras.append("adjust zoom")
        }
        if canSwap {
            extras.append("reorder pane")
        }
        if extras.isEmpty {
            return primary
        }
        return "\(primary) Actions available: \(extras.joined(separator: ", "))."
    }

    /// Builds the VoiceOver accessibility value exposing storage warnings, remaining space,
    /// thermal pause, and video reconnection status that would otherwise be hidden inside the pane.
    public static func paneAccessibilityValue(
        storageAlertLevel: StorageAlertLevel,
        formattedStorageCompact: String?,
        previewStatusWarning: String?
    ) -> String {
        var parts: [String] = []
        switch storageAlertLevel {
        case .full:
            parts.append("Storage full")
        case .critical:
            if let formattedStorageCompact {
                parts.append("Storage critically low, \(formattedStorageCompact)")
            } else {
                parts.append("Storage critically low")
            }
        case .warning:
            if let formattedStorageCompact {
                parts.append("Storage low, \(formattedStorageCompact)")
            } else {
                parts.append("Storage low")
            }
        case .normal:
            if let formattedStorageCompact {
                parts.append("Storage \(formattedStorageCompact)")
            }
        }
        if let previewStatusWarning, !previewStatusWarning.isEmpty {
            parts.append(previewStatusWarning)
        }
        return parts.joined(separator: ", ")
    }

    /// Whether a pane can move earlier in the Woodstock mosaic order.
    public static func canMoveEarlier(paneIndex: Int, totalPanes: Int, isSolo: Bool) -> Bool {
        !isSolo && totalPanes > 1 && paneIndex > 0 && paneIndex < totalPanes
    }

    /// Whether a pane can move later in the Woodstock mosaic order.
    public static func canMoveLater(paneIndex: Int, totalPanes: Int, isSolo: Bool) -> Bool {
        !isSolo && totalPanes > 1 && paneIndex >= 0 && paneIndex < totalPanes - 1
    }

    /// Whether a pane can be promoted directly into the hero slot (index 0).
    public static func canPromoteToHero(paneIndex: Int, isSolo: Bool) -> Bool {
        !isSolo && paneIndex > 0
    }

    /// Returns the adjacent camera ID to swap with when moving `cameraID` earlier or later.
    public static func swapTargetID(
        for cameraID: UUID,
        direction: WoodstockPaneSwapDirection,
        orderedIDs: [UUID]
    ) -> UUID? {
        guard let index = orderedIDs.firstIndex(of: cameraID) else { return nil }
        let targetIndex: Int = switch direction {
        case .earlier: index - 1
        case .later: index + 1
        }
        guard orderedIDs.indices.contains(targetIndex) else { return nil }
        return orderedIDs[targetIndex]
    }

    /// Computes the next zoom stop (or clamped 0.5x step) when stepping zoom via VoiceOver actions.
    /// Returns `nil` when zoom is unsupported or already at the boundary in the requested direction.
    public static func steppedZoomFactor(
        currentFactor: Double,
        increase: Bool,
        supportedStops: [Double]
    ) -> Double? {
        guard currentFactor.isFinite,
              let range = WoodstockZoomGestureMath.supportedRange(from: supportedStops)
        else {
            return nil
        }
        let sortedStops = Array(Set(supportedStops.filter { $0.isFinite && $0 >= 1.0 })).sorted()
        let epsilon = 0.05
        if increase {
            if let nextStop = sortedStops.first(where: { $0 > currentFactor + epsilon }) {
                return WoodstockZoomGestureMath.clampedFactor(nextStop, supportedStops: supportedStops)
            }
            let stepped = min(range.upperBound, currentFactor + 0.5)
            guard stepped > currentFactor + epsilon else { return nil }
            return WoodstockZoomGestureMath.clampedFactor(stepped, supportedStops: supportedStops)
        } else {
            if let prevStop = sortedStops.last(where: { $0 < currentFactor - epsilon }) {
                return WoodstockZoomGestureMath.clampedFactor(prevStop, supportedStops: supportedStops)
            }
            let stepped = max(range.lowerBound, currentFactor - 0.5)
            guard stepped < currentFactor - epsilon else { return nil }
            return WoodstockZoomGestureMath.clampedFactor(stepped, supportedStops: supportedStops)
        }
    }

    /// Keeps HUD immediately visible on entry when VoiceOver is running so users never land on a
    /// bare gesture-only screen with hidden controls.
    public static func shouldShowHUDInitially(isVoiceOverRunning: Bool) -> Bool {
        isVoiceOverRunning
    }

    /// Suppresses the 5-second HUD auto-hide timer while VoiceOver is active or a Stop All dialog is pending.
    public static func shouldAutoHideHUD(isVoiceOverRunning: Bool, hasPendingStopAll: Bool) -> Bool {
        !isVoiceOverRunning && !hasPendingStopAll
    }
}

/// 9-zone rule-of-thirds focus grid points enabling VoiceOver adjustable focus control without blind tapping.
public enum TapFocusPresetPoint: Int, CaseIterable, Equatable, Hashable, Sendable {
    case topLeft = 0
    case topCenter
    case topRight
    case middleLeft
    case center
    case middleRight
    case bottomLeft
    case bottomCenter
    case bottomRight

    public var x: Double {
        switch self {
        case .topLeft, .middleLeft, .bottomLeft: 1.0 / 6.0
        case .topCenter, .center, .bottomCenter: 0.5
        case .topRight, .middleRight, .bottomRight: 5.0 / 6.0
        }
    }

    public var y: Double {
        switch self {
        case .topLeft, .topCenter, .topRight: 1.0 / 6.0
        case .middleLeft, .center, .middleRight: 0.5
        case .bottomLeft, .bottomCenter, .bottomRight: 5.0 / 6.0
        }
    }

    public var displayName: String {
        switch self {
        case .topLeft: "Top Left"
        case .topCenter: "Top Center"
        case .topRight: "Top Right"
        case .middleLeft: "Middle Left"
        case .center: "Center"
        case .middleRight: "Middle Right"
        case .bottomLeft: "Bottom Left"
        case .bottomCenter: "Bottom Center"
        case .bottomRight: "Bottom Right"
        }
    }
}

/// Pure VoiceOver value formatting and 9-zone stepping for `CameraInspectorView`'s tap-to-focus pad.
public enum TapFocusAccessibilityHelper {
    /// Finds the nearest 9-zone focus preset for normalized `(x, y)` coordinates in `0...1`.
    public static func nearestPreset(x: Double, y: Double) -> TapFocusPresetPoint {
        let clampedX = x.isFinite ? min(1.0, max(0.0, x)) : 0.5
        let clampedY = y.isFinite ? min(1.0, max(0.0, y)) : 0.5
        let col = clampedX < (1.0 / 3.0) ? 0 : (clampedX <= (2.0 / 3.0) ? 1 : 2)
        let row = clampedY < (1.0 / 3.0) ? 0 : (clampedY <= (2.0 / 3.0) ? 1 : 2)
        return TapFocusPresetPoint(rawValue: row * 3 + col) ?? .center
    }

    /// Steps across the 9 focus zones for VoiceOver `.accessibilityAdjustableAction`.
    public static func steppedPreset(fromX x: Double, y: Double, increment: Bool) -> TapFocusPresetPoint {
        let current = nearestPreset(x: x, y: y)
        let all = TapFocusPresetPoint.allCases
        let nextIndex = increment
            ? min(all.count - 1, current.rawValue + 1)
            : max(0, current.rawValue - 1)
        return all[nextIndex]
    }

    /// Human-readable VoiceOver value describing the active focus zone and percentage coordinates,
    /// distinguishing pending readback requests and unreported focus state from confirmed positions.
    public static func accessibilityValue(
        x: Double,
        y: Double,
        isPending: Bool = false,
        hasConfirmedPoint: Bool = true
    ) -> String {
        if !isPending && !hasConfirmedPoint {
            return "Focus point not reported"
        }
        let clampedX = x.isFinite ? min(1.0, max(0.0, x)) : 0.5
        let clampedY = y.isFinite ? min(1.0, max(0.0, y)) : 0.5
        let zone = nearestPreset(x: clampedX, y: clampedY).displayName
        let xPct = Int((clampedX * 100.0).rounded())
        let yPct = Int((clampedY * 100.0).rounded())
        let prefix = isPending ? "Pending " : ""
        return "\(prefix)\(zone), \(xPct) percent horizontal, \(yPct) percent vertical"
    }
}

/// Snapshot of confirmed recording, confirmed-stopped, and configured camera IDs across ALL
/// controller sessions (DJI + iPhone/Android Camera Nodes) so VoiceOver never announces a
/// confirmed stop when a camera disconnects, reconnects, or drops to `.unknown` telemetry.
public struct ControllerRecordingAnnouncementSnapshot: Equatable, Hashable, Sendable {
    public let recordingCameraIDs: Set<UUID>
    public let confirmedStoppedCameraIDs: Set<UUID>
    public let configuredCameraIDs: Set<UUID>

    public init(
        recordingCameraIDs: Set<UUID> = [],
        confirmedStoppedCameraIDs: Set<UUID> = [],
        configuredCameraIDs: Set<UUID>? = nil
    ) {
        self.recordingCameraIDs = recordingCameraIDs
        self.confirmedStoppedCameraIDs = confirmedStoppedCameraIDs
        self.configuredCameraIDs = configuredCameraIDs ?? recordingCameraIDs.union(confirmedStoppedCameraIDs)
    }
}

/// Stateful tracker for controller recording transitions that retains unresolved (disconnected or
/// `.unknown`) cameras across multiple telemetry updates until each camera confirms `.stopped`
/// or resumes confirmed `.recording`, never announces a stop when an active/unresolved camera is
/// removed from the kit, and distinguishes verified stopped-to-recording starts from reconnections.
public struct ControllerRecordingAnnouncementTracker: Equatable, Sendable {
    public private(set) var lastRecordingCameraIDs: Set<UUID>
    public private(set) var lastConfirmedStoppedCameraIDs: Set<UUID>
    public private(set) var unresolvedRecordingCameraIDs: Set<UUID>

    public init(initialSnapshot: ControllerRecordingAnnouncementSnapshot = ControllerRecordingAnnouncementSnapshot()) {
        self.lastRecordingCameraIDs = initialSnapshot.recordingCameraIDs
        self.lastConfirmedStoppedCameraIDs = initialSnapshot.confirmedStoppedCameraIDs
        self.unresolvedRecordingCameraIDs = []
    }

    public mutating func update(with current: ControllerRecordingAnnouncementSnapshot) -> String? {
        let previousRecording = lastRecordingCameraIDs
        let previousStopped = lastConfirmedStoppedCameraIDs
        let previousUnresolved = unresolvedRecordingCameraIDs

        // Track cameras that explicitly confirmed stopped in this transition.
        let confirmedStoppedFromRecording = previousRecording.intersection(current.confirmedStoppedCameraIDs)
        let confirmedStoppedFromUnresolved = previousUnresolved.intersection(current.confirmedStoppedCameraIDs)
        let hadExplicitStopConfirmation = !confirmedStoppedFromRecording.isEmpty || !confirmedStoppedFromUnresolved.isEmpty

        // Track cameras removed from the kit without ever confirming `.stopped` (StageCam never
        // stops a camera when removing it, so removal MUST NEVER announce a confirmed stop).
        let departed = previousRecording.subtracting(current.recordingCameraIDs)
        let unconfirmedDeparted = departed.subtracting(current.confirmedStoppedCameraIDs)
        let removedWhileRecording = unconfirmedDeparted.subtracting(current.configuredCameraIDs)

        // Retain unresolved markers for still-configured cameras until they confirm stopped or recording.
        var nextUnresolved = previousUnresolved
            .intersection(current.configuredCameraIDs)
            .subtracting(current.confirmedStoppedCameraIDs)
            .subtracting(current.recordingCameraIDs)
        nextUnresolved.formUnion(unconfirmedDeparted.intersection(current.configuredCameraIDs))

        defer {
            lastRecordingCameraIDs = current.recordingCameraIDs
            lastConfirmedStoppedCameraIDs = current.confirmedStoppedCameraIDs
            unresolvedRecordingCameraIDs = nextUnresolved
        }

        let prevCount = previousRecording.count
        let currCount = current.recordingCameraIDs.count

        if previousRecording == current.recordingCameraIDs {
            if currCount == 0 && hadExplicitStopConfirmation && nextUnresolved.isEmpty {
                return "All cameras stopped recording."
            }
            return nil
        }

        if prevCount == 0 && currCount > 0 {
            // Only announce "Recording started on N" when EVERY newly recording camera explicitly
            // transitioned from confirmed `.stopped` (not reconnecting to an already-rolling take).
            let startedFromConfirmedStopped = current.recordingCameraIDs.isSubset(of: previousStopped)
            if startedFromConfirmedStopped {
                return "Recording started on \(currCount) camera\(currCount == 1 ? "" : "s")."
            }
            return "\(currCount) camera\(currCount == 1 ? "" : "s") recording."
        }

        if prevCount > 0 && currCount == 0 {
            if !nextUnresolved.isEmpty {
                let count = nextUnresolved.count
                return "Recording state unknown on \(count) camera\(count == 1 ? "" : "s"). Verify camera status."
            }
            if !removedWhileRecording.isEmpty {
                return "Recording camera removed. Verify recording status on the camera."
            }
            if hadExplicitStopConfirmation {
                return "All cameras stopped recording."
            }
            return nil
        }

        if currCount > prevCount {
            return "\(currCount) camera\(currCount == 1 ? "" : "s") now recording."
        }

        if !nextUnresolved.isEmpty {
            let unknownCount = nextUnresolved.count
            return "\(currCount) camera\(currCount == 1 ? "" : "s") recording, \(unknownCount) camera\(unknownCount == 1 ? "" : "s") state unknown."
        }

        return "\(currCount) camera\(currCount == 1 ? "" : "s") still recording."
    }
}

/// Atomic event snapshot of group recording outcomes keyed by monotonic `sequence` so every failed
/// or partial attempt (including repeated synchronous stale confirmations with identical summary
/// text) announces cleanly once.
public struct GroupCommandAnnouncementState: Equatable, Hashable, Sendable {
    public let sequence: UInt64
    public let summary: String?
    public let succeeded: Bool

    public init(sequence: UInt64, summary: String?, succeeded: Bool) {
        self.sequence = sequence
        self.summary = summary
        self.succeeded = succeeded
    }
}

/// Pure VoiceOver announcement formatting for critical recording failures and REC transitions.
public enum AccessibilityAnnouncementFormatter {
    /// Evaluates a monotonic group-command outcome transition and returns a one-shot failure warning
    /// whenever a new failed/partial outcome sequence arrives.
    public static func groupOutcomeTransition(
        previous: GroupCommandAnnouncementState,
        current: GroupCommandAnnouncementState
    ) -> String? {
        guard current.sequence != previous.sequence, !current.succeeded else { return nil }
        return groupOutcomeFailure(summary: current.summary)
    }

    /// Formats a one-shot announcement when the controller's recording/stopped snapshot changes.
    /// Hard safety rule: NEVER claims "All cameras stopped recording" unless EVERY previously
    /// recording camera is explicitly confirmed `.stopped` (a disconnect, reconnect, or `.unknown`
    /// telemetry drop reports unknown state instead).
    public static func controllerRecordingTransition(
        previous: ControllerRecordingAnnouncementSnapshot,
        current: ControllerRecordingAnnouncementSnapshot
    ) -> String? {
        let prevCount = previous.recordingCameraIDs.count
        let currCount = current.recordingCameraIDs.count
        guard previous.recordingCameraIDs != current.recordingCameraIDs else { return nil }

        if prevCount == 0 && currCount > 0 {
            return "Recording started on \(currCount) camera\(currCount == 1 ? "" : "s")."
        }

        let departed = previous.recordingCameraIDs.subtracting(current.recordingCameraIDs)
        let unconfirmedDeparted = departed.subtracting(current.confirmedStoppedCameraIDs)

        if prevCount > 0 && currCount == 0 {
            if !unconfirmedDeparted.isEmpty {
                let count = unconfirmedDeparted.count
                return "Recording state unknown on \(count) camera\(count == 1 ? "" : "s"). Verify camera status."
            }
            return "All cameras stopped recording."
        }

        if currCount > prevCount {
            return "\(currCount) camera\(currCount == 1 ? "" : "s") now recording."
        }

        if !unconfirmedDeparted.isEmpty {
            let unknownCount = unconfirmedDeparted.count
            return "\(currCount) camera\(currCount == 1 ? "" : "s") recording, \(unknownCount) camera\(unknownCount == 1 ? "" : "s") state unknown."
        }

        return "\(currCount) camera\(currCount == 1 ? "" : "s") still recording."
    }

    /// Returns announcements ONLY for critical alerts newly added since `previousIDs` (in order),
    /// preventing re-announcement when another alert is dismissed and preserving simultaneous alerts.
    public static func newlyAddedCriticalAlertAnnouncements(
        previousIDs: Set<UUID>,
        currentAlerts: [ActivityNotification]
    ) -> [String] {
        currentAlerts.compactMap { alert in
            guard alert.severity == .critical, !previousIDs.contains(alert.id) else { return nil }
            return criticalAlert(message: alert.message, detail: alert.detail)
        }
    }

    /// Combines all newly added critical alerts from a single SwiftUI update into one spoken
    /// announcement so VoiceOver never interrupts an earlier critical warning with a subsequent one.
    public static func combinedNewlyAddedCriticalAlertAnnouncement(
        previousIDs: Set<UUID>,
        currentAlerts: [ActivityNotification]
    ) -> String? {
        let announcements = newlyAddedCriticalAlertAnnouncements(
            previousIDs: previousIDs,
            currentAlerts: currentAlerts
        )
        guard !announcements.isEmpty else { return nil }
        return announcements.joined(separator: " ")
    }

    /// Formats a one-shot announcement for iPhone Camera Node local/remote recording start/stop.
    public static func phoneNodeRecordingTransition(
        wasRecording: Bool,
        isRecording: Bool
    ) -> String? {
        guard wasRecording != isRecording else { return nil }
        return isRecording ? "Recording started." : "Recording stopped."
    }

    /// Formats a one-shot announcement for a critical safety or recording failure alert.
    public static func criticalAlert(message: String, detail: String? = nil) -> String? {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let trimmedDetail = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedDetail.isEmpty {
            return "Critical alert: \(trimmed)"
        }
        return "Critical alert: \(trimmed). \(trimmedDetail)"
    }

    /// Formats a one-shot announcement when a group Start All / Stop All command fails or partially fails.
    public static func groupOutcomeFailure(summary: String?) -> String? {
        guard let summary else { return nil }
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return "Recording warning: \(trimmed)"
    }
}

/// Formats live audio meter levels into clear, throttled VoiceOver descriptions.
public enum AudioMeterAccessibilityFormatter {
    /// Formats peak dBFS and clipping state for VoiceOver (e.g., `"Audio peak minus 12 decibels"`).
    public static func label(peakDBFS: Double?, isClipping: Bool) -> String {
        if isClipping {
            if let peakDBFS, peakDBFS.isFinite {
                let rounded = Int(peakDBFS.rounded())
                let spoken = rounded < 0 ? "minus \(abs(rounded))" : "\(rounded)"
                return "Audio clipping, peak \(spoken) decibels"
            }
            return "Audio clipping"
        }
        guard let peakDBFS, peakDBFS.isFinite else {
            return "Audio meter silent"
        }
        if peakDBFS <= -60.0 {
            return "Audio meter silent"
        }
        let rounded = Int(peakDBFS.rounded())
        let spoken = rounded < 0 ? "minus \(abs(rounded))" : "\(rounded)"
        return "Audio peak \(spoken) decibels"
    }

    /// Returns whether a new meter sample should update the VoiceOver value based on throttle interval
    /// or an immediate clipping transition.
    public static func shouldAnnounceUpdate(
        previousTimestamp: Date?,
        now: Date,
        wasClipping: Bool,
        isClipping: Bool,
        minInterval: TimeInterval = 0.75
    ) -> Bool {
        if isClipping && !wasClipping {
            return true
        }
        guard let previousTimestamp else { return true }
        return now.timeIntervalSince(previousTimestamp) >= minInterval
    }
}
