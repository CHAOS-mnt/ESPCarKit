// swift-tools-version: 5.9
// SPDX-License-Identifier: GPL-3.0-or-later
import PackageDescription

// Pure Swift (Foundation + Dispatch, plus the platform-neutral TDSCarKitCore for iAP2 message/parameter
// encoding) so that everything builds and is unit-tested on Linux:
// transport abstraction, iAP2 link layer, control-session framing and the wireless CarPlay
// bootstrap session.
let package = Package(
    name: "WirelessCarPlay",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "WirelessCarPlay", targets: ["WirelessCarPlay"])],
    dependencies: [.package(path: "../TDSCarKit")],
    targets: [
        .target(name: "WirelessCarPlay", dependencies: [.product(name: "TDSCarKitCore", package: "TDSCarKit")]),
        .testTarget(name: "WirelessCarPlayTests", dependencies: ["WirelessCarPlay"])
    ]
)
