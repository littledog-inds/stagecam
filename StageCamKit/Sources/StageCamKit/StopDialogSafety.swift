import Foundation

/// Captures the exact active recording take bound to a single-camera Stop confirmation dialog
/// so a stale confirmation can never accidentally stop a newly started take or reconnected link.
public struct StopRecordingApproval: Equatable, Hashable, Sendable {
    public let token: TargetTakeToken
    public let takeID: UUID?

    public init(
        connectionGeneration: UInt64,
        recordingEpoch: UInt64,
        takeID: UUID? = nil
    ) {
        self.token = TargetTakeToken(
            connectionGeneration: connectionGeneration,
            recordingEpoch: recordingEpoch
        )
        self.takeID = takeID
    }

    public init(token: TargetTakeToken, takeID: UUID? = nil) {
        self.token = token
        self.takeID = takeID
    }
}

/// Live camera recording-take snapshot checked when arming, reconciling, and consuming a
/// single-camera Stop confirmation approval.
public struct StopRecordingGuardSnapshot: Equatable, Hashable, Sendable {
    public let isConfirmedRecording: Bool
    public let connectionGeneration: UInt64
    public let recordingEpoch: UInt64
    public let activeTakeID: UUID?

    public init(
        isConfirmedRecording: Bool,
        connectionGeneration: UInt64,
        recordingEpoch: UInt64,
        activeTakeID: UUID? = nil
    ) {
        self.isConfirmedRecording = isConfirmedRecording
        self.connectionGeneration = connectionGeneration
        self.recordingEpoch = recordingEpoch
        self.activeTakeID = activeTakeID
    }
}

/// Value-type state machine guarding single-camera Stop confirmation dialogs across DJI and Phone
/// cards. Automatically invalidates pending approvals on `connectionGeneration`, `recordingEpoch`,
/// `activeTakeID`, or recording-phase changes, and revalidates synchronously on confirm.
public struct StopRecordingApprovalGuard: Equatable, Sendable {
    public private(set) var pendingApproval: StopRecordingApproval?

    public var isPresented: Bool { pendingApproval != nil }

    public init(pendingApproval: StopRecordingApproval? = nil) {
        self.pendingApproval = pendingApproval
    }

    /// Arms confirmation bound to `snapshot` when the camera is confirmed recording.
    /// Returns `false` (leaving disarmed) when recording is not confirmed.
    @discardableResult
    public mutating func arm(snapshot: StopRecordingGuardSnapshot) -> Bool {
        guard snapshot.isConfirmedRecording else {
            pendingApproval = nil
            return false
        }
        pendingApproval = StopRecordingApproval(
            connectionGeneration: snapshot.connectionGeneration,
            recordingEpoch: snapshot.recordingEpoch,
            takeID: snapshot.activeTakeID
        )
        return true
    }

    /// Reconciles an open confirmation against the latest camera state. Clears `pendingApproval`
    /// and returns `true` whenever recording stops or generation/epoch/takeID changes.
    @discardableResult
    public mutating func reconcile(with snapshot: StopRecordingGuardSnapshot) -> Bool {
        guard let pending = pendingApproval else { return false }
        if !Self.matches(pending, snapshot: snapshot) {
            pendingApproval = nil
            return true
        }
        return false
    }

    /// Consumes the pending approval ONLY if it still matches `snapshot`. Always clears
    /// `pendingApproval` so an approval can never be replayed.
    public mutating func consumeIfValid(against snapshot: StopRecordingGuardSnapshot) -> StopRecordingApproval? {
        defer { pendingApproval = nil }
        guard let pending = pendingApproval, Self.matches(pending, snapshot: snapshot) else {
            return nil
        }
        return pending
    }

    /// Dismisses and clears any pending confirmation without stopping the camera.
    public mutating func cancel() {
        pendingApproval = nil
    }

    public static func matches(
        _ approval: StopRecordingApproval,
        snapshot: StopRecordingGuardSnapshot
    ) -> Bool {
        snapshot.isConfirmedRecording
            && approval.token.connectionGeneration == snapshot.connectionGeneration
            && approval.token.recordingEpoch == snapshot.recordingEpoch
            && approval.takeID == snapshot.activeTakeID
    }
}

/// Shared copy formatter for Controls and Woodstock `StopAllDialog` confirmation sheets so both
/// surfaces list target cameras AND skipped cameras with reasons identically.
public enum StopAllDialogFormatter {
    public static func title(targetCount: Int) -> String {
        String(AttributedString(localized: "Stop recording on ^[\(targetCount) camera](inflect: true)?").characters)
    }

    public static func title(for plan: PendingGroupStopPlan?) -> String {
        title(targetCount: plan?.targetCameraIDs.count ?? 0)
    }

    public static func confirmButtonTitle(targetCount: Int) -> String {
        String(AttributedString(localized: "Stop ^[\(targetCount) Camera](inflect: true)").characters)
    }

    public static func confirmButtonTitle(for plan: PendingGroupStopPlan?) -> String {
        confirmButtonTitle(targetCount: plan?.targetCameraIDs.count ?? 0)
    }

    public static func message(targetNames: [String], exclusions: [GroupExclusion]) -> String {
        var lines: [String] = ["Will stop: \(targetNames.joined(separator: ", "))."]
        if !exclusions.isEmpty {
            let skipped = exclusions
                .map { "\($0.nickname) (\($0.reason))" }
                .joined(separator: "; ")
            lines.append("Skipped: \(skipped).")
        }
        return lines.joined(separator: " ")
    }

    public static func message(for plan: PendingGroupStopPlan?) -> String {
        guard let plan else { return "" }
        return message(targetNames: plan.targetNames, exclusions: plan.exclusions)
    }
}
