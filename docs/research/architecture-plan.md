# Double telepresence iPad app: architecture, technology choices, implementation plan

## What I checked first

- **Repo**: `/Users/hrmny/code/rnd/double-robot-app` has no commits yet. It's colocated with jj (there is a `.jj/` directory).
- **Toolchain**: Xcode 26.3 (17C529), Swift 6.2.4, XcodeGen 2.49.1, arm64 Mac. Both Homebrew OpenSSL 4.1.1 (first on PATH) and `/usr/bin/openssl` (LibreSSL 3.3.6) are installed. No codesigning identities.
- **Simulators**: "iPad Pro 11-inch (M5)" and others exist.
- **stasel/WebRTC**: the latest tag is **159.0.0** (`git ls-remote`). Its `Package.swift` declares the binary target `https://github.com/stasel/WebRTC/releases/download/159.0.0/WebRTC-M159.xcframework.zip` with checksum `34c3be7f…affa7`. I streamed the zip listing and it has slices `ios-arm64`, **`ios-x86_64_arm64-simulator`**, `ios-…-maccatalyst` and `macos-x86_64_arm64`, plus `PrivacyInfo.xcprivacy`. The simulator slice includes `RTCMTLVideoView.h`. Headers confirm:
  - `RTCVideoFrame initWithBuffer:rotation:timeStampNs:`
  - `RTCVideoRotation` values 0/90/180/270
  - `RTCMTLVideoView.videoContentMode`
  - `rotationOverride`
  - `RTCRtpTransceiver setDirection:error:`, `setCodecPreferences:error:`, `setHeaderExtensionsToNegotiate:error:`
  - `RTCAudioSessionConfiguration webRTCConfiguration/setWebRTCConfiguration:`
  - `RTCPeerConnection` methods with `completionHandler:`, which Swift imports as `async` variants
- **Useful find**: `/Users/hrmny/code/rnd/Basic-Control-SDK-iOS` is the official Double Basic Control SDK (v0.9.1, 2021).
  - Its sample `Info.plist` uses the External Accessory protocol **`com.doublerobotics.pancho`**. Use that value in `UISupportedExternalAccessoryProtocols`, and have the protocol agent confirm it.
  - `DRDouble.h` shows the robot surface: `variableDrive:turn:`, `poleUp/Down/Stop`, `deploy/retractKickstands`, `batteryPercent`, `batteryIsCharging`, `batteryIsFullyCharged`, `poleHeightPercent`, `kickstandState`, `firmwareVersion`, `serial`, `headPowerOn/Off`, and the delegate callback `doubleDriveShouldUpdate:`. That callback means the robot **pulls** drive values at its own rate.
  - The binary `DoubleControlSDK.framework` is a static Mach-O object for armv7/arm64, device only. It could be linked on device builds as a fallback robot implementation if reimplementing the protocol stalls.
- **iPadOS 26 orientation** (TN3192):
  - `UIRequiresFullScreen` is deprecated in iPadOS 26, but still honored when you build with the iOS 26 SDK.
  - `prefersInterfaceOrientationLocked` (iOS 26+) is "not guaranteed".
  - Forum reports say `supportedInterfaceOrientations` isn't reliably enforced on iPadOS 26.x.
  - So the plan doesn't rely on forced system orientation alone (see decision 6).
- **Local network privacy** (TN3179):
  - Listening for and accepting incoming TCP does **not** need the permission.
  - Sending UDP unicast **does**, and WebRTC ICE sends it. So the HTTPS server works without the permission, but WebRTC media fails silently if it's denied or the prompt hasn't been answered.
  - The prompt can be triggered at launch by `connect()`-ing a UDP socket to a link-local IPv6 address (TN3179 has the sample code).
  - The simulator doesn't enforce the permission.

---

## Decisions

### 1. Video/audio transport: WebRTC with stasel/WebRTC 159.0.0, pinned with `exactVersion`

- **Why not JPEG over WebSocket**: no audio, TCP head-of-line blocking, roughly 10× the bandwidth, and no echo cancellation. A telepresence robot needs two-way audio with echo cancellation, and only WebRTC gives that (VoiceProcessingIO on iOS, `echoCancellation` in the browser).
- **Signaling**: JSON over the same WebSocket the iPad serves (`/ws`). Trickle ICE in both directions.
- **The browser makes the offer; the iPad answers.**
  - The browser is the side that knows whether it has a camera and mic. With media it adds `sendrecv` transceivers; if getUserMedia fails or the page isn't a secure context, it adds `recvonly` ones.
  - Any viewer can renegotiate just by sending a new offer, and the iPad needs no "perfect negotiation" glare handling.
  - Server rule: **every `offer` replaces that client's existing peer connection.**
- **Per-client peer connections**: one per WebSocket client, up to `maxMediaPeers = 3`. All of them share one `RTCVideoSource` and one audio source. Clients beyond that get control and status but no media (`error media_full`).
- **What the iPad presents**: only the "presenter" is shown full-screen and heard. The presenter is the driver if there is one, otherwise the oldest peer that is receiving video. For every other peer the iPad sets the remote audio track's `isEnabled = false` and doesn't render its video.
- **ICE**:
  - No ICE servers by default; host candidates are enough on a LAN. An optional STUN URL in settings is sent to browsers in `welcome.iceServers` and used by the iPad too.
  - iPad `RTCConfiguration`: `sdpSemantics = .unifiedPlan`, `bundlePolicy = .maxBundle`, `rtcpMuxPolicy = .require`, `continualGatheringPolicy = .gatherContinually`.
  - Known quirk: Chrome without camera permission (viewer mode or the plain-HTTP port) hides its host candidates as mDNS `.local` names, and native libwebrtc won't resolve them. This still connects, because the iPad's real IP candidates let the browser's connectivity checks reach it and the iPad learns a peer-reflexive candidate.
- **Codecs and bitrate**:
  - The browser puts H.264 first with `transceiver.setCodecPreferences` (hardware encode/decode on both ends; VP8 fallback is automatic).
  - The iPad video sender uses `degradationPreference = maintainFramerate`, `maxBitrateBps = 2_500_000`, `maxFramerate = 30`. Capture is 1280×720 at 30 fps.
- **Reconnects**:
  - **WebSocket drops**: the browser reconnects with backoff (0.5 s doubling to 5 s), keeps its local media stream (no second permission prompt), and on `welcome` builds a fresh peer connection and sends a new offer.
  - **Media failure**: if the peer connection goes `failed`, or stays `disconnected` for more than 3 s while the WebSocket is open, the browser sends a new offer on a fresh peer connection. That's a full renegotiation; I chose it over ICE restart because it's simpler and fast enough on a LAN.
  - **Server side**: a WebSocket close closes that client's peer connection.
  - **Driver reclaim**: a reconnect that presents the same `clientKey` (kept in `sessionStorage`, so it's per tab and survives a reload) within 15 s of losing the socket gets the driver role back.

### 2. HTTP + WebSocket server: hand-rolled on Network.framework `NWListener`, with my own HTTP/1.1 parser and RFC 6455 framing

- **Why not `NWProtocolWebSocket`**: once it's in the listener's protocol stack, every connection must be a WebSocket upgrade. You can't serve `GET /index.html` on the same port. A WebSocket on a second port is a bad idea with a self-signed certificate: Firefox stores certificate exceptions per host and port, and a `wss` connection to a port the user never clicked through fails silently. So the static files and `/ws` must share one TLS port.
- **Why not FlyingFox** (0.28.0, Swift 6.2-native): it has no TLS. It uses BSD sockets.
- **Why not Swifter**: it's unmaintained, has no TLS, and isn't Swift 6 clean.
- **Why not Hummingbird 2**: TLS needs NIOTransportServices or NIOSSL, which brings about 10 transitive packages (swift-nio, swift-log, swift-metrics, service-lifecycle, http-types…). That's too heavy for serving three files and one socket.
- **Why the iOS 26 `NetworkListener`/`NetworkConnection` structured-concurrency API is out**: it would force an iOS 26 minimum, and I'm targeting iOS 17 (see the deployment target note below).
- **What the hand-rolled server covers**:
  - The surface is small: `GET` static files with `Connection: close`, plus one upgrade path.
  - The framing code is about 200 lines. It's pure Swift in the `DoubleKit` package, so `swift test` on macOS can unit-test it, including the RFC 6455 test vector: key `dGhlIHNhbXBsZSBub25jZQ==` should produce accept `s3pPLMBiTxaQ9kYGzzhZRbK+xOo=`.
  - Network.framework and Security exist on macOS too, so an integration test can start the real listener on an ephemeral port and talk to it with `URLSessionWebSocketTask`.
- **Ports**:
  - **8443 (HTTPS)**: the full UI and `wss://…/ws`.
  - **8080 (plain HTTP)**: the same UI and `ws://`, plus `/cert` (downloads the DER certificate). This is the fallback when `wss` with the self-signed certificate fails, which is a known Safari risk. On this port the browser can't send camera or mic, but viewing, audio from the iPad, and driving all work, because RTCPeerConnection isn't restricted to secure contexts.
  - Both ports can be overridden with UserDefaults launch arguments (`-HTTPSPort 9443 -HTTPPort 9080`), which matters on the simulator because it shares the Mac's ports.
- **Hardening**:
  - Check that the `Origin` header's host equals the `Host` header, to block cross-site WebSocket hijacking.
  - Maximum 16 KB of headers, 64 KB per WebSocket message, 8 clients.
  - Never echo `Sec-WebSocket-Extensions`, so compression is never negotiated.
  - Client frames must be masked; reject unmasked frames.

### 3. HTTPS: a self-signed EC P-256 certificate generated by a script when the project is generated, git-ignored, unique per checkout, bundled as `server.p12`, and loaded with `SecPKCS12Import` → `sec_identity_create` → `sec_protocol_options_set_local_identity`

- **Why build time rather than runtime generation** with swift-certificates, swift-crypto and keychain handling:
  - No runtime dependencies and no keychain identity code.
  - The certificate stays the same across reinstalls, so each browser clicks through once.
  - Generating per checkout and keeping it out of git avoids shipping a shared private key.
  - The trade-off is that the subject alternative names can't contain the iPad's DHCP address. For click-through that doesn't matter.
- **Users who want no warning at all**: set `CERT_IPS=192.168.1.50` (with a DHCP reservation), regenerate, then install `/cert` from port 8080 and trust it on their laptop or phone.
- **`scripts/gen-cert.sh`** (idempotent: skips if `Generated/server.p12` exists unless `FORCE=1`):
  ```sh
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout Generated/server.key -out Generated/server.pem -days 825 \
    -subj "/CN=Double Robot" \
    -addext "subjectAltName=DNS:double-robot.local,DNS:localhost,IP:127.0.0.1${CERT_IPS:+,IP:${CERT_IPS//,/,IP:}}" \
    -addext "extendedKeyUsage=serverAuth" -addext "keyUsage=digitalSignature" \
    -addext "basicConstraints=critical,CA:FALSE"
  openssl pkcs12 -export -inkey Generated/server.key -in Generated/server.pem \
    -out Generated/server.p12 -passout pass:doublerobot \
    -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1   # SecPKCS12Import-compatible with OpenSSL 3/4 and LibreSSL
  openssl x509 -in Generated/server.pem -outform der -out Generated/server.cer
  ```
  The certificate settings follow Apple's TLS server certificate rules (825 days or less, a subject alternative name, extended key usage `serverAuth`), so trusting it manually works on Apple platforms.
- **Plain HTTP fallback**: yes, on port 8080, as described above. The page shows a banner: "Not secure: your camera/mic can't be sent. Use https://IP:8443".

### 4. Web UI: static vanilla files, no build step, ES modules, served from the bundled `Web/` folder

- **Live editing in the simulator**: in Debug builds the server serves files from `ProcessInfo.environment["WEB_ROOT"]` when that's set. For example, `SIMCTL_CHILD_WEB_ROOT=$(PWD)/Web xcrun simctl launch …` gives live editing with no rebuild, because the simulator can read the Mac's filesystem.
- **Control channel**: all control messages travel on the signaling WebSocket. The schema is below.

### 5. Safety

- **Single active driver**:
  - The first client that joins with `wantControl` becomes the driver; everyone else is a viewer.
  - Viewers get a "Take control" button. A takeover is immediate: the old driver is demoted and told, and the robot stops on the handoff. You can turn takeover off with the `allowTakeover` setting (default on). I chose this because a stale tab holding control would otherwise lock everyone out.
  - When the driver leaves, nobody is promoted automatically; a viewer shouldn't suddenly be driving without knowing it.
- **Drive watchdog**:
  - The browser sends `drive` at 20 Hz while input is non-zero, then one zero on release.
  - A server-side `DriveLoop` ticks at 20 Hz and sends the current target to `robot.drive`. If no `drive` arrived from the driver within **400 ms**, the target becomes zero.
  - The pole gets the same treatment: `pole up/down` must be refreshed every 200 ms or it becomes `poleStop` after **600 ms**.
  - Robot implementations must also have their own internal watchdog at 500 ms, as defense in depth.
- **Everything stops (drive 0 and pole stop) when**:
  - the driver's WebSocket closes,
  - driver changes,
  - the app leaves `.active`,
  - the robot disconnects,
  - anyone sends `stop` (an emergency stop is allowed from any role, including viewers and the iPad's local pad),
  - or the driver's peer connection is `disconnected/failed`, when `requireVideoForDriving` is on (default on, a setting). With that rule, `drive` is ignored until the peer connection is `connected` again, so nobody drives blind.
- **Client-side checks**: the browser stops sending drive on `blur`, on `visibilitychange` to hidden, and when the video stalls (no `requestVideoFrameCallback` for 1 s; it shows "VIDEO STALLED").
- **Speed limiting**: server-side scaling by `maxSpeed` (default 0.6) and `maxTurn` (default 0.7). Holding Shift in the browser boosts to 1.0 × max. Acceleration away from zero is slew-limited (3.0/s); deceleration to zero is immediate.
- **Access code**: a 4-digit code (setting `requireCode`, default on) is shown on the iPad idle screen and embedded in the QR URL as `#code=1234`. The browser keeps it in `localStorage`. A wrong code gets `error bad_code` and the socket closes.

### 6. Orientation: a mode setting, a system orientation request, and a self-correcting rotation

**Setting `displayOrientation`**: `.auto` (follow the system; for use undocked) or `.docked` (wants `portraitUpsideDown`). Default `.docked`.

Applied in three layers:
1. `Info.plist` declares all four orientations, which iPadOS 26 requires. It also sets `UIRequiresFullScreen = YES`: deprecated, but honored with the iOS 26 SDK, and it gives kiosk behavior with no Split View or Slide Over.
2. `AppDelegate.application(_:supportedInterfaceOrientationsFor:)` returns `OrientationController.mask`. On a mode change, call `rootViewController.setNeedsUpdateOfSupportedInterfaceOrientations()` and `windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))`. On iOS 26 also set `prefersInterfaceOrientationLocked`.
3. **Self-correction** handles the case where the system doesn't honor the request (Control Center rotation lock, iPadOS 26 bugs). An `InterfaceOrientationObserver` uses KVO on `windowScene.effectiveGeometry` (KVO-compliant since iOS 16; it fires on portrait↔upside-down flips, which `layoutSubviews` doesn't). If the actual interface orientation ≠ the desired one, `OrientationCorrector` rotates the root SwiftUI content by the difference (180°; for ±90° it also swaps width and height inside a GeometryReader).

The correction is computed relative to the **actual** orientation, so the screen can't end up rotated twice. The only content that isn't rotated is system UI (alerts, keyboard), and this kiosk app doesn't use either.

**Camera rotation**: frames are tagged with `RTCVideoFrame.rotation`. Pixels are never rotated in the app.
- **Capture**: a custom `CameraCapturer` (an `RTCVideoCapturer` subclass using an `AVCaptureSession`, the front camera, and `AVCaptureVideoDataOutput` in NV12 `420YpCbCr8BiPlanarFullRange`). The connection's `videoRotationAngle` stays at 0, so buffers stay in the sensor's native landscape orientation. Each frame gets an `RTCVideoRotation` from `VideoRotationSource`:
  - `.docked`: a fixed **270** (portrait is 90 in AVFoundation's angle convention; +180), plus `cameraRotationTrim`.
  - `.auto`: `AVCaptureDevice.RotationCoordinator(device:previewLayer:nil).videoRotationAngleForHorizonLevelCapture`, observed with KVO. That angle is based on gravity, so it's correct even with the interface orientation locked, and also when docked (the iPad stands vertically), plus the trim.
  - `cameraRotationTrim` is a 0/90/180/270 setting, so a model-specific mismatch can be fixed on the device without recompiling.
  - The value is stored in an `OSAllocatedUnfairLock<RTCVideoRotation>` (iOS 16+; `Mutex` would need iOS 18).
- **Why rotation metadata**: libwebrtc sends the rotation in the RTP header extension `urn:3gpp:video-orientation` (CVO). Chrome and Safari offer it and render the frame rotated at zero cost. If a browser doesn't negotiate CVO, libwebrtc's broadcaster rotates in software before encoding, so it falls back automatically. Encoder resolution never changes when the rotation changes, so there's no renegotiation and no keyframe burst.
- **Why not `AVCaptureConnection.videoRotationAngle`**: on a data output it physically rotates every buffer (an extra copy at 90/270), and changing it mid-session reconfigures the pipeline and causes a glitch.
- **Why not a CIImage transform**: an extra GPU pass, a pixel-buffer pool and added latency for nothing.
- **Mirroring**:
  - The outgoing iPad stream is **not** mirrored, so the remote user sees the room as it is and text reads correctly.
  - The iPad's local self-preview **is** mirrored (`transform = CGAffineTransform(scaleX: -1, y: 1)`).
  - The browser's own self-view is mirrored with CSS `transform: scaleX(-1)`.
  - Neither side mirrors the other person's face. `RTCMTLVideoView` honors incoming frame rotation, which also covers phones in portrait.

### 7. Info.plist

| Key | Value |
|---|---|
| `NSCameraUsageDescription` | "Shows your surroundings to the remote driver." |
| `NSMicrophoneUsageDescription` | "Lets the remote person hear you." |
| `NSLocalNetworkUsageDescription` | "Streams video and audio to browsers on your local network." |
| `UISupportedExternalAccessoryProtocols` | `[com.doublerobotics.pancho]` (from the Double SDK sample; the protocol agent should confirm) |
| `UIRequiresPersistentWiFi` | `true` |
| `UIRequiresFullScreen` | `true` (deprecated; see decision 6) |
| `UIStatusBarHidden` | `true`; also `.statusBarHidden()` and `.persistentSystemOverlays(.hidden)` in SwiftUI |
| `UISupportedInterfaceOrientations` and `~ipad` | all four |
| `UILaunchScreen` | `{}` |
| `UIApplicationSceneManifest` | `{UIApplicationSupportsMultipleScenes: false}` |
| `ITSAppUsesNonExemptEncryption` | `false` |
| `UIBackgroundModes` | **none** |

No background modes, on purpose. The robot must stop when the app isn't in the foreground, and `external-accessory` in the background would only invite unsafe states.
- The Mac never sees the local network prompt in the simulator. On a device, `LocalNetworkPrompt.trigger()` runs at the first `.active` so the prompt appears while someone is holding the iPad, not later when the first remote session starts.
- No `NSBonjourServices` is needed, because nothing is advertised.
- Idle timer: `UIApplication.shared.isIdleTimerDisabled = true` is set again on every `scenePhase == .active`.
- Recommend Guided Access in the README for real deployments.

### 8. Project layout

- An XcodeGen app target plus a local SwiftPM package, `Packages/DoubleKit`, holding everything that isn't UI or WebRTC.
- **Deployment target iOS 17.0**. That's needed for `RotationCoordinator`, `videoRotationAngle` and `@Observable`. It covers iPad 6th generation and later, which matters because old iPads often live in Doubles. stasel needs iOS 15 or later.
- Swift 6 language mode everywhere.

### 9. Swift 6 concurrency

- **Do NOT set `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`**. With it, the ObjC delegate conformances (WebRTC, AVCapture, Network callbacks) become main-actor-isolated conformances, and Swift 6.2 adds runtime isolation checks that crash when those delegates are called off the main thread. Leave Approachable Concurrency off too (no surprise `nonisolated(nonsending)` semantics). Annotate isolation explicitly:

| Component | Isolation |
|---|---|
| `AppModel`, `AppSettings`, all views, `OrientationController`, `InterfaceOrientationObserver` | `@MainActor` (`@Observable`) |
| `MediaEngine`, `PeerSession` (own every WebRTC object: factory, peer connections, tracks, views) | `@MainActor final class` |
| `PeerDelegate: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable` | Nonisolated. Turns callbacks into `Sendable` value events (`IceCandidate` strings, connection-state enums) and calls an `@Sendable` closure that hops with `Task { @MainActor in … }`. Holds no mutable state. |
| `CameraCapturer`, `TestPatternCapturer`: `RTCVideoCapturer` subclasses, `@unchecked Sendable` | All their state is on a private serial `DispatchQueue`; rotation sits behind `OSAllocatedUnfairLock`. |
| `WebServer`, `HTTPConnection`, `WebSocketSession`, `SessionHub`, `DriveLoop`, `SimulatedRobot` | `actor` (in DoubleKit) |
| `DriveSafety`, `SessionRoster`, `WSFrameDecoder`, `HTTPRequestParser` | Pure `struct` state machines, tested synchronously, with time injected as a parameter |
| `ExternalAccessoryRobot` | `@MainActor final class` (EA streams are scheduled on the main run loop and `EAAccessoryManager` notifications arrive on main). It's automatically `Sendable`, so it satisfies the `Sendable` async protocol. |

- **WebRTC import**: `@preconcurrency import WebRTC` in the `App/Media/*` files only.
- **Remote tracks need no delegate hop**: with Unified Plan, the remote tracks exist on `transceiver.receiver.track` right after `setRemoteDescription`. `MediaEngine` reads them on the main actor inside `handleOffer`, so no non-Sendable `RTCVideoTrack` ever crosses an isolation boundary. The delegate only carries ICE candidates and state changes.
- **`NWConnection`/`NWListener`**: these are `Sendable` in the SDK. Callbacks are bridged with `withCheckedThrowingContinuation`, and all connections share one serial `DispatchQueue("server.io")`.
- **Message ordering**: each client gets a serial receive loop (`for try await text in session.messages { await hub.handle(text, from:) }`), so an `offer` is always handled before that client's `ice`. `SessionHub` must re-check client existence and role after each `await`, because actors are reentrant.
- **Outbound messages**: each `WebSocketSession` has an `AsyncStream<String>` outbox (`.bufferingOldest(512)`, FIFO) drained by one writer task. The hub yields to it synchronously. If `yield` reports `.dropped`, the client is too slow and gets closed. This keeps `answer`/`ice` in order without the hub awaiting slow sockets.

---

## File list

```
project.yml                      XcodeGen spec; single source for the .xcodeproj and Info.plist
Makefile                         gen / build-sim / run-sim / logs-sim / test / dev-server / build-device / install-device / run-device / clean
Config/Base.xcconfig             BUNDLE_ID_PREFIX=com.example, DEVELOPMENT_TEAM=, CODE_SIGN_STYLE=Automatic, `#include? "Local.xcconfig"`
Config/Local.xcconfig.example    template: DEVELOPMENT_TEAM=XXXXXXXXXX, BUNDLE_ID_PREFIX=com.yourname (real file git-ignored)
Config/Info.plist                GENERATED by xcodegen from project.yml (git-ignored)
scripts/gen-cert.sh              openssl self-signed EC cert → Generated/server.p12, server.cer (idempotent; CERT_IPS, FORCE)
Generated/                       git-ignored build inputs (server.p12, server.cer, server.key, server.pem)
.gitignore                       *.xcodeproj/, build/, Generated/, Config/Local.xcconfig, Config/Info.plist, .build/, .swiftpm/, *.p12, .DS_Store
CLAUDE.md                        agent rules: never open Xcode; `make gen` after adding files; build/test commands; concurrency rules; file ownership
README.md                        human setup: device signing via Local.xcconfig, cert click-through, Guided Access, ports, keyboard map

App/DoubleRobotApp.swift         @main; @UIApplicationDelegateAdaptor; scenePhase → idle timer, AppModel.start()/stop(); statusBarHidden
App/AppDelegate.swift            supportedInterfaceOrientationsFor → OrientationController.mask; RTCInitializeSSL()
App/AppModel.swift               @MainActor composition root: builds robot, DriveLoop, SessionHub, WebServer, MediaEngine; consumes hub events for UI
App/AppSettings.swift            @MainActor @Observable, UserDefaults-backed (manual didSet): orientation, trim, maxSpeed/maxTurn, code, allowTakeover, requireVideoForDriving, STUN URL, robotSource, ports, showDebugPad
App/Orientation/OrientationController.swift      mask + requestGeometryUpdate + prefersInterfaceOrientationLocked (iOS 26)
App/Orientation/InterfaceOrientationObserver.swift  UIViewRepresentable probe → windowScene → KVO effectiveGeometry.interfaceOrientation
App/Orientation/OrientationCorrector.swift       ViewModifier: rotate content by (desired − actual), swap frame for ±90
App/Server/TLSIdentity.swift     load Generated/server.p12 from bundle → SecIdentity
App/Server/NetworkInfo.swift     getifaddrs IPv4 list on broadcast-capable interfaces (not hard-coded en0) + NWPathMonitor → URLs for the UI
App/Server/LocalNetworkPrompt.swift  TN3179 UDP-connect trick to trigger the local network alert at launch
App/Media/MediaEngine.swift      @MainActor: factory, shared local A/V tracks, capturer, [ClientID: PeerSession], presenter selection; conforms to MediaSignaling
App/Media/PeerSession.swift      wraps one RTCPeerConnection + PeerDelegate; answer flow, sender params, remote tracks
App/Media/PeerDelegate.swift     nonisolated RTCPeerConnectionDelegate → Sendable PeerEvent
App/Media/AudioSessionSetup.swift RTCAudioSessionConfiguration: playAndRecord / videoChat / defaultToSpeaker (+ allowBluetoothHFP)
App/Media/VideoRotationSource.swift  docked-fixed vs RotationCoordinator (device) / interface orientation (simulator) + trim → RTCVideoRotation
App/Media/CameraCapturer.swift   AVCaptureSession front camera → RTCVideoFrame(rotation:) → videoSource
App/Media/TestPatternCapturer.swift  simulator/no-camera: 30 fps BGRA pattern (bars, moving box, clock, "▲ TOP" marker drawn in sensor coordinates to check rotation)
App/Robot/RobotFactory.swift     .auto → ExternalAccessoryRobot on device / SimulatedRobot in simulator; overridable in settings
App/UI/RootView.swift            ZStack: remote video or IdleScreen; self-preview; HUD; settings sheet; debug pad; OrientationCorrector
App/UI/RTCVideoViewRepresentable.swift  RTCMTLVideoView wrapper (track add/remove, contentMode fill/fit, mirror flag)
App/UI/IdleScreen.swift          big https URL(s), QR code (URL#code=…), access code, robot status
App/UI/QRCodeImage.swift         CIFilter.qrCodeGenerator → Image
App/UI/StatusHUD.swift           robot connected/battery/kickstand, iPad battery/thermal, clients/driver; auto-fades
App/UI/SettingsView.swift        all settings; opened by 2 s long-press on a corner (so passers-by don't open it by accident)
App/UI/DebugDrivePad.swift       local joystick + pole/kickstand + E-STOP; acts as client "local-ipad" via SessionHub (takeControl)
App/Assets.xcassets              AppIcon, accent color

Web/index.html                   layout: video, overlays, controls, Connect button (user gesture → getUserMedia + autoplay)
Web/style.css                    full-viewport video, touch-friendly controls, `touch-action: none`, mirrored self-view
Web/js/main.js                   boot, state, wiring
Web/js/signaling.js              WebSocket connect/backoff/join/ping-pong RTT, message dispatch
Web/js/rtc.js                    RTCPeerConnection lifecycle, getUserMedia, codec prefs, restart policy
Web/js/controls.js               keyboard map, pointer joystick, hold-to-repeat buttons, 20 Hz drive loop, blur/visibility stop
Web/js/ui.js                     status rendering, role banner, take-control, insecure-context banner, video-stall detector

Packages/DoubleKit/Package.swift
Packages/DoubleKit/Sources/DoubleKit/Robot/RobotController.swift   protocol + RobotStatus + KickstandState (contract with the protocol agent)
Packages/DoubleKit/Sources/DoubleKit/Robot/SimulatedRobot.swift     actor: integrates pose, pole moves at a rate, 1.5 s kickstand transitions, slow battery drain, 5 Hz status
Packages/DoubleKit/Sources/DoubleKit/Robot/ExternalAccessoryRobot.swift  #if os(iOS); EASession transport using DoubleProtocol (protocol agent)
Packages/DoubleKit/Sources/DoubleKit/Control/Messages.swift         ClientMessage (Decodable) / ServerMessage (Encodable), `type`-tagged
Packages/DoubleKit/Sources/DoubleKit/Control/DriveSafety.swift      pure: driver gate, watchdogs, clamp/scale/slew → RobotOutputs
Packages/DoubleKit/Sources/DoubleKit/Control/DriveLoop.swift        actor: 20 Hz ContinuousClock ticker feeding DriveSafety → robot
Packages/DoubleKit/Sources/DoubleKit/Control/SessionRoster.swift    pure: clients, roles, takeover, reclaim grace, code check
Packages/DoubleKit/Sources/DoubleKit/Control/SessionHub.swift       actor: routes messages, fan-out status at 2 Hz, emits HubEvent stream for UI
Packages/DoubleKit/Sources/DoubleKit/Control/MediaSignaling.swift   protocol the app's MediaEngine implements (no WebRTC dependency)
Packages/DoubleKit/Sources/DoubleKit/Server/WebServer.swift         actor: NWListener(s) (TLS + plain), restart on failure, accept → HTTPConnection
Packages/DoubleKit/Sources/DoubleKit/Server/TLSParameters.swift     SecIdentity → NWParameters
Packages/DoubleKit/Sources/DoubleKit/Server/NWConnection+Async.swift  start/receive/send bridged to async
Packages/DoubleKit/Sources/DoubleKit/Server/HTTPRequestParser.swift incremental request-line + headers parser (returns leftover bytes)
Packages/DoubleKit/Sources/DoubleKit/Server/HTTPResponse.swift      status/headers/body serialization, Cache-Control: no-store
Packages/DoubleKit/Sources/DoubleKit/Server/StaticFiles.swift       root URL (bundle Web/ or WEB_ROOT), path sanitization, MIME map (.js → text/javascript)
Packages/DoubleKit/Sources/DoubleKit/Server/HTTPConnection.swift    actor: one connection → static response or WebSocket upgrade
Packages/DoubleKit/Sources/DoubleKit/Server/WebSocketHandshake.swift Sec-WebSocket-Accept (CryptoKit Insecure.SHA1), 101 response, origin check
Packages/DoubleKit/Sources/DoubleKit/Server/WebSocketCodec.swift    WSFrameDecoder / WSFrameEncoder / message reassembly
Packages/DoubleKit/Sources/DoubleKit/Server/WebSocketSession.swift  actor: reader loop (ping→pong, close echo), FIFO outbox writer
Packages/DoubleKit/Sources/DoubleProtocol/…                          robot wire codec (protocol agent; pure Swift, macOS-testable)
Packages/DoubleKit/Sources/DoubleDevServer/main.swift                `swift run double-dev-server --web ../../Web` on the Mac: real server + SimulatedRobot, media → error media_unavailable
Packages/DoubleKit/Tests/DoubleKitTests/{WebSocketCodecTests, HandshakeTests, HTTPRequestParserTests, MessagesTests, DriveSafetyTests, SessionRosterTests, WebServerIntegrationTests}.swift   (Swift Testing)
```

---

## JSON message schema (v1)

Every message is a flat JSON object with a `"type"` field. Numbers are JSON numbers. The protocol version `v` appears only in `join`/`welcome`.

**CCC Congress mode**

`GET /mode` returns `normal` or `congress` and an `X-Audio-Enabled` header for the join page.
The browser checks `welcome.status.session.congressMode` and `audioEnabled` before requesting media.
In Congress mode the iPad never captures or sends video. Two-way audio is off by default.
Changing it updates `session.audioEnabled` and browsers renegotiate media without leaving the
session. Turning it off closes existing peers immediately. The iPad answers audio offers as
inactive and browsers only create a peer when sharing video. Only the driver can
show a message or opt into sending video. The iPad answers video as inactive
unless the current driver explicitly sets `shareCamera` on the offer. Changing
drivers clears the message and revokes video sharing, including queued offers.
The robot accepts drive and pole commands without video in this mode. Changing modes stops the robot and closes the sessions.

**Client → server**

| type | fields | notes |
|---|---|---|
| `join` | `v:1, clientKey:string, name?:string, code?:string, wantControl:bool, ackStops?:bool` | must be the first message; anything else first gets `error bad_message` and the socket closes |
| `offer` | `sdp:string, shareCamera?:bool` | Replaces the client's peer connection. Congress mode requires `shareCamera: true` for driver video. Normal mode ignores it. |
| `stopMedia` | | Releases the browser's peer after returning to text without audio in Congress mode. |
| `ice` | `candidate: {candidate:string, sdpMid:string\|null, sdpMLineIndex:number\|null} \| null` | `null` = end of candidates |
| `returnToText` | | Immediately revoke Congress driver video and show the last posted message, even if WebRTC renegotiation fails. Driver only. |
| `displayText` | `text:string` | Only the driver in Congress mode can set the message. This also revokes video. The limit is 100 UTF-16 code units. Whitespace collapses to single spaces. Empty text clears the display. |
| `drive` | `throttle:number[-1,1], turn:number[-1,1], refreshOnly?:bool, motionId?:number, stopId?:number, resumeFrom?:number` | Forward and right are positive. The driver sends 20 Hz while steering or rotating and one zero on stop. |
| `pole` | `action:"up"\|"down"\|"stop", refreshOnly?:bool, motionId?:number` | The driver repeats up or down every 200 ms while holding the button or travelling to a limit. |
| `kickstand` | `action:"deploy"\|"retract"` | driver only ("Park" / "Stand"); `deploy` stops and latches like `stop` (no `estop` message) |
| `stop` | — | emergency all-stop; **any** role. Latches: the server ignores `drive` and `pole` up/down (pole stop still works) until the driver sends a neutral `drive` (throttle 0 and turn 0) after the stop. A driver change clears the latch. The server sends `estop` to every client |
| `takeControl` / `releaseControl` | — | |
| `ping` | `t:number` | 1 Hz; server replies `pong` with the same `t` (browser shows RTT); also the server's liveness signal |

After the first command, automatic rotation and all pole moves send `refreshOnly: true`.
The server accepts these repeats only while the same motion is active and its watchdog has
not expired. A repeat that arrives after the watchdog stops motion returns `motion_expired`.
The browser assigns each turn or pole movement a `motionId`. The server echoes that ID
in the error so a delayed timeout can only stop the movement that expired.

The browser joins with `ackStops: true`. After an emergency stop, it waits for the driver
to release the joystick and all drive keys before sending a neutral `drive` with the
latest `estop.stopId`. A queued neutral or an earlier acknowledgement
cannot clear that stop. Older clients that omit `ackStops` still re-arm with a neutral drive.

**Server → client**

| type | fields |
|---|---|
| `welcome` | `v:1, clientId:string, role:"driver"\|"viewer", iceServers:[{urls:string\|[string]}], secure:bool, limits:{driveHz:20, driveTimeoutMs:400, maxSpeed:number, maxTurn:number}, server:{name, version}, status:<status payload>, resumeRotation?:{clientId:string, motionId:number, remainingMs:number}` |
| `answer` | `sdp:string` |
| `ice` | same shape as the client's |
| `role` | `role, driverId:string\|null, driverName?:string, reason:"joined"\|"takeover"\|"released"\|"reclaimed"\|"left"` |
| `status` | `robot:{connected:bool, battery:number\|null (0–1), charging:bool, fullyCharged:bool, kickstand:"unknown"\|"deployed"\|"retracted"\|"deploying"\|"retracting", poleHeight:number\|null (0–1), poleSample?:number, firmware?:string, serial?:string}, ipad:{battery:number, charging:bool, thermal:"nominal"\|"fair"\|"serious"\|"critical"}, session:{driverId:string\|null, clients:number, mediaPeers:number, congressMode:bool, audioEnabled:bool, requireVideo:bool, driverVideoConnected:bool}, ts:number` (2 Hz and on change) |
| `pong` | `t:number` |
| `estop` | `stopId:number, by:string` (client id, or `"local-ipad"` for the iPad), `byName?:string`. Someone sent `stop` (or pressed the iPad's E-STOP). The browser halts all input loops like on blur, shows "E-STOP by X", and drives again only after its input has returned to neutral; it sends one neutral `drive` to re-arm |
| `error` | `code:"bad_code"\|"bad_message"\|"not_driver"\|"media_full"\|"media_unavailable"\|"robot_disconnected"\|"takeover_disabled"\|"offer_failed"\|"motion_expired", message:string, motionId?:number` |

**Liveness**: the server closes a client after 5 s without any message. The browser treats 3 s without a `pong` as dead: it closes and reconnects. No WebSocket-level ping frames are needed, but answer the ones that arrive.

---

## project.yml skeleton

```yaml
name: DoubleRobot
options:
  deploymentTarget: { iOS: "17.0" }
  createIntermediateGroups: true
  xcodeVersion: "26.3"
configFiles:
  Debug: Config/Base.xcconfig
  Release: Config/Base.xcconfig
settings:
  base:
    SWIFT_VERSION: "6.0"            # Swift 6 language mode → complete strict concurrency
    TARGETED_DEVICE_FAMILY: "2"     # iPad only
    ENABLE_USER_SCRIPT_SANDBOXING: YES
    DEAD_CODE_STRIPPING: YES
    # deliberately NOT setting SWIFT_DEFAULT_ACTOR_ISOLATION / SWIFT_APPROACHABLE_CONCURRENCY
packages:
  WebRTC:
    url: https://github.com/stasel/WebRTC.git
    exactVersion: "159.0.0"         # Package.resolved lives inside the ignored xcodeproj, so pin exactly
  DoubleKit:
    path: Packages/DoubleKit
targets:
  DoubleRobot:
    type: application
    platform: iOS
    sources:
      - path: App
      - path: Web
        type: folder                # folder reference → DoubleRobot.app/Web/...
        buildPhase: resources
      - path: Generated/server.p12
        buildPhase: resources
        optional: true
      - path: Generated/server.cer
        buildPhase: resources
        optional: true
    dependencies:
      - package: WebRTC
      - package: DoubleKit
        product: DoubleKit
      - sdk: ExternalAccessory.framework
    info:
      path: Config/Info.plist
      properties:
        CFBundleDisplayName: Double
        CFBundleShortVersionString: "0.1.0"
        CFBundleVersion: "1"
        UILaunchScreen: {}
        UIApplicationSceneManifest: { UIApplicationSupportsMultipleScenes: false }
        UIRequiresFullScreen: true
        UIStatusBarHidden: true
        UIRequiresPersistentWiFi: true
        UISupportedInterfaceOrientations: &orients
          [UIInterfaceOrientationPortrait, UIInterfaceOrientationPortraitUpsideDown,
           UIInterfaceOrientationLandscapeLeft, UIInterfaceOrientationLandscapeRight]
        UISupportedInterfaceOrientations~ipad: *orients
        NSCameraUsageDescription: Shows your surroundings to the remote driver.
        NSMicrophoneUsageDescription: Lets the remote person hear you.
        NSLocalNetworkUsageDescription: Streams video and audio to browsers on your local network.
        UISupportedExternalAccessoryProtocols: [com.doublerobotics.pancho]
        ITSAppUsesNonExemptEncryption: false
    settings:
      base:
        PRODUCT_NAME: DoubleRobot
        PRODUCT_BUNDLE_IDENTIFIER: $(BUNDLE_ID_PREFIX).doublerobot
        GENERATE_INFOPLIST_FILE: NO
        ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon
        SUPPORTS_MACCATALYST: NO
        SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD: NO
        SUPPORTS_XR_DESIGNED_FOR_IPHONE_IPAD: NO
schemes:
  DoubleRobot:
    build: { targets: { DoubleRobot: all } }
    run: { config: Debug }
```

`Config/Base.xcconfig`:
```
BUNDLE_ID_PREFIX = com.example
DEVELOPMENT_TEAM =
CODE_SIGN_STYLE = Automatic
#include? "Local.xcconfig"
```

`Packages/DoubleKit/Package.swift`:
```swift
// swift-tools-version: 6.0
import PackageDescription
let package = Package(
  name: "DoubleKit",
  platforms: [.iOS(.v17), .macOS(.v14)],
  products: [
    .library(name: "DoubleKit", targets: ["DoubleKit"]),
    .executable(name: "double-dev-server", targets: ["DoubleDevServer"]),
  ],
  targets: [
    .target(name: "DoubleProtocol"),
    .target(name: "DoubleKit", dependencies: ["DoubleProtocol"]),
    .executableTarget(name: "DoubleDevServer", dependencies: ["DoubleKit"]),
    .testTarget(name: "DoubleKitTests", dependencies: ["DoubleKit"]),
    .testTarget(name: "DoubleProtocolTests", dependencies: ["DoubleProtocol"]),
  ],
  swiftLanguageModes: [.v6]
)
```

## Makefile, main targets

```make
SIM ?= iPad Pro 11-inch (M5)
DEVICE ?=                       # UDID or name from `xcrun devicectl list devices`
DD := build/DerivedData
XB := xcodebuild -project DoubleRobot.xcodeproj -scheme DoubleRobot -derivedDataPath $(DD) -clonedSourcePackagesDirPath build/SourcePackages
SIM_APP := $(DD)/Build/Products/Debug-iphonesimulator/DoubleRobot.app
DEV_APP := $(DD)/Build/Products/Debug-iphoneos/DoubleRobot.app
bundle_id = $(shell /usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$(1)/Info.plist")

gen:          ; scripts/gen-cert.sh && xcodegen generate
build-sim: gen; $(XB) -destination 'platform=iOS Simulator,name=$(SIM)' CODE_SIGNING_ALLOWED=NO build
run-sim: build-sim
	xcrun simctl boot "$(SIM)" 2>/dev/null || true; open -a Simulator
	xcrun simctl install "$(SIM)" "$(SIM_APP)"
	xcrun simctl privacy "$(SIM)" grant microphone $(call bundle_id,$(SIM_APP)) || true
	SIMCTL_CHILD_WEB_ROOT="$(PWD)/Web" xcrun simctl launch --terminate-running-process --console-pty "$(SIM)" $(call bundle_id,$(SIM_APP))
logs-sim:     ; xcrun simctl spawn "$(SIM)" log stream --level debug --predicate 'subsystem == "doublerobot"'
test:         ; swift test --package-path Packages/DoubleKit
dev-server:   ; swift run --package-path Packages/DoubleKit double-dev-server --web "$(PWD)/Web" --port 8080
build-device: gen; $(XB) -destination 'generic/platform=iOS' -allowProvisioningUpdates build   # needs Config/Local.xcconfig
install-device: ; xcrun devicectl device install app --device "$(DEVICE)" "$(DEV_APP)"
run-device: install-device; xcrun devicectl device process launch --device "$(DEVICE)" --terminate-existing --console $(call bundle_id,$(DEV_APP))
clean:        ; rm -rf build DoubleRobot.xcodeproj
```

Notes for `CLAUDE.md`:
- Run `make gen` after adding or removing files.
- The simulator shares the Mac's network, so open `https://localhost:8443` in the Mac browser and click through the certificate.
- For automated browser tests use Chrome flags `--ignore-certificate-errors --use-fake-ui-for-media-stream --use-fake-device-for-media-stream`.
- `-allowProvisioningUpdates` needs either an Xcode-signed-in account or the App Store Connect API key flags (`-authenticationKeyPath/-ID/-IssuerID`).

---

## Code sketches

### Robot contract (DoubleKit; the protocol agent fills in the implementation)
```swift
public protocol RobotController: Sendable {
  func start() async
  func drive(throttle: Float, turn: Float) async   // "set target"; called at 20 Hz by DriveLoop; impl may push or be pulled (DRDouble doubleDriveShouldUpdate model)
  func poleUp() async; func poleDown() async; func poleStop() async
  func deployKickstand() async; func retractKickstand() async
  func statusUpdates() -> AsyncStream<RobotStatus>  // new stream per subscriber, yields current value first
}
public struct RobotStatus: Sendable, Codable, Equatable {
  public var connected: Bool; public var battery: Float?; public var charging: Bool; public var fullyCharged: Bool
  public var kickstand: KickstandState; public var poleHeight: Float?; public var firmware: String?; public var serial: String?
}
// Requirement on every implementation: its own 500 ms drive watchdog → 0,0.
```

### TLS NWListener (`TLSIdentity.swift` + `TLSParameters.swift` + `WebServer`)
```swift
import Network; import Security

func loadIdentity(p12 url: URL, passphrase: String = "doublerobot") throws -> SecIdentity {
  let data = try Data(contentsOf: url) as CFData
  var items: CFArray?
  let st = SecPKCS12Import(data, [kSecImportExportPassphrase as String: passphrase] as CFDictionary, &items)
  guard st == errSecSuccess, let arr = items as? [[String: Any]],
        let ref = arr.first?[kSecImportItemIdentity as String] else { throw ServerError.identity(st) }
  return ref as! SecIdentity   // CF type downcast always succeeds
}

func makeTLSParameters(identity: SecIdentity) -> NWParameters {
  let tls = NWProtocolTLS.Options()
  let sec = tls.securityProtocolOptions
  sec_protocol_options_set_local_identity(sec, sec_identity_create(identity)!)
  sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
  sec_protocol_options_add_tls_application_protocol(sec, "http/1.1")  // never let a browser negotiate h2
  let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
  tcp.enableKeepalive = true; tcp.keepaliveIdle = 5
  let p = NWParameters(tls: tls, tcp: tcp)
  p.allowLocalEndpointReuse = true
  p.includePeerToPeer = false
  return p
}

public actor WebServer {
  private var listeners: [NWListener] = []
  private let queue = DispatchQueue(label: "server.io")
  public func start(httpsPort: UInt16, httpPort: UInt16, tls: NWParameters?) throws {
    if let tls { try listen(tls, port: httpsPort, secure: true) }
    try listen(.tcp, port: httpPort, secure: false)
  }
  private func listen(_ params: NWParameters, port: UInt16, secure: Bool) throws {
    let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
    l.newConnectionHandler = { [weak self] conn in
      guard let self else { conn.cancel(); return }
      Task { await HTTPConnection(conn: conn, secure: secure, server: self).run() }
    }
    l.stateUpdateHandler = { [weak self] state in
      if case .failed = state { Task { await self?.restartLater(port: port) } }  // listeners die after backgrounding; recreate after 1 s
    }
    l.start(queue: queue); listeners.append(l)
  }
}
```
On macOS `swift test`, `SecPKCS12Import` may touch the login keychain. Use a plain-TCP listener in integration tests and keep TLS coverage to an optional test.

### Async NWConnection bridging and the connection actor
```swift
extension NWConnection {
  func receiveChunk() async throws -> Data? {          // nil = EOF
    try await withCheckedThrowingContinuation { c in
      receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, done, err in
        if let err { c.resume(throwing: err) }
        else if let data, !data.isEmpty { c.resume(returning: data) }
        else { c.resume(returning: done ? nil : Data()) }
      }
    }
  }
  func sendAsync(_ data: Data) async throws {
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
      send(content: data, completion: .contentProcessed { e in e.map { c.resume(throwing: $0) } ?? c.resume() })
    }
  }
}

actor HTTPConnection {
  func run() async {
    do {
      try await conn.startAndWaitReady(queue: queue)  // stateUpdateHandler + one-shot continuation guarded by a lock
      var parser = HTTPRequestParser(maxHeaderBytes: 16_384)
      var parsed: (HTTPRequest, [UInt8])?
      while parsed == nil {
        guard let chunk = try await conn.receiveChunk() else { conn.cancel(); return }
        parsed = try parser.feed(chunk)                // returns request + leftover bytes
      }
      let (req, leftover) = parsed!
      if req.path == "/ws", req.isWebSocketUpgrade, WebSocketHandshake.originAllowed(req) {
        try await conn.sendAsync(WebSocketHandshake.response(key: req.header("Sec-WebSocket-Key")!))
        let ws = WebSocketSession(conn: conn, queue: queue, initialBytes: leftover)
        await server.hub.attach(ws, secure: secure)    // hub runs its per-client message loop
      } else {
        try await conn.sendAsync(server.files.response(for: req, secure: secure).serialized())
        conn.cancel()                                  // Connection: close
      }
    } catch { conn.cancel() }
  }
}

enum WebSocketHandshake {
  static let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
  static func accept(_ key: String) -> String {
    Data(Insecure.SHA1.hash(data: Data((key + guid).utf8))).base64EncodedString()
  }
  static func response(key: String) -> Data {
    Data(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
          "Sec-WebSocket-Accept: \(accept(key))\r\n\r\n").utf8)
  }
}
```

### WebSocket codec (pure)
```swift
public enum WSOpcode: UInt8, Sendable { case continuation = 0, text = 1, binary = 2, close = 8, ping = 9, pong = 10 }
public struct WSFrame: Sendable, Equatable { public var fin: Bool; public var opcode: WSOpcode; public var payload: [UInt8] }

public struct WSFrameDecoder: Sendable {
  private var buf: [UInt8] = []; public let maxPayload: Int
  public init(maxPayload: Int = 65_536) { self.maxPayload = maxPayload }
  public mutating func append(_ d: some Sequence<UInt8>) { buf.append(contentsOf: d) }
  public mutating func next() throws(WSError) -> WSFrame? {
    guard buf.count >= 2 else { return nil }
    let b0 = buf[0], b1 = buf[1]
    guard b0 & 0x70 == 0 else { throw .protocolError("RSV") }
    guard let op = WSOpcode(rawValue: b0 & 0x0F) else { throw .protocolError("opcode") }
    guard b1 & 0x80 != 0 else { throw .protocolError("unmasked client frame") }
    var len = Int(b1 & 0x7F), i = 2
    if len == 126 { guard buf.count >= 4 else { return nil }; len = Int(buf[2]) << 8 | Int(buf[3]); i = 4 }
    else if len == 127 { guard buf.count >= 10 else { return nil }
      guard buf[2] & 0x80 == 0 else { throw .tooLarge }
      len = buf[2..<10].reduce(0) { $0 << 8 | Int($1) }; i = 10 }
    guard len <= maxPayload else { throw .tooLarge }
    if op.rawValue >= 8 && (len > 125 || b0 & 0x80 == 0) { throw .protocolError("bad control frame") }
    guard buf.count >= i + 4 + len else { return nil }
    let mask = Array(buf[i..<i+4]); i += 4
    var p = Array(buf[i..<i+len]); for j in p.indices { p[j] ^= mask[j & 3] }
    buf.removeFirst(i + len)
    return WSFrame(fin: b0 & 0x80 != 0, opcode: op, payload: p)
  }
}
public enum WSFrameEncoder {   // server → client: never masked
  public static func encode(_ op: WSOpcode, _ payload: some Collection<UInt8>, fin: Bool = true) -> [UInt8] {
    var out: [UInt8] = [(fin ? 0x80 : 0) | op.rawValue]; let n = payload.count
    if n < 126 { out.append(UInt8(n)) }
    else if n <= 0xFFFF { out += [126, UInt8(n >> 8), UInt8(n & 0xFF)] }
    else { out.append(127); for s in stride(from: 56, through: 0, by: -8) { out.append(UInt8((n >> s) & 0xFF)) } }
    out += payload; return out
  }
}
```

`WebSocketSession` reader behavior:
- reassembles text messages from continuation frames (rejecting binary),
- answers `ping` with `pong`,
- on `close`, echoes the close frame and finishes the stream,
- treats invalid UTF-8 as close 1007.

### WebRTC on the iPad (`MediaEngine` + `PeerSession` + `PeerDelegate`)
```swift
@preconcurrency import WebRTC

public struct IceCandidate: Sendable, Codable { let candidate: String; let sdpMid: String?; let sdpMLineIndex: Int32? }
enum PeerEvent: Sendable { case localCandidate(IceCandidate?), state(RTCPeerConnectionState) }

final class PeerDelegate: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
  private let emit: @Sendable (PeerEvent) -> Void
  init(emit: @escaping @Sendable (PeerEvent) -> Void) { self.emit = emit }
  func peerConnection(_ pc: RTCPeerConnection, didGenerate c: RTCIceCandidate) {
    emit(.localCandidate(.init(candidate: c.sdp, sdpMid: c.sdpMid, sdpMLineIndex: c.sdpMLineIndex)))
  }
  func peerConnection(_ pc: RTCPeerConnection, didChange s: RTCPeerConnectionState) { emit(.state(s)) }
  func peerConnection(_ pc: RTCPeerConnection, didChange s: RTCIceGatheringState) { if s == .complete { emit(.localCandidate(nil)) } }
  // remaining REQUIRED methods (signalingState, didAdd/didRemove stream, shouldNegotiate,
  // iceConnectionState, didRemove candidates, didOpen dataChannel) → empty bodies
}

@MainActor final class MediaEngine: MediaSignaling {
  private let factory: RTCPeerConnectionFactory
  private let videoSource: RTCVideoSource
  let localVideo: RTCVideoTrack; let localAudio: RTCAudioTrack
  private let capturer: any LocalCapturer          // CameraCapturer or TestPatternCapturer
  private var peers: [ClientID: PeerSession] = [:]
  var send: @Sendable (ClientID, ServerMessage) -> Void = { _, _ in }   // → hub outbox (sync, FIFO)

  init(settings: AppSettings) {
    AudioSessionSetup.configure()                  // before the factory: RTCAudioSessionConfiguration.setWebRTC(playAndRecord/videoChat/defaultToSpeaker)
    factory = RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(),
                                       decoderFactory: RTCDefaultVideoDecoderFactory())
    videoSource = factory.videoSource()
    localVideo = factory.videoTrack(with: videoSource, trackId: "ipad-video")
    localAudio = factory.audioTrack(with: factory.audioSource(with: nil), trackId: "ipad-audio")
    capturer = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
      .map { CameraCapturer(device: $0, delegate: videoSource, rotation: VideoRotationSource(settings)) }
      ?? TestPatternCapturer(delegate: videoSource, rotation: VideoRotationSource(settings))
  }

  func handleOffer(client: ClientID, sdp: String) async throws -> String {
    peers.removeValue(forKey: client)?.close()
    guard peers.count < 3 else { throw MediaError.full }
    let cfg = RTCConfiguration()
    cfg.sdpSemantics = .unifiedPlan; cfg.bundlePolicy = .maxBundle; cfg.rtcpMuxPolicy = .require
    cfg.continualGatheringPolicy = .gatherContinually
    cfg.iceServers = settings.stunURL.map { [RTCIceServer(urlStrings: [$0])] } ?? []
    let send = self.send
    let delegate = PeerDelegate { [weak self] ev in
      if case .localCandidate(let c) = ev { send(client, .ice(c)) }      // already Sendable; no main hop needed
      Task { @MainActor in self?.peerEvent(ev, client: client) }         // state → presenter / requireVideoForDriving
    }
    guard let pc = factory.peerConnection(with: cfg, constraints: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil), delegate: delegate)
    else { throw MediaError.create }
    let session = PeerSession(pc: pc, delegate: delegate)   // retains delegate (pc holds it weakly)
    peers[client] = session
    try await pc.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: sdp))
    for t in pc.transceivers {
      switch t.mediaType {
      case .audio: t.sender.track = localAudio; t.sender.streamIds = ["ipad"]
                   var e: NSError?; t.setDirection(.sendRecv, error: &e)   // recvonly offer → answer becomes sendonly
                   session.remoteAudio = t.receiver.track as? RTCAudioTrack
      case .video: t.sender.track = localVideo; t.sender.streamIds = ["ipad"]
                   var e: NSError?; t.setDirection(.sendRecv, error: &e)
                   session.remoteVideo = t.receiver.track as? RTCVideoTrack
      default: break
      }
    }
    let answer = try await pc.answer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
    try await pc.setLocalDescription(answer)
    session.applyVideoSenderParameters(maxBitrate: 2_500_000, maxFps: 30)  // degradationPreference = maintainFramerate
    updatePresenter()                                // enable audio/render only for the presenter
    return answer.sdp
  }
  func handleRemoteCandidate(client: ClientID, candidate: IceCandidate?) async {
    guard let c = candidate, let pc = peers[client]?.pc else { return }
    try? await pc.add(RTCIceCandidate(sdp: c.candidate, sdpMLineIndex: c.sdpMLineIndex ?? 0, sdpMid: c.sdpMid))
  }
  func clientDidLeave(_ client: ClientID) async { peers.removeValue(forKey: client)?.close(); updatePresenter() }
}
```
If any async import produces "sending non-Sendable result" errors under Swift 6, wrap those calls with `withCheckedThrowingContinuation` by hand.

### Camera capturer (rotation via frame metadata)
```swift
final class CameraCapturer: RTCVideoCapturer, AVCaptureVideoDataOutputSampleBufferDelegate, LocalCapturer, @unchecked Sendable {
  private let session = AVCaptureSession()
  private let q = DispatchQueue(label: "camera")
  private let rotation: VideoRotationSource            // OSAllocatedUnfairLock<RTCVideoRotation> inside
  func start() { q.async { [self] in
    session.beginConfiguration()
    session.sessionPreset = .hd1280x720
    session.automaticallyConfiguresApplicationAudioSession = false
    session.addInput(try! AVCaptureDeviceInput(device: device))
    let out = AVCaptureVideoDataOutput()
    out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
    out.alwaysDiscardsLateVideoFrames = true
    out.setSampleBufferDelegate(self, queue: q)
    session.addOutput(out)                             // connection.videoRotationAngle stays 0: sensor-native buffers
    session.commitConfiguration(); session.startRunning()
  }}
  func captureOutput(_ o: AVCaptureOutput, didOutput sb: CMSampleBuffer, from c: AVCaptureConnection) {
    guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
    let ts = Int64(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb)) * 1_000_000_000)
    let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pb), rotation: rotation.current, timeStampNs: ts)
    delegate?.capturer(self, didCapture: frame)
  }
}
// VideoRotationSource.current:
//   docked → (270 + trim) % 360
//   auto   → (RotationCoordinator.videoRotationAngleForHorizonLevelCapture + trim) % 360   (KVO-updated)
//   simulator auto → derived from the actual interface orientation
```
Verify on the device during phase 4: hold the iPad upside down in `.docked` mode and check that the picture is upright in Chrome and Safari. Use `cameraRotationTrim` if a model differs.

### Browser JS flow (`rtc.js` + `signaling.js`, simplified)
```js
const wsURL = `${location.protocol === 'https:' ? 'wss' : 'ws'}://${location.host}/ws`;
const clientKey = sessionStorage.clientKey ??= crypto.randomUUID();
let ws, pc, localStream, iceServers = [], pendingIce = [];

function connect() {                                      // called from the "Connect" button (user gesture)
  ws = new WebSocket(wsURL);
  ws.onopen = () => send({ type: 'join', v: 1, clientKey, code: getCode(), name: getName(), wantControl: true });
  ws.onmessage = e => handle(JSON.parse(e.data));
  ws.onclose = () => { stopInputs(); closePC(); scheduleReconnect(); }   // backoff 0.5s → 5s
}
async function handle(m) {
  switch (m.type) {
    case 'welcome': iceServers = m.iceServers; setRole(m.role); await startRTC(); break;
    case 'answer':  await pc.setRemoteDescription({ type: 'answer', sdp: m.sdp });
                    for (const c of pendingIce.splice(0)) await pc.addIceCandidate(c); break;
    case 'ice':     if (!m.candidate) break;
                    pc?.remoteDescription ? await pc.addIceCandidate(m.candidate) : pendingIce.push(m.candidate); break;
    case 'role': setRole(m.role, m); break;
    case 'status': renderStatus(m); break;
    case 'pong': updateRTT(m.t); break;
    case 'error': showError(m); break;
  }
}
async function startRTC() {
  closePC();
  if (!localStream && window.isSecureContext && navigator.mediaDevices?.getUserMedia) {
    try { localStream = await navigator.mediaDevices.getUserMedia({
      audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true },
      video: { width: { ideal: 1280 }, height: { ideal: 720 }, frameRate: { ideal: 30 }, facingMode: 'user' } });
      selfView.srcObject = localStream; } catch (e) { showBanner('Camera/mic unavailable – view only'); }
  }
  pc = new RTCPeerConnection({ iceServers, bundlePolicy: 'max-bundle' });
  const remote = new MediaStream(); remoteVideo.srcObject = remote;
  for (const kind of ['audio', 'video']) {
    const track = localStream?.getTracks().find(t => t.kind === kind);
    const tr = track ? pc.addTransceiver(track, { direction: 'sendrecv', streams: [localStream] })
                     : pc.addTransceiver(kind, { direction: 'recvonly' });
    if (kind === 'video') preferH264(tr);   // RTCRtpReceiver.getCapabilities('video') → H264 first → tr.setCodecPreferences
  }
  pc.ontrack = e => { remote.addTrack(e.track); remoteVideo.play().catch(() => showTapToPlay()); };
  pc.onicecandidate = e => send({ type: 'ice', candidate: e.candidate ? e.candidate.toJSON() : null });
  pc.onconnectionstatechange = () => {
    if (pc.connectionState === 'failed') restartSoon(1000);
    else if (pc.connectionState === 'disconnected') restartSoon(3000);   // cancelled if it recovers to 'connected'
  };
  await pc.setLocalDescription(await pc.createOffer());
  send({ type: 'offer', sdp: pc.localDescription.sdp });
}
```

`controls.js`:
- **Keys**:
  - W/↑ forward, S/↓ back, A/← left, D/→ right
  - Shift boost
  - Space `stop`
  - R or PageUp = pole up (hold), F or PageDown = pole down (hold)
  - 1 = Stand (retract kickstand), 2 = Park (deploy kickstand)
- **Joystick**: on-screen, pointer events with `setPointerCapture`, `touch-action: none`.
- **Loop**: `setInterval(50 ms)` sends `drive` while input ≠ 0, then one zero.
- The rotation arrows toggle a turn in place. Manual steering cancels the turn.
- A dropped control socket stops all motion. For five seconds from its last accepted
  turn command, the hub can echo the old client and motion IDs in a reclaiming driver's
  `welcome`. A stop, Park, takeover, robot disconnect or server restart clears that record.
  Only the original foreground tab with the matching toggle still selected may issue a
  fresh turn within the remaining time. Its first command names the old motion in
  `resumeFrom`. The hub checks the direction and deadline again on receipt. Tapping the
  selected arrow cancels the pending turn. Manual drive and pole commands never resume.
- If video stalls or a refresh expires before the socket times out, the browser sends a
  neutral drive tagged with the paused `motionId`. This stops the robot. Neither
  the tagged pause nor expired repeats change the original deadline. An untagged
  neutral cancels the turn. A pong for a ping sent after the pause clears the
  selection in the browser. Video recovery alone cannot resume a turn.
- If another disconnect interrupts the restart command, the hub may still identify
  the original turn. The tab can retry that turn only within its original deadline.
- When video is required, rotation and automatic pole travel wait for both the first frame
  after each connection and the iPad’s `driverVideoConnected` status. Either can arrive
  first. A connected audio channel alone cannot enable them.
- The pole buttons repeat `pole` every 200 ms. Release or cancel to stop. After a double-tap,
  repeats continue until the pole reaches the limit, the driver taps either button or 15 seconds pass.
  Each robot status packet advances `poleSample`, including retransmissions. The browser
  requires matching limit reports at least one poll interval apart by the iPad's timestamps.
  Both reports must follow the reply to a ping sent after a driver change or movement away
  from that limit. The final report must follow a ping sent at least three seconds after
  the browser receives that first reply. This leaves time for the SDK's 12 sends at
  250 ms intervals even if the move waited in the browser's outgoing queue.
- On blur or when the page becomes hidden, stop motion and keep tracking held steering
  controls until release, even if E-STOP arrives later. If the browser missed a release,
  press and release that same key or the joystick again to re-arm.
- **Viewers**: controls are disabled and a "Take control" button is shown.
- **Liveness**: `ping` every 1 s.

---

## Implementation phases (each ends with a check)

0. **Scaffold**: `project.yml`, xcconfigs, Makefile, `.gitignore`, `CLAUDE.md`, `gen-cert.sh`, an empty SwiftUI app that links WebRTC and DoubleKit. Check: `make build-sim` and `make run-sim` succeed with `CODE_SIGNING_ALLOWED=NO`.
1. **DoubleKit core**: Messages, WebSocket codec, handshake, HTTP parser, `StaticFiles`, `WebServer` (plain and TLS), `SessionRoster`, `DriveSafety`, `DriveLoop`, `SessionHub`, `SimulatedRobot`, `double-dev-server`. Check: `make test` is green, including the RFC 6455 vector, the watchdog-expiry test (no drive for 400 ms → zero), takeover, reclaim grace, and an integration test with a real listener and `URLSessionWebSocketTask`.
2. **Web UI**: controls and status only. Check: with `make dev-server`, the browser drives `SimulatedRobot` and the status updates.
3. **App integration without media**: `AppModel`, `TLSIdentity`, `NetworkInfo`, idle screen with QR and code, HUD, settings, debug pad. Check: in the simulator, `https://localhost:8443` (click through) drives the simulated robot and the iPad HUD reflects it.
4. **Media**: `MediaEngine`/`PeerSession`/`PeerDelegate`, audio session, `TestPatternCapturer`, `RTCVideoViewRepresentable`, presenter logic, `requireVideoForDriving`. Check: Mac Chrome sees the simulator's test pattern, and the simulator shows the Mac webcam and plays its audio. Also run headless Chrome with fake-device flags.
5. **Orientation and camera**: `OrientationController`/`Observer`/`Corrector`, `VideoRotationSource`, `CameraCapturer`, `LocalNetworkPrompt`, thermal step-down (ProcessInfo `thermalState` ≥ `.serious` → `adaptOutputFormat(640×360@20)`). Check on a device after the user sets up `Local.xcconfig`.
6. **Real robot**: `ExternalAccessoryRobot` plus `DoubleProtocol` from the protocol agent, then device test in the dock.

---

## Risks and mitigations

1. **stasel WebRTC under Swift 6**: the ObjC types aren't Sendable and some delegate methods are required. Mitigations: `@preconcurrency import` limited to `App/Media`, all WebRTC objects on `@MainActor`, a nonisolated `@unchecked Sendable` delegate proxy that emits value types, and remote tracks read from transceivers on the main actor. Some async completion-handler imports may still complain; wrap those manually.
2. **Default MainActor isolation would crash at runtime** for ObjC delegates called off the main thread, so keep it off (see decision 9).
3. **The simulator has no camera**: `TestPatternCapturer` is selected automatically whenever `AVCaptureDevice.default(... .front)` is nil.
   - `RTCMTLVideoView` should render in the arm64 simulator (Metal). If it shows black, the fallback is a tiny `RTCVideoRenderer` that feeds an `AVSampleBufferDisplayLayer`.
   - The simulator's voice-processing audio unit can be flaky or echo through the Mac speakers; use headphones.
   - The test pattern uses BGRA, which leaves the NV12 fast path. That's fine in the simulator.
4. **Self-signed certificates**:
   - Chrome and Firefox let `getUserMedia` and `wss` work after the click-through.
   - Safari, especially on iOS, has historically refused `wss` to a certificate accepted only for the page. Mitigations: install `/cert` from port 8080 and trust it (with `CERT_IPS` set), use Chrome or Firefox, or use the plain-HTTP view/drive fallback.
   - Test Safari early in phase 4.
5. **Local network permission**: if it's denied, the HTTP server still works (incoming TCP is exempt) but WebRTC UDP fails. The app triggers the prompt at launch, and the HUD shows "Media blocked? Check Settings › Privacy › Local Network" when the WebSocket is up but the peer connection fails.
6. **iPadOS 26 orientation APIs are unreliable**: covered by the `OrientationCorrector` delta transform. `UIRequiresFullScreen` gives a deprecation warning; it will need revisiting when the project moves to the iOS 27 SDK.
7. **Camera position**: on newer iPads (Pro M4/M5, Air M2+, iPad A16) the front camera is on the **landscape** edge. Docked in portrait, it sits at the side rather than the bottom. The rotation logic is unaffected (gravity- and angle-based, with the trim setting), but tell the user that framing depends on the model.
8. **WebSocket head-of-line blocking on Wi-Fi** can trigger false watchdog stops. That fails safe. If it's annoying, move `drive` to an unordered, `maxRetransmits:0` RTCDataChannel later. The schema stays the same.
9. **`SecPKCS12Import` and modern OpenSSL**: OpenSSL 3+ defaults to AES/PBKDF2 for `.p12` files, which Apple's importer may not handle, so the script forces `PBE-SHA1-3DES` with an SHA-1 MAC. LibreSSL and OpenSSL 4 both accept those flags.
10. **Ports 8080/8443 may collide on the Mac** when running in the simulator; override with `-HTTPSPort/-HTTPPort` launch arguments.
11. **Package resolution**: the first `xcodebuild` downloads the WebRTC zip (tens of MB). Reuse `-clonedSourcePackagesDirPath build/SourcePackages`. Pinning with `exactVersion` replaces the ignored `Package.resolved`.
12. **External Accessory**: doesn't work in the simulator (`SimulatedRobot` covers it). MFi protocol approval matters only for App Store distribution, not development installs. Fallback option: link the legacy `DoubleControlSDK.framework` (arm64 device only) behind `#if !targetEnvironment(simulator)` as a `DoubleSDKRobot`.
13. **Heat and battery**: 720p30 encode plus decode plus server is heavy. There's a thermal step-down; recommend keeping the iPad charging while docked.
14. **Anyone on the LAN can drive by default** unless `requireCode` is on. It defaults to on, with the code in the QR fragment. Also enforced: the `Origin` check and the client and message size limits.

## Sources

- [stasel/WebRTC](https://github.com/stasel/WebRTC) and its [Package.swift](https://raw.githubusercontent.com/stasel/WebRTC/main/Package.swift) (version 159.0.0; slices and headers checked from the release zip)
- [FlyingFox](https://github.com/swhitty/FlyingFox) (no TLS)
- [TN3192: Migrating from UIRequiresFullScreen](https://developer.apple.com/tutorials/data/documentation/technotes/tn3192-migrating-your-app-from-the-deprecated-uirequiresfullscreen-key.md)
- [Apple Developer Forums: iPadOS 26.x ignores supportedInterfaceOrientations](https://developer.apple.com/forums/thread/811216)
- [Apple Developer Forums: Forced orientation and iOS 26](https://developer.apple.com/forums/thread/802210)
- [TN3179: Understanding local network privacy](https://developer.apple.com/tutorials/data/documentation/technotes/tn3179-understanding-local-network-privacy.md)
- [Summary of "Build and Ship Mac and iOS Apps Without Ever Opening Xcode"](https://zeli.app/story/48896665.md)
- [Apple: interacting with devices from the command line](https://developer.apple.com/documentation/xcode/interacting-with-devices-using-the-command-line.md)
- Local Double SDK: `/Users/hrmny/code/rnd/Basic-Control-SDK-iOS/DoubleControlSDK.framework/Headers/DRDouble.h` and `/Users/hrmny/code/rnd/Basic-Control-SDK-iOS/DoubleBasicHelloWorld/DoubleBasicHelloWorld/DoubleBasicHelloWorld-Info.plist`

### Critical Files for Implementation
- /Users/hrmny/code/rnd/double-robot-app/project.yml
- /Users/hrmny/code/rnd/double-robot-app/Packages/DoubleKit/Sources/DoubleKit/Control/SessionHub.swift (with DriveSafety.swift and Messages.swift alongside it)
- /Users/hrmny/code/rnd/double-robot-app/Packages/DoubleKit/Sources/DoubleKit/Server/WebServer.swift (with HTTPConnection.swift and WebSocketCodec.swift)
- /Users/hrmny/code/rnd/double-robot-app/App/Media/MediaEngine.swift (with CameraCapturer.swift and PeerDelegate.swift)
- /Users/hrmny/code/rnd/double-robot-app/Web/js/rtc.js (with controls.js)
