// swift-tools-version: 6.0

import PackageDescription

// App package consumed by xtool (`xtool dev build` / `xtool dev run` in this directory).
// It only builds for iOS: the app target imports UIKit.
// The protocol library lives in Packages/TDSCarKit so it can be built and tested on Linux
// (`swift test --package-path Packages/TDSCarKit`); see docs/IOS_DEVELOPMENT.md.
let package = Package(
    name: "ESPCarKit",
    platforms: [
        // Upstream TDS Car Kit's deployment target (IPHONEOS_DEPLOYMENT_TARGET in Tools/generate_project.py).
        .iOS("16.4"),
    ],
    products: [
        // An xtool project contains exactly one library product: the app. Its name becomes
        // the executable name (CFBundleExecutable) and the .app/.ipa file name.
        .library(name: "ESPCarKit", targets: ["CarPlayApp"]),
    ],
    dependencies: [
        .package(path: "Packages/TDSCarKit"),
        // ESP32 Bridge Protocol v1 client (codec + sans-IO engine), Linux-tested.
        .package(path: "Packages/ESPBridge"),
        // AccessoryTransport abstraction, iAP2 link layer, wireless CarPlay bootstrap, Linux-tested.
        .package(path: "Packages/WirelessCarPlay"),
        // Phone list and device-card states of the Display tab, Linux-tested.
        .package(path: "Packages/DeviceModel"),
        // Interface language (English / Simplified Chinese) and L(), Linux-tested.
        .package(path: "Packages/AppLocalization"),
    ],
    targets: [
        // Upstream App/*.swift (UIKit receiver, networking, playback; iPhone-only parts removed)
        // + ESPCarKit app-layer additions (ESP32 bridge settings / transport).
        .target(
            name: "CarPlayApp",
            dependencies: [
                .product(name: "TDSCarKitCore", package: "TDSCarKit"),
                .product(name: "ESPBridge", package: "ESPBridge"),
                .product(name: "WirelessCarPlay", package: "WirelessCarPlay"),
                .product(name: "DeviceModel", package: "DeviceModel"),
                .product(name: "AppLocalization", package: "AppLocalization"),
            ],
            // Upstream compiled with SWIFT_VERSION 5.0; Swift 6 strict concurrency is not adopted.
            swiftSettings: [.swiftLanguageMode(.v5)],
            // SDK version stamped into the app binary (LC_BUILD_VERSION `sdk`). iOS decides
            // "linked on or after" behaviour from it, including whether the app gets the iOS 26
            // design (Liquid Glass, the iPadOS tab bar). On Linux clang is given `--sysroot`, not
            // `-isysroot`, so it never reads the SDK's SDKSettings.json and passes
            // `-platform_version ios 16.4 16.4` to ld64.lld: the app looked like an iOS 16 app
            // even on iPadOS 26. ld64.lld keeps the last -platform_version per platform, so this
            // later flag wins. Keep the first number equal to `platforms` above and the second
            // equal to the Darwin SDK's SDKSettings.json "Version"; scripts/build-ios.sh checks
            // the stamp after every build. See docs/IOS_DEVELOPMENT.md.
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-platform_version",
                    "-Xlinker", "ios", "-Xlinker", "16.4", "-Xlinker", "27.1",
                ]),
            ]
        ),
        // Upstream App/DirectAccessoryTransport.{h,m} (private CoreAccessories API, iPhone companion only)
        // was removed 2026-12-08: this iPad receiver does not use it. See THIRD_PARTY_NOTICES.md.
    ]
)
