import DoubleKit
import SwiftUI

/// All settings plus robot diagnostics. Drawn inside the app's own (orientation-corrected) view
/// tree rather than as a sheet, so it turns with the rest of the UI when docked.
struct SettingsView: View {
    @Bindable var settings: AppSettings
    let model: AppModel
    let close: () -> Void

    init(model: AppModel, close: @escaping () -> Void) {
        self.model = model
        self.settings = model.settings
        self.close = close
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("settings").font(.largeTitle.monospaced().bold()).foregroundStyle(ConsoleTheme.orange)
                Spacer()
                Button("Done", action: close)
                    .font(.title3.bold())
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.roundedRectangle(radius: 2))
                    .foregroundStyle(.black)
            }
            .padding(20)
            .background(.black.opacity(0.82))
            .overlay(alignment: .bottom) { ConsoleTheme.silver.opacity(0.35).frame(height: 1) }

            Form {
                displaySection.listRowBackground(ConsoleTheme.panel.opacity(0.92))
                drivingSection.listRowBackground(ConsoleTheme.panel.opacity(0.92))
                accessSection.listRowBackground(ConsoleTheme.panel.opacity(0.92))
                networkSection.listRowBackground(ConsoleTheme.panel.opacity(0.92))
                robotSection.listRowBackground(ConsoleTheme.panel.opacity(0.92))
                logSection.listRowBackground(ConsoleTheme.panel.opacity(0.92))
            }
            .scrollContentBackground(.hidden)
        }
        .background(ConsoleTheme.background)
        .tint(ConsoleTheme.orange)
        .foregroundStyle(.white)
        .ignoresSafeArea(.keyboard)
    }

    // MARK: Sections

    private var displaySection: some View {
        Section {
            Picker("Mode", selection: $settings.displayOrientation) {
                ForEach(DisplayOrientation.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            Toggle("CCC Congress mode", isOn: $settings.congressMode)
            if settings.congressMode {
                Text("40C3 · iPad camera off. The driver can show a message or share their camera. Driving works without video. Changing modes stops the robot and reconnects browsers.")
                    .font(.custom("Hack-Regular", size: 15))
                    .foregroundStyle(CongressTheme.green)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Camera rotation trim (clockwise)")
                    Picker("Camera rotation trim", selection: $settings.cameraRotationTrim) {
                        ForEach([0, 90, 180, 270], id: \.self) { Text("\($0)°").tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                Toggle("Preview the iPad camera", isOn: Bindable(model.media).previewRequested)
                if model.media.previewRequested {
                    HStack(alignment: .top, spacing: 16) {
                        RTCVideoView(track: model.media.localVideo, fill: false)
                            .frame(width: 180, height: 240)
                            .clipped()
                            .border(ConsoleTheme.silver)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("What browsers see").font(.headline.monospaced()).foregroundStyle(ConsoleTheme.silver)
                            Text("""
                                Not mirrored. If the room isn't upright here (with the iPad in its normal \
                                place), change the trim. Source: \(model.media.capturerName), \
                                rotation tag \(model.media.rotation.degrees)°.
                                """)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Toggle("Show self-preview", isOn: $settings.showSelfPreview)
                Toggle("Mirror self-preview", isOn: $settings.mirrorSelfPreview)
            }
            Toggle("Remote video fills the screen (double-tap video to toggle)", isOn: $settings.videoFill)
        } header: {
            Text("Display")
        } footer: {
            Text("Docked shows this screen upside down for people facing the robot and tags the camera image so the remote driver sees the room upright.")
        }
    }

    private var drivingSection: some View {
        Section("Driving") {
            LabeledSlider(title: "Max speed", value: $settings.maxSpeed)
            LabeledSlider(title: "Max turn", value: $settings.maxTurn)
            Toggle("Allow takeover", isOn: $settings.allowTakeover)
            if !settings.congressMode {
                Toggle("Require video for driving", isOn: $settings.requireVideoForDriving)
            }
            Toggle("Debug drive pad on this iPad", isOn: $settings.showDebugPad)
        }
    }

    private var accessSection: some View {
        Section("Access") {
            Toggle("Require access code", isOn: $settings.requireCode)
            HStack {
                Text("Code")
                Spacer()
                Text(settings.accessCode).font(.title2.monospaced().bold())
                Button("Regenerate code") { settings.regenerateAccessCode() }
                    .buttonStyle(.bordered)
            }
        }
    }

    private var networkSection: some View {
        Section("Network") {
            ForEach(model.browserURLs, id: \.self) { Text($0).font(.body.monospaced()) }
            ForEach(Array(model.listeners.enumerated()), id: \.offset) { _, status in
                LabeledContent(
                    "\(status.listener.secure ? "HTTPS" : "HTTP") :\(status.listener.port)",
                    value: Self.describe(status.state))
            }
            if let error = model.identityError {
                Text(error).foregroundStyle(.orange)
            }
            TextField("STUN server (optional), e.g. stun:stun.l.google.com:19302", text: $settings.stunURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
    }

    private var robotSection: some View {
        Section("Robot") {
            Picker("Source", selection: $settings.robotSource) {
                ForEach(RobotSource.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            Toggle("USB port power (charges the iPad)", isOn: $settings.robotHeadPower)
            LabeledContent("Status", value: model.robotStatus.connected ? RobotStatusCard.details(model.robotStatus) : "not connected")
            if let firmware = model.robotStatus.firmware { LabeledContent("Firmware", value: firmware) }
            if let serial = model.robotStatus.serial { LabeledContent("Serial", value: serial) }
            if let diagnostics = model.accessoryDiagnostics {
                LabeledContent("External Accessory", value: diagnostics.summary)
                LabeledContent("Info.plist protocol", value: diagnostics.protocolDeclaredInInfoPlist ? "declared" : "MISSING")
                LabeledContent("Session", value: diagnostics.sessionOpen ? (diagnostics.robotAnswered ? "open, robot answered" : "open, no answer") : "closed")
                LabeledContent("Bytes sent / received", value: "\(diagnostics.bytesSent) / \(diagnostics.bytesReceived)")
                LabeledContent("Dropped packets / unacked commands", value: "\(diagnostics.packetsDropped) / \(diagnostics.commandsUnacked)")
                if let error = diagnostics.lastError { LabeledContent("Last error", value: error) }
                if diagnostics.accessories.isEmpty {
                    Text("No accessories visible to the app.").foregroundStyle(.secondary)
                }
                ForEach(diagnostics.accessories) { accessory in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(accessory.name) \(accessory.isDouble ? "· Double" : "")").font(.headline)
                        Text("\(accessory.manufacturer) \(accessory.modelNumber) · serial \(accessory.serialNumber) · fw \(accessory.firmwareRevision) · hw \(accessory.hardwareRevision)")
                            .font(.caption)
                        Text(accessory.protocolStrings.joined(separator: ", ")).font(.caption.monospaced())
                    }
                }
                if !diagnostics.events.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(diagnostics.events.reversed().enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption.monospaced())
                        }
                    }
                }
            }
        }
    }

    private var logSection: some View {
        Section("App log") {
            ForEach(model.log.reversed()) { line in
                HStack(alignment: .top) {
                    Text(line.time, format: .dateTime.hour().minute().second())
                        .foregroundStyle(.secondary)
                    Text(line.text)
                }
                .font(.caption.monospaced())
            }
        }
    }

    private static func describe(_ state: WebServer.ListenerState) -> String {
        switch state {
        case .starting: "starting"
        case .ready(let port): "ready on \(port)"
        case .waiting(let reason): "waiting: \(reason)"
        case .failed(let reason): "failed: \(reason)"
        case .stopped: "stopped"
        }
    }
}

private struct LabeledSlider: View {
    let title: String
    @Binding var value: Double

    var body: some View {
        HStack {
            Text(title)
            Slider(value: $value, in: 0.1...1, step: 0.05)
            Text("\(Int((value * 100).rounded())) %").monospacedDigit().frame(width: 60, alignment: .trailing)
        }
    }
}
