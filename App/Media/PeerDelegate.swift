import DoubleKit
import os
@preconcurrency import WebRTC

/// What a peer connection reports, as `Sendable` values.
enum PeerEvent: Sendable {
    /// `nil` = gathering complete.
    case localCandidate(IceCandidate?)
    case state(MediaPeerState)
}

/// Nonisolated `RTCPeerConnectionDelegate` proxy. WebRTC calls it on its signaling thread; it
/// converts callbacks into `PeerEvent` values and hands them to `emit` (which yields to the
/// hub's stream and hops to the main actor where needed). Its only state is the `silenced`
/// flag, set before the engine closes or replaces the connection so a dead peer can't report
/// `closed` for a client that already has a new one.
final class PeerDelegate: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
    private let emit: @Sendable (PeerEvent) -> Void
    private let silenced = OSAllocatedUnfairLock(initialState: false)

    init(emit: @escaping @Sendable (PeerEvent) -> Void) {
        self.emit = emit
    }

    func silence() {
        silenced.withLock { $0 = true }
    }

    private func send(_ event: PeerEvent) {
        guard !silenced.withLock({ $0 }) else { return }
        emit(event)
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        send(.localCandidate(IceCandidate(
            candidate: candidate.sdp, sdpMid: candidate.sdpMid, sdpMLineIndex: candidate.sdpMLineIndex)))
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        if newState == .complete { send(.localCandidate(nil)) }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        let state: MediaPeerState =
            switch newState {
            case .new: .new
            case .connecting: .connecting
            case .connected: .connected
            case .disconnected: .disconnected
            case .failed: .failed
            case .closed: .closed
            @unknown default: .failed
            }
        send(.state(state))
    }

    // Required by the protocol; nothing to do.
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}
