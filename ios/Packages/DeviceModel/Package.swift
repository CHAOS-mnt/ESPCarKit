// swift-tools-version: 5.9
// SPDX-License-Identifier: GPL-3.0-or-later
import PackageDescription

// The UI-independent model behind the Display tab's device cards (ESPCarKit addition): the list of added
// iPhones (`PhoneStore`, persisted through a key-value storage protocol), the card states derived from a plain status
// snapshot (`DeviceCardLogic`) and the full-screen statistics helpers. Foundation only, so it builds and is tested on
// Linux (`scripts/test-ios.sh --package DeviceModel`); the UIKit views live in ios/Sources/CarPlayApp.
let package = Package(
    name: "DeviceModel",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "DeviceModel", targets: ["DeviceModel"])],
    dependencies: [.package(path: "../ESPBridge"), .package(path: "../AppLocalization")],
    targets: [
        .target(name: "DeviceModel", dependencies: [
            .product(name: "ESPBridge", package: "ESPBridge"),
            .product(name: "AppLocalization", package: "AppLocalization"),
        ]),
        .testTarget(name: "DeviceModelTests", dependencies: [
            "DeviceModel",
            .product(name: "AppLocalization", package: "AppLocalization"),
        ]),
    ]
)
