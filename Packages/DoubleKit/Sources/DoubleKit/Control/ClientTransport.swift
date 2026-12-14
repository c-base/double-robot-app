/// One connected client as `SessionHub` sees it: a stream of inbound text messages and a
/// synchronous, FIFO outbox. `WebSocketSession` is the real implementation; tests use fakes.
public protocol ClientTransport: AnyObject, Sendable {
    /// Inbound text messages in arrival order. Finishes when the connection closes.
    var inbound: AsyncStream<String> { get }

    /// Queues a text message. Never blocks. Returns `false` if the client is closed or too slow
    /// (outbox full); a full outbox also closes the connection.
    @discardableResult
    func send(_ text: String) -> Bool

    /// Sends a close frame after anything already queued, then closes. Idempotent.
    func close(code: UInt16, reason: String)

    /// The peer's address without port, if known (used to rate-limit wrong access codes).
    var remoteAddress: String? { get }
}
