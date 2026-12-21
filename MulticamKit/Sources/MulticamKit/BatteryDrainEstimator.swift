import Foundation
import OpenCineCore

/// Evidence-only battery runtime estimator. Tracks monotonic battery discharge over time and only
/// produces an ETA once a discharging camera has dropped by at least `minimumDropPercent` over at
/// least `minimumObservationWindow` seconds. Returns `nil` when charging or before enough data.
public struct BatteryDrainEstimator: Equatable, Sendable {
    public let minimumDropPercent: Int
    public let minimumObservationSeconds: Double

    private var baselinePercent: Int?
    private var baselineInstant: MonotonicInstant?
    private var latestPercent: Int?
    private var latestInstant: MonotonicInstant?

    public init(minimumDropPercent: Int = 2, minimumObservationSeconds: Double = 60.0) {
        self.minimumDropPercent = max(1, minimumDropPercent)
        self.minimumObservationSeconds = max(1.0, minimumObservationSeconds)
    }

    public mutating func reset() {
        baselinePercent = nil
        baselineInstant = nil
        latestPercent = nil
        latestInstant = nil
    }

    /// Records a battery telemetry sample and returns the estimated minutes remaining if enough
    /// discharge evidence exists, or `nil` otherwise.
    @discardableResult
    public mutating func recordSample(
        percent: Int?,
        isCharging: Bool?,
        at instant: MonotonicInstant
    ) -> Int? {
        guard isCharging != true, let percent, (0...100).contains(percent) else {
            reset()
            return nil
        }

        if percent == 0 {
            latestPercent = 0
            latestInstant = instant
            return 0
        }

        guard let startPct = baselinePercent, let startTime = baselineInstant else {
            baselinePercent = percent
            baselineInstant = instant
            latestPercent = percent
            latestInstant = instant
            return nil
        }

        // Battery increased (charger plugged in briefly or battery swapped): start a fresh baseline.
        if let prev = latestPercent, percent > prev {
            baselinePercent = percent
            baselineInstant = instant
            latestPercent = percent
            latestInstant = instant
            return nil
        }

        latestPercent = percent
        latestInstant = instant

        let drop = startPct - percent
        let delta = instant - startTime
        let elapsedSeconds = Double(delta.components.seconds)
            + (Double(delta.components.attoseconds) / 1e18)

        guard drop >= minimumDropPercent, elapsedSeconds >= minimumObservationSeconds else {
            return nil
        }

        let percentPerMinute = Double(drop) / (elapsedSeconds / 60.0)
        guard percentPerMinute > 0.001 else { return nil }
        let minutes = Int((Double(percent) / percentPerMinute).rounded())
        return min(max(minutes, 1), 999)
    }
}
