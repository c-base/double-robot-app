import DoubleKit
import SwiftUI
@preconcurrency import WebRTC

/// Remote video full screen (or the idle screen), self-preview, HUD, debug pad and settings,
/// all inside the orientation corrector so the whole UI turns together.
struct RootView: View {
    let model: AppModel
    @State private var settingsOpen = false
    @State private var hudVisible = true
    @State private var hudFade: Task<Void, Never>?

    var body: some View {
        let settings = model.settings
        ZStack {
            Color.black.ignoresSafeArea()
            stage
            overlays
            if settingsOpen {
                SettingsView(model: model) { settingsOpen = false }
                    .transition(.opacity)
            }
        }
        .correctOrientation(
            desired: settings.displayOrientation == .docked ? .portraitUpsideDown : nil,
            actual: model.interfaceOrientation.orientation
        )
        .background(InterfaceOrientationProbe(observer: model.interfaceOrientation))
        .onChange(of: settingsOpen && !settings.congressMode) { _, preview in
            model.media.previewRequested = preview
        }
        .onChange(of: hudKey, initial: true) { showHUD() }
        .onAppear {
            #if DEBUG
            // `-OpenSettings YES` opens the settings at launch (screenshots, tests).
            if UserDefaults.standard.bool(forKey: "OpenSettings") { settingsOpen = true }
            #endif
        }
    }

    // The roster changes before the robot finishes stopping and the media engine catches up.
    private var presenterVideo: RTCVideoTrack? {
        if model.settings.congressMode {
            guard let id = model.media.presenterID,
                  model.clients.contains(where: { $0.id == id && $0.sharesCamera }) else { return nil }
        }
        return model.media.presenterVideo
    }

    @ViewBuilder
    private var stage: some View {
        if let track = presenterVideo {
            RTCVideoView(track: track, fill: model.settings.videoFill)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { model.settings.videoFill.toggle() }
                .onTapGesture { showHUD() }
        } else if model.settings.congressMode && !model.remoteClients.isEmpty {
            CongressScreen(model: model)
        } else if !model.remoteClients.isEmpty {
            ConnectedWithoutVideo(model: model)
        } else {
            IdleScreen(model: model)
        }
    }

    private var overlays: some View {
        let settings = model.settings
        return ZStack {
            VStack(spacing: 12) {
                StatusHUD(model: model)
                    .opacity(hudVisible ? 1 : 0)
                    .animation(.easeInOut(duration: 0.6), value: hudVisible)
                // Not faded with the HUD: an E-STOP must be seen even while video is showing.
                if let notice = model.emergencyStopNotice {
                    EmergencyStopBanner(notice: notice)
                        .transition(.opacity)
                }
                Spacer()
            }
            .animation(.easeInOut(duration: 0.25), value: model.emergencyStopNotice)

            VStack {
                Spacer()
                HStack(alignment: .bottom) {
                    if settings.showDebugPad {
                        DebugDrivePad(model: model)
                    }
                    Spacer()
                    if !settings.congressMode, settings.showSelfPreview, model.media.isCapturing, !settingsOpen {
                        RTCVideoView(track: model.media.localVideo, fill: true, mirrored: settings.mirrorSelfPreview)
                            .frame(width: 150, height: 200)
                            .clipped()
                            .border(ConsoleTheme.silver)
                            .shadow(radius: 8)
                            .allowsHitTesting(false)
                    }
                }
                .padding(20)
            }

            // Settings: hold the top-right corner for 2 s (passers-by won't open it by accident).
            VStack {
                HStack {
                    Spacer()
                    Color.clear
                        .frame(width: 100, height: 100)
                        .contentShape(Rectangle())
                        .onLongPressGesture(minimumDuration: 2) { settingsOpen = true }
                        .accessibilityLabel("Settings (hold)")
                        .accessibilityAddTraits(.isButton)
                }
                Spacer()
            }
        }
    }

    /// Things worth showing the HUD again for.
    private var hudKey: [String] {
        [
            model.driver?.id.rawValue ?? "-",
            String(model.remoteClients.count),
            String(model.robotStatus.connected),
            model.robotStatus.kickstand.rawValue,
            String(presenterVideo != nil),
        ]
    }

    private func showHUD() {
        hudVisible = true
        hudFade?.cancel()
        hudFade = Task {
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, presenterVideo != nil else { return }
            hudVisible = false
        }
    }
}

/// Red banner shown for a few seconds after an E-STOP.
private struct EmergencyStopBanner: View {
    let notice: EmergencyStopNotice

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.octagon.fill")
            Text("E-STOP").fontWeight(.heavy)
            Text("by \(notice.by)").foregroundStyle(.white.opacity(0.85))
        }
        .font(.title2)
        .foregroundStyle(.white)
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(Color.red)
        .border(.white, width: 2)
        .shadow(radius: 8)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

/// Someone is connected but the iPad has no video from them (no camera, or still connecting).
private struct ConnectedWithoutVideo: View {
    let model: AppModel

    var body: some View {
        let names = model.remoteClients.map { $0.name ?? "Guest" }
        let connecting = model.media.peerStates.values.contains { $0 == .new || $0 == .connecting }
        VStack(spacing: 16) {
            Image(systemName: connecting ? "antenna.radiowaves.left.and.right" : "video.slash")
                .font(.system(size: 64))
            Text(names.joined(separator: ", "))
                .font(.largeTitle.monospaced().bold())
                .foregroundStyle(ConsoleTheme.orange)
            Text(connecting ? "Connecting video…" : "Connected without a camera")
                .font(.title3)
                .foregroundStyle(.secondary)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ConsoleTheme.background)
    }
}

enum ConsoleTheme {
    static let orange = Color(red: 1, green: 0.6, blue: 0)
    static let silver = Color(white: 0.78)
    static let panel = Color(white: 0.13)
    static let background = Color(white: 0.035)
}
