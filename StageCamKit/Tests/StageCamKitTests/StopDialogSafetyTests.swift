import Foundation
import OpenCineCore
import OpenCineMulticam
import StageCamKit
import Testing

@Suite("Stop Dialog Approval Guard & StopAllDialog Formatter (#175)")
struct StopDialogSafetyTests {
    @Test("StopRecordingApprovalGuard refuses to arm when not confirmed recording")
    func refusesToArmWhenNotRecording() {
        var approvalGuard = StopRecordingApprovalGuard()
        let stoppedSnapshot = StopRecordingGuardSnapshot(
            isConfirmedRecording: false,
            connectionGeneration: 2,
            recordingEpoch: 4,
            activeTakeID: UUID()
        )
        let armed = approvalGuard.arm(snapshot: stoppedSnapshot)
        #expect(!armed)
        #expect(!approvalGuard.isPresented)
        #expect(approvalGuard.pendingApproval == nil)
    }

    @Test("StopRecordingApprovalGuard consumes once on exact match (DJI without takeID and Phone with takeID)")
    func consumesOnceOnExactMatch() {
        // DJI style (takeID == nil)
        var djiGuard = StopRecordingApprovalGuard()
        let djiSnapshot = StopRecordingGuardSnapshot(
            isConfirmedRecording: true,
            connectionGeneration: 3,
            recordingEpoch: 7,
            activeTakeID: nil
        )
        let djiArmed = djiGuard.arm(snapshot: djiSnapshot)
        #expect(djiArmed)
        #expect(djiGuard.isPresented)

        let approvedDJI = djiGuard.consumeIfValid(against: djiSnapshot)
        #expect(approvedDJI == StopRecordingApproval(connectionGeneration: 3, recordingEpoch: 7, takeID: nil))
        #expect(!djiGuard.isPresented)
        // Single-use: re-consuming returns nil.
        let secondDJI = djiGuard.consumeIfValid(against: djiSnapshot)
        #expect(secondDJI == nil)

        // Phone style (takeID != nil)
        let takeID = UUID()
        var phoneGuard = StopRecordingApprovalGuard()
        let phoneSnapshot = StopRecordingGuardSnapshot(
            isConfirmedRecording: true,
            connectionGeneration: 5,
            recordingEpoch: 9,
            activeTakeID: takeID
        )
        let phoneArmed = phoneGuard.arm(snapshot: phoneSnapshot)
        #expect(phoneArmed)
        let approvedPhone = phoneGuard.consumeIfValid(against: phoneSnapshot)
        #expect(approvedPhone == StopRecordingApproval(connectionGeneration: 5, recordingEpoch: 9, takeID: takeID))
        #expect(!phoneGuard.isPresented)
    }

    @Test("StopRecordingApprovalGuard invalidates and rejects on connectionGeneration drift")
    func invalidatesOnConnectionGenerationDrift() {
        let takeID = UUID()
        let initial = StopRecordingGuardSnapshot(
            isConfirmedRecording: true,
            connectionGeneration: 1,
            recordingEpoch: 2,
            activeTakeID: takeID
        )
        let reconnected = StopRecordingGuardSnapshot(
            isConfirmedRecording: true,
            connectionGeneration: 2,
            recordingEpoch: 2,
            activeTakeID: takeID
        )

        // Direct consume race before reconcile runs
        var raceGuard = StopRecordingApprovalGuard()
        let raceArmed = raceGuard.arm(snapshot: initial)
        #expect(raceArmed)
        let raceApproved = raceGuard.consumeIfValid(against: reconnected)
        #expect(raceApproved == nil)
        #expect(!raceGuard.isPresented)

        // Reconcile on state change auto-dismisses dialog
        var reconcileGuard = StopRecordingApprovalGuard()
        let recArmed = reconcileGuard.arm(snapshot: initial)
        #expect(recArmed)
        let recInvalidated = reconcileGuard.reconcile(with: reconnected)
        #expect(recInvalidated)
        #expect(!reconcileGuard.isPresented)
        #expect(reconcileGuard.pendingApproval == nil)
    }

    @Test("StopRecordingApprovalGuard invalidates and rejects on recordingEpoch drift")
    func invalidatesOnRecordingEpochDrift() {
        let initial = StopRecordingGuardSnapshot(
            isConfirmedRecording: true,
            connectionGeneration: 4,
            recordingEpoch: 10,
            activeTakeID: nil
        )
        let nextEpoch = StopRecordingGuardSnapshot(
            isConfirmedRecording: true,
            connectionGeneration: 4,
            recordingEpoch: 11,
            activeTakeID: nil
        )

        var approvalGuard = StopRecordingApprovalGuard()
        let armed1 = approvalGuard.arm(snapshot: initial)
        #expect(armed1)
        let staleApproved = approvalGuard.consumeIfValid(against: nextEpoch)
        #expect(staleApproved == nil)
        #expect(!approvalGuard.isPresented)

        let armed2 = approvalGuard.arm(snapshot: initial)
        #expect(armed2)
        let invalidated = approvalGuard.reconcile(with: nextEpoch)
        #expect(invalidated)
        #expect(!approvalGuard.isPresented)
    }

    @Test("StopRecordingApprovalGuard invalidates and rejects on activeTakeID drift")
    func invalidatesOnTakeIDDrift() {
        let takeA = UUID()
        let takeB = UUID()
        let initial = StopRecordingGuardSnapshot(
            isConfirmedRecording: true,
            connectionGeneration: 4,
            recordingEpoch: 10,
            activeTakeID: takeA
        )
        let differentTake = StopRecordingGuardSnapshot(
            isConfirmedRecording: true,
            connectionGeneration: 4,
            recordingEpoch: 10,
            activeTakeID: takeB
        )
        let clearedTake = StopRecordingGuardSnapshot(
            isConfirmedRecording: true,
            connectionGeneration: 4,
            recordingEpoch: 10,
            activeTakeID: nil
        )

        var approvalGuard = StopRecordingApprovalGuard()
        let armed1 = approvalGuard.arm(snapshot: initial)
        #expect(armed1)
        let rejected = approvalGuard.consumeIfValid(against: differentTake)
        #expect(rejected == nil)

        let armed2 = approvalGuard.arm(snapshot: initial)
        #expect(armed2)
        let invalidated = approvalGuard.reconcile(with: clearedTake)
        #expect(invalidated)
        #expect(!approvalGuard.isPresented)
    }

    @Test("StopRecordingApprovalGuard invalidates when recording leaves confirmed state and supports cancel")
    func invalidatesWhenRecordingStopsAndSupportsCancel() {
        let initial = StopRecordingGuardSnapshot(
            isConfirmedRecording: true,
            connectionGeneration: 1,
            recordingEpoch: 1,
            activeTakeID: nil
        )
        let stopped = StopRecordingGuardSnapshot(
            isConfirmedRecording: false,
            connectionGeneration: 1,
            recordingEpoch: 1,
            activeTakeID: nil
        )

        var approvalGuard = StopRecordingApprovalGuard()
        let armed1 = approvalGuard.arm(snapshot: initial)
        #expect(armed1)
        let invalidated = approvalGuard.reconcile(with: stopped)
        #expect(invalidated)
        #expect(!approvalGuard.isPresented)

        let armed2 = approvalGuard.arm(snapshot: initial)
        #expect(armed2)
        // Unchanged snapshot does not invalidate.
        let unchangedInvalidated = approvalGuard.reconcile(with: initial)
        #expect(!unchangedInvalidated)
        #expect(approvalGuard.isPresented)

        approvalGuard.cancel()
        #expect(!approvalGuard.isPresented)
        let afterCancel = approvalGuard.consumeIfValid(against: initial)
        #expect(afterCancel == nil)
    }

    @Test("StopAllDialogFormatter formats singular/plural copy and lists skipped cameras with reasons (S4)")
    func stopAllDialogFormatterIncludesTargetsAndSkippedExclusions() {
        // Nil plan
        #expect(StopAllDialogFormatter.title(for: nil) == "Stop recording on 0 cameras?")
        #expect(StopAllDialogFormatter.confirmButtonTitle(for: nil) == "Stop 0 Cameras")
        #expect(StopAllDialogFormatter.message(for: nil) == "")

        // Singular target, no exclusions
        #expect(StopAllDialogFormatter.title(targetCount: 1) == "Stop recording on 1 camera?")
        #expect(StopAllDialogFormatter.confirmButtonTitle(targetCount: 1) == "Stop 1 Camera")
        #expect(
            StopAllDialogFormatter.message(targetNames: ["Pocket 4 Pro"], exclusions: [])
                == "Will stop: Pocket 4 Pro."
        )

        // Multiple targets + skipped cameras with reasons (S4 parity across Controls & Woodstock)
        let skippedOffline = GroupExclusion(id: UUID(), nickname: "Osmo Nano", reason: "offline")
        let skippedUnknown = GroupExclusion(id: UUID(), nickname: "iPhone Wide", reason: "recording state unknown")
        #expect(StopAllDialogFormatter.title(targetCount: 2) == "Stop recording on 2 cameras?")
        #expect(StopAllDialogFormatter.confirmButtonTitle(targetCount: 2) == "Stop 2 Cameras")
        #expect(
            StopAllDialogFormatter.message(
                targetNames: ["Pocket 4 Pro", "Action 6"],
                exclusions: [skippedOffline, skippedUnknown]
            ) == "Will stop: Pocket 4 Pro, Action 6. Skipped: Osmo Nano (offline); iPhone Wide (recording state unknown)."
        )
    }
}
