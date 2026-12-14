import os

/// Fans values out to any number of `AsyncStream` subscribers. Thread-safe, so an owner can
/// finish it from a nonisolated `deinit`.
final class Broadcaster<Value: Sendable>: Sendable {
    private struct State {
        var nextID = 0
        var continuations: [Int: AsyncStream<Value>.Continuation] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// A stream that yields `current` first, then every value passed to `yield`.
    /// Slow consumers only see the newest value.
    func subscribe(current: Value) -> AsyncStream<Value> {
        let (stream, continuation) = AsyncStream.makeStream(of: Value.self, bufferingPolicy: .bufferingNewest(1))
        let id = state.withLock { state in
            defer { state.nextID += 1 }
            state.continuations[state.nextID] = continuation
            return state.nextID
        }
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.continuations.removeValue(forKey: id) }
        }
        continuation.yield(current)
        return stream
    }

    func yield(_ value: Value) {
        for continuation in state.withLock({ Array($0.continuations.values) }) {
            continuation.yield(value)
        }
    }

    func finish() {
        let continuations = state.withLock { state in
            defer { state.continuations.removeAll() }
            return Array(state.continuations.values)
        }
        for continuation in continuations { continuation.finish() }
    }
}
