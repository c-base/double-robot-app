/// What `SessionHub` needs from the media side. The app's `MediaEngine` (`@MainActor`, owns all
/// WebRTC objects) implements it; DoubleKit never imports WebRTC. The dev server passes no
/// implementation, and the hub answers `offer` with `error media_unavailable`.
///
/// Flow per client: the browser sends `offer` → `handleOffer` returns the answer SDP → the hub
/// sends `answer`. Trickle ICE goes both ways: browser `ice` → `handleRemoteCandidate`; local
/// candidates come back as `MediaEvent.localCandidate` and the hub sends them as `ice`.
/// Local candidates can arrive before `handleOffer` returns; the browser buffers candidates
/// until it has the answer, so the hub may forward them as they come.
public protocol MediaSignaling: AnyObject, Sendable {
    /// Events for the hub, in the order they happened. One consumer (the hub) for the
    /// lifetime of the engine. A `@MainActor` implementation declares it `nonisolated let`.
    var events: AsyncStream<MediaEvent> { get }

    /// Handles an offer and returns the answer SDP. Any existing peer connection for `client`
    /// is closed and replaced first. Throws `MediaError.full` when `maxMediaPeers` other
    /// clients already have media; any other error means `offer_failed`.
    func handleOffer(client: ClientID, sdp: String) async throws -> String

    /// In Congress mode, accept incoming video only for an opted-in offer from the current driver.
    func handleOffer(client: ClientID, sdp: String, shareCamera: Bool) async throws -> String

    /// Adds a browser ICE candidate. `nil` means end of candidates. Ignored if the client has
    /// no peer connection.
    func handleRemoteCandidate(client: ClientID, candidate: IceCandidate?) async

    /// Closes the client's peer connection, if any (socket closed, or client removed).
    func clientDidLeave(_ client: ClientID) async

    /// The driver changed (`nil` = no driver). The engine shows and plays the driver's media,
    /// or the oldest receiving peer when there is no driver.
    func driverDidChange(_ driver: ClientID?) async
}

public extension MediaSignaling {
    /// Compatibility for engines that do not implement Congress mode.
    func handleOffer(client: ClientID, sdp: String, shareCamera: Bool) async throws -> String {
        try await handleOffer(client: client, sdp: sdp)
    }
}

public enum MediaEvent: Sendable, Equatable {
    /// A local ICE candidate for `client`'s peer connection; `nil` = gathering complete.
    case localCandidate(ClientID, IceCandidate?)
    /// `client`'s peer connection changed state. With `requireVideoForDriving`, the hub
    /// ignores `drive` from a driver whose state isn't `.connected`.
    case peerState(ClientID, MediaPeerState)
}

/// Mirrors `RTCPeerConnectionState`.
public enum MediaPeerState: String, Sendable, Codable, CaseIterable {
    case new, connecting, connected, disconnected, failed, closed
}

public enum MediaError: Error, Sendable, Equatable {
    /// Too many peers with media (`error media_full`).
    case full
    /// No media engine, e.g. the dev server (`error media_unavailable`).
    case unavailable
    /// The engine couldn't create or answer (`error offer_failed`).
    case offerFailed(String)
}

/// An ICE candidate as carried in `ice` messages, in both directions. JSON:
/// `{"candidate": string, "sdpMid": string|null, "sdpMLineIndex": number|null}`, which is
/// what the browser's `RTCIceCandidate.toJSON()` produces and `addIceCandidate` accepts.
public struct IceCandidate: Sendable, Equatable, Codable {
    public var candidate: String
    public var sdpMid: String?
    public var sdpMLineIndex: Int32?

    public init(candidate: String, sdpMid: String?, sdpMLineIndex: Int32?) {
        self.candidate = candidate
        self.sdpMid = sdpMid
        self.sdpMLineIndex = sdpMLineIndex
    }

    private enum CodingKeys: String, CodingKey { case candidate, sdpMid, sdpMLineIndex }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(candidate, forKey: .candidate)
        try c.encode(sdpMid, forKey: .sdpMid)
        try c.encode(sdpMLineIndex, forKey: .sdpMLineIndex)
    }
}
