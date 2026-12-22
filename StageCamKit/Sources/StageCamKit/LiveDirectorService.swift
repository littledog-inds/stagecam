import Foundation
import Observation
import OpenCineCore

/// Transition style logged by `LiveDirectorService` and `VirtualLiveSwitcherService`.
public enum LiveDirectorTransitionStyle: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case cut
    case dissolve

    public var displayName: String {
        switch self {
        case .cut: "CUT"
        case .dissolve: "AUTO"
        }
    }
}

/// One live angle-switching cue logged by `LiveDirectorService` or `VirtualLiveSwitcherService`
/// into `show-take.json` and exported into `take.fcpxml`.
public struct LiveDirectorCue: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var timestampUTC: Date
    public var elapsedSeconds: Double
    public var targetCameraID: UUID
    public var targetAngleName: String
    public var reason: String
    /// `true` when guardrails redirected or held the cut on the designated wide safety angle.
    public var isWideSafetyFallback: Bool
    /// Optional optical lens label engaged alongside the cut (for example `"3x"`).
    public var requestedLensLabel: String?
    /// Optional transition style (`nil` in legacy `show-take.json` files, treated as `.cut`).
    public var transitionStyle: LiveDirectorTransitionStyle?
    /// Optional dissolve duration in seconds when `transitionStyle == .dissolve`.
    public var transitionDurationSeconds: Double?
    /// Optional preview-latency compensation offset (in seconds) subtracted from tap time.
    public var latencyOffsetSeconds: Double?
    /// Optional prior Program camera ID before this cut (enables clean FCPXML opening angle & undo audit).
    public var previousProgramCameraID: UUID?
    /// Optional raw tap elapsed seconds prior to subtracting `latencyOffsetSeconds`.
    public var rawElapsedSeconds: Double?

    public init(
        id: UUID = UUID(),
        timestampUTC: Date,
        elapsedSeconds: Double,
        targetCameraID: UUID,
        targetAngleName: String,
        reason: String,
        isWideSafetyFallback: Bool = false,
        requestedLensLabel: String? = nil,
        transitionStyle: LiveDirectorTransitionStyle? = nil,
        transitionDurationSeconds: Double? = nil,
        latencyOffsetSeconds: Double? = nil,
        previousProgramCameraID: UUID? = nil,
        rawElapsedSeconds: Double? = nil
    ) {
        self.id = id
        self.timestampUTC = timestampUTC
        self.elapsedSeconds = max(0, elapsedSeconds.isFinite ? elapsedSeconds : 0)
        self.targetCameraID = targetCameraID
        self.targetAngleName = targetAngleName
        self.reason = reason
        self.isWideSafetyFallback = isWideSafetyFallback
        self.requestedLensLabel = requestedLensLabel
        self.transitionStyle = transitionStyle
        if let dur = transitionDurationSeconds, dur.isFinite, dur > 0 {
            self.transitionDurationSeconds = min(max(dur, 0.1), 5.0)
        } else {
            self.transitionDurationSeconds = nil
        }
        if let lat = latencyOffsetSeconds, lat.isFinite {
            self.latencyOffsetSeconds = min(max(lat, 0.0), 2.0)
        } else {
            self.latencyOffsetSeconds = nil
        }
        self.previousProgramCameraID = previousProgramCameraID
        if let raw = rawElapsedSeconds, raw.isFinite {
            self.rawElapsedSeconds = max(0, raw)
        } else {
            self.rawElapsedSeconds = nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, timestampUTC, elapsedSeconds, targetCameraID, targetAngleName
        case reason, isWideSafetyFallback, requestedLensLabel
        case transitionStyle, transitionDurationSeconds, latencyOffsetSeconds
        case previousProgramCameraID, rawElapsedSeconds
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        let timestampUTC = try c.decode(Date.self, forKey: .timestampUTC)
        let elapsedSeconds = try c.decodeIfPresent(Double.self, forKey: .elapsedSeconds) ?? 0
        let targetCameraID = try c.decode(UUID.self, forKey: .targetCameraID)
        let targetAngleName = try c.decode(String.self, forKey: .targetAngleName)
        let reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? ""
        let isWideSafetyFallback = try c.decodeIfPresent(Bool.self, forKey: .isWideSafetyFallback) ?? false
        let requestedLensLabel = try c.decodeIfPresent(String.self, forKey: .requestedLensLabel)
        let rawStyle = try c.decodeIfPresent(String.self, forKey: .transitionStyle)
        let transitionStyle = rawStyle.flatMap(LiveDirectorTransitionStyle.init(rawValue:))
        let transitionDurationSeconds = try c.decodeIfPresent(Double.self, forKey: .transitionDurationSeconds)
        let latencyOffsetSeconds = try c.decodeIfPresent(Double.self, forKey: .latencyOffsetSeconds)
        let previousProgramCameraID = try c.decodeIfPresent(UUID.self, forKey: .previousProgramCameraID)
        let rawElapsedSeconds = try c.decodeIfPresent(Double.self, forKey: .rawElapsedSeconds)
        self.init(
            id: id,
            timestampUTC: timestampUTC,
            elapsedSeconds: elapsedSeconds,
            targetCameraID: targetCameraID,
            targetAngleName: targetAngleName,
            reason: reason,
            isWideSafetyFallback: isWideSafetyFallback,
            requestedLensLabel: requestedLensLabel,
            transitionStyle: transitionStyle,
            transitionDurationSeconds: transitionDurationSeconds,
            latencyOffsetSeconds: latencyOffsetSeconds,
            previousProgramCameraID: previousProgramCameraID,
            rawElapsedSeconds: rawElapsedSeconds
        )
    }

    /// Resolved transition style, defaulting legacy entries without `transitionStyle` to `.cut`.
    public var effectiveTransitionStyle: LiveDirectorTransitionStyle {
        transitionStyle ?? .cut
    }

    /// Concise FCPXML `<marker value="...">` title.
    public var fcpxmlMarkerValue: String {
        let base: String
        if isWideSafetyFallback {
            base = "[Safety Wide] \(targetAngleName)"
        } else if effectiveTransitionStyle == .dissolve {
            let dur = transitionDurationSeconds ?? 0.5
            base = String(format: "Dissolve (%.2gs): %@", locale: Locale(identifier: "en_US_POSIX"), dur, targetAngleName)
        } else {
            base = "Switch: \(targetAngleName)"
        }
        if let lens = requestedLensLabel, !lens.isEmpty {
            return "\(base) (\(lens))"
        }
        return base
    }

    /// Structured FCPXML `<marker note="...">` detail.
    public var fcpxmlMarkerNote: String {
        let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String] = []
        if !trimmedReason.isEmpty {
            parts.append("Reason: \(trimmedReason)")
        }
        if effectiveTransitionStyle == .dissolve {
            let dur = transitionDurationSeconds ?? 0.5
            parts.append(String(format: "Transition: dissolve %.2fs", locale: Locale(identifier: "en_US_POSIX"), dur))
        }
        if let lat = latencyOffsetSeconds, lat > 0 {
            parts.append(String(format: "Latency Offset: -%.2fs", locale: Locale(identifier: "en_US_POSIX"), lat))
        }
        if isWideSafetyFallback {
            parts.append("Fallback: wide-safety")
        }
        return parts.joined(separator: " | ")
    }
}

/// Narrow, structurally safe camera seam consumed by `LiveDirectorService`.
///
/// Hard safety invariant: this protocol intentionally exposes ZERO recording-stop, recording-start,
/// disconnect, AP-restore, or link-close methods. `LiveDirectorService` can inspect live camera
/// health and (on non-safety cameras with hardware-verified `.switchLensOrZoom`) request optical
/// lens switches, making it structurally impossible for the live director to ever stop a recording.
@MainActor
public protocol LiveDirectorCameraEndpoint: AnyObject {
    var cameraID: UUID { get }
    var nickname: String { get }
    var role: String { get }
    var modelName: String { get }
    var linkStatus: CameraLinkStatus { get }
    var linkHealth: LinkHealth { get }
    var recordingState: RecordingState { get }
    var capabilities: [CameraCapability: CapabilitySupport] { get }
    var availableOpticalLenses: [OpticalLens] { get }
    var activeOpticalLens: OpticalLens? { get }

    @discardableResult
    func selectOpticalLens(_ lens: OpticalLens) async -> Bool
}

@MainActor
public extension LiveDirectorCameraEndpoint {
    var angleDisplayName: String {
        let trimmedRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedRole.isEmpty ? nickname : "\(trimmedRole) — \(nickname)"
    }

    func support(for capability: CameraCapability) -> CapabilitySupport {
        capabilities[capability] ?? .unknown
    }

    var isLinkHealthyForDirector: Bool {
        linkStatus.isConnected && (linkHealth == .good || linkHealth == .fair)
    }
}

/// Thin adapter exposing a `DJIStationSession` through the stop-free `LiveDirectorCameraEndpoint` seam.
@MainActor
public final class DJIStationDirectorEndpoint: LiveDirectorCameraEndpoint {
    private weak var session: DJIStationSession?
    public let cameraID: UUID
    private let fallbackNickname: String
    private let fallbackRole: String
    private let fallbackModelName: String

    public init(session: DJIStationSession) {
        self.session = session
        self.cameraID = session.cameraID
        self.fallbackNickname = session.camera.nickname
        self.fallbackRole = session.camera.role
        self.fallbackModelName = session.camera.modelName
    }

    public var nickname: String { session?.camera.nickname ?? fallbackNickname }
    public var role: String { session?.camera.role ?? fallbackRole }
    public var modelName: String { session?.camera.modelName ?? fallbackModelName }
    public var linkStatus: CameraLinkStatus { session?.linkStatus ?? .disconnected }
    public var linkHealth: LinkHealth { session?.linkMetrics.health ?? .offline }
    public var recordingState: RecordingState { session?.telemetry.recording ?? .unknown }
    public var capabilities: [CameraCapability: CapabilitySupport] { session?.camera.capabilities ?? [:] }
    public var availableOpticalLenses: [OpticalLens] { session?.availableOpticalLenses ?? [] }
    public var activeOpticalLens: OpticalLens? { session?.activeOpticalLens }

    @discardableResult
    public func selectOpticalLens(_ lens: OpticalLens) async -> Bool {
        guard let session else { return false }
        return await session.selectOpticalLens(lens)
    }
}

/// Thin adapter exposing a `PhoneCameraSession` through the stop-free `LiveDirectorCameraEndpoint` seam.
@MainActor
public final class PhoneCameraDirectorEndpoint: LiveDirectorCameraEndpoint {
    private weak var session: PhoneCameraSession?
    public let cameraID: UUID
    private let fallbackNickname: String
    private let fallbackRole: String
    private let fallbackModelName: String

    public init(session: PhoneCameraSession) {
        self.session = session
        self.cameraID = session.cameraID
        self.fallbackNickname = session.camera.nickname
        self.fallbackRole = session.camera.role
        self.fallbackModelName = session.camera.modelName
    }

    public var nickname: String { session?.camera.nickname ?? fallbackNickname }
    public var role: String { session?.camera.role ?? fallbackRole }
    public var modelName: String { session?.camera.modelName ?? fallbackModelName }
    public var linkStatus: CameraLinkStatus { session?.linkStatus ?? .disconnected }
    public var linkHealth: LinkHealth { session?.linkMetrics.health ?? .offline }
    public var recordingState: RecordingState { session?.telemetry.recording ?? .unknown }
    public var capabilities: [CameraCapability: CapabilitySupport] { session?.camera.capabilities ?? [:] }
    public var availableOpticalLenses: [OpticalLens] { [] }
    public var activeOpticalLens: OpticalLens? { nil }

    @discardableResult
    public func selectOpticalLens(_ lens: OpticalLens) async -> Bool {
        false
    }
}

/// Fixed guardrails governing `LiveDirectorService`.
public struct LiveDirectorGuardrails: Codable, Equatable, Hashable, Sendable {
    /// Minimum seconds between non-safety angle switches (returning/falling back to wide safety is never throttled).
    public var minimumDwellSeconds: TimeInterval
    /// When `true` and a take is actively rolling, refuses cutting to cameras that are not confirmed `.recording`.
    public var requireTargetRecordingWhenTakeActive: Bool
    /// Permits optical lens changes on non-safety cameras with hardware-verified `.switchLensOrZoom`.
    public var allowOpticalLensSwitching: Bool

    public init(
        minimumDwellSeconds: TimeInterval = 0,
        requireTargetRecordingWhenTakeActive: Bool = true,
        allowOpticalLensSwitching: Bool = true
    ) {
        self.minimumDwellSeconds = max(0, minimumDwellSeconds.isFinite ? minimumDwellSeconds : 0)
        self.requireTargetRecordingWhenTakeActive = requireTargetRecordingWhenTakeActive
        self.allowOpticalLensSwitching = allowOpticalLensSwitching
    }
}

/// Typed reason a live director action was blocked or triggered a wide-safety fallback.
public enum LiveDirectorBlockReason: Equatable, Hashable, Sendable {
    case inactive
    case paused
    case switchInFlight
    case stateChangedDuringSwitch
    case missingWideSafetyAngle
    case cannotClearSafetyLockWhileActive
    case safetyLockEngaged
    case safetyWideCameraUnhealthy(String)
    case targetNotFound
    case targetOffline
    case targetRecordingStateUnknown
    case targetNotRecording
    case targetLinkUnhealthy
    case dwellTimeNotElapsed(remainingSeconds: Double)
    case safetyWideLensLocked
    case lensSwitchingDisabled
    case lensCapabilityUnverified
    case lensUnsupported(String)
    case lensSwitchRejected(String)

    public var summary: String {
        switch self {
        case .inactive:
            "Live Director is inactive."
        case .paused:
            "Live Director is paused."
        case .switchInFlight:
            "Another live angle switch is already in flight."
        case .stateChangedDuringSwitch:
            "Live Director state changed while waiting for camera response — switch cancelled."
        case .missingWideSafetyAngle:
            "Designate at least one healthy wide safety camera first."
        case .cannotClearSafetyLockWhileActive:
            "Cannot clear the wide safety lock while Live Director is active."
        case .safetyLockEngaged:
            "Wide safety lock is engaged — switching away is blocked."
        case .safetyWideCameraUnhealthy(let detail):
            "Wide safety camera is unhealthy (\(detail)) — switching away is blocked."
        case .targetNotFound:
            "Target camera is not in the active show kit."
        case .targetOffline:
            "Target camera is offline."
        case .targetRecordingStateUnknown:
            "Target camera recording state is unknown."
        case .targetNotRecording:
            "Target camera is not confirmed recording."
        case .targetLinkUnhealthy:
            "Target camera link health is degraded or offline."
        case .dwellTimeNotElapsed(let remaining):
            String(format: "Minimum shot dwell active (%.1fs remaining).", max(0, remaining))
        case .safetyWideLensLocked:
            "Locked wide safety camera cannot change framing or lens."
        case .lensSwitchingDisabled:
            "Optical lens switching is disabled by guardrails."
        case .lensCapabilityUnverified:
            "Camera optical lens capability is not hardware-verified."
        case .lensUnsupported(let label):
            "Optical lens \(label) is not available on this camera."
        case .lensSwitchRejected(let label):
            "Camera rejected optical lens switch to \(label)."
        }
    }
}

/// Outcome of one live-director switch or lens request.
public enum LiveDirectorSwitchOutcome: Equatable, Sendable {
    case switched(cue: LiveDirectorCue)
    case fellBackToSafetyWide(
        cue: LiveDirectorCue,
        originalTargetID: UUID,
        fallbackReason: LiveDirectorBlockReason
    )
    case blocked(LiveDirectorBlockReason)

    public var loggedCue: LiveDirectorCue? {
        switch self {
        case .switched(let cue), .fellBackToSafetyWide(let cue, _, _):
            cue
        case .blocked:
            nil
        }
    }

    public var didSwitch: Bool {
        loggedCue != nil
    }

    public var isFallback: Bool {
        if case .fellBackToSafetyWide = self { return true }
        return false
    }

    public var blockReason: LiveDirectorBlockReason? {
        switch self {
        case .blocked(let reason): reason
        case .fellBackToSafetyWide(_, _, let reason): reason
        case .switched: nil
        }
    }
}

/// Non-destructive advisory angle recommendation surfaced in the Live Director UI.
public struct LiveDirectorRecommendation: Equatable, Hashable, Sendable {
    public var targetCameraID: UUID
    public var targetAngleName: String
    public var reason: String
    public var suggestedLens: OpticalLens?
    public var isWideSafetyAngle: Bool

    public init(
        targetCameraID: UUID,
        targetAngleName: String,
        reason: String,
        suggestedLens: OpticalLens? = nil,
        isWideSafetyAngle: Bool
    ) {
        self.targetCameraID = targetCameraID
        self.targetAngleName = targetAngleName
        self.reason = reason
        self.suggestedLens = suggestedLens
        self.isWideSafetyAngle = isWideSafetyAngle
    }
}

/// Guardrailed Live Director coordinator for Phase 3 live shoots.
///
/// Enforces three non-negotiable safety invariants:
/// 1. **Structural no-stop guarantee**: communicates with cameras exclusively through
///    `LiveDirectorCameraEndpoint`, which contains no stop-recording or disconnect methods.
/// 2. **Mandatory wide safety angle**: cannot activate without a designated healthy wide safety
///    camera, cannot clear the safety lock while active, never alters the wide safety camera's
///    lens/framing, and blocks leaving safety when `isSafetyLockEngaged` is on or when the wide
///    safety camera itself becomes unhealthy.
/// 3. **Fail-safe fallback & audit trail**: rejects or falls back to the wide safety angle whenever
///    a target camera is offline, unhealthy, or has `.unknown` recording state, serializes
///    in-flight switches with post-`await` guardrail re-validation, and logs every switching cue
///    into `ShowTakeSidecar` / `take.fcpxml`.
@MainActor
@Observable
public final class LiveDirectorService {
    public private(set) var isActive: Bool = false
    public private(set) var isPaused: Bool = false
    public private(set) var isSwitchInFlight: Bool = false
    /// When `true`, program angle is pinned to `safetyWideCameraID` and switching away is blocked.
    public private(set) var isSafetyLockEngaged: Bool = false
    public private(set) var safetyWideCameraID: UUID?
    public private(set) var activeProgramCameraID: UUID?
    public var guardrails: LiveDirectorGuardrails
    public private(set) var loggedCues: [LiveDirectorCue] = []
    public private(set) var lastOutcome: LiveDirectorSwitchOutcome?
    public private(set) var currentRecommendation: LiveDirectorRecommendation?
    public private(set) var lastSwitchDate: Date?

    @ObservationIgnored private var lastSwitchMonotonic: MonotonicInstant?
    @ObservationIgnored private var stateEpoch: UInt64 = 0
    @ObservationIgnored private let endpointsProvider: @MainActor () -> [any LiveDirectorCameraEndpoint]
    @ObservationIgnored private let activeTakeStartProvider: @MainActor () -> Date?
    @ObservationIgnored private let prepareTakeBeforeCut: (@MainActor () -> Void)?
    @ObservationIgnored private let onCueLogged: (@MainActor (LiveDirectorCue) -> Void)?
    @ObservationIgnored private let onCueRemoved: (@MainActor (UUID) -> Void)?
    @ObservationIgnored private let dateNow: @Sendable () -> Date
    @ObservationIgnored private let monotonicNow: @Sendable () -> MonotonicInstant

    public init(
        guardrails: LiveDirectorGuardrails = LiveDirectorGuardrails(),
        endpointsProvider: @escaping @MainActor () -> [any LiveDirectorCameraEndpoint],
        activeTakeStartProvider: @escaping @MainActor () -> Date? = { nil },
        prepareTakeBeforeCut: (@MainActor () -> Void)? = nil,
        onCueLogged: (@MainActor (LiveDirectorCue) -> Void)? = nil,
        onCueRemoved: (@MainActor (UUID) -> Void)? = nil,
        dateNow: @escaping @Sendable () -> Date = Date.init,
        monotonicNow: @escaping @Sendable () -> MonotonicInstant = MonotonicInstant.now
    ) {
        self.guardrails = guardrails
        self.endpointsProvider = endpointsProvider
        self.activeTakeStartProvider = activeTakeStartProvider
        self.prepareTakeBeforeCut = prepareTakeBeforeCut
        self.onCueLogged = onCueLogged
        self.onCueRemoved = onCueRemoved
        self.dateNow = dateNow
        self.monotonicNow = monotonicNow
    }

    public var endpoints: [any LiveDirectorCameraEndpoint] {
        endpointsProvider()
    }

    public var isTakeRolling: Bool {
        activeTakeStartProvider() != nil
    }

    public var safetyWideEndpoint: (any LiveDirectorCameraEndpoint)? {
        guard let safetyWideCameraID else { return nil }
        return endpoint(for: safetyWideCameraID)
    }

    public var activeProgramEndpoint: (any LiveDirectorCameraEndpoint)? {
        guard let activeProgramCameraID else { return nil }
        return endpoint(for: activeProgramCameraID)
    }

    /// Selects the best default wide safety camera (prefers role containing `"wide"`, then
    /// Pocket 3 per `docs/design.md`, then any healthy non-unknown connected camera).
    public func suggestedSafetyWideCameraID() -> UUID? {
        let all = endpoints
        let takeRolling = isTakeRolling
        let healthy = all.filter {
            validateEndpoint($0, isTakeRolling: takeRolling) == nil
        }
        if let wideRole = healthy.first(where: { $0.role.localizedCaseInsensitiveContains("wide") }) {
            return wideRole.cameraID
        }
        if let pocket3 = healthy.first(where: { $0.modelName.localizedCaseInsensitiveContains("pocket 3") }) {
            return pocket3.cameraID
        }
        return healthy.first?.cameraID
    }

    /// Activates Live Director while locking at least one healthy wide safety camera.
    /// Returns `nil` on success, or the `LiveDirectorBlockReason` if no healthy wide safety angle exists.
    @discardableResult
    public func activate(
        safetyWideCameraID preferredID: UUID? = nil,
        engageSafetyLock: Bool = false
    ) -> LiveDirectorBlockReason? {
        let candidateID = preferredID ?? self.safetyWideCameraID ?? suggestedSafetyWideCameraID()
        guard let candidateID, let candidate = endpoint(for: candidateID) else {
            let reason: LiveDirectorBlockReason = preferredID == nil ? .missingWideSafetyAngle : .targetNotFound
            lastOutcome = .blocked(reason)
            return reason
        }
        if let problem = validateEndpoint(candidate, isTakeRolling: isTakeRolling) {
            let reason = LiveDirectorBlockReason.safetyWideCameraUnhealthy(problem.summary)
            lastOutcome = .blocked(reason)
            return reason
        }

        stateEpoch &+= 1
        safetyWideCameraID = candidateID
        activeProgramCameraID = candidateID
        isActive = true
        isPaused = false
        isSafetyLockEngaged = engageSafetyLock
        lastSwitchDate = nil
        lastSwitchMonotonic = nil
        lastOutcome = nil
        return nil
    }

    /// Deactivates Live Director cleanly. Never touches any camera recording state.
    public func deactivate() {
        stateEpoch &+= 1
        isActive = false
        isPaused = false
        isSafetyLockEngaged = false
        currentRecommendation = nil
    }

    /// One-tap operator pause: halts live switching while keeping the wide safety lock intact.
    public func pause() {
        guard isActive else { return }
        stateEpoch &+= 1
        isPaused = true
    }

    /// Resumes Live Director after an operator pause.
    public func resume() {
        guard isActive else { return }
        stateEpoch &+= 1
        isPaused = false
    }

    /// Handles removal of a camera from the show kit so `safetyWideCameraID` never dangles.
    /// Never stops recording on any camera.
    public func handleCameraRemoved(_ cameraID: UUID) {
        stateEpoch &+= 1
        if safetyWideCameraID == cameraID {
            safetyWideCameraID = nil
            if isActive {
                if let replacement = suggestedSafetyWideCameraID(),
                   let replacementEndpoint = endpoint(for: replacement)
                {
                    safetyWideCameraID = replacement
                    if activeProgramCameraID == cameraID || isSafetyLockEngaged {
                        _ = recordCue(
                            target: replacementEndpoint,
                            reason: "Wide safety reassigned after camera removal",
                            isWideSafetyFallback: true,
                            requestedLensLabel: nil
                        )
                    }
                } else {
                    deactivate()
                    activeProgramCameraID = nil
                    lastOutcome = .blocked(.missingWideSafetyAngle)
                }
            }
        } else if activeProgramCameraID == cameraID {
            activeProgramCameraID = safetyWideCameraID
        }
    }

    /// Engages or releases the hard wide-safety lock hold. When engaged while active, blocks any
    /// switch away from `safetyWideCameraID`, and returns program to the wide safety camera ONLY
    /// if that camera is currently healthy (never blindly cutting onto an offline/unhealthy body).
    @discardableResult
    public func setSafetyLockEngaged(_ engaged: Bool, reason: String = "Safety wide lock engaged") -> LiveDirectorCue? {
        guard isActive else {
            isSafetyLockEngaged = false
            return nil
        }
        stateEpoch &+= 1
        isSafetyLockEngaged = engaged
        guard engaged else { return nil }

        prepareTakeBeforeCut?()

        guard let safetyID = safetyWideCameraID, let safetyEndpoint = endpoint(for: safetyID) else {
            lastOutcome = .blocked(.missingWideSafetyAngle)
            return nil
        }
        if let problem = validateEndpoint(safetyEndpoint, isTakeRolling: isTakeRolling) {
            lastOutcome = .blocked(.safetyWideCameraUnhealthy(problem.summary))
            return nil
        }
        guard activeProgramCameraID != safetyID else {
            lastOutcome = nil
            return nil
        }
        let cue = recordCue(
            target: safetyEndpoint,
            reason: normalizedReason(reason, fallback: "Safety wide lock engaged"),
            isWideSafetyFallback: true,
            requestedLensLabel: nil
        )
        lastOutcome = .switched(cue: cue)
        return cue
    }

    /// Updates the designated wide safety camera. Clearing (`nil`) is strictly refused while active,
    /// and reassigning while active requires a healthy non-unknown camera (logging a cue if program
    /// changes while safety lock is engaged).
    @discardableResult
    public func setSafetyWideCamera(_ cameraID: UUID?) -> LiveDirectorBlockReason? {
        guard let cameraID else {
            if isActive {
                let reason = LiveDirectorBlockReason.cannotClearSafetyLockWhileActive
                lastOutcome = .blocked(reason)
                return reason
            }
            stateEpoch &+= 1
            safetyWideCameraID = nil
            return nil
        }
        guard let candidate = endpoint(for: cameraID) else {
            let reason = LiveDirectorBlockReason.targetNotFound
            lastOutcome = .blocked(reason)
            return reason
        }
        if isActive, let problem = validateEndpoint(candidate, isTakeRolling: isTakeRolling) {
            let reason = LiveDirectorBlockReason.safetyWideCameraUnhealthy(problem.summary)
            lastOutcome = .blocked(reason)
            return reason
        }
        stateEpoch &+= 1
        safetyWideCameraID = cameraID
        if isSafetyLockEngaged && isActive && activeProgramCameraID != cameraID {
            let cue = recordCue(
                target: candidate,
                reason: "Wide safety angle reassigned",
                isWideSafetyFallback: true,
                requestedLensLabel: nil
            )
            lastOutcome = .switched(cue: cue)
        }
        return nil
    }

    /// Requests a live program switch to `targetCameraID` with optional optical lens selection.
    ///
    /// - Serializes concurrent switches (`isSwitchInFlight`) and re-validates every safety
    ///   invariant AFTER any `await` lens command completes so pause/deactivate/safety-lock/health
    ///   changes during suspension can never be bypassed.
    /// - When `allowWideSafetyFallback` is `true` and a non-safety target is offline/unknown/unhealthy,
    ///   automatically falls back to the locked wide safety angle and logs a fallback cue.
    @discardableResult
    public func requestAngleSwitch(
        to targetCameraID: UUID,
        reason: String,
        requestedLens: OpticalLens? = nil,
        allowWideSafetyFallback: Bool = true
    ) async -> LiveDirectorSwitchOutcome {
        guard !isSwitchInFlight else {
            return recordOutcome(.blocked(.switchInFlight))
        }
        isSwitchInFlight = true
        defer { isSwitchInFlight = false }

        guard isActive else {
            return recordOutcome(.blocked(.inactive))
        }
        guard !isPaused else {
            return recordOutcome(.blocked(.paused))
        }
        guard let safetyID = safetyWideCameraID, let safetyEndpoint = endpoint(for: safetyID) else {
            return recordOutcome(.blocked(.missingWideSafetyAngle))
        }

        // Anchor any individually started rolling take BEFORE reading activeTakeStartProvider()
        // so recording-aware guardrails and elapsedSeconds are accurate for ordinary director cuts too.
        prepareTakeBeforeCut?()

        let entryEpoch = stateEpoch
        let entryTakeStart = activeTakeStartProvider()
        let takeRolling = entryTakeStart != nil
        let cleanReason = normalizedReason(reason, fallback: "Operator cue")

        // Ensure the wide safety net is healthy before ever switching away from it.
        let safetyProblem = validateEndpoint(safetyEndpoint, isTakeRolling: takeRolling)
        if targetCameraID != safetyID, let safetyProblem {
            return recordOutcome(.blocked(.safetyWideCameraUnhealthy(safetyProblem.summary)))
        }

        // Hard safety lock hold: cannot switch away from wide safety angle while engaged.
        if isSafetyLockEngaged && targetCameraID != safetyID {
            return recordOutcome(.blocked(.safetyLockEngaged))
        }

        // Minimum shot dwell time uses monotonic time and applies only to non-safety cuts.
        if targetCameraID != safetyID,
           guardrails.minimumDwellSeconds > 0,
           let lastSwitchMonotonic,
           activeProgramCameraID != targetCameraID
        {
            let elapsed = durationSeconds(monotonicNow() - lastSwitchMonotonic)
            if elapsed < guardrails.minimumDwellSeconds {
                return recordOutcome(
                    .blocked(.dwellTimeNotElapsed(remainingSeconds: guardrails.minimumDwellSeconds - elapsed))
                )
            }
        }

        // Validate target endpoint existence, connectivity, link health, and honest recording state.
        let targetEndpoint = endpoint(for: targetCameraID)
        let targetProblem: LiveDirectorBlockReason? = if let targetEndpoint {
            validateEndpoint(targetEndpoint, isTakeRolling: takeRolling)
        } else {
            .targetNotFound
        }

        if let targetProblem {
            if allowWideSafetyFallback, targetCameraID != safetyID, safetyProblem == nil {
                let fallbackReasonText = "Wide safety fallback (\(targetProblem.summary)) — \(cleanReason)"
                let cue = recordCue(
                    target: safetyEndpoint,
                    reason: fallbackReasonText,
                    isWideSafetyFallback: true,
                    requestedLensLabel: nil
                )
                return recordOutcome(
                    .fellBackToSafetyWide(
                        cue: cue,
                        originalTargetID: targetCameraID,
                        fallbackReason: targetProblem
                    )
                )
            }
            return recordOutcome(.blocked(targetProblem))
        }

        guard let targetEndpoint else {
            return recordOutcome(.blocked(.targetNotFound))
        }

        // Capability-gated optical lens actuation (strictly forbidden on the locked wide safety camera).
        if let requestedLens {
            if let lensProblem = await applyGuardrailedLensSwitch(
                requestedLens,
                on: targetEndpoint,
                safetyID: safetyID
            ) {
                return recordOutcome(.blocked(lensProblem))
            }

            // Post-await re-validation: operator pause/deactivate/safety-lock or camera health drops
            // that occurred while awaiting the lens ACK must strictly block the pending cut.
            guard isActive else { return recordOutcome(.blocked(.inactive)) }
            guard !isPaused else { return recordOutcome(.blocked(.paused)) }
            guard stateEpoch == entryEpoch else {
                return recordOutcome(.blocked(.stateChangedDuringSwitch))
            }
            guard activeTakeStartProvider() == entryTakeStart else {
                return recordOutcome(.blocked(.stateChangedDuringSwitch))
            }
            guard let postSafetyID = safetyWideCameraID,
                  postSafetyID == safetyID,
                  let postSafety = endpoint(for: postSafetyID)
            else {
                return recordOutcome(.blocked(.missingWideSafetyAngle))
            }
            let postRolling = isTakeRolling
            if isSafetyLockEngaged && targetCameraID != postSafetyID {
                return recordOutcome(.blocked(.safetyLockEngaged))
            }
            if targetCameraID != postSafetyID,
               let postSafetyProblem = validateEndpoint(postSafety, isTakeRolling: postRolling)
            {
                return recordOutcome(.blocked(.safetyWideCameraUnhealthy(postSafetyProblem.summary)))
            }
            guard let postTarget = endpoint(for: targetCameraID) else {
                return recordOutcome(.blocked(.targetNotFound))
            }
            if let postTargetProblem = validateEndpoint(postTarget, isTakeRolling: postRolling) {
                if allowWideSafetyFallback, targetCameraID != postSafetyID {
                    let fallbackReasonText = "Wide safety fallback (\(postTargetProblem.summary)) — \(cleanReason)"
                    let cue = recordCue(
                        target: postSafety,
                        reason: fallbackReasonText,
                        isWideSafetyFallback: true,
                        requestedLensLabel: nil
                    )
                    return recordOutcome(
                        .fellBackToSafetyWide(
                            cue: cue,
                            originalTargetID: targetCameraID,
                            fallbackReason: postTargetProblem
                        )
                    )
                }
                return recordOutcome(.blocked(postTargetProblem))
            }
        }

        let cue = recordCue(
            target: targetEndpoint,
            reason: cleanReason,
            isWideSafetyFallback: false,
            requestedLensLabel: requestedLens?.displayLabel
        )
        return recordOutcome(.switched(cue: cue))
    }

    /// Requests an optical lens change on a non-safety camera while enforcing all live-director
    /// guardrails (wide safety camera lens is permanently locked; capability must be `.confirmed`).
    @discardableResult
    public func requestLensChange(
        on cameraID: UUID,
        to lens: OpticalLens,
        reason: String
    ) async -> LiveDirectorSwitchOutcome {
        await requestAngleSwitch(
            to: cameraID,
            reason: reason,
            requestedLens: lens,
            allowWideSafetyFallback: false
        )
    }

    /// Computes a non-destructive angle recommendation for the live-director UI without executing a cut.
    /// Respects safety-camera health so it never recommends a cut guaranteed to be blocked.
    @discardableResult
    public func recommendNextAngle(
        preferring preferredCameraID: UUID? = nil,
        reason: String? = nil
    ) -> LiveDirectorRecommendation? {
        let takeRolling = isTakeRolling
        let all = endpoints
        guard !all.isEmpty else {
            currentRecommendation = nil
            return nil
        }

        let safetyHealthy = safetyWideEndpoint.map { validateEndpoint($0, isTakeRolling: takeRolling) == nil } ?? false

        if isSafetyLockEngaged {
            guard safetyHealthy, let safetyEndpoint = safetyWideEndpoint else {
                currentRecommendation = nil
                return nil
            }
            let rec = LiveDirectorRecommendation(
                targetCameraID: safetyEndpoint.cameraID,
                targetAngleName: safetyEndpoint.angleDisplayName,
                reason: "Wide safety lock engaged",
                suggestedLens: nil,
                isWideSafetyAngle: true
            )
            currentRecommendation = rec
            return rec
        }

        // Without a healthy wide safety net, never recommend cutting away to a non-safety angle.
        guard safetyHealthy, let safetyEndpoint = safetyWideEndpoint else {
            currentRecommendation = nil
            return nil
        }

        if let preferredCameraID,
           let preferred = endpoint(for: preferredCameraID),
           validateEndpoint(preferred, isTakeRolling: takeRolling) == nil
        {
            let rec = LiveDirectorRecommendation(
                targetCameraID: preferred.cameraID,
                targetAngleName: preferred.angleDisplayName,
                reason: normalizedReason(reason ?? "", fallback: "Recommended alternate angle"),
                suggestedLens: nil,
                isWideSafetyAngle: preferred.cameraID == safetyWideCameraID
            )
            currentRecommendation = rec
            return rec
        }

        let healthy = all.filter { validateEndpoint($0, isTakeRolling: takeRolling) == nil }
        if let alternate = healthy.first(where: { $0.cameraID != activeProgramCameraID && $0.cameraID != safetyWideCameraID }) {
            let rec = LiveDirectorRecommendation(
                targetCameraID: alternate.cameraID,
                targetAngleName: alternate.angleDisplayName,
                reason: normalizedReason(reason ?? "", fallback: "Healthy secondary angle ready"),
                suggestedLens: nil,
                isWideSafetyAngle: false
            )
            currentRecommendation = rec
            return rec
        }

        let rec = LiveDirectorRecommendation(
            targetCameraID: safetyEndpoint.cameraID,
            targetAngleName: safetyEndpoint.angleDisplayName,
            reason: normalizedReason(reason ?? "", fallback: "Hold wide safety angle"),
            suggestedLens: nil,
            isWideSafetyAngle: true
        )
        currentRecommendation = rec
        return rec
    }

    /// Clears the in-memory cue log between takes (does not alter previously saved sidecars).
    public func clearCueLog() {
        stateEpoch &+= 1
        loggedCues.removeAll()
        lastSwitchDate = nil
        lastSwitchMonotonic = nil
    }

    /// Logs a non-destructive switcher cut decision produced by `VirtualLiveSwitcherService`
    /// while enforcing live-director guardrails (recording state, link health, wide safety lock,
    /// safety camera health, pause, and minimum dwell) and anchoring any individually started take
    /// before calculating latency-compensated timestamps.
    @discardableResult
    public func logSwitcherCut(
        to targetCameraID: UUID,
        previousProgramCameraID: UUID?,
        transitionStyle: LiveDirectorTransitionStyle,
        transitionDurationSeconds: Double?,
        latencyOffsetSeconds: Double,
        reason: String,
        isWideSafetyFallback: Bool = false
    ) -> LiveDirectorSwitchOutcome {
        guard !isSwitchInFlight else {
            return recordOutcome(.blocked(.switchInFlight))
        }
        if isActive && isPaused {
            return recordOutcome(.blocked(.paused))
        }
        guard let targetEndpoint = endpoint(for: targetCameraID) else {
            return recordOutcome(.blocked(.targetNotFound))
        }
        if isSafetyLockEngaged {
            guard let safetyID = safetyWideCameraID else {
                return recordOutcome(.blocked(.missingWideSafetyAngle))
            }
            if targetCameraID != safetyID {
                return recordOutcome(.blocked(.safetyLockEngaged))
            }
        }

        // Anchor any individually started rolling take BEFORE evaluating recording-aware guardrails
        // and BEFORE computing the latency-compensated cut timestamp.
        prepareTakeBeforeCut?()

        let takeStart = activeTakeStartProvider()
        let takeRolling = takeStart != nil

        // Ensure a wide safety camera is designated when healthy candidates exist; enforce
        // safety camera health whenever cutting away from the designated wide safety angle.
        if safetyWideCameraID == nil, let suggested = suggestedSafetyWideCameraID() {
            safetyWideCameraID = suggested
        }
        if let safetyID = safetyWideCameraID {
            if targetCameraID != safetyID {
                guard let safetyEndpoint = endpoint(for: safetyID) else {
                    return recordOutcome(.blocked(.missingWideSafetyAngle))
                }
                if let safetyProblem = validateEndpoint(safetyEndpoint, isTakeRolling: takeRolling) {
                    return recordOutcome(.blocked(.safetyWideCameraUnhealthy(safetyProblem.summary)))
                }
            }
        } else if isActive {
            return recordOutcome(.blocked(.missingWideSafetyAngle))
        }

        // Enforce minimum shot dwell independently of whether a wide safety camera is currently
        // designated (returning to the designated wide safety angle is never throttled).
        let isReturnToSafety = (safetyWideCameraID != nil && targetCameraID == safetyWideCameraID)
        if !isReturnToSafety,
           guardrails.minimumDwellSeconds > 0,
           let lastSwitchMonotonic,
           activeProgramCameraID != targetCameraID
        {
            let elapsed = durationSeconds(monotonicNow() - lastSwitchMonotonic)
            if elapsed < guardrails.minimumDwellSeconds {
                return recordOutcome(
                    .blocked(.dwellTimeNotElapsed(remainingSeconds: guardrails.minimumDwellSeconds - elapsed))
                )
            }
        }

        // Enforce recording-state, connectivity, and link-health guardrails on the target camera.
        if let targetProblem = validateEndpoint(targetEndpoint, isTakeRolling: takeRolling) {
            return recordOutcome(.blocked(targetProblem))
        }

        let now = dateNow()
        let clampedLatency: Double = {
            guard !latencyOffsetSeconds.isNaN else { return 0 }
            if latencyOffsetSeconds == .infinity { return 2.0 }
            if latencyOffsetSeconds == -.infinity { return 0.0 }
            return min(max(latencyOffsetSeconds, 0.0), 2.0)
        }()
        let rawElapsed: Double
        let compensatedElapsed: Double
        let compensatedTimestamp: Date
        if let takeStart {
            rawElapsed = max(0, now.timeIntervalSince(takeStart))
            compensatedElapsed = max(0, rawElapsed - clampedLatency)
            compensatedTimestamp = takeStart.addingTimeInterval(compensatedElapsed)
        } else {
            rawElapsed = 0
            compensatedElapsed = 0
            compensatedTimestamp = now
        }

        let resolvedDuration: Double? = if transitionStyle == .dissolve {
            min(max(transitionDurationSeconds ?? 0.5, 0.1), 5.0)
        } else {
            nil
        }

        let cleanReason = normalizedReason(
            reason,
            fallback: transitionStyle == .dissolve ? "Live AUTO dissolve" : "Live CUT"
        )
        let cue = LiveDirectorCue(
            timestampUTC: compensatedTimestamp,
            elapsedSeconds: compensatedElapsed,
            targetCameraID: targetEndpoint.cameraID,
            targetAngleName: targetEndpoint.angleDisplayName,
            reason: cleanReason,
            isWideSafetyFallback: isWideSafetyFallback,
            requestedLensLabel: nil,
            transitionStyle: transitionStyle,
            transitionDurationSeconds: resolvedDuration,
            latencyOffsetSeconds: clampedLatency,
            previousProgramCameraID: previousProgramCameraID,
            rawElapsedSeconds: rawElapsed
        )
        activeProgramCameraID = targetEndpoint.cameraID
        lastSwitchDate = now
        lastSwitchMonotonic = monotonicNow()
        loggedCues.append(cue)
        onCueLogged?(cue)
        SessionLogStore.shared.append(
            "switcher",
            "cut style=\(transitionStyle.rawValue) angle=\(targetEndpoint.angleDisplayName) elapsed=\(String(format: "%.2fs", compensatedElapsed)) latency=-\(String(format: "%.2fs", clampedLatency))"
        )
        return recordOutcome(.switched(cue: cue))
    }

    /// Reverts a previously logged switcher cue cleanly by ID, restoring `activeProgramCameraID`
    /// and notifying persistence (`onCueRemoved`) so `show-take.json` and `take.fcpxml` stay in sync.
    @discardableResult
    public func removeLoggedCue(id: UUID, restoredProgramCameraID: UUID?) -> LiveDirectorCue? {
        guard let idx = loggedCues.lastIndex(where: { $0.id == id }) else {
            return nil
        }
        stateEpoch &+= 1
        let removed = loggedCues.remove(at: idx)
        activeProgramCameraID = restoredProgramCameraID ?? loggedCues.last?.targetCameraID ?? safetyWideCameraID
        lastSwitchDate = loggedCues.last?.timestampUTC
        if loggedCues.isEmpty {
            lastSwitchMonotonic = nil
        }
        onCueRemoved?(removed.id)
        SessionLogStore.shared.append(
            "switcher",
            "undo removedAngle=\(removed.targetAngleName) elapsed=\(String(format: "%.2fs", removed.elapsedSeconds))"
        )
        return removed
    }

    // MARK: - Private helpers

    private func endpoint(for cameraID: UUID) -> (any LiveDirectorCameraEndpoint)? {
        endpoints.first(where: { $0.cameraID == cameraID })
    }

    private func validateEndpoint(
        _ endpoint: any LiveDirectorCameraEndpoint,
        isTakeRolling: Bool
    ) -> LiveDirectorBlockReason? {
        guard endpoint.linkStatus.isConnected else {
            return .targetOffline
        }
        guard endpoint.linkHealth == .good || endpoint.linkHealth == .fair else {
            return .targetLinkUnhealthy
        }
        switch endpoint.recordingState {
        case .unknown:
            return .targetRecordingStateUnknown
        case .stopped:
            if isTakeRolling && guardrails.requireTargetRecordingWhenTakeActive {
                return .targetNotRecording
            }
            return nil
        case .recording:
            return nil
        }
    }

    private func applyGuardrailedLensSwitch(
        _ lens: OpticalLens,
        on target: any LiveDirectorCameraEndpoint,
        safetyID: UUID
    ) async -> LiveDirectorBlockReason? {
        if target.cameraID == safetyID {
            return .safetyWideLensLocked
        }
        guard guardrails.allowOpticalLensSwitching else {
            return .lensSwitchingDisabled
        }
        guard target.support(for: .switchLensOrZoom) == .confirmed else {
            return .lensCapabilityUnverified
        }
        guard target.availableOpticalLenses.contains(where: { $0.id == lens.id }) else {
            return .lensUnsupported(lens.displayLabel)
        }
        let applied = await target.selectOpticalLens(lens)
        return applied ? nil : .lensSwitchRejected(lens.displayLabel)
    }

    private func recordCue(
        target: any LiveDirectorCameraEndpoint,
        reason: String,
        isWideSafetyFallback: Bool,
        requestedLensLabel: String?
    ) -> LiveDirectorCue {
        let now = dateNow()
        let elapsed: Double
        if let takeStart = activeTakeStartProvider() {
            elapsed = max(0, now.timeIntervalSince(takeStart))
        } else {
            elapsed = 0
        }
        let cue = LiveDirectorCue(
            timestampUTC: now,
            elapsedSeconds: elapsed,
            targetCameraID: target.cameraID,
            targetAngleName: target.angleDisplayName,
            reason: reason,
            isWideSafetyFallback: isWideSafetyFallback,
            requestedLensLabel: requestedLensLabel
        )
        activeProgramCameraID = target.cameraID
        lastSwitchDate = now
        lastSwitchMonotonic = monotonicNow()
        loggedCues.append(cue)
        onCueLogged?(cue)
        SessionLogStore.shared.append(
            "director",
            "switch angle=\(target.angleDisplayName) fallback=\(isWideSafetyFallback) elapsed=\(String(format: "%.2fs", elapsed)) reason=\(reason)"
        )
        return cue
    }

    private func recordOutcome(_ outcome: LiveDirectorSwitchOutcome) -> LiveDirectorSwitchOutcome {
        lastOutcome = outcome
        return outcome
    }

    private func normalizedReason(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    private func durationSeconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
