import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Single `@MainActor` owner of `UIApplication.shared.isIdleTimerDisabled` across scene lifecycle
/// transitions, system interruptions (Control Center, alerts, Stage Manager focus changes), and
/// full-screen covers.
///
/// Always cycles `false -> true` when asserting or re-asserting wake on foreground activation to
/// defeat the iOS/iPadOS SpringBoard idle-timer desync where UIKit's cached property still reads
/// `true` after a system interruption even though SpringBoard re-enabled Auto-Lock.
@MainActor
public final class ScreenWakeController {
    private let setIdleTimerDisabled: @MainActor (Bool) -> Void
    private let readIdleTimerDisabled: @MainActor () -> Bool
    private let log: (@MainActor (String, ActivityLogSeverity) -> Void)?

    public private(set) var isRequestedAwake = false
    public private(set) var isSceneActive = false
    public private(set) var activeReason: String?
    public private(set) var isAppliedAwake = false
    public private(set) var assertCount = 0
    public private(set) var watchdogRecoveryCount = 0

    public init(
        setIdleTimerDisabled: @escaping @MainActor (Bool) -> Void,
        readIdleTimerDisabled: @escaping @MainActor () -> Bool,
        log: (@MainActor (String, ActivityLogSeverity) -> Void)? = nil
    ) {
        self.setIdleTimerDisabled = setIdleTimerDisabled
        self.readIdleTimerDisabled = readIdleTimerDisabled
        self.log = log
    }

    #if canImport(UIKit)
    public convenience init(log: (@MainActor (String, ActivityLogSeverity) -> Void)? = nil) {
        self.init(
            setIdleTimerDisabled: { UIApplication.shared.isIdleTimerDisabled = $0 },
            readIdleTimerDisabled: { UIApplication.shared.isIdleTimerDisabled },
            log: log
        )
    }
    #endif

    /// Synchronizes desired wake state and scene activity.
    public func update(shouldKeepAwake: Bool, sceneActive: Bool, reason: String? = nil) {
        isRequestedAwake = shouldKeepAwake
        isSceneActive = sceneActive
        activeReason = shouldKeepAwake ? reason : nil

        let target = shouldKeepAwake && sceneActive
        if target {
            if !isAppliedAwake {
                assertWakeWithSpringBoardRefresh(reason: reason, isRecovery: false)
            } else if !readIdleTimerDisabled() {
                assertWakeWithSpringBoardRefresh(reason: reason, isRecovery: true)
            }
        } else if isAppliedAwake || readIdleTimerDisabled() {
            releaseWake(reason: sceneActive ? "idle" : "inactive")
        }
    }

    /// Re-asserts the wake lock after `didBecomeActive` / `UIScene.didActivate` with an explicit
    /// `false -> true` cycle so SpringBoard always receives a fresh assertion.
    public func reassertIfNeededForForegroundActivation() {
        isSceneActive = true
        guard isRequestedAwake else {
            if isAppliedAwake || readIdleTimerDisabled() {
                releaseWake(reason: "idle")
            }
            return
        }
        assertWakeWithSpringBoardRefresh(reason: activeReason, isRecovery: false)
    }

    /// Releases the wake lock on `willResignActive` so returning to active always executes a clean
    /// rising assertion.
    public func handleWillResignActive() {
        isSceneActive = false
        if isAppliedAwake || readIdleTimerDisabled() {
            releaseWake(reason: "resign-active")
        }
    }

    /// Periodic foreground watchdog: if UIKit or AVFoundation cleared `isIdleTimerDisabled` behind
    /// our back while StageCam is actively working, immediately re-asserts it.
    public func verifyWhileActive() {
        guard isRequestedAwake, isSceneActive else { return }
        if !isAppliedAwake || !readIdleTimerDisabled() {
            assertWakeWithSpringBoardRefresh(reason: activeReason, isRecovery: true)
        }
    }

    /// Releases the wake lock when the primary scene disappears.
    public func retire() {
        isRequestedAwake = false
        isSceneActive = false
        activeReason = nil
        if isAppliedAwake || readIdleTimerDisabled() {
            releaseWake(reason: "retired")
        }
    }

    private func assertWakeWithSpringBoardRefresh(reason: String?, isRecovery: Bool) {
        setIdleTimerDisabled(false)
        setIdleTimerDisabled(true)
        isAppliedAwake = true
        assertCount += 1
        let label = reason ?? "working"
        if isRecovery {
            watchdogRecoveryCount += 1
            log?("screenWake watchdog restored idleTimerDisabled=true reason=\(label)", .warning)
        } else {
            log?("screenWake idleTimerDisabled=true reason=\(label)", .info)
        }
    }

    private func releaseWake(reason: String) {
        setIdleTimerDisabled(false)
        isAppliedAwake = false
        log?("screenWake idleTimerDisabled=false reason=\(reason)", .info)
    }
}
