import DoubleKit
import SwiftUI

/// Shown while no browser is connected: how to connect (URL, QR code, access code) and the
/// robot's state, including External Accessory diagnostics while the robot isn't connected.
struct IdleScreen: View {
    let model: AppModel

    var body: some View {
        let settings = model.settings
        VStack(spacing: 24) {
            VStack(spacing: 6) {
                if settings.congressMode {
                    CongressHeading()
                } else {
                    Text("double robot")
                        .foregroundStyle(ConsoleTheme.orange)
                        .font(.system(size: 56, weight: .bold, design: .monospaced))
                }
                Text("Open this address on the same network.")
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.78))
            }

            if model.browserURLs.isEmpty {
                Label("No network. Connect the robot display to Wi-Fi.", systemImage: "wifi.slash")
                    .font(.title2.bold())
                    .foregroundStyle(.orange)
            } else {
                VStack(spacing: 8) {
                    ForEach(Array(model.browserURLs.prefix(3).enumerated()), id: \.offset) { index, url in
                        Text(url)
                            .font(.system(size: index == 0 ? 40 : 24, weight: .semibold, design: .monospaced))
                            .foregroundStyle(index == 0 ? Color.white : Color.white.opacity(0.8))
                            .minimumScaleFactor(0.5)
                            .lineLimit(1)
                    }
                }
            }

            if model.qrURL != nil || settings.requireCode {
                HStack(spacing: 38) {
                    if let qr = model.qrURL {
                        QRCodeImage(text: qr)
                            .frame(width: 242, height: 242)
                            .padding(16)
                            .background(.white)
                    }
                    if settings.requireCode {
                        VStack(spacing: 4) {
                            Text("access code")
                                .font(.title2.monospaced())
                                .foregroundStyle(ConsoleTheme.silver)
                            Text(settings.accessCode)
                                .font(.system(size: 72, weight: .bold, design: .monospaced))
                                .tracking(6)
                                .lineLimit(1)
                                .minimumScaleFactor(0.45)
                        }
                    }
                }
                .padding(22)
                .background(ConsoleTheme.panel.opacity(0.75))
                .border(ConsoleTheme.silver.opacity(0.4))
            }

            RobotStatusCard(model: model)

            if model.httpsEnabled {
                Text("The certificate is self-signed: accept the browser's warning once.")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.78))
            }
        }
        .padding(.horizontal, 40)
        .padding(.bottom, settings.showDebugPad ? 180 : 0)
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(settings.congressMode ? CongressTheme.dark : ConsoleTheme.background)
    }
}

/// Robot connection and status, plus the EA diagnostics summary when it isn't connected.
struct RobotStatusCard: View {
    let model: AppModel

    var body: some View {
        let status = model.robotStatus
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Circle()
                    .fill(status.connected ? .green : .red)
                    .frame(width: 14, height: 14)
                Text(status.connected ? "Robot connected" : "Robot not connected")
                    .font(.title2.monospaced().bold())
                if model.robotKind == .simulated {
                    Text("SIMULATED")
                        .font(.caption.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(ConsoleTheme.panel)
                        .border(ConsoleTheme.silver)
                }
            }
            if status.connected {
                Text(Self.details(status))
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.78))
            } else if let diagnostics = model.accessoryDiagnostics {
                Text(diagnostics.summary)
                    .font(.title3)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                if let error = diagnostics.lastError {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.78))
                }
                Text("Pair the robot in Settings › Bluetooth (\"Double …\"), then dock the display.")
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.78))
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(ConsoleTheme.panel.opacity(0.58))
        .border(ConsoleTheme.silver.opacity(0.45))
    }

    static func details(_ status: RobotStatus) -> String {
        var parts: [String] = []
        if let battery = status.battery {
            parts.append("Battery \(Int((battery * 100).rounded())) %\(status.charging ? " (charging)" : "")")
        }
        parts.append("Kickstand \(status.kickstand.rawValue)")
        if let pole = status.poleHeight { parts.append("Pole \(Int((pole * 100).rounded())) %") }
        return parts.joined(separator: " · ")
    }
}
