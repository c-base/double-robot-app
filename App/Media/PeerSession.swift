import DoubleKit
import Foundation
@preconcurrency import WebRTC

/// One browser's `RTCPeerConnection`. Main-actor only, like every WebRTC object in the app.
/// The completion-handler APIs are bridged by hand: their callbacks are `@Sendable` and only
/// carry strings and errors, so no WebRTC object leaves the main actor.
@MainActor
final class PeerSession {
    let client: ClientID
    /// Matches delegate events (which can't carry the session) to this session.
    let token: PeerToken
    let createdAt = ContinuousClock.now
    let connection: RTCPeerConnection
    /// The connection holds its delegate weakly; this keeps it alive.
    let delegate: PeerDelegate
    private var videoAllowed = true
    private(set) var remoteVideo: RTCVideoTrack?
    private(set) var remoteAudio: RTCAudioTrack?
    /// The browser sends video / audio (negotiated direction includes iPad receive).
    private(set) var receivesVideo = false
    private(set) var receivesAudio = false
    var state: MediaPeerState = .new

    init(client: ClientID, token: PeerToken, connection: RTCPeerConnection, delegate: PeerDelegate) {
        self.client = client
        self.token = token
        self.connection = connection
        self.delegate = delegate
    }

    func setRemoteOffer(_ sdp: String) async throws {
        let description = RTCSessionDescription(type: .offer, sdp: sdp)
        let connection = connection
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.setRemoteDescription(description) { @Sendable error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    /// A Congress viewer needs a new offer as driver to share video, even after regaining control.
    func revokeVideo() {
        videoAllowed = false
        remoteVideo?.isEnabled = false
        remoteVideo = nil
        receivesVideo = false
    }

    /// Attaches the shared local tracks to the offered transceivers
    /// and remembers the remote tracks. With Unified Plan they exist right after
    /// `setRemoteDescription`, so nothing has to come through the delegate.
    func attach(audio: RTCAudioTrack?, video: RTCVideoTrack?) throws {
        for transceiver in connection.transceivers {
            var error: NSError?
            switch transceiver.mediaType {
            case .audio:
                if let audio {
                    transceiver.sender.track = audio
                    transceiver.sender.streamIds = ["ipad"]
                    remoteAudio = transceiver.receiver.track as? RTCAudioTrack
                }
                transceiver.setDirection(audio == nil ? .inactive : .sendRecv, error: &error)
                if let error { throw error }
            case .video:
                guard videoAllowed else {
                    transceiver.setDirection(.inactive, error: &error)
                    if let error { throw error }
                    continue
                }
                if let video {
                    transceiver.sender.track = video
                    transceiver.sender.streamIds = ["ipad"]
                }
                transceiver.setDirection(video == nil ? .recvOnly : .sendRecv, error: &error)
                remoteVideo = transceiver.receiver.track as? RTCVideoTrack
            default:
                break
            }
        }
    }

    /// Creates the answer, sets it as the local description and returns its SDP.
    func answer() async throws -> String {
        let connection = connection
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let sdp: String = try await withCheckedThrowingContinuation { continuation in
            connection.answer(for: constraints) { @Sendable description, error in
                if let description {
                    continuation.resume(returning: description.sdp)
                } else {
                    continuation.resume(throwing: error ?? MediaError.offerFailed("no answer"))
                }
            }
        }
        let description = RTCSessionDescription(type: .answer, sdp: sdp)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.setLocalDescription(description) { @Sendable error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
        updateDirections()
        return sdp
    }

    private func updateDirections() {
        for transceiver in connection.transceivers {
            var direction = RTCRtpTransceiverDirection.inactive
            guard transceiver.currentDirection(&direction) else { continue }
            let receives = direction == .sendRecv || direction == .recvOnly
            switch transceiver.mediaType {
            case .audio: receivesAudio = receivesAudio || receives
            case .video: receivesVideo = videoAllowed && (receivesVideo || receives)
            default: break
            }
        }
    }

    func add(_ candidate: IceCandidate) async {
        let ice = RTCIceCandidate(
            sdp: candidate.candidate, sdpMLineIndex: candidate.sdpMLineIndex ?? 0, sdpMid: candidate.sdpMid)
        let connection = connection
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.add(ice) { @Sendable _ in continuation.resume() }
        }
    }

    /// Bitrate/frame-rate caps for the iPad's outgoing video.
    func applyVideoSenderParameters(maxBitrate: Int, maxFramerate: Int) {
        for transceiver in connection.transceivers where transceiver.mediaType == .video {
            let sender = transceiver.sender
            let parameters = sender.parameters
            for encoding in parameters.encodings {
                encoding.maxBitrateBps = NSNumber(value: maxBitrate)
                encoding.maxFramerate = NSNumber(value: maxFramerate)
            }
            parameters.degradationPreference = NSNumber(value: RTCDegradationPreference.maintainFramerate.rawValue)
            sender.parameters = parameters
        }
    }

    /// Plays (or mutes) this browser's audio on the iPad speaker.
    func setAudioEnabled(_ enabled: Bool) {
        remoteAudio?.isEnabled = enabled
    }

    func close() {
        delegate.silence()
        connection.close()
        remoteVideo = nil
        remoteAudio = nil
    }
}

/// Identity of one `PeerSession`, safe to capture in delegate callbacks.
final class PeerToken: Sendable {}
