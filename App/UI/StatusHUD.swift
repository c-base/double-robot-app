import DoubleKit
import SwiftUI

/// Full-width telemetry bar: robot, iPad, clients and driver, live drive input.
/// `RootView` fades it out while video is showing; a tap brings it back.
struct StatusHUD: View {
    let model: AppModel

    var body: some View {
        let robot = model.robotStatus
        let ipad = model.ipadStatus
        FlowLayout(spacing: 14) {
            if model.settings.congressMode {
                Label("40C3", systemImage: "video.slash").foregroundStyle(CongressTheme.green)
            }
            reading(robot.connected ? .green : .red, "Robot", robot.connected ? nil : "off", prominent: true)
            if robot.connected {
                if let battery = robot.battery {
                    reading(nil, "Battery", "\(percent(battery))\(robot.charging ? " charging" : "")")
                }
                reading(robot.kickstand == .retracted ? .green : .yellow, "Stand", robot.kickstand.rawValue)
                if let pole = robot.poleHeight { reading(nil, "Pole", percent(pole)) }
            }
            reading(ipad.thermal == .nominal || ipad.thermal == .fair ? nil : .orange, "Display",
                 [ipad.battery.map(percent), ipad.thermal == .nominal ? nil : ipad.thermal.rawValue]
                    .compactMap { $0 }.joined(separator: " "))
            reading(nil, "Browsers", "\(model.remoteClients.count)")
            if let driver = model.driver {
                reading(nil, "Driver", driver.name ?? (driver.isLocal ? "Local operator" : "Guest"), prominent: true)
            }
            if let drive = driveText { reading(.green, "Drive", drive) }
            if let pose = model.simulatedPose {
                reading(nil, "Sim",
                     String(format: "x %.2f y %.2f %.0f°", pose.x, pose.y, pose.heading * 180 / .pi))
            }
        }
        .font(.subheadline.monospaced().bold())
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background((model.settings.congressMode ? CongressTheme.dark : ConsoleTheme.background).opacity(0.94))
        .overlay(alignment: .bottom) { (model.settings.congressMode ? CongressTheme.green : ConsoleTheme.orange).frame(height: 2) }
        .allowsHitTesting(false)
    }

    private var driveText: String? {
        let out = model.outputs
        if out.throttle != 0 || out.turn != 0 || out.pole != .stop {
            var text = String(format: "▲%+.2f ▶%+.2f", out.throttle, out.turn)
            if out.pole != .stop { text += " pole \(out.pole.rawValue)" }
            return text
        }
        if let input = model.driveInput, input.result != .accepted, input.throttle != 0 || input.turn != 0 {
            switch input.result {
            case .expired: return "blocked: rotation expired"
            case .videoRequired: return "blocked: no video"
            case .eStopped: return "blocked: E-STOP (release to re-arm)"
            default: return "blocked: not driver"
            }
        }
        return nil
    }

    private func percent(_ value: Double) -> String { "\(Int((value * 100).rounded()))%" }

    private func reading(_ dot: Color?, _ title: String, _ value: String?, prominent: Bool = false) -> some View {
        HStack(spacing: 5) {
            if let dot { Circle().fill(dot).frame(width: 9, height: 9) }
            Text(title.uppercased())
                .font(prominent ? .headline.weight(.black) : .caption.bold())
                .tracking(0.6)
                .foregroundStyle(prominent ? (model.settings.congressMode ? CongressTheme.green : ConsoleTheme.orange) : ConsoleTheme.silver)
            if let value, !value.isEmpty { Text(value) }
        }
        .lineLimit(1)
        .fixedSize()
    }
}

/// Lays children out in rows, wrapping when the next one doesn't fit; rows are centered.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(width: bounds.width, subviews: subviews) {
            var x = bounds.minX + (bounds.width - row.width) / 2
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: .unspecified)
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func rows(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if needed > width, !current.indices.isEmpty {
                rows.append(current)
                current = Row()
            }
            current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}
