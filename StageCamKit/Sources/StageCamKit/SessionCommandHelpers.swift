import Foundation
import OpenCineCore

/// Bounded newest-first command timing log shared by camera session controllers.
public struct CommandLog: Equatable, Sendable {
    public private(set) var entries: [CommandTimingEntry]
    public let maxEntries: Int

    public init(entries: [CommandTimingEntry] = [], maxEntries: Int = 40) {
        self.maxEntries = max(1, maxEntries)
        if entries.count > self.maxEntries {
            self.entries = Array(entries.prefix(self.maxEntries))
        } else {
            self.entries = entries
        }
    }

    public mutating func append(
        timestamp: Date,
        command: String,
        stage: String,
        elapsedMilliseconds: Int,
        detail: String? = nil
    ) {
        entries.insert(
            CommandTimingEntry(
                timestamp: timestamp,
                command: command,
                stage: stage,
                elapsedMilliseconds: max(0, elapsedMilliseconds),
                detail: detail
            ),
            at: 0
        )
        if entries.count > maxEntries {
            entries.removeLast(entries.count - maxEntries)
        }
    }

    public static func elapsedMilliseconds(
        from startedAt: MonotonicInstant,
        to currentNow: MonotonicInstant
    ) -> Int {
        let elapsed = currentNow - startedAt
        let ms = Int((Double(elapsed.components.seconds) * 1000.0)
            + (Double(elapsed.components.attoseconds) / 1e15))
        return max(0, ms)
    }
}

extension TargetTakeToken {
    /// Returns `true` only when the camera is still on the exact connection generation and
    /// recording epoch captured when the Stop confirmation dialog was approved, AND is still
    /// confirmed recording.
    public func isCurrent(
        connectionGeneration: UInt64,
        recordingEpoch: UInt64,
        isConfirmedRecording: Bool
    ) -> Bool {
        self.connectionGeneration == connectionGeneration
            && self.recordingEpoch == recordingEpoch
            && isConfirmedRecording
    }
}

extension CameraCommandOutcome {
    /// True when the wire/readback outcome is inconclusive (timeout, unknown, unconfirmed ACK, or
    /// not sent) rather than a definitive camera confirmation or explicit refusal.
    public var isUncertain: Bool {
        switch self {
        case .timedOut, .outcomeUnknown, .acceptedUnconfirmed, .notSent: true
        case .confirmed, .refused: false
        }
    }
}
