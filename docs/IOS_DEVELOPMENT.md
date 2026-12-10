# iOS 开发：SwiftPM + xtool（无 Xcode）

本文说明如何在 Linux / WSL 里交叉编译、签名并安装本 App，不使用 Xcode。App 基于 TDS Car Kit
（`thomasdye12/tds-car-kit` @ `d383a1b3b89b6af61a4f4ef7a9bce60a77a05055`）的源码，工程由 Xcode 改成 SwiftPM + xtool。

## 前置条件

- 工具链：swiftly 的 Swift 6.4.1、xtool 1.24.0、从 Xcode 提取的 Darwin SDK（当前 iPhoneOS 27.1）、usbmuxd
  （WSL 中经 Windows 上的 Apple Mobile Device Service 中转：WSL 需开启镜像网络模式（mirrored networking），否则 WSL 里的
  127.0.0.1 访问不到 Windows 上的服务；脚本用 `USBMUXD_SOCKET_ADDRESS`，默认 `127.0.0.1:27015`，见 `scripts/env.sh`）、
  `xtool auth login`（免费 Apple ID 即可）。xtool 的安装与用法见其官方仓库 <https://github.com/xtool-org/xtool>，这里不重复。
- 脚本还用到：`python3`（构建时写版本号、重新生成图标）、`git`（构建时取构建号和提交号；没有也能构建，见「版本号」）、
  `zip` / `unzip`、`llvm-objdump`（随 Swift 工具链）、`awk`、`timeout`，
  以及 libimobiledevice 的 `idevice_id`、`ideviceinfo`、`idevicesyslog`。

所有命令在 WSL 里的仓库根目录下执行；脚本自己会在需要时加载 swiftly 环境并设置 `USBMUXD_SOCKET_ADDRESS`。从 Windows 调用：

```bash
wsl.exe -d <distro> -u <user> -e bash -lc 'cd <仓库路径> && scripts/build-ios.sh' 2>&1 | tr -d '\0'
```

## 目录结构

```text
ios/
  Package.swift               App 包（xtool 读取）：唯一的 library product "ESPCarKit" = target CarPlayApp
  xtool.yml                   bundleID / infoPath / iconPath / resources
  Info.plist                  局部 Info.plist，由 xtool 合并到它自己生成的键之上
  AppIcon.png                 1024×1024 不透明图标（scripts/make-icon.py 生成）
  Resources/
    en.lproj/InfoPlist.strings  zh-Hans.lproj/InfoPlist.strings   权限提示文字（两种界面语言）
  Sources/CarPlayApp/         App 源码（UIKit）：上游 App/*.swift（见“上游文件修改清单”）+ 本项目新增文件
  Packages/                   各包都能在 Linux 上编译和测试（Apple 专有代码用 #if 隔离）
    TDSCarKit/                上游协议库：CTDSCarKitCrypto、TDSCarKitCore（iAP2、RTSP、AnnexB、配对、音视频流、
                              Vendor/BigInt），Tests/、ThirdParty/BigInt-LICENSE.md
    ESPBridge/                ESP32 桥接协议 v1 客户端（编解码 + sans-IO 引擎）
    WirelessCarPlay/          AccessoryTransport 抽象、iAP2 链路层、无线 CarPlay 引导会话
    DeviceModel/              界面背后的纯逻辑：iPhone 列表与设备卡片状态（`PhoneStore`、`DeviceCardLogic`）、ESP32 详情页逻辑（`BridgeDetailLogic`）、
                              桥链路与自动连接策略（`BridgeLinkPolicy`、`BridgeAutoConnectPolicy`）、画质设置与拒绝提示（`PictureSettings`、`PictureRefusal`）、
                              全屏统计与菜单按钮位置（`SessionStatistics`、`BandwidthHistory`、`MenuButtonPlacement`）、`ActivityTimeline`
    AppLocalization/          界面语言（English / 简体中文）与 `L()`
  xtool/                      构建产物（gitignore）：ESPCarKit.ipa、.xtool-tmp/
  .bsp/                       xtool 自动生成的 IDE build-server 描述（gitignore）
scripts/
  env.sh  test-ios.sh  build-ios.sh  deploy-ios.sh  log-ios.sh  make-icon.py
```

### 为什么 App 和各包分开

- App target 依赖 UIKit，在 Linux 上无法编译；而 `swift build` / `swift test` 会编译包内所有 target，
  SwiftPM 又不能按平台启用 target。
- `Package.swift` 在宿主（Linux）上求值，xtool 交叉编译时宿主也是 Linux，所以在 manifest 里写 `#if os(Linux)`
  会把 iOS 构建里的 App 一起去掉。

因此 `ios/` 只面向 iOS；`ios/Packages/*` 是各自独立的 SwiftPM 包，在 Linux 和 iOS 上都能编译。
`ios/Packages/TDSCarKit/Package.swift` 与上游的 `Package.swift` 逐字节相同。

上游 Xcode 工程把 `App/*.swift`、协议库源码和 C 文件编进同一个 App target（同一模块），经 `TDSCarKit-Bridging-Header.h`
引入 C 头。拆成 SwiftPM 模块后，用到协议库符号的 App 文件加了 `import TDSCarKitCore`，不再需要桥接头；
App 用到而原来是 `internal` 的协议库符号（`PairVerify.derive`）改成了 `public`。

## 脚本

| 脚本 | 作用 |
|---|---|
| `scripts/env.sh` | 被其他脚本 source。swift 不在 PATH 时加载 swiftly；xtool 不在 PATH 时加入 `~/.local/bin`；定义仓库路径、产物路径 `ios/xtool/ESPCarKit.ipa`、`IDENTITY_DIR`（默认 `.local/Identity`）、`DEVICE_UDID`。`DEVICE_UDID` 没有默认值：环境变量优先，否则读 `.local/device.env`（已 gitignore，内容 `DEVICE_UDID=<iPad UDID，取自 xtool devices --usb>`）。只有 `deploy-ios.sh` 与 `log-ios.sh` 要求设置，未设置时报错并提示创建该文件；`build-ios.sh` / `test-ios.sh` 不需要设备。只影响脚本自身进程。 |
| `scripts/test-ios.sh [--package <目录名>] [swift test 参数]` | 对 `ios/Packages/` 下每个带 `Tests` 目录的包依次运行 `swift test`（Linux）；`--package ESPBridge` 只测一个包，其余参数传给每个 `swift test`。全部运行完后，任一包失败则以非 0 退出。 |
| `scripts/build-ios.sh [debug\|release]` | 先删旧 .ipa，再 `xtool dev build --ipa --configuration <cfg>`，产出未签名的 `ios/xtool/ESPCarKit.ipa`；检查可执行文件盖的 SDK 版本（见下节）；把构建号和提交号写进 .ipa 里的 `Info.plist`（见「版本号」）；如 `IDENTITY_DIR` 里三个身份文件齐全，把它们加进 .ipa 的 `ESPCarKit.app/Identity/`。默认 debug。 |
| `scripts/deploy-ios.sh [debug\|release]` | 检查 `xtool auth status` 与设备可见性 → iPad-only 保护（`ideviceinfo` 的 `DeviceClass` 不是 `iPad` 就报错退出，除非 `ALLOW_NON_IPAD=1`）→ `build-ios.sh` → `xtool install --usb --udid $DEVICE_UDID`（签名 + 安装）→ 向设备查询实际 Bundle ID 并 `xtool launch`。`SKIP_BUILD=1` 复用现有 .ipa，`NO_LAUNCH=1` 只安装，`INSTALL_TIMEOUT` 默认 600 秒。脚本从不登录 Apple ID。 |
| `scripts/log-ios.sh [--tag] [秒数]` | `idevicesyslog -u $DEVICE_UDID`：默认显示 `ESPCarKit` 进程（含系统框架日志）和 `ReportCrash` 的全部行；`--tag` 只显示 App 自己的 `ESPCK` 行；给秒数则到时停止。 |
| `scripts/make-icon.py` | 用 Python 标准库重新生成 `ios/AppIcon.png`（只在改图标时运行）。 |

**性能提示**：debug 构建（`-Onone`）迭代快，但串流和 SRP 配对（BigInt 3072 位模幂）明显更慢；测试串流时用
`scripts/deploy-ios.sh release`。

## SDK 版本盖章（LC_BUILD_VERSION）

iOS 按二进制链接时的 SDK 版本（Mach-O `LC_BUILD_VERSION` 的 `sdk` 字段）决定 linked-on-or-after 行为，其中包括
是否给 App iOS 26 的新设计（Liquid Glass、新的 iPad 页签栏）。Linux 上 SwiftBuild 让 clang 驱动链接，只传 `--sysroot <iPhoneOS27.1.sdk>`
（不是 `-isysroot`），clang 的 Darwin 驱动只从 `-isysroot` 读 `SDKSettings.json`，读不到就把 SDK 版本当作部署目标，
于是给 ld64.lld 传 `-platform_version ios 16.4.0 16.4.0`，App 在 iPadOS 26 上也按旧版外观运行。

`ios/Package.swift` 的 `CarPlayApp` target 因此带有
`linkerSettings: [.unsafeFlags(["-Xlinker", "-platform_version", "-Xlinker", "ios", "-Xlinker", "16.4", "-Xlinker", "27.1"])]`。
SwiftPM 把它带到 xtool 生成的可执行 target 的链接行里，排在驱动自己的 `-platform_version` 之后；ld64.lld 对同一平台取最后一个。
结果是 `LC_BUILD_VERSION` 为 `platform ios`、`sdk 27.1`、`minos 16.4`。

第一个数字必须等于 `platforms` 里的部署目标，第二个等于 Darwin SDK 的 `SDKSettings.json` 版本——换 SDK 时一起改。
`scripts/build-ios.sh` 每次构建后从 .ipa 取出可执行文件读 `sdk`：

- 小于 26：报错并**删除 .ipa**（读不出盖章同样）。免得 `SKIP_BUILD=1 scripts/deploy-ios.sh` 装上未通过检查的包。
- 与 `SDKSettings.json` 的版本不一致：警告。
- 通过时打印 `SDK stamp: 27.1 (Darwin SDK 27.1)`。

构建前先检查 `llvm-objdump` 在 PATH 上，没有则报错退出，不白跑构建。

**副作用**：所有 linked-on-or-after 行为都按 iOS 26/27 SDK 生效，不只是外观，例如 iPadOS 26 可调整窗口大小的 App
可能忽略 `supportedInterfaceOrientations`（本 App 全屏不锁定方向，见 `IOS_ARCHITECTURE.md`），各框架也可能按新 SDK 改变默认行为。
换 SDK 或改盖章后应在真机上完整跑一遍会话。

## 版本号

每个 .ipa 带三个值，App 显示为 `0.1.1 (57, abc1234)`（`版本 (构建号, 提交号)`）：

| 产物 `ESPCarKit.app/Info.plist` 的键 | 内容 | 来源 |
|---|---|---|
| `CFBundleShortVersionString` | 对外版本号，如 `0.1.1` | `ios/Info.plist`，唯一来源，发版时手动改 |
| `CFBundleVersion` | 构建号：构建所用仓库的提交数（`git rev-list --count HEAD`） | `scripts/build-ios.sh` 写入；`ios/Info.plist` 里只是占位值 `0` |
| `ESPCarKitCommit` | 短提交号（至少 7 位），如 `abc1234` | `scripts/build-ios.sh` 写入 |

- `scripts/build-ios.sh` 在构建前读取 git 信息，xtool 打包并通过 SDK 盖章检查后，从 .ipa 取出 `Info.plist`，用 `python3` 的 `plistlib`
  改写这两个键，再与身份文件（如有）一起用一次 `zip` 更新回 .ipa；结束时打印 `Version: 0.1.1 (57, abc1234)`。改写失败时删除 .ipa 并报错。
  签名在之后的 `xtool install` 里进行，签名覆盖改写后的 `Info.plist`。
- `-dirty`（如 `abc1234-dirty`）：构建时已跟踪的文件与 `HEAD` 不同（含已暂存未提交的改动），产物不完全对应该提交。未跟踪的文件不算。
  判断用 `git --no-optional-locks status --porcelain --untracked-files=no`，构建不会改写 git 索引。
- `unknown`：不在 git 仓库里构建（例如从源码压缩包构建，或没有 `git`）。这时 `CFBundleVersion` 保持占位值 `0`，构建照常完成。
  只认仓库根目录本身是 git 工作区的情况；源码包解压进别的 git 仓库时不取那个仓库的提交。
- 构建号是构建所用仓库的提交数，只在同一份历史内可比，沿同一条历史前进时递增；历史不同的仓库会得到不同的数字，浅克隆的数字偏小。
  要确定产物对应的源码，以提交号为准（提交号指构建所用仓库的提交），构建号只用于比较同一来源的两个构建谁新。
  浅克隆或读不到提交号（如 `safe.directory` 拒绝访问）时，`build-ios.sh` 向 stderr 打一行警告，构建不失败。
- App 内：Setup 页最下面的「About」区（Version 一行）、导出日志的第一行、启动时诊断日志的第一行（`IOS_ARCHITECTURE.md` §9、§9a）。
  显示字符串由 `DeviceModel/AppVersion.swift` 生成（缺构建号或提交号时省略那一项；缺版本号时写 `unknown`），App 层
  `BundleVersion.swift` 从 `Bundle.main.infoDictionary` 取值。

## 签名与安装

- 签名用已有的 `xtool auth` 会话（免费 Apple ID）；会话失效时需自行执行 `xtool auth login`。
- `xtool install` 自己完成 Provisioning（注册设备和 App ID、获取 profile）+ Signing + 安装，所以 `build-ios.sh`
  产出的未签名 .ipa 可以直接交给它。`xtool dev run` 也能一步完成，但不能在签名前往包里加身份文件，它也写不进构建号和提交号，
  App 会显示 `0.1.1 (0)`，所以部署脚本用 `build-ios.sh` + `xtool install`。
- 免费账号：设备上的 Bundle ID 被改成 `XTL-<TeamID>.io.github.chaos-mnt.espcarkit`；profile 7 天过期，
  过期后重新运行 `scripts/deploy-ios.sh` 即可；Apple 对免费账号另有“每台设备最多 3 个侧载 App、每 7 天最多 10 个新 App ID”
  的限制；拿不到私有 Entitlements。
- 本项目**不使用任何 Entitlements**。上游 `App/TDSCarKit.entitlements` 只有 `com.apple.developer.networking.wifi-info`，
  只服务上游的 Wi-Fi 名称检测（`TDSWiFiNameDetection`、`NEHotspotNetwork.fetchCurrent`、定位权限）。本项目已删除这段代码、
  该 Info.plist 键和 `NSLocationWhenInUseUsageDescription`，Wi-Fi 名称一律手动输入。
- 安装停在 `[Installing] 100%`：App 在前台，系统暂存更新。在 iPad 上把 App 划掉再重试；`deploy-ios.sh` 对安装设了超时并会提示。
- `xtool launch` 在 iPadOS 26 上报 `DebugserverClient.Error.unknown`（远程启动不可用，设备锁屏时也会这样）：安装已成功，
  `deploy-ios.sh` 只打印提示并以 0 退出。直接在 iPad 主屏幕点图标启动，再用 `scripts/log-ios.sh` 看日志。
  若首次启动被拒，检查 设置 > 通用 > VPN 与设备管理 里是否信任了该开发者证书，以及 设置 > 隐私与安全性 > 开发者模式是否开启。

## 入口与 Info.plist

- 入口沿用上游：`AppDelegate.swift` 里 `@main final class AppDelegate`（UIKit，非 SwiftUI）和同文件的 `SceneDelegate`。
  `@main` 位于 library target `CarPlayApp` 中；xtool 生成 `ios/xtool/.xtool-tmp/Package.swift`，其中可执行 target
  `ESPCarKit-App` 依赖 library product `ESPCarKit`，`main` 符号从库里链接进来。
- 上游 Info.plist 用 Xcode 变量 `$(PRODUCT_MODULE_NAME).SceneDelegate`。SwiftPM 的模块名就是 target 名，所以写成
  `CarPlayApp.SceneDelegate`。
- `ios/Info.plist` 是局部文件，xtool 把它合并到自动生成的键上。xtool 自动生成：`CFBundleExecutable`（= product 名 `ESPCarKit`）、
  `CFBundleIdentifier`（xtool.yml）、`CFBundleName`、`CFBundlePackageType`、`CFBundleSupportedPlatforms`、`LSRequiresIPhoneOS`、
  `MinimumOSVersion`（取自 `Package.swift` 的 `.iOS("16.4")`）、`UIDeviceFamily [1,2]`、`UIRequiredDeviceCapabilities [arm64]`、
  `CFBundleIconFile`，以及 `UISupportedInterfaceOrientations~ipad`（四个方向）等。
- 相对上游 `App/Info.plist` 的变化：去掉 `$(EXECUTABLE_NAME)` 等由 xtool 生成的键；`CFBundleDisplayName` 改为 `ESPCarKit`；
  Scene Delegate 类名如上；新增 `CFBundleLocalizations`（`en`、`zh-Hans`）、`UIFileSharingEnabled` 和
  `LSSupportsOpeningDocumentsInPlace`（Documents 目录出现在“文件”App 的“我的 iPad > ESPCarKit”下，也可用 USB 文件共享）；
  删除 `TDSWiFiNameDetection` 和 `NSLocationWhenInUseUsageDescription`；`NSBonjourServices` 去掉 `_tds-carkit._tcp`、
  `_carplay-ctrl._tcp`，只剩 `_airplay._tcp`；`NSBluetoothAlwaysUsageDescription` 改为只说连接 ESP32 桥接器（经蓝牙）。
  其余（`NSLocalNetworkUsageDescription`、`NSMicrophoneUsageDescription`、方向、Scene manifest、
  `UIApplicationSupportsIndirectInputEvents`）沿用上游。版本号改为本项目自己的：`CFBundleShortVersionString` 现为 `0.1.1`，
  `CFBundleVersion` 是占位值 `0`（见「版本号」；上游为 0.1 / 1）。
- 权限提示按界面语言本地化：`xtool.yml` 的 `resources` 把 `ios/Resources/en.lproj`、`ios/Resources/zh-Hans.lproj`
  （各含 `InfoPlist.strings`，三条权限文字）复制到 `ESPCarKit.app/` 根目录；英文文字与 `ios/Info.plist` 一致。
- 部署目标沿用上游 iOS 16.4。

## 资源与图标

- 上游在该 commit 没有 Asset Catalog，也没有任何 `UIImage(named:)` / `UIColor(named:)`；界面只用 SF Symbols 和系统颜色，
  没有需要替换的资源。
- 上游也没有 App 图标。`ios/AppIcon.png` 由 `scripts/make-icon.py` 生成（1024×1024、RGB 不透明，iOS 不接受透明图标），
  通过 `xtool.yml` 的 `iconPath` 打包（SwiftPM 在 Linux 上不能编译 Asset Catalog）。

## 配件身份文件

App 需要 `certificate.p7b`、`leaf.cer`、`private.x963` 三个文件；缺失时界面照常，接收端不能启动
（“Local identity missing or invalid”）。这些文件不属于本仓库，也不受其许可证覆盖，由用户自备。查找顺序
（`ios/Sources/CarPlayApp/IdentityFiles.swift`）：

1. **`Documents/Identity/`**：三个文件都在才使用。App 启动时会创建空的该目录，并标记为不参与备份（`isExcludedFromBackup`），
   方便在“文件”App 或 USB 文件共享里放入文件，无需重新构建。身份未加载时，App 每次回到前台会重新尝试读取。
   注意 `UIFileSharingEnabled` 开着，这些文件对任何已信任的电脑都可见、可导出，排除备份并不能防这一点。
2. **包内 `Identity/`**（上游位置）：`scripts/build-ios.sh` 发现 `.local/Identity/`（或 `IDENTITY_DIR`）里三个文件齐全时，
   把它们直接追加进 `ios/xtool/ESPCarKit.ipa` 的 `ESPCarKit.app/Identity/`（临时目录在 `.build/ios-scripts/`，用完即删）；
   只有部分文件时报错退出；一个都没有时跳过。随后 `xtool install` 签名时会把它们一起签进包里。
   `.local/`、`.build/`、`ios/xtool/` 以及 `*.p7b`、`*.cer`、`*.x963`、`*.ipa` 都已 gitignore。带身份文件的 .ipa 不要外传。

日志只记录来源（`Documents/Identity` / `app bundle Identity`），不记录内容。不用 `xtool.yml` 的 `resources` 打包身份文件：
`resources` 里列出的路径不存在时 xtool 直接构建失败，而身份文件是可选的。

## 日志

- 上游 `ReceiverViewController.log(_:)` 把活动日志写进 Activity 页并 `NSLog("[TDSCarKit] %@")`；所有组件的 `onLog` 都汇到这里。
- 本项目的 `ReceiverViewController.log(_:module:)` 调 `DiagnosticLog.shared.append(module, message)`：`DiagnosticLog` 是 Activity 页的数据源，
  并经 `DeviceLog.write`（`DeviceLog.swift`）写设备日志：`os.Logger(subsystem: "io.github.chaos-mnt.espcarkit", category: "app")`
  的 `notice` 级别，内容 `public`，行首固定标签 `ESPCK`，形如 `[APP] …`。只有以 `ESP32: ` 开头的行（桥接传输层）经 `DeviceLog.note` 转给 `DiagnosticLog`。
- 查看：`scripts/log-ios.sh`（进程 `ESPCarKit` + `ReportCrash`）或 `scripts/log-ios.sh --tag`（只看 `ESPCK` 行）。

## Linux 测试

`scripts/test-ios.sh` 对 `ios/Packages/` 下 TDSCarKit、ESPBridge、WirelessCarPlay、DeviceModel、AppLocalization
各包运行 `swift test`（各包的测试 target 见其 `Package.swift`）。App target（`ios/Sources/CarPlayApp`）没有 Linux 测试。

TDSCarKit 的编译期隔离：依赖 CryptoKit / Security / CommonCrypto 的源码和测试用 `#if canImport(...)` 包起来，
C 文件用 `#ifdef __APPLE__` 包起来（Linux 上编译成空翻译单元）。iOS 构建不受影响（这些条件在 iOS 上恒为真）。
Linux 上被编译掉的测试（没有 macOS 环境，它们只在 iOS 构建里编译，本仓库不运行）：

| 测试文件 | Linux 编译掉的测试 |
|---|---|
| `AudioStreamTests` | `testAudioDecryptsAndAllowsReorderingButRejectsReplay`、`testBadTagDoesNotAdvanceReplayWindow`、`testMicrophoneUplinkUsesInputKeyAndUniqueCounters`（以及另一个测试末尾的 `MicrophonePacketizer` 两行） |
| `PairSetupTests` | SRP 与 PairSetup 的 5 个测试（只保留 `testParserPreservesCiphertextAtPairVerifyBoundary`） |
| `PairingTests` | `ControlCipher` / `PairVerify` 的 4 个测试（只保留 `testTLVFragmentationAndAmbiguity`） |
| `ProtocolTests` | `testLocalIdentityMatchesCertificateAndSigns`、`testAESCTRKnownNISTVector`、`testMFiSAPResponseCanBeVerifiedByController` |
| `ScreenStreamTests` | `testFragmentedEncryptedVideoAndConfiguration`、`testRejectsOversizedFrameAndTruncatedAVC` |

其中两个依赖身份文件的测试（读 `ios/Packages/TDSCarKit/.local/Identity`）在上游也会在缺文件时 `XCTSkip`。

## 上游文件修改清单

来源均为 `thomasdye12/tds-car-kit` @ `d383a1b3b89b6af61a4f4ef7a9bce60a77a05055`（GPL-3.0）。注释里以 `ESPCarKit:` 标出改动。
被删除的上游文件、以及上游其余文件，仍可在该 commit 获得。

**协议库 `ios/Packages/TDSCarKit/`**

| 文件 | 修改 | 原因 |
|---|---|---|
| `Package.swift`、`Sources/CTDSCarKitCrypto/include/TDSCarKitCrypto.h`、`Sources/TDSCarKitCore/{AccessoryMessages,AnnexB,Binary,IAP2}.swift`、`Vendor/BigInt/*`、`Tests/.../AccessoryMessagesTests.swift`、`SRPFixture.swift` | 无（逐字节相同） | — |
| `Sources/CTDSCarKitCrypto/TDSCarKitCrypto.c` | 实现包在 `#ifdef __APPLE__` 里 | CommonCrypto 只在 Apple 平台；Linux 测试构建 |
| `Sources/TDSCarKitCore/AccessoryIdentity.swift` | 整个文件 `#if canImport(Security)` | Security.framework 仅 Apple |
| `Sources/TDSCarKitCore/MFiSAP.swift`、`PairSetup.swift` | 整个文件 `#if canImport(CryptoKit) && canImport(Security)` | CryptoKit、Security、C AES-CTR |
| `Sources/TDSCarKitCore/AudioStream.swift` | `import CryptoKit` 与 `AudioStream`、`MicrophonePacketizer` 包在 `#if canImport(CryptoKit)`；`PCMFormat`、`ReceiverAudioFormat` 保留 | 让纯格式表在 Linux 可测 |
| `Sources/TDSCarKitCore/Pairing.swift` | `import CryptoKit` 与 `ControlCipher`、`PairVerify` 包在 `#if canImport(CryptoKit)`，`TLV8` 保留；`PairVerify.derive` 由 `internal` 改为 `public` | Linux 可测 `TLV8`；App（`CarPlayMediaSession.swift`）现在在另一个模块 |
| `Sources/TDSCarKitCore/ScreenStream.swift` | 整个文件 `#if canImport(CryptoKit)`；VideoConfig 记录改由 `VideoConfigRecord`（`ScreenCodec.swift`）解析，支持 H.265（hvcC）；新增 `onCodec` 回调；avcC 解析原样移到 `VideoConfigRecord.avcAnnexB` | CryptoKit 仅 Apple；H.265 选项 |
| `Sources/TDSCarKitCore/RTSP.swift` | OPTIONS 的 `Public:` 头加入 `FLUSH` | 手机在音频重启时发 FLUSH，上游回答 501 |
| `Tests/.../AudioStreamTests.swift`、`PairSetupTests.swift`、`PairingTests.swift`、`ProtocolTests.swift`、`ScreenStreamTests.swift` | `import CryptoKit` / `import Security` 及依赖它们的测试方法包在 `#if` 里（见上表） | Linux 测试 |
| `Tests/.../ProtocolTests.swift` | 2026-12-08 删除 `testBLEFramePartialAndOversize`、`testOPACKIdentificationEncoding` | 被测文件已删除（见下） |
| `Sources/TDSCarKitCore/BLEFrame.swift`、`OPACK.swift` | removed 2026-12-08: not used by this project; see upstream commit | 只有已删除的 `BLEBootstrap` 使用 |
| `Sources/TDSCarKitCore/ScreenCodec.swift`、`Tests/.../ScreenCodecTests.swift` | 本项目新增；其中 `VideoConfigRecord.avcAnnexB` 是从上游 `ScreenStream.swift` 原样移入的代码 | H.264 / H.265 NAL 类型与 VideoConfig 记录解析（纯 Swift，Linux 可测） |

**App `ios/Sources/CarPlayApp/`**

| 文件 | 修改 | 原因 |
|---|---|---|
| `AirPlayCredentials.swift` | 加 `import TDSCarKitCore`；新增 `publicKeyHex`（Ed25519 公钥十六进制） | 独立模块；Bonjour TXT `pk` 与 iAP2 StartSession |
| `CarPlayInfo.swift` | `maxFPS` 取自 Setup（默认 60，原为常量 30）（2026-12-10）；Setup 选了 H.265（默认）且本机能硬件解码 HEVC 时 `/info` 带 `hevcInfo` | 画质选项 |
| `AppDelegate.swift` | 启动时先在诊断日志记一行 App 版本（2026-12-10），再 `AppLanguageSettings.applyAtLaunch()`；根控制器直接是 `ReceiverViewController`（不再套导航控制器） | 诊断；界面语言；自带页签栏 |
| `CarPlayAudio.swift` | 加 `import TDSCarKitCore`；数据报进入接收端活动监视（`PeerActivityClock`）与带宽统计；“Audio health” 日志按流加标签；删除 `onPCM`（2026-12-08，仅浏览器显示用） | 掉线检测、统计、诊断 |
| `CarPlayMediaSession.swift` | 加 `import TDSCarKitCore`；H.265 协商（SETUP `enabledFeatures` 含 `hevc`）、每条 VideoConfig 的编码回调；事件通道（加密 TCP）上收发 `POST /command`（`CarPlayCommand`，如 `requestUI`、`forceKeyFrame`）、事件通道连接 / 关闭回调；活动监视与带宽计数；事件 socket 低延迟选项；stream type 130 记录日志后跳过（上游抛错并断开连接）；事件输出队列满时丢弃触控报告；“Audio health” 日志按流加标签；删除 `onPCM` 及不再需要的 `import AVFoundation`（2026-12-08） | 画质选项、保活与掉线检测、诊断 |
| `MediaSockets.swift` | TCP 监听器可选低延迟 socket 选项（`TCP_NODELAY`、`SO_NET_SERVICE_TYPE`、keepalive）；`canSend` 检查；关闭回调至多触发一次；新增 `MediaByteCounters`、`PeerActivityClock`（`os_unfair_lock`）；事件 socket 设 `IP_TOS 0xC0`；`MediaTiming.onPeerDatagram`（计时包计入活动监视）；`MediaTCPConnection.outputLimit`（输出队列上限） | 事件通道延迟与掉线检测；带宽统计 |
| `H264Surface.swift` | 同时支持 H.264 与 H.265（按编码解析参数集）；等 IDR 时丢帧、限频请求关键帧并带诊断计数；会话结束后遮罩最后一帧；触摸按协商的画面尺寸缩放，新会话时丢弃旧触摸 | H.265 选项、视频健壮性 |
| `NativeReceiver.swift` | 删除 `_tds-carkit._tcp` 的 `NetService` 发布（`discoveryService`）、`start(...advertise:)` 参数、`onPCM` 与不再需要的 `import AVFoundation`（2026-12-08）；`_airplay._tcp` 广播与 AirPlay 凭据不变。新增：视频积压上限（取代 3 槽信号量，不再静默丢帧）、H.265 IRAP / 参数集处理、关键帧等待与 `requestUI` / `forceKeyFrame`、控制连接 TCP keepalive、活动监视（手机消失检测）、FLUSH 应答 200、`disableBluetooth` 命令回调、带宽与会话诊断、按“最近送出视频的会话”路由命令与触摸、`PictureRefusal` 所需的会话事实 | 画质选项、手机消失检测、诊断（见 `IOS_ARCHITECTURE.md`） |
| `ReceiverConfiguration.swift` | 加 `import AppLocalization`；删除 `discoveryType`、`wifiChannel`（2026-12-08）；新增 `maxFPS`、`requestHEVC`；默认名称由 “TDS Car Kit” 改为 “ESPCarKit”（2026-12-10）；`rightHandDrive` 默认改为 false（左舵）（2026-12-10）；`validate()` 去掉两个参数、始终要求本机 IPv4 与 Wi-Fi 名称；错误信息中英文（本机地址错误文案改为 “Enter a valid IPv4 address for this device.”）；`description` / 反射屏蔽 Wi-Fi 密码 | 单一 iPad 接收模式；界面语言；不泄露密码 |
| `ReceiverViewController.swift` | 加 `import TDSCarKitCore`；`loadIdentity()` 改用 `IdentityFiles.locate()`（先 Documents 后包内），成功日志附来源，失败提示改为提及 Documents/Identity；`foregrounded()` 在身份未加载时重试；`log(_:module:)` 里的 `NSLog("[TDSCarKit] %@")` 改为 `DiagnosticLog.shared.append(module, message)`（Activity 页数据源，并经 `DeviceLog.write` 以标签 `ESPCK` 写设备日志）。2026-12-08 起只保留接收模式（删除同设备 / 发送到 iPad 模式）：删除模式切换、角色卡片、接收端选择器、`--test-local-transport`、浏览器显示的开关 / 链接与全部 `LocalWebDisplay` 调用、“Bluetooth setup (experimental)” 开关、Wi-Fi 名称检测（`NEHotspotNetwork` / `CLLocationManager`）、隐藏的信道字段、欢迎页按钮与首启弹出。其后大幅重做：Display 页换成 `DevicesViewController`（ESP32 卡片 + iPhone 卡片，Connect / Cancel 调用 `connect(_:)` / `stop()`），底部页签条换成作为子控制器的 `UITabBarController`（Display / Setup / Activity），第一帧入队后进入 `FullscreenSessionViewController`；新增画质选项（Setup 的 “Picture” 组）、Fit to Window（含快速重配）、iPhone 拒绝画面的提示、统计采样、界面语言切换；在 iPhone 上 Adaptive 的画面区域取安全区（2026-12-11）。视频、触控、音频、前后台处理的主体逻辑保留。细节见 `IOS_ARCHITECTURE.md` §9a–§9c | 同模块问题；运行时放入身份文件；稳定的 syslog 标签；产品界面 |
| `BLEBootstrap.swift`、`SameDeviceProbe.swift`、`CarPlayControlBrowser.swift`、`LocalWebDisplay.swift`、`WelcomeViewController.swift` | removed 2026-12-08: not used by this project; see upstream commit | 实验性蓝牙引导、iPhone 同机 / 发送到 iPad 模式、浏览器显示、欢迎页，iPad 产品路径都不用 |
| `DirectAccessoryTransport.m`、`DirectAccessoryTransport.h`（曾在 `ios/Sources/LegacyAccessoryTransport/`） | removed 2026-12-08: not used by this project; see upstream commit | 私有 CoreAccessories API，只被 `SameDeviceProbe` 使用 |

**未带入**：`App/TDSCarKit-Bridging-Header.h`（改用模块 import）、`App/TDSCarKit.entitlements`（不用 Entitlements）、
`App/Info.plist`（改写为 `ios/Info.plist`，见上文）、`TDSCarKit.xcodeproj`、`Tools/`（Xcode / macOS 脚本）、`docs/screenshots/`，以及上游根目录的 `README.md`、`.gitignore`、`THIRD_PARTY_NOTICES.txt`（后者已全文收录在 `THIRD_PARTY_NOTICES.md`）。

**本项目新增**：`ios/Package.swift`、`ios/xtool.yml`、`ios/Info.plist`、`ios/AppIcon.png`、`ios/Resources/`、`scripts/*`、
`ios/Packages/{ESPBridge,WirelessCarPlay,DeviceModel,AppLocalization}`，以及 `ios/Sources/CarPlayApp/` 里上游没有的文件
（`ActivityViewController`、`AddPhoneFlow`、`AppLanguageSettings`、`BLEBridgeCarrier`、`BridgeDebugComponents`、
`BridgeDebugDetailViewControllers`、`BridgeDetailViewController`、`BridgeStatusPresentation`、`BundleVersion`、`CryptoKitAEAD`、
`CryptoKitKeyAgreement`、`DeviceCardView`、`DeviceLog`、`DevicesViewController`、`DiagnosticLog`、`ESP32BridgeSettings`、
`ESP32Transport`、`FloatingMenuButton`、`FullscreenSessionViewController`、`Glass`、`IdentityFiles`、`SetupViewController`、
`SparklineView`、`WirelessBridgeCoordinator`）。

## xtool 行为备注（xtool 1.24.0）

- `xtool dev build --ipa` 产出 `ios/xtool/<product>.ipa`（未签名）；`--configuration debug|release`。构建输出很安静，不显示编译警告。
- xtool 在 `ios/xtool/.xtool-tmp/` 生成一个包：可执行 target `<product>-App` 依赖根包的 library product，
  平台取根包 `platforms` 中的 iOS 版本，并加 `-rpath @executable_path/Frameworks`。
- 第一次构建会生成 `ios/.bsp/xtool.json`（IDE build server，已 gitignore；也可在 `xtool.yml` 设 `skipLSP: true` 关闭）。
- `xtool.yml` 的 `resources: [路径]`：把该路径（以最后一级名字）复制到 `.app` 根目录（例：`Resources/en.lproj` → `ESPCarKit.app/en.lproj/`）；
  路径不存在时打包失败（`NSCocoaErrorDomain Code=260`），且**旧的 .ipa 不会被删除**，所以 `build-ios.sh` 构建前先删旧 .ipa。
- `xtool install --usb --udid <UDID> <ipa>`：Provisioning + Signing + 安装，接受未签名 .ipa。
- `xtool launch --usb --udid <UDID> <bundle-id>`：先向设备查询 Bundle ID，查不到时报 `Could not find an installed app with bundle ID '...'`；
  `deploy-ios.sh` 用这一点确定实际 Bundle ID。
- `dev run`、`install`、`launch`、`uninstall` 都支持 `-u/--udid` 和 `--usb`；`xtool devices --usb --no-wait` 列出设备。
  有多台设备时务必传 `--udid`。
