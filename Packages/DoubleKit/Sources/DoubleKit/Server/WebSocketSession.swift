import Foundation
import Network
import os

/// One upgraded WebSocket connection.
///
/// - A reader task decodes frames into `inbound` text messages, answers pings, echoes the
///   client's close frame, and closes with 1002/1003/1007/1009 on protocol errors.
/// - Outbound messages go through a FIFO outbox (`.bufferingOldest`) drained by one writer
///   task, so `send` is synchronous and never waits for a slow socket. A full outbox means the
///   client is too slow: the connection is cancelled.
/// - `inbound` finishes when the connection ends for any reason.
public actor WebSocketSession: ClientTransport {
    private enum Outbound: Sendable {
        case text(String)
        case pong([UInt8])
        case close(UInt16, String)
    }

    private let connection: NWConnection
    private let initialBytes: [UInt8]
    private let maxMessageBytes: Int
    public nonisolated let inbound: AsyncStream<String>
    public nonisolated let remoteAddress: String?
    private nonisolated let inboundContinuation: AsyncStream<String>.Continuation
    private nonisolated let outbox: AsyncStream<Outbound>.Continuation
    private let outboxStream: AsyncStream<Outbound>
    /// Set once a close frame is queued; later closes are ignored.
    private nonisolated let closing = OSAllocatedUnfairLock(initialState: false)
    private var started = false

    /// - Parameters:
    ///   - connection: a ready connection whose handshake response has been sent.
    ///   - initialBytes: bytes received after the HTTP request head (early frames).
    public init(
        connection: NWConnection,
        initialBytes: [UInt8] = [],
        maxMessageBytes: Int = 65_536,
        outboxCapacity: Int = 512,
        inboundCapacity: Int = 256
    ) {
        self.connection = connection
        self.initialBytes = initialBytes
        self.maxMessageBytes = maxMessageBytes
        remoteAddress = connection.remoteHost
        (inbound, inboundContinuation) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .bufferingOldest(inboundCapacity))
        (outboxStream, outbox) = AsyncStream.makeStream(of: Outbound.self, bufferingPolicy: .bufferingOldest(outboxCapacity))
    }

    /// Starts the reader and writer tasks. Call once.
    public func start() {
        guard !started else { return }
        started = true
        Task { await self.readLoop() }
        Task { await self.writeLoop() }
    }

    @discardableResult
    public nonisolated func send(_ text: String) -> Bool {
        guard !closing.withLock({ $0 }) else { return false }
        return enqueue(.text(text))
    }

    public nonisolated func close(code: UInt16 = WSCloseCode.normal, reason: String = "") {
        let alreadyClosing = closing.withLock { closing in
            defer { closing = true }
            return closing
        }
        guard !alreadyClosing else { return }
        inboundContinuation.finish()
        if enqueue(.close(code, reason)) { outbox.finish() }
    }

    private nonisolated func enqueue(_ item: Outbound) -> Bool {
        switch outbox.yield(item) {
        case .enqueued:
            return true
        case .dropped, .terminated:
            abort()
            return false
        @unknown default:
            abort()
            return false
        }
    }

    /// Drops the connection without a close frame.
    private nonisolated func abort() {
        closing.withLock { $0 = true }
        inboundContinuation.finish()
        outbox.finish()
        connection.cancel()
    }

    private func readLoop() async {
        var reader = WSReader(maxMessageBytes: maxMessageBytes)
        reader.append(initialBytes)
        do {
            while true {
                while let message = try reader.next() {
                    switch message {
                    case .text(let text):
                        switch inboundContinuation.yield(text) {
                        case .enqueued: break
                        case .terminated: return
                        case .dropped: close(code: WSCloseCode.policyViolation, reason: "too many messages"); return
                        @unknown default: return
                        }
                    case .ping(let payload):
                        if !closing.withLock({ $0 }) { _ = enqueue(.pong(payload)) }
                    case .pong:
                        break
                    case .close(let code, _):
                        // Echo the client's code, then the writer closes the connection.
                        close(code: code ?? WSCloseCode.normal, reason: "")
                        return
                    }
                }
                guard let chunk = try await connection.receiveChunk() else {
                    abort()
                    return
                }
                reader.append(chunk)
            }
        } catch let error as WSError {
            close(code: error.closeCode, reason: "\(error)")
        } catch {
            abort()
        }
    }

    private func writeLoop() async {
        for await item in outboxStream {
            let frame: [UInt8]
            switch item {
            case .text(let text): frame = WSFrameEncoder.text(text)
            case .pong(let payload): frame = WSFrameEncoder.encode(.pong, payload)
            case .close(let code, let reason): frame = WSFrameEncoder.close(code: code, reason: reason)
            }
            do {
                try await connection.sendAsync(Data(frame))
            } catch {
                break
            }
            if case .close = item { break }
        }
        abort()
    }
}
