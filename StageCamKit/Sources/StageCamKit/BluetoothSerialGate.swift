import Foundation

/// Cancellation-safe FIFO `@MainActor` gate that serializes all CoreBluetooth commissioning and
/// AP-restoration flows so tapping multiple cameras simultaneously never collides on Bluetooth.
@MainActor
public final class BluetoothSerialGate {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<UUID, any Error>
    }

    private var activeToken: UUID?
    private var waiters: [Waiter] = []

    public init() {}

    /// True while any camera currently holds the Bluetooth commissioning gate.
    public var isBusy: Bool { activeToken != nil }

    /// Runs `operation` exclusively with respect to all other callers on this gate.
    /// Calls `onWaiting` immediately if another Bluetooth operation currently holds the gate.
    public func withExclusiveAccess<T>(
        onWaiting: (() -> Void)? = nil,
        operation: () async throws -> T
    ) async throws -> T {
        let token = try await acquire(onWaiting: onWaiting)
        defer { release(token) }
        return try await operation()
    }

    private func acquire(onWaiting: (() -> Void)?) async throws -> UUID {
        try Task.checkCancellation()
        if activeToken == nil {
            let token = UUID()
            activeToken = token
            return token
        }

        onWaiting?()
        let waiterID = UUID()
        let acquiredToken: UUID = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if activeToken == nil {
                    activeToken = waiterID
                    continuation.resume(returning: waiterID)
                    return
                }
                waiters.append(Waiter(id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(id: waiterID)
            }
        }

        // Guard against a cancel-vs-resume race where ownership transferred just as the task cancelled.
        if Task.isCancelled {
            release(acquiredToken)
            throw CancellationError()
        }
        return acquiredToken
    }

    private func cancelWaiter(id: UUID) {
        guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return }
        let removed = waiters.remove(at: idx)
        removed.continuation.resume(throwing: CancellationError())
    }

    private func release(_ token: UUID) {
        guard activeToken == token else { return }
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            activeToken = next.id
            next.continuation.resume(returning: next.id)
        } else {
            activeToken = nil
        }
    }
}
