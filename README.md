# Double Robot

An iPad app for the Double telepresence robot. The iPad sits in the robot, serves a web page
on the local network, and anyone with a browser can see and hear through it, talk back, and
drive. Video and audio use WebRTC; driving uses a WebSocket. The robot is reached over
External Accessory (Bluetooth), with no Double SDK.

Status: working in the simulator (simulated robot, test-pattern camera); not yet tested on an
iPad in a real robot. See `docs/research/architecture-plan.md` for the design.

## Requirements

- Xcode 26.3, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), OpenSSL
- An iPad on iPadOS 17 or later

## Build and run

```sh
make gen         # TLS cert + DoubleRobot.xcodeproj (run after adding files)
make test        # DoubleKit unit tests on macOS
make run-sim     # build, install and launch in the iPad simulator
make dev-server  # server + simulated robot on the Mac (no media): http://localhost:8080, https://localhost:8443
```

In the simulator the app uses a simulated robot and a test pattern instead of the camera (with
"▲ TOP" so you can check the picture's orientation in the browser). Its audio I/O is off by
default because the simulator's voice-processing unit tends to crash the app; try it with
`make run-sim SIM_ARGS="-SimulatorAudio YES"`.

To test the driver controls, run `make dev-server` and open `http://localhost:8080`.
Before connecting, run [the controls test](scripts/test-controls.js) in the browser console.
It drives the simulated robot and pauses the tab for 750 ms to test the watchdogs.
Reload the page and run [the reconnect test](scripts/test-rotation-reconnect.js) to check
short outages, cancellation and the five-second cutoff.

The Xcode project is generated and not checked in. Edit `project.yml` instead.

### On a device

1. `cp Config/Local.xcconfig.example Config/Local.xcconfig` and set your team ID and a bundle
   ID prefix.
2. Connect the iPad (USB or the same network), then
   `make build-device install-device run-device DEVICE=<udid or name>`
   (`xcrun devicectl list devices` lists them). `run-device` stays attached to the app's
   output; `make logs-sim` has no device equivalent, use Console.app with subsystem `doublerobot`.
3. On first launch, allow the camera, the microphone and local network access. Without local
   network access the page loads but video and audio never connect.

## Setting up the robot

1. Turn the robot on and pair it in the iPad's Settings › Bluetooth (it shows up as
   `Double <serial>`).
2. Start the app and dock the iPad in the robot's head **upside down**, with the camera at the
   bottom. The app's default mode is "Docked": the screen is shown upside down, so it's upright
   for people facing the robot, and the camera image is turned so the remote driver sees the
   room upright.
3. The idle screen shows whether the robot is connected. If it isn't, the orange line under
   "Robot not connected" says what iOS can see (for example "No accessories visible" means the
   robot isn't paired, or iPadOS doesn't offer it to the app). Settings › Robot shows the
   accessory list, byte counters and an event log.

## Settings

Hold the **top-right corner of the screen for 2 seconds** (top-right as you look at it, in
either mode). Settings take effect immediately:

- **Mode**: Docked (upside down, the default) or Auto (follows the system, for using the iPad by
  hand or on a stand).
- **Camera rotation trim**: 0/90/180/270° extra clockwise rotation of the image sent to browsers.
  Use it if the remote picture is turned on your iPad model; the "What browsers see" preview
  shows the result.
- Self-preview on/off and mirrored, remote video fill or fit (or double-tap the video).
- Max speed and turn, allow takeover, require video for driving.
- **Debug drive pad**: joystick, pole, Park/Stand and E-STOP on the iPad itself.
- Access code on/off and **Regenerate code**, STUN server, robot source (Auto, Simulated,
  Robot), robot diagnostics and the app log.

## CCC Congress mode

Hold the top right corner for two seconds and turn on **CCC Congress mode** under Display.
The iPad remembers the setting. Changing modes stops the robot and reconnects browsers.
In normal mode, opening settings starts the camera preview. In Congress mode it stays off.

In Congress mode the robot camera stays off. **Allow two-way audio** is off by default.
While it's off, neither side sends audio and the browser hides its microphone and speaker controls.
Turning it on lets browsers hear the robot and lets drivers enable their microphones.
The iPad remembers the Congress setting. Normal mode always allows two-way audio.

The driver can type up to 100 characters in **Robot display** and choose **Show message** or **Clear**.
Press Enter to send and keep typing. Press Esc to return to keyboard driving.
On HTTPS, **Use my camera** shares the driver's video. **Return to text**, **Show message**,
**Clear** and reconnecting all stop the camera. The app clears the message and stops
sharing video when the driver leaves or gives up control.

The robot accepts motion without either camera, even if **Require video for driving** is on
in normal mode. Keep the robot in sight or arrange for someone nearby to guide you.
E-STOP and the drive watchdog still work.

The theme uses the [40C3 style guide](https://events.ccc.de/congress/2026/infos/styleguide/)
and its CC0 logo. The app bundles [Jersey 10](Web/fonts/jersey-10_License.txt)
and [Hack](Web/fonts/Hack-License.txt) for offline use.

## Connecting from a browser

Open `https://<ipad-ip>:8443` (shown on the iPad's idle screen, along with a QR code and the
access code; the QR code's URL already contains the code). Click **Connect**. The first browser
to connect drives; others watch and can take over. Drive with W A S D or the arrow keys (Shift
for full speed), Space stops, R / F move the pole, 1 stands up, 2 parks. You can also drag the
on-screen joystick.

While the robot is standing, tap a curved arrow above the joystick to rotate in place.
Tap the same arrow to stop or the other arrow to reverse. Moving the joystick or pressing a
drive key cancels rotation.

If the control connection drops, the robot stops. Rotation resumes automatically if
the same tab reconnects, regains control and receives any required video within five
seconds of the last accepted turn command. This includes time spent detecting the
disconnect. If a brief stall stops rotation but the connection stays open, tap the
arrow again to restart.

Tap the lit arrow during the pause to cancel. Switching away from the tab, steering,
an E-STOP or another driver taking over also cancels it. Tapping Park while offline
cancels rotation locally. Tap Park again once connected to deploy the kickstand.
Pole travel stays stopped.

Hold a pole button to adjust the height. Double-tap it to raise or lower the pole all the way.
Tap either pole button to stop early. E-STOP stops both rotation and pole movement.

In normal mode, the iPad shows the driver's camera full screen
and plays their audio. The certificate is self-signed, so the browser warns once per device; click
through. Each checkout generates its own certificate in `Generated/` (git-ignored).

If the browser won't accept it (Safari is the usual problem), either:

- use `http://<ipad-ip>:8080`: you can watch, listen and drive, but your camera and mic can't
  be sent, or
- give the iPad a fixed IP (DHCP reservation), run `CERT_IPS=<ip> FORCE=1 make gen`, rebuild,
  download the certificate from `http://<ipad-ip>:8080/cert` and trust it on your computer or
  phone.

Ports: 8443 (HTTPS + `wss`) and 8080 (HTTP + `ws`). Override with launch arguments
`-HTTPSPort <n> -HTTPPort <n>`.

## Deploying in the robot

Turn on Guided Access (Settings › Accessibility › Guided Access) and start it in the app, so
nobody can leave the app. Keep the iPad charging while docked. The robot stops whenever the app
isn't in the foreground.

## License

This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy
of the MPL was not distributed with this file, You can obtain one at
https://mozilla.org/MPL/2.0/. The full text is in [LICENSE](LICENSE).
