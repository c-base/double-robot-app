# Double robot protocol ("DRCom") — reference for the Swift reimplementation

Sources: official SDK `doublerobotics/Basic-Control-SDK-iOS` 0.9.1 (binary, disassembled)
and `c-base/double-robot-rs` (hardware-verified on a Double 1, hw 4, fw 22).
Tags: **[HW]** verified on a real robot, **[SDK]** read from SDK binary only.

## Why reimplement instead of linking the SDK

- SDK is a static fat Mach-O (armv7 + arm64, device only, -O0, 2021). Links for device with
  Xcode 26.3 but **cannot link for the Simulator**.
- No modulemap, generic global symbols (`_u`, ...), unsafe-unretained delegate, singleton with an
  always-on run-loop timer; needs `@preconcurrency` under Swift 6.
- The protocol is ~15 commands with trivial framing.

## Transport on iOS

ExternalAccessory only (no RFCOMM/SPP access on iOS):

- `Info.plist`: `UISupportedExternalAccessoryProtocols = ["com.doublerobotics.pancho"]`
- `EAAccessoryManager.shared().registerForLocalNotifications()`; observe
  `EAAccessoryDidConnect` / `EAAccessoryDidDisconnect`; scan `connectedAccessories` at start.
- Pick first accessory whose `protocolStrings` contains `com.doublerobotics.pancho`,
  open `EASession(accessory:forProtocol:)`, schedule input/output streams on a run loop.
- On open: send version request (0x25), then status request (0x1f).
- The streams carry exactly the DRCom wire bytes below.
- Risk (unverified): whether iPadOS 17+ still exposes this iAP1-over-Bluetooth accessory.
  The robot must be paired in iPad Bluetooth settings (shows as `Double <serial>`).

## Framing [HW]

Raw packet:

| Offset | Size | Field |
|---|---|---|
| 0 | 1 | start byte `0x00` |
| 1 | 2 | length, big-endian, = `data.count + 6` (whole raw packet) |
| 3 | 1 | ack type: 1 = fire-and-forget, 2 = please ack, 3 = this is an ack |
| 4 | 1 | command |
| 5 | n | data |
| 5+n | 1 | checksum = sum(raw[1...4+n]) mod 256 (start byte excluded) |

Wire encoding: start byte goes out as `00 00`, every following raw byte as `01 xx`.
A packet with n data bytes is `2*(n+6)` wire bytes. `00 00` only occurs at packet start →
receiver resyncs whenever previous and current wire byte are both `00`. Decode as a stream
(chunks split at arbitrary points, including mid-pair).

Acks: when the robot sends ack-type 2, reply with ack=3, same command, data = `[received checksum]`.
The robot acks our type-2 packets the same way; match by (command, checksum).
Retry type-2 packets every 0.25 s, max 12 sends (SDK) — Rust uses 500 ms × 4.
Type-3 packets are never dispatched as messages. Duplicate type-2 deliveries must be idempotent.

Test vectors [HW]:

```
status request  (ack1, 0x1f): 00 00 01 00 01 06 01 01 01 1f 01 26
version request (ack2, 0x25): 00 00 01 00 01 06 01 02 01 25 01 2d
RX ack:     len=7  ack=3 cmd=0x25 data=[2d]
RX version: len=18 ack=2 cmd=0x26 data=[04 16 03 31 30 2d 30 30 34 39 38 32]  (hw 4, fw 22, bl 3, "10-004982")
RX status:  len=21 ack=2 cmd=0x20 data=[18 00 01 01 01 00 00 00 00 00 00 00 00 01 00]
```

## App → robot

| Cmd | Ack | Data | Meaning | Src |
|---|---|---|---|---|
| 0x05 | 1 | `[drive, turn]` | drive | HW |
| 0x0c | 2 | – | deploy kickstands (park) | HW |
| 0x0d | 2 | – | retract kickstands (stand + balance) | HW |
| 0x1f | 1 | – | request status → robot replies 0x20 | HW |
| 0x25 | 2 | – | request version → ack, then 0x26 | HW |
| 0x29 / 0x2a / 0x2b | 2 | – | pole up / down / stop | SDK |
| 0x0b | 1 | `[speed]` | variable pole speed: `127 + floor(clamp(v/200,-1,1)*127)`, clamp 1..254 | SDK |
| 0x28 | 2 | `[pos, neg]` | turn by degrees: d=floor(deg); pos=d>0?d:0, neg=d<0?-d:0 (UInt8) | SDK |
| 0x3c / 0x3d | 2 | – | start / stop travel data | SDK |
| 0x33,0x3a (ack1), 0x37 (ack2) | | – | head power on (send all three in order, no delay; presumably the USB charging port). The app sends it after each version reply with firmware > 0 | SDK |
| 0x34,0x3b (ack1), 0x38 (ack2) | | – | head power off | SDK |

**Never send** 0x01, 0x06/0x07, balance constants, bootloader commands (0x13, 0x15, 0x17, 0x19, 0x1b).

Drive payload:

- `drive_byte = clamp(127 + floor(drive * 127), 1, 254)` (drive in -1...1, +1 forward)
- `turn_byte  = clamp(127 + floor(-turn * 127), 1, 254)` (turn negated; +turn = clockwise from above)
- neutral `[127, 127]`; e.g. (0.5, 0.5) → `[190, 63]`.
- SDK halves drive when pole height > 50%.
- Robot ignores drive while parked on kickstands — retract (0x0d) first.

Timing: send drive every **200 ms** continuously (stop = `[127,127]`). Robot-side watchdog is
untested → always end with explicit stops (Rust streams stop for 1 s on exit).

## Robot → app

**0x20 Status [HW]** (15 bytes observed, ≥5 required):

| Byte | Meaning |
|---|---|
| 0 | battery % 0–100 |
| 1 | pole height % 0–100 |
| 2 | kickstand raw state |
| 3 | robot charging (== 1) |
| 4 | iPad charging |
| 8 | fully charged (!= 0), only if count ≥ 9 |

Kickstand raw → state: 1 deployed; 2,3 retracted; 4,5,6 deploying; 7…11 retracting; else unknown.

**0x26 Version [HW]**: [0] hw, [1] firmware, [2] bootloader, [3...] ASCII serial.
Firmware 0 = bootloader/reduced mode → **don't drive**.

**0x3e Travel data [SDK]**: fw ≥ 25: left = −Int16BE(d[0..1])/1000, right = −Int16BE(d[2..3])/1000
(inches); fw < 25: left = −Float32BE(d[0..3]), right = −Float32BE(d[4..7]).

Events [SDK]: 0x0e kickstand deployed, 0x0f kickstand retracted (SDK requests status on each),
0x31/0x32 pole calibrated top/bottom, 0x12 ASCII debug string. Ignore others
(0x02, 0x03, 0x04, 0x08–0x0a, 0x11, bootloader replies).

The robot is silent unless asked, apart from event messages → poll status periodically (e.g. 1–2 s).

## Safety

- Retract kickstands before driving; drive packets alone never retract.
- Don't move when firmware == 0.
- Every exit path sends stop.
