# Third-party notices

## License of this project

ESPCarKit is a derivative work of **TDS Car Kit** and is distributed under the
**GNU General Public License v3.0 or later** (GPL-3.0-or-later). The full GPLv3 text is in
[`LICENSE`](LICENSE), copied unchanged from upstream.

## TDS Car Kit

- Source: <https://github.com/thomasdye12/tds-car-kit>
- Commit: `d383a1b3b89b6af61a4f4ef7a9bce60a77a05055`
- License: GPL-3.0-or-later

Files taken from that commit:

| Upstream path | Path in this repository |
|---|---|
| `App/*.swift` | `ios/Sources/CarPlayApp/` (modified; except the files removed below) |
| `App/Info.plist` | basis of `ios/Info.plist` |
| `Package.swift`, `Sources/CTDSCarKitCrypto/`, `Sources/TDSCarKitCore/` (including `Vendor/BigInt/`) | `ios/Packages/TDSCarKit/` (some files modified; except the files removed below) |
| `Tests/TDSCarKitCoreTests/` | `ios/Packages/TDSCarKit/Tests/TDSCarKitCoreTests/` (some files modified; except the test cases removed below) |
| `LICENSE` | `LICENSE` |
| `ThirdParty/BigInt-LICENSE.md` | `ios/Packages/TDSCarKit/ThirdParty/BigInt-LICENSE.md` |

Upstream files that were part of this repository and have since been removed:

| Upstream path | Status |
|---|---|
| `App/DirectAccessoryTransport.h`, `App/DirectAccessoryTransport.m` (were `ios/Sources/LegacyAccessoryTransport/`) | removed 2026-12-08: not used by this project; see upstream commit |
| `App/SameDeviceProbe.swift`, `App/BLEBootstrap.swift`, `App/CarPlayControlBrowser.swift`, `App/LocalWebDisplay.swift`, `App/WelcomeViewController.swift` (were `ios/Sources/CarPlayApp/`) | removed 2026-12-08: not used by this project; see upstream commit |
| `Sources/TDSCarKitCore/BLEFrame.swift`, `Sources/TDSCarKitCore/OPACK.swift` (were `ios/Packages/TDSCarKit/Sources/TDSCarKitCore/`) | removed 2026-12-08: not used by this project; see upstream commit |
| `Tests/TDSCarKitCoreTests/ProtocolTests.swift`: `testBLEFramePartialAndOversize`, `testOPACKIdentificationEncoding` | test cases removed 2026-12-08 together with the two files above |

Upstream files not taken over at all: `App/TDSCarKit-Bridging-Header.h`, `App/TDSCarKit.entitlements`,
`TDSCarKit.xcodeproj`, `Tools/`, `docs/screenshots/`, and the root files `README.md`, `.gitignore` and
`THIRD_PARTY_NOTICES.txt` (the latter is reproduced in full in this file, below).

The complete upstream source, including these files, remains available at the pinned commit above
(`thomasdye12/tds-car-kit` @ `d383a1b3b89b6af61a4f4ef7a9bce60a77a05055`).

Every change to these files, and the reason for it, is listed in
[`docs/IOS_DEVELOPMENT.md`](docs/IOS_DEVELOPMENT.md) (section "上游文件修改清单"). Files that are not in
that list (for example the files
in `ios/Sources/CarPlayApp/` that upstream does not have, the other packages under `ios/Packages/`, the scripts
and the app icon) were written for this project and are also GPL-3.0-or-later. Where they adapt PlayPort,
see below.

### Upstream THIRD_PARTY_NOTICES.txt (verbatim)

```text
MFiSAP.swift and Pairing.swift adapt the accessory authentication message layout and cryptographic
construction from PlayPort's MfiSapAuthSetup.kt, PairVerify.kt and ControlCipher.kt, originating in DiPlay/xcertplay:
https://github.com/youcci/playport
https://github.com/shihabal3amri/DiPlay
https://github.com/shilapi/xcertplay
Those projects are licensed GPL-3.0. LICENSE is preserved here; this native
implementation is distributed under GPL-3.0-or-later.

No JVM server, browser viewer or Android code is part of this native app target.

Locally imported accessory credentials are not covered by this source license.
They are kept in .local, excluded from source control, and included only in local
builds. No claim of Apple certification or credential redistribution rights is made.

BigInt v5.4.0, commit 88071df9f27361b52d92f9acea85e8b658af8183
https://github.com/attaswift/BigInt
Unmodified Swift sources vendored under Sources/TDSCarKitCore/Vendor/BigInt.
MIT license preserved in ThirdParty/BigInt-LICENSE.md.
PairSetup.swift adapts PlayPort PairSetup.kt and Srp6a.kt under GPL-3.0-or-later.

ScreenStream.swift, CarPlayMediaSession.swift, CarPlayInfo.swift and MediaTiming
adapt PlayPort screen, event, clock, capability and HID layouts under GPL-3.0-or-later.

AudioStream.swift and CarPlayAudio.swift adapt PlayPort AudioStream/PCM wire
formats under GPL-3.0-or-later; playback uses native AVFoundation.
```

In this repository the upstream paths above map to `ios/Packages/TDSCarKit/Sources/TDSCarKitCore/...`
(BigInt: `.../Vendor/BigInt`, still unmodified) and `ios/Sources/CarPlayApp/...`.

## BigInt

- Source: <https://github.com/attaswift/BigInt> v5.4.0, commit `88071df9f27361b52d92f9acea85e8b658af8183`
- License: MIT, Copyright (c) 2016-2017 Károly Lőrentey
- Location: `ios/Packages/TDSCarKit/Sources/TDSCarKitCore/Vendor/BigInt/` (unmodified);
  license text in `ios/Packages/TDSCarKit/ThirdParty/BigInt-LICENSE.md`

## Accessory credentials

No accessory authentication material (`certificate.p7b`, `leaf.cer`, `private.x963`) is part of this
repository or covered by its license. Users supply their own files locally (`.local/Identity/`, gitignored,
or the app's Documents/Identity folder on the device). No claim of Apple certification or of rights to
redistribute such credentials is made.

## PlayPort protocol facts in this project's own code

Besides the adaptations named in the upstream notice above, `ScreenCodec.swift` (hvcC / VideoConfig), and the H.265
offer and the type 130 handling in `CarPlayInfo.swift` and `CarPlayMediaSession.swift`, use protocol facts and layouts
from PlayPort (GPL-3.0); `WirelessBridgeCoordinator.swift` and `PictureSettings.swift` use individual PlayPort values.
The comments at each place name the source; no PlayPort code was copied. Distributed under GPL-3.0-or-later.

## WirelessCarPlay package (ios/Packages/WirelessCarPlay)

The iAP2 link layer, control-message framing, wireless identification / Wi-Fi configuration /
StartSession messages and the bootstrap session in this package are native Swift adaptations of
PlayPort (https://github.com/youcci/playport, commit 9a0882dd0ffe48e467b59d58b12d81391df55ade,
GPL-3.0): `Iap2LinkEngine.kt`, `Iap2LinkChannel.kt`, `Iap2CsmFramer.kt`, `Iap2CsmChannel.kt`,
`Iap2IdentificationClient.kt`, `Iap2WirelessControlClient.kt`, `Iap2MfiAuthenticationClient.kt`,
`Iap2Messages.kt`, `Iap2WireCodec.kt`, `ServerConfig.kt`, `WirelessBootstrap.kt`. Each adapted file
carries an SPDX header and names its sources. Test vectors in `WirelessMessagesTests.swift` are ported
from PlayPort `Iap2WirelessControlClientTest.kt` and `Iap2RouteGuidanceSubscriptionTest.kt`.
Distributed under GPL-3.0-or-later.

## ESPBridge package (ios/Packages/ESPBridge)

Original implementation of the ESP32 Bridge Protocol v1 as specified by the companion
firmware project (`docs/BRIDGE_PROTOCOL.md` in the ESP32 firmware repository,
[ESPCarKit-bridge](https://github.com/CHAOS-mnt/ESPCarKit-bridge)).
`Tests/ESPBridgeTests/Resources/bridge-protocol-vectors.json` is a verbatim snapshot of that project's protocol
test vectors; its provenance is in `bridge-protocol-vectors.origin.txt` next to it.

## Reference projects (no code included)

Showcase (GPL-3.0-or-later, amineross/showcase@ce9d1d50758f67307deb3f00c901a8e82894930c) was consulted for protocol
behaviour and parameter values cited in comments; CarWithin (AGPL-3.0-only,
xmz28/CarWithin@b5d2acdb32cdc87e41bda3138d2340cce52aa1d6) was compared only. No code from either is included.
