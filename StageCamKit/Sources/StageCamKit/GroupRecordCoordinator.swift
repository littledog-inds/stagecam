import Foundation
import OpenCineCore
import OpenCineMulticam

/// One camera excluded from a group Start All / Stop All plan, with a plain-English reason.
public struct GroupExclusion: Equatable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let nickname: String
    public let reason: String

    public init(id: UUID, nickname: String, reason: String) {
        self.id = id
        self.nickname = nickname
        self.reason = reason
    }
}

/// Captures a specific camera link generation and recording take so a Stop All confirmation can
/// never accidentally stop a new take or a reconnected link.
public struct TargetTakeToken: Equatable, Hashable, Sendable {
    public let connectionGeneration: UInt64
    public let recordingEpoch: UInt64

    public init(connectionGeneration: UInt64, recordingEpoch: UInt64) {
        self.connectionGeneration = connectionGeneration
        self.recordingEpoch = recordingEpoch
    }
}

/// Snapshot of an evaluated `RecordPlan(.stop, policy: .eligibleSubset)` awaiting explicit operator
/// confirmation. Revalidated via `plan.isCurrent(in:at:)` AND per-target `TargetTakeToken`s right
/// before Stop commands are sent.
public struct PendingGroupStopPlan: Equatable, Sendable {
    public let plan: RecordPlan
    public let targetCameraIDs: [UUID]
    public let targetNames: [String]
    public let targetTokens: [UUID: TargetTakeToken]
    public let alreadyStoppedCount: Int
    public let exclusions: [GroupExclusion]

    public init(
        plan: RecordPlan,
        targetCameraIDs: [UUID],
        targetNames: [String],
        targetTokens: [UUID: TargetTakeToken],
        alreadyStoppedCount: Int,
        exclusions: [GroupExclusion]
    ) {
        self.plan = plan
        self.targetCameraIDs = targetCameraIDs
        self.targetNames = targetNames
        self.targetTokens = targetTokens
        self.alreadyStoppedCount = alreadyStoppedCount
        self.exclusions = exclusions
    }
}

/// Outcome of a group Start All or Stop All dispatch. Partial success is NEVER compensated
/// (a failed camera never causes StageCam to stop cameras that are already rolling).
public struct GroupRecordResult: Equatable, Sendable {
    public let direction: RecordDirection
    public let targetCount: Int
    public let confirmedCameraIDs: [UUID]
    public let failedCameraIDs: [UUID]
    public let alreadySatisfiedCameraIDs: [UUID]
    public let exclusions: [GroupExclusion]
    public let perCameraOutcomes: [UUID: CameraCommandOutcome]
    public let summaryText: String

    public var isFullSuccess: Bool {
        failedCameraIDs.isEmpty
            && exclusions.isEmpty
            && (confirmedCameraIDs.count + alreadySatisfiedCameraIDs.count) > 0
    }
}

/// Any camera session controller (DJI station, Insta360 `CE80` GPS Remote, iPhone camera node)
/// that exposes an OpenCine `CameraSnapshot` and monotonic take tokens so it can participate
/// safely in `GroupRecordCoordinator` Start All and confirmed Stop All plans.
@MainActor
public protocol GroupRecordableSession: CameraSessionController {
    var multicamSessionID: CameraSessionID { get }
    var isTestingCapabilities: Bool { get }
    var hasUnresolvedFormatPoke: Bool { get }
    var isFormatPokeInFlight: Bool { get }
    var isStopBlockedByCommandInFlight: Bool { get }
    var connectionGeneration: UInt64 { get }
    var recordingEpoch: UInt64 { get }
    var admissionRevision: UInt64 { get }

    func multicamSnapshot(at now: MonotonicInstant) -> CameraSnapshot
}

public extension GroupRecordableSession {
    var hasUnresolvedFormatPoke: Bool { false }
    var isFormatPokeInFlight: Bool { false }
    var isStopBlockedByCommandInFlight: Bool { isCommandInFlight }

    @discardableResult
    func stopRecording(expectedToken: TargetTakeToken?) async -> CameraCommandOutcome {
        if let expectedToken {
            guard connectionGeneration == expectedToken.connectionGeneration,
                  recordingEpoch == expectedToken.recordingEpoch,
                  telemetry.recording.isConfirmedRecording
            else {
                return .notSent("Recording take or connection changed before Stop dispatch.")
            }
        }
        return await stopRecording()
    }
}

extension DJIStationSession: GroupRecordableSession {
    public var multicamSessionID: CameraSessionID { adapter.id }

    public func multicamSnapshot(at now: MonotonicInstant) -> CameraSnapshot {
        adapter.current
    }
}

/// Wraps `OpenCineMulticam`'s `RecordPlan.make(.eligibleSubset)` and `isCurrent(in:at:)` so group
/// Start All and confirmed Stop All share OpenCine's admission/fingerprint rules while enforcing
/// StageCam's hardware-verified capability gate and per-take stop-token binding across vendors.
@MainActor
public enum GroupRecordCoordinator {
    public struct EvaluationContext {
        public let group: MulticamGroup
        public let snapshot: MulticamSnapshot
        public let orderedEntryIDs: [MonitorEntryID]
        public let unverifiedExclusions: [GroupExclusion]
        public let sessionByCameraSessionID: [CameraSessionID: any GroupRecordableSession]
        public let sessionByEntryID: [MonitorEntryID: any GroupRecordableSession]
    }

    public static func buildContext(
        sessions: [any GroupRecordableSession],
        busyCameraIDs: Set<UUID> = [],
        forStop: Bool = false,
        now: MonotonicInstant = .now()
    ) -> EvaluationContext {
        var group = MulticamGroup()
        var snapshots: [CameraSnapshot] = []
        var busyEntries: Set<MonitorEntryID> = []
        var orderedEntryIDs: [MonitorEntryID] = []
        var unverifiedExclusions: [GroupExclusion] = []
        var byCameraSession: [CameraSessionID: any GroupRecordableSession] = [:]
        var byEntry: [MonitorEntryID: any GroupRecordableSession] = [:]

        for session in sessions {
            // Hard rule (docs/development.md): capabilities come only from hardware test evidence.
            guard session.camera.isHardwareVerified else {
                let reason = session.camera.support(for: .startStopRecording) == .notWorking
                    ? "Start/stop failed capability test"
                    : "Unverified — tap Unverified badge to run 3 s test"
                unverifiedExclusions.append(
                    GroupExclusion(
                        id: session.cameraID,
                        nickname: session.camera.nickname,
                        reason: reason
                    )
                )
                continue
            }

            let entryID = MonitorEntryID(session.cameraID)
            let sessionID = session.multicamSessionID
            let descriptor = MonitorEntryDescriptor(
                id: entryID,
                name: session.camera.nickname,
                cameraSession: sessionID,
                telemetry: .cameraSession,
                controlAuthority: .owner
            )
            try? group.add(descriptor)
            orderedEntryIDs.append(entryID)
            byCameraSession[sessionID] = session
            byEntry[entryID] = session

            snapshots.append(session.multicamSnapshot(at: now))
            let commandBusy = forStop
                ? session.isStopBlockedByCommandInFlight
                : session.isCommandInFlight
            if busyCameraIDs.contains(session.cameraID)
                || commandBusy
                || session.isTestingCapabilities
                || session.linkStatus.isAttemptingConnection
            {
                busyEntries.insert(entryID)
            }
        }

        let snapshot = MulticamSnapshot(
            cameras: snapshots,
            pictures: [:],
            busy: busyEntries,
            now: now
        )
        return EvaluationContext(
            group: group,
            snapshot: snapshot,
            orderedEntryIDs: orderedEntryIDs,
            unverifiedExclusions: unverifiedExclusions,
            sessionByCameraSessionID: byCameraSession,
            sessionByEntryID: byEntry
        )
    }

    /// Convenience overload preserving concrete `[DJIStationSession]` callers.
    public static func buildContext(
        sessions: [DJIStationSession],
        busyCameraIDs: Set<UUID> = [],
        forStop: Bool = false,
        now: MonotonicInstant = .now()
    ) -> EvaluationContext {
        buildContext(
            sessions: sessions as [any GroupRecordableSession],
            busyCameraIDs: busyCameraIDs,
            forStop: forStop,
            now: now
        )
    }

    /// Evaluates an `.eligibleSubset` plan using OpenCine's `RecordPlan.make`.
    public static func makePlan(
        _ direction: RecordDirection,
        context: EvaluationContext
    ) -> RecordPlan {
        RecordPlan.make(
            direction,
            policy: .eligibleSubset,
            entries: context.orderedEntryIDs,
            in: context.group,
            at: context.snapshot
        )
    }

    /// Evaluates a Start All plan and immediately dispatches explicit `startRecording()` concurrently
    /// to every eligible hardware-verified stopped camera. Never stops any rolling camera on failure.
    public static func startAll(
        sessions: [any GroupRecordableSession],
        busyCameraIDs: Set<UUID> = [],
        now: MonotonicInstant = .now()
    ) async -> GroupRecordResult {
        let formatRecoveryIDs = Set(
            sessions
                .filter { $0.hasUnresolvedFormatPoke || $0.isFormatPokeInFlight }
                .map(\.cameraID)
        )
        let effectiveBusyIDs = busyCameraIDs.union(formatRecoveryIDs)
        let context = buildContext(sessions: sessions, busyCameraIDs: effectiveBusyIDs, now: now)
        let plan = makePlan(.start, context: context)
        let startTokens = Dictionary(
            uniqueKeysWithValues: plan.targets.compactMap { target -> (UUID, TargetTakeToken)? in
                guard let session = context.sessionByCameraSessionID[target.session] else { return nil }
                return (
                    session.cameraID,
                    TargetTakeToken(
                        connectionGeneration: session.connectionGeneration,
                        recordingEpoch: session.recordingEpoch
                    )
                )
            }
        )
        return await execute(plan: plan, context: context, requiredTokens: startTokens)
    }

    /// Convenience overload preserving concrete `[DJIStationSession]` callers.
    public static func startAll(
        sessions: [DJIStationSession],
        busyCameraIDs: Set<UUID> = [],
        now: MonotonicInstant = .now()
    ) async -> GroupRecordResult {
        await startAll(sessions: sessions as [any GroupRecordableSession], busyCameraIDs: busyCameraIDs, now: now)
    }

    /// Builds a Stop All plan for confirmation UI without sending any command.
    /// Captures each target's `(connectionGeneration, recordingEpoch)` take token.
    /// Returns `nil` when no verified connected camera is confirmed recording.
    public static func prepareStopAll(
        sessions: [any GroupRecordableSession],
        busyCameraIDs: Set<UUID> = [],
        now: MonotonicInstant = .now()
    ) -> PendingGroupStopPlan? {
        let context = buildContext(sessions: sessions, busyCameraIDs: busyCameraIDs, forStop: true, now: now)
        let plan = makePlan(.stop, context: context)
        guard plan.isExecutable else { return nil }

        let targetSessions = plan.targets.compactMap { context.sessionByCameraSessionID[$0.session] }
        let tokens = Dictionary(
            uniqueKeysWithValues: targetSessions.map { session in
                (
                    session.cameraID,
                    TargetTakeToken(
                        connectionGeneration: session.connectionGeneration,
                        recordingEpoch: session.recordingEpoch
                    )
                )
            }
        )
        return PendingGroupStopPlan(
            plan: plan,
            targetCameraIDs: targetSessions.map(\.cameraID),
            targetNames: targetSessions.map(\.camera.nickname),
            targetTokens: tokens,
            alreadyStoppedCount: plan.satisfied.count,
            exclusions: allExclusions(plan: plan, context: context)
        )
    }

    /// Convenience overload preserving concrete `[DJIStationSession]` callers.
    public static func prepareStopAll(
        sessions: [DJIStationSession],
        busyCameraIDs: Set<UUID> = [],
        now: MonotonicInstant = .now()
    ) -> PendingGroupStopPlan? {
        prepareStopAll(sessions: sessions as [any GroupRecordableSession], busyCameraIDs: busyCameraIDs, now: now)
    }

    /// Revalidates `pending.plan` via `RecordPlan.isCurrent(in:at:)` AND verifies every target's
    /// `(connectionGeneration, recordingEpoch)` take token before sending Stop.
    /// Returns `nil` (sending nothing) if cameras, links, or recording takes changed since prepare.
    public static func confirmStopAll(
        _ pending: PendingGroupStopPlan,
        sessions: [any GroupRecordableSession],
        busyCameraIDs: Set<UUID> = [],
        now: MonotonicInstant = .now()
    ) async -> GroupRecordResult? {
        let context = buildContext(sessions: sessions, busyCameraIDs: busyCameraIDs, forStop: true, now: now)
        guard pending.plan.isCurrent(in: context.group, at: context.snapshot) else {
            return nil
        }
        // Verify each target still matches its exact connection generation and recording take epoch.
        for target in pending.plan.targets {
            guard let session = context.sessionByCameraSessionID[target.session],
                let expected = pending.targetTokens[session.cameraID],
                session.connectionGeneration == expected.connectionGeneration,
                session.recordingEpoch == expected.recordingEpoch,
                session.telemetry.recording.isConfirmedRecording
            else {
                return nil
            }
        }
        return await execute(plan: pending.plan, context: context, requiredTokens: pending.targetTokens)
    }

    /// Convenience overload preserving concrete `[DJIStationSession]` callers.
    public static func confirmStopAll(
        _ pending: PendingGroupStopPlan,
        sessions: [DJIStationSession],
        busyCameraIDs: Set<UUID> = [],
        now: MonotonicInstant = .now()
    ) async -> GroupRecordResult? {
        await confirmStopAll(pending, sessions: sessions as [any GroupRecordableSession], busyCameraIDs: busyCameraIDs, now: now)
    }

    // MARK: - Private helpers

    private static func execute(
        plan: RecordPlan,
        context: EvaluationContext,
        requiredTokens: [UUID: TargetTakeToken]
    ) async -> GroupRecordResult {
        let exclusions = allExclusions(plan: plan, context: context)
        let satisfiedIDs = plan.satisfied.compactMap { context.sessionByCameraSessionID[$0.session]?.cameraID }
        let targetSessions = plan.targets.compactMap { context.sessionByCameraSessionID[$0.session] }

        guard !targetSessions.isEmpty else {
            let text: String
            if !satisfiedIDs.isEmpty {
                text = plan.direction == .start
                    ? "Already recording on \(satisfiedIDs.count) camera\(satisfiedIDs.count == 1 ? "" : "s")"
                    : "Already stopped"
            } else {
                text = exclusions.isEmpty
                    ? "No cameras available"
                    : "No eligible cameras · check tiles"
            }
            return GroupRecordResult(
                direction: plan.direction,
                targetCount: 0,
                confirmedCameraIDs: [],
                failedCameraIDs: [],
                alreadySatisfiedCameraIDs: satisfiedIDs,
                exclusions: exclusions,
                perCameraOutcomes: [:],
                summaryText: text
            )
        }

        let direction = plan.direction
        let tasks: [(UUID, Task<CameraCommandOutcome, Never>)] = targetSessions.map { session in
            let cameraID = session.cameraID
            let token = requiredTokens[cameraID]
            let task = Task { @MainActor in
                // Re-check approved take/connection preconditions right at dispatch time so a
                // queued update between task creation and execution never sends Stop to a new take.
                if let token {
                    let commandBusy = direction == .stop
                        ? session.isStopBlockedByCommandInFlight
                        : session.isCommandInFlight
                    guard session.connectionGeneration == token.connectionGeneration,
                        session.recordingEpoch == token.recordingEpoch,
                        !commandBusy,
                        !session.isTestingCapabilities
                    else {
                        return CameraCommandOutcome.notSent("Camera state changed before command dispatch.")
                    }
                    if direction == .stop && !session.telemetry.recording.isConfirmedRecording {
                        return CameraCommandOutcome.notSent("Camera is no longer confirmed recording.")
                    }
                    if direction == .start && !session.telemetry.recording.isConfirmedStopped {
                        return CameraCommandOutcome.notSent("Camera is no longer confirmed stopped.")
                    }
                }
                return direction == .start
                    ? await session.startRecording()
                    : await session.stopRecording(expectedToken: token)
            }
            return (cameraID, task)
        }
        var outcomes: [UUID: CameraCommandOutcome] = [:]
        for (id, task) in tasks {
            outcomes[id] = await task.value
        }

        var confirmed: [UUID] = []
        var failed: [UUID] = []
        for session in targetSessions {
            if outcomes[session.cameraID] == .confirmed {
                confirmed.append(session.cameraID)
            } else {
                failed.append(session.cameraID)
            }
        }

        let totalActive = confirmed.count + satisfiedIDs.count
        let summaryText: String
        if failed.isEmpty && exclusions.isEmpty {
            summaryText = direction == .start
                ? "Recording on \(totalActive) camera\(totalActive == 1 ? "" : "s")"
                : "Stopped \(confirmed.count) camera\(confirmed.count == 1 ? "" : "s")"
        } else if failed.isEmpty {
            summaryText = direction == .start
                ? "Recording on \(totalActive) · \(exclusions.count) skipped"
                : "Stopped \(confirmed.count) · \(exclusions.count) skipped"
        } else {
            let failedNames = targetSessions
                .filter { failed.contains($0.cameraID) }
                .map(\.camera.nickname)
                .joined(separator: ", ")
            summaryText = "\(confirmed.count) of \(targetSessions.count) confirmed · check \(failedNames)"
        }

        return GroupRecordResult(
            direction: direction,
            targetCount: targetSessions.count,
            confirmedCameraIDs: confirmed,
            failedCameraIDs: failed,
            alreadySatisfiedCameraIDs: satisfiedIDs,
            exclusions: exclusions,
            perCameraOutcomes: outcomes,
            summaryText: summaryText
        )
    }

    private static func allExclusions(
        plan: RecordPlan,
        context: EvaluationContext
    ) -> [GroupExclusion] {
        let planExclusions: [GroupExclusion] = plan.exclusions.compactMap { ex in
            guard let session = context.sessionByEntryID[ex.entry] else { return nil }
            let reason: String
            if plan.direction == .start, ex.reason == .busy,
               session.hasUnresolvedFormatPoke || session.isFormatPokeInFlight
            {
                reason = "Preview format recovery awaiting telemetry confirmation"
            } else {
                reason = describe(ex.reason)
            }
            return GroupExclusion(
                id: session.cameraID,
                nickname: session.camera.nickname,
                reason: reason
            )
        }
        return context.unverifiedExclusions + planExclusions
    }

    private static func describe(_ reason: ExclusionReason) -> String {
        switch reason {
        case .notMember, .noCameraSession, .noCommandAuthority:
            "No camera control session"
        case .notReported:
            "Waiting for camera status"
        case .busy:
            "Busy with another command"
        case .cameraTransitioning:
            "Camera is transitioning"
        case .rejected(let rejection):
            switch rejection {
            case .notConnected, .sessionClosed:
                "Disconnected"
            case .recordingStateUnknown:
                "Recording state unknown — check camera body"
            case .unavailable:
                "Unavailable in current camera state"
            case .unsupported:
                "Unsupported in current mode"
            default:
                "Not ready (\(rejection))"
            }
        }
    }
}
