import StageCamKit
import SwiftUI
import UIKit

@main
struct StageCamApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var roleOverride: DeviceRoleOverride
    @State private var controllerStore: StageControllerStore?
    @State private var cameraNodeHost: PhoneCameraNodeHost?
    private let isRunningHostedUnitTests: Bool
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

        let runningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        self.isRunningHostedUnitTests = runningTests
        if runningTests {
            #if DEBUG
            self.demoScene = nil
            self.demoPopulate = nil
            #endif
            _controllerStore = State(initialValue: nil)
            _cameraNodeHost = State(initialValue: nil)
            return
        }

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

        StageCamMetricKitSubscriber.shared.start()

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
            if isRunningHostedUnitTests {
                Color.black.ignoresSafeArea()
            } else {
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
