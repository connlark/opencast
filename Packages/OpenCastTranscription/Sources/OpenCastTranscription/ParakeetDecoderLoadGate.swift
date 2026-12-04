import Foundation
import Synchronization

/// Core ML runs a load it has begun to its end whatever happens to its task, so every Parakeet
/// decoder load in the process, from any service, waits here for the one before it to return.
final class ParakeetDecoderLoadGate: Sendable {
    static let shared = ParakeetDecoderLoadGate()

    private struct State {
        var isHeld = false
        var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    }

    private let state = Mutex(State())

    /// Throws, without holding the gate, for a task cancelled before its turn. Otherwise the caller
    /// holds the gate until it calls `leave()`.
    func enter() async throws {
        let id = UUID()
        let isTurn = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let turn: Bool? = state.withLock { state in
                    if Task.isCancelled {
                        return false
                    }
                    guard state.isHeld else {
                        state.isHeld = true
                        return true
                    }
                    state.waiters.append((id, continuation))
                    return nil
                }
                if let turn {
                    continuation.resume(returning: turn)
                }
            }
        } onCancel: {
            let waiter = state.withLock { state in
                state.waiters.firstIndex { $0.id == id }.map { state.waiters.remove(at: $0).continuation }
            }
            waiter?.resume(returning: false)
        }
        guard isTurn else {
            throw CancellationError()
        }
        // Handed the gate in the moment its task was cancelled.
        guard !Task.isCancelled else {
            leave()
            throw CancellationError()
        }
    }

    func leave() {
        let next = state.withLock { state -> CheckedContinuation<Bool, Never>? in
            guard !state.waiters.isEmpty else {
                state.isHeld = false
                return nil
            }
            return state.waiters.removeFirst().continuation
        }
        next?.resume(returning: true)
    }
}
