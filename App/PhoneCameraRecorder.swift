@preconcurrency import AVFoundation
import CoreImage
import CoreMedia
import Foundation
import Network
import Observation
import StageCamKit
import UIKit

/// Live `AVCaptureSession` + fragmented `AVCaptureMovieFileOutput` recorder backing iPhone Camera
/// Node mode.
///
/// Hard safety guarantees:
/// - `movieFileOutput.movieFragmentInterval` is ALWAYS set to a short finite interval (default 2 s)
///   so a dead battery, thermal shutdown, or app kill preserves footage up to the last written moof.
/// - Disconnecting or restarting the LAN server NEVER stops an active recording.
/// - Physical lens switches and format changes are blocked while recording so AVFoundation never
///   interrupts an active take.
/// - Preview JPEG encoding runs on a low-priority utility queue with `alwaysDiscardsLateVideoFrames`
///   and automatically pauses at `.critical` thermal state without affecting recording.
@MainActor
@Observable
final class PhoneCameraRecorder: NSObject, PhoneCameraNodeBackend {
    static let nodeIDDefaultsKey = "com.littledoginds.stagecam.phoneNodeID"
    static let nodeNameDefaultsKey = "com.littledoginds.stagecam.phoneNodeName"
    static let fragmentIntervalDefaultsKey = "com.littledoginds.stagecam.phoneFragmentInterval"
    static let resolutionDefaultsKey = "com.littledoginds.stagecam.phoneResolution"
    static let frameRateDefaultsKey = "com.littledoginds.stagecam.phoneFrameRate"
    static let shareStorageDefaultsKey = "com.littledoginds.stagecam.phoneShareStorageTelemetry"
    static let passcodeKeychainAccount = "phone-node-local-passcode"
    /// Reserve at least 512 MB on-device so fragmented recording stops cleanly before iOS storage exhaustion.
    nonisolated static let minimumFreeDiskSpaceBytes: Int64 = 512 * 1024 * 1024
    static let recordingTransitionTimeoutSeconds: Double = 10.0

    @ObservationIgnored let captureSession = AVCaptureSession()

    private(set) var isConfigured = false
    private(set) var isSessionRunning = false
    private(set) var isRecording = false
    private(set) var isRecordingTransitionInFlight = false
    private(set) var isConfiguringCapture = false
    var isRecordingOrTransitioning: Bool { isRecording || isRecordingTransitionInFlight }
    private(set) var isAudioAvailable = true
    private(set) var isCaptureInterrupted = false
    private(set) var unexpectedRecordingAlert: String?
    private(set) var systemPressureBanner: String?
    private(set) var recordingElapsedSeconds: Int = 0
    private(set) var activeTakeID: UUID?
    private(set) var activeLens: PhoneCameraLens = .wide
    private(set) var availableLenses: [PhoneLensDescriptor] = []
    private(set) var resolution: PresetResolution = .p4K
    private(set) var frameRate: Int = 30
    private(set) var movieFragmentIntervalSeconds: Double
    private(set) var batteryPercent: Int?
    private(set) var isCharging: Bool?
    private(set) var storageFreeMB: Int?
    private(set) var storageTotalMB: Int?
    private(set) var recordRemainingSeconds: Int?
    private(set) var thermalState: PhoneThermalState = .current
    private(set) var timecode: String?
    private(set) var audioLeftDBFS: Double?
    private(set) var audioRightDBFS: Double?
    private(set) var isPreviewStreaming = false
    private(set) var localWiFiIP: String?
    private(set) var permissionError: String?
    private(set) var interruptionBanner: String?
    private(set) var lastError: String?
    private(set) var recentClipURLs: [URL] = []
    /// Explicit opt-in required under Apple's `85F4.1` DiskSpace rule before transmitting free/total
    /// storage capacity over the local network to a connected StageCam controller. Defaults to `false`.
    var shareStorageWithController: Bool {
        didSet {
            userDefaults.set(shareStorageWithController, forKey: Self.shareStorageDefaultsKey)
        }
    }
    var nodeDisplayName: String {
        didSet {
            let trimmed = nodeDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                userDefaults.set(trimmed, forKey: Self.nodeNameDefaultsKey)
            }
        }
    }

    let nodeID: UUID
    let modelName: String
    let osVersion: String

    @ObservationIgnored var onPreviewFrame: (@MainActor (PhonePreviewFrame) -> Void)?
    @ObservationIgnored var onStatusChanged: (@MainActor (PhoneCameraStatus) -> Void)?

    @ObservationIgnored private let sessionQueue = DispatchQueue(label: "com.littledoginds.stagecam.avcapture", qos: .userInitiated)
    @ObservationIgnored private let previewQueue = DispatchQueue(label: "com.littledoginds.stagecam.preview-encoder", qos: .utility)
    @ObservationIgnored private let networkMonitorQueue = DispatchQueue(label: "com.littledoginds.stagecam.network-path-monitor", qos: .utility)
    @ObservationIgnored private let movieOutput = AVCaptureMovieFileOutput()
    @ObservationIgnored private let previewOutput = AVCaptureVideoDataOutput()
    @ObservationIgnored private let previewBridge = PreviewEncoderBridge()
    @ObservationIgnored nonisolated(unsafe) private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var telemetryScheduler = PhoneNodeTelemetryScheduler()
    @ObservationIgnored private let secretStore: any SecretStore
    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let finalizationBackgroundGuard = RecordingFinalizationBackgroundGuard(
        onExpired: {
            SessionLogStore.shared.append(
                "phonecamera",
                "recording finalization background task expired; ended assertion cleanly without stopping capture",
                severity: .warning
            )
        }
    )
    @ObservationIgnored private var currentVideoInput: AVCaptureDeviceInput?
    @ObservationIgnored private var currentAudioInput: AVCaptureDeviceInput?
    @ObservationIgnored private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    @ObservationIgnored private weak var attachedPreviewLayer: AVCaptureVideoPreviewLayer?
    @ObservationIgnored nonisolated(unsafe) private var systemPressureObservation: NSKeyValueObservation?
    @ObservationIgnored private var discoveredDevices: [PhoneCameraLens: AVCaptureDevice] = [:]
    @ObservationIgnored private var sensorThermalState: PhoneThermalState = .nominal
    @ObservationIgnored private var recordingStartedAt: Date?
    @ObservationIgnored private var pendingTakeID: UUID?
    @ObservationIgnored private var pendingStartOutputURL: URL?
    @ObservationIgnored private var activeRecordingOutputURL: URL?
    @ObservationIgnored private var didRequestStopForActiveTake = false
    @ObservationIgnored private var requestedPreview: (enabled: Bool, maxFPS: Int, maxWidth: Int, jpegQuality: Double) = (false, 5, 640, 0.45)
    @ObservationIgnored private var startRecordingWaiter: CheckedContinuation<Result<Void, PhoneCameraBackendError>, Never>?
    @ObservationIgnored private var stopRecordingWaiter: CheckedContinuation<Result<Void, PhoneCameraBackendError>, Never>?
    @ObservationIgnored private var startTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var stopTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var telemetryTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var notificationTokens: [NSObjectProtocol] = []

    init(
        secretStore: any SecretStore = KeychainSecretStore(),
        userDefaults: UserDefaults = .standard
    ) {
        self.secretStore = secretStore
        self.userDefaults = userDefaults

        if let storedID = userDefaults.string(forKey: Self.nodeIDDefaultsKey),
           let parsed = UUID(uuidString: storedID)
        {
            self.nodeID = parsed
        } else {
            let fresh = UUID()
            userDefaults.set(fresh.uuidString, forKey: Self.nodeIDDefaultsKey)
            self.nodeID = fresh
        }

        let storedName = userDefaults.string(forKey: Self.nodeNameDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.nodeDisplayName = (storedName?.isEmpty == false) ? storedName! : UIDevice.current.name

        let savedFragment = userDefaults.double(forKey: Self.fragmentIntervalDefaultsKey)
        self.movieFragmentIntervalSeconds = savedFragment >= 1.0
            ? min(savedFragment, 30.0)
            : PhoneCameraProtocol.defaultFragmentIntervalSeconds
        if let savedResRaw = userDefaults.string(forKey: Self.resolutionDefaultsKey),
           let savedRes = PresetResolution(rawValue: savedResRaw)
        {
            self.resolution = savedRes
        }
        let savedFPS = userDefaults.integer(forKey: Self.frameRateDefaultsKey)
        if [24, 25, 30, 50, 60].contains(savedFPS) {
            self.frameRate = savedFPS
        }
        self.shareStorageWithController = userDefaults.bool(forKey: Self.shareStorageDefaultsKey)

        self.modelName = Self.hardwareModelDisplayName()
        self.osVersion = "iOS \(UIDevice.current.systemVersion)"

        super.init()

        UIDevice.current.isBatteryMonitoringEnabled = true
        previewBridge.onEncodedFrame = { [weak self] frame in
            Task { @MainActor [weak self] in
                self?.onPreviewFrame?(frame)
            }
        }
        observeSystemNotifications()
        refreshRecentClips()
        refreshSystemTelemetry(forceStorage: true, refreshNetworkIP: true)
    }

    deinit {
        pathMonitor?.cancel()
        systemPressureObservation?.invalidate()
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - Passcode (Keychain-only)

    /// Returns `.success(nil)` only when no passcode is stored, and `.failure(error)` when the
    /// Keychain itself fails so `PhoneCameraServer` fails closed instead of accepting any client.
    func loadPasscodeResult() -> Result<String?, any Error> {
        do {
            return .success(try secretStore.readSecret(account: Self.passcodeKeychainAccount))
        } catch {
            return .failure(error)
        }
    }

    func savePasscode(_ passcode: String) throws {
        let trimmed = passcode.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try secretStore.deleteSecret(account: Self.passcodeKeychainAccount)
        } else {
            try secretStore.writeSecret(trimmed, account: Self.passcodeKeychainAccount)
        }
    }

    func dismissRecordingAlert() {
        guard let existing = unexpectedRecordingAlert else { return }
        unexpectedRecordingAlert = nil
        if lastError == existing {
            lastError = nil
        }
        onStatusChanged?(currentStatus(serverPort: PhoneCameraProtocol.defaultPort))
    }

    func attachPreviewLayer(_ layer: AVCaptureVideoPreviewLayer) {
        attachedPreviewLayer = layer
        if let device = currentVideoInput?.device ?? discoveredDevices[activeLens] {
            rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer)
        }
        applyPreviewRotationIfNeeded()
    }

    /// Re-verifies camera permissions and restarts a stopped capture session when returning to
    /// foreground without ever disturbing an active recording.
    func ensureCaptureHealthyOnForeground() async {
        startNetworkPathMonitorIfNeeded()
        refreshSystemTelemetry(forceStorage: true, refreshNetworkIP: true)
        if !isConfigured {
            await prepareAndStartCapture()
            return
        }
        if !captureSession.isRunning {
            startCaptureSessionIfNeeded()
        }
    }

    enum EraseError: LocalizedError {
        case recordingActive

        var errorDescription: String? {
            switch self {
            case .recordingActive:
                return "Stop recording before erasing local Camera Node data."
            }
        }
    }

    /// Erases Camera Node local preferences and Keychain passcode while idle (never touches active
    /// recordings or already-captured `.mov` clips). Throws if recording started before confirmation.
    func eraseLocalNodeData() throws {
        guard !isRecordingOrTransitioning else {
            throw EraseError.recordingActive
        }
        try secretStore.deleteSecret(account: Self.passcodeKeychainAccount)
        userDefaults.removeObject(forKey: Self.nodeNameDefaultsKey)
        userDefaults.removeObject(forKey: Self.fragmentIntervalDefaultsKey)
        userDefaults.removeObject(forKey: Self.resolutionDefaultsKey)
        userDefaults.removeObject(forKey: Self.frameRateDefaultsKey)
        userDefaults.removeObject(forKey: Self.shareStorageDefaultsKey)
        shareStorageWithController = false
        nodeDisplayName = UIDevice.current.name
        movieFragmentIntervalSeconds = PhoneCameraProtocol.defaultFragmentIntervalSeconds
        resolution = .p4K
        frameRate = 30
    }

    // MARK: - Fragment Interval

    func setMovieFragmentInterval(seconds: Double) {
        guard !isRecordingOrTransitioning else { return }
        let clamped = ControllerLayoutMetrics.clampedFragmentInterval(seconds: seconds)
        movieFragmentIntervalSeconds = clamped
        userDefaults.set(clamped, forKey: Self.fragmentIntervalDefaultsKey)
        let interval = CMTime(seconds: clamped, preferredTimescale: 600)
        let output = movieOutput
        sessionQueue.async {
            output.movieFragmentInterval = interval
        }
    }

    // MARK: - Session Lifecycle

    func prepareAndStartCapture() async {
        startNetworkPathMonitorIfNeeded()
        refreshSystemTelemetry(forceStorage: true, refreshNetworkIP: true)
        startTelemetryTimer()

        let camStatus = AVCaptureDevice.authorizationStatus(for: .video)
        let camGranted: Bool
        switch camStatus {
        case .authorized:
            camGranted = true
        case .notDetermined:
            camGranted = await AVCaptureDevice.requestAccess(for: .video)
        default:
            camGranted = false
        }

        guard camGranted else {
            permissionError = "Camera access is required for iPhone Camera Node mode. Enable Camera in iOS Settings > StageCam."
            return
        }

        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let micGranted: Bool
        switch micStatus {
        case .authorized:
            micGranted = true
        case .notDetermined:
            micGranted = await AVCaptureDevice.requestAccess(for: .audio)
        default:
            micGranted = false
        }
        if !micGranted {
            isAudioAvailable = false
            audioLeftDBFS = nil
            audioRightDBFS = nil
        }
        permissionError = nil

        discoverPhysicalLenses()
        guard !discoveredDevices.isEmpty else {
            permissionError = "No rear camera hardware found on this device."
            return
        }

        if !isConfigured {
            await configureCaptureSession(includeAudio: micGranted)
        }
        startCaptureSessionIfNeeded()
    }

    func stopCaptureIfIdle() {
        // Hard safety rule: NEVER tear down an active or starting recording when view updates or server restarts.
        guard !isRecordingOrTransitioning else { return }
        telemetryTask?.cancel()
        telemetryTask = nil
        stopNetworkPathMonitor()
        let session = captureSession
        sessionQueue.async {
            if session.isRunning {
                session.stopRunning()
            }
        }
        isSessionRunning = false
    }

    // MARK: - PhoneCameraNodeBackend

    func currentStatus(serverPort: UInt16) -> PhoneCameraStatus {
        let elapsed: Int? = if isRecording, let started = recordingStartedAt {
            max(0, Int(Date().timeIntervalSince(started)))
        } else {
            nil
        }
        return PhoneCameraStatus(
            nodeID: nodeID,
            deviceName: nodeDisplayName,
            modelName: modelName,
            osVersion: osVersion,
            isRecording: isRecording,
            recordingElapsedSeconds: elapsed,
            activeTakeID: activeTakeID,
            activeLens: activeLens,
            availableLenses: availableLenses,
            resolution: resolution,
            frameRate: Double(frameRate),
            movieFragmentIntervalSeconds: movieFragmentIntervalSeconds,
            batteryPercent: batteryPercent,
            isCharging: isCharging,
            storageFreeMB: shareStorageWithController ? storageFreeMB : nil,
            storageTotalMB: shareStorageWithController ? storageTotalMB : nil,
            recordRemainingSeconds: shareStorageWithController ? recordRemainingSeconds : nil,
            thermalState: thermalState,
            timecode: timecode,
            audioLeftDBFS: isAudioAvailable ? audioLeftDBFS : nil,
            audioRightDBFS: isAudioAvailable ? audioRightDBFS : nil,
            isPreviewStreaming: isPreviewStreaming,
            serverPort: serverPort,
            platform: .ios,
            isAudioAvailable: isAudioAvailable,
            recordingAlert: unexpectedRecordingAlert
        )
    }

    func startRecording() async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        if isRecording {
            return .success(currentStatus(serverPort: PhoneCameraProtocol.defaultPort))
        }
        let runningNow = captureSession.isRunning
        if runningNow != isSessionRunning {
            isSessionRunning = runningNow
        }
        guard isConfigured, runningNow else {
            return .failure(PhoneCameraBackendError(
                code: "camera_not_ready",
                message: permissionError ?? "Camera session is not running."
            ))
        }
        guard !isRecordingTransitionInFlight, !isConfiguringCapture, startRecordingWaiter == nil, stopRecordingWaiter == nil else {
            return .failure(PhoneCameraBackendError(code: "busy", message: "Camera transition already in progress."))
        }

        let takeID = UUID()
        let outputURL: URL
        do {
            outputURL = try Self.makeRecordingFileURL(takeID: takeID)
        } catch {
            return .failure(PhoneCameraBackendError(code: "storage_error", message: error.localizedDescription))
        }

        isRecordingTransitionInFlight = true
        pendingTakeID = takeID
        pendingStartOutputURL = outputURL
        didRequestStopForActiveTake = false
        let fragmentTime = CMTime(seconds: movieFragmentIntervalSeconds, preferredTimescale: 600)
        let captureAngle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture
        let output = movieOutput
        let delegate = self

        var timedOutWaitingForStart = false
        let startResult: Result<Void, PhoneCameraBackendError> = await withCheckedContinuation { continuation in
            self.startRecordingWaiter = continuation
            self.startTimeoutTask?.cancel()
            self.startTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(Self.recordingTransitionTimeoutSeconds))
                guard let self, !Task.isCancelled else { return }
                if let waiter = self.startRecordingWaiter {
                    self.startRecordingWaiter = nil
                    // Keep `isRecordingTransitionInFlight`, `pendingTakeID`, and `pendingStartOutputURL`
                    // fenced until AVFoundation actually resolves the queued start/finish callback so a
                    // second start, lens switch, or role change can never overlap the pending recording.
                    waiter.resume(returning: .failure(PhoneCameraBackendError(
                        code: "timeout",
                        message: "Timed out waiting for iPhone camera to confirm recording start."
                    )))
                }
            }
            self.sessionQueue.async {
                output.movieFragmentInterval = fragmentTime
                if let conn = output.connection(with: .video) {
                    if let captureAngle, conn.isVideoRotationAngleSupported(captureAngle) {
                        conn.videoRotationAngle = captureAngle
                    }
                    if conn.isVideoStabilizationSupported {
                        conn.preferredVideoStabilizationMode = .standard
                    }
                }
                output.startRecording(to: outputURL, recordingDelegate: delegate)
            }
        }
        startTimeoutTask?.cancel()
        startTimeoutTask = nil

        switch startResult {
        case .success:
            isRecordingTransitionInFlight = false
            lastError = nil
            unexpectedRecordingAlert = nil
            let status = currentStatus(serverPort: PhoneCameraProtocol.defaultPort)
            onStatusChanged?(status)
            return .success(status)
        case .failure(let error):
            timedOutWaitingForStart = (error.code == "timeout")
            if !timedOutWaitingForStart {
                isRecordingTransitionInFlight = false
                pendingTakeID = nil
                pendingStartOutputURL = nil
            }
            lastError = error.message
            return .failure(error)
        }
    }

    func stopRecording() async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        if startRecordingWaiter != nil || (isRecordingTransitionInFlight && !isRecording) || isConfiguringCapture {
            return .failure(PhoneCameraBackendError(
                code: "busy",
                message: "Camera transition is currently in progress; wait before stopping."
            ))
        }
        if !isRecording {
            return .success(currentStatus(serverPort: PhoneCameraProtocol.defaultPort))
        }
        guard stopRecordingWaiter == nil else {
            return .failure(PhoneCameraBackendError(code: "busy", message: "Stop recording already in progress."))
        }

        isRecordingTransitionInFlight = true
        didRequestStopForActiveTake = true
        finalizationBackgroundGuard.beginProtectionIfNeeded(reason: "StopRecording")
        let output = movieOutput
        let stopResult: Result<Void, PhoneCameraBackendError> = await withCheckedContinuation { continuation in
            self.stopRecordingWaiter = continuation
            self.stopTimeoutTask?.cancel()
            self.stopTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(Self.recordingTransitionTimeoutSeconds))
                guard let self, !Task.isCancelled else { return }
                if let waiter = self.stopRecordingWaiter {
                    self.stopRecordingWaiter = nil
                    // Keep transition fenced and background assertion held until AVFoundation
                    // completes movie finalization (or iOS expires the background task cleanly).
                    waiter.resume(returning: .failure(PhoneCameraBackendError(
                        code: "timeout",
                        message: "Timed out waiting for iPhone movie file to finalize."
                    )))
                }
            }
            self.sessionQueue.async {
                output.stopRecording()
            }
        }
        stopTimeoutTask?.cancel()
        stopTimeoutTask = nil

        switch stopResult {
        case .success:
            isRecordingTransitionInFlight = false
            finalizationBackgroundGuard.endProtection()
            refreshRecentClips()
            lastError = nil
            let status = currentStatus(serverPort: PhoneCameraProtocol.defaultPort)
            onStatusChanged?(status)
            return .success(status)
        case .failure(let error):
            if error.code != "timeout" {
                isRecordingTransitionInFlight = false
                finalizationBackgroundGuard.endProtection()
            }
            lastError = error.message
            return .failure(error)
        }
    }

    func selectLens(_ lens: PhoneCameraLens) async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        guard !isRecordingOrTransitioning, !isConfiguringCapture else {
            return .failure(PhoneCameraBackendError(
                code: isRecordingOrTransitioning ? "recording_active" : "busy",
                message: isRecordingOrTransitioning
                    ? "Stop recording before switching physical lenses."
                    : "Another camera configuration change is in progress."
            ))
        }
        guard let targetDevice = discoveredDevices[lens] else {
            return .failure(PhoneCameraBackendError(
                code: "lens_unavailable",
                message: "\(lens.displayName) lens is not available on this iPhone."
            ))
        }

        isConfiguringCapture = true
        defer { isConfiguringCapture = false }

        let session = captureSession
        let oldInput = currentVideoInput
        let previewOut = previewOutput
        let keepPreviewEnabled = isPreviewStreaming
        let desiredRes = resolution
        let desiredFPS = frameRate

        let switchResult: Result<(AVCaptureDeviceInput, AppliedVideoFormat), PhoneCameraBackendError> = await withCheckedContinuation { continuation in
            sessionQueue.async {
                do {
                    let newInput = try AVCaptureDeviceInput(device: targetDevice)
                    session.beginConfiguration()
                    if let oldInput {
                        session.removeInput(oldInput)
                    }
                    guard session.canAddInput(newInput) else {
                        if let oldInput, session.canAddInput(oldInput) {
                            session.addInput(oldInput)
                        }
                        previewOut.connection(with: .video)?.isEnabled = keepPreviewEnabled
                        session.commitConfiguration()
                        continuation.resume(returning: .failure(PhoneCameraBackendError(
                            code: "lens_switch_failed",
                            message: "Could not attach \(lens.displayName) input."
                        )))
                        return
                    }
                    session.addInput(newInput)
                    // Re-apply preview demand gating because swapping the video input creates a
                    // fresh AVCaptureConnection that defaults to `isEnabled = true`.
                    previewOut.connection(with: .video)?.isEnabled = keepPreviewEnabled
                    let applied = Self.applyVideoFormatOnQueue(device: targetDevice, session: session, resolution: desiredRes, frameRate: desiredFPS)
                    session.commitConfiguration()
                    continuation.resume(returning: .success((newInput, applied)))
                } catch {
                    continuation.resume(returning: .failure(PhoneCameraBackendError(
                        code: "lens_switch_failed",
                        message: error.localizedDescription
                    )))
                }
            }
        }

        switch switchResult {
        case .success(let (newInput, applied)):
            currentVideoInput = newInput
            rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: targetDevice, previewLayer: attachedPreviewLayer)
            observeSystemPressure(for: targetDevice)
            applyPreviewRotationIfNeeded()
            activeLens = lens
            resolution = applied.resolution
            frameRate = applied.frameRate
            recalculateRecordRemainingSeconds()
            applyEffectivePreviewSettings()
            lastError = nil
            let status = currentStatus(serverPort: PhoneCameraProtocol.defaultPort)
            onStatusChanged?(status)
            return .success(status)
        case .failure(let error):
            lastError = error.message
            return .failure(error)
        }
    }

    func setFormat(resolution newRes: PresetResolution, frameRate newFPS: Int) async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        guard !isRecordingOrTransitioning, !isConfiguringCapture else {
            return .failure(PhoneCameraBackendError(
                code: isRecordingOrTransitioning ? "recording_active" : "busy",
                message: isRecordingOrTransitioning
                    ? "Stop recording before changing video format."
                    : "Another camera configuration change is in progress."
            ))
        }
        guard [24, 25, 30, 50, 60].contains(newFPS) else {
            return .failure(PhoneCameraBackendError(
                code: "format_unsupported",
                message: "Unsupported frame rate \(newFPS) fps."
            ))
        }
        guard let device = currentVideoInput?.device ?? discoveredDevices[activeLens] else {
            return .failure(PhoneCameraBackendError(
                code: "camera_not_ready",
                message: "No active camera device available to configure format."
            ))
        }

        isConfiguringCapture = true
        defer { isConfiguringCapture = false }

        let session = captureSession
        let applied: AppliedVideoFormat = await withCheckedContinuation { continuation in
            sessionQueue.async {
                session.beginConfiguration()
                let result = Self.applyVideoFormatOnQueue(device: device, session: session, resolution: newRes, frameRate: newFPS)
                session.commitConfiguration()
                continuation.resume(returning: result)
            }
        }

        self.resolution = applied.resolution
        self.frameRate = applied.frameRate
        userDefaults.set(applied.resolution.rawValue, forKey: Self.resolutionDefaultsKey)
        userDefaults.set(applied.frameRate, forKey: Self.frameRateDefaultsKey)
        refreshSystemTelemetry(forceStorage: true)
        let status = currentStatus(serverPort: PhoneCameraProtocol.defaultPort)
        onStatusChanged?(status)

        guard applied.matchedRequested else {
            let reason = "Camera hardware applied \(applied.resolution.label) \(applied.frameRate)p instead of requested \(newRes.label) \(newFPS)p."
            lastError = reason
            return .failure(PhoneCameraBackendError(code: "format_unsupported", message: reason))
        }
        lastError = nil
        return .success(status)
    }

    func setPreviewStreaming(enabled: Bool, maxFPS: Int, maxWidth: Int, jpegQuality: Double) {
        requestedPreview = (enabled: enabled, maxFPS: maxFPS, maxWidth: maxWidth, jpegQuality: jpegQuality)
        applyEffectivePreviewSettings()
    }

    private func applyEffectivePreviewSettings() {
        let policy = PhoneNodePreviewDemandPolicy.evaluate(
            hasActivePreviewClients: requestedPreview.enabled,
            requestedMaxFPS: requestedPreview.maxFPS,
            requestedMaxWidth: requestedPreview.maxWidth,
            requestedJPEGQuality: requestedPreview.jpegQuality,
            thermalState: thermalState,
            isCaptureInterrupted: isCaptureInterrupted,
            isSessionRunning: captureSession.isRunning
        )
        let changed = isPreviewStreaming != policy.isConnectionEnabled
        isPreviewStreaming = policy.isConnectionEnabled
        previewBridge.configure(
            enabled: policy.isConnectionEnabled,
            maxFPS: policy.effectiveMaxFPS,
            maxWidth: policy.maxWidth,
            jpegQuality: policy.jpegQuality
        )
        let previewOut = previewOutput
        let enablePreviewConnection = policy.isConnectionEnabled
        sessionQueue.async {
            // Toggle ONLY the preview data output's own connection (no session reconfiguration)
            // so active AVCaptureMovieFileOutput recording never drops frames or interrupts.
            if let conn = previewOut.connection(with: .video), conn.isEnabled != enablePreviewConnection {
                conn.isEnabled = enablePreviewConnection
            }
        }
        if policy.isConnectionEnabled {
            applyPreviewRotationIfNeeded()
        }
        if changed {
            onStatusChanged?(currentStatus(serverPort: PhoneCameraProtocol.defaultPort))
        }
    }

    /// Sheds transient preview-encoding memory under iOS memory pressure without ever stopping
    /// active recording or tearing down `AVCaptureMovieFileOutput`.
    func handleMemoryWarning() {
        previewBridge.clearTransientCaches()
    }

    // MARK: - Capture Setup Helpers

    private func discoverPhysicalLenses() {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera],
            mediaType: .video,
            position: .back
        )
        var map: [PhoneCameraLens: AVCaptureDevice] = [:]
        var descriptors: [PhoneLensDescriptor] = []

        for device in discovery.devices {
            switch device.deviceType {
            case .builtInUltraWideCamera:
                map[.ultraWide] = device
                descriptors.append(PhoneLensDescriptor(lens: .ultraWide, displayLabel: "0.5x", zoomFactor: 0.5))
            case .builtInWideAngleCamera:
                map[.wide] = device
                descriptors.append(PhoneLensDescriptor(lens: .wide, displayLabel: "1x", zoomFactor: 1.0))
            case .builtInTelephotoCamera:
                map[.telephoto] = device
                descriptors.append(PhoneLensDescriptor(lens: .telephoto, displayLabel: "Tele", zoomFactor: 3.0))
            default:
                break
            }
        }

        if map.isEmpty, let fallback = AVCaptureDevice.default(for: .video) {
            map[.wide] = fallback
            descriptors.append(PhoneLensDescriptor(lens: .wide, displayLabel: "1x", zoomFactor: 1.0))
        }

        // Keep stable canonical ordering: Ultra Wide -> Wide -> Telephoto.
        let order: [PhoneCameraLens] = [.ultraWide, .wide, .telephoto]
        discoveredDevices = map
        availableLenses = order.compactMap { lens in descriptors.first(where: { $0.lens == lens }) }
        if discoveredDevices[activeLens] == nil, let first = availableLenses.first?.lens {
            activeLens = first
        }
    }

    private func configureCaptureSession(includeAudio: Bool) async {
        guard let initialDevice = discoveredDevices[activeLens] ?? discoveredDevices.values.first else {
            return
        }
        let session = captureSession
        let movieOut = movieOutput
        let previewOut = previewOutput
        let bridge = previewBridge
        let pQueue = previewQueue
        let fragmentInterval = CMTime(seconds: movieFragmentIntervalSeconds, preferredTimescale: 600)
        let desiredRes = resolution
        let desiredFPS = frameRate

        let configResult: Result<(AVCaptureDeviceInput, AVCaptureDeviceInput?, AppliedVideoFormat), Error> = await withCheckedContinuation { continuation in
            sessionQueue.async {
                session.beginConfiguration()
                defer { session.commitConfiguration() }
                do {
                    let videoInput = try AVCaptureDeviceInput(device: initialDevice)
                    guard session.canAddInput(videoInput) else {
                        throw PhoneCameraBackendError(
                            code: "video_input_unavailable",
                            message: "Could not attach rear camera input to capture session."
                        )
                    }
                    session.addInput(videoInput)

                    var audioInput: AVCaptureDeviceInput?
                    if includeAudio, let mic = AVCaptureDevice.default(for: .audio) {
                        let micInput = try AVCaptureDeviceInput(device: mic)
                        if session.canAddInput(micInput) {
                            session.addInput(micInput)
                            audioInput = micInput
                        }
                    }

                    movieOut.movieFragmentInterval = fragmentInterval
                    movieOut.minFreeDiskSpaceLimit = Self.minimumFreeDiskSpaceBytes
                    if session.isMultitaskingCameraAccessSupported {
                        session.isMultitaskingCameraAccessEnabled = true
                    }
                    guard session.canAddOutput(movieOut) else {
                        throw PhoneCameraBackendError(
                            code: "movie_output_unavailable",
                            message: "Could not attach fragmented movie file output to capture session."
                        )
                    }
                    session.addOutput(movieOut)

                    previewOut.alwaysDiscardsLateVideoFrames = true
                    previewOut.setSampleBufferDelegate(bridge, queue: pQueue)
                    if session.canAddOutput(previewOut) {
                        session.addOutput(previewOut)
                        let preferredPixelFormat = PhoneNodePreviewDemandPolicy.preferredPixelFormat(
                            available: previewOut.availableVideoPixelFormatTypes
                        )
                        previewOut.videoSettings = [
                            kCVPixelBufferPixelFormatTypeKey as String: preferredPixelFormat,
                        ]
                        // Start with the preview-only connection disabled until a controller requests preview.
                        previewOut.connection(with: .video)?.isEnabled = false
                    }

                    let applied = Self.applyVideoFormatOnQueue(
                        device: initialDevice,
                        session: session,
                        resolution: desiredRes,
                        frameRate: desiredFPS
                    )
                    continuation.resume(returning: .success((videoInput, audioInput, applied)))
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }

        switch configResult {
        case .success(let (vIn, aIn, applied)):
            currentVideoInput = vIn
            currentAudioInput = aIn
            isAudioAvailable = (aIn != nil)
            if !isAudioAvailable {
                audioLeftDBFS = nil
                audioRightDBFS = nil
            }
            rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: initialDevice, previewLayer: attachedPreviewLayer)
            observeSystemPressure(for: initialDevice)
            applyPreviewRotationIfNeeded()
            resolution = applied.resolution
            frameRate = applied.frameRate
            recalculateRecordRemainingSeconds()
            isConfigured = true
        case .failure(let error):
            lastError = "Camera setup failed: \(error.localizedDescription)"
        }
    }

    private func observeSystemPressure(for device: AVCaptureDevice) {
        systemPressureObservation?.invalidate()
        systemPressureObservation = device.observe(\.systemPressureState, options: [.initial, .new]) { [weak self] dev, _ in
            let level = dev.systemPressureState.level
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch level {
                case .shutdown:
                    self.systemPressureBanner = "Camera hardware thermal shutdown — allow device to cool."
                    self.sensorThermalState = .critical
                case .critical:
                    self.systemPressureBanner = "Camera sensor thermal pressure critical — preview paused."
                    self.sensorThermalState = .critical
                case .serious:
                    self.systemPressureBanner = "Camera sensor warm — preview frame rate throttled."
                    self.sensorThermalState = .serious
                case .fair:
                    self.systemPressureBanner = nil
                    self.sensorThermalState = .fair
                default:
                    self.systemPressureBanner = nil
                    self.sensorThermalState = .nominal
                }
                self.recomputeEffectiveThermalState()
            }
        }
    }

    private func recomputeEffectiveThermalState() {
        let effective = max(PhoneThermalState.current, sensorThermalState)
        if effective != thermalState {
            thermalState = effective
        }
        applyEffectivePreviewSettings()
    }

    private func applyPreviewRotationIfNeeded() {
        guard let coordinator = rotationCoordinator else { return }
        let captureAngle = coordinator.videoRotationAngleForHorizonLevelCapture
        let previewAngle = coordinator.videoRotationAngleForHorizonLevelPreview
        if let previewConn = attachedPreviewLayer?.connection,
           previewConn.isVideoRotationAngleSupported(previewAngle)
        {
            previewConn.videoRotationAngle = previewAngle
        }
        let previewOut = previewOutput
        sessionQueue.async {
            if let conn = previewOut.connection(with: .video), conn.isVideoRotationAngleSupported(captureAngle) {
                conn.videoRotationAngle = captureAngle
            }
        }
    }

    private func startCaptureSessionIfNeeded() {
        guard isConfigured else { return }
        let session = captureSession
        sessionQueue.async { [weak self] in
            if !session.isRunning {
                session.startRunning()
            }
            let running = session.isRunning
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isSessionRunning = running
                self.applyEffectivePreviewSettings()
            }
        }
    }

    private struct AppliedVideoFormat: Sendable {
        let resolution: PresetResolution
        let frameRate: Int
        let matchedRequested: Bool
    }

    nonisolated private static func applyVideoFormatOnQueue(
        device: AVCaptureDevice,
        session: AVCaptureSession,
        resolution: PresetResolution,
        frameRate: Int
    ) -> AppliedVideoFormat {
        let preset: AVCaptureSession.Preset = resolution == .p4K ? .hd4K3840x2160 : .hd1920x1080
        if session.canSetSessionPreset(preset) {
            session.sessionPreset = preset
        } else if session.canSetSessionPreset(.hd1920x1080) {
            session.sessionPreset = .hd1920x1080
        }

        let targetFPS = Double(frameRate)
        let targetWidth: Int32 = resolution == .p4K ? 3840 : 1920
        let bestFormat = device.formats.first { fmt in
            let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
            guard dims.width == targetWidth else { return false }
            return fmt.videoSupportedFrameRateRanges.contains {
                $0.minFrameRate <= targetFPS && $0.maxFrameRate >= targetFPS
            }
        }

        var lockedSuccessfully = false
        do {
            try device.lockForConfiguration()
            lockedSuccessfully = true
            defer { device.unlockForConfiguration() }
            if let bestFormat {
                device.activeFormat = bestFormat
            }
            let supported = device.activeFormat.videoSupportedFrameRateRanges.contains {
                $0.minFrameRate <= targetFPS && $0.maxFrameRate >= targetFPS
            }
            if supported {
                let duration = CMTime(value: 1, timescale: CMTimeScale(frameRate))
                device.activeVideoMinFrameDuration = duration
                device.activeVideoMaxFrameDuration = duration
            }
        } catch {
            lockedSuccessfully = false
        }

        // Read back the actual hardware-active resolution and frame rate rather than assuming success.
        let activeDims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let actualRes: PresetResolution = activeDims.width >= 3840 ? .p4K : .p1080
        let minDur = device.activeVideoMinFrameDuration
        let actualFPS: Int
        if minDur.isNumeric, minDur.seconds > 0 {
            actualFPS = Int((1.0 / minDur.seconds).rounded())
        } else if let maxRange = device.activeFormat.videoSupportedFrameRateRanges.first {
            actualFPS = Int(maxRange.maxFrameRate.rounded())
        } else {
            actualFPS = 30
        }
        let matched = lockedSuccessfully && actualRes == resolution && abs(actualFPS - frameRate) <= 1
        return AppliedVideoFormat(resolution: actualRes, frameRate: actualFPS, matchedRequested: matched)
    }

    // MARK: - Telemetry & Notifications

    private func startNetworkPathMonitorIfNeeded() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            let resolvedIP = Self.currentLocalWiFiIPv4()
            Task { @MainActor [weak self] in
                guard let self, self.pathMonitor === monitor else { return }
                if self.localWiFiIP != resolvedIP {
                    self.localWiFiIP = resolvedIP
                }
            }
        }
        pathMonitor = monitor
        monitor.start(queue: networkMonitorQueue)
    }

    private func stopNetworkPathMonitor() {
        guard let monitor = pathMonitor else { return }
        pathMonitor = nil
        monitor.pathUpdateHandler = nil
        monitor.cancel()
    }

    private func startTelemetryTimer() {
        telemetryTask?.cancel()
        telemetryTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.refreshSystemTelemetry()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func refreshSystemTelemetry(forceStorage: Bool = false, refreshNetworkIP: Bool = false) {
        let rawBattery = UIDevice.current.batteryLevel
        if rawBattery >= 0 {
            batteryPercent = Int((rawBattery * 100.0).rounded())
        } else {
            batteryPercent = nil
        }
        switch UIDevice.current.batteryState {
        case .charging, .full:
            isCharging = true
        case .unplugged:
            isCharging = false
        default:
            isCharging = nil
        }

        let now = ContinuousClock.now
        if telemetryScheduler.shouldSampleStorage(at: now, force: forceStorage) {
            sampleStorageTelemetry()
            telemetryScheduler.markStorageSampled(at: now)
        }

        let nextThermal = max(PhoneThermalState.current, sensorThermalState)
        if nextThermal != thermalState {
            thermalState = nextThermal
            // Recompute effective preview demand on every thermal transition (throttle at .serious,
            // pause at .critical, auto-restore when cooling) without ever stopping recording.
            applyEffectivePreviewSettings()
        }

        if isRecording, let started = recordingStartedAt {
            recordingElapsedSeconds = max(0, Int(Date().timeIntervalSince(started)))
        } else {
            recordingElapsedSeconds = 0
        }

        // Keep timecode nil until an embedded AVFoundation timecode track (`AVCaptureTimecodeGenerator`)
        // is configured; never report wall-clock `Date()` samples as camera-recorded timecode.
        timecode = nil
        if refreshNetworkIP {
            localWiFiIP = Self.currentLocalWiFiIPv4()
        }
        if isPreviewStreaming {
            applyPreviewRotationIfNeeded()
        }

        if isAudioAvailable,
           let audioConn = movieOutput.connection(with: .audio),
           audioConn.isEnabled,
           !audioConn.audioChannels.isEmpty
        {
            let left = Double(audioConn.audioChannels[0].averagePowerLevel)
            let right = audioConn.audioChannels.count > 1
                ? Double(audioConn.audioChannels[1].averagePowerLevel)
                : left
            if left.isFinite { audioLeftDBFS = left }
            if right.isFinite { audioRightDBFS = right }
        } else {
            audioLeftDBFS = nil
            audioRightDBFS = nil
        }
    }

    private func sampleStorageTelemetry() {
        let homeURL = URL(fileURLWithPath: NSHomeDirectory())
        if let values = try? homeURL.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeTotalCapacityKey,
        ]) {
            if let avail = values.volumeAvailableCapacityForImportantUsage {
                storageFreeMB = Int(avail / (1024 * 1024))
                recalculateRecordRemainingSeconds()
            }
            if let total = values.volumeTotalCapacity {
                storageTotalMB = Int(total / (1024 * 1024))
            }
        }
    }

    private func recalculateRecordRemainingSeconds() {
        guard let freeMB = storageFreeMB else {
            recordRemainingSeconds = nil
            return
        }
        // Subtract the configured minFreeDiskSpaceLimit reserve so remaining time reflects
        // actual recordable capacity before AVFoundation halts capture.
        let reserveMB = Int(Self.minimumFreeDiskSpaceBytes / (1024 * 1024))
        let usableMB = max(0, freeMB - reserveMB)
        // Conservative bitrate estimate: ~6 MB/s for 4K30 (12 MB/s 4K60), ~2.5 MB/s for 1080p30.
        let mbPerSec: Double = (resolution == .p4K ? 6.0 : 2.5) * (Double(frameRate) / 30.0)
        recordRemainingSeconds = mbPerSec > 0 ? max(0, Int(Double(usableMB) / mbPerSec)) : nil
    }

    private func observeSystemNotifications() {
        let center = NotificationCenter.default
        let thermalToken = center.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshSystemTelemetry()
            }
        }
        let interruptToken = center.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: captureSession,
            queue: .main
        ) { [weak self] note in
            let reasonRaw = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isCaptureInterrupted = true
                let reason = reasonRaw.flatMap(AVCaptureSession.InterruptionReason.init(rawValue:))
                self.interruptionBanner = switch reason {
                case .audioDeviceInUseByAnotherClient: "Audio interrupted by another app."
                case .videoDeviceNotAvailableInBackground: "Camera paused while app is backgrounded."
                case .videoDeviceNotAvailableDueToSystemPressure: "System thermal pressure interrupted capture."
                default: "Capture session interrupted by iOS."
                }
                self.applyEffectivePreviewSettings()
            }
        }
        let resumeToken = center.addObserver(
            forName: AVCaptureSession.interruptionEndedNotification,
            object: captureSession,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isCaptureInterrupted = false
                self.interruptionBanner = nil
                self.startCaptureSessionIfNeeded()
                self.applyEffectivePreviewSettings()
            }
        }
        let runtimeErrorToken = center.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: captureSession,
            queue: .main
        ) { [weak self] note in
            let err = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            let errorMessage = err?.localizedDescription ?? "AVCaptureSession runtime error."
            let mediaReset = (err?.domain == AVFoundationErrorDomain && err?.code == AVError.mediaServicesWereReset.rawValue)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isSessionRunning = self.captureSession.isRunning
                self.lastError = "Camera runtime error: \(errorMessage)"
                self.applyEffectivePreviewSettings()
                if mediaReset || (!self.captureSession.isRunning && !self.isRecordingOrTransitioning) {
                    self.startCaptureSessionIfNeeded()
                }
            }
        }
        let backgroundToken = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Protect active recording/finalization against immediate iOS suspension without
                // ever stopping capture.
                if self.isRecordingOrTransitioning {
                    self.finalizationBackgroundGuard.beginProtectionIfNeeded(reason: "BackgroundEntry")
                }
            }
        }
        let foregroundToken = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.didRequestStopForActiveTake && self.stopRecordingWaiter == nil {
                    self.finalizationBackgroundGuard.endProtection()
                }
            }
        }
        notificationTokens = [thermalToken, interruptToken, resumeToken, runtimeErrorToken, backgroundToken, foregroundToken]
    }

    // MARK: - Recordings Directory

    static func recordingsDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return docs.appendingPathComponent("StageCamRecordings", isDirectory: true)
    }

    private static func makeRecordingFileURL(takeID: UUID) throws -> URL {
        let dir = recordingsDirectory()
        // Exclude multi-GB recordings from iCloud Backup (Guideline 2.23) and use
        // `.completeFileProtectionUntilFirstUserAuthentication` so fragmented writing and
        // finalization continue cleanly even if the device screen locks mid-show.
        try StorageProtection.ensureDirectory(at: dir, excludeFromBackup: true, protect: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let shortID = takeID.uuidString.prefix(8)
        let name = "StageCam_\(formatter.string(from: Date()))Z_\(shortID).mov"
        return dir.appendingPathComponent(name)
    }

    func refreshRecentClips() {
        let dir = Self.recordingsDirectory()
        if FileManager.default.fileExists(atPath: dir.path) {
            try? StorageProtection.applyFileProtection(at: dir)
            try? StorageProtection.setExcludedFromBackup(true, at: dir)
        }
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            recentClipURLs = []
            return
        }
        recentClipURLs = files
            .filter { $0.pathExtension.lowercased() == "mov" }
            .sorted { lhs, rhs in
                let d1 = (try? lhs.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                let d2 = (try? rhs.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                return d1 > d2
            }
    }

    func deleteClip(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        refreshRecentClips()
    }

    private static func hardwareModelDisplayName() -> String {
        var sysinfo = utsname()
        uname(&sysinfo)
        let id = withUnsafePointer(to: &sysinfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(cString: $0)
            }
        }
        if id.hasPrefix("iPhone") || id.hasPrefix("iPad") {
            return id
        }
        return UIDevice.current.model
    }

    nonisolated private static func currentLocalWiFiIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallback: String?
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let sa = current.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(
                sa,
                socklen_t(sa.pointee.sa_len),
                &hostBuffer,
                socklen_t(hostBuffer.count),
                nil,
                0,
                NI_NUMERICHOST
            ) == 0 else { continue }
            let ip = hostBuffer.withUnsafeBufferPointer { buf in
                let length = buf.firstIndex(of: 0) ?? buf.count
                return String(decoding: buf.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
            let name = String(cString: current.pointee.ifa_name)
            if name == "en0" {
                return ip
            }
            if fallback == nil, !ip.hasPrefix("169.254.") {
                fallback = ip
            }
        }
        return fallback
    }
}

// MARK: - AVCaptureFileOutputRecordingDelegate

extension PhoneCameraRecorder: AVCaptureFileOutputRecordingDelegate {
    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didStartRecordingTo fileURL: URL,
        from connections: [AVCaptureConnection]
    ) {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try? StorageProtection.applyFileProtection(at: fileURL)
            try? StorageProtection.setExcludedFromBackup(true, at: fileURL)
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let matchesPending = (self.pendingStartOutputURL == nil || self.pendingStartOutputURL == fileURL)
            self.isRecording = true
            self.isRecordingTransitionInFlight = false
            self.recordingStartedAt = Date()
            self.recordingElapsedSeconds = 0
            self.activeRecordingOutputURL = fileURL
            self.activeTakeID = (matchesPending ? self.pendingTakeID : nil) ?? UUID()
            self.pendingTakeID = nil
            self.pendingStartOutputURL = nil
            self.didRequestStopForActiveTake = false
            self.startTimeoutTask?.cancel()
            self.startTimeoutTask = nil
            if let waiter = self.startRecordingWaiter {
                self.startRecordingWaiter = nil
                waiter.resume(returning: .success(()))
            }
            let status = self.currentStatus(serverPort: PhoneCameraProtocol.defaultPort)
            self.onStatusChanged?(status)
        }
    }

    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: (any Error)?
    ) {
        let errorMessage = error?.localizedDescription
        let recordedSuccessfully = (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? (error == nil)
        if FileManager.default.fileExists(atPath: outputFileURL.path) {
            try? StorageProtection.applyFileProtection(at: outputFileURL)
            try? StorageProtection.setExcludedFromBackup(true, at: outputFileURL)
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finalizationBackgroundGuard.endProtection() }
            let wasEstablishedTake = self.isRecording || (self.activeRecordingOutputURL == outputFileURL)
            let wasOperatorRequestedStop = self.didRequestStopForActiveTake
            self.isRecording = false
            self.isRecordingTransitionInFlight = false
            self.recordingStartedAt = nil
            self.recordingElapsedSeconds = 0
            self.activeTakeID = nil
            self.pendingTakeID = nil
            self.pendingStartOutputURL = nil
            self.activeRecordingOutputURL = nil
            self.didRequestStopForActiveTake = false
            self.refreshRecentClips()
            self.refreshSystemTelemetry(forceStorage: true)

            if let startWaiter = self.startRecordingWaiter {
                self.startTimeoutTask?.cancel()
                self.startTimeoutTask = nil
                self.startRecordingWaiter = nil
                startWaiter.resume(returning: .failure(PhoneCameraBackendError(
                    code: "record_start_failed",
                    message: errorMessage ?? "Failed to start recording."
                )))
            }
            if let stopWaiter = self.stopRecordingWaiter {
                self.stopTimeoutTask?.cancel()
                self.stopTimeoutTask = nil
                self.stopRecordingWaiter = nil
                if let errorMessage {
                    // Distinguish a saved partial file from a clean stop whenever AVFoundation reports an error.
                    let savedNote = recordedSuccessfully
                        ? "Partial file saved cleanly."
                        : "Fragments saved up to last \(Int(self.movieFragmentIntervalSeconds))s interval."
                    self.unexpectedRecordingAlert = "Recording ended with warning (\(errorMessage)). \(savedNote)"
                }
                if recordedSuccessfully {
                    stopWaiter.resume(returning: .success(()))
                } else {
                    stopWaiter.resume(returning: .failure(PhoneCameraBackendError(
                        code: "record_stop_error",
                        message: errorMessage ?? "Recording ended with an error; fragments saved up to last interval."
                    )))
                }
            } else if wasEstablishedTake {
                if wasOperatorRequestedStop && errorMessage == nil && recordedSuccessfully {
                    // Late finalization after a requested Stop timed out waiting: clean finish, clear timeout error.
                    self.lastError = nil
                } else {
                    // Unexpected stop (or error during late finalization): ALWAYS raise a persistent alert,
                    // even when `AVErrorRecordingSuccessfullyFinishedKey == true` (e.g. disk limit reached
                    // with a valid partial file), and mirror it to the controller and blackout overlay.
                    let reason = errorMessage ?? "iOS ended capture unexpectedly"
                    let fileStatus = recordedSuccessfully
                        ? "Partial file saved cleanly."
                        : "Footage preserved up to last \(Int(self.movieFragmentIntervalSeconds))s fragment."
                    let alert = "Recording stopped early (\(reason)). \(fileStatus)"
                    self.unexpectedRecordingAlert = alert
                    self.lastError = alert
                }
            }

            let status = self.currentStatus(serverPort: PhoneCameraProtocol.defaultPort)
            self.onStatusChanged?(status)
        }
    }
}

/// Low-overhead background preview JPEG encoder feeding `PhoneCameraServer`.
/// Always drops late frames and never blocks `AVCaptureMovieFileOutput`.
private final class PreviewEncoderBridge: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var enabled = false
    private var minInterval: TimeInterval = 0.2
    private var maxWidth: CGFloat = 640
    private var jpegQuality: CGFloat = 0.45
    private var lastSentTime: CFTimeInterval = 0
    private var sequence: UInt32 = 0
    private var isEncoding = false

    var onEncodedFrame: (@Sendable (PhonePreviewFrame) -> Void)?

    func configure(enabled: Bool, maxFPS: Int, maxWidth: Int, jpegQuality: Double) {
        lock.withLock {
            self.enabled = enabled
            self.minInterval = maxFPS > 0 ? (1.0 / Double(maxFPS)) : 1.0
            self.maxWidth = CGFloat(min(max(maxWidth, 240), 960))
            self.jpegQuality = CGFloat(min(max(jpegQuality, 0.2), 0.8))
        }
    }

    func clearTransientCaches() {
        ciContext.clearCaches()
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let now = CACurrentMediaTime()
        let config: (maxWidth: CGFloat, quality: CGFloat, seq: UInt32)? = lock.withLock {
            guard enabled, !isEncoding, (now - lastSentTime) >= minInterval else { return nil }
            isEncoding = true
            lastSentTime = now
            sequence &+= 1
            return (maxWidth, jpegQuality, sequence)
        }
        guard let config else { return }
        defer {
            lock.withLock { isEncoding = false }
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = ciImage.extent
        guard extent.width > 0, extent.height > 0 else { return }

        let scale = min(1.0, config.maxWidth / extent.width)
        let scaled = scale < 0.99
            ? ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            : ciImage
        guard let cgImage = ciContext.createCGImage(scaled, from: scaled.extent) else { return }
        let uiImage = UIImage(cgImage: cgImage)
        guard let jpeg = uiImage.jpegData(compressionQuality: config.quality), !jpeg.isEmpty else { return }

        let frame = PhonePreviewFrame(
            sequence: config.seq,
            width: UInt16(min(Int(scaled.extent.width), Int(UInt16.max))),
            height: UInt16(min(Int(scaled.extent.height), Int(UInt16.max))),
            codec: .jpeg,
            data: jpeg
        )
        onEncodedFrame?(frame)
    }
}
