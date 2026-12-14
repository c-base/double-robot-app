import DoubleKit
import SwiftUI

/// Shown while no browser is connected: how to connect (URL, QR code, access code) and the
/// robot's state, including External Accessory diagnostics while the robot isn't connected.
struct IdleScreen: View {
    let model: AppModel

    var body: some View {
        let settings = model.settings
        VStack(spacing: 28) {
            VStack(spacing: 6) {
                Text("Double")
                    .font(.system(size: 56, weight: .bold, design: .rounded))
                Text("Open this address in a browser on the same network")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }

            if model.browserURLs.isEmpty {
                Label("No network. Connect the iPad to Wi-Fi.", systemImage: "wifi.slash")
                    .font(.title2.bold())
                    .foregroundStyle(.orange)
            } else {
                VStack(spacing: 8) {
                    ForEach(Array(model.browserURLs.prefix(3).enumerated()), id: \.offset) { index, url in
                        Text(url)
                            .font(.system(size: index == 0 ? 40 : 24, weight: .semibold, design: .monospaced))
                            .foregroundStyle(index == 0 ? .white : .secondary)
                            .minimumScaleFactor(0.5)
                            .lineLimit(1)
                    }
                }
            }

            if let qr = model.qrURL {
                QRCodeImage(text: qr)
                    .frame(width: 280, height: 280)
                    .padding(14)
                    .background(.white, in: RoundedRectangle(cornerRadius: 18))
            }

            if settings.requireCode {
                VStack(spacing: 4) {
                    Text("Access code")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    Text(settings.accessCode)
                        .font(.system(size: 72, weight: .heavy, design: .monospaced))
                        .tracking(12)
                }
            }

            RobotStatusCard(model: model)

            if model.httpsEnabled {
                Text("The certificate is self-signed: accept the browser's warning once.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(40)
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                    .font(.title2.bold())
                if model.robotKind == .simulated {
                    Text("SIMULATED")
                        .font(.caption.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.purple, in: Capsule())
                }
            }
            if status.connected {
                Text(Self.details(status))
                    .font(.title3)
                    .foregroundStyle(.secondary)
            } else if let diagnostics = model.accessoryDiagnostics {
                Text(diagnostics.summary)
                    .font(.title3)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                if let error = diagnostics.lastError {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Text("Pair the robot in Settings › Bluetooth (\"Double …\"), then dock the iPad.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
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
