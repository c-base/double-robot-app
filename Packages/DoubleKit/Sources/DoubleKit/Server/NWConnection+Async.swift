import Foundation
import Network
import os

enum ConnectionError: Error, Sendable {
    case cancelled
    case failed(String)
}

extension NWConnection {
    /// Starts the connection on `queue` and waits until it's ready (TLS handshake done for TLS
    /// listeners). Throws if it fails, is cancelled, or isn't ready within `timeout`.
    func startAndWaitReady(queue: DispatchQueue, timeout: Duration = .seconds(10)) async throws {
        let slot = OSAllocatedUnfairLock<CheckedContinuation<Void, any Error>?>(initialState: nil)
        @Sendable func finish(_ result: Result<Void, any Error>) {
            let continuation = slot.withLock { c -> CheckedContinuation<Void, any Error>? in
                defer { c = nil }
                return c
            }
            continuation?.resume(with: result)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            slot.withLock { $0 = continuation }
            stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    finish(.success(()))
                case .failed(let error):
                    finish(.failure(ConnectionError.failed("\(error)")))
                case .waiting(let error):
                    // An accepted connection that's waiting won't recover.
                    finish(.failure(ConnectionError.failed("\(error)")))
                    self?.cancel()
                case .cancelled:
                    finish(.failure(ConnectionError.cancelled))
                default:
                    break
                }
            }
            start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout.seconds) { [weak self] in
                if slot.withLock({ $0 != nil }) {
                    finish(.failure(ConnectionError.failed("timed out")))
                    self?.cancel()
                }
            }
        }
    }

    /// The next chunk of bytes; `nil` at end of stream. Cancelling the connection ends a
    /// pending receive with an error.
    func receiveChunk(maximumLength: Int = 65_536) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            receive(minimumIncompleteLength: 1, maximumLength: maximumLength) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if isComplete {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    /// Sends bytes and waits until the stack has taken them.
    func sendAsync(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    /// Sends the last bytes of the connection (marks the write side complete), then waits.
    func sendFinal(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    /// A short description of the peer, e.g. `192.168.1.20:51234`.
    var remoteDescription: String {
        switch endpoint {
        case .hostPort(let host, let port): "\(host):\(port)"
        default: "\(endpoint)"
        }
    }

    /// The peer's host without the port, used to rate-limit wrong access codes.
    var remoteHost: String? {
        if case .hostPort(let host, _) = endpoint { return "\(host)" }
        return nil
    }
}
