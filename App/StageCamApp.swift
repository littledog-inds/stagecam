import Observation
import StageCamKit
import SwiftUI
import UIKit

@main
struct StageCamApp: App {
    private let coordinator = StageCamSessionCoordinator.shared
    private let isRunningHostedUnitTests: Bool
    #if DEBUG
    private let demoScene: ScreenshotDemoScene?
    private let qaConfiguration: UIQAConfiguration?
    private let demoPopulate: (@MainActor () async -> Void)?
    #endif

    init() {
        let isPadDevice = UIDevice.current.userInterfaceIdiom == .pad
        let savedOverride = DeviceRoleOverrideStore.load()

        #if DEBUG
        if let qaConfig = UIQAConfiguration.fromProcessArguments() {
            let (qaStore, populate) = UIQABootstrap.makeStore(configuration: qaConfig)
            self.isRunningHostedUnitTests = false
            self.demoScene = nil
            self.qaConfiguration = qaConfig
            self.demoPopulate = populate
            coordinator.configureDemo(store: qaStore, roleOverride: .controller)
            return
        }
        #endif

        let runningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        self.isRunningHostedUnitTests = runningTests
        if runningTests {
            #if DEBUG
            self.demoScene = nil
            self.qaConfiguration = nil
            self.demoPopulate = nil
            #endif
            return
        }

        #if DEBUG
        if let scene = ScreenshotDemoScene.fromProcessArguments() {
            let (demoStore, populate) = ScreenshotDemoBootstrap.makeStore(scene: scene)
            self.demoScene = scene
            self.qaConfiguration = nil
            self.demoPopulate = populate
            coordinator.configureDemo(store: demoStore, roleOverride: savedOverride)
            return
        }
        self.demoScene = nil
        self.qaConfiguration = nil
        self.demoPopulate = nil
        #endif

        StageCamMetricKitSubscriber.shared.start()
        coordinator.configureIfNeeded(isPad: isPadDevice, savedOverride: savedOverride)
    }

    var body: some Scene {
        WindowGroup {
            if isRunningHostedUnitTests {
                Color.black.ignoresSafeArea()
            } else {
                #if DEBUG
                StageCamSceneRoot(
                    coordinator: coordinator,
                    demoScene: demoScene,
                    qaConfiguration: qaConfiguration,
                    demoPopulate: demoPopulate
                )
                #else
                StageCamSceneRoot(coordinator: coordinator)
                #endif
            }
        }
        .commands {
            StageCamCommands()
        }
    }
}

/// Guards a single process-wide `StageControllerStore` / `PhoneCameraNodeHost` lifecycle and
/// primary window-scene ownership so duplicate scenes never spawn competing Bonjour/UDP/BLE
/// listeners or `AVCaptureSession` instances.
@MainActor
@Observable
private final class StageCamSessionCoordinator {
    static let shared = StageCamSessionCoordinator()

    var roleOverride: DeviceRoleOverride = .auto
    var controllerStore: StageControllerStore?
    var cameraNodeHost: PhoneCameraNodeHost?
    private(set) var primarySceneID: UUID?
    private var activeSceneOrder: [UUID] = []
    private var configured = false

    private init() {}

    var isPad: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    func configureIfNeeded(isPad: Bool, savedOverride: DeviceRoleOverride) {
        guard !configured else { return }
        configured = true
        roleOverride = savedOverride
        let resolved = savedOverride.resolve(isPad: isPad)
        if resolved == .controller {
            ensureControllerStore()
        } else {
            ensureCameraNodeHost()
        }
    }

    #if DEBUG
    func configureDemo(store: StageControllerStore, roleOverride: DeviceRoleOverride) {
        configured = true
        self.roleOverride = roleOverride
        self.controllerStore = store
        self.cameraNodeHost = nil
    }
    #endif

    func isPrimaryOrUnclaimed(_ sceneID: UUID) -> Bool {
        primarySceneID == nil || primarySceneID == sceneID
    }

    func registerScene(_ sceneID: UUID) {
        if !activeSceneOrder.contains(sceneID) {
            activeSceneOrder.append(sceneID)
        }
        if primarySceneID == nil {
            primarySceneID = sceneID
        }
    }

    func unregisterScene(_ sceneID: UUID) {
        activeSceneOrder.removeAll { $0 == sceneID }
        if primarySceneID == sceneID {
            primarySceneID = activeSceneOrder.first
        }
    }

    func applyRoleOverride(_ next: DeviceRoleOverride) {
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

    func handleActiveRoleChange(_ nextRole: DeviceRole) {
        switch nextRole {
        case .controller:
            cameraNodeHost?.stopIfIdle()
            ensureControllerStore()
        case .camera:
            // Suspend optional controller preview demand cleanly before activating local capture
            // so controller video decoding does not compete with Camera Node AVCaptureSession.
            controllerStore?.suspendControllerPreviewsForRoleSwitch()
            ensureCameraNodeHost()
            Task { await cameraNodeHost?.startIfNeeded() }
        }
    }

    func handleMemoryWarning() {
        _ = controllerStore?.handleMemoryWarning()
        cameraNodeHost?.handleMemoryWarning()
    }

    func ensureControllerStore() {
        if controllerStore == nil {
            let store = StageControllerStore(transport: DJIAppleStationTransport())
            if store.showKitLoadError == nil, store.kit.preferences.deviceRoleOverride != roleOverride {
                _ = store.updatePreferences { $0.deviceRoleOverride = roleOverride }
            }
            controllerStore = store
        }
    }

    func ensureCameraNodeHost() {
        if cameraNodeHost == nil {
            cameraNodeHost = PhoneCameraNodeHost()
        }
    }
}

/// Per-scene root shell owning an isolated `StageCamCommandRouter` and `UIWindow` anchor so
/// multi-window iPadOS Stage Manager / Split View scenes route keyboard shortcuts, focus checks,
/// and Stop All confirmation presenters strictly to the primary focused window.
private struct StageCamSceneRoot: View {
    @Environment(\.scenePhase) private var scenePhase
    let coordinator: StageCamSessionCoordinator
    #if DEBUG
    let demoScene: ScreenshotDemoScene?
    let qaConfiguration: UIQAConfiguration?
    let demoPopulate: (@MainActor () async -> Void)?
    #endif
    @State private var sceneID = UUID()
    @State private var commandRouter = StageCamCommandRouter()
    @State private var windowRef = WeakWindowBox()
    @State private var screenWake = ScreenWakeController(log: { message, severity in
        SessionLogStore.shared.append("system", message, severity: severity)
    })

    private var activeRole: DeviceRole {
        #if DEBUG
        if demoScene != nil || qaConfiguration != nil { return .controller }
        #endif
        return coordinator.roleOverride.resolve(isPad: coordinator.isPad)
    }

    private var isPrimaryScene: Bool {
        coordinator.isPrimaryOrUnclaimed(sceneID)
    }

    private var desiredWakeReason: String? {
        switch activeRole {
        case .controller:
            return coordinator.controllerStore?.screenWakeReason
        case .camera:
            return coordinator.cameraNodeHost != nil ? "camera-node" : nil
        }
    }

    private var desiredKeepScreenAwake: Bool {
        desiredWakeReason != nil
    }

    var body: some View {
        Group {
            if isPrimaryScene {
                primaryContent
            } else {
                secondaryWindowNotice
            }
        }
        .onAppear {
            coordinator.registerScene(sceneID)
        }
        .onDisappear {
            coordinator.unregisterScene(sceneID)
        }
    }

    @ViewBuilder
    private var primaryContent: some View {
        let wantAwake = desiredKeepScreenAwake
        let wakeReason = desiredWakeReason
        let wakeWatchdogActive = wantAwake && scenePhase == .active
        Group {
            switch activeRole {
            case .controller:
                if let store = coordinator.controllerStore {
                    #if DEBUG
                    ControllerView(
                        store: store,
                        commandRouter: commandRouter,
                        roleOverride: coordinator.roleOverride,
                        onRoleOverrideChanged: { coordinator.applyRoleOverride($0) },
                        initiallyPresentPreferences: demoScene == .preferences || qaConfiguration?.scenario == .preferences,
                        initiallyPresentWoodstock: demoScene == .woodstock || qaConfiguration?.scenario == .woodstock,
                        demoMode: demoScene != nil || qaConfiguration != nil
                    )
                    .task {
                        await demoPopulate?()
                    }
                    .modifier(ControllerAccessibilityAnnouncementObserver(store: store))
                    #else
                    ControllerView(
                        store: store,
                        commandRouter: commandRouter,
                        roleOverride: coordinator.roleOverride,
                        onRoleOverrideChanged: { coordinator.applyRoleOverride($0) }
                    )
                    .modifier(ControllerAccessibilityAnnouncementObserver(store: store))
                    #endif
                } else {
                    Color.black.ignoresSafeArea()
                        .onAppear { coordinator.ensureControllerStore() }
                }

            case .camera:
                if let host = coordinator.cameraNodeHost {
                    PhoneCameraView(
                        recorder: host.recorder,
                        server: host.server,
                        roleOverride: coordinator.roleOverride,
                        onRoleOverrideChanged: { coordinator.applyRoleOverride($0) }
                    )
                    .task {
                        await host.startIfNeeded()
                    }
                    .onChange(of: scenePhase) { _, nextPhase in
                        if nextPhase == .active {
                            Task { await host.ensureActiveAfterForeground() }
                        }
                    }
                } else {
                    Color.black.ignoresSafeArea()
                        .onAppear { coordinator.ensureCameraNodeHost() }
                }
            }
        }
        .background(
            SceneWindowAnchor { window in
                windowRef.window = window
            }
            .allowsHitTesting(false)
        )
        .focusedSceneValue(\.stageCamCommandRouter, commandRouter)
        .focusedSceneValue(\.stageCamControllerStore, coordinator.controllerStore)
        .onAppear {
            commandRouter.isControllerActive = (activeRole == .controller)
            let box = windowRef
            commandRouter.modalPresentationProbe = { workspace in
                Self.hasCoveringPresentation(in: box.window, for: workspace)
            }
            screenWake.update(
                shouldKeepAwake: wantAwake,
                sceneActive: scenePhase == .active,
                reason: wakeReason
            )
        }
        .onDisappear {
            screenWake.retire()
        }
        .onChange(of: wantAwake) { _, nextAwake in
            screenWake.update(
                shouldKeepAwake: nextAwake,
                sceneActive: scenePhase == .active,
                reason: desiredWakeReason
            )
        }
        .onChange(of: wakeReason) { _, nextReason in
            screenWake.update(
                shouldKeepAwake: nextReason != nil,
                sceneActive: scenePhase == .active,
                reason: nextReason
            )
        }
        .onChange(of: activeRole) { _, nextRole in
            commandRouter.isControllerActive = (nextRole == .controller)
            commandRouter.clearTextFieldEditing()
            coordinator.handleActiveRoleChange(nextRole)
            screenWake.update(
                shouldKeepAwake: desiredKeepScreenAwake,
                sceneActive: scenePhase == .active,
                reason: desiredWakeReason
            )
        }
        .onChange(of: scenePhase) { _, nextPhase in
            coordinator.controllerStore?.setAppInBackground(nextPhase == .background)
            screenWake.update(
                shouldKeepAwake: desiredKeepScreenAwake,
                sceneActive: nextPhase == .active,
                reason: desiredWakeReason
            )
            if nextPhase == .active {
                commandRouter.reconcileTextFieldEditing(
                    activeID: Self.activeFirstResponderTextInputID(in: windowRef.window)
                )
            }
        }
        .task(id: wakeWatchdogActive) {
            guard wakeWatchdogActive else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { break }
                screenWake.verifyWhileActive()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            screenWake.reassertIfNeededForForegroundActivation()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScene.didActivateNotification)) { _ in
            screenWake.reassertIfNeededForForegroundActivation()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            screenWake.handleWillResignActive()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            coordinator.handleMemoryWarning()
        }
        .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)) { note in
            if belongsToThisScene(note) {
                commandRouter.beginTextFieldEditing(id: Self.textInputIdentifier(from: note))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidEndEditingNotification)) { note in
            if belongsToThisScene(note) {
                commandRouter.endTextFieldEditing(id: Self.textInputIdentifier(from: note))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidBeginEditingNotification)) { note in
            if belongsToThisScene(note) {
                commandRouter.beginTextFieldEditing(id: Self.textInputIdentifier(from: note))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidEndEditingNotification)) { note in
            if belongsToThisScene(note) {
                commandRouter.endTextFieldEditing(id: Self.textInputIdentifier(from: note))
            }
        }
    }

    private var secondaryWindowNotice: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 14) {
                Image(systemName: "rectangle.on.rectangle.slash")
                    .font(.largeTitle.weight(.semibold))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text("StageCam Active in Another Window")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                Text("Return to the primary StageCam window to control cameras and recordings. Duplicate network listeners and capture sessions are disabled to protect active takes.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            .padding(24)
        }
        .preferredColorScheme(.dark)
    }

    private func belongsToThisScene(_ notification: Notification) -> Bool {
        guard let sceneWindow = windowRef.window else { return true }
        guard let view = notification.object as? UIView, let responderWindow = view.window else {
            return true
        }
        return responderWindow.windowScene === sceneWindow.windowScene
    }

    private static func textInputIdentifier(from notification: Notification) -> String {
        if let object = notification.object as AnyObject? {
            return String(describing: ObjectIdentifier(object))
        }
        return "anonymous-text-input"
    }

    @MainActor
    private static func activeFirstResponderTextInputID(in sceneWindow: UIWindow?) -> String? {
        let windows: [UIWindow]
        if let scene = sceneWindow?.windowScene {
            windows = scene.windows
        } else if let sceneWindow {
            windows = [sceneWindow]
        } else {
            return nil
        }
        for window in windows {
            if let responder = findFirstResponder(in: window),
               responder is UITextField || responder is UITextView || responder is UITextInput {
                return String(describing: ObjectIdentifier(responder))
            }
        }
        return nil
    }

    @MainActor
    private static func findFirstResponder(in view: UIView) -> UIResponder? {
        if view.isFirstResponder {
            return view
        }
        for subview in view.subviews {
            if let match = findFirstResponder(in: subview) {
                return match
            }
        }
        return nil
    }

    /// Detects any modal sheet, full-screen cover, or alert stacked above this scene's active
    /// console surface (such as Woodstock's own Activity Log full-screen cover) so hardware
    /// shortcuts never act behind a covering screen.
    @MainActor
    private static func hasCoveringPresentation(
        in sceneWindow: UIWindow?,
        for workspace: StageCamWorkspaceMode
    ) -> Bool {
        guard let root = sceneWindow?.rootViewController else { return false }
        let expectedDepth = workspace == .woodstock ? 1 : 0
        var depth = 0
        var current = root.presentedViewController
        while let presented = current {
            if !presented.isBeingDismissed {
                depth += 1
            }
            current = presented.presentedViewController
        }
        return depth > expectedDepth
    }
}

@MainActor
private final class WeakWindowBox {
    weak var window: UIWindow?
}

private struct SceneWindowAnchor: UIViewRepresentable {
    let onWindowChange: @MainActor (UIWindow?) -> Void

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isHidden = true
        view.isUserInteractionEnabled = false
        view.onWindowChange = onWindowChange
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        uiView.onWindowChange = onWindowChange
        onWindowChange(uiView.window)
    }

    final class AnchorView: UIView {
        var onWindowChange: (@MainActor (UIWindow?) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(window)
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

    func handleMemoryWarning() {
        recorder.handleMemoryWarning()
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
        let sessions = store.roster.controlsSessions
        let recordingIDs = Set(
            sessions.compactMap { $0.presentation.rosterStatus.recordingPhase.isConfirmedRecording ? $0.cameraID : nil }
        )
        let confirmedStoppedIDs = Set(
            sessions.compactMap {
                let status = $0.presentation.rosterStatus
                return (status.isConnected && status.recordingPhase.isConfirmedStopped) ? $0.cameraID : nil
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
