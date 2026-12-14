# Double Robot

An iPad app for the Double telepresence robot. The iPad sits in the robot, serves a web page
on the local network, and anyone with a browser can see and hear through it, talk back, and
drive. Video and audio use WebRTC; driving uses a WebSocket. The robot is reached over
External Accessory (Bluetooth), with no Double SDK.

Status: scaffold. See `docs/research/architecture-plan.md` for the design.

## Requirements

- Xcode 26.3, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), OpenSSL
- An iPad on iPadOS 17 or later

## Build and run

```sh
make gen         # TLS cert + DoubleRobot.xcodeproj (run after adding files)
make test        # DoubleKit unit tests on macOS
make run-sim     # build, install and launch in the iPad simulator
make dev-server  # server + simulated robot on the Mac, http://localhost:8080
```

The Xcode project is generated and not checked in. Edit `project.yml` instead.

### On a device

1. `cp Config/Local.xcconfig.example Config/Local.xcconfig` and set your team ID and a bundle
   ID prefix.
2. `make build-device`, then `make run-device DEVICE=<udid or name>`
   (`xcrun devicectl list devices` lists them).
3. Pair the robot in the iPad's Bluetooth settings (it shows up as `Double <serial>`).

## Connecting from a browser

Open `https://<ipad-ip>:8443` (shown on the iPad's idle screen, along with a QR code and the
access code). The certificate is self-signed, so the browser warns once per device; click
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
