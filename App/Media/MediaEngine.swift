import AVFoundation
import DoubleKit
import Observation
import os
@preconcurrency import WebRTC

/// The app's `MediaSignaling`: one `RTCPeerConnection` per browser, all sharing one local video
/// source (camera or test pattern) and one audio source. Owns every WebRTC object and stays on
/// the main actor; delegate callbacks come in through `PeerDelegate` as `Sendable` values.
///
/// The "presenter" is the browser shown full screen and heard: the driver if it has a peer
/// connection, otherwise the oldest peer the iPad receives media from. Every other browser's
/// audio is disabled and its video isn't rendered.
@MainActor
@Observable
final class MediaEngine: MediaSignaling {
    static let maxPeers = 3
    static let maxBitrate = 2_500_000
    static let maxFramerate = 30

    nonisolated let events: AsyncStream<MediaEvent>
    @ObservationIgnored private nonisolated let eventSink: AsyncStream<MediaEvent>.Continuation

    /// The presenter's video track, or `nil` (nobody, or the presenter sends no video).
    private(set) var presenterVideo: RTCVideoTrack?
    private(set) var presenterID: ClientID?
    /// Peer connection state per client, for the UI.
    private(set) var peerStates: [ClientID: MediaPeerState] = [:]
    /// The outgoing video, for the self-preview.
    let localVideo: RTCVideoTrack
    let capturerName: String
    private(set) var isCapturing = false
    private(set) var thermalStepDown = false

    private(set) var congressMode = false {
        didSet {
            localVideo.isEnabled = !congressMode
            updateCapture()
        }
    }

    /// Keeps the camera running without peers (settings preview for calibrating the trim).
    var previewRequested = false {
        didSet { updateCapture() }
    }
    /// ICE servers for the iPad's peer connections (`stun:` URLs).
    @ObservationIgnored var iceServers: [String] = []
    @ObservationIgnored let rotation = VideoRotationSource()

    @ObservationIgnored private let factory: RTCPeerConnectionFactory
    @ObservationIgnored private let videoSource: RTCVideoSource
    @ObservationIgnored private var localAudio: RTCAudioTrack?
    @ObservationIgnored private let capturer: any LocalCapturer
    @ObservationIgnored private var rotationTracker: RotationTracker?
    @ObservationIgnored private var peers: [ClientID: PeerSession] = [:]
    @ObservationIgnored private var driver: ClientID?
    @ObservationIgnored private var active = false
    @ObservationIgnored private var thermalObserver: (any NSObjectProtocol)?
    @ObservationIgnored private let logger = Logger(subsystem: "doublerobot", category: "media")

    init() {
        (events, eventSink) = AsyncStream.makeStream(of: MediaEvent.self, bufferingPolicy: .unbounded)
        WebRTCRuntime.initialize()
        AudioSessionSetup.configure()
        factory = RTCPeerConnectionFactory(
            encoderFactory: RTCDefaultVideoEncoderFactory(),
            decoderFactory: RTCDefaultVideoDecoderFactory()
        )
        videoSource = factory.videoSource()
        localVideo = factory.videoTrack(with: videoSource, trackId: "ipad-video")
        if let camera = CameraCapturer.frontCamera() {
            capturer = CameraCapturer(device: camera, delegate: videoSource, rotation: rotation)
            rotationTracker = RotationTracker(device: camera, source: rotation)
        } else {
            capturer = TestPatternCapturer(delegate: videoSource, rotation: rotation)
        }
        capturerName = capturer.name
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyThermalState() }
        }
        applyThermalState()
    }

    deinit {
        eventSink.finish()
    }

    // MARK: Lifecycle

    func configureMedia(_ config: HubConfig) {
        congressMode = config.congressMode
        if config.audioEnabled {
            guard localAudio == nil else { return }
            localAudio = factory.audioTrack(with: factory.audioSource(with: nil), trackId: "ipad-audio")
        } else if localAudio != nil {
            // End both directions immediately, even if a browser never renegotiates.
            localAudio = nil
            for client in peers.keys {
                removePeer(client)
                eventSink.yield(.peerState(client, .closed))
            }
        }
    }

    /// The app is in the foreground: capture may run.
    func start() {
        active = true
        updateCapture()
    }

    /// The app left the foreground: close every peer and stop the camera.
    func stop() {
        active = false
        for session in peers.values { session.close() }
        peers = [:]
        peerStates = [:]
        updatePresenter()
        updateCapture()
    }

    // MARK: MediaSignaling

    func handleOffer(client: ClientID, sdp: String) async throws -> String {
        try await handleOffer(client: client, sdp: sdp, shareCamera: false)
    }

    func handleOffer(client: ClientID, sdp: String, shareCamera: Bool) async throws -> String {
        guard active else { throw MediaError.unavailable }
        if let old = peers.removeValue(forKey: client) {
            old.close()
            peerStates[client] = nil
        }
        guard peers.count < Self.maxPeers else {
            updatePresenter()
            throw MediaError.full
        }
        logger.info("offer from \(client.rawValue, privacy: .public) (\(sdp.utf8.count) bytes)")
        let session = try makeSession(for: client)
        if congressMode && (!shareCamera || client != driver) { session.revokeVideo() }
        peers[client] = session
        peerStates[client] = .new
        do {
            try await session.setRemoteOffer(sdp)
            logger.debug("remote description set for \(client.rawValue, privacy: .public)")
            guard peers[client] === session else { throw MediaError.offerFailed("replaced or closed") }
            try session.attach(audio: localAudio, video: congressMode ? nil : localVideo)
            let answer = try await session.answer()
            guard peers[client] === session else { throw MediaError.offerFailed("replaced or closed") }
            if !congressMode {
                session.applyVideoSenderParameters(maxBitrate: Self.maxBitrate, maxFramerate: Self.maxFramerate)
            }
            logger.info("""
                answered \(client.rawValue, privacy: .public): receives video \(session.receivesVideo), \
                audio \(session.receivesAudio)
                """)
            updatePresenter()
            updateCapture()
            return answer
        } catch {
            if peers[client] === session {
                peers[client] = nil
                peerStates[client] = nil
                session.close()
            }
            updatePresenter()
            updateCapture()
            logger.error("offer from \(client.rawValue, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            if let error = error as? MediaError { throw error }
            throw MediaError.offerFailed(error.localizedDescription)
        }
    }

    func handleRemoteCandidate(client: ClientID, candidate: IceCandidate?) async {
        guard let candidate, let session = peers[client] else { return }
        await session.add(candidate)
    }

    func clientDidLeave(_ client: ClientID) async {
        removePeer(client)
    }

    func driverDidChange(_ driver: ClientID?) async {
        // A rapid handoff can return control to the same client before the hub notifies us.
        // Its previous video still belongs to the old turn.
        if congressMode, let previous = self.driver {
            peers[previous]?.revokeVideo()
        }
        self.driver = driver
        updatePresenter()
    }

    // MARK: Peers

    private func makeSession(for client: ClientID) throws -> PeerSession {
        let configuration = RTCConfiguration()
        configuration.sdpSemantics = .unifiedPlan
        configuration.bundlePolicy = .maxBundle
        configuration.rtcpMuxPolicy = .require
        configuration.continualGatheringPolicy = .gatherContinually
        configuration.iceServers = iceServers.isEmpty ? [] : [RTCIceServer(urlStrings: iceServers)]

        let sink = eventSink
        let token = PeerToken()
        let delegate = PeerDelegate { [weak self] event in
            switch event {
            case .localCandidate(let candidate):
                sink.yield(.localCandidate(client, candidate))
            case .state(let state):
                sink.yield(.peerState(client, state))
                Task { @MainActor in self?.peerStateChanged(client, token: token, state: state) }
            }
        }
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let connection = factory.peerConnection(with: configuration, constraints: constraints, delegate: delegate)
        else { throw MediaError.offerFailed("could not create a peer connection") }
        return PeerSession(client: client, token: token, connection: connection, delegate: delegate)
    }

    private func peerStateChanged(_ client: ClientID, token: PeerToken, state: MediaPeerState) {
        guard let session = peers[client], session.token === token else { return }
        logger.info("peer \(client.rawValue, privacy: .public): \(state.rawValue, privacy: .public)")
        if state == .failed || state == .closed {
            // A dead session no longer counts toward `maxPeers` (the hub excludes it too) and
            // doesn't keep the capturer running; the browser can send a new offer.
            removePeer(client)
            return
        }
        session.state = state
        peerStates[client] = state
        updatePresenter()
    }

    /// Closes and forgets the client's session, then re-picks the presenter and capture state.
    private func removePeer(_ client: ClientID) {
        guard let session = peers.removeValue(forKey: client) else { return }
        session.close()
        peerStates[client] = nil
        updatePresenter()
        updateCapture()
    }

    private func updatePresenter() {
        let presenter: PeerSession? =
            if let driver, let session = peers[driver] {
                session
            } else {
                peers.values.filter { $0.receivesVideo || $0.receivesAudio }.min { $0.createdAt < $1.createdAt }
            }
        for session in peers.values { session.setAudioEnabled(session === presenter) }
        if presenterID != presenter?.client { presenterID = presenter?.client }
        let showVideo = !congressMode || presenter?.client == driver
        let video = showVideo && presenter?.receivesVideo == true ? presenter?.remoteVideo : nil
        if presenterVideo !== video { presenterVideo = video }
    }

    // MARK: Capture

    private func updateCapture() {
        let want = active && !congressMode && (!peers.isEmpty || previewRequested)
        guard want != isCapturing else { return }
        isCapturing = want
        if want { capturer.start() } else { capturer.stop() }
        logger.info("\(self.capturerName, privacy: .public) \(want ? "started" : "stopped", privacy: .public)")
    }

    /// Thermal step-down: at `.serious` or worse, 640×360 at 20 fps; back to 1280×720 at 30.
    private func applyThermalState() {
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        guard hot != thermalStepDown else { return }
        thermalStepDown = hot
        if hot {
            videoSource.adaptOutputFormat(toWidth: 640, height: 360, fps: 20)
        } else {
            videoSource.adaptOutputFormat(toWidth: 1280, height: 720, fps: 30)
        }
        logger.notice("thermal step-down \(hot ? "on" : "off", privacy: .public)")
    }

    /// Ends the engine for good (the app rebuilds it when the robot source changes).
    func shutdown() {
        stop()
        capturer.stop()
        if let thermalObserver { NotificationCenter.default.removeObserver(thermalObserver) }
        thermalObserver = nil
        eventSink.finish()
    }
}
