import StageCamKit
import SwiftUI
import UIKit

@main
struct StageCamApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var roleOverride: DeviceRoleOverride
    @State private var controllerStore: StageControllerStore?
    @State private var cameraNodeHost: PhoneCameraNodeHost?
    #if DEBUG
    private let demoScene: ScreenshotDemoScene?
    private let demoPopulate: (@MainActor () async -> Void)?
    #endif

    private var isPad: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    private var activeRole: DeviceRole {
        #if DEBUG
        if demoScene != nil { return .controller }
        #endif
        return roleOverride.resolve(isPad: isPad)
    }

    init() {
        let isPadDevice = UIDevice.current.userInterfaceIdiom == .pad
        let savedOverride = DeviceRoleOverrideStore.load()
        _roleOverride = State(initialValue: savedOverride)

        #if DEBUG
        if let scene = ScreenshotDemoScene.fromProcessArguments() {
            let (demoStore, populate) = ScreenshotDemoBootstrap.makeStore(scene: scene)
            self.demoScene = scene
            self.demoPopulate = populate
            _controllerStore = State(initialValue: demoStore)
            _cameraNodeHost = State(initialValue: nil)
            return
        }
        self.demoScene = nil
        self.demoPopulate = nil
        #endif

        let resolved = savedOverride.resolve(isPad: isPadDevice)
        if resolved == .controller {
            let store = StageControllerStore(transport: DJIAppleStationTransport())
            if store.showKitLoadError == nil, store.kit.preferences.deviceRoleOverride != savedOverride {
                _ = store.updatePreferences { $0.deviceRoleOverride = savedOverride }
            }
            _controllerStore = State(initialValue: store)
            _cameraNodeHost = State(initialValue: nil)
        } else {
            _controllerStore = State(initialValue: nil)
            _cameraNodeHost = State(initialValue: PhoneCameraNodeHost())
        }
    }

    var body: some Scene {
        WindowGroup {
            Group {
                switch activeRole {
                case .controller:
                    if let store = controllerStore {
                        let keepAwake = scenePhase == .active && store.shouldKeepScreenAwake
                        #if DEBUG
                        ControllerView(
                            store: store,
                            roleOverride: roleOverride,
                            onRoleOverrideChanged: { applyRoleOverride($0) },
                            initiallyPresentPreferences: demoScene == .preferences,
                            initiallyPresentWoodstock: demoScene == .woodstock,
                            demoMode: demoScene != nil
                        )
                        .task {
                            await demoPopulate?()
                        }
                        .modifier(ControllerAccessibilityAnnouncementObserver(store: store))
                        .onAppear {
                            UIApplication.shared.isIdleTimerDisabled = keepAwake
                        }
                        .onChange(of: keepAwake) { _, next in
                            UIApplication.shared.isIdleTimerDisabled = next
                        }
                        #else
                        ControllerView(
                            store: store,
                            roleOverride: roleOverride,
                            onRoleOverrideChanged: { applyRoleOverride($0) }
                        )
                        .modifier(ControllerAccessibilityAnnouncementObserver(store: store))
                        .onAppear {
                            UIApplication.shared.isIdleTimerDisabled = keepAwake
                        }
                        .onChange(of: keepAwake) { _, next in
                            UIApplication.shared.isIdleTimerDisabled = next
                        }
                        #endif
                    } else {
                        Color.black.ignoresSafeArea()
                            .onAppear { ensureControllerStore() }
                    }

                case .camera:
                    if let host = cameraNodeHost {
                        let keepAwake = scenePhase == .active
                        PhoneCameraView(
                            recorder: host.recorder,
                            server: host.server,
                            roleOverride: roleOverride,
                            onRoleOverrideChanged: { applyRoleOverride($0) }
                        )
                        .task {
                            await host.startIfNeeded()
                        }
                        .onChange(of: scenePhase) { _, nextPhase in
                            if nextPhase == .active {
                                Task { await host.ensureActiveAfterForeground() }
                            }
                        }
                        .onAppear {
                            UIApplication.shared.isIdleTimerDisabled = keepAwake
                        }
                        .onChange(of: keepAwake) { _, next in
                            UIApplication.shared.isIdleTimerDisabled = next
                        }
                    } else {
                        Color.black.ignoresSafeArea()
                            .onAppear { ensureCameraNodeHost() }
                    }
                }
            }
            .onChange(of: activeRole) { _, nextRole in
                switch nextRole {
                case .controller:
                    cameraNodeHost?.stopIfIdle()
                    ensureControllerStore()
                case .camera:
                    ensureCameraNodeHost()
                    Task { await cameraNodeHost?.startIfNeeded() }
                }
            }
        }
    }

    private func applyRoleOverride(_ next: DeviceRoleOverride) {
        if let host = cameraNodeHost, host.recorder.isRecordingOrTransitioning, next.resolve(isPad: isPad) != .camera {
            // Hard safety rule: never tear down Camera Node mode while a local recording is active or starting.
            return
        }
        DeviceRoleOverrideStore.save(next)
        roleOverride = next
        if let store = controllerStore, store.showKitLoadError == nil, store.kit.preferences.deviceRoleOverride != next {
            _ = store.updatePreferences { $0.deviceRoleOverride = next }
        }
    }

    private func ensureControllerStore() {
        if controllerStore == nil {
            let store = StageControllerStore(transport: DJIAppleStationTransport())
            if store.showKitLoadError == nil, store.kit.preferences.deviceRoleOverride != roleOverride {
                _ = store.updatePreferences { $0.deviceRoleOverride = roleOverride }
            }
            controllerStore = store
        }
    }

    private func ensureCameraNodeHost() {
        if cameraNodeHost == nil {
            cameraNodeHost = PhoneCameraNodeHost()
        }
    }
}

/// Owns the iPhone Camera Node's local `PhoneCameraRecorder` and LAN `PhoneCameraServer`
/// so SwiftUI view re-renders never drop an active recording or restart the TCP listener.
@MainActor
private final class PhoneCameraNodeHost {
    let recorder: PhoneCameraRecorder
    let server: PhoneCameraServer
    private var started = false
    private var activePrepareTask: Task<Void, Never>?

    init() {
        let rec = PhoneCameraRecorder()
        let srv = PhoneCameraServer(
            transport: PhoneCameraAppleServerTransport(),
            backend: rec,
            authTokenResultProvider: { [weak rec] in
                guard let rec else {
                    return .failure(SecretStoreError.osStatus(errSecAuthFailed))
                }
                return rec.loadPasscodeResult()
            }
        )
        rec.onPreviewFrame = { [weak srv] frame in
            srv?.broadcastPreviewFrame(frame)
        }
        rec.onStatusChanged = { [weak srv] status in
            srv?.broadcastStatus(status)
        }
        self.recorder = rec
        self.server = srv
    }

    func startIfNeeded() async {
        _ = server.ensureListening(
            preferredPort: PhoneCameraProtocol.defaultPort,
            serviceName: recorder.nodeDisplayName
        )
        await runCoalescedPreparation(foregroundRecovery: false)
    }

    func ensureActiveAfterForeground() async {
        _ = server.ensureListening(
            preferredPort: PhoneCameraProtocol.defaultPort,
            serviceName: recorder.nodeDisplayName
        )
        await runCoalescedPreparation(foregroundRecovery: true)
    }

    private func runCoalescedPreparation(foregroundRecovery: Bool) async {
        if let existing = activePrepareTask {
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.activePrepareTask = nil }
            if foregroundRecovery && self.recorder.isConfigured {
                await self.recorder.ensureCaptureHealthyOnForeground()
            } else if !self.started || !self.recorder.isConfigured {
                await self.recorder.prepareAndStartCapture()
            }
            self.started = self.recorder.isConfigured
        }
        activePrepareTask = task
        await task.value
    }

    func stopIfIdle() {
        guard !recorder.isRecordingOrTransitioning else { return }
        server.stop()
        recorder.stopCaptureIfIdle()
        started = false
    }
}

/// Observes `StageControllerStore` recording state transitions and critical safety alerts at the
/// app root so VoiceOver announces REC start/stop and critical failures without adding coupling
/// inside `ControllerView`.
private struct ControllerAccessibilityAnnouncementObserver: ViewModifier {
    let store: StageControllerStore
    @State private var seenCriticalAlertIDs: Set<UUID> = []
    @State private var recordingTracker = ControllerRecordingAnnouncementTracker()

    /// Tracks confirmed recording, confirmed-stopped, and configured camera IDs across BOTH DJI and
    /// iPhone/Android Camera Nodes so VoiceOver never falsely announces stopped after a disconnect,
    /// reconnect, or stale `.unknown` telemetry drop.
    private var recordingSnapshot: ControllerRecordingAnnouncementSnapshot {
        let sessions = store.allOrderedSessions
        let recordingIDs = Set(
            sessions.compactMap { $0.telemetry.recording.isConfirmedRecording ? $0.cameraID : nil }
        )
        let confirmedStoppedIDs = Set(
            sessions.compactMap {
                ($0.linkStatus.isConnected && $0.telemetry.recording.isConfirmedStopped) ? $0.cameraID : nil
            }
        )
        let configuredIDs = Set(sessions.map(\.cameraID))
        return ControllerRecordingAnnouncementSnapshot(
            recordingCameraIDs: recordingIDs,
            confirmedStoppedCameraIDs: confirmedStoppedIDs,
            configuredCameraIDs: configuredIDs
        )
    }

    private var currentCriticalAlerts: [ActivityNotification] {
        store.notifications.pinnedAlerts.filter { $0.severity == .critical }
    }

    private var groupCommandState: GroupCommandAnnouncementState {
        GroupCommandAnnouncementState(
            sequence: store.groupOutcomeSequence,
            summary: store.lastGroupSummary,
            succeeded: store.lastGroupOutcomeSucceeded
        )
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                seenCriticalAlertIDs = Set(currentCriticalAlerts.map(\.id))
                recordingTracker = ControllerRecordingAnnouncementTracker(initialSnapshot: recordingSnapshot)
            }
            .onChange(of: recordingSnapshot) { _, current in
                AccessibilityAnnouncer.announce(
                    recordingTracker.update(with: current)
                )
            }
            .onChange(of: currentCriticalAlerts.map(\.id)) { _, nextIDs in
                let combinedAnnouncement = AccessibilityAnnouncementFormatter.combinedNewlyAddedCriticalAlertAnnouncement(
                    previousIDs: seenCriticalAlertIDs,
                    currentAlerts: currentCriticalAlerts
                )
                seenCriticalAlertIDs = Set(nextIDs)
                AccessibilityAnnouncer.announce(combinedAnnouncement)
            }
            .onChange(of: groupCommandState) { previous, current in
                AccessibilityAnnouncer.announce(
                    AccessibilityAnnouncementFormatter.groupOutcomeTransition(
                        previous: previous,
                        current: current
                    )
                )
            }
    }
}
