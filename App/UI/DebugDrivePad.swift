import DoubleKit
import Observation
import SwiftUI

/// Local controls on the iPad (setting "Debug drive pad"). Acts as client `local-ipad` through
/// `SessionHub.local*`, at 20 Hz like a browser, so the same watchdogs apply.
///
/// Send loops live only while a finger is down (`@GestureState`, which also resets when the
/// system cancels the gesture) and while the iPad is the driver, the scene is active and no
/// E-STOP happened. Each loop sends its final zero/stop itself, after its last repeat.
struct DebugDrivePad: View {
    let model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    private var isDriver: Bool { model.driver?.isLocal == true }
    /// Controls may send: the iPad drives and the app is in the foreground.
    private var armed: Bool { isDriver && scenePhase == .active }

    var body: some View {
        let hub = model.hub
        let armed = armed
        let stops = model.emergencyStopCount
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                if isDriver {
                    Button("Release") { Task { await hub.localReleaseControl() } }
                        .buttonStyle(.bordered)
                } else {
                    Button("Take control") { Task { await hub.localTakeControl() } }
                        .buttonStyle(.borderedProminent)
                        .foregroundStyle(.black)
                }
                Button {
                    Task { await hub.emergencyStop() }
                } label: {
                    Label("E-STOP", systemImage: "exclamationmark.octagon.fill")
                        .font(.title3.bold()).frame(minWidth: 126, minHeight: 40)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.8, green: 0.08, blue: 0.04))
                .border(.white, width: 2)
            }

            HStack(alignment: .center, spacing: 16) {
                Joystick(armed: armed, stops: stops, hub: hub)
                VStack(spacing: 8) {
                    HoldButton(
                        title: "Pole ▲", armed: armed, stops: stops,
                        // A fresh press is a deliberate input: if an E-STOP is latched, re-arm it
                        // with a neutral drive (as a new joystick touch does), then move.
                        first: { [hub] in
                            if await hub.localPole(.up) == .eStopped {
                                await hub.localDrive(throttle: 0, turn: 0)
                                await hub.localPole(.up)
                            }
                        }
                    ) { pressed in
                        await hub.localPole(pressed ? .up : .stop)
                    }
                    HoldButton(
                        title: "Pole ▼", armed: armed, stops: stops,
                        // A fresh press is a deliberate input: if an E-STOP is latched, re-arm it
                        // with a neutral drive (as a new joystick touch does), then move.
                        first: { [hub] in
                            if await hub.localPole(.down) == .eStopped {
                                await hub.localDrive(throttle: 0, turn: 0)
                                await hub.localPole(.down)
                            }
                        }
                    ) { pressed in
                        await hub.localPole(pressed ? .down : .stop)
                    }
                    HStack(spacing: 8) {
                        Button("Park") { Task { await hub.localKickstand(.deploy) } }
                        Button("Stand") { Task { await hub.localKickstand(.retract) } }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!armed)
                }
            }
        }
        .padding(14)
        .background(.black.opacity(0.94))
        .border(ConsoleTheme.silver)
        .font(.body.monospaced())
        .buttonBorderShape(.roundedRectangle(radius: 2))
        .tint(ConsoleTheme.silver)
        .foregroundStyle(.white)
    }
}

/// One repeating send loop: `first` once, `repeat` at an interval until stopped, then `final`
/// once, all in the same task so the final zero/stop can't overtake an in-flight repeat. A new
/// loop waits for the previous one's final send.
@MainActor
@Observable
final class RepeatingSender {
    private(set) var isRunning = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var previous: Task<Void, Never>?

    func start(
        every interval: Duration,
        first: (@MainActor () async -> Void)? = nil,
        repeat send: @escaping @MainActor () async -> Void,
        final: @escaping @MainActor () async -> Void
    ) {
        guard task == nil else { return }
        let previous = previous
        isRunning = true
        task = Task { @MainActor in
            await previous?.value
            if let first, !Task.isCancelled { await first() }
            while !Task.isCancelled {
                await send()
                try? await Task.sleep(for: interval)
            }
            await final()
        }
    }

    func stop() {
        guard let task else { return }
        task.cancel()
        previous = task
        self.task = nil
        isRunning = false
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
    let armed: Bool
    /// `AppModel.emergencyStopCount`: a change stops the loop.
    let stops: Int
    let hub: SessionHub
    /// Stick position while a finger is down; `nil` after the gesture ends or is cancelled.
    @GestureState private var touch: CGPoint?
    @State private var stick = StickState()
    @State private var sender = RepeatingSender()
    nonisolated private static let radius: CGFloat = 80

    var body: some View {
        let radius = Self.radius
        ZStack {
            Circle().fill(ConsoleTheme.panel)
            Circle().stroke(ConsoleTheme.silver, style: StrokeStyle(lineWidth: 3, dash: [2, 5]))
            Circle()
                .fill(armed ? ConsoleTheme.orange : .gray)
                .frame(width: 60, height: 60)
                .offset(x: stick.x * radius, y: -stick.y * radius)
        }
        .frame(width: radius * 2, height: radius * 2)
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($touch) { value, touch, _ in touch = Self.stickPosition(value.location) }
        )
        .onChange(of: touch) { old, new in
            guard let new else { return stop() }
            // Only a new touch starts the loop: after a stop (E-STOP, lost driver) the finger
            // has to lift first. Each touch starts from neutral, which also re-arms the hub
            // after an E-STOP that happened while the stick was idle.
            if old == nil, armed {
                move(to: new)
                sender.start(
                    every: .milliseconds(50),
                    first: { [hub] in await hub.localDrive(throttle: 0, turn: 0) },
                    repeat: { [stick, hub] in await hub.localDrive(throttle: stick.y, turn: stick.x) },
                    final: { [hub] in await hub.localDrive(throttle: 0, turn: 0) }
                )
            } else if sender.isRunning {
                move(to: new)
            }
        }
        .onChange(of: armed) { _, armed in if !armed { stop() } }
        .onChange(of: stops) { stop() }
        .onDisappear { stop() }
        .accessibilityLabel("Drive joystick")
    }

    /// Finger location in the joystick's frame → stick position clamped to the unit circle.
    nonisolated private static func stickPosition(_ location: CGPoint) -> CGPoint {
        var x = location.x / radius - 1
        var y = 1 - location.y / radius
        let length = (x * x + y * y).squareRoot()
        if length > 1 { x /= length; y /= length }
        return CGPoint(x: x, y: y)
    }

    private func move(to position: CGPoint) {
        stick.x = position.x
        stick.y = position.y
    }

    private func stop() {
        sender.stop()
        move(to: .zero)
    }
}

/// Calls `action(true)` every 200 ms while pressed and `action(false)` once on release.
private struct HoldButton: View {
    let title: String
    let armed: Bool
    /// `AppModel.emergencyStopCount`: a change stops the repeats.
    let stops: Int
    /// Sent once at the start of each new press, before the first repeat.
    var first: (@MainActor () async -> Void)? = nil
    let action: @MainActor (Bool) async -> Void
    /// `true` while a finger is down; resets when the gesture ends or is cancelled.
    @GestureState private var pressed = false
    @State private var sender = RepeatingSender()

    var body: some View {
        Text(title)
            .font(.headline)
            .frame(width: 110, height: 44)
            .foregroundStyle(sender.isRunning ? Color.black : Color.white)
            .background(sender.isRunning ? ConsoleTheme.orange : ConsoleTheme.panel)
            .border(ConsoleTheme.silver)
            .opacity(armed ? 1 : 0.4)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($pressed) { _, pressed, _ in pressed = true }
            )
            .onChange(of: pressed) { _, pressed in
                guard pressed else { return sender.stop() }
                guard armed else { return }
                sender.start(
                    every: .milliseconds(200),
                    first: first,
                    repeat: { [action] in await action(true) },
                    final: { [action] in await action(false) }
                )
            }
            .onChange(of: armed) { _, armed in if !armed { sender.stop() } }
            .onChange(of: stops) { sender.stop() }
            .onDisappear { sender.stop() }
    }
}
