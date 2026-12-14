# Agent rules

iPad telepresence app for a Double robot: the iPad serves a web UI over HTTPS + WebSocket,
streams camera/mic to browsers with WebRTC, and drives the robot over External Accessory.
Design: `docs/research/architecture-plan.md`. Robot wire protocol: `docs/research/double-protocol.md`.

## Never

- Never open Xcode or edit `DoubleRobot.xcodeproj`. The project is generated from `project.yml`.
- Never commit or push unless the user asks. The repo is git + jj colocated.
- Never commit `Generated/`, `Config/Local.xcconfig`, `Config/Info.plist` or `*.xcodeproj`.

## Commands

| Command | What it does |
|---|---|
| `make gen` | Creates the TLS cert if missing, then `xcodegen generate`. **Run after adding, removing or renaming any file under `App/` or `Web/`, or after editing `project.yml`.** Package files (`Packages/DoubleKit`) don't need it. |
| `make test` | `swift test` for the DoubleKit package on macOS. Fast; run it after every package change. |
| `make build-sim` | Builds the app for the simulator (`SIM`, default "iPad Pro 11-inch (M5)"), unsigned. Warnings and errors only (`XB_FLAGS=` for the full log). |
| `make run-sim SIM_GUI=0 CONSOLE=0` | Builds, installs and launches in the simulator, then returns. Without `CONSOLE=0` it stays attached to the app's stdout. |
| `make stop-sim` / `make logs-sim` | Terminates the app / streams `os_log` for subsystem `doublerobot`. |
| `make dev-server` | Runs the server on the Mac with a simulated robot and no media (`http://localhost:8080`, `https://localhost:8443`). |
| `make build-device` / `run-device DEVICE=…` | Need `Config/Local.xcconfig` with a signing team. Agents usually can't do this. |

The first `make build-sim` downloads the WebRTC binary (stasel/WebRTC 159.0.0) into
`build/SourcePackages`; allow several minutes.

In the simulator the app listens on the Mac's ports (8443 HTTPS, 8080 HTTP). Open
`https://localhost:8443` and click through the certificate warning. For automated browser
tests use Chrome flags `--ignore-certificate-errors --use-fake-ui-for-media-stream
--use-fake-device-for-media-stream`. Ports can be changed with
`make run-sim SIM_ARGS="-HTTPSPort 9443 -HTTPPort 9080"`.
In Debug builds `WEB_ROOT` (set by `run-sim` to `$(PWD)/Web`) serves the web UI live from the repo.

### App in the simulator

- Launch arguments override any `AppSettings` key for one run (UserDefaults argument domain):
  `-displayOrientation auto`, `-cameraRotationTrim 90`, `-robotSource accessory`,
  `-showDebugPad YES`. Debug-only extras: `-AccessCode 1234` (pin the code for tests),
  `-OpenSettings YES` (settings open at launch), `-SimulateOrientationRefusal YES` (skip the
  system rotation request so only `OrientationCorrector` turns the UI), `-SimulatorAudio YES`.
- WebRTC audio I/O is **off in the simulator** by default: the voice-processing audio unit aborts
  the app (`AURemoteIO::Initialize` RPC timeout) when the first peer connects.
- There is no camera; `TestPatternCapturer` draws "▲ TOP" and a cyan "S0" square at the sensor
  buffer's raw top-left. In the browser, docked mode must show TOP upright and S0 bottom-left
  (rotation 270); auto/portrait shows S0 top-right (90).
- `simctl io screenshot` follows the rotated display, so docked mode looks upright in screenshots
  even though the UI is upside down on the panel. Check the `orientation` log line ("interface
  top-left at (834, 1210)" = upside down) or launch with `-SimulateOrientationRefusal YES`, which
  makes the screenshot show the UI upside down.
- Logs: `make logs-sim`, or `xcrun simctl spawn booted log show --last 2m --info --predicate
  'subsystem == "doublerobot"'`. Categories: `app`, `media`, `orientation`, `camera`, `robot`.
  Crash reports land in `~/Library/Logs/DiagnosticReports/DoubleRobot-*.ips`.

## Layout and ownership

| Path | Contents | Owner |
|---|---|---|
| `Packages/DoubleKit/Sources/DoubleProtocol` | Pure-Swift robot wire codec (DRCom), no deps | robot agent |
| `Packages/DoubleKit/Sources/DoubleRobot` | `RobotController` contract, `SimulatedRobot`, `ExternalAccessoryRobot` | robot agent |
| `Packages/DoubleKit/Sources/DoubleKit` | `Server/` (HTTP, WebSocket, TLS) and `Control/` (messages, sessions, drive safety, `MediaSignaling`); re-exports DoubleRobot | server agent |
| `Packages/DoubleKit/Sources/DoubleDevServer` | `double-dev-server` executable | server agent |
| `App/` | SwiftUI app, WebRTC media, orientation | app agent |
| `Web/` | Static browser UI, no build step | web agent |

The app imports only `DoubleKit` (it re-exports `DoubleRobot`). WebRTC is imported only in the app.
The app target's Swift module is `DoubleRobotApp` (`PRODUCT_MODULE_NAME`), because the package
already has a module named `DoubleRobot`; two modules with one name break the build.

App structure: `AppModel` (composition root, lifecycle, hub events → UI state), `AppSettings`
(UserDefaults), `Orientation/` (mask + geometry request + `OrientationCorrector`), `Media/`
(`MediaEngine` implements `MediaSignaling`; `VideoRotationSource` decides the frame rotation
tag, pixels are never rotated), `Server/` (TLS identity, addresses, local network prompt),
`UI/` (views; settings are an in-tree overlay, not a sheet, so they rotate with the UI).

Shared contracts: `DoubleRobot/RobotController.swift` and `DoubleKit/Control/MediaSignaling.swift`
(+ `ClientID.swift`). Don't change their signatures without telling the other owners.

Tests use Swift Testing (`import Testing`, `@Test`, `#expect`), one test target per module.

## Concurrency (Swift 6 language mode everywhere)

- Do **not** set `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` or enable Approachable Concurrency.
  ObjC delegates (WebRTC, AVCapture, Network) are called off the main thread; main-actor
  conformances would crash at runtime. Annotate isolation explicitly.
- `@MainActor`: `AppModel`, `AppSettings`, views, orientation types, `MediaEngine`, `PeerSession`
  (they own every WebRTC object), `ExternalAccessoryRobot`.
- `actor`: `WebServer`, `HTTPConnection`, `WebSocketSession`, `SessionHub`, `DriveLoop`, `SimulatedRobot`.
- Pure `struct` state machines with time passed in as a parameter: `DriveSafety`, `SessionRoster`,
  `WSFrameDecoder`, `HTTPRequestParser`. Test them synchronously.
- ObjC delegate proxies (`PeerDelegate`) are nonisolated `NSObject, @unchecked Sendable`, hold no
  mutable state, convert callbacks into `Sendable` values and hop with `Task { @MainActor in … }`.
  Capturers keep their state on a private serial queue (`@unchecked Sendable`), rotation behind
  `OSAllocatedUnfairLock`.
- `@preconcurrency import WebRTC` only in `App/` files that need WebRTC. Never let a non-Sendable
  WebRTC object cross an isolation boundary.
- Actors are reentrant: re-check state (client still present, role unchanged) after every `await`.
- Per-client ordering: one serial receive loop per WebSocket client; outbound messages go through a
  FIFO `AsyncStream` outbox drained by one writer task.

## Safety rules (robot)

- Every `RobotController` implementation has its own 500 ms drive watchdog.
- Every exit path stops the robot: socket close, driver change, app leaving `.active`, robot
  disconnect, `stop` from anyone.
- No background modes. The robot must stop when the app isn't in the foreground.

## TLS identity

`scripts/gen-cert.sh` writes `Generated/server.p12` (password `doublerobot`) and `server.cer`;
both are bundled at the app root. Load with `Bundle.main.url(forResource: "server",
withExtension: "p12")` → `SecPKCS12Import` with `kSecImportExportPassphrase: "doublerobot"`.
`FORCE=1 make gen` regenerates; `CERT_IPS=192.168.1.50 FORCE=1 make gen` adds IP SANs.
