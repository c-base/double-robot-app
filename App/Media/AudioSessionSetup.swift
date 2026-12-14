import AVFoundation
import os
@preconcurrency import WebRTC

/// The audio session WebRTC activates when a call starts: play and record, voice processing
/// (echo cancellation) tuned for video chat, loudspeaker by default.
enum AudioSessionSetup {
    @MainActor
    static func configure() {
        let configuration = RTCAudioSessionConfiguration.webRTC()
        configuration.category = AVAudioSession.Category.playAndRecord.rawValue
        configuration.mode = AVAudioSession.Mode.videoChat.rawValue
        configuration.categoryOptions = [.defaultToSpeaker, .allowBluetoothHFP]
        RTCAudioSessionConfiguration.setWebRTC(configuration)

        #if targetEnvironment(simulator)
        // The simulator's voice-processing I/O unit often times out talking to the audio server
        // and aborts the app (AURemoteIO::Initialize → _ReportRPCTimeout). Audio I/O is off
        // there unless launched with `-SimulatorAudio YES`; tracks are still negotiated.
        if !UserDefaults.standard.bool(forKey: "SimulatorAudio") {
            let session = RTCAudioSession.sharedInstance()
            session.useManualAudio = true
            session.isAudioEnabled = false
            Logger(subsystem: "doublerobot", category: "media")
                .notice("simulator: WebRTC audio I/O off (launch with -SimulatorAudio YES to try it)")
        }
        #endif
    }
}
