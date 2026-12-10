// swift-tools-version: 5.9
// SPDX-License-Identifier: GPL-3.0-or-later
import PackageDescription

// The app's interface language (ESPCarKit addition): English or Simplified Chinese, chosen in Setup or in the
// iPadOS Settings app, and the `L("English", "中文")` function every user-visible string goes through
// (docs/IOS_ARCHITECTURE.md §9c). Foundation only, so it builds and is tested on Linux
// (`scripts/test-ios.sh --package AppLocalization`).
let package = Package(
    name: "AppLocalization",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "AppLocalization", targets: ["AppLocalization"])],
    targets: [
        .target(name: "AppLocalization"),
        .testTarget(name: "AppLocalizationTests", dependencies: ["AppLocalization"]),
    ]
)
