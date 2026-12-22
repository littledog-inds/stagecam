import CoreGraphics
import Foundation

/// Pure pane ordering and drag-to-swap helpers for Woodstock full-screen split-screen mosaic.
/// Index 0 maps to the 62% hero top-left box.
public enum WoodstockPaneOrdering {
    /// Reconciles a persisted pane order against the current list of available camera IDs:
    /// preserves saved order for still-present cameras (deduplicated), drops removed IDs, and
    /// appends newly added cameras at the end in their kit order.
    public static func resolvedOrder(savedOrder: [UUID], availableIDs: [UUID]) -> [UUID] {
        let availableSet = Set(availableIDs)
        var seen = Set<UUID>()
        var result: [UUID] = []
        result.reserveCapacity(availableIDs.count)

        for id in savedOrder where availableSet.contains(id) && !seen.contains(id) {
            seen.insert(id)
            result.append(id)
        }
        for id in availableIDs where !seen.contains(id) {
            seen.insert(id)
            result.append(id)
        }
        return result
    }

    /// Swaps two panes within the reconciled order. Returns the reconciled order unchanged if
    /// either ID is missing or both IDs are identical.
    public static func swapping(
        _ firstID: UUID,
        with secondID: UUID,
        in savedOrder: [UUID],
        availableIDs: [UUID]
    ) -> [UUID] {
        var order = resolvedOrder(savedOrder: savedOrder, availableIDs: availableIDs)
        guard firstID != secondID,
              let firstIndex = order.firstIndex(of: firstID),
              let secondIndex = order.firstIndex(of: secondID)
        else {
            return order
        }
        order.swapAt(firstIndex, secondIndex)
        return order
    }

    /// Promotes `cameraID` into the hero slot (index 0) by swapping it with the current hero.
    public static func promotingToHero(
        _ cameraID: UUID,
        in savedOrder: [UUID],
        availableIDs: [UUID]
    ) -> [UUID] {
        let order = resolvedOrder(savedOrder: savedOrder, availableIDs: availableIDs)
        guard let heroID = order.first, heroID != cameraID else { return order }
        return swapping(cameraID, with: heroID, in: order, availableIDs: availableIDs)
    }

    /// Resolves which non-source pane currently contains `point` during a drag-to-swap gesture.
    public static func hitTestTargetPane(
        at point: CGPoint,
        paneFrames: [UUID: CGRect],
        excluding draggedID: UUID
    ) -> UUID? {
        for (id, rect) in paneFrames where id != draggedID {
            if rect.contains(point) {
                return id
            }
        }
        return nil
    }
}

/// Pure pinch-to-zoom and stop-clamping math strictly gated on `DJICaptureCapabilityProfile`
/// zoom stops (`session.supportedZoomStops`). Always returns `nil` on non-zoom bodies or
/// restricted shooting modes.
public enum WoodstockZoomGestureMath {
    /// Returns `true` only when the camera's profile exposes at least two valid stops above `1.0x`.
    public static func isZoomSupported(supportedStops: [Double]) -> Bool {
        supportedRange(from: supportedStops) != nil
    }

    /// Valid continuous zoom range derived from `supportedStops`, or `nil` when zoom is unavailable.
    public static func supportedRange(from supportedStops: [Double]) -> ClosedRange<Double>? {
        let valid = supportedStops.filter { $0.isFinite && $0 >= 1.0 }
        guard valid.count > 1,
              let minStop = valid.min(),
              let maxStop = valid.max(),
              maxStop > 1.0,
              maxStop > minStop
        else {
            return nil
        }
        return minStop...maxStop
    }

    /// Clamps a raw zoom factor to the camera's supported range and quantizes to `0.1x` precision.
    /// Returns `nil` when zoom is unsupported or `rawFactor` is non-finite.
    public static func clampedFactor(
        _ rawFactor: Double,
        supportedStops: [Double]
    ) -> Double? {
        guard rawFactor.isFinite, let range = supportedRange(from: supportedStops) else {
            return nil
        }
        let clamped = min(range.upperBound, max(range.lowerBound, rawFactor))
        let quantized = (clamped * 10.0).rounded() / 10.0
        return min(range.upperBound, max(range.lowerBound, quantized))
    }

    /// Maps a pinch `magnification` relative to `baseFactor` into a clamped, quantized zoom factor.
    /// Returns `nil` for non-zoom cameras or invalid/non-positive inputs.
    public static func clampedPinchFactor(
        baseFactor: Double,
        magnification: Double,
        supportedStops: [Double]
    ) -> Double? {
        guard baseFactor.isFinite,
              magnification.isFinite,
              baseFactor > 0,
              magnification > 0
        else {
            return nil
        }
        return clampedFactor(baseFactor * magnification, supportedStops: supportedStops)
    }

    /// Returns the closest discrete zoom stop to `factor`, or `nil` when zoom is unsupported.
    public static func nearestStop(
        to factor: Double,
        in supportedStops: [Double]
    ) -> Double? {
        guard factor.isFinite, isZoomSupported(supportedStops: supportedStops) else {
            return nil
        }
        let valid = supportedStops.filter { $0.isFinite && $0 >= 1.0 }
        return valid.min(by: { abs($0 - factor) < abs($1 - factor) })
    }

    /// Formats a zoom stop concisely (`1x`, `2x`, `1.5x`).
    public static func formatZoom(_ factor: Double) -> String {
        guard factor.isFinite else { return "1x" }
        let roundedTenth = (factor * 10.0).rounded() / 10.0
        if abs(roundedTenth - roundedTenth.rounded()) < 0.001 {
            return "\(Int(roundedTenth.rounded()))x"
        }
        return String(format: "%.1fx", roundedTenth)
    }
}

/// Pure interaction state for Woodstock full-screen solo angle and inline quick-zoom pill.
public struct WoodstockInteractionState: Equatable, Sendable {
    public var soloCameraID: UUID?
    public var zoomPillCameraID: UUID?

    public init(soloCameraID: UUID? = nil, zoomPillCameraID: UUID? = nil) {
        self.soloCameraID = soloCameraID
        self.zoomPillCameraID = zoomPillCameraID
    }

    public var isSoloActive: Bool {
        soloCameraID != nil
    }

    /// Double-tap toggle: expands `cameraID` to solo view, or exits solo if already soloed on it.
    public mutating func toggleSolo(for cameraID: UUID, availableIDs: [UUID]) {
        if soloCameraID == cameraID {
            soloCameraID = nil
            return
        }
        guard availableIDs.contains(cameraID) else { return }
        soloCameraID = cameraID
        if zoomPillCameraID != cameraID {
            zoomPillCameraID = nil
        }
    }

    /// Returns to the multi-angle mosaic.
    public mutating func exitSolo() {
        soloCameraID = nil
    }

    /// Drops solo or zoom-pill references if the backing camera was removed from the kit.
    public mutating func reconcile(availableIDs: [UUID]) {
        let available = Set(availableIDs)
        if let solo = soloCameraID, !available.contains(solo) {
            soloCameraID = nil
        }
        if let pill = zoomPillCameraID, !available.contains(pill) {
            zoomPillCameraID = nil
        }
    }

    /// Returns `[soloCameraID]` when soloing a valid camera, otherwise the full ordered list.
    public func visibleCameraIDs(orderedIDs: [UUID]) -> [UUID] {
        if let solo = soloCameraID, orderedIDs.contains(solo) {
            return [solo]
        }
        return orderedIDs
    }

    /// Opens the inline quick-zoom pill for `cameraID` only if the camera supports remote zoom.
    @discardableResult
    public mutating func openZoomPill(for cameraID: UUID, supportedStops: [Double]) -> Bool {
        guard WoodstockZoomGestureMath.isZoomSupported(supportedStops: supportedStops) else {
            return false
        }
        zoomPillCameraID = cameraID
        return true
    }

    /// Closes any open inline quick-zoom pill.
    public mutating func dismissZoomPill() {
        zoomPillCameraID = nil
    }
}

/// Pure elapsed REC runtime calculation and formatting for the optional low-luminance corner badge.
public enum WoodstockRecTimerFormatting {
    /// Resolves honest elapsed seconds for the current recording take:
    /// - Returns `nil` when no camera is confirmed recording.
    /// - When a verified unbroken take start (`activeTakeStartUTC`) is provided, advances smoothly
    ///   at 1 Hz without jumping backward during temporary telemetry stalls.
    /// - Otherwise falls back to live camera-reported elapsed seconds, or `nil` when unknown
    ///   (never fabricates `00:00`).
    public static func resolvedElapsedSeconds(
        recordingElapsedSamples: [Int],
        activeTakeStartUTC: Date?,
        now: Date,
        hasConfirmedRecording: Bool
    ) -> Int? {
        guard hasConfirmedRecording else { return nil }
        let maxTelemetrySample = recordingElapsedSamples.filter { $0 >= 0 }.max()
        if let takeStart = activeTakeStartUTC {
            let takeElapsed = max(0, Int(now.timeIntervalSince(takeStart)))
            if let maxTelemetrySample {
                return max(takeElapsed, maxTelemetrySample)
            }
            return takeElapsed
        }
        return maxTelemetrySample
    }

    /// Formats non-negative elapsed seconds as `MM:SS` under 1 hour or `H:MM:SS` at 1 hour and above.
    public static func formatElapsed(_ seconds: Int) -> String {
        let safe = max(0, seconds)
        let hours = safe / 3600
        let minutes = (safe % 3600) / 60
        let secs = safe % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }
}
