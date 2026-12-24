import Foundation
import OpenCineCore
import OpenCineDJI

/// Identifies an awaiting DUML command reply by `(cmdSet, cmdId, seq)`.
internal struct DJIPendingReplyKey: Hashable, Sendable {
    let cmdSet: UInt8
    let cmdId: UInt8
    let seq: UInt16
}

/// Decoded DUML command reply delivered to a pending setting/control waiter.
internal struct DJIPendingSettingReply: Sendable {
    let reply: CameraReply
    let payload: [UInt8]
    let frame: Duml.Frame
}

/// Single-shot `@MainActor` continuation waiter table replacing 10 ms `MainActor` reply polling.
///
/// Guarantees:
/// - Every registered waiter resumes its `CheckedContinuation` at most ONCE across reply delivery,
///   timeout expiration, task cancellation, disconnect/teardown (`retireAll()`), or recording-state
///   invalidation (`retireRecordingSensitive()`).
/// - All waiter table mutations and continuation resumptions run on `@MainActor`, preventing data
///   races and double-resumes on Swift 6.2.
@MainActor
internal final class DJIReplyWaiter<Key: Hashable & Sendable, Value: Sendable> {
    internal enum WaitOutcome: Sendable {
        case replied(Value)
        case timedOut
        case retired
        case cancelled
    }

    @MainActor
    private final class PendingEntry {
        var continuation: CheckedContinuation<WaitOutcome, Never>?
        var timeoutTask: Task<Void, Never>?
        var resolvedOutcome: WaitOutcome?
        let isRetiredOnRecordingTransition: Bool

        init(isRetiredOnRecordingTransition: Bool) {
            self.isRetiredOnRecordingTransition = isRetiredOnRecordingTransition
        }

        func resolve(_ outcome: WaitOutcome) {
            guard resolvedOutcome == nil else { return }
            resolvedOutcome = outcome
            timeoutTask?.cancel()
            timeoutTask = nil
            let pendingContinuation = continuation
            continuation = nil
            pendingContinuation?.resume(returning: outcome)
        }
    }

    private var entries: [Key: PendingEntry] = [:]

    internal var isEmpty: Bool { entries.isEmpty }
    internal var pendingCount: Int { entries.count }

    internal func contains(_ key: Key) -> Bool {
        entries[key] != nil
    }

    /// Suspends until a reply for `key` is delivered via `deliver(_:for:)`, `deadline` (or `timeout`)
    /// expires, the caller task is cancelled, or the waiter is retired by disconnect/recording transitions.
    ///
    /// Uses OpenCineCore's named `hostSleep(for:)` default (never a closure literal) for Swift 6.2
    /// compatibility (`swiftlang/swift#92017`).
    internal func wait(
        for key: Key,
        timeout: Duration,
        deadline: MonotonicInstant? = nil,
        retireOnRecordingTransition: Bool = false,
        now: @escaping @Sendable () -> MonotonicInstant = MonotonicInstant.now,
        sleep: @escaping @Sendable (Duration) async throws -> Void = hostSleep(for:)
    ) async -> WaitOutcome {
        if Task.isCancelled {
            return .cancelled
        }
        if let existing = entries.removeValue(forKey: key) {
            existing.resolve(.retired)
        }

        let targetDeadline = deadline ?? (now() + timeout)
        let entry = PendingEntry(isRetiredOnRecordingTransition: retireOnRecordingTransition)
        entries[key] = entry

        let timeoutTask = Task { @MainActor [weak self, weak entry] in
            while !Task.isCancelled {
                let beforeSleep = now()
                let remaining = targetDeadline - beforeSleep
                if remaining <= .zero {
                    break
                }
                do {
                    try await sleep(remaining)
                } catch {
                    return
                }
                // Guard against a no-op test `sleep` that does not advance `now()`.
                if now() <= beforeSleep {
                    break
                }
            }
            guard !Task.isCancelled, let self, let entry else { return }
            if self.entries[key] === entry {
                self.entries.removeValue(forKey: key)
            }
            entry.resolve(.timedOut)
        }
        entry.timeoutTask = timeoutTask

        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<WaitOutcome, Never>) in
                if let resolved = entry.resolvedOutcome {
                    continuation.resume(returning: resolved)
                } else if Task.isCancelled {
                    if self.entries[key] === entry {
                        self.entries.removeValue(forKey: key)
                    }
                    entry.resolve(.cancelled)
                    continuation.resume(returning: .cancelled)
                } else {
                    entry.continuation = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self, weak entry] in
                guard let self, let entry else { return }
                if self.entries[key] === entry {
                    self.entries.removeValue(forKey: key)
                }
                entry.resolve(.cancelled)
            }
        }
        // Prevent a reply delivered in the same MainActor turn from overriding task cancellation.
        if Task.isCancelled {
            return .cancelled
        }
        return outcome
    }

    /// Delivers `value` to an awaiting waiter registered under `key`.
    /// Returns `true` if a live waiter matched `key`, `false` if no waiter was registered.
    @discardableResult
    internal func deliver(_ value: Value, for key: Key) -> Bool {
        guard let entry = entries.removeValue(forKey: key) else { return false }
        entry.resolve(.replied(value))
        return true
    }

    /// Retires all awaiting waiters immediately (e.g. on disconnect or datalink teardown).
    internal func retireAll() {
        let pending = Array(entries.values)
        entries.removeAll()
        for entry in pending {
            entry.resolve(.retired)
        }
    }

    /// Retires only waiters marked `retireOnRecordingTransition: true` (e.g. media playback
    /// requests when recording starts or recording telemetry becomes unknown).
    internal func retireRecordingSensitive() {
        let keysToRetire = entries.compactMap { key, entry in
            entry.isRetiredOnRecordingTransition ? key : nil
        }
        for key in keysToRetire {
            if let entry = entries.removeValue(forKey: key) {
                entry.resolve(.retired)
            }
        }
    }
}
