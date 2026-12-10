// swift-tools-version: 5.9
// SPDX-License-Identifier: GPL-3.0-or-later

import PackageDescription

// Client side ("Host") of the ESP32 Bluetooth Classic Bridge Protocol v1
// (the ESP32 firmware, ESPCarKit-bridge repository, docs/BRIDGE_PROTOCOL.md). Foundation only (plus the Foundation-only AppLocalization for the
// texts a screen shows), no I/O, no CryptoKit: it builds and is tested on Linux (`scripts/test-ios.sh --package ESPBridge`).
// The transport that drives BridgeClientEngine over Bluetooth LE lives in the app
// (ios/Sources/CarPlayApp/ESP32Transport.swift, BLEBridgeCarrier.swift).
let package = Package(
    name: "ESPBridge",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(name: "ESPBridge", targets: ["ESPBridge"]),
    ],
    // The interface language (L(), LocalizedText) for the texts the user sees: failure hints, refusals, close reasons.
    dependencies: [.package(path: "../AppLocalization")],
    targets: [
        .target(name: "ESPBridge", dependencies: [.product(name: "AppLocalization", package: "AppLocalization")]),
        .testTarget(
            name: "ESPBridgeTests",
            dependencies: ["ESPBridge", .product(name: "AppLocalization", package: "AppLocalization")],
            resources: [
                // Snapshot of the ESP32 firmware repository's tools/tests/vectors.json (branch main), see
                // Resources/bridge-protocol-vectors.origin.txt.
                .copy("Resources/bridge-protocol-vectors.json"),
                .copy("Resources/bridge-protocol-vectors.origin.txt"),
            ]
        ),
    ]
)
