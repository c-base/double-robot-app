import SwiftUI
@preconcurrency import WebRTC

/// Renders an `RTCVideoTrack` with `RTCMTLVideoView`, which honors each frame's rotation.
struct RTCVideoView: UIViewRepresentable {
    let track: RTCVideoTrack
    var fill = true
    var mirrored = false

    func makeUIView(context: Context) -> RTCMTLVideoView {
        let view = RTCMTLVideoView(frame: .zero)
        view.backgroundColor = .black
        view.clipsToBounds = true
        configure(view)
        track.add(view)
        context.coordinator.track = track
        return view
    }

    func updateUIView(_ view: RTCMTLVideoView, context: Context) {
        if context.coordinator.track !== track {
            context.coordinator.track?.remove(view)
            track.add(view)
            context.coordinator.track = track
        }
        configure(view)
    }

    static func dismantleUIView(_ view: RTCMTLVideoView, coordinator: Coordinator) {
        coordinator.track?.remove(view)
        coordinator.track = nil
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// Take whatever space is offered; the video's own size must not grow the layout.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: RTCMTLVideoView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 320, height: 240))
    }

    private func configure(_ view: RTCMTLVideoView) {
        view.videoContentMode = fill ? .scaleAspectFill : .scaleAspectFit
        view.transform = mirrored ? CGAffineTransform(scaleX: -1, y: 1) : .identity
    }

    @MainActor
    final class Coordinator {
        var track: RTCVideoTrack?
    }
}
