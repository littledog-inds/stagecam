import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Injectable driver seam wrapping `UIApplication.shared.beginBackgroundTask` on iOS/iPadOS
/// and providing a safe no-op on macOS host tests (or a deterministic spy in unit tests).
public protocol BackgroundTaskDriver: Sendable {
    func beginTask(name: String, expirationHandler: @escaping @Sendable () -> Void) -> UInt
    func endTask(_ identifier: UInt)
}

/// Production driver backed by `UIApplication.shared.beginBackgroundTask` on UIKit platforms
/// and a safe no-op on macOS.
public final class SystemBackgroundTaskDriver: BackgroundTaskDriver, @unchecked Sendable {
    public static let shared = SystemBackgroundTaskDriver()

    #if canImport(UIKit)
    private let lock = NSLock()
    private var nextSyntheticID: UInt = 1
    private var pendingBegin: Set<UInt> = []
    private var activeTaskIDs: [UInt: UIBackgroundTaskIdentifier] = [:]
    private var endedBeforeBegin: Set<UInt> = []
    #endif

    private init() {}

    public func beginTask(name: String, expirationHandler: @escaping @Sendable () -> Void) -> UInt {
        #if canImport(UIKit)
        if Thread.isMainThread {
            let uiTaskID = MainActor.assumeIsolated {
                UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expirationHandler)
            }
            guard uiTaskID != .invalid else { return 0 }
            return lock.withLock {
                let id = allocateIDLocked()
                activeTaskIDs[id] = uiTaskID
                return id
            }
        } else {
            // Non-main-thread callers acquire asynchronously on MainActor without risking a
            // main-thread deadlock. If `endTask` arrives before begin runs, the acquired UIKit
            // task is ended immediately so no background task ever leaks.
            let id: UInt = lock.withLock {
                let allocated = allocateIDLocked()
                pendingBegin.insert(allocated)
                return allocated
            }
            Task { @MainActor [self] in
                let cancelledBeforeStart: Bool = self.lock.withLock {
                    if self.endedBeforeBegin.remove(id) != nil {
                        self.pendingBegin.remove(id)
                        return true
                    }
                    return false
                }
                if cancelledBeforeStart { return }
                let uiTaskID = UIApplication.shared.beginBackgroundTask(
                    withName: name,
                    expirationHandler: expirationHandler
                )
                guard uiTaskID != .invalid else {
                    self.lock.withLock {
                        _ = self.pendingBegin.remove(id)
                        _ = self.endedBeforeBegin.remove(id)
                    }
                    return
                }
                let shouldEndImmediately: Bool = self.lock.withLock {
                    self.pendingBegin.remove(id)
                    if self.endedBeforeBegin.remove(id) != nil {
                        return true
                    }
                    self.activeTaskIDs[id] = uiTaskID
                    return false
                }
                if shouldEndImmediately {
                    UIApplication.shared.endBackgroundTask(uiTaskID)
                }
            }
            return id
        }
        #else
        return 0
        #endif
    }

    public func endTask(_ identifier: UInt) {
        #if canImport(UIKit)
        guard identifier != 0 else { return }
        let uiTaskID: UIBackgroundTaskIdentifier? = lock.withLock {
            if let existing = activeTaskIDs.removeValue(forKey: identifier) {
                return existing
            }
            if pendingBegin.contains(identifier) {
                endedBeforeBegin.insert(identifier)
            }
            return nil
        }
        guard let uiTaskID, uiTaskID != .invalid else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                UIApplication.shared.endBackgroundTask(uiTaskID)
            }
        } else {
            Task { @MainActor in
                UIApplication.shared.endBackgroundTask(uiTaskID)
            }
        }
        #else
        _ = identifier
        #endif
    }

    #if canImport(UIKit)
    private func allocateIDLocked() -> UInt {
        let id = nextSyntheticID
        nextSyntheticID &+= 1
        if nextSyntheticID == 0 { nextSyntheticID = 1 }
        return id
    }
    #endif
}

/// Thread-safe RAII background-task assertion protecting in-flight clip offloads, metadata
/// remuxes, recording finalization, and take sidecar writes against immediate iOS suspension.
///
/// - `end()` is idempotent and also invoked in `deinit` as a safety net.
/// - Expiration invokes `onExpire` at most once and always calls `endTask` promptly so iOS never
///   terminates the app for an unended background task.
/// - Never stops any camera recording.
public final class BackgroundTaskAssertion: @unchecked Sendable {
    private let lock = NSLock()
    private let driver: any BackgroundTaskDriver
    private var identifier: UInt = 0
    private var isEnded = false
    private var didExpire = false
    private var onExpire: (@Sendable () -> Void)?

    public var isActive: Bool {
        lock.withLock { !isEnded && identifier != 0 }
    }

    public var hasExpired: Bool {
        lock.withLock { didExpire }
    }

    private init(driver: any BackgroundTaskDriver, onExpire: (@Sendable () -> Void)?) {
        self.driver = driver
        self.onExpire = onExpire
    }

    /// Acquires a background task assertion. Always call `end()` (typically via `defer`) when
    /// the protected operation finishes.
    public static func begin(
        name: String,
        driver: any BackgroundTaskDriver = SystemBackgroundTaskDriver.shared,
        onExpire: (@Sendable () -> Void)? = nil
    ) -> BackgroundTaskAssertion {
        let assertion = BackgroundTaskAssertion(driver: driver, onExpire: onExpire)
        let id = driver.beginTask(name: name) { [weak assertion] in
            assertion?.handleExpiration()
        }
        let shouldEndImmediately: Bool = assertion.lock.withLock {
            if assertion.isEnded {
                return id != 0
            }
            assertion.identifier = id
            return false
        }
        if shouldEndImmediately {
            driver.endTask(id)
        }
        return assertion
    }

    /// Ends the background task assertion. Idempotent and safe to call from any thread.
    public func end() {
        let idToEnd: UInt = lock.withLock {
            guard !isEnded else { return 0 }
            isEnded = true
            onExpire = nil
            let current = identifier
            identifier = 0
            return current
        }
        if idToEnd != 0 {
            driver.endTask(idToEnd)
        }
    }

    private func handleExpiration() {
        let (handler, idToEnd): ((@Sendable () -> Void)?, UInt) = lock.withLock {
            guard !isEnded, !didExpire else { return (nil, 0) }
            didExpire = true
            isEnded = true
            let callback = onExpire
            onExpire = nil
            let current = identifier
            identifier = 0
            return (callback, current)
        }
        handler?()
        if idToEnd != 0 {
            driver.endTask(idToEnd)
        }
    }

    deinit {
        end()
    }
}

/// Manages `UIApplication.shared.beginBackgroundTask` assertions for Camera Node recording
/// finalization (both explicit `stopRecording()` finalization and iOS background entry while
/// recording or finalizing).
///
/// Hard safety invariant:
/// - Expiration cleanly ends the background task assertion without ever calling `stopRecording()`
///   on an active take.
@MainActor
public final class RecordingFinalizationBackgroundGuard {
    private let driver: any BackgroundTaskDriver
    private let onExpired: (@MainActor () -> Void)?
    private var assertion: BackgroundTaskAssertion?

    public var isProtectingFinalization: Bool {
        assertion?.isActive == true
    }

    public init(
        driver: any BackgroundTaskDriver = SystemBackgroundTaskDriver.shared,
        onExpired: (@MainActor () -> Void)? = nil
    ) {
        self.driver = driver
        self.onExpired = onExpired
    }

    /// Acquires (or retains an already-active) background task assertion to protect movie file
    /// finalization. Idempotent while already active so Stop + background entry never double-acquire.
    public func beginProtectionIfNeeded(reason: String) {
        if let existing = assertion, existing.isActive {
            return
        }
        assertion?.end()
        let newAssertion = BackgroundTaskAssertion.begin(
            name: "StageCam.RecordingFinalization.\(reason)",
            driver: driver
        ) { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleExpiration()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleExpiration()
                }
            }
        }
        assertion = newAssertion
    }

    /// Ends any active finalization background task assertion cleanly (called on recording finish
    /// or when returning to foreground while no stop/finalization is pending).
    public func endProtection() {
        assertion?.end()
        assertion = nil
    }

    private func handleExpiration() {
        // Hard safety rule: NEVER stop an active recording on expiration. `BackgroundTaskAssertion`
        // already ends the UIKit background task; clear our reference and invoke diagnostics only.
        assertion = nil
        onExpired?()
    }
}
