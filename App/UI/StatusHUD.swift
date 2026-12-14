import DoubleKit
import SwiftUI

/// One row of status chips at the top: robot, iPad, clients and driver, live drive input.
/// `RootView` fades it out while video is showing; a tap brings it back.
struct StatusHUD: View {
    let model: AppModel

    var body: some View {
        let robot = model.robotStatus
        let ipad = model.ipadStatus
        FlowLayout(spacing: 6) {
            chip(robot.connected ? .green : .red, "Robot", robot.connected ? nil : "off")
            if robot.connected {
                if let battery = robot.battery {
                    chip(nil, "Battery", "\(percent(battery))\(robot.charging ? " charging" : "")")
                }
                chip(robot.kickstand == .retracted ? .green : .yellow, "Stand", robot.kickstand.rawValue)
                if let pole = robot.poleHeight { chip(nil, "Pole", percent(pole)) }
            }
            chip(ipad.thermal == .nominal || ipad.thermal == .fair ? nil : .orange, "iPad",
                 [ipad.battery.map(percent), ipad.thermal == .nominal ? nil : ipad.thermal.rawValue]
                    .compactMap { $0 }.joined(separator: " "))
            chip(nil, "Browsers", "\(model.remoteClients.count)")
            if let driver = model.driver {
                chip(.blue, "Driver", driver.name ?? (driver.isLocal ? "iPad" : "Guest"))
            }
            if let drive = driveText { chip(.green, "Drive", drive) }
            if let pose = model.simulatedPose {
                chip(.purple, "Sim",
                     String(format: "x %.2f y %.2f %.0f°", pose.x, pose.y, pose.heading * 180 / .pi))
            }
        }
        .font(.footnote.monospacedDigit())
        .foregroundStyle(.white)
        .padding(8)
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 20))
        .padding(.horizontal, 12)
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
            case .videoRequired: return "blocked: no video"
            case .eStopped: return "blocked: E-STOP (release to re-arm)"
            default: return "blocked: not driver"
            }
        }
        return nil
    }

    private func percent(_ value: Double) -> String { "\(Int((value * 100).rounded()))%" }

    private func chip(_ dot: Color?, _ title: String, _ value: String?) -> some View {
        HStack(spacing: 5) {
            if let dot { Circle().fill(dot).frame(width: 9, height: 9) }
            Text(title).fontWeight(.semibold)
            if let value, !value.isEmpty { Text(value).foregroundStyle(.white.opacity(0.8)) }
        }
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(.white.opacity(0.12), in: Capsule())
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
