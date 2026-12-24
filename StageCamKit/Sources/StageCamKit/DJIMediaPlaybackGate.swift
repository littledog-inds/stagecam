import Foundation
import OpenCineCore
import OpenCineDJI

/// Pure value-type state machine for DJI media browse / playback entry-exit gating.
///
/// Enforces generation-bound browse/wire ownership and FIFO post-exit `0x02/0x80` verification
/// so queued pre-exit `statusHops` packets can never falsely clear playback-exit uncertainty or
/// unlock Start Recording prematurely.
public struct DJIMediaPlaybackGate: Equatable, Sendable {
    public struct Ownership: Equatable, Sendable {
        public let generation: UInt64
        public let ownerID: UUID

        public init(generation: UInt64, ownerID: UUID) {
            self.generation = generation
            self.ownerID = ownerID
        }
    }

    public enum PlaybackModeTransition: Equatable, Sendable {
        case unchanged
        case enteredPlayback
        case exitedNeedingDiscontinuityReset
        case exited
    }

    public var isInPlaybackMode = false
    public var isPlaybackExitUncertain = false
    public var status0280ObservationCount: UInt64 = 0
    public var awaitingPostExitTelemetry = false
    public var playbackExitBaseline0280Count: UInt64?
    public var lastArmedExitBaseline0280Count: UInt64?
    public var lastNonPlayback0280At: MonotonicInstant?
    internal var pendingExitPlaybackReplyKey: DJIPendingReplyKey?
    public var pendingPlaybackExitGeneration: UInt64?
    public var mediaBrowseOwnership: Ownership?
    public var mediaWireOwnership: Ownership?
    public var needsDiscontinuityResetAfterPlayback = false

    public init() {}

    /// True while a media browse or playback wire hold owns the camera on the active link
    /// generation.
    public func isHoldingCamera(hasOpenDatalink: Bool, connectionGeneration: UInt64) -> Bool {
        guard hasOpenDatalink else { return false }
        return mediaBrowseOwnership?.generation == connectionGeneration
            || mediaWireOwnership?.generation == connectionGeneration
    }

    /// Updates generation-bound media browse ownership.
    public mutating func setBrowseActive(
        _ active: Bool,
        ownerID: UUID?,
        expectedGeneration: UInt64?,
        currentGeneration: UInt64
    ) {
        let targetGen = expectedGeneration ?? currentGeneration
        guard targetGen == currentGeneration else { return }
        if active {
            mediaBrowseOwnership = Ownership(
                generation: targetGen,
                ownerID: ownerID ?? UUID()
            )
        } else if let current = mediaBrowseOwnership,
                  current.generation == targetGen,
                  (ownerID == nil || current.ownerID == ownerID)
        {
            mediaBrowseOwnership = nil
        }
    }

    /// Updates generation-bound media wire ownership while playback/manifest queries hold the wire.
    public mutating func setWireHeld(
        _ held: Bool,
        ownerID: UUID?,
        expectedGeneration: UInt64?,
        currentGeneration: UInt64
    ) {
        let targetGen = expectedGeneration ?? currentGeneration
        guard targetGen == currentGeneration else { return }
        if held {
            mediaWireOwnership = Ownership(
                generation: targetGen,
                ownerID: ownerID ?? UUID()
            )
        } else if let current = mediaWireOwnership,
                  current.generation == targetGen,
                  (ownerID == nil || current.ownerID == ownerID)
        {
            mediaWireOwnership = nil
        }
    }

    /// Marks playback entry so Start Recording stays blocked until playback exit is transmitted
    /// AND a strictly newer post-exit `0x02/0x80` confirms `inPlayback == false`.
    public mutating func notePlaybackEntered(connectionGeneration: UInt64) {
        isPlaybackExitUncertain = true
        awaitingPostExitTelemetry = false
        playbackExitBaseline0280Count = nil
        lastArmedExitBaseline0280Count = nil
        pendingPlaybackExitGeneration = connectionGeneration
    }

    /// Arms post-exit `0x02/0x80` verification at the current observation count.
    @discardableResult
    public mutating func notePlaybackExitRequested() -> UInt64 {
        let baseline = status0280ObservationCount
        isPlaybackExitUncertain = true
        awaitingPostExitTelemetry = true
        playbackExitBaseline0280Count = baseline
        lastArmedExitBaseline0280Count = baseline
        pendingPlaybackExitGeneration = nil
        return baseline
    }

    /// True only when a `0x02/0x80` observation strictly newer than `baseline` has confirmed
    /// `inPlayback == false` and cleared playback-exit uncertainty.
    public func hasConfirmedPlaybackExited(since baseline: UInt64) -> Bool {
        status0280ObservationCount > baseline && !isInPlaybackMode && !isPlaybackExitUncertain
    }

    public mutating func setPlaybackExitUncertain(_ uncertain: Bool) {
        isPlaybackExitUncertain = uncertain
        if uncertain {
            awaitingPostExitTelemetry = true
            playbackExitBaseline0280Count = status0280ObservationCount
            lastArmedExitBaseline0280Count = status0280ObservationCount
        } else {
            awaitingPostExitTelemetry = false
            playbackExitBaseline0280Count = nil
            pendingPlaybackExitGeneration = nil
        }
    }

    internal mutating func beginExitPlaybackRequest(key: DJIPendingReplyKey) {
        pendingPlaybackExitGeneration = nil
        pendingExitPlaybackReplyKey = key
    }

    internal mutating func endExitPlaybackRequest(key: DJIPendingReplyKey) {
        if pendingExitPlaybackReplyKey == key {
            pendingExitPlaybackReplyKey = nil
        }
    }

    /// Called when the `0x02/0x0C` exit-playback command reply arrives on the shared FIFO ingress
    /// queue. Arms the post-exit `0x02/0x80` baseline right here so pre-exit `statusHops` packets
    /// ahead of the reply are fenced while post-exit frames immediately following it are accepted.
    internal mutating func handleExitPlaybackReplyMatched(key: DJIPendingReplyKey) {
        guard key == pendingExitPlaybackReplyKey else { return }
        pendingExitPlaybackReplyKey = nil
        if isPlaybackExitUncertain && !awaitingPostExitTelemetry {
            awaitingPostExitTelemetry = true
            playbackExitBaseline0280Count = status0280ObservationCount
            lastArmedExitBaseline0280Count = status0280ObservationCount
        }
    }

    public func resolveExitPlaybackReply(
        accepted: Bool,
        baselineAtSend: UInt64
    ) -> DJIStationSession.MediaExitPlaybackResult {
        let baseline = lastArmedExitBaseline0280Count ?? baselineAtSend
        return DJIStationSession.MediaExitPlaybackResult(
            transmitted: true,
            replyAccepted: accepted,
            baseline0280: baseline,
            confirmedByTelemetry: hasConfirmedPlaybackExited(since: baseline)
        )
    }

    /// Resolves a timed-out `0x02/0x0C` exit-playback reply: if a fresh non-playback `0x02/0x80`
    /// arrived >= 100 ms after send (well past pre-exit `statusHops` drain), confirms exit;
    /// otherwise arms the post-exit baseline for the next `0x02/0x80`.
    public mutating func resolveExitPlaybackTimeout(
        baselineAtSend: UInt64,
        sentAt: MonotonicInstant
    ) -> DJIStationSession.MediaExitPlaybackResult {
        if !isInPlaybackMode,
           status0280ObservationCount > baselineAtSend,
           let lastNonPlayback = lastNonPlayback0280At,
           (lastNonPlayback - sentAt) >= .milliseconds(100)
        {
            isPlaybackExitUncertain = false
            awaitingPostExitTelemetry = false
            playbackExitBaseline0280Count = nil
            return DJIStationSession.MediaExitPlaybackResult(
                transmitted: true,
                replyAccepted: false,
                baseline0280: baselineAtSend,
                confirmedByTelemetry: true
            )
        }
        if isPlaybackExitUncertain && !awaitingPostExitTelemetry {
            awaitingPostExitTelemetry = true
            playbackExitBaseline0280Count = status0280ObservationCount
            lastArmedExitBaseline0280Count = status0280ObservationCount
        }
        let baseline = lastArmedExitBaseline0280Count ?? status0280ObservationCount
        return DJIStationSession.MediaExitPlaybackResult(
            transmitted: true,
            replyAccepted: false,
            baseline0280: baseline,
            confirmedByTelemetry: hasConfirmedPlaybackExited(since: baseline)
        )
    }

    /// Records every decoded `0x02/0x80` status frame and clears playback-exit uncertainty once
    /// a strictly newer non-playback frame arrives after the armed baseline.
    public mutating func noteStatus0280Observed(inPlayback: Bool, at currentNow: MonotonicInstant) {
        status0280ObservationCount &+= 1
        if !inPlayback {
            lastNonPlayback0280At = currentNow
        }
        if isPlaybackExitUncertain,
           awaitingPostExitTelemetry,
           let baseline = playbackExitBaseline0280Count,
           status0280ObservationCount > baseline,
           !inPlayback
        {
            isPlaybackExitUncertain = false
            awaitingPostExitTelemetry = false
            playbackExitBaseline0280Count = nil
            pendingPlaybackExitGeneration = nil
        }
    }

    /// Synchronizes `isInPlaybackMode` with decoded `status.inPlayback`, returning whether the
    /// session entered playback or exited needing a live-video discontinuity reset.
    public mutating func syncPlaybackMode(_ inPlayback: Bool) -> PlaybackModeTransition {
        guard inPlayback != isInPlaybackMode else { return .unchanged }
        isInPlaybackMode = inPlayback
        if inPlayback {
            needsDiscontinuityResetAfterPlayback = true
            return .enteredPlayback
        } else if needsDiscontinuityResetAfterPlayback {
            needsDiscontinuityResetAfterPlayback = false
            return .exitedNeedingDiscontinuityReset
        } else {
            return .exited
        }
    }

    public func shouldSchedulePendingExitRecovery(
        connectionGeneration: UInt64,
        hasOpenDatalink: Bool
    ) -> Bool {
        isPlaybackExitUncertain
            && pendingPlaybackExitGeneration == connectionGeneration
            && !isHoldingCamera(hasOpenDatalink: hasOpenDatalink, connectionGeneration: connectionGeneration)
    }

    public mutating func reset() {
        isInPlaybackMode = false
        isPlaybackExitUncertain = false
        status0280ObservationCount = 0
        awaitingPostExitTelemetry = false
        playbackExitBaseline0280Count = nil
        lastArmedExitBaseline0280Count = nil
        lastNonPlayback0280At = nil
        pendingExitPlaybackReplyKey = nil
        pendingPlaybackExitGeneration = nil
        mediaBrowseOwnership = nil
        mediaWireOwnership = nil
        needsDiscontinuityResetAfterPlayback = false
    }
}
