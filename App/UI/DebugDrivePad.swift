import DoubleKit
import Observation
import SwiftUI

/// Local controls on the iPad (setting "Debug drive pad"). Acts as client `local-ipad` through
/// `SessionHub.local*`, at 20 Hz like a browser, so the same watchdogs apply.
struct DebugDrivePad: View {
    let model: AppModel
    @State private var stick = StickState()

    private var isDriver: Bool { model.driver?.isLocal == true }

    var body: some View {
        let hub = model.hub
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                if isDriver {
                    Button("Release") { Task { await hub.localReleaseControl() } }
                        .buttonStyle(.bordered)
                } else {
                    Button("Take control") { Task { await hub.localTakeControl() } }
                        .buttonStyle(.borderedProminent)
                }
                Button {
                    Task { await hub.emergencyStop() }
                } label: {
                    Text("E-STOP").font(.headline.bold()).frame(minWidth: 90)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }

            HStack(alignment: .center, spacing: 16) {
                Joystick(stick: stick, enabled: isDriver, hub: hub)
                VStack(spacing: 8) {
                    HoldButton(title: "Pole ▲", enabled: isDriver) { pressed in
                        await hub.localPole(pressed ? .up : .stop)
                    }
                    HoldButton(title: "Pole ▼", enabled: isDriver) { pressed in
                        await hub.localPole(pressed ? .down : .stop)
                    }
                    HStack(spacing: 8) {
                        Button("Park") { Task { await hub.localKickstand(.deploy) } }
                        Button("Stand") { Task { await hub.localKickstand(.retract) } }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!isDriver)
                }
            }
        }
        .padding(14)
        .background(Color(white: 0.1).opacity(0.9), in: RoundedRectangle(cornerRadius: 20))
        .foregroundStyle(.white)
    }
}

@MainActor
@Observable
final class StickState {
    /// -1...1, +x right, +y forward.
    var x = 0.0
    var y = 0.0
}

private struct Joystick: View {
    let stick: StickState
    let enabled: Bool
    let hub: SessionHub
    @State private var loop: Task<Void, Never>?
    private let radius: CGFloat = 80

    var body: some View {
        ZStack {
            Circle().fill(.white.opacity(0.12))
            Circle().stroke(.white.opacity(0.4), lineWidth: 2)
            Circle()
                .fill(enabled ? Color.accentColor : .gray)
                .frame(width: 60, height: 60)
                .offset(x: stick.x * radius, y: -stick.y * radius)
        }
        .frame(width: radius * 2, height: radius * 2)
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard enabled else { return }
                    var x = value.location.x / radius - 1
                    var y = 1 - value.location.y / radius
                    let length = (x * x + y * y).squareRoot()
                    if length > 1 { x /= length; y /= length }
                    stick.x = x
                    stick.y = y
                    if loop == nil { startLoop() }
                }
                .onEnded { _ in release() }
        )
        .onDisappear { release() }
        .accessibilityLabel("Drive joystick")
    }

    /// Sends the stick at 20 Hz while held.
    private func startLoop() {
        let stick = stick
        let hub = hub
        loop = Task {
            while !Task.isCancelled {
                await hub.localDrive(throttle: stick.y, turn: stick.x)
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func release() {
        loop?.cancel()
        loop = nil
        stick.x = 0
        stick.y = 0
        let hub = hub
        Task { await hub.localDrive(throttle: 0, turn: 0) }
    }
}

/// Calls `action(true)` every 200 ms while pressed and `action(false)` once on release.
private struct HoldButton: View {
    let title: String
    let enabled: Bool
    let action: @MainActor (Bool) async -> Void
    @State private var repeater: Task<Void, Never>?

    var body: some View {
        Text(title)
            .font(.headline)
            .frame(width: 110, height: 44)
            .background(.white.opacity(repeater == nil ? 0.15 : 0.35), in: RoundedRectangle(cornerRadius: 10))
            .opacity(enabled ? 1 : 0.4)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard enabled, repeater == nil else { return }
                        repeater = Task {
                            while !Task.isCancelled {
                                await action(true)
                                try? await Task.sleep(for: .milliseconds(200))
                            }
                        }
                    }
                    .onEnded { _ in
                        repeater?.cancel()
                        repeater = nil
                        Task { await action(false) }
                    }
            )
    }
}
