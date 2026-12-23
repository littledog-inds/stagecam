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
    private let demoPopulate: (@MainActor () async -> Void)?
    #endif

    init() {
        let isPadDevice = UIDevice.current.userInterfaceIdiom == .pad
        let savedOverride = DeviceRoleOverrideStore.load()

        let runningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        self.isRunningHostedUnitTests = runningTests
        if runningTests {
            #if DEBUG
            self.demoScene = nil
            self.demoPopulate = nil
            #endif
            return
        }

        #if DEBUG
        if let scene = ScreenshotDemoScene.fromProcessArguments() {
            let (demoStore, populate) = ScreenshotDemoBootstrap.makeStore(scene: scene)
            self.demoScene = scene
            self.demoPopulate = populate
            coordinator.configureDemo(store: demoStore, roleOverride: savedOverride)
            return
        }
        self.demoScene = nil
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
                    demoPopulate: demoPopulate
                )
                #else
                StageCamSceneRoot(coordinator: coordinator)
                #endif
            }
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

private struct StageCamSceneRoot: View {
    @Environment(\.scenePhase) private var scenePhase
    let coordinator: StageCamSessionCoordinator
    #if DEBUG
    let demoScene: ScreenshotDemoScene?
    let demoPopulate: (@MainActor () async -> Void)?
    #endif
    @State private var sceneID = UUID()

    private var activeRole: DeviceRole {
        #if DEBUG
        if demoScene != nil { return .controller }
        #endif
        return coordinator.roleOverride.resolve(isPad: coordinator.isPad)
    }

    private var isPrimaryScene: Bool {
        coordinator.isPrimaryOrUnclaimed(sceneID)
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
        Group {
            switch activeRole {
            case .controller:
                if let store = coordinator.controllerStore {
                    let keepAwake = scenePhase == .active && store.shouldKeepScreenAwake
                    #if DEBUG
                    ControllerView(
                        store: store,
                        roleOverride: coordinator.roleOverride,
                        onRoleOverrideChanged: { coordinator.applyRoleOverride($0) },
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
                        roleOverride: coordinator.roleOverride,
                        onRoleOverrideChanged: { coordinator.applyRoleOverride($0) }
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
                        .onAppear { coordinator.ensureControllerStore() }
                }

            case .camera:
                if let host = coordinator.cameraNodeHost {
                    let keepAwake = scenePhase == .active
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
                    .onAppear {
                        UIApplication.shared.isIdleTimerDisabled = keepAwake
                    }
                    .onChange(of: keepAwake) { _, next in
                        UIApplication.shared.isIdleTimerDisabled = next
                    }
                } else {
                    Color.black.ignoresSafeArea()
                        .onAppear { coordinator.ensureCameraNodeHost() }
                }
            }
        }
        .onChange(of: activeRole) { _, nextRole in
            coordinator.handleActiveRoleChange(nextRole)
        }
        .onChange(of: scenePhase) { _, nextPhase in
            coordinator.controllerStore?.setAppInBackground(nextPhase == .background)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            coordinator.handleMemoryWarning()
        }
    }

    private var secondaryWindowNotice: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 14) {
                Image(systemName: "rectangle.on.rectangle.slash")
                    .font(.system(size: 40, weight: .semibold))
                    .foregroundStyle(.orange)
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
