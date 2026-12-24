import StageCamKit
import SwiftUI

/// Unified single-camera Stop confirmation dialog modifier enforcing exact
/// `connectionGeneration`, `recordingEpoch`, optional `activeTakeID`, and recording-phase
/// revalidation across DJI and Phone camera cards.
struct StopRecordingDialogModifier: ViewModifier {
    let cameraName: String
    @Binding var approvalGuard: StopRecordingApprovalGuard
    let currentSnapshot: StopRecordingGuardSnapshot
    let liveSnapshot: () -> StopRecordingGuardSnapshot
    let onConfirm: (StopRecordingApproval) -> Void

    private var isPresentedBinding: Binding<Bool> {
        Binding(
            get: { approvalGuard.isPresented },
            set: { presented in
                if !presented {
                    approvalGuard.cancel()
                }
            }
        )
    }

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                "Stop recording on \(cameraName)?",
                isPresented: isPresentedBinding,
                titleVisibility: .visible
            ) {
                Button("Stop Recording", role: .destructive) {
                    // Validate synchronously against live session state before dismissal clears the guard.
                    guard let approved = approvalGuard.consumeIfValid(against: liveSnapshot()) else {
                        return
                    }
                    onConfirm(approved)
                }
                Button("Keep Recording", role: .cancel) {
                    approvalGuard.cancel()
                }
            }
            .onChange(of: currentSnapshot) { _, next in
                _ = approvalGuard.reconcile(with: next)
            }
    }
}

/// Unified Stop All confirmation dialog shared by Controls (`ControllerView`) and Woodstock
/// (`WoodstockMosaicView`) so both views display target cameras AND skipped cameras with reasons
/// identically (`S4`).
struct StopAllDialog: ViewModifier {
    let store: StageControllerStore
    let presenter: StopAllDialogPresenter
    var isSuppressed: Bool = false
    var onDismissed: (() -> Void)? = nil

    private var isPresentedBinding: Binding<Bool> {
        Binding(
            get: { !isSuppressed && store.shouldPresentStopAllDialog(for: presenter) },
            set: { presented in
                if !presented && !isSuppressed && store.shouldPresentStopAllDialog(for: presenter) {
                    store.cancelStopAll(for: presenter)
                }
            }
        )
    }

    func body(content: Content) -> some View {
        let plan = store.pendingStopAllPlan
        content
            .confirmationDialog(
                StopAllDialogFormatter.title(for: plan),
                isPresented: isPresentedBinding,
                titleVisibility: .visible
            ) {
                Button(StopAllDialogFormatter.confirmButtonTitle(for: plan), role: .destructive) {
                    // Capture synchronously before SwiftUI dismisses the dialog and clears `pendingStopAllPlan`.
                    let approvedPlan = store.pendingStopAllPlan
                    Task { await store.confirmStopAll(approvedPlan) }
                    onDismissed?()
                }
                Button("Keep Recording", role: .cancel) {
                    store.cancelStopAll(for: presenter)
                    onDismissed?()
                }
            } message: {
                Text(StopAllDialogFormatter.message(for: plan))
            }
    }
}

extension View {
    func stopRecordingDialog(
        cameraName: String,
        approvalGuard: Binding<StopRecordingApprovalGuard>,
        currentSnapshot: StopRecordingGuardSnapshot,
        liveSnapshot: @escaping () -> StopRecordingGuardSnapshot,
        onConfirm: @escaping (StopRecordingApproval) -> Void
    ) -> some View {
        modifier(
            StopRecordingDialogModifier(
                cameraName: cameraName,
                approvalGuard: approvalGuard,
                currentSnapshot: currentSnapshot,
                liveSnapshot: liveSnapshot,
                onConfirm: onConfirm
            )
        )
    }

    func stopAllDialog(
        store: StageControllerStore,
        presenter: StopAllDialogPresenter,
        isSuppressed: Bool = false,
        onDismissed: (() -> Void)? = nil
    ) -> some View {
        modifier(
            StopAllDialog(
                store: store,
                presenter: presenter,
                isSuppressed: isSuppressed,
                onDismissed: onDismissed
            )
        )
    }
}
