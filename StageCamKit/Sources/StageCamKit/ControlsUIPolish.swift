import Foundation

/// Visual tally tone for a camera card in Controls view.
/// Derived strictly from transport link status and honest recording telemetry.
public enum ControlsTallyTone: String, Equatable, Hashable, Sendable {
    /// Confirmed active recording (deep broadcast crimson).
    case recording
    /// Connected camera whose recording state is unreported or stale (amber).
    case unknown
    /// Connected camera confirmed stopped (calm slate).
    case stopped
    /// Disconnected, connecting, or reconnecting camera (dim neutral).
    case offline

    public static func resolve(
        linkStatus: CameraLinkStatus,
        recording: RecordingState
    ) -> ControlsTallyTone {
        resolve(linkStatus: linkStatus, recordingPhase: CameraRecordingPhase(recordingState: recording))
    }

    public static func resolve(
        linkStatus: CameraLinkStatus,
        recordingPhase: CameraRecordingPhase
    ) -> ControlsTallyTone {
        guard linkStatus.isConnected else { return .offline }
        switch recordingPhase {
        case .recording: return .recording
        case .unknown: return .unknown
        case .stopped: return .stopped
        }
    }
}

/// Pure responsive geometry rules for the Controls screen card grid.
/// Keeps Controls at a balanced 55/45 split (versus 62/38 in pure-video Woodstock) so
/// telemetry and firmware readouts stay on one crisp line without awkward wrapping or
/// excess vertical void on iPad portrait and landscape.
public enum ControlsAsymmetricLayoutPolicy: Sendable {
    public static let wideColumnFraction: Double = 0.55
    public static let narrowColumnFraction: Double = 0.45
    public static let minimumAsymmetricWidth: Double = 640
    public static let maxAutoFillRowHeight: Double = 390

    /// Returns the left-column width fraction for `rowIndex` (0-based).
    /// Falls back to an equal 50/50 split when asymmetric layout is disabled or the canvas is narrow.
    public static func leftColumnFraction(
        rowIndex: Int,
        availableWidth: Double,
        asymmetricEnabled: Bool
    ) -> Double {
        guard asymmetricEnabled,
              availableWidth.isFinite,
              availableWidth >= minimumAsymmetricWidth
        else {
            return 0.50
        }
        return rowIndex.isMultiple(of: 2) ? wideColumnFraction : narrowColumnFraction
    }

    /// Returns `true` when 2 rows of camera tiles need compact vertical density so all four
    /// cards and their primary record buttons fit on screen without scrolling (e.g., iPad mini
    /// landscape ~540–580 pt mosaic height).
    public static func usesCompactVerticalDensity(
        viewportHeight: Double,
        rowCount: Int,
        isAccessibilitySize: Bool
    ) -> Bool {
        guard !isAccessibilitySize,
              viewportHeight.isFinite,
              viewportHeight > 0,
              rowCount == 2
        else {
            return false
        }
        return viewportHeight < 640
    }

    /// Computes a balanced minimum row height to prevent dead vertical void on portrait iPad
    /// layouts with 1–2 rows, while returning `0` (natural height) for 3+ rows or accessibility
    /// Dynamic Type sizes so vertical scrolling remains natural and unclipped.
    public static func targetRowMinHeight(
        viewportHeight: Double,
        rowCount: Int,
        rowSpacing: Double,
        isAccessibilitySize: Bool
    ) -> Double {
        guard !isAccessibilitySize,
              viewportHeight.isFinite,
              viewportHeight > 0,
              rowCount == 1 || rowCount == 2
        else {
            return 0
        }
        let safeSpacing = rowSpacing.isFinite ? max(0, rowSpacing) : 0
        let totalSpacing = Double(max(0, rowCount - 1)) * safeSpacing
        let availablePerRow = max(0, (viewportHeight - totalSpacing) / Double(rowCount))
        if rowCount == 1 {
            return min(maxAutoFillRowHeight, (availablePerRow * 0.65).rounded(.down))
        }
        return min(maxAutoFillRowHeight, availablePerRow.rounded(.down))
    }
}

/// Tracks an acknowledged zoom request against the zoom factor observed before it was sent,
/// so cycling can advance cleanly past a firmware ceiling (for example, older Pocket 4 Pro
/// firmware clamping an acknowledged 18x request at 12x) once fresh zoom feedback confirms
/// the lens stayed at the baseline.
public struct AcceptedZoomRequest: Equatable, Hashable, Sendable {
    public let baselineFactor: Double
    public let requestedFactor: Double
    public let observedFeedbackAfterAck: Bool

    public init(
        baselineFactor: Double,
        requestedFactor: Double,
        observedFeedbackAfterAck: Bool = false
    ) {
        self.baselineFactor = baselineFactor
        self.requestedFactor = requestedFactor
        self.observedFeedbackAfterAck = observedFeedbackAfterAck
    }
}

/// Pure presentation model for a camera tile's live metadata pill row (e.g. `4K30 · D-Log M · 1.0x`)
/// and zoom-stop cycling strictly gated by `DJICaptureCapabilityProfile` stops.
public struct CameraMetadataPillModel: Equatable, Hashable, Sendable {
    public let formatLabel: String?
    public let colorLabel: String?
    public let zoomLabel: String?
    public let zoomStops: [Double]

    public init(
        formatLabel: String?,
        colorLabel: String?,
        zoomLabel: String?,
        zoomStops: [Double]
    ) {
        self.formatLabel = formatLabel
        self.colorLabel = colorLabel
        self.zoomLabel = zoomLabel
        self.zoomStops = zoomStops
    }

    /// True when the camera is connected and currently allows explicit zoom stop selection.
    public var isZoomInteractive: Bool {
        zoomStops.count >= 2
    }

    /// True when live zoom feedback has been observed for the current connection, allowing safe
    /// one-tap cycling without guessing from a stale or unreported factor.
    public var canCycleZoom: Bool {
        zoomLabel != nil && zoomStops.count >= 2
    }

    public var isEmpty: Bool {
        formatLabel == nil && colorLabel == nil && !isZoomInteractive
    }

    /// Combined accessible summary (e.g. `"4K30 · D-Log M · 1.0x"`).
    public var summaryText: String {
        [formatLabel, colorLabel, zoomLabel]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    /// Builds the live metadata pill model from honest session telemetry and hardware-gated zoom stops.
    /// `reportedZoomFactor` must be `nil` until zoom feedback (or a confirmed `setZoom`) arrives
    /// on the current connection so reconnects never display or cycle from a stale factor.
    public static func make(
        telemetry: CameraTelemetry,
        linkStatus: CameraLinkStatus,
        reportedZoomFactor: Double?,
        supportedZoomStops: [Double],
        allowMixedFrameRateOverride: Bool
    ) -> CameraMetadataPillModel {
        let formatLabel = formatResolutionAndFPS(
            resolutionLabel: telemetry.videoResolutionLabel,
            frameRate: telemetry.frameRate,
            allowMixedFrameRateOverride: allowMixedFrameRateOverride
        )
        let colorLabel = formatColorMode(telemetry.colorModeLabel)
        let normalizedStops = linkStatus.isConnected ? normalizedZoomStops(supportedZoomStops) : []
        let zoomLabel: String? = if !normalizedStops.isEmpty, let reportedZoomFactor {
            formatZoomFactor(reportedZoomFactor)
        } else {
            nil
        }
        return CameraMetadataPillModel(
            formatLabel: formatLabel,
            colorLabel: colorLabel,
            zoomLabel: zoomLabel,
            zoomStops: normalizedStops
        )
    }

    public static func make(
        rosterStatus: CameraRosterStatus,
        reportedZoomFactor: Double?,
        supportedZoomStops: [Double]
    ) -> CameraMetadataPillModel {
        let formatLabel = formatResolutionAndFPS(
            resolutionLabel: rosterStatus.videoResolutionLabel,
            frameRate: rosterStatus.frameRate,
            allowMixedFrameRateOverride: rosterStatus.allowMixedFrameRateOverride
        )
        let colorLabel = formatColorMode(rosterStatus.colorModeLabel)
        let normalizedStops = rosterStatus.isConnected ? normalizedZoomStops(supportedZoomStops) : []
        let zoomLabel: String? = if !normalizedStops.isEmpty, let reportedZoomFactor {
            formatZoomFactor(reportedZoomFactor)
        } else {
            nil
        }
        return CameraMetadataPillModel(
            formatLabel: formatLabel,
            colorLabel: colorLabel,
            zoomLabel: zoomLabel,
            zoomStops: normalizedStops
        )
    }

    /// Formats resolution and frame rate into a compact broadcast pill (e.g. `4K30`, `1080p60`,
    /// `4K · 29.97p`, `4K 4:3 · 30p`, `30p`, or `4K`). Never fabricates unreported values.
    public static func formatResolutionAndFPS(
        resolutionLabel: String?,
        frameRate: Double?,
        allowMixedFrameRateOverride: Bool = false
    ) -> String? {
        let trimmedRes = resolutionLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRes = (trimmedRes?.isEmpty == false) ? trimmedRes : nil
        let validFPS: Double? = frameRate.flatMap { ($0.isFinite && $0 > 0 && $0 < 1000) ? $0 : nil }

        let overrideSuffix = (allowMixedFrameRateOverride && validFPS != nil) ? " OVR" : ""

        switch (cleanRes, validFPS) {
        case (let res?, let fps?):
            let rounded = fps.rounded()
            let isWholeFPS = abs(fps - rounded) <= 0.001
            if isWholeFPS && !res.contains(" ") {
                return "\(res)\(Int(rounded))\(overrideSuffix)"
            }
            return "\(res) · \(FrameRateAudit.formatFPS(fps))\(overrideSuffix)"
        case (nil, let fps?):
            return "\(FrameRateAudit.formatFPS(fps))\(overrideSuffix)"
        case (let res?, nil):
            return res
        case (nil, nil):
            return nil
        }
    }

    public static func formatColorMode(_ label: String?) -> String? {
        guard let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        return trimmed
    }

    /// Formats a zoom factor cleanly (`1.0x`, `2.0x`, `3.0x`, `12x`, `18x`).
    public static func formatZoomFactor(_ factor: Double) -> String {
        let safe = (factor.isFinite && factor >= 1.0) ? factor : 1.0
        if safe >= 10.0, abs(safe - safe.rounded()) < 0.05 {
            return "\(Int(safe.rounded()))x"
        }
        return String(format: "%.1fx", safe)
    }

    /// Filters, sorts, and deduplicates supported zoom stops; returns empty when fewer than 2 stops exist.
    public static func normalizedZoomStops(_ stops: [Double]) -> [Double] {
        let sorted = stops
            .filter { $0.isFinite && $0 >= 1.0 }
            .sorted()
        var deduped: [Double] = []
        for stop in sorted {
            if let last = deduped.last, abs(stop - last) < 0.05 {
                continue
            }
            deduped.append(stop)
        }
        return deduped.count >= 2 ? deduped : []
    }

    /// Returns the next supported zoom stop after `current`, wrapping back to the widest stop (`1.0x`)
    /// once at or above the telephoto ceiling. When `lastAcceptedRequest` shows the camera stayed
    /// clamped at `baselineFactor` after acknowledging the top ceiling stop (e.g., older Pocket 4 Pro
    /// firmware clamping 18x at 12x), wraps cleanly to `1.0x` without prematurely advancing ordinary
    /// intermediate requests while lens feedback is still in flight.
    /// Returns `nil` when zooming is unsupported (`< 2` stops).
    public static func nextZoomStop(
        current: Double,
        supportedStops: [Double],
        lastAcceptedRequest: AcceptedZoomRequest? = nil
    ) -> Double? {
        let stops = normalizedZoomStops(supportedStops)
        guard let first = stops.first, let ceiling = stops.last else { return nil }
        guard current.isFinite else { return first }
        if let req = lastAcceptedRequest,
           req.observedFeedbackAfterAck,
           req.baselineFactor.isFinite,
           req.requestedFactor.isFinite,
           abs(req.requestedFactor - ceiling) < 0.05,
           abs(current - req.baselineFactor) < 0.25,
           req.requestedFactor > current + 0.5
        {
            return first
        }
        if let next = stops.first(where: { $0 > current + 0.05 }) {
            return next
        }
        return first
    }
}
