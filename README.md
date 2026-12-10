<div align="center">

# ESPCarKit

**Turn your iPad into a wireless CarPlay screen with an ESP32.**  
No companion app on the iPhone, no jailbreak or private entitlements on the iPad.

[![License: GPL-3.0-or-later](https://img.shields.io/badge/license-GPL--3.0--or--later-blue.svg)](LICENSE)
[![Platform: iPadOS 16.4+](https://img.shields.io/badge/platform-iPadOS%2016.4%2B-lightgrey.svg)](#requirements)

English | [简体中文](README.zh-CN.md)

</div>

ESPCarKit runs the CarPlay receiver directly on an iPad while an ESP32 board handles the Bluetooth Classic handshake. Your iPhone connects with its built-in wireless CarPlay — no app to install on the phone.

> **Upstream notice.** Based on [TDS Car Kit](https://github.com/thomasdye12/tds-car-kit) (GPL-3.0) using public iOS APIs only. Parts of the wireless bootstrap and iAP2 stack are adapted from [PlayPort](https://github.com/youcci/playport) (GPL-3.0). See [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) for full provenance.

---

## Table of contents

- [Features](#features)
- [Requirements](#requirements)
- [Install and quick start](#install-and-quick-start)
- [How it works](#how-it-works)
- [Build from source](#build-from-source)
- [Accessory identity](#accessory-identity)
- [Project layout and docs](#project-layout-and-docs)
- [Known limitations](#known-limitations)
- [Credits and license](#credits-and-license)

---

## Features

- **Native wireless CarPlay** — no companion app on the iPhone, no jailbreak, no private entitlements.
- **Flexible display settings** — long edge from 800 to 3840 px (within a 3840 × 2160 box), adaptive aspect ratio following the iPad window or fixed ratios (16:9, 4:3, 8:3, 9:16, 3:4), 30 or 60 fps, and H.264 or H.265.
- **Touch and audio** — touch input maps across the CarPlay screen, and audio plays directly on the iPad.

## Requirements

| Component | Requirement |
|---|---|
| iPad | iPadOS 16.4 or later |
| ESP32 board | Original ESP32 (WROOM-32 / WROOM-32E, 4 MB flash) with Bluetooth Classic + BLE. ESP32-S3 / C3 / C6 are **not** supported |
| iPhone | Any iPhone with wireless CarPlay, connected to the same Wi-Fi network as the iPad (it must be connected to Wi-Fi and cannot host the hotspot itself) |

## Install and quick start

### 1. Install firmware and app

1. **Flash the ESP32** with [ESPCarKit-bridge](https://github.com/CHAOS-mnt/ESPCarKit-bridge) and power it on.
2. **Install the iPad app**: download the `.ipa` from [Releases](https://github.com/CHAOS-mnt/ESPCarKit/releases) and sideload it (e.g. with AltStore, SideStore, or Sideloadly), or [build and install from source](#build-from-source). On first launch, enable Developer Mode and trust your developer certificate in iPad Settings.

### 2. Pair and connect

1. **Pair the ESP32**: on the Display tab, tap **Pair** on the ESP32 card and allow Bluetooth access. When prompted, briefly press **BOOT** on the ESP32 (a newly flashed board, or one cleared by holding BOOT for 5–15 s, accepts pairing for 5 minutes without pressing BOOT) and confirm the bridge.
2. **Add your iPhone**: unlock the iPhone and open *Settings › Bluetooth*. In ESPCarKit, tap **Add iPhone** → **Search for iPhone** (or **Enter Address Manually**), select your iPhone, and accept the pairing prompt on the iPhone.
3. **Enter Wi-Fi details**: on the Setup tab, enter the SSID and password of the Wi-Fi network the iPad is on (the iPhone running CarPlay must be connected to Wi-Fi — it cannot host the hotspot itself). The app only passes these to the iPhone; it does not join or create a network.
4. **Connect**: tap **Connect** on the iPhone card.

## How it works

```text
           Bluetooth Classic (RFCOMM)                     Wi-Fi / LAN (direct)
    ┌──────────────────────────────────────┐   ┌──────────────────────────────────────────┐
    │  iPhone ⇄ ESP32 (ESPCarKit-bridge)   │   │  mDNS advertisement (_airplay._tcp)      │
    │  Raw byte relay over encrypted       │   │  AirPlay RTSP: pairing, /info, SETUP     │
    │  BLE L2CAP (Bridge Protocol)         │   │  H.264 / H.265 video + RTP audio + touch │
    └──────────────────────────────────────┘   └──────────────────────────────────────────┘
                       │                                            │
                       ▼                                            ▼
             ┌────────────────────────────────────────────────────────────────────┐
             │  ESPCarKit (iPadOS app, public APIs only)                          │
             │  · iAP2 link layer, identification, MFi auth, Wi-Fi handoff        │
             │  · AirPlay / RTSP receiver, hardware video decode, audio, touch    │
             └────────────────────────────────────────────────────────────────────┘
```

Wireless CarPlay starts over Bluetooth Classic (iAP2 over RFCOMM). Because iPadOS apps cannot host a Bluetooth Classic RFCOMM service, an ESP32 running [ESPCarKit-bridge](https://github.com/CHAOS-mnt/ESPCarKit-bridge) relays the raw bytes to the iPad over an encrypted BLE L2CAP link (`docs/BRIDGE_PROTOCOL.md` in the firmware repo).

Everything above the byte stream runs inside the iPad app. Once CarPlay starts, all video, audio, and touch traffic flows directly over Wi-Fi between the iPhone and the iPad — none of the media goes through the ESP32.

## Build from source

ESPCarKit is cross-compiled, signed, and installed from Linux or WSL with SwiftPM and [xtool](https://github.com/xtool-org/xtool) — no Mac or Xcode required.

Prerequisites: Swift (`swiftly`), `xtool`, a Darwin SDK extracted from Xcode, `usbmuxd` / `libimobiledevice`, and an Apple ID signed in via `xtool auth login` (a free Apple ID works). See [`docs/IOS_DEVELOPMENT.md`](docs/IOS_DEVELOPMENT.md) for toolchain versions and setup details.

From the repository root:

```bash
scripts/test-ios.sh             # run Linux unit tests for packages under ios/Packages
scripts/build-ios.sh            # build an unsigned ios/xtool/ESPCarKit.ipa (debug by default)
scripts/deploy-ios.sh release   # build, sign, install to iPad over USB, and launch
scripts/log-ios.sh              # stream device logs
```

Notes:
- Use **`release`** for normal streaming; debug builds make pairing and crypto noticeably slower.
- `deploy-ios.sh` and `log-ios.sh` need your iPad's UDID: run `xtool devices --usb` and save `DEVICE_UDID=<UDID>` in `.local/device.env` (or export it in your shell).
- On WSL, enable mirrored networking and keep Apple Mobile Device Service running on Windows (the scripts connect via `USBMUXD_SOCKET_ADDRESS`, defaulting to `127.0.0.1:27015` in `scripts/env.sh`).

## Accessory identity

The source repository does not include accessory identity files. When building from source or using your own certificate and private key, provide these three files:

```text
certificate.p7b
leaf.cer
private.x963
```

See [PlayPort — Accessory identity](https://github.com/youcci/playport#accessory-identity-required) for where to obtain them (`leaf.cer` and `private.x963` can be converted from `certificate.p7b` and `identity.pk8`).

You can supply them in either of two ways:

1. **On the iPad (`Documents/Identity/`)** — drop the three files into *On My iPad › ESPCarKit › Identity* in the Files app, or transfer them via USB file sharing. The app checks this folder whenever it returns to the foreground, with no rebuild needed.
2. **At build time (`.local/Identity/`)** — place the three files in `.local/Identity/` (gitignored) before running `scripts/build-ios.sh` or `scripts/deploy-ios.sh`.

See [`docs/IOS_DEVELOPMENT.md`](docs/IOS_DEVELOPMENT.md) for details.

## Project layout and docs

```text
ios/
  Package.swift, xtool.yml, Info.plist, AppIcon.png
  Sources/CarPlayApp/         UIKit app layer and CarPlay UI/receiver
  Packages/
    TDSCarKit/                Upstream protocol library (iAP2, RTSP, pairing, media streams)
    ESPBridge/                ESP32 Bridge Protocol v1 client (sans-IO, Linux-testable)
    WirelessCarPlay/          Transport abstraction, iAP2 link layer, wireless bootstrap
    DeviceModel/              Pure Swift state/logic for devices, bridge policy, stats, settings
    AppLocalization/          English / Simplified Chinese localization helpers
scripts/                      env.sh, test-ios.sh, build-ios.sh, deploy-ios.sh, log-ios.sh
docs/                         Design and development docs (in Chinese)
```

- [`docs/IOS_ARCHITECTURE.md`](docs/IOS_ARCHITECTURE.md) — Architecture, startup sequence, state machines, bridge pairing/encryption, UI, picture options, localization, and known gaps (§11)
- [`docs/IOS_DEVELOPMENT.md`](docs/IOS_DEVELOPMENT.md) — Xcode-free build/sign/install/test guide, SDK version stamping, identity files, and list of changes to upstream files
- [`docs/PROTOCOL_DIFF.md`](docs/PROTOCOL_DIFF.md) — Wireless CarPlay protocol notes (TDS Car Kit vs. PlayPort, iAP2 parameters)
- [`docs/SHOWCASE_NOTES.md`](docs/SHOWCASE_NOTES.md) — Receiver comparison against Showcase
- [`docs/TDS_ARCHITECTURE.md`](docs/TDS_ARCHITECTURE.md) — Walkthrough of upstream TDS Car Kit code still used here

## Known limitations

- **Foreground only**: no background modes are declared; leaving the app ends the CarPlay session.
- **Calls and Siri**: microphone uplink has not been verified yet.
- See [`docs/IOS_ARCHITECTURE.md`](docs/IOS_ARCHITECTURE.md) §11 for additional technical details.

## Credits and license

ESPCarKit is licensed under the **GNU General Public License v3.0 or later** (`GPL-3.0-or-later`) — see [`LICENSE`](LICENSE) and [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md). Accessory identity files are not part of this source repository and are not covered by its license. The companion ESP32 firmware in [ESPCarKit-bridge](https://github.com/CHAOS-mnt/ESPCarKit-bridge) is a separate project with its own license (its compiled binary links BTstack, which permits non-commercial use only).

- [TDS Car Kit](https://github.com/thomasdye12/tds-car-kit) — base protocol library and AirPlay receiver.
- [PlayPort](https://github.com/youcci/playport) — protocol reference and source of Swift adaptations in `WirelessCarPlay` (iAP2 link layer, control framing, wireless setup/bootstrap) and parts of TDS Car Kit. The MFi SAP authentication, pair-verify, and control-channel encryption adapted from PlayPort originate in [DiPlay](https://github.com/shihabal3amri/DiPlay) and [xcertplay](https://github.com/shilapi/xcertplay).
- [Showcase](https://github.com/amineross/showcase) — reference for protocol behavior and parameter values (no code included).
- [CarWithin](https://github.com/xmz28/CarWithin) — compared for reference only (no code included).
- [BigInt](https://github.com/attaswift/BigInt) — vendored unmodified (MIT).

This is an unofficial project and is not affiliated with Apple Inc. CarPlay, AirPlay, iPhone, iPad, and iPadOS are trademarks of Apple Inc. Drive safely: keep your eyes on the road and follow local laws.
