import StageCamKit
import SwiftUI
import UIKit

@main
struct StageCamApp: App {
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
            #if DEBUG
            StageCamSceneShellView(
                activeRole: activeRole,
                roleOverride: roleOverride,
                controllerStore: controllerStore,
                cameraNodeHost: cameraNodeHost,
                demoScene: demoScene,
                demoPopulate: demoPopulate,
                onRoleOverrideChanged: { applyRoleOverride($0) },
                onEnsureControllerStore: { ensureControllerStore() },
                onEnsureCameraNodeHost: { ensureCameraNodeHost() }
            )
            #else
            StageCamSceneShellView(
                activeRole: activeRole,
                roleOverride: roleOverride,
                controllerStore: controllerStore,
                cameraNodeHost: cameraNodeHost,
                onRoleOverrideChanged: { applyRoleOverride($0) },
                onEnsureControllerStore: { ensureControllerStore() },
                onEnsureCameraNodeHost: { ensureCameraNodeHost() }
            )
            #endif
        }
        .commands {
            StageCamCommands()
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

/// Per-scene root shell owning an isolated `StageCamCommandRouter` and `UIWindow` anchor so
/// multi-window iPadOS Stage Manager / Split View scenes route keyboard shortcuts, focus checks,
/// and Stop All confirmation presenters strictly to the keyboard-focused window.
private struct StageCamSceneShellView: View {
    let activeRole: DeviceRole
    let roleOverride: DeviceRoleOverride
    let controllerStore: StageControllerStore?
    let cameraNodeHost: PhoneCameraNodeHost?
    #if DEBUG
    let demoScene: ScreenshotDemoScene?
    let demoPopulate: (@MainActor () async -> Void)?
    #endif
    let onRoleOverrideChanged: (DeviceRoleOverride) -> Void
    let onEnsureControllerStore: () -> Void
    let onEnsureCameraNodeHost: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var commandRouter = StageCamCommandRouter()
    @State private var windowRef = WeakWindowBox()

    var body: some View {
        Group {
            switch activeRole {
            case .controller:
                if let store = controllerStore {
                    let keepAwake = scenePhase == .active && store.shouldKeepScreenAwake
                    #if DEBUG
                    ControllerView(
                        store: store,
                        commandRouter: commandRouter,
                        roleOverride: roleOverride,
                        onRoleOverrideChanged: onRoleOverrideChanged,
                        initiallyPresentPreferences: demoScene == .preferences,
                        initiallyPresentWoodstock: demoScene == .woodstock,
                        demoMode: demoScene != nil
                    )
                    .task {
                        await demoPopulate?()
                    }
                    .onAppear {
                        UIApplication.shared.isIdleTimerDisabled = keepAwake
                    }
                    .onChange(of: keepAwake) { _, next in
                        UIApplication.shared.isIdleTimerDisabled = next
                    }
                    #else
                    ControllerView(
                        store: store,
                        commandRouter: commandRouter,
                        roleOverride: roleOverride,
                        onRoleOverrideChanged: onRoleOverrideChanged
                    )
                    .onAppear {
                        UIApplication.shared.isIdleTimerDisabled = keepAwake
                    }
                    .onChange(of: keepAwake) { _, next in
                        UIApplication.shared.isIdleTimerDisabled = next
                    }
                    #endif
                } else {
                    Color.black.ignoresSafeArea()
                        .onAppear { onEnsureControllerStore() }
                }

            case .camera:
                if let host = cameraNodeHost {
                    let keepAwake = scenePhase == .active
                    PhoneCameraView(
                        recorder: host.recorder,
                        server: host.server,
                        roleOverride: roleOverride,
                        onRoleOverrideChanged: onRoleOverrideChanged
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
                        .onAppear { onEnsureCameraNodeHost() }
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
        .focusedSceneValue(\.stageCamControllerStore, controllerStore)
        .onAppear {
            commandRouter.isControllerActive = (activeRole == .controller)
            let box = windowRef
            commandRouter.modalPresentationProbe = { workspace in
                Self.hasCoveringPresentation(in: box.window, for: workspace)
            }
        }
        .onChange(of: activeRole) { _, nextRole in
            commandRouter.isControllerActive = (nextRole == .controller)
            commandRouter.clearTextFieldEditing()
            switch nextRole {
            case .controller:
                cameraNodeHost?.stopIfIdle()
                onEnsureControllerStore()
            case .camera:
                onEnsureCameraNodeHost()
                Task { await cameraNodeHost?.startIfNeeded() }
            }
        }
        .onChange(of: scenePhase) { _, nextPhase in
            if nextPhase == .active {
                commandRouter.reconcileTextFieldEditing(
                    activeID: Self.activeFirstResponderTextInputID(in: windowRef.window)
                )
            }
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
