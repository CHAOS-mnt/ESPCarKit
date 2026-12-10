# IOS_ARCHITECTURE — iPad 侧实现架构

本文描述 `ESPCarKit` 当前代码的实际结构、启动时序、状态机、失败处理和调试入口。
所有行为陈述都以源码为准；没有源码依据或没有核实的写成「未确认」。**App 只经 Bluetooth LE 连接桥**。
已知缺口与未验证的假设见第 11 节。

## 1. 目的与范围

目标拓扑：

```text
iPhone ⇄ Bluetooth Classic RFCOMM ⇄ ESP32 ⇄ Bluetooth LE L2CAP（Bridge Protocol v1）⇄ iPad App   （iAP2 及以上全部在 iPad）
iPhone ⇄ Wi-Fi / IP（AirPlay / RTSP / 音视频）⇄ iPad App                                         （不经过 ESP32）
```

本文覆盖 iPad App（`ios/Sources/CarPlayApp/`）和 `ios/Packages/` 下的五个包。不覆盖：ESP32 固件和 Bridge Protocol 规范（在 ESP32 固件仓库 [ESPCarKit-bridge](https://github.com/CHAOS-mnt/ESPCarKit-bridge) 里，含 `docs/BRIDGE_PROTOCOL.md`）、
构建/部署流程。

相关文档（本文不重复其内容）：

- `docs/TDS_ARCHITECTURE.md`：上游 TDS Car Kit 的源码调查（模块、AirPlay/RTSP/媒体管线、平台依赖）。
- `docs/PROTOCOL_DIFF.md`：TDS 与 PlayPort 的协议差异、0x1D01 逐项参数、未确认的协议细节（§10）、需要真机验证的假设（§11）。
- `docs/SHOWCASE_NOTES.md`：以 Showcase 参考实现对照本 App（keepalive 等取值的来源）。
- `docs/IOS_DEVELOPMENT.md`：开发/构建/部署流程。

## 2. 模块地图

依赖方向（箭头 = 依赖于）：

```text
ios/Package.swift  ── target CarPlayApp（UIKit，仅 iOS；Swift 5 语言模式）
   │  ├──▶ TDSCarKitCore    （ios/Packages/TDSCarKit）
   │  ├──▶ ESPBridge        （ios/Packages/ESPBridge）──▶ AppLocalization
   │  ├──▶ WirelessCarPlay  （ios/Packages/WirelessCarPlay）──▶ TDSCarKitCore
   │  ├──▶ DeviceModel      （ios/Packages/DeviceModel）──▶ ESPBridge、AppLocalization
   │  └──▶ AppLocalization  （ios/Packages/AppLocalization，无依赖：界面语言与 `L()`，§9c）
```

`DeviceModel`：界面背后的纯逻辑——`PhoneStore` 手机列表、`DeviceCardLogic` 卡片状态推导、`BridgeDetailLogic`（ESP32 详情页与 Diagnostics 行）、
链路与自动连接策略 `BridgeLinkPolicy` / `BridgeAutoConnectPolicy`（§3b）、全屏统计（`AudioHealth`、`FrameRateMeter`、`BandwidthHistory`）、画质选项（`PictureSettings`、`PictureRefusal`）、
全屏菜单按钮位置（`MenuButtonPlacement`）和 Activity 页的日志时间线（`ActivityTimeline`）；Foundation only，Linux 测试；用到 ESPBridge 的类型（`BDAddr`、`BridgeUnsupportedReason`、`BridgeSignalStrength` 等）。界面见 §9a。

上游里 iPad 接收端用不到的部分（私有 CoreAccessories 传输、同机会话、iPhone 端模式、浏览器显示）不在本仓库（清单见 `IOS_DEVELOPMENT.md`「上游文件修改清单」）。

`ESPBridge` 与 `WirelessCarPlay` 互不依赖；把两者接起来的只有 App 层的 `ESP32Transport`（实现 `AccessoryTransport`，内部驱动 `BridgeClientEngine`）。

| 模块 | 拥有什么 | 不得依赖 |
|---|---|---|
| `TDSCarKitCore`（`ios/Packages/TDSCarKit`，上游） | iAP2 包/消息编解码（`IAP2.swift`、`AccessoryMessages.swift`）、RTSP、配对（`PairSetup`/`Pairing`）、`MFiSAP`、`AccessoryIdentity`、音频/屏幕流解析 | UIKit、Network.framework、ESP32 |
| `ESPBridge` | Bridge Protocol v1：帧编解码（`Frame.swift`）、消息（`Messages.swift`，含扫描命令 INQUIRY_START 0x2A / INQUIRY_CANCEL 0x2B 与事件 INQUIRY_RESULT 0x49 / INQUIRY_COMPLETE 0x4A）、HMAC-SHA256（`HMACSHA256.swift`，自带实现）、`BridgeClientEngine`（sans-IO；含扫描，§5.2a）、`BridgeOutboundQueue`（`OutboundQueue.swift`）、`ReconnectPolicy` / `BridgeSearchPacing` / `RfcommAutoConnectPolicy`（`Policies.swift`）、`BridgeFailureHint`、BLE 承载的纯部分（`BLEBearer.swift`：§14 常量、`BridgeBLEAdvertisedInfo` 特征值解析、`BridgeBLESelector` 选桥、配对候选 `BridgeBLEPairingCollector` / `BridgeBLEPairingCandidate` / `BridgeSignalStrength`）、配对（§5.1a：`X25519.swift`、`BridgePairing.swift`）、会话加密（§5.1b：`SessionEncryption.swift`、纯 Swift `ChaCha20Poly1305.swift`） | Network.framework、Dispatch 定时器、Security/CryptoKit、iAP2、`WirelessCarPlay`（只依赖 `AppLocalization`） |
| `WirelessCarPlay` | `AccessoryTransport` 协议 + `MockTransport`；`IAP2LinkEngine`（sans-IO 链路层）；`IAP2ControlChannel` / `IAP2ControlMessageFramer`；`WirelessMessages`；`WirelessCarPlaySession`；配置/状态类型；`SessionScheduler`；自动恢复 `BootstrapRecoveryPolicy`；Fit to Window 的 `FastRefitMachine`；日志限流 `LogRateLimiter` / `ChattyLogLines` | Network.framework、ESP32/`ESPBridge`、UIKit、任何具体 Transport。链路与会话只通过 `AccessoryTransport` 的字节流和连接状态工作；认证只通过 `AccessoryAuthenticator` 协议拿凭据 |
| `ESP32Transport`（App 层） | engine、定时器、重连决策、会话 / 事件映射、状态快照、一次性配对（`startPairing`，§5.1a；X25519 与 ChaCha20-Poly1305 由注入的 `CryptoKitKeyAgreement` / `CryptoKitAEAD` 提供）；字节流交给 `BLEBridgeCarrier`（§3a） | 不含任何 iAP2 / 认证逻辑；只传字节和连接状态 |
| `BLEBridgeCarrier`（App 层，`BLEBridgeCarrier.swift`） | 唯一的字节流承载：CoreBluetooth Central + LE L2CAP 通道（`BRIDGE_PROTOCOL.md` §14）；承载事件 / 可用性 / 错误类型（`BridgeCarrierEvent`、`BridgeCarrierAvailability`、`BridgeCarrierError`）也在这个文件 | 不碰 engine、不懂帧；只连、收发字节、报告状态 |
| `WirelessBridgeCoordinator`（App 层） | 把 Transport、`WirelessCarPlaySession`、AirPlay 接收端的生命周期粘在一起；应用链路与自动连接策略（§3b）；手机列表；界面状态快照（`WirelessBridgeStatus`） | 不持有 `NativeReceiver` / `ReceiverViewController` 引用（失败只报告，不停接收端） |
| `NativeReceiver` 及上游 UI（`ReceiverViewController`、`CarPlayMediaSession`、`MediaSockets`、`H264Surface`、`CarPlayAudio`…） | AirPlay 接收端：Bonjour、RTSP、配对、MFiSAP、媒体、视频/音频/触控 | 不知道 iAP2 / ESP32；只通过一组回调（`onControlConnected`、`onVideo` 等，由 `ReceiverViewController` 转给 coordinator）报告 |

## 3. 分层表

| 层 | 类型（文件） | 运行位置 | Linux 可测 |
|---|---|---|---|
| Transport（Bluetooth LE 承载、Bridge 握手、RFCOMM 字节流） | `ESP32Transport`（`ios/Sources/CarPlayApp/ESP32Transport.swift`）+ `BLEBridgeCarrier`（`BLEBridgeCarrier.swift`，§3a）+ `BridgeClientEngine`（`ESPBridge/BridgeClientEngine.swift`） | 全部在 `callbackQueue`（默认 `.main`），无锁；engine 要求单串行队列；CBCentralManager/L2CAP 流/定时器都在该队列 | engine、编解码、策略、BLE 特征解析与选桥：是；`ESP32Transport` 与承载：否（CoreBluetooth，仅交叉编译） |
| Transport 抽象 / 测试替身 | `AccessoryTransport`、`MockTransport`（`WirelessCarPlay/AccessoryTransport.swift`、`MockTransport.swift`） | 调用与事件都在 `callbackQueue`；Mock 同步投递、无定时器 | 是 |
| iAP2 链路层 | `IAP2LinkEngine`（`IAP2LinkEngine.swift`，类型在 `IAP2LinkTypes.swift`） | sans-IO，毫秒时钟由调用者给；由 `WirelessCarPlaySession` 在 `callbackQueue` 上驱动 | 是 |
| 控制消息分帧 / 通道 | `IAP2ControlMessageFramer`、`IAP2ControlChannel`（`IAP2ControlMessageFramer.swift`、`IAP2ControlChannel.swift`） | 同上 | 是 |
| 无线会话（识别 / 认证 / Wi-Fi 配置 / StartSession） | `WirelessCarPlaySession`、`WirelessMessages`、`WirelessCarPlayConfiguration`（同目录） | 必须在 `transport.callbackQueue` 上调用；定时器经 `SessionScheduler`（`DispatchSessionScheduler` 回到同一队列，`ManualSessionScheduler` 供测试） | 是（依赖 `TDSCarKitCore` 的 `IAP2Message`/`AccessoryMessages`） |
| 凭据 / 认证器 | `AccessoryAuthenticator`（协议，`WirelessCarPlayConfiguration.swift`）；`AccessoryIdentityAuthenticator`（App 层，`WirelessBridgeCoordinator.swift`）、`AccessoryIdentity`（`TDSCarKitCore`） | 签名在 session 的队列同步执行 | 协议侧是；`AccessoryIdentity`（CryptoKit/Security）在 Linux 被编译掉 |
| 生命周期粘合 | `WirelessBridgeCoordinator`（`ios/Sources/CarPlayApp/WirelessBridgeCoordinator.swift`） | 仅 main 队列 | 否 |
| AirPlay 接收端：Bonjour、RTSP、配对 | `NativeReceiver`（`NWListener` + `NWListener.Service` `_airplay._tcp`）、`TDSCarKitCore` 的 `RTSPParser`/`PairSetup`/`PairVerify`/`MFiSAP` | 内部串行队列 `TDSCarKit.receiver`；回调用 `DispatchQueue.main.async` 切到 main | 解析/密码学部分：Apple-only 的在 Linux 编译掉；`NativeReceiver`：否 |
| 媒体会话 | `CarPlayMediaSession`、`MediaSockets`（`MediaTCPListener`/`MediaTiming`） | 同上 `TDSCarKit.receiver` 队列 | 否 |
| 视频 | `ScreenStream`（解析，Core）→ `NativeReceiver.deliverVideo`（送往 main 而未处理的 access unit 超过 `videoBacklogLimit` 时丢到下一个关键帧并请求关键帧）→ `ReceiverViewController` 的 `onVideo` → `H264Surface`（`AVSampleBufferDisplayLayer`） | 解析在接收队列；入队显示在 main | 解析：部分；显示：否 |
| 音频 | `CarPlayAudio`、`NativeAudioDecoder`、`NativeOpusEncoder` | 专用 `TDSCarKit.audio` 渲染队列（`.userInteractive`） | 否 |
| 触控 | `ReceiverViewController`（`H264Surface.onTouch`）→ `NativeReceiver.touch(x:y:down:)` → `CarPlayMediaSession.touch` | 切到接收队列 | 否 |

上游细节（RTSP 方法表、HID、时钟、线程）见 `docs/TDS_ARCHITECTURE.md` §4–§6。

## 3a. Bluetooth LE 承载（`BRIDGE_PROTOCOL.md` §14）

App 只经 Bluetooth LE 连接桥。不提供 Wi-Fi（TCP）承载：它需要另外给桥配置 Wi-Fi，又没有好处（ESP32 固件的 TCP 承载是默认关闭的开发选项 `BRIDGE_TCP_ENABLE`，供固件自己的工具使用）。
承载只负责得到这条字节流；帧、握手、认证、配对（`BRIDGE_PROTOCOL.md` §4.5）、必选加密（`BRIDGE_PROTOCOL.md` §4.6）、命令、事件、`DATA`、心跳和超时都与承载无关。

- **`BLEBridgeCarrier`**（`ios/Sources/CarPlayApp/BLEBridgeCarrier.swift`，CoreBluetooth，iPad 是 Central）是具体类型，没有承载协议；
  承载事件 / 可用性 / 错误类型与承载合同的注释都在这个文件。
  合同：`startMonitoring` / `stopMonitoring`（可用性 = 蓝牙状态：`available` / `unavailable(原因)` = 暂停重试 / `unusable(原因)` = 需要用户，放弃）、`start(configuration)`（一次连接尝试）、
  `send(_:completion:)`（同时只有一个；完成 = 字节已被流接受）、`cancel()` / `forceCancel()`、`onEvent`（`.ready` / `.closed(原因)` = 按
  `ReconnectPolicy` 重试 / `.failed(原因)` = 不重试 / 配对搜索的 `.pairingCandidates`，§5.1a）、`onReceive(Data)`（任意分块）。所有回调都在 `callbackQueue` 上**异步**投递。
- **`ESP32Transport`** 持有一个与自己同生命周期的 `BLEBridgeCarrier`，每次连接尝试的回调按 `generation` 过滤。
  它保留 engine、定时器、`ReconnectPolicy`、蓝牙可用性、会话 / 事件映射、扫描透传和状态快照（承载状态在 `ESP32TransportStatus.ble`，`BLEBridgeCarrierStatus`）。
- **`BLEBridgeCarrier` 的流程**：
  1. 等 `CBCentralManager` 为 `.poweredOn`（`.poweredOff` / `.resetting` → 可用性 `unavailable`：停止重试直到蓝牙恢复；
     `.unauthorized` → `unusable`「去设置里允许本 App 使用蓝牙」；`.unsupported` → `unusable`）。`CBCentralManager` 在第一次需要连接（已配对时就是启动时，§3b；或第一次点 Pair）时才创建，
     蓝牙权限框就是由它在那时弹出的（App 里没有别的 CoreBluetooth 使用者）；之前拒绝过权限时立即以权限提示失败。
     创建时带 `CBCentralManagerOptionShowPowerAlertKey: false`：蓝牙关着时不弹系统的「打开蓝牙」提示，由卡片说明。
  2. 扫描服务 UUID `8D0801BF-89A2-4607-B50C-B31A079D4CA0`（`scanTimeout` 15 s → `.closed("bridge not found over BLE …")`，可重试）。
  3. 逐个候选：连接（10 s）→ 发现服务 + 特征 `73BF7217-85BD-4B6E-AA27-17CFC068F17E` 并读值（LE 连接后 5 s 内）→ `BridgeBLEAdvertisedInfo` 解析
     （纯函数：PSM 大端、必须在 LE 动态范围 0x0080–0x00FF，版本区间，6 字节地址，可选的 flags 字节，其后多余字节忽略）→ `BridgeBLESelector` 选桥：
     设置了首选地址就只用它；否则用第一个可用且不在排除集里的。地址不符 / 值不合法 / 被排除 / 版本区间与 engine 无交集 → 断开该候选、继续扫描（首选桥版本不兼容 → `.failed`，不重试；
     无首选且只见到不兼容 / 被排除的桥 → `.closed("no usable bridge found over BLE …")`，**可重试**：自己的桥可能只是没开机）。
     iOS 不暴露对端地址，所以靠特征里的 `local_addr` 区分桥（§14.1）。每次 `start` 清空「外设标识 → 特征值」缓存；尝试内只有缓存值合法、地址非 0、
     且确定是首选桥以外的另一块桥时才不连接直接跳过（`BridgeBLESelector.skipWithoutConnecting`）；地址还是 0、版本不兼容或值不合法的外设下次重新读。
  4. `openL2CAPChannel(PSM)`，必须在 LE 连接后 9 s 内打开（桥的窗口是 10 s，§14.4）。
  5. `didOpen`：取消步骤定时器与扫描定时器；持有 `CBPeripheral` 与 `CBL2CAPChannel` 的强引用；两条流用 `CFReadStreamSetDispatchQueue` / `CFWriteStreamSetDispatchQueue`
     绑到 `callbackQueue`（不用 run loop：队列不一定是 main，而且 main run loop 的 `.default` 模式在界面滚动时停转，桥对 10 s 不读的 Host 会断开，`BRIDGE_PROTOCOL.md` §8.3）。
     异步报告 `.ready`，engine 从此刻开始握手（`BRIDGE_PROTOCOL.md` §4 的 5 s 握手超时从通道打开算起，§14.4）。`.ready` 投递之前读到的字节
     先留在承载里，紧接在 `.ready` 之后交给 transport（engine 先知道连接已建立，再看到字节；一个字节也不丢）。
  6. 读：每次 `hasBytesAvailable` 读空为止，整块交给 engine。写：每次最多 492 字节（`BridgeBLE.bridgeMTU`，桥的 MTU）、遵守 `hasSpaceAvailable` 和部分写入，写完整块才调完成回调；
     没有空间就等事件，不忙等。credit 用完时写会停住，这就是背压（§14.3）。
     iOS 每个 K-frame 的载荷最多 243 字节（实测），所以 492 字节的 SDU 用 3 个 K-frame；固件须按实际收到的 K-frame 计 credit。
  7. 流错误 / `endEncountered` / `didDisconnectPeripheral` / 连接失败 → `.closed(原因)` → `transportLost`，按 `ReconnectPolicy` 重连；
     SESSION_REPLACED / AUTH_FAILED 不重试（无首选桥时的例外见下「排除集」）。`cancel()` 与 `forceCancel()` 在 BLE 上相同：关闭两条流（L2CAP 断开请求走信令通道，不排在被 credit 堵住的数据后面）
     并 `cancelPeripheralConnection`，桥立即察觉（`BRIDGE_PROTOCOL.md` §8.4 的「强制关闭」在 BLE 上的含义）；已交给输出流但尚未发出的字节可能丢失。
     过期回调：每次尝试有编号；`didDisconnectPeripheral` / `didFailToConnect` 只有在本次尝试已对该外设发出自己的 `connect` 之后、且尝试尚未结束时才算数；
     取消过某外设的连接后，它的下一个断开 / 失败回调归于那条被取消的连接（CoreBluetooth 复用 `CBPeripheral` 对象，迟到的回调会指向新尝试的同一个候选）。
- **诊断日志**（只记录，不改发送、重试、超时或心跳）：一次 `send` 开始 3 s（`writeStallSeconds`）后仍未全部交给输出流时记一行 `BLE: write stalled: …`（含 `hasSpaceAvailable` 与流状态，每次写只记一次），
  之后再记它写完、写失败或通道关闭时仍卡着。用途：诊断 IDLE_TIMEOUT 时 iPad 侧是否有写停住。局限：计时器只衡量数据交给 `NSOutputStream` 用了多久；
  流在内部缓冲、照常接受写入而 credit 卡在更底层时不会触发（实测如此）。另外，已建立的 LE 连接意外断开、流先结束后才到达的 LE 断开回调、打开通道失败各记一行（带错误域与错误码，不受限流）。
- **首选桥**：设置 `bleBridgeAddress`（UserDefaults `ESP32Bridge.bleBridgeAddress`）。为空时，**认证过的握手**（HELLO_ACK 的 `AUTH_REQUIRED = 1`，且桥的
  AUTH_OK MAC 已校验通过，到 BRIDGE_READY）对面的那个桥被记为首选（`ESP32Transport.rememberBLEBridge`）；引擎拒绝任何未认证或不加密的桥，所以只有证明持有同一 PSK 的桥才会被记住。
  只由配对或认证过的握手自动记住（配对成功总是换成所配的桥，§5.1a「PSK 存储」；认证过的普通握手只在没有首选桥时记），Forget This Bridge… 清除（详情页不提供手填桥地址或单独清除首选桥，§9）。跨启动只缓存这一项。
- **排除集**（`ESP32Transport.excludedBLEBridges`，只在内存，随 transport 存在）：无首选桥时，若对某块桥的握手以认证类失败结束（AUTH_FAILED、MAC 不符、桥不支持加密或关闭了认证
  （`.bridgeUnsupported`）、ENCRYPTION_REQUIRED、PSK required、版本不支持；`BridgeBLESelector.excludes(after:)`），把它的 `local_addr` 加入排除集，之后的扫描跳过它；这次失败不按「不可重试」处理，而是立即重新扫描一次找**别的**桥；
  在扫描窗口（15 s）内找不到别的候选时，才报告这次不可重试的失败，消息里写出被拒的桥数（`…; no other bridge found over BLE (N bridges rejected) …`）。
  被排除的桥**全部**是 `.bridgeUnsupported` 时，改报与首选桥被拒相同的「Not supported」状态（§5.1b「App」：`unsupportedBridge`，最近一次拒绝的原文，
  附 `(No other bridge found over BLE; N bridges rejected.)`）。
  地址全 0 的桥无法区分，不进排除集（按不可重试处理）。PSK 或首选桥设置改变、配对成功、用户点 Connect / Try Again、回到前台时清空排除集。Diagnostics 的「Skipped Bridges」行列出被排除的桥。
- **安全**：不请求 LE 链路层的配对 / 加密（桥不支持 LE 配对；若某个外设要求链路层加密，iOS 会自己弹框，代码不干预）。握手之后的流量**一律**由会话加密（`BRIDGE_PROTOCOL.md` §4.6）保护（§5.1b：必选），
  不支持它的桥与关闭了认证的桥都被拒绝。**每次 Connect** 经桥发出的 iAP2 引导里有 iPhone 要加入的 Wi-Fi 的 SSID 和密码（0x5703、0x4301），它们只以密文过空口。
  握手本身（HELLO / HELLO_ACK / PAIR_REQUEST / PAIR_RESPONSE / AUTH / AUTH_OK）按协议是明文。按规范 §4.3，Host 先发出自己的 HMAC（`mac_host`），桥后证明自己持有 PSK。
  无线范围内任何广播该服务 UUID 的设备都能拿到 HELLO 和针对它自选 nonce 的 `mac_host`，从而离线猜测弱 PSK。因此要求强随机 PSK
  （配对导出的 PSK 是 64 个十六进制字符，§5.1a）；没有 PSK 时在连接之前就拒绝（「The bridge key is missing」，配对与中断配对的待定密钥除外）；首选桥地址只是方便，不是安全边界
  （特征值谁都能读、也能被仿冒）。
- 不声明后台模式：App 进入后台时主动释放桥链路，回到前台再连（§3b）。
- 线程：`CBCentralManager(delegate:queue: callbackQueue)`；所有委托回调、流事件、定时器都在 `callbackQueue`；状态变化经 `onStatusChanged` 异步合并投递。

## 3b. 桥链路的归属：App 前台期间一直保持

**桥链路（BLE 上的加密 Bridge Protocol 连接）的寿命 = App 的前台寿命**（已配对时），会话和页面都不连 / 断它。

**两个策略，各管一件事**（都是 DeviceModel 里的纯逻辑，coordinator 在每次输入变化后从一个函数应用）：

| 策略 | 决定什么 | 应用处 | 输入 |
|---|---|---|---|
| `BridgeLinkPolicy` | 桥链路（iPad ⇄ ESP32，BLE）连不连；CarPlay 期间是否暂停搜索 | `WirelessBridgeCoordinator.applyLinkPolicy` → `ESP32Transport.connect()` / `disconnect()`，以及每次都 `setLinkSearchPaused(searchPaused)` | 自己的：`appActive`、`forgetting`、`stoppedAfterFailure`；每次从 transport 读（不复制）：已配对（`hasPSK \|\| pskUnavailable`）、配对进行中（`pairingInProgress`）、transport 想要链路（`wantsLink`）、已放弃（`gaveUp` = 状态 `.failed`）；每次从 coordinator 读：`airPlayActive` = `started && receiverDiagnostics.controlConnections > 0` |
| `BridgeAutoConnectPolicy`（§9a 第 8 条） | 桥是否寻呼 iPhone（RFCOMM 自动连接） | `applyAutoConnectPolicy` → `ESP32Transport.setAutoConnect` | 会话运行、Add iPhone 打开、AirPlay 期间压制、手机卡片的 Pair Again |

链路策略：**想要链路 = 已配对 ∧ App 活跃 ∧ 不在 Forget ∧ 没有「失败后停止」**；配对进行中时不碰 transport（配对用自己的连接），配对结束后再决定一次。动作：
想要且 transport 没在追（`wantsLink && !gaveUp` 为假）→ `connect()`；`retryNow`（Connect / Try Again）时即使在追也 `connect()`（不会开第二次尝试，只重置退避、解密失败计数和
「Not supported」，正在等退避就立即尝试）；不想要（未配对 / 后台 / Forget）且 transport 想要 → `disconnect()`；「失败后停止」时什么都不做（失败的 transport 不持有连接、
不会自己重试，卡片显示失败原因）。transport 仍是实际连接状态的唯一持有者；`stoppedAfterFailure` 是策略自己的事实（「自上次用户操作以来放弃过」），由 `ESP32Transport.onGaveUp`
（`fail()` 末尾，不含配对尝试的结束）置位。

**CarPlay 期间不搜索桥（理由是 BLE 持续扫描的功耗）**：想要链路且 `airPlayActive` 时 `searchPaused` 为真、`action` 一律 `.none`（`retryNow` 也不 `connect()`）——
**已经连着的链路照常保持，绝不因为 AirPlay 断开健康链路**；不想要时（后台 / 未配对 / Forget）照旧 `disconnect()`，此时 `searchPaused` 为假。
理由：BLE 断开会关掉 iPhone 的 RFCOMM 会话，`suppressBluetoothForAirPlay` 把桥的 RFCOMM 自动连接压到 AirPlay 结束 + 4 s，
所以 CarPlay 期间链路即使连回来也不寻呼 iPhone、Fit to Window 的快速路径也用不了（`fastRefitUnavailableReason`），重新找桥没有收益。
coordinator 在每次决策时 `transport.setLinkSearchPaused(linkPolicy.searchPaused(facts))`，并在 `receiverControlConnected`、`receiverControlClosed` 计数归 0 时（在 Fit to Window 快速路径的提前返回之前）、
`stop()` 各应用一次策略。暂停中 transport 自己不开始任何新尝试：`scheduleReconnect` 的重试不排定时器，开始暂停时取消已排的等待；蓝牙恢复、被拒后的重扫、待定配对密钥的一次尝试都经 `openConnection()`，
在那里对非配对尝试统一拦下，留到暂停结束。正在进行的尝试不打断，成功就保留链路；不可重试的失败照旧 `fail()`。状态保持 `.connecting`（`wantsLink` 仍为真）。
暂停结束时若 transport 想要链路、没有连接在进行、不是 `.failed`、蓝牙可用、没有配对尝试 → 重置退避与找桥节奏，丢掉留着的「被拒后立即重扫」状态（`bleRescanAfterRejection`：
CarPlay 可能很久，恢复后是一次普通搜索；拒绝过的桥仍在排除集里被跳过，没找到桥时按节奏继续找，不会 `fail()`），然后排一个立即执行的 `reconnectWork` 去搜索（不同步开始：
`stop()` 解除暂停后紧接着进后台 `disconnect()` 时，这次搜索被 `cancelReconnect()` 取消，不会白开一次扫描）。暂停的开始 / 结束、暂停中的掉线与被拦下的尝试各记一行 `ESP32:` 日志（不受限流）。

| 时机 | 输入 / 动作 | 结果 |
|---|---|---|
| 启动 | `ReceiverViewController` 观察 `UIApplication.didBecomeActiveNotification`（`viewDidLoad` 里注册；那时已活跃则立即调用）→ `coordinator.appBecameActive()` | 已配对：`connect()`，日志 `app active: connecting the bridge link (on while paired)`；ESP32 卡片 Connecting… → Connected。未配对：不做任何尝试（`CBCentralManager` 也不创建） |
| 离开前台 | `backgrounded()`：先 `stop()` 会话（没有 `UIBackgroundModes`，进后台即停会话），再 `appEnteredBackground()` | `disconnect()`（`releasing the bridge link (appInBackground)`）。iOS 很快会挂起 App，链路反正保不住；桥在通道关闭时立即释放 Host 名额 |
| 回到前台 | `didBecomeActive`，且之前不活跃 | 结束「失败后停止」、清空排除的桥，`connect()`。只是下拉控制中心 / 弹窗之后的 `didBecomeActive`（没进后台）什么也不做 |
| Connect（`start()`） | `userRetried()`、`clearBLEBridgeExclusions("Connect tapped")`、`applyLinkPolicy("Connect", retryNow: true)`，然后 `session.start()` | 链路已 READY：会话直接接上，自动连接打开后立即寻呼手机（省掉连桥的 1–2 s）；还在连：会话等 READY（卡片第 1 步 "Connecting to bridge"） |
| Disconnect / Cancel / 接收端失败 / Fit to Window 回退（`stop()`） | 自动连接关；`session.stop()` 拆 iAP2；`resetPhoneConnection(to: nil)` 关 RFCOMM 会话或取消正在寻呼的连接（RFCOMM_DISCONNECT(0)）；**不** `transport.disconnect()` | 日志 `wireless bootstrap stopped; bridge link kept, Bluetooth to the iPhone closed`；桥链路保持，不寻呼手机 |
| 链路掉线（桥断电、走出范围、LE 断开） | transport 自己按 `ReconnectPolicy` 重连 | 见下「找不到桥时」 |
| CarPlay 期间链路掉线 | `searchPaused`：transport 不再搜索（见上）；RFCOMM 会话随链路关闭，`suppressBluetoothForAirPlay` 照旧压住自动连接 | AirPlay 画面不受影响（不依赖蓝牙）；卡片停在 "Connecting…" / "Reconnecting"（或上次搜索没找到时 "Searching for the ESP32…"），这期间的 Try Again / Connect 不开始搜索。最后一个控制连接关闭（或会话停止）时立即开始找桥；AirPlay 结束 + 4 s 后自动连接恢复，链路 READY 后照旧寻呼 iPhone 并重新引导 |
| 不可重试的失败（密钥被拒、桥不支持加密、解密失败上限、蓝牙未授权、没有密钥…） | `fail()` → `onGaveUp` → `stoppedAfterFailure` | 不再自动尝试，直到 Connect、Try Again、Pair、打开 Add iPhone 或手机卡片的 Pair Again（`retryBridgeLink`，只在失败状态下重试一次）、设置变化（`apply(configuration:)`），或回到前台 |
| Pair / ESP32 详情页的 Pair Again… | `userRetried()`，`transport.startPairing()`（断开当前链路、搜索开窗的桥、用户确认、配对） | 期间策略不碰 transport；成功后配对连接直接成为常驻链路（新密钥）；失败 / 取消时 transport 恢复原来的链路；`onPairingFinished` 之后再应用一次策略 |
| Forget This Bridge | Keychain 删除成功后 `forgetStarted()` → `disconnect()`，再清配置，最后 `forgetFinished()` | 链路断开且不再尝试（没有密钥）。`forgetting` 只在这次同步调用里为真：保证改密钥时 transport 不会因 `needsReconnect` 自己重连 |
| 蓝牙关 / 开 | transport 的可用性处理：不可用时不重试、只记一行；恢复时立即重连 | 卡片 "Bluetooth unavailable" + 说明；启动时蓝牙关着不弹系统提示（§3a） |
| 蓝牙未授权 | 承载报 `unusable` → `fail()` → 失败后停止 | 用户去设置里允许后回到 App（进过后台）即重试 |

**重置点**：退避、解密失败计数（`ReconnectPolicy.reset()`）与 `unsupportedBridge` 在每次 `ESP32Transport.connect()` 时重置；BRIDGE_READY 只重置退避（`ReconnectPolicy.linkReady()`，不重置解密计数）。
找桥节奏（`BridgeSearchPacing.reset()`）在 `connect()`、BRIDGE_READY、蓝牙恢复、CarPlay 暂停结束、配对结束后恢复原链路和 `disconnect()` 时重置。
`clearBLEBridgeExclusions` 在 Connect（`start()`）、Try Again、回到前台和设置变化时调用；配对成功时 `ESP32Transport.pairingSucceeded` 也清空排除集（与 §3a「排除集」一致）。
`stoppedAfterFailure` 由 Connect、Try Again、Pair、设置应用、Forget 结束和回到前台清除。

**找不到桥时（断电 / 走出范围；60 s 后放慢）**：每轮 = 一次 BLE 扫描（`BLEBridgeCarrier.scanTimeout` 15 s）+ 一次等待。
前 60 s 等待就是退避（`ReconnectPolicy` 0.5 s 起倍增、上限 5 s）。`BRIDGE_PROTOCOL.md` §9.4 的退避只是「重连建议」，不是强制；照它无限进行时约每 20 s 一轮，扫描约占 75 % 的时间。
**为省电放慢**（`BridgeSearchPacing`，`Policies.swift`）：连续几次尝试都以「本次搜索没找到桥」结束
（`linkDown` 在丢弃连接前读的 `carrier.lastSearchFoundNoBridge`；粘性的 `bridgeNotFound` 不用于此），且从这串尝试中第一次的**开始时刻**算起已 ≥ 60 s（`slowAfter`）时，
下一次等待 = max(退避, 45 s)（`slowInterval`），即约每 60 s 一轮，扫描约占 25 %。ESP32 一直不在时，第 4 次扫描在约 63.5 s 结束（15 + 0.5 + 15 + 1 + 15 + 2 + 15），
从这里进入慢速，记一次 `ESP32: bridge not found for 64 s; searching every 60 s (Connect, Try Again or returning to the app searches now)`（每串只记一次，不受限流）。
任何不是「没找到桥」的结束（找到了但 LE 连接 / 通道 / 握手失败，READY 后断开，桥拒绝了握手）都结束这一串，回到退避节奏。LE 连接 10 s 超时（找到了广播但连不上：桥在范围边缘，或附近有声明相同服务却连不上的设备）也不算「没找到」，所以这种情况下不会放慢。
**恢复正常节奏**：上面「重置点」列出的时机（Connect、Try Again、回到前台 / 启动都经 `connect()`，它取消正在进行的等待并立即搜索）。慢速期间给 ESP32 上电，最多约 60 s 后（下一轮扫描）连回。
前台 CoreBluetooth 按服务 UUID 过滤扫描（不允许重复上报）是系统支持的常规做法，不需要权限以外的东西；实际耗电取决于系统的扫描占空比。
上一次扫描没找到桥（`ESP32TransportStatus.bridgeNotFound`，通道打开时清除）时卡片显示 **"Searching for the ESP32…"**（`BridgeLinkState.searching`，
无圆点、无转圈、无提示文字——不是告警；慢速时也一样），详情页多一行 Try Again（立即重试，不等退避或慢速等待）。
日志：每轮的 "looking for" / "not found over BLE" / "connection closed" / "reconnecting in"（范围内有别的桥或 BLE 设备时还有 "BLE: skipping …" 与 "no usable bridge found over BLE"）
各前 3 行照写，之后每种每 5 分钟一条汇总（`ChattyLogLines.bridgeReconnectLoop`；含 rejected 等保护词的行不限）。

**空闲链路的存活**：桥的 `HELLO_ACK.idle_timeout_s` 默认 15 s（`BRIDGE_PROTOCOL.md` §9.2：READY 下这么久没收到任何帧就 `ERROR(IDLE_TIMEOUT)` 断开）；引擎在 idle/3 = 5 s 内没发过
（或没收到过）任何帧时发一个 PING，连续 idle（15 s）没收到任何帧判死链（`BridgeClientEngine.heartbeatDeadline` / `deadLinkTimeout`）。心跳不写日志。固件的另一条时限是「LE 连接后 10 s 内必须
打开通道」（§14.4），只影响建立连接，不影响已打开的空闲链路；规范里没有别的空闲上限。单元测试中，会话之外的链路在模拟的 4 小时内一直 READY，不发 RFCOMM_CONNECT（`AutoConnectSwitchEngineTests`）；
真机未测（§11 第 19 项）。

**不寻呼手机的保证**（自动连接开关的决定与保存见 §9a 第 8 条）：链路在会话之外也开着，但 RFCOMM 自动连接只在会话 / 手机卡片的 Pair Again 期间开（`BridgeAutoConnectPolicy`），开关只存在桥引擎的配置里，
跨连接 / 断开 / 重连保持（`AutoConnectSwitchEngineTests`：寻呼中 Disconnect → 关开关 + RFCOMM_DISCONNECT(0)，之后以及链路掉线重连后都没有
RFCOMM_CONNECT；下一次 Connect 立即寻呼）。会话、Add iPhone（`closePhoneConnectionAfterScreen`）与手机卡片的 Pair Again（`endPhoneRepair`）结束时各自关掉自己打开的 RFCOMM 会话（后两者在接收端运行时不关）。
桥在有 READY Host 时会接受 iPhone 自己发起的 RFCOMM（`BRIDGE_PROTOCOL.md` §9.3 只在没有 READY Host 时拒绝）——iPhone 会不会这样做未确认；
取消后才完成的寻呼也会在会话之外打开 RFCOMM。两种情况 coordinator 都记一行 `RFCOMM session … opened outside a session (not by the app); closing it (Bluetooth to an iPhone only with Connect)`，
并在下一个主队列回合关掉它（`handleRawTransportEvent` → `resetPhoneConnection(to: nil)`；关之前再查一次条件，且 transport 仍开着的是同一个会话号）。不关的情况：
`receiverSessionActive`（会话的任何阶段，含 Fit to Window 快速路径与完整重连的等待）、Add iPhone 打开期间（`autoConnectHeldForAddPhone`：从页面加载到 `tearDown`，后者自己关本页打开的连接）、
会话之外手机卡片的 Pair Again 进行中（`phoneRepairPending`：从 DELETE_BOND 到 `endPhoneRepair`，后者关掉修复打开的连接）。

## 4. 端到端启动时序

下文「Diagnostics 的 X 行」指 ESP32 详情页 › Diagnostics（§9）。步骤 10–12 的先后由手机决定，代码按消息到达顺序处理，
不预设顺序（`WirelessCarPlaySession.handleMessage`）。

0. **前提**：`IdentityFiles.locate()` 找到三个身份文件并通过 `AccessoryIdentity` 自检（`ReceiverViewController.loadIdentity`）；
   Wi-Fi SSID 已填，密码已填或勾选 Open network；Keychain 里有桥的 PSK（§5.1a）。
1. **App 启动接收端**：iPhone 卡片的 Connect → `ReceiverViewController.connect`（先 `coordinator.selectPhone` 设目标手机，§9a）→ `bridgeCoordinator.receiverStarting()`（Diagnostics 的 Receiver 行：Bonjour `starting`）→ `receiver.start(...)`。
2. **接收端监听并发布**：`NativeReceiver.listen` 在配置端口（占用则换空闲端口）起 `NWListener`，经 `NWListener.Service` 发布 `_airplay._tcp`
   （TXT 含 deviceid/features/srcvers/pi/pk）。`onListening(port)` →
   `coordinator.receiverListening(port:)`。Diagnostics：Receiver 行（端口 · Bonjour 注册状态）。
3. **启动无线引导**：`ReceiverViewController` 在 `onListening` 里调 `coordinator.start(...)`（仅当仍在运行）。coordinator 组装
   `WirelessCarPlayConfiguration`（见第 8 节）并创建 `WirelessCarPlaySession`，随后 `session.start()`：校验配置
   （问题显示为 `config problem`）、接管 `transport.onEvent`、`transport.state` 为 `.idle`/`.failed` 时 `transport.connect()`；已是 `.open` 则 `resetSession()`（`resetPreexistingTransportSession`），让新 link 看到手机的第一批字节。
   桥链路在 App 前台期间一直保持（§3b），所以这时 transport 通常已是 `.ready`（第 4 步在启动时就做完了）；`start` 在 `session.start()` 之前把 Connect 作为用户操作交给链路策略
   （`applyLinkPolicy("Connect", retryNow: true)`：失败后停止的结束、正在等退避的立即尝试），链路还在连时会话等 READY。
   若此时已有 AirPlay 控制连接则保持 StartSession（`setStartSessionHeld(true)`），不再次邀请。阶段 `waitingForTransport`（Diagnostics 的 CarPlay Setup 行）。
4. **Bluetooth LE + Bridge 握手**：`ESP32Transport.openConnection` → `BLEBridgeCarrier.start`：扫描 → 连接 → 读特征 → 打开 L2CAP 通道（§3a）→
   `engine.transportConnected` → HELLO → HELLO_ACK → AUTH → AUTH_OK → BRIDGE_READY（`BridgeLinkPhase`，第 5 节；AUTH 之后加密，§5.1b）。
   Diagnostics 的 Connection 行为 Connected；`AccessoryTransportState` 变 `.ready`。
5. **RFCOMM 建立**：BRIDGE_READY 后 `RfcommAutoConnectPolicy` 等 `initialDelay` 0.5 s，选目标：App 里**只有选中的手机**（`phoneAddress`，
   来自 iPhone 卡片的 Connect / 启动时上次用的手机 / 刚添加的手机）。包里的回退（已绑定的 ACL 对端、唯一绑定）在 App 的配置里关闭
   （`ESP32TransportConfiguration.autoConnectConfiguration` 传 `useACLPeer: false, useSingleBond: false`）：没有选中的手机
   （零台手机、启动时未选、删掉了选中的手机）就没有自动目标，状态 `noTarget`，桥不会自己去连它恰好认识的设备。
   发 RFCOMM_CONNECT(mode=1, iAP2 UUID `00000000-DECA-FADE-DECA-DEAFDECACAFE`)；成功即 RFCOMM_OPENED，失败为 RFCOMM_CONNECT_FAILED。
   新手机由 Add iPhone 页添加（扫描结果或手输地址，§5.2a、§9a）：真实 iPhone 不会自己连入，首次配对由对该地址的 RFCOMM_CONNECT 发起（iPhone 须解锁并停在设置 > 蓝牙）。桥的 HINT 提示显示在 iPhone 卡片上（`BridgeFailureHint`）；Diagnostics（会话进行中）：iPhone Bluetooth 行（Connected / Connecting + 地址）、Bluetooth Auto-Connect 行。
6. **会话打开**：`ESP32Transport.openSession` 发 `.stateChanged(.open)`、`.sessionOpened(peer)`（peer 含 remote/local BD_ADDR、MTU）。
   `WirelessCarPlaySession.beginLink` 建新的 `IAP2ControlChannel`；链路 `idle → detecting`，发送检测序列，等对端检测序列后
   `negotiating`，互发 SYN，对端 ACK 我们的 SYN 后 `normal`（字节与 SYN 参数见 `PROTOCOL_DIFF.md` §1.2、§2.2）。
   阶段 `linking` → `identifying`（CarPlay Setup 行；链路错误在 Last Errors 的 CarPlay Setup 行）。
7. **识别**：手机发 0x1D00 → 我们发 0x1D01（`IdentificationState`：`requested` → `informationSent`）→ 手机回 0x1D02（`accepted`）或 0x1D03（`rejected`）。
   0x1D01 里的蓝牙地址按 `bluetoothAddressPolicy` 取（默认 ESP32 本机 BD_ADDR，取不到回落为接收端 deviceID）。
8. **认证**：手机发 0xAA00 → 我们发 0xAA01（证书）；手机发 0xAA02（挑战）→ 我们用 `AccessoryAuthenticator.sign` 签名发 0xAA03；
   手机回 0xAA05（`succeeded`）或 0xAA04（`failed`）。7 与 8 事件驱动，不定序。
9. **Ready**：识别 accepted 且认证 succeeded 时 `checkReady`：阶段 `ready`；`sendUpdateSubscriptions` 且 profile 为 `playPortWireless` 时发订阅消息
   （`WirelessMessages.subscriptions()`）；处理被 `deferUntilReady` 暂存的 0x5702/0x4300/0x4E0E。
10. **Wi-Fi 配置**：手机发 0x5702 → 我们发 0x5703（SSID、密码、安全类型、信道常量 0；最多 5 次）。阶段 `wifiConfigurationSent`；
    计数 `0x5703 sent`。若已见过 0x4E0E 则视为 post-transport，最多 2 次。
11. **StartSession**：手机发 0x4300 → 我们发 0x4301（IP、AirPlay 端口、deviceID、公钥 pk、sourceVersion、Wi-Fi 参数；StartSession 被保持时不发）。阶段 `sessionRequested`；
    `WirelessCarPlaySessionEvent.startSessionSent` → coordinator 记 `lastStartSessionAt`，并起 15 s 看门狗（`controlConnectionGraceSeconds`；到期只写日志并标记邀请未应答，不拆任何东西）（仅当当时没有 RTSP 控制连接）。计数 `0x4301 sent`，
    Diagnostics 的 Invitation 行 `StartSession sent N s ago; waiting for RTSP control connection`。
12. **无线可用/传输标识**：0x4E0D（`wirelessCarPlayAvailable`，不受 `earlyControlMessagePolicy` 限制，立即处理）；0x4E0E 记录手机的蓝牙/USB 传输标识，
    阶段 `transportNotified`，并立即再发一次 0x5703（`postTransportWiFiConfigurationSent`）。
13. **手机连入 RTSP**：手机按 0x4301 的 IP/端口 TCP 连到 `NativeReceiver` 的监听器 → 连接 `.ready` → `onControlConnected` →
    `coordinator.receiverControlConnected()`：`controlConnections += 1`，Invitation 行变 `… RTSP control connection arrived`；保持 StartSession、暂停自动恢复、暂停找桥（§3b）。
    Diagnostics 的 AirPlay 行显示控制连接数。
14. **RTSP / 配对 / MFiSAP**：`NativeReceiver.respond` 按方法分派：`OPTIONS`、`POST /auth-setup`（`MFiSAP.respond`，置 `authenticated`）、
    `POST /pair-setup`、`POST /pair-verify`（M4 之后切 `ControlCipher` 加密）、`GET|POST /info`、`SETUP`（要求已加密且已 auth-setup；首个 SETUP 建
    `CarPlayMediaSession`，回 event/timing 端口）、`RECORD`、`POST /feedback`、`POST /command`、`TEARDOWN`、`FLUSH`（回 200，不真正清空）；其它回 501。
    手机发来的 `POST /command`（控制连接上，以及加密事件通道上）都由同一个 `CarPlayCommand` 解析 `type` 并写日志；`disableBluetooth` 的处理见 §6。Diagnostics 的 Media 行：
    `set up (SETUP)` → `recording (RECORD accepted)`。RECORD 回 200 之后，在事件通道上发 `requestUI` 向手机要第一帧界面（事件通道尚未连上则在它连上时发，每次 RECORD 一次）。具体请求次序由手机决定（未在本仓库记录过真实抓包）。
15. **首帧**：第二类 SETUP（`type == 110`）起视频 TCP 监听 → `ScreenStream.append` 产出 access unit → `NativeReceiver.onVideo` →
    `ReceiverViewController` 的 `onVideo` 回调 → `coordinator.receiverVideoFrame()`（AirPlay 行的帧数，第 1 帧写日志 `first video frame delivered`）→
    `H264Surface.enqueue`。

## 5. 状态机

### 5.1 Bridge 主机会话：`BridgeLinkPhase`（`ESPBridge/EngineTypes.swift`，`BridgeClientEngine.setPhase`）

状态：`disconnected` → `awaitingHelloAck` → `awaitingAuthOk` → `awaitingBridgeReady` → `ready`（配对连接另有 `awaitingPairResponse`，§5.1a）。

- `transportConnected` 发 HELLO，`disconnected → awaitingHelloAck`，起握手期限（`handshakeTimeout`，默认 5 s）。
- 收到合法 HELLO_ACK（版本在范围内、`AUTH_REQUIRED = 1`、`ENCRYPTED = 1`）→ 导出会话密钥、发 AUTH → `awaitingAuthOk`。
  版本不符 → `.versionMismatch`；`AUTH_REQUIRED = 0` → `.bridgeUnsupported(.authenticationDisabled)`；没有 `ENCRYPTED` → `.bridgeUnsupported(.noEncryption)`
  （两者都只发过 HELLO，不可重试，§5.1b）；无 PSK → `.pskRequired`。
- AUTH_OK 的 MAC 校验通过 → `awaitingBridgeReady`；不通过 → `.bridgeAuthenticationFailed`。
- BRIDGE_READY → `ready`，用其快照重建状态（`applySnapshot`：BT 状态、ACL 对端、绑定数、RFCOMM 会话），重置自动连接策略；transport 随之重置重连退避（`ReconnectPolicy.linkReady()`）。
- Status Body 解码到 `name` 为止；之后的字节不读，按 `BRIDGE_PROTOCOL.md` §2「前向兼容规则」：「任何消息体都可能在以后的小版本里在末尾追加字段。接收方必须忽略自己不认识的尾部字节。」
  （向量 `bridge_ready_trailing`：`name` 之后 5 字节）。`wifi_rssi` 照常解码（规范的字段），但界面不显示它；只走 BLE 的固件上它为 0 = 不可用。
- 任何阶段：Bridge 发 ERROR → `.bridgeError`；握手超时 → `.handshakeTimeout`；`ready` 下超过死链时限无任何帧 → `.deadLink`（时限 = HELLO_ACK 的
  idle timeout；为 0 时不做心跳，除非配置了 `heartbeatFallbackIdleTimeout`）；协议违例 → `.protocolViolation`；解密失败 → `.decryptFailed`（§5.1b）；承载断开（LE 链路 / L2CAP 通道）→ `.transportLost`；
  本机请求 → `.localRequest`。关闭后回 `disconnected`，`closeRequested = true`，由 I/O 层关闭承载。

### 5.1a 与 Bridge 配对：自动设定 PSK（`BRIDGE_PROTOCOL.md` §4.5，可选）

依据：`BRIDGE_PROTOCOL.md` §4.5、§11.15–§11.18、§14.2 的 flags 字节；向量快照 `ESPBridge/Tests/ESPBridgeTests/Resources/bridge-protocol-vectors.json`（`pairing` 段；来源见同目录 `bridge-protocol-vectors.origin.txt`）。

**流程（同一条连接，一次性）。** 只由用户点 Pair 触发（界面见 §9）：`WirelessBridgeCoordinator.startPairing` → `ESP32Transport.startPairing()`（总是 BLE 上「先收集、再确认」的搜索，见下；
关闭当前连接，下一次连接尝试带上一个新的 `CryptoKitKeyAgreement`）→ 承载就绪时 `engine.transportConnected(now:pairing:)`：

```text
HELLO → HELLO_ACK（AUTH_REQUIRED、ENCRYPTED、PAIRING_SUPPORTED、PAIRING_OPEN 必须都为 1，否则不发任何东西直接关闭）
      → PAIR_REQUEST(host_pub，每次新生成的临时 X25519 密钥)        phase = awaitingPairResponse
      ← PAIR_RESPONSE(bridge_pub)（可能 ~1 s 后才到；收到之前绝不发 AUTH）
        shared = X25519(priv, bridge_pub)；全 0 → 中止（发 ERROR(UNEXPECTED_MESSAGE)）；私钥立即丢弃
        PSK = hex_lower(HKDF-SHA256(shared, salt = client_nonce‖server_nonce, info = "EBRG1 pair"‖host_pub‖bridge_pub, 32))
      → AUTH(mac_host，用新 PSK，同一次握手的两个 nonce)              phase = awaitingAuthOk
      ← AUTH_OK：mac_bridge 用新 PSK 校验通过 → engine.configuration.psk = 新 PSK，事件 `.paired(BridgePairedKey)`
      ← BRIDGE_READY（已加密，会话密钥取自新 PSK）→ `.ready`：之后就是普通 Host 会话，不重连
```

- 引擎：`BridgeClientEngine.transportConnected(now:pairing:usingPendingPairingKey:)`；`pairing == nil` 且不用待定密钥时是普通连接（桥提供配对与否，普通连接的明文握手字节都相同）。
  阶段 `BridgeLinkPhase.awaitingPairResponse` 只出现在配对连接上；`engine.pairingStage` 给出进度（awaitingHelloAck / exchangingKeys / verifying / paired）。
- 超时：沿用握手期限（`handshakeTimeout` 5 s，**从连接建立算起**，覆盖到 BRIDGE_READY）；规范 §4.5 明确握手超时不变，PAIR_RESPONSE 的 ~1 s 计算时间包含在内。
- 字节布局：salt = `client_nonce`(16) ‖ `server_nonce`(16)；info = ASCII `"EBRG1 pair"`(10) ‖ `host_pub`(32) ‖ `bridge_pub`(32)，公钥都是 RFC 7748 小端编码原样；
  PSK 是 okm 的**小写**十六进制（64 个 ASCII 字符），其 UTF-8 字节作 HMAC 密钥（与其它 PSK 完全相同）。`PAIR_RESPONSE` 尾部多余字节忽略（规范 §4.5 / §2），不足 32 字节中止。
- 加密实现：`ESPBridge/X25519.swift`（纯 Swift RFC 7748，TweetNaCl 结构，无依赖秘密的分支或查表；Linux 测试与包的缺省实现）、
  `BridgePairing.swift`（基于现有 HMAC 的 HKDF-SHA256、PSK 派生、`BridgeKeyAgreement` 协议、`X25519KeyAgreement`、打印时脱敏的 `BridgePairedKey`）；
  设备上 coordinator 给 `ESP32Transport.makeKeyAgreement` 注入 `CryptoKitKeyAgreement`（`Curve25519.KeyAgreement`）。私钥、shared、okm、PSK 从不写日志（只记长度），局部副本用后清零（尽力而为：Swift 可能已复制数组）。
- 承载：配对分两次尝试（`BLEBridgeCarrier.pairingSearch`）：
  `.collect`——扫描到的每个桥都连上、读特征值、**立即断开**（只是查看，所以桥「LE 连接后 10 s 内必须开通道」的规则不会触发），flags 字节 bit0（PAIRING_OPEN）为 1、版本兼容且地址非 0 的记为候选
  （`BridgeBLEPairingCollector`）；从第一个候选起再收集 `collectionWindow`（3 s；正在查看的那台先查完，受它自己的连接 / 读取超时约束），
  然后以 `BridgeCarrierEvent.pairingCandidates`（按 RSSI 从强到弱）结束，不保持任何连接。
  **先点 Pair、后按 BOOT 也能成功**：配对搜索不受 15 s 扫描期限制，一直找到出现开窗的桥或传输层的配对期限（见下「期限」）取消它为止。
  重读规则由收集器决定：窗口关着（或地址还是全 0）的桥在那次读取 `reinspectionInterval`（2.5 s）之后可再读；查看失败（连接 / 发现 / 读取出错或超时）的在
  `failedInspectionRetryInterval`（5 s）之后再试，但 LE 连接连续 `maxConsecutiveConnectFailures`（2）次失败（出错或 4 s 超时，中间没有成功读取）的外设本次搜索不再试
  （已离开或不可达，免得它的连接超时一直拖延查看别的桥）；其它不是候选的（值不合法、版本不兼容、固件不支持配对、没有桥服务 / 特征）与已记为候选的本次搜索不再读。
  承载保留本次见过的外设（`seenPeripherals`），到期由 `reinspectionTimer` 直接连接最早到期的那台（不依赖扫描再次报告它；多台关窗的桥按到期先后轮流）。
  一次只查看一台（4 s 连接超时、LE 连接后 5 s 读取超时），两次查看之间不保持连接。
  传输层的配对状态（`ESP32PairingState`）：蓝牙关闭 / 未授权 / 状态尚未知道时为 `.waitingForBluetooth`（卡片给出蓝牙说明，不要求按 BOOT）；还没见到开窗的桥时为 `.waitingForPairingWindow`（界面要求现在按 BOOT）；
  见到后（`BLEBridgeCarrierStatus.pairingWindowSeen`）为 `.lookingForBridge`（收集中）；收集结束后为 `.choosingBridge`（不连接），界面让用户确认 / 选择（见下「界面」）。`ESP32Transport.choosePairingBridge` 之后
  `.connect(candidate)` 只重连**那一台外设**（按 CoreBluetooth 标识 `retrievePeripherals`，取不到时只接受扫描到的同一标识），重新读值，地址必须是所选的（`BridgeBLESelector(pairingAddress:)`）且窗口仍开着，
  再按原流程开通道配对。配对时不看首选地址和排除集；flags 字节（偏移 10，可选；缺省 = 未知）每次连接都重新读。
  HELLO_ACK.flags 里 PAIRING_OPEN 是 **bit2**，BLE 特征值里是 **bit0**。配对连接同样要求 AUTH_REQUIRED = 1 与 ENCRYPTED = 1。

**失败（全部类型化、不可重试，`BridgeLinkCloseReason.pairingFailed(BridgePairingFailure)`；什么都不保存，已存的 PSK 原样保留）。**

| 情形 | 引擎行为 | `BridgePairingFailure` | 界面文字（要点） |
|---|---|---|---|
| HELLO_ACK `PAIRING_SUPPORTED = 0` | 不发 PAIR_REQUEST，直接关 | `.notSupported` | 固件不支持配对；更新固件 |
| Bridge 对 PAIR_REQUEST 回 `ERROR(UNEXPECTED_MESSAGE)`（不支持配对的固件） | — | `.notSupported` | 同上 |
| `PAIRING_SUPPORTED = 1`、`PAIRING_OPEN = 0` | 不发 PAIR_REQUEST | `.windowClosed` | 配对窗口关着——按桥上的按键再试 |
| `ERROR(PAIRING_NOT_ALLOWED)`（0x010A：窗口关了 / 另一次配对在进行 / 桥内部失败） | — | `.notAllowed` | 窗口关了或桥忙——按按键再试 |
| `AUTH_REQUIRED = 0`（不论 `ENCRYPTED`；含冒充的 flags 组合 0x06）或没有 `ENCRYPTED` | 不发任何东西 | —（与普通连接相同的 `.bridgeUnsupported`，§5.1b） | 桥关闭了认证 / 不支持加密会话，不能使用 + "Nothing was stored."；被拒的是已配置的桥时 ESP32 卡片同时进入 "Not supported"，从搜索里选出的别的桥则不会（§5.1b「App」） |
| 生成临时密钥失败 | 不发 PAIR_REQUEST | `.keyGenerationFailed` | 无法创建配对用的密钥 |
| shared 全 0 / 密钥协商抛错 | 发 `ERROR(UNEXPECTED_MESSAGE)`，不发 AUTH | `.invalidBridgeKey` | 桥发来无效密钥，已停止 |
| PAIR_RESPONSE < 32 字节 | 同上 | `.malformedResponse` | 应答格式错误，重试 |
| 新 PSK 的 AUTH 被拒（`ERROR(AUTH_FAILED)`）或 mac_bridge 不符 | 后者发 `ERROR(AUTH_FAILED)` | `.notCompleted` | "Pairing did not complete, try again." |
| 配对过程中掉线 / 超时 / 其它 ERROR | — | `.interrupted(原因)` | 被中断，未保存，重试（AUTH 已发出且是掉线 / 超时则留待定密钥，见下） |
| 用户取消 | `.localRequest` | — | 不弹窗；若之前在用已存 PSK 正常连接则恢复（AUTH 已发出则留待定密钥） |
| 当前阶段到期（期限，见下） | 同取消（`.localRequest`） | — | 搜索中一直没见到开窗的桥："No bridge with an open pairing window was found. Press the BOOT button on the ESP32, then tap Pair again."；搜索时蓝牙一直不可用："Bluetooth was not available, so no bridge could be looked for. …"；等用户选择时："No bridge was chosen in time. …"；连不上所选的桥："Could not reach bridge <地址>. …"，其它 "Could not reach the bridge. Check that it is powered and nearby, then try again." |

**只有行为异常的桥才会触发的两处行为**：不在配对时收到 `PAIR_REQUEST` / `PAIR_RESPONSE`，与其它意外握手帧相同，按协议违规关闭连接
（`.protocolViolation` + `ERROR(UNEXPECTED_MESSAGE)`；READY 之后则忽略）；不在配对时收到的 `ERROR(0x010A PAIRING_NOT_ALLOWED)` 不可重试
（`BridgeErrorCode.isRetryable` 为假）。

**宿主规则（§4.5「Host 何时可以配对」）。** 只在用户明确点击时配对；看到 BLE 特征值的 flags 或 HELLO_ACK 的 PAIRING_OPEN、或收到 `AUTH_FAILED`
都**不会**自动配对（这些标志没有认证，冒充的桥可以随意设置）；它们只用于在用户点击之后挑选 / 排序候选和提示。配置了 PSK、未请求配对的引擎对任何 flags 组合、
以及在 `AUTH_FAILED` 之后，都不发 PAIR_REQUEST。已存的 PSK 在新配对完全成功（mac_bridge 校验通过）之前一直保留。

**AUTH_OK 丢失（§4.5 允许的补救）。** 配对连接发出 AUTH 之后，桥**没有任何回应**就结束时，候选 PSK 作为「待定密钥」只**保存在内存**里
（`engine.hasPendingPairingKey`）。规则：

- **何时保留**：只有在 AUTH 发出之后（`pairingStage == .verifying`）因传输断开、握手超时、链路死亡或本地取消（Cancel、配对期限、断开）而结束时。
  桥回了明确的 `ERROR`（如 `PAIRING_NOT_ALLOWED`、`AUTH_FAILED`）、mac_bridge 不符或其它意外帧时**不保留**：桥已经作答，没有发 AUTH_OK，也就没有提交新密钥。
- **何时使用**（每个待定密钥只试一次，不发 PAIR_REQUEST，普通握手用它认证；mac_bridge 校验通过才提升为正式 PSK，同样发 `.paired`、存 Keychain，否则丢弃）：
  (1) 存有 PSK、之后的普通连接得到 `AUTH_FAILED` / mac 不符时，`ESP32Transport` 立即用 `usingPendingPairingKey: true` 再连一次；
  (2) **首次配对**：没有存 PSK 时永远不会有 `AUTH_FAILED`（没有 PSK 时在连接之前就拒绝），所以没有 PSK（且 Keychain 不是读不出）而引擎持有未过期的待定密钥时，
  `openConnection` 直接用它连一次（桥同样必须证明该密钥）。
- **何时丢弃**：试过一次之后（无论成败）；一次普通连接用已配置的 PSK 认证成功时（说明桥没有提交它，以后的 `AUTH_FAILED` 不得再拿它去试——
  否则中断配对时的对端日后冒充桥就能顶替有效的 PSK）；保留 **5 分钟**（引擎时间，`BridgeClientEngine.pendingPairingKeyLifetime`，每次引擎输入和
  `hasUsablePendingPairingKey(now:)` 时检查）之后；新的配对开始、PSK 改变或 Forget This Bridge 时。
- **提示**：没有进行中的配对而待定密钥被提升时，`ESP32Transport` 把它当作一次结束的尝试上报：`pairingAttemptID` 加一，`onPairingFinished(.interruptedPairingCompleted(date))`，
  界面弹窗 "The interrupted pairing completed; the new key is stored."，日志记一行（不含密钥）。

选内存而不是 Keychain 的「pending」条目：AUTH_OK 丢失到下一次连接通常只隔几秒；不在磁盘上多留一个未确认的秘密；App 被杀则退化为规范的默认行为（重新配对）。

**期限。** 一次配对尝试始终有一个期限（`ESP32Transport.pairingDeadline`，只经 `armPairingDeadline` 为当前尝试的 id 撤销并重新设定）：从用户点击起 60 s
（`pairingOverallTimeout`，覆盖搜索阶段：等按 BOOT、蓝牙不可用、找不到开窗的桥）；搜索第一次见到开窗的桥、开始 3 s 收集时，至少还剩收集时间 + 30 s（`pairingStageTimeout`）；
向用户提供选择时（`.pairingCandidates`）至少还剩 30 s；用户确认 / 选择之后（`choosePairingBridge`）重设为 30 s，覆盖 LE 连接、开通道、握手和密钥交换。
分阶段设定的原因：若只在点击时设一次 60 s，按 BOOT 晚时会在收集中、用户确认中，甚至 AUTH 已发出的密钥交换中到期，使桥拿到新密钥而 iPad 只有待定密钥。
到期即以失败结束，与取消一样处理已发出的 AUTH；尝试以任何方式结束时期限即被撤销（`clearPairingAttempt`），之后不会再触发。
文字按到期时所处阶段区分（见上表）。

**PSK 存储。** 成功后 `ESP32Transport.pairingSucceeded`：Keychain（generic password，service `io.github.chaos-mnt.espcarkit.bridge`，account `psk`）+ UserDefaults `ESP32Bridge.pskPairedAt`
（非秘密，标记「set by pairing」与时间）及 `ESP32Bridge.pskPairedBridge`（所配桥的 BR/EDR 地址，非秘密，与前者一起存取 / 清除）。
所配桥的地址取自特征值；特征值没有给出地址时取随后的 BRIDGE_READY（`rememberPairedBridgeAddress`：BRIDGE_READY 只在新密钥的 AUTH_OK MAC 校验通过之后、经新密钥加密到达，所以这个地址来自刚配对的桥）。
该地址记为首选 BLE 桥，**替换**原有的首选桥（否则换了板子时旧板子的地址会一直是 App 唯一去找的桥）；不触发重连（引擎已在用新 PSK）。
Keychain 写失败时新 PSK 仍在内存里用到 App 退出，并以失败结果提示。

**「需要重新配对」。** 存有 PSK 而桥回 `AUTH_FAILED`（握手中，或在线时因长按清除绑定而收到）或 mac 不符：`BridgeLinkCloseReason.suggestsPairingAgain`，
重试行为不变（本来就不可重试），ESP32 卡片与详情页标题区显示 "Needs pairing again" 与提示 "The bridge no longer accepts this key — pair again."。被别人的成功配对顶替的会话收到
`SESSION_REPLACED`（不自动重连），之后再连即 `AUTH_FAILED` → 同上。

**界面。** 界面见 §9「ESP32 详情页」与「Pair ESP32 页」。
**配对候选必须让用户看到**：「窗口开着」的标志没有认证，邻居的桥或恶意设备也能声称；被配上的桥之后会收到 iPhone 的 Wi-Fi 密码。所以从不不声不响地取第一个：
收集候选（见上）；恰好一个 → 先确认（"Pair with bridge <地址>? Signal: …"）；多个 → "Pair with which bridge?"（地址 + 信号强弱，按 RSSI 排序，
两台声称同一地址时标注）；Cancel 结束这次配对；期限内一直没有 → 上面的「没找到开窗的桥」文字。
所配桥的地址显示在 Diagnostics 的 Bluetooth Address 行，Key 行为 "Paired on <日期>"（从不显示密钥本身），供用户与板子核对。配对进行中详情页与 Pair ESP32 页都不能下滑关闭。
CarPlay 运行中（与扫描相同的条件 `scanBlockedByAirPlay`）或 iPhone 会话正在连接 / 运行时（`receiverSessionActive`）拒绝配对：配对会断开会话所用的桥链路。

**安全说明（§4.5「安全性」）。** 交换在明文通道上进行，属于「配对窗口 + 首次信任（TOFU）」，桥没有显示屏，做不了数字比对：
- 只旁听的人得不到 PSK（X25519 + HKDF）。
- 能主动冒充的人必须在窗口开着时在场，并抢在真正的 Host 之前完成；用户唯一的察觉途径是自己的配对失败或之后认证失败。
- 处在通信路径上的中继者（BLE 中继）可以在窗口期内同时与两边各完成一次配对，两边都显示成功，之后流量都经过它；只有它离开路径时才暴露。这是没有显示屏的 TOFU 的固有限制。
- 窗口期内占住握手名额只能造成拒绝服务；配对本身不加密握手之后的流量——那由 §5.1b 的会话加密负责（必选；配对连接本身也加密，会话密钥取自这次配对导出的 PSK）。新板子应尽快配对。

### 5.1b 会话加密（`BRIDGE_PROTOCOL.md` §4.6；规范里可选，本 App 必选）

依据：`BRIDGE_PROTOCOL.md` §4.6、§4.1 / §4.2 的 flags、§8.1（加密会话 DATA 上限 4080）、§10（`0x010B` / `0x010C`）、§12（CryptoKit 提示）；
向量为 ESP32 固件仓库 `tools/tests/vectors.json` 的 `encryption` 段（快照即 `bridge-protocol-vectors.json`，§5.1a）。

**后果。**
- 不支持 §4.6 的固件不能使用（"This bridge does not support encrypted sessions. Update the ESP32 firmware."）。
- 构建时关闭了认证的桥（`AUTH_REQUIRED = 0`，没有 PSK，所以也不能加密）不能使用（"This bridge was built without authentication and cannot be used."）。
  App 没有「允许无认证的桥」的选项，也没有不带 PSK 的会话；没有 PSK 时在连接之前拒绝（配对与中断配对的待定密钥除外）。
- 防降级无条件生效：路径上抹掉 HELLO 请求位或 HELLO_ACK 的 `ENCRYPTED` 位，连接在发出 AUTH 之前就结束。

**协商。**
- 每个 HELLO（普通、配对、待定密钥连接）的 payload 第 6 字节（flags）都置 bit0 `ENCRYPTION`。不支持加密的固件忽略这个字节。
- HELLO_ACK 的检查顺序：版本 → `ENCRYPTED` 答复了一个没有的请求（只有测试改写 HELLO.flags 才能造出）→ 协议错误：明文 `ERROR(UNEXPECTED_MESSAGE, "ENCRYPTED …")`
  并关闭（`.protocolViolation`，按退避重试；此时我们只发过 HELLO）→ `AUTH_REQUIRED = 0`（**不论 `ENCRYPTED` 位**：§4.6 不允许二者同时出现，这样的桥无论如何不能用）
  → `.bridgeUnsupported(.authenticationDisabled)` → 没有 `ENCRYPTED` → `.bridgeUnsupported(.noEncryption)` → 配对 / PSK。两种 `.bridgeUnsupported` 都**只发过 HELLO**
  （不发 AUTH，配对连接里也不发 PAIR_REQUEST），不发 ERROR，**不可重试**；配对连接与待定密钥连接上也是同一个结果（不归入 `.pairingFailed`）。
  这是规范说的唯一防降级手段：握手 MAC 不覆盖 flags；不支持加密的固件与被抹掉请求位的路径在 Host 看来一样。
- 通过后：在 AUTH 入队的同时导出密钥；DATA 上限 = HELLO_ACK.max_payload（≤ 4096）− 16，即 4080。

**密钥。** `BridgeSessionEncryption.deriveKeys`：`key_h2b` / `key_b2h` = HKDF-SHA256（IKM = PSK 的 UTF-8 字节，即 §4.3 的 HMAC 密钥；salt = client_nonce || server_nonce；
info = 13 字节标签 `"EBRG1 enc h2b"` / `"EBRG1 enc b2h"` || HELLO.flags || HELLO_ACK.flags，两个 flags 字节都按线上原值，包括不认识的位；L = 32）。
PSK 取 AUTH 所用的那个：普通连接为配置的 PSK；配对连接为这次配对导出的新 PSK（`handlePairResponse`）；「AUTH_OK 丢失后用待定候选再试一次」的连接为那个候选。
HKDF 中间值（PRK）用后清零；密钥只存在两个 `BridgeFrameCipher` 里，`transportClosed` / 下一次 `transportConnected` 时清零丢弃（Swift 可能复制值，属尽力而为）。不写日志，`BridgeSessionKeys` 的描述是 `<redacted>`。

**帧格式。** ChaCha20-Poly1305（RFC 8439）。8 字节帧头留在明文，`length` 改为明文长度 + 16，整个帧头就是 AAD；payload = 密文 || 16 字节 tag；
nonce = 4 个零字节 || 64 位大端计数器，每个方向从 0 开始各自加 1，不在线上传输。线上 `length` 上限仍是 4096，所以明文上限 4080：
`send` 按 `maxPayload`（4080）切 DATA（流量控制的字节核算不变，仍按明文负载计；写缓冲的合并上限按封装后的帧长计）。

**哪些帧加密。** 按协议，HELLO、HELLO_ACK、PAIR_REQUEST、PAIR_RESPONSE、AUTH、AUTH_OK、AUTH_OK 之前桥发出的 ERROR 以及我们在 AUTH 之前发出的 ERROR 是明文——
这是握手本身，不是「不加密的会话」。我们在 **AUTH 之后**发出的每一帧（含心跳 PING、
命令、DATA、我们最后的 ERROR）都加密；桥在 **AUTH_OK 之后**发来的每一帧（第一帧是 BRIDGE_READY，含它最后的 ERROR）都先解密再处理。AUTH_OK 本身是明文，
同一次读里紧跟其后的帧已经按加密处理（逐帧切换）。AUTH 还没交给传输层就关闭了（例如 HELLO_ACK 之后马上分帧错误）时，最后的 ERROR 仍是明文——那时我们还没发过 AUTH。

**计数器为什么不会重复、也不会跳号。** 封装在帧真正交给 I/O 层的那一刻、按交出的顺序做（`BridgeOutboundQueue.nextWrite(frameOverhead:encode:)`
逐帧回调；AUTH 帧明文写出，其后的每一帧封装）：
- 计数器只在一帧成为交出缓冲区的一部分时才占用。在此之前从队列里丢掉的帧（RFCOMM 会话关闭时丢弃的 DATA、关闭时 `clearQueued` 腾位置给最后的 ERROR、
  因超时撤回的命令 / PING）从未占用计数器，所以线上的计数器连续。
- 交出的缓冲区不会被重新封装或重发：队列没有重发路径，同一时刻只有一个写在途；I/O 层（`ESP32Transport.pumpWrites`）要么把它写完（`writeCompleted`），要么断开连接。
  断开即 `transportClosed`，密钥清零；新连接有新的 nonce、新的密钥，计数器从 0 开始。因此同一（密钥，计数器）不会用于两个不同的帧。
- 接收方向只在一帧通过校验后加 1；失败时不加，而且连接随即结束。
测试：`EncryptionTests`（丢帧与最后的 ERROR 前后计数器连续），以及引擎产生的每个 H→B 帧与向量的逐字节比对。

**失败处理。** 线上 `length < 16` 或 tag 校验失败 → 致命：发 `ERROR(DECRYPT_FAILED, "frame does not verify")`（我们的发送方向完好，照常加密）并关闭，
`.decryptFailed(BridgeDecryptError)`；该帧的任何字节都不会被使用，同一次读里其后的帧也不再处理；不尝试重新同步。桥发来的 `ERROR(DECRYPT_FAILED)` 为 `.bridgeError`。
两者都**可重试**：新连接有新的密钥，偶发的损坏会恢复；但 `ReconnectPolicy` 在连续 3 次解密失败（中间没有别的关闭原因；中间到过 READY 也不清零，免得「先放行握手再篡改」的路径造成无限循环）后停止，
`ESP32Transport` 显示「…; stopped after 3 in a row — something may be altering the connection. Tap Try Again on the ESP32 screen, or Connect on an iPhone card, to try again.」；用户的 Connect / Try Again（`connect()` → `reconnectPolicy.reset()`）重新计数。
`ERROR(ENCRYPTION_REQUIRED)`（桥只接受加密会话而 HELLO 没有请求）：我们总是请求，所以它只能说明桥看到的 HELLO 被改过；描述为
"the bridge says this connection did not request encryption, although this app always does (ERROR ENCRYPTION_REQUIRED): something on the way may have altered the handshake"，
不可重试（同一路径重试结果相同）。两个错误码都有名称与可读描述（`BridgeLinkCloseReason.describe`）。
`.bridgeUnsupported` 与 `ENCRYPTION_REQUIRED` 在 BLE 无首选桥时与认证类失败一样会排除该桥（`BridgeBLESelector.excludes`，§3a）。

**引擎接口。** 没有任何加密开关：`BridgeClientConfiguration` 里没有加密策略，也没有接受无认证的桥的选项；每个 `.ready` 都是加密会话
（没有单独的「这条连接是否加密」标志或事件，App 在 `.ready` 时记一行 "session encrypted (ChaCha20-Poly1305)"）；拒绝为 `BridgeLinkCloseReason.bridgeUnsupported(BridgeUnsupportedReason)`，
其 `description` 就是给用户的文字。AEAD 是 `engine.aead`（`BridgeAEAD`，缺省为包内纯 Swift 的 `ChaCha20Poly1305`，供 Linux 测试）；
设备上注入 `CryptoKitAEAD`（`ChaChaPoly.seal` 后取 `.ciphertext` 与 `.tag`，不用 `.combined`；打开用 `SealedBox(nonce:ciphertext:tag:)`），与纯 Swift 实现字节相同。
纯 Swift 实现按 RFC 8439 文本写成（Poly1305 用 26 位分肢），无依赖秘密的分支或下标，tag 用常数时间比较且先校验后解密。

**App。**
- 没有加密设置：没有开关，也不按桥或按承载区分；认证与加密总是要求。
  Keychain 里没有配对记录的密钥（Diagnostics 的 Key 行显示 "Stored"）用法与配对密钥相同，同样必须加密。
- 被拒（`.bridgeUnsupported`，普通连接上 `ReconnectPolicy` 停止时；配对连接上随配对失败一起）→ `ESP32TransportStatus.unsupportedBridge`：**不自动重试**，ESP32 卡片
  （`DeviceStatusInput.bridgeUnsupportedText`，状态 "Not supported"）与详情页标题区状态 "Not supported" 与提示行显示上面两句之一。
  配对连接上只在被拒的桥就是 ESP32 卡片所代表的已配置的桥时才设这个状态（首选 BLE 桥，没有首选桥时为所存密钥的配对桥；
  `ESP32Transport.pairingTargetsConfiguredBridge`）：从搜索里选出的别的桥被拒，只作为配对失败报告（"… Nothing was stored."），不把已配置的桥标为不支持。
  用户点 Connect / Try Again / Pair、链路 READY、换了密钥、Forget 时清除。BLE 无首选桥时被拒的桥进排除集、继续找别的桥；
  扫描窗口内找不到别的桥、而被排除的桥全部是 `.bridgeUnsupported` 时，同样进入这个状态（§3a「排除集」）。
- Diagnostics 的「Encryption」行：READY 时 "ChaCha20-Poly1305"；未连接时 "ChaCha20-Poly1305 (always)"；被拒时 "Not supported by this ESP32 (ChaCha20-Poly1305 required)" /
  "Not possible: this ESP32 has no authentication"（`BridgeDetailLogic.encryptionDescription`）。没有任何「off」字样。

**测试。** 包内所有引擎测试都在加密会话上运行（`FakeBridge` 缺省支持 §4.6，另可模拟不支持加密、关闭认证、路径抹掉请求位）；测试链路记录的帧是按主机方向密钥解开后的明文，
AUTH 之后解不开的主机帧直接让测试失败，所以只看帧类型的断言不会在封装出错时空过。拒绝测试比较的是线上的全部字节：恰好一个 HELLO 帧。

**保护什么、不保护什么（§4.6「安全性质」）。**
- 只旁听的人（BLE 嗅探）得不到握手之后的任何内容：iAP2 引导里 iPhone 要加入的 Wi-Fi 的 SSID 与密码（0x5703、0x4301）、
  Status Body、DATA、命令与事件。不持有 PSK 的人无法注入、篡改、重放、调换或丢弃中间的帧而不被发现。
- 握手本身仍是明文：BLE 上冒充桥的设备拿到 `mac_host` 后仍可对弱 PSK 离线穷举，所以 PSK 必须是高熵随机值（§3a「安全」）。
- 没有前向保密：会话密钥只由 PSK 和明文 nonce 导出，PSK 泄露（串口日志、Host 的存储）后以前录下的会话都能解密；重新配对只保护之后的会话。
- 配对窗口内的中继攻击不受影响（中继者自己就是配对的一方，持有 PSK）。
- 不隐藏流量特征：帧类型、`id`、长度、时序可见。
- 截断：没有经过认证的关闭消息，路径上的攻击者可以在任意帧边界切断连接，与普通断线无法区分。
- 降级：无条件防住——不带 `ENCRYPTED` 的 HELLO_ACK 在 AUTH 之前就结束连接；路径上同时改动两边 flags 而仍选择加密时，双方导出的密钥不同（flags 进入 HKDF info），第一个加密帧就校验失败。

### 5.2 RFCOMM 会话 + 自动连接

`RfcommSessionState`：`idle` / `connecting(BDAddr?)` / `open(RfcommSession)`。

- `idle → connecting`：自动连接发出 RFCOMM_CONNECT，或 BRIDGE_READY 快照带 `connecting` 标志。
- `connecting/idle → open`：RFCOMM_OPENED（任一方向；`sessionID == 0` 被忽略；同 ID 重复为幂等；不同 ID 则旧会话以 `.superseded` 结束）。
- `connecting → idle`：RFCOMM_CONNECT_FAILED、命令被拒/超时、`connectingGuardTimeout`（默认 40 s）。
- `open → idle`：RFCOMM_CLOSED（`RfcommSessionEndReason.bridge`）、Bridge 链路关闭（`.linkClosed`）、快照里没有该会话（`.resynchronized`）、被新会话取代。

`RfcommAutoConnectStatus`：`disabled`、`waitingForBridge`、`waitingForBluetooth`、`sessionOpen`、`connecting`、`waitingToRetry(until,failures)`、
`queryingBonds`、`needsPairing`、`ambiguousBonds(count)`、`noTarget`、`pausedForInquiry`。`RfcommAutoConnectPolicy.evaluate` 的判定顺序：未启用 → Bridge 未 ready →
BT 未 WORKING → 会话已开/连接中 → 扫描进行中（`pausedForInquiry`，只是闸门，不计失败、不动 `notBefore`）→ 请求在途 → 无目标 → 未到 `notBefore`（退避）→ 发 `connect` 或 `listBonds`。目标选择：`phoneAddress`（配置）>
ACL 对端（**仅当它已绑定**，避免替未绑定设备发起配对；绑定未知则先 LIST_BONDS）> 唯一绑定——这是包的默认；**App 关闭了后两项**，只用选中的手机，
没有就 `noTarget`（见第 4 节第 5 步）。时间参数（`RfcommAutoConnectConfiguration` 默认）：
`initialDelay` 0.5 s；失败退避 `retryDelay` 3 s 倍增、上限 30 s；会话关闭后 `reopenDelay` 3 s（本机主动关则 `localResetDelay` 0.5 s）；
BUSY 每 1 s 重试、连续最多 20 次后按失败计；会话存活不足 `minStableSessionDuration` 5 s 算失败（走退避）。需要用户操作的失败（配对被拒、Link Key 不匹配）后至少等 `userActionRetryDelay` 10 s；用户点重试不受此限。

### 5.2a 扫描（inquiry，`BRIDGE_PROTOCOL.md` §5.11 / §6.9 / §6.10）

- `BridgeClientEngine.startInquiry(durationUnits:disconnectingRFCOMM:now:completion:)`：完成回调只表示 Bridge 是否接受（RESPONSE(OK)）；之后是
  `.inquiryStarted`、每个地址首次出现时的 `.inquiryResult`、恰好一个 `.inquiryEnded(.completed | .aborted)`。§6.9：同一地址一次扫描最多出现两次——
  第一次名称为空时 Bridge 会补报一次带名称的结果；引擎按地址原位更新 `inquiryResults` 中的条目（位置不变，RSSI / CoD 取新值）并再发一次
  `.inquiryResult`（消费者按地址替换），名称非空且与已存的不同时同样更新；没有新信息的重复计入 `toleratedEvents` 后丢弃。
  列表上限 `inquiryMaxResults`（64），超出的新地址只计入 `inquiryResultsNotShown`（每个地址一次），在扫描结束提示里显示。
  `cancelInquiry` 返回 `.stopping`（随后 INQUIRY_COMPLETE，reason 通常 1，控制器未确认时 2）或 `.notRunning`（含 COMPLETE(0) 抢在 NOT_CONNECTED 前的竞态）。
- 状态：`inquiryActive`（启动中——含 BUSY 重试、为扫描关闭 RFCOMM——或运行中）、`inquiryRunning`、`inquirySupported`（nil / true / false，每条桥连接重置）、`inquiryResults`、
  `inquiryResultsNotShown`、`inquiryBlockedByRFCOMM`（引擎自己拒绝扫描的判据，App 用它决定按钮文字与是否先确认）。
- 与 RFCOMM 互斥：RFCOMM 会话打开 / 连接中 / RFCOMM_CONNECT 在途时本地拒绝（`.rfcommActive`），不动会话；只有显式 `disconnectingRFCOMM: true`
  （Add iPhone 页的「Disconnect iPhone & Search」，用户确认后）才先用 INQUIRY_CANCEL 探测固件是否支持（不支持、探测超时或回复畸形时都以错误结束、不动会话），再 RFCOMM_DISCONNECT(0)，等会话消失后发 INQUIRY_START。
  释放期间（含 INQUIRY_START 因手机重新连入而得到 BUSY 之后）出现新的会话 ID 时，对它再发 RFCOMM_DISCONNECT(会话 ID)，最多 3 次，之后 `.rfcommKeptReopening`。
  `inquiryActive` 期间自动连接为 `pausedForInquiry`；扫描结束后立即恢复，不计失败（为扫描取消的主动连接 CONNECT_FAILED(CANCELLED) 也不计——即使扫描启动在此之前已被取消或失败，
  引擎会记住「为扫描取消了连接」直到该事件到达）。
- BUSY：每 1 s 重试，直到第一个实际发出的 INQUIRY_START 之后 `inquiryBusyRetryWindow`（12 s）→ `.busy`（探测与释放 RFCOMM 的时间不计入）。UNSUPPORTED → `.unsupported`，本连接内记住，之后本地拒绝。
- AirPlay 期间不为扫描碰蓝牙：`WirelessBridgeCoordinator.startScan` 在 `scanBlockedByAirPlay`（AirPlay 控制连接打开、StartSession 保持（含结束后的去抖）、蓝牙因 AirPlay 被压住，或 Fit to Window 进行中）时，
  普通扫描和「Disconnect iPhone & Search」都拒绝（提示 "Scanning is unavailable while CarPlay is running."），Add iPhone 页同条件下禁用搜索按钮。
  原因：后者关闭 RFCOMM 属于 `.localRequest`，不会触发 AirPlay 期间的蓝牙压制，扫描结束后 Bridge 自动连接会在 AirPlay 中途重开 RFCOMM。
- 复位：BRIDGE_READY → 运行中的扫描 `.aborted(.resynchronized)`、待决启动 `.resynchronized`；断链 → `.aborted(.linkClosed)`、待决启动 `.command(.linkClosed)`。
  守护：运行中 duration × 1.28 s + 15 s 无 INQUIRY_COMPLETE → `.aborted(.noCompletion)`。无已知扫描时收到 INQUIRY_RESULT 视为有扫描在运行（采纳），孤立的 COMPLETE 被容忍。
- App：`ESP32Transport.startInquiry` / `cancelInquiry` / `onInquiryResult` / `onInquiryComplete`，状态 `inquiryActive` / `inquirySupported`；
  `WirelessBridgeCoordinator.startScan` / `cancelScan`；Add iPhone 页的搜索步骤（Search for iPhone / Stop，时长 8 单位 ≈ 10 s，每次开始清空结果，补报名称时原位更新该行，点结果进入配对步骤，§9a）。
  日志（BRIDGE，会镜像到设备 syslog 并自动导出到文件）：扫描开始；每条结果只记主设备类（Phone / Computer / Audio / other 0xNN）、RSSI 和地址前三字节（OUI）加 `:…`，
  不记名称和完整地址（第三方设备的隐私）；结束（只含计数）。完整地址和名称只为用户选中并添加的设备记录（Add iPhone 的配对 / 添加日志、`selectPhone`）。屏幕上的结果列表照常显示名称和完整地址。

### 5.3 `AccessoryTransportState`（`ESP32Transport` 的实际用法）

- `idle`：初始；`disconnect()` 之后。
- `connecting`：`connect()` 后 BLE 承载建立（扫描 / 连接 / 开通道）/握手中；重连等待中；iPad 蓝牙不可用；CarPlay 期间暂停搜索（§3b）；会话因可重试的链路关闭而结束。
- `ready`：BRIDGE_READY 且无会话；会话关闭后（`resetSession` / 对端关闭 / ACL 丢失）。
- `open(peer)`：RFCOMM 会话已开。事件顺序：`.stateChanged(.open)` 先于 `.sessionOpened`（上层按 `AccessoryTransport` 注释依赖「`sessionOpened` 先于该会话的 `.data`」）；
  关闭顺序：`.sessionClosed` 再 `.stateChanged`。
- `failed(msg)`：没有 PSK（配对除外）、蓝牙权限被拒 / 不支持 LE；`ReconnectPolicy` 判定不可重试（版本不符、PSK 问题、桥不支持加密或关闭了认证、MAC 不符、不可重试的 Bridge ERROR、连续解密失败上限）。需要再次 `connect()`。

### 5.4 iAP2 链路：`IAP2LinkState`（`IAP2LinkTypes.swift`，`IAP2LinkEngine`）

`idle → detecting → negotiating → normal`，任一非 `idle` 状态都可到 `dead(IAP2LinkDeathReason)`。

- `start`：`idle → detecting`，发检测序列，每 `detectResendIntervalMillis`（1000 ms）重发；`initiateNegotiationImmediately`（隧道用，无线默认 false）时立即进 `negotiating`。
- `detecting` 下收到头 6 字节：等于检测序列 → `negotiating`（每 500 ms 重发 SYN）；不等 → 按 `detectMismatchPolicy`（默认 `.die`）。
- `negotiating` 下收到对端 SYN 并收到对 SYN 的 ACK → `normal`；ACK 早于对端 SYN → 按 `earlyAcknowledgementPolicy`（默认 `.die`）；对端参数不可用 → `.unusablePeerParameters`。
- 死因：`endOfStream`、`closedLocally`、`peerReset`（RST 位）、`detectSequenceMismatch`、`acknowledgedBeforePeerSynchronization`、`unusablePeerParameters`、
  `retransmissionLimit`、`queueLimitExceeded`、`outOfOrderLimitExceeded`、`outputLimitExceeded`、`eventLimitExceeded`。
- 控制位：`0x80` SYN、`0x40` ACK、`0x20` EAK、`0x10` RST（TDS 把 `0x20` 当复位，不同）。

### 5.5 引导阶段：`BootstrapStage`（`WirelessCarPlayStatus.swift`）

派生值（`deriveStage`，非独立状态变量）：`stopped`（未 running）→ `waitingForTransport`（无 link context）→ `linking`（链路非 normal）→
`identifying`（识别未 accepted）→ `authenticating`（识别已通过、认证未完成）；异常分支 `linkFailed`（链路 dead）、`identificationRejected`、`authenticationFailed`。
`ready` 之后取 `context.progress`，**只前进不后退**（`advance` 取 max）：`ready` < `wifiConfigurationSent` < `sessionRequested` < `transportNotified` <
`postTransportWiFiConfigurationSent`（枚举顺序即 rawValue 顺序）。`previousLink`（`WirelessCarPlayLinkOutcome`）保留上一条链路的 `furthestStage` 和结束原因。

### 5.6 识别 / 认证

- `IdentificationState`：`waiting` → `requested`（收 0x1D00，每次都重答）→ `informationSent`（0x1D01 已入队）→ `accepted`（0x1D02）｜`rejected([UInt16])`（0x1D03，带被拒参数 ID）；
  无法构造/发送 0x1D01（例如没有可用蓝牙地址）→ `failed(String)`。
- `AuthenticationState`：`waiting` → `certificateSent`（0xAA01）→ `challengeAnswered`（0xAA03）→ `succeeded`（0xAA05）｜`failed(String)`（0xAA04，或本地失败：证书长度不在 1…65525、
  0xAA02 缺参数 0、挑战长度不在 1…`maximumChallengeLength`、签名抛错）。失败只改状态与日志，不重试。
## 6. 生命周期与失败处理

| 事件 | 发生什么（代码依据） | 处置 |
|---|---|---|
| 承载断开（LE 链路 / L2CAP 通道）/ 握手失败 / 死链 | `ESP32Transport.linkDown` → `dropConnection` → `engine.transportClosed`，引擎关闭 RFCOMM 会话（`.linkClosed`）；Transport 发 `.sessionClosed(.transportLost)`，状态回 `.connecting`；session 结束当前 link，阶段回 `waitingForTransport` | **动作**：`ReconnectPolicy` 退避 0.5 s 起倍增、上限 5 s；BRIDGE_READY、`connect()`、iPad 蓝牙恢复时重置。iPad 蓝牙关闭时不重试，恢复后立即重连。不可重试的关闭原因（含连续 3 次解密失败）、蓝牙权限被拒、不支持 LE、没有 PSK → `.failed`，不再自动连。连续「本次搜索没找到桥」满 60 s 后，每次等待为 max(退避, 45 s)（`BridgeSearchPacing`，§3b「找不到桥时」）。CarPlay 期间（`setLinkSearchPaused`）不排重试、不开始新搜索，CarPlay 结束时立即找。无首选桥时被别人的桥拒绝的处理见 §3a「排除集」 |
| 本机 `disconnect()` | `engine.close`，状态 `idle`；RFCOMM 自动连接开关保持原样 | 不重连 |
| Bridge 发 ERROR | `BridgeLinkCloseReason.bridgeError`，是否重试取决于 `BridgeErrorCode.isRetryable`；Diagnostics 的 ESP32 Error 行 | 可重试则退避重连，否则 `.failed` |
| RFCOMM 被手机关闭 | RFCOMM_CLOSED → `.sessionClosed(.remote)`；自动连接开着时（会话中）：存活 ≥ 5 s 的会话（`minStableSessionDuration`）3 s 后重开（`reopenDelay`），更短的算失败，按 3 s 起倍增、上限 30 s 退避 | **动作**：自动重开 RFCOMM，得到新 session ID，session 起一条全新 iAP2 link |
| ACL 丢失 | `ACL_DISCONNECTED` 只更新状态并写日志；随后 RFCOMM_CLOSED（`aclLost`）→ `.sessionClosed(.linkLost)` | 同上 |
| iAP2 链路死亡（重传上限、对端 RST、检测序列不符等） | `handleLinkState(.dead)`：记 `lastError`、`linkFailures`，发 `.linkDown`。RFCOMM 会话**保持打开**，链路停在 `dead`（`linkFailurePolicy` = `.reportOnly`） | **动作**：`BootstrapRecoveryPolicy` 2 s 后重置 RFCOMM 会话（见下方「自动恢复」）；不满足条件时只报告，由下一次 Connect 清除 |
| `endOfStream` / `closedLocally` 死因 | 不计入链路失败 | 无 |
| 识别被拒、认证失败、超时（identification 10 s / authentication 30 s / startSession 20 s） | 只改 `IdentificationState` / `AuthenticationState` / `timeouts`，写 `lastError`，发事件 | 不拆链；识别被拒 / 认证失败让自动恢复停下（见「自动恢复」）；超时本身由「30 s 无进展」规则处理 |
| 新 `.sessionOpened` 取代旧会话 | session 以 `superseded` 结束旧 link 再开新的；迟到的旧会话 `.sessionClosed` 被忽略（`stale session`） | 动作 |
| StartSession 后 15 s 无 RTSP 控制连接 | `armControlWatchdog`（`controlConnectionGraceSeconds`）写 `APP` 日志并置 `invitationUnanswered`（手机卡片提示，§9a「邀请无回应提示」）；Diagnostics 的 Invitation 行显示 `NO RTSP control connection from the phone` | **只报告**，接收端继续监听；75 s 规则见「自动恢复」 |
| AirPlay 控制连接打开 | `receiverControlConnected`：计数 +1，取消待执行的放行（4 s 去抖），会话运行时扣住 StartSession，自动恢复暂停，暂停找桥，写 `espcarkit-latest.log`（§9） | 无拆除 |
| 手机发 `disableBluetooth`（RECORD 之后每个 AirPlay 会话都发） | `NativeReceiver.onDisableBluetooth`（每个控制连接最多一次、仅在该连接仍打开时）→ `receiverPhoneRequestedBluetoothOff`：只记 `APP` 日志 `phone asked to drop Bluetooth; keeping the link` | 无：RFCOMM 会话、iAP2 链路和自动连接保持（下文「CarPlay 期间保持蓝牙」） |
| AirPlay 期间 RFCOMM 又被打开（`handleSessionTransportEvent`） | 新会话照常识别 / 认证，但 **StartSession 被扣住**（`holdsStartSession`）：手机的 0x4300 不应答（`startSessionHeld` 事件），扣住期间不计 startSession 超时 | **动作**：不二次邀请；最后一个控制连接关闭 4 s 后放行并应答 0x4300 |
| AirPlay 期间 RFCOMM 被关闭（非本机请求：手机断开 RFCOMM / ACL、桥链路断开） | `suppressBluetoothForAirPlay(after:)`：`autoConnectPolicy.holdOffDuringAirPlay()`，下一轮主队列 `applyAutoConnectPolicy` 关掉自动连接（日志 `RFCOMM session closed during AirPlay; bridge auto-connect held off until AirPlay ends`）；若这时 RFCOMM 已被手机重新连入则结束压制、保留会话。不算会话失败（AirPlay 建立后不依赖蓝牙）。要压住的原因：自动连接开着时，引擎会在 3 s 后寻呼手机，手机不应答就按 3、6、12、24 s… 退避重试，都在 AirPlay 期间（`AutoConnectSwitchEngineTests`）；规则来自 PlayPort：AirPlay 活跃时不碰蓝牙 | **动作**：AirPlay 结束 + 4 s 去抖后恢复自动连接并重新引导（下一行）；期间的 Fit to Window 走完整重连（§9b.6）。若是桥链路断开：CarPlay 期间不找桥（`BridgeLinkPolicy.searchPaused`，§3b），最后一个控制连接关闭时立即找 |
| AirPlay 控制连接全部关闭 | `receiverControlClosed`：计数归 0 → 告诉恢复策略「AirPlay 结束」；**4 s 去抖**（`releaseHoldDebounceSeconds`）后放行 StartSession 并应答被扣住的 0x4300（`answerHeldStartSession`），若有压制则 `endBluetoothSuppression` → `applyAutoConnectPolicy(retryNow: true)` 打开自动连接并立即重试；4 s 内再有控制连接则取消。**Fit to Window 快速路径进行中（`fastRefitActive`）时整行跳过**：不放行、不告诉恢复策略（否则 5 s 后会重置保持着的 RFCOMM），由快速路径自己邀请 | **动作** |
| 接收端停止 | `ReceiverViewController.stop` → `coordinator.receiverStopped()` → `stop()`：`autoConnectPolicy.sessionStopped()`（同时结束压制和手机卡片的 Pair Again）并关掉自动连接，`session.stop()`，`resetPhoneConnection(to: nil)` 关闭 RFCOMM 会话 / 取消正在寻呼的连接；**桥链路保持**（§3b；日志 `wireless bootstrap stopped; bridge link kept, Bluetooth to the iPhone closed`）。`start` 没用过时（Connect 还在等接收端监听、Fit to Window 的等待中 Cancel）直接返回，但期间做过手机卡片的 Pair Again（`phoneRepairPending`）时同样 `sessionStopped()`、关掉自动连接并关闭那次修复打开的 RFCOMM | **动作**：会话拆除（自动连接、RFCOMM、iAP2），桥链路保持；下一次 `start` 显式打开自动连接（§9a 第 8 条） |
| `NativeReceiver` 失败 | `fail` → `onFailure` → `ReceiverViewController.stop()`；Fit to Window 快速路径进行中则回退到完整重连 | 同「接收端停止」 |
| 手机重复发 0x4300 | `handleCarPlayAvailability` 每次都回 0x4301（扣住时除外），没有次数上限（0x5703 有上限，§8） | 无 |

**CarPlay 期间保持蓝牙**：iPhone 在每个 AirPlay 会话的 RECORD 之后，在 RTSP 控制连接或事件通道上发 `POST /command`，`type` 为 `disableBluetooth`。
App 只记一行日志、不照做：RFCOMM 会话和 iAP2 链路在整个 CarPlay 会话期间保持，自动连接保持开（`BridgeAutoConnectPolicy.phoneAskedToDropBluetooth()` 不改变任何输入），Fit to Window 因此可以经这条链路直接再次邀请手机（§9b.6），省掉 ESP32 寻呼 iPhone 的时间。
- **为什么**：重连时间主要耗在 ESP32 寻呼 iPhone。完整重连约 14–17 s，其中寻呼 2–14 s（偶发超时）；RFCOMM 关闭 1–2 s 后 iPhone 会自己断开 ACL，所以一旦关掉 RFCOMM 就保不住链路。手机接受在已打开的 iAP2 链路上再次发出的 0x4301，从 0x4301 到首帧不到 1 s（release 构建）。
- **会话期间链路上发生什么**：App 订阅了 NowPlaying / RouteGuidance / Power / Communications / CallState 更新（`WirelessMessages.subscriptions()`），手机在会话中持续发这些更新。它们在链路层被确认、在会话里计数（`unknownMessages`）、日志按 ID 限流、从不应答，不是错误；iAP2 链路引擎没有空闲超时，只有本端发包时的重传计时器。桥引擎在会话打开期间不再发 RFCOMM_CONNECT（自动连接开着也一样，`AutoConnectSwitchEngineTests`）。AirPlay 期间恢复策略暂停、StartSession 被扣住、扫描被拒（`scanBlockedByAirPlay`），与蓝牙是否保持无关。
- **手机仍自己断开 RFCOMM / ACL**：见上表「AirPlay 期间 RFCOMM 被关闭」。
- **AirPlay 会话自己结束（手机离开、断 Wi-Fi）而 RFCOMM 仍打开**：4 s 去抖后放行 StartSession；若会话期间手机发过 0x4300（被扣住），此时立即在原链路上应答 0x4301（不寻呼）；否则恢复策略在结束 5 s 后（`reinviteDelay`）重置 RFCOMM 一次（重开 RFCOMM → 寻呼 → 全新引导 → 邀请）。不会形成邀请风暴：新的邀请来源只有手机自己的 0x4300 与这一次重置，连续自动重置受下表的间隔与次数上限约束（`KeptBluetoothLinkTests`）。

**自动恢复（`BootstrapRecoveryPolicy`，纯逻辑，可在 Linux 测试）**：由 coordinator 喂入事件、按时间求值，决定是否 `transport.resetSession()` 以换新的 RFCOMM 会话（Diagnostics 的 Recovery 行与 `APP` 日志 `auto-recovery: …` 记录每次决定）。数值在 `BootstrapRecoveryConfiguration`。

| 情形 | 规则 |
|---|---|
| AirPlay 控制连接打开 | 从不重置，计时暂停 |
| iAP2 链路死亡且 RFCOMM 仍打开 | 2 s 后重置 |
| StartSession 之前 30 s 无引导进展 | 重置 |
| StartSession 之后 75 s 内没有 RTSP 控制连接 | 重置（手机加入 Wi-Fi、拿到地址可能要很久） |
| AirPlay 结束但链路仍在 | 5 s 内没有新的控制连接则重置：手机 Wi-Fi 恢复后既不自己重连 RTSP 也不重新宣告，需要主动重新邀请；其间发出的 StartSession 让规则回到上一行 |
| 连续自动重置 | 间隔 20 s 起，每次翻倍，上限 120 s |
| 清除连续计数与「放弃」状态 | AirPlay 会话建立（首个视频帧，或已到过 RECORD 的控制连接打开满 30 s；没到 RECORD 的连接不算）、下一次 Connect（`activate`）、桥设置变更（`resetBackoff`）、非本机请求的 RFCOMM 关闭（手机离开再回来） |
| 识别被拒 / 认证失败 | 不自动重置，直到下一次 Connect、桥设置变更，或某个会话走到 `ready` |
| 连续 8 次仍无效 | 放弃（"gave up"），直到上面的清除条件 |
| 无 RFCOMM 会话 | 不重置（重开 RFCOMM 是桥自动连接的事） |

自动恢复总是打开（没有开关）。需要用户处理的两种状态（识别被拒 / 认证失败、放弃）由下一次 Connect 清除（没有 Reset Session 按钮；Diagnostics 的 Recovery 行写作 "… then connect again"）。20 s 的最小间隔取自 PlayPort，其余数值是本项目自己的取值。

**手机消失的检测（`NativeReceiver`，RTSP 控制连接）**：
- 主要手段：内核 TCP keepalive，空闲 10 s / 间隔 3 s / 3 次探测（约 19 s），加连接丢弃时间 15 s（`keepaliveIdle` / `keepaliveInterval` / `keepaliveCount` / `connectionDropTime`）。
- 兜底：RECORD 之后，任一通道（控制、事件、视频、timing、音频）连续 30 s 没有入站活动才关闭（`sessionSilenceTimeout`）。
- 事件通道关闭后，若 6 s 内任何通道都没有活动则关闭（`eventCloseGrace`）。关闭后 0.5 s（`eventCloseActivityMargin`）之后才出现的活动算作手机还在，撤销 6 s 规则、恢复正常规则；
  0.5 s 之内的活动不算（可能是断开之前留在缓冲区里的包）。
- 看门狗晚到超过 5 s（`watchdogLateThreshold`：App 被挂起过，缓冲的包还没读）时本轮不关闭，按完整时限重新计时再查（每段晚到只一次）。
- RECORD 之前（及完整 TEARDOWN 之后）：120 s 没有控制连接字节才关闭（`setupSilenceTimeout`；手机可能在 RECORD 前空闲，消失由 keepalive 兜住）。
- RECORD 之后从不只凭控制连接静默而关闭。
- 诊断：RECORD 之后 RTSP 请求的最大间隔创新高且超过 5 s（`requestGapLogThreshold`）时记一行日志 `RTSP request gap N s (new maximum)`。
- 控制连接只有到过 RECORD 才可能被恢复策略算作「已建立的会话」（避免空闲连接被关闭、清除退避、再重置的死循环）。

线程：Transport、session、coordinator 全部在 main 队列，无锁；`ESP32Transport` 的每个承载（CoreBluetooth）/ 定时器回调都带「连接代数」`generation`，过期回调被忽略。

## 7. 配置与凭据

| 内容 | 位置 | 备注 |
|---|---|---|
| Bridge 自动接受配对 | UserDefaults `ESP32Bridge.autoAcceptPairing` — `ESP32BridgeSettings` | 默认 false，没有界面。RFCOMM 自动连接没有设置项：会话中开、会话之外关（`BridgeAutoConnectPolicy`，§9a 第 8 条） |
| 手机列表 | UserDefaults `Devices.phones.v1`（JSON：id、地址、名称、添加时间、最近连接时间）、`Devices.selectedPhone.v1`（选中的手机 id）、`Devices.pendingBondDeletions.v1`（待删 bond 的地址）— `PhoneStore`（DeviceModel 包）；`Devices.bridgeName.v1`（桥的最近名称，只用于显示）| 目标手机地址 `ESP32TransportConfiguration.phoneAddress` 只在内存：启动时取选中的手机，Connect 时设为该卡片的手机（`WirelessBridgeCoordinator.selectPhone`）。上限 16 台（`PhoneStore.maximumPhones`：ESP32 固件最多保存 16 条配对） |
| 首选 BLE 桥 | UserDefaults `ESP32Bridge.bleBridgeAddress`（桥的 BR/EDR 地址，§3a）— `ESP32BridgeSettings` | 配对或认证过的握手之后自动记住；Forget This Bridge 清除（没有手填或单独清除的入口，§9） |
| Bridge PSK | Keychain：generic password，service `io.github.chaos-mnt.espcarkit.bridge`，account `psk`，`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` — `ESP32BridgeCredentials`。只由配对（§5.1a）写入（没有手输密钥的入口，§9；Keychain 里已有的非配对密钥照常使用，Diagnostics 显示为 "Stored"）；来源标记在 UserDefaults `ESP32Bridge.pskPairedAt`（配对时间，非秘密）与 `ESP32Bridge.pskPairedBridge`（所配桥的 BR/EDR 地址），随密钥存取 / 清除 | 读失败（如 -34018、未解锁）时 `pskUnavailable = true`，**失败即关闭**（没有 PSK 就不连接，未认证的桥本来就一律被拒），不会当作「没有 PSK」；保存时 `pskUnavailable` 为真则不删除已存 PSK |
| Wi-Fi 密码 | Keychain generic password，service `local.tds.carkit.wifi`，account 为 SSID，`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`（上游 `WiFiCredentials`，`AirPlayCredentials.swift`）；SSID 在 UserDefaults `wifiSSID` | 都只在 Connect 时保存（§9a「Setup 与 Activity」）。没有信道设置：App 的编码下 0x5703 / 0x4301 固定发信道 0（§8） |
| 会话加密（§5.1b） | 没有设置（必选） | 会话密钥只在内存（`BridgeFrameCipher`），连接结束清零，不写日志 |
| AirPlay 身份（Ed25519 配对密钥） | 上游 `AirPlayCredentials` | |
| 配件身份文件 `certificate.p7b`、`leaf.cer`、`private.x963` | `IdentityFiles.locate()`：先 `Documents/Identity/`（Files App / USB 文件共享拷入；目录自动创建并标记 `isExcludedFromBackup`），再 bundle 的 `Identity/`（`scripts/build-ios.sh` 在三件齐全时从 `.local/Identity/` 注入 ipa）。取第一个**三件齐全**的目录；都不齐时返回 bundle 目录以走上游的「缺失」错误路径 | `.gitignore` 排除 `.local/`、`*.p7b`、`*.cer`、`*.x963`、`*.pk8` 等；不进 Git、不硬编码；日志只记目录来源 |

桥配置更新时，只有 PSK、`clientName`、自动接受配对或 `pskUnavailable` 变化才重连桥（`ESP32TransportConfiguration.needsReconnect`）；目标手机地址变化只影响下一次 RFCOMM_CONNECT。

**认证逻辑与凭据提供分离**：`WirelessCarPlaySession` 只认 `AccessoryAuthenticator`（`certificate: Data`、`sign(challenge:) throws -> Data`），包内不含任何密钥材料；
App 层的 `AccessoryIdentityAuthenticator` 把它接到 `AccessoryIdentity`（`TDSCarKitCore`）。换凭据来源（别的文件、Keychain、测试桩）无需改 session。

保密措施：

- `BridgeClientConfiguration` / `ESP32TransportConfiguration` / `WiFiNetworkConfiguration` / `WirelessCarPlayConfiguration` 都重写了 `description`、`debugDescription`、`customMirror`，PSK 与 Wi-Fi 密码显示为 `<redacted>`（密码只显示字符数）；`dump()`/`String(reflecting:)` 同样不泄漏。`ReceiverConfiguration` 的 `description` / `customMirror` 也不显示 Wi-Fi 密码。
- session 日志不含密码、证书、挑战、签名字节，只有长度（`certificate bytes=`、`challenge bytes=`、`signature bytes=`）；Wi-Fi 与 StartSession 的发送日志固定写 `passphrase=<redacted>`。
- `ESP32Transport` 不记录 PSK 和负载字节，只记长度；扫描结果只记设备类别、信号和 OUI。无 session 时的原始 RFCOMM 数据日志在 `WirelessBridgeCoordinator`，只记长度和前 16 字节，每个 RFCOMM 会话最多 200 行（此时 App 不发送任何内容）。
- 链路 trace 只保存包摘要（`IAP2PacketSummary`），不含负载。
- `DiagnosticLog` 要求调用方不得传入秘密（靠约定，无自动过滤）。

## 8. 无线会话配置（`WirelessCarPlayConfiguration`）

`WirelessCarPlayConfiguration`（WirelessCarPlay 包）描述一次无线引导。`WirelessBridgeCoordinator.start` 每次 Connect 时构造一份；没有设置界面。

**coordinator 设定的值**（其余字段取包默认值，见下表）：

- `wifi`（`WiFiNetworkConfiguration`）：Setup 的网络名与密码；安全类型 `.wpaWpa2`，密码为空时 `.none`；信道为常量 `WirelessBridgeCoordinator.wifiChannel` = `0`（「未知」：App 读不到所连网络的真实信道，也没有信道设置）；不设 BSSID（`nil`）。
- `allowOpenNetwork`：密码为空时 `true`（包默认 `false`）。
- `receiver`（`ReceiverEndpointConfiguration`）：接收端的 IP、AirPlay 监听端口、deviceID、公钥 `pk`、sourceVersion，即 0x4301 的内容。
- `identification.name` = 接收端名称（Setup 的 Name）；`identification.modelIdentifier` / `manufacturer` = `ESPCarKit` / `ESPCarKit`（包默认是 PlayPort 的占位值）。
- `identification.externalAccessoryProtocol` = `com.shilapi.xcertplay`（`WirelessBridgeCoordinator.externalAccessoryProtocol`，与包默认相同）。

**包默认值与可选值**：

| 字段 | 默认 | 可选值 / 作用 |
|---|---|---|
| `identification.bluetoothAddressPolicy` | `.adapterLocalAddress`（ESP32 本机 BD_ADDR；未知时回落为接收端 deviceID） | `.explicit(String)`、`.receiverDeviceIdentifier`。0x1D01 组 17 参数 3 填哪个蓝牙地址（`PROTOCOL_DIFF.md` §3.2） |
| `identification.profile` | `.playPortWireless` | `.tdsCompatible`：USB host + Bluetooth + "WiFiCarPlay" 组件，只声明 0x4300/0x4301，不发订阅和 0x5703 |
| `identification.externalAccessoryProtocol` | `com.shilapi.xcertplay` | `nil` 省略组 10（EA 协议声明） |
| `identification.routeGuidanceDisplay` | 非空 | `nil` 省略组 30 |
| `identification.messagesSentOverride` / `messagesReceivedOverride` | `nil`（自动推导） | 替换 0x1D01 声明的收发消息列表 |
| `identification.serialNumber` | `nil` → `CARPLAYWEB-<deviceID 去冒号>` | |
| `sendUpdateSubscriptions` | `true` | 仅 `playPortWireless` 下生效：识别、认证后发五条 Start*Updates |
| `startSessionEncoding` | `.playPort`（无线组 1 + pk + sourceVersion） | `.tdsCompatible`（有线组 0 + 无线组 1、空 pk、`509.11`；信道 0 时改发 36）。0x4301 的编码 |
| `earlyControlMessagePolicy` | `.deferUntilReady`（暂存，ready 后处理） | `.processImmediately`、`.ignore`。识别 / 认证完成前到达的 0x5702 / 0x4300 / 0x4E0E 怎么处理；0x4E0D 不受此限 |
| `maximumPreTransportWiFiConfigurationSends` / `maximumPostTransportWiFiConfigurationSends` | 5 / 2 | 0x5703 重发上限 |
| `timeouts.identificationMillis` / `authenticationMillis` / `startSessionMillis` | 10 s / 30 s / 20 s | 只报告，不拆链 |
| `linkFailurePolicy` | `.reportOnly` | `.resetTransportSession`：链路死后 session 自己换新 RFCOMM 会话。App 用 `.reportOnly`，由 `BootstrapRecoveryPolicy` 决定（§6） |
| `resetPreexistingTransportSession` | `true` | 启动时已有会话则先重置，让 link 看到手机的第一批字节（检测握手需要） |
| `link.detectMismatchPolicy` | `.die` | `.scanForDetectSequence`（逐字节丢弃直到找到检测序列）。检测序列前有多余字节时 |
| `link.earlyAcknowledgementPolicy` | `.die` | `.ignore`。手机在发 SYN 前就 ACK 本端 SYN 时 |
| `link.minimumRetransmitTimeoutMillis` | `100` | 对手机通告的重传超时取下限（通告 0 ms 且允许重传时不会立刻杀链） |
| `link.retransmitTimeoutMillis` / `cumulativeAckTimeoutMillis` / `maxRetransmissions` / `maxCumulativeAcks` / `maxOutstandingPackets` / `maxPacketLength` | 4000 ms / 500 ms / 4 / 3 / 4 / 0xFFFF | 本端 SYN 通告的链路参数 |
| `link.sessions` | 控制 10（v2）、EA 11（v1）、文件传输 12（v2） | 链路会话声明 |
| `link.reacknowledgeRepeatedPeerSynchronization` | `true` | 对端重复 SYN 时重新 ACK |
| `link.zeroAcknowledgements` / `initiateNegotiationImmediately` | `false` / `false` | `IAP2LinkConfiguration.tunnel` 预设为 `true` / `true` |

## 9. 诊断

- **`DiagnosticLog`**（`ios/Sources/CarPlayApp/DiagnosticLog.swift`）：线程安全的环形日志，上限 2000 行，行格式 `HH:mm:ss.SSS [MODULE] message`。模块：
  `BRIDGE`（Transport 与 Bridge 事件）、`IAP2`（session 的 link / identification / authentication / message 类别）、`SESSION`（session 的 session / transport /
  bootstrap / timeout / error 类别）、`RTSP`（接收端控制面）、`MEDIA`（媒体会话、首帧）、`APP`（coordinator 与用户操作）。
  Activity 页显示的就是它（§9a「Setup 与 Activity」）。
- **设备 syslog**：每行同时经 `DeviceLog.write` 写入 `os.Logger`（subsystem `io.github.chaos-mnt.espcarkit`），消息前缀固定 `ESPCK`；
  `scripts/log-ios.sh --tag [秒数]` 只保留 App 的 `ESPCK [MODULE] …` 行（`idevicesyslog -u <udid> -p ESPCarKit -m ESPCK`）；不带 `--tag` 时输出该进程全部系统日志 + ReportCrash。`ESP32Transport` 用 `DeviceLog.note("ESP32: …")`，自动转为 `BRIDGE` 模块。
- **ESP32 详情页（`BridgeDetailViewController`）**。点 ESP32 卡片打开（`.detail`）；空卡片的 Pair 打开同一个控制器的 `.pairing`（Pair ESP32 页）。只用系统列表行（`UICollectionViewListCell` + 内容配置，没有托管控件），行以 item identifier 标识，不按下标；4 Hz 轮询 `coordinator.status`，只重配内容变了的行，行出现 / 消失时才重建快照。文案与取舍是纯逻辑 `DeviceModel/BridgeDetailLogic.swift`（`header`、`pairingStatus`、`actions`、`otherPairedDevices`、`diagnostics`；Linux 测试 `BridgeDetailLogicTests`），`BridgeStatusPresentation.swift` 只把 `WirelessBridgeStatus` 映射成它的输入（卡片输入的桥那一半由 `DevicesViewController.bridgeStatusInput` 给出，卡片与本页共用）。

  详情页从上到下：
  1. 标题区：图标 + 桥名（桥上报的，或记住的）+ 一行状态，与 ESP32 卡片同一套文案（`DeviceCardLogic.bridgeCard`：Connected / Connecting… / Reconnecting… / Searching for the ESP32…（§3b，无圆点无转圈）/ Can't connect / Needs pairing again / Not supported / Bluetooth unavailable / Key unavailable）；空闲时没有状态行（`BridgeDetailHeader.status` 为 nil），**不显示 "Not connected"**。需要用户处理时下一行是卡片的提示（"The bridge no longer accepts this key — pair again."、桥不支持加密会话的说明、iPad 蓝牙说明、失败原因）；ESP32 详情页的 Pair Again… 进行中为 "Pairing…" + 当前步骤（"Press the BOOT button on the ESP32 now." 等）。下面一行 Firmware（已知时才有）。
  2. Other Devices Paired with the ESP32：桥上**不属于任何 iPhone 卡片**的配对（旧手机、其它设备），左滑 Remove → 确认 → DELETE_BOND；一个都没有时整个区不显示。已从 App 删除、桥上的删除还在排队的 iPhone（`PhoneStore.pendingBondDeletions`）也不列出：队列自己会删它（`runPendingBondDeletions`）。本页打开期间每条就绪的桥链路读取一次（LIST_BONDS；会话进行中不读、不能删）。区脚注说明它们占用桥上的 16 个配对位置。**取舍**：列表里的 iPhone 已经各有卡片（Delete 删掉它在桥上的配对，手机卡片的 Pair Again 修复配对），再列一遍是重复信息；用户在别处看不到、删不掉、却占桥上名额的只有这些「其它设备」，所以只列它们。
  3. Pair Again…（确认框：新密钥只在桥确认后替换旧的，失败时保留旧的；点 Pair 后按 BOOT；进行中变成 Cancel Pairing，配对进行中它总是可用）。iPhone 连接中或 CarPlay 运行时（`receiverSessionActive`）Pair Again… 禁用，行内第二行 "Not available while CarPlay is connecting or connected"（`BridgeDetailActions.pairEnabled`）；coordinator 的 `startPairing` 同样拒绝（`pairingUnavailableDuringSession`），因为配对会换掉会话正在用的桥链路。连接被放弃时（失败、桥不受支持、Keychain 读不出）或正在找不到桥（Searching）时多一行 Try Again（`coordinator.retryBridgeLink()`：立即尝试，并结束失败后停止；会话进行中也提供，因为链路不属于会话）。区脚注："To pair again, tap Pair Again, then briefly press the BOOT button on the ESP32."
  4. Forget This Bridge…（红色，单独一区）：确认框、Keychain 先删并核实（§9a「流程」）、`whenPresentationSettled` 等确认框收起后再关页面、Display 页每次刷新的 `closeBridgeDetailIfUnpaired` 兜底。会话进行中禁用并附说明。
  5. Diagnostics（一行，推入 `BridgeDiagnosticsViewController`，只读）：
     - ESP32：Name、Bluetooth Address、Signal（Strong / Medium / Weak · dBm）、Firmware、Protocol（如 "Version 1"）、Connection、Encryption（"ChaCha20-Poly1305"；桥不支持时说明）、Key（Paired on <日期> / Stored / Keychain 读不出 + 错误 / None；被拒时附 "rejected by the ESP32"；从不显示密钥）、Stored Pairings（"N of 16"）。未知的值整行不显示。
     - Counters：Reconnect Attempts、Received、Sent、Automatic Session Resets。
     - CarPlay Session（只在会话进行中）：iPhone Bluetooth（Connected / Connecting + 地址）、Bluetooth Auto-Connect、CarPlay Setup（阶段）、Invitation（StartSession 之后是否等到 RTSP 控制连接）、Recovery、Receiver（端口 · Bonjour）、AirPlay（控制连接数 · 帧数）、Media。
     - Last Errors（有才显示）：Connection、ESP32 Error、Last Attempt、CarPlay Setup、Skipped Bridges。
     - Log：View Log（`BridgeLogViewController`）、Export Log…（`BridgeLogExport`）。

  本页只显示桥链路的状态：链路由 App 在前台期间保持（§3b），打开时状态、固件和配对列表就是当前的。离开页面时只取消本页发起、仍在进行的桥配对。会话之外 RFCOMM 自动连接是关的（§9a 第 8 条），所以链路开着也不会连到手机；页面不留下任何影响下一次 Connect 的状态。

  有意不提供：手输密钥（密钥来自配对）、桥地址输入、自动恢复 / 自动连接开关（关掉只会让会话断了不恢复或连不到手机）、Reset Session（由自动恢复和下一次 Connect 取代）。

  Pair ESP32 页（`.pairing`）：一行状态 + 一个按钮。状态依次为说明（"Pair with your ESP32" / "Tap Pair, then briefly press the BOOT button on the ESP32."）→ 进度（"Waiting for Bluetooth…" 或 iPad 蓝牙说明 / "Press the BOOT button on the ESP32 now." + "A new or reset ESP32 also accepts pairing for 5 minutes after power-on." / "Looking for your ESP32…" / "Confirm the bridge to pair with."（多台时 "Choose the bridge to pair with."）/ "Pairing…"）→ 结果（成功：页面自行关闭；失败："Pairing failed" + 原因，按钮变 Try Again，不另弹窗）。按钮 Pair / Cancel Pairing / Try Again。iPad 蓝牙不可用时状态下面另有说明行。候选确认（一台也要确认、多台让用户选，**绝不自动选第一个**）、各段时限、下滑保护见 §5.1a。

- **日志限流**（`ChattyLogFilter` / `LogRateLimiter`，纯逻辑，WirelessCarPlay 包）：未处理的 iAP2 更新消息和嘈杂的接收端行，前 3 条原样写入，之后每 30 s 写一条汇总；找不到桥的重连循环行每 5 分钟汇总一次；握手消息、含 error / failed / rejected / timeout 等词的行从不限流。多路音频的 `Audio health (main|alt|aux)` 行各自采样，问题计数变化的行总是写入。
- **会话开始抓取**：每个引导开始时（新 RFCOMM 会话，`markBootstrapStart`）保存其前 20 行上下文和之后的 400 行（滚动 3 份）；另有 1 份「钉住」的抓取，对应最终带来 AirPlay 的那次引导（StartSession 发出后记为候选，RTSP 控制连接到达时钉住），导出时排在最前。
- **版本**：App 启动时（`AppDelegate`，界面语言之前）诊断日志的第一行是 `[APP] ESPCarKit 0.1.1 (57, abc1234) launched`；导出内容的第一行是
  `ESPCarKit 0.1.1 (57, abc1234) diagnostic log, exported <ISO 8601 时间>`，所以启动行滚出环形日志后导出仍带版本。
  版本字符串来自 `BundleVersion.display`（`DeviceModel/AppVersion.swift`；三个值的来源和 `-dirty` / `unknown` 的含义见 `IOS_DEVELOPMENT.md`「版本号」）。
- **自动导出**：AirPlay 控制连接建立时和接收端停止时，把导出内容（`exportText()`：版本抬头、钉住的抓取、滚动抓取、环形日志）写到 `Documents/Logs/espcarkit-latest.log`（USB 文件共享可取）。
- **日志导出**：ESP32 页 Diagnostics 的 Export Log… 与日志查看页的分享按钮经 `BridgeLogExport` 把同样的 `exportText()` 写入 `tmp/ESPCarKit-log-yyyyMMdd-HHmmss.txt`，用 `UIActivityViewController` 分享。Activity 页的 Copy All / Share… 只取本页保留的行。
- **每个媒体会话的平均带宽**：每个媒体会话（`CarPlayMediaSession.ownBytes`）另有一份字节计数（口径与统计面板的 Bandwidth 行相同，§9a 第 6 条），会话被拆时（会话级 TEARDOWN、控制连接关闭、接收端停止；每个会话一次，没有 RECORD 或不足 1 s 不记）记一行
  `bandwidth: video avg X.X Mbit/s, audio avg Y kbit/s over Z s`（`NativeReceiver.logBandwidth`）：分母是自它第一次 RECORD 起到 min(被拆掉的时刻, 最后一次对端媒体活动) 的时长，
  所以看门狗 / keepalive 判死前的静默、TEARDOWN 之后控制连接空闲的时间和之后新媒体会话的字节都不计入。
- session 内部另有有界日志（`logCapacity` 300）与链路 trace（`traceCapacity` 300，仅包摘要）；session 日志经 `onLogEntry` 进入 `DiagnosticLog`，trace 只留在 session 对象内，界面不展示。

## 9a. 界面结构

主画面是 `ReceiverViewController`，**是窗口的根**（外面没有 `UINavigationController`）。三个页签 Display / Setup / Activity 由一个 `UITabBarController` 承载，它是 `ReceiverViewController` 的子控制器，铺满其视图；**每个页签有自己的 `UINavigationController`**（Display 的标题是 "ESPCarKit"，Setup / Activity 的标题是 "Setup" / "Activity"，都不用大标题），页签栏控制器不嵌在导航控制器里，iPadOS 18+/26 上得到系统自己的页签栏处理（浮动页签栏、玻璃——两者也依赖下面第 1 条的 SDK 盖章）。`selectTab` 设置 `selectedIndex`。

为什么不把 `UITabBarController` 直接设为窗口根：全屏画面要盖住一切，而状态栏 / Home 指示条要由会话状态回答。作为根，`ReceiverViewController` 就是 UIKit 询问 `prefersStatusBarHidden` / `prefersHomeIndicatorAutoHidden` 的对象，它自己回答、不转给子控制器；全屏是加在它视图最上层的子控制器（全屏期间整个页签栏控制器视图 `isHidden`，`hideFullscreen()` 恢复，所有退出路径都经 `stop()`）。不用模态 `.fullScreen` 呈现：第一帧到达时若正好有表单 / 弹窗在显示，呈现会冲突。**全屏不锁定方向**：不限制 `supportedInterfaceOrientations`，不用 iPadOS 26 的 `prefersInterfaceOrientationLocked`，进入全屏时也不 `requestGeometryUpdate`，界面随设备旋转（Info.plist 的四个方向）。理由（实测）：打开全屏菜单（系统 `UIMenu`）的瞬间方向锁定会被解除、画面转到设备的实际方向，之后不再锁回。Setup 的宽高比决定与手机协商的画面尺寸；设备方向与之不符时画面按比例留黑边，触控按 `H264Surface` 当前 bounds 的 aspect-fit 矩形映射（每次触控现算）。

| 文件 | 内容 |
|---|---|
| `ReceiverViewController.swift` | 窗口根：页签容器、Connect / `stop()`、全屏进出、接收端与 coordinator 的连线、Fit to Window（§9b.6） |
| `DevicesViewController.swift` | Display 页。常规宽度：左列 ESP32 卡片、1 px 竖分隔线、右列可滚动的 iPhone 卡片网格（1–3 列，按宽度）；紧凑宽度（Split View / Slide Over）或辅助功能大字号：单列，ESP32 在上。2 Hz 轮询；卡片按设备只建一次、只在推导结果变化时更新。PAIRING_CONFIRM_REQUEST：Add iPhone 页打开时一律交给它；其余时候自动拒绝并记日志，不弹窗。手机卡片 Pair Again 的等待（链路失败后停止时先 `retryBridgeLink`）与结束（`endPhoneRepair`）在这里 |
| `DeviceCardView.swift` | `PlaceholderCardView`（虚线框、图标、一行说明、一个按钮）、`BridgeCardView`（整张卡片是按钮）、`PhoneCardView`（Connect / Cancel、四步进度、问题文字、Pair Again…、••• 菜单；长按 / 副键点按卡片弹出同样的上下文菜单，外加 Connect）、`CardGridView`、`IconWellView`（图标底板随动态字体缩放，上限 72 pt）、`StatusLineView`。卡片和按钮有指针悬停效果；删除确认指向 ••• 按钮 |
| `AddPhoneFlow.swift` | `AddPhoneViewController`：打开期间暂停桥的 RFCOMM 自动连接（`holdAutoConnectForAddPhone`，所有退出路径都恢复）。桥链路由 App 保持（§3b），本页不连 / 断它（打开时只在链路「失败后停止」时重试一次，`retryBridgeLink`）；所有退出路径关闭本页打开的 RFCOMM 会话或连接（`closePhoneConnectionAfterScreen`，接收端运行时不关）。准备（打开 设置 > 蓝牙）→ 搜索（`startScan`，约 10 s，CarPlay 运行中拒绝；RFCOMM 打开时确认后 Disconnect & Search）→ 选择 → 配对：LIST_BONDS（已有 bond 则跳过；请求带尝试编号，过期回调不起作用）；否则先复位其它 RFCOMM 活动并等它结束，再由本页直接对所选地址发 RFCOMM_CONNECT（BUSY 每秒重试）。**不打开桥的配对模式**：按 `BRIDGE_PROTOCOL.md` §5.3，Host 主动连接某地址即是对该地址的配对授权，与配对模式无关，桥自动接受、用户在 iPhone 上确认，也不发 PAIRING_CONFIRM_REQUEST。若仍收到确认请求（例如桥上还留着 HOST_CONFIRMS），只有地址与所选 iPhone 相同的才显示给用户（显示名称与地址），其余立即拒绝并记日志。成功 = 该地址的 PAIRING_COMPLETE(success) 或与它的 RFCOMM 会话打开；失败文字沿用 `BridgeFailureHint`；60 s 无结果算失败；取消 / 失败 / 超时都复位与该手机的 RFCOMM 活动（`BRIDGE_PROTOCOL.md` §5.4：RFCOMM_DISCONNECT(0) 取消进行中的连接），之后配对不会再完成。Try Again 立即重发（没有退避）。成功后手机加入 `PhoneStore` 并成为选中手机 / 目标 → 完成。固件不支持扫描或用户选择时手输地址（Enter Address Manually） |
| `BridgeDetailViewController.swift` | ESP32 详情页（`.detail`）与 Pair ESP32 页（`.pairing`），结构与取舍见 §9「ESP32 详情页」。配对进行中不能下滑关闭（下滑时询问是否停止配对）；离开页面时只取消仍在进行的桥配对（`viewDidDisappear`，取消了的下滑手势不取消）。**有意不提供**手动开关配对模式的开关（开着的配对模式让范围内任何设备都能绑定） |
| `BridgeDebugDetailViewControllers.swift` | `BridgeDiagnosticsViewController`（Diagnostics 页）与 `BridgeLogViewController`（日志查看页） |
| `BridgeStatusPresentation.swift` | 把 `WirelessBridgeStatus` 映射成 `BridgeDetailLogic` 的输入 |
| `FullscreenSessionViewController.swift` | 全屏：重新承载同一个 `H264Surface`（iPad 上四边贴齐，iPhone 上贴安全区；§9b.2），作为子控制器加在 `ReceiverViewController` 视图的最上层（盖住页签栏）。菜单按钮（第 5、10 条）→ `UIMenu`：Show Statistics（开关）、Fit to Window（仅在窗口形状与当前画面不符时）、Disconnect。统计面板（第 6 条）每秒更新。Fit to Window 快速路径等新画面时的等待遮罩（调暗 + 转圈，`viewDidLoad` 里连同约束一起建好，只切换显隐；§9b.6） |
| `FloatingMenuButton.swift` | 可拖动的全屏菜单按钮 `FloatingMenuButton` 与菜单宿主 `MenuHostButton`（第 10 条） |
| `SparklineView.swift` | 统计面板 Bandwidth 行下的 60 s 视频码率趋势（数据来自 `BandwidthHistory`） |
| `SetupViewController.swift` | Setup 页（见下「Setup 与 Activity」）：分组列表、Setup 控件及其存取、锁定状态、`reveal(_:problem:)`、`saveForConnect`、`entries` |
| `ActivityViewController.swift` | Activity 页：`ActivityLogSource` 协议（`DiagnosticLog` 实现）、时间线列表、4 Hz 节流更新、跟随 / "Latest" 按钮、筛选 / 复制 / 分享 / 清空 / 搜索；`ActivityLogCell`、`ActivityTagLabel` |
| `BridgeDebugComponents.swift` | 列表构件：`BridgeListRow`（内容配置的行；ESP32 详情页、其 Diagnostics 与 Setup 都用；动作行可带一行灰色小字，如 ESP32 详情页的 Pair Again… 不可用的原因）、`BridgeLogExport`；托管行 `HostingListCell`、`FieldRowView`（Setup 与 Add iPhone）、`SwitchRowView`（`isEnabled`，禁用时标题变灰；副标题为空时隐藏第二行）、`PopUpRowView`（标题 + 可选说明 + 弹出按钮）只由 Setup 使用（ESP32 详情页没有托管控件） |
| `Glass.swift` | 所有 iOS 26 外观判断集中于此（见下「Liquid Glass」） |
| `DeviceModel` 包 | `PhoneStore`（含待删 bond 队列与 `bondDeletionsDue`）、`DeviceCardLogic`（含 `canDelete` / `canRepair`；空闲无状态文字）、`SessionStatistics.swift`（`AudioHealth`、`FrameRateMeter`、`StatisticsFormat`）、`BandwidthHistory`、`PictureSettings`、`ActivityTimeline`（Activity 页的解析 / 严重程度 / 上限 / 过滤）、`BridgeDetailLogic`（§9）、`BridgeAutoConnectPolicy`（第 8 条）、`BridgeLinkPolicy`（桥链路何时保持，§3b）、`PictureRefusal`（§9b.7）、`MenuButtonPlacement`（第 10 条）、`AppVersion`（显示用的版本字符串，§9）；都有 Linux 测试 |
| `WirelessBridgeCoordinator.swift`（界面相关部分） | 持有 `PhoneStore`；`runPendingBondDeletions`：每次 BRIDGE_READY（不管哪个页面在显示）和删除手机后执行排队的 DELETE_BOND，持久化在 `PhoneStore`，手机被重新添加时丢弃该项，从不删除当前会话手机的 bond；Add iPhone 的自动连接暂停 / 恢复（`holdAutoConnectForAddPhone` / `releaseAutoConnectHold`）、`resetPhoneConnection`（`cancelRFCOMMActivity`：已开会话本地关闭，进行中的主动连接发 RFCOMM_DISCONNECT(0)）、`connectPhone`；Forget This Bridge 在接收端运行时拒绝。App 侧自动连接不回退到 ACL 对端 / 唯一绑定（§4 第 5 步） |

**流程。**
- 首次启动 / 未配对：左右两张空卡片；Add iPhone 在 ESP32 配对前不可用。「已配对」= Keychain 里存有桥密钥（或 Keychain 暂时读不出：显示为已配对并给出提示）。
- 配对 ESP32：Pair（按钮或整张空卡片）→ `BridgeDetailViewController(.pairing)`（§5.1a 的配对）。点 Pair 时创建 `CBCentralManager`，第一次会弹出系统蓝牙权限提示（第 9 条）；扫描收集特征 flags bit0（PAIRING_OPEN）为 1 的桥，一台时先确认、多台时让用户选（地址 + 信号强弱），找不到时提示按 BOOT；搜索阶段最多 60 s，之后各阶段另有期限（§5.1a「期限」）；成功后记住该桥为首选 BLE 桥，配对连接直接成为常驻的桥链路（§3b，关闭页面不断开），卡片交叉淡入为实心卡片（「减弱动态效果」时无动画）。
- ESP32 卡片：名称（桥上报的名称，或上次记住的名称；地址等技术信息只在详情页）；只在有意义时才有彩色状态点 + 状态（与详情页标题区同一套，§9）与需要处理时的一行提示；空闲时没有状态行。
- Add iPhone：见上表；手机加入 `PhoneStore` 并设为选中。只在 ESP32 已配对、没有会话（接收端运行中，连接中也算）、手机不满 16 台时可用（`DevicesViewController`：`paired && !phoneStore.isFull && sessionPhoneID == nil`）；不可用时卡片说明原因（例如会话中 "Available when CarPlay is not running."）。
- Connect（手机卡片）：`ReceiverViewController.connect`（Wi-Fi 密码 / 身份文件 / 配置校验、保存 Wi-Fi（`saveForConnect`）、`coordinator.selectPhone`（只改内存里的目标手机，不保存、不重连）、`receiverStarting` → `receiver.start` → `onListening` → `coordinator.start`）。卡片显示 Connecting… 与四步进度：Connecting to bridge（桥链路未就绪）→ Reaching iPhone（链路就绪、RFCOMM 未开）→ Inviting（RFCOMM 已开 / 链路、识别、认证、Wi-Fi 信息）→ Starting CarPlay（StartSession 已发或控制连接已到）；按钮变 Cancel。失败文字：该手机的 `BridgeFailureHint.message`、桥链路失败原因、密钥被拒、iPad 蓝牙问题、引导的 lastError、邀请无回应提示（见下）。Connect 前发现的问题（未填 Wi-Fi 密码等）显示在该卡片上，并跳到 Setup。
- 第一帧：第一个访问单元**成功入队之后**才进入全屏；`PhoneStore` 记录最近连接时间。
- 全屏菜单 Disconnect、接收端失败、App 进入后台、Cancel → `stop()`：退出全屏；只有本次会话进入过全屏时才切回 Display 页，用户停在 Setup / Activity 时失败或进入后台不会把他带走。AirPlay 会话结束而接收端仍在运行时留在全屏，显示变暗的最后一帧与 "Reconnecting to iPhone…"。
- 删除手机（会话进行中——连接中或 CarPlay 运行——对所有卡片都不可用）：确认（弹出框指向 ••• 按钮）→ 从列表删除，复位与它的 RFCOMM 活动，桥上的 bond 删除（DELETE_BOND，NOT_FOUND 也算完成）由 coordinator 执行：桥已连接则立即，否则在下次 BRIDGE_READY；若它是目标手机，目标改为剩下的选中手机或无（无 = 没有自动连接目标）。
- Pair Again…（手机卡片；link key 不匹配时卡片上直接出现）：只在没有会话时，或对会话自己的手机且 CarPlay 尚未开始时可用（`PhoneCardState.canRepair`，确认前后都再检查）。确认 → 选为目标 → `deleteBondAndRetry`（桥链路未就绪时最多等 20 s）；没有会话时，该手机的 RFCOMM 会话打开或 60 s 后结束修复（`endPhoneRepair` 关闭修复打开的 RFCOMM；期间接收端启动则不关）。
- Forget This Bridge…：接收端运行时不可用（行禁用并显示说明；coordinator 也拒绝）。确认 → `coordinator.forgetBridge()`（断开；删除 Keychain 密钥、「set by pairing」记录、首选 BLE 桥和记住的桥名 `Devices.bridgeName.v1`）→ 卡片回到空占位，iPhone 卡片变 Unavailable（"Pair the ESP32 first."）。Keychain 密钥最先删除并立即确认已删（仍在则再删一次，还在或读不出就报错）——都在断开和重置设置之前，所以删不掉时什么都不改，详情页留着显示错误弹窗。详情页只关闭一次（Display 页刷新已关闭它时不再重复 dismiss）。
- 没有选中的手机：配对后还没有手机时提示 "Add an iPhone to start."（`BridgeFailureHint.phoneAddressNeeded`）；自动连接没有目标。
- 会话之外：桥链路由 App 在前台期间保持（§3b），RFCOMM 自动连接关（第 8 条）；到手机的蓝牙只在 Connect 之后连接。
- Display 页没有页面状态行，也没有内嵌视频预览（第一帧直接全屏）；身份文件缺失时 Display 页顶部显示横幅并禁用 Connect；网络说明（"CarPlay network: …"）在 iPhone 卡片下方。

**邀请无回应提示。** StartSession 发出后 15 s（`controlConnectionGraceSeconds`）仍没有 RTSP 控制连接时，`WirelessBridgeCoordinator.armControlWatchdog` 置 `invitationUnanswered`（经 `WirelessBridgeStatus` → `DevicesViewController.statusInput` → `DeviceStatusInput.invitationUnanswered`）；收到控制连接、发出新的 StartSession、会话 `start` / `stop` 时清除。`DeviceCardLogic.phoneCard` 在该手机是会话手机、处于连接中、`bootstrap` 在已邀请阶段（`.invited`）、没有控制连接且该字段为真时，把 `invitationUnansweredText`（请确认 iPhone 与 iPad 在同一个 Wi-Fi；CarPlay 提示转圈后消失时关再开 iPhone 的 Wi-Fi，再重新连接）放进提示行。优先级最低：其它提示（`phoneHint`、桥的失败 / 密钥被拒 / 钥匙串 / iPad 蓝牙问题、引导失败）都优先；只在已邀请阶段显示（自动恢复重新握手、回到前面的步骤时不显示，避免闪烁）；样式与其它提示相同，状态行不变；不改任何连接行为。背景：iPhone 首次连接时可能判定自己不能经 Wi-Fi 进行 CarPlay，关再开 Wi-Fi 后恢复。

**界面细节。**
1. Liquid Glass 的前提是二进制里盖的 SDK 版本 ≥ 26。Linux 链接时 clang 读不到 SDK 版本，默认盖 16.4，iOS 会以兼容外观运行（无 Liquid Glass、旧式页签栏），所以 `ios/Package.swift` 的 `linkerSettings` 追加 `-platform_version ios 16.4 27.1`，`scripts/build-ios.sh` 每次构建后检查盖章。详见 `IOS_DEVELOPMENT.md`「SDK 版本盖章」（含副作用：所有 linked-on-or-after 行为都按新 SDK 生效）。
2. 页签栏：Display 页两列和分隔线止于安全区底边（不伸到页签栏后面）；iOS 26 之前页签栏 `standardAppearance` = `scrollEdgeAppearance` = 默认背景（否则内容不在栏下滚动时透明，Display 页从来不在栏下滚动）；iOS 26 上不设置外观，交给系统的玻璃页签栏。
3. ESP32 卡片整张可点：`BridgeCardView` 覆写 `hitTest`，卡片内任一点都命中控件本身（高亮、指针悬停、VoiceOver 按钮 + 合并标签不变）。空占位卡片整张可点（等同其按钮）；iPhone 卡片没有整卡动作，内部按钮（Connect、•••）各自响应。
4. 空闲时没有状态文字：`DeviceCardLogic` 空闲状态（`PhoneConnection.idle`）的 `BridgeCardState.stateText` / `PhoneConnection.title` 为 nil，卡片不显示状态行和灰点；只在连接中 / 已连接 / 需要用户处理（密钥被拒、尝试后连不上、iPad 蓝牙关闭或未授权 = `bridgeBluetoothProblem`）时显示。空闲 ESP32 卡片只显示名称；iPhone 卡片显示 "Last connected …"，从未连接过则什么都不显示。`.unavailable`（桥未配对 / 密钥被拒）的点是橙色。
5. 全屏菜单按钮常亮（iOS 26 上为玻璃），不自动变暗，也没有角落捕获区；默认在右上角安全区内 12 pt；只有按钮自身接收触控，其余触控都交给 CarPlay。
6. 统计面板在左上角（安全区内 12 pt），只读、不拦截触控。两列：标题贴合文字，值占剩余宽度、右对齐、等宽数字、单行；面板宽度 = 内容宽度，最小 300 pt（随动态字体缩放；行用 `.subheadline`，面板标题 "Statistics" 用 `.headline`），最大为安全区宽度的一半；辅助功能字号下每行上下排列、值可换行。固定按钮布置下面板后缘止于按钮左侧；可拖动布置下止于安全区后缘 − 12 pt，按钮可以移到面板上方（在上层、仍可点）。RTSP request gap 行来自 `NativeReceiver.requestGaps`，Audio 行解析已有的 "Audio health" 日志行，Bandwidth 行下是 `SparklineView`。iPadOS 26 窗口化时左上角有窗口控制按钮：面板前缘另外不得小于 `view.layoutGuide(for: .safeArea(cornerAdaptation: .horizontal))` 的前缘 + 12 pt（`#available(iOS 26.0, *)`），没有窗口控制时位置不变。
   Bandwidth 行是 iPhone 发给 iPad 的入站流量。视频 = 视频 TCP 通道读到的字节（`MediaTCPConnection.onBytes`：加密后、含帧头，不含 IP/TCP 头）；音频 = 所有音频流在数据端口收到的 UDP 包（`CarPlayAudio` 收到的密文）的字节，不计控制 / 计时端口。
   速率用 `FrameRateMeter`（约 3 s 滑动窗口）对累计字节求得，乘 8 得 bit/s，十进制单位（`StatisticsFormat.bitRate`：≥ 1 Mbit/s 写一位小数，否则整数 kbit/s）。累计数在新会话开始（`resetStatistics`）时取基线；窗口内不足两个样本时显示「—」；有视频速率时同时显示音频一段（没有音频时写 0 kbit/s）。
   Bandwidth 行下的走势图显示最近 60 s 的视频带宽，最右边是现在；没有速率的那一秒断开（第一帧之前每秒追加的是「没有速率」而不是 0，所以建链期间是断开的）。纵轴上限标在左上角，由 `BandwidthHistory`（DeviceModel）取窗口内峰值向上凑整到档位 1 / 2 / 5 / 10 / 15 / 20 / 30 / 40 / 50 / 60 / 80 / 100 Mbit/s（超过 100 按 20 步进），峰值超过当前档才升，降到下一档的 80% 以下才降。
   采样：`ReceiverViewController` 从会话开始（Connect，以及 Fit to Window 快速路径的重新监听）到 `stop()` 每 1 s 采样一次（进后台也停），每次喂 fps、视频、音频三个 meter 并追加一个视频带宽样本；面板每秒只读最新结果，所以一打开就有当前值和走势。每个媒体会话结束时的平均带宽日志见 §9。
7. 配对后还没有手机时的提示见上面「流程」的「没有选中的手机」。
8. 会话之外的桥链路：桥链路由 App 在前台期间一直保持，会话之外 RFCOMM 自动连接是关的（见下），所以链路开着也不寻呼手机，到手机的蓝牙只在点 Connect 后才连接；需要 RFCOMM 的页面（Add iPhone、手机卡片的 Pair Again）自己打开、自己关闭，手机自己连入的 RFCOMM 会话被关掉，细节见 §3b「不寻呼手机的保证」。
   **RFCOMM 自动连接的开关**：一处决定、一处保存。决定是纯逻辑 `DeviceModel/BridgeAutoConnectPolicy`（`BridgeAutoConnectPolicyTests`）：会话进行时（`start` 到 `stop`）开；手机卡片的 Pair Again 时开到修复结束（`phoneRepairEnded()`，或接收端在引导开始前停止，§6「接收端停止」）；Add iPhone 打开期间关；AirPlay 期间蓝牙被压住时关（只在 RFCOMM 在 AirPlay 中被手机或桥关闭之后，§6；AirPlay 结束 + 4 s 后再开）；其余，即会话之外，一律关。手机的 `disableBluetooth` 不是输入（`phoneAskedToDropBluetooth()` 只为让这个决定落在策略里，不改变任何值）。Fit to Window 的快速路径不是输入：引导一直在运行，自动连接保持开；它要求自动连接按策略是开的且没有压制（`fastRefitUnavailableReason` / `fastRefitInvite`），否则回退到完整重连（`stop()` 关、下一次 `start` 开）。页面本身不是输入：会话之外不管打开过什么页面都是关，所以页面也留不下任何状态。coordinator 的 `started`、`autoConnectHeldForAddPhone`、`bluetoothSuppressedForAirPlay` 都只读这一个值；每次输入变化后调 `applyAutoConnectPolicy`，它经 `ESP32Transport.setAutoConnect(enabled:retryNow:)` 写进桥引擎自己的配置（`ESP32Transport.autoConnectEnabled` 读的也是那里，transport 不另存副本），connect、disconnect、链路掉线与自动重连、设置更新、桥配对都保持原样；transport 创建时为关。`start` 每次都显式打开并立即重试，日志总有一行 `session started: bridge RFCOMM auto-connect on, target phone <地址>`（开关变化时另有 `ESP32: auto-connect switched on/off`）。
   引擎一侧的行为由 ESPBridge 的 `AutoConnectSwitchEngineTests` 锁住（按 App 的配置：选中手机的地址、不回退到 ACL 对端 / 唯一绑定）：打开时立即重新求值并发 RFCOMM_CONNECT（链路未就绪时在 READY + 0.5 s 后，首次与掉线重连后都是）；会话打开时关掉开关不会关闭会话，之后被关的会话也不再重开；开着且会话打开时不再发 RFCOMM_CONNECT；开着而手机关闭会话 → 3 s 后寻呼，手机不应答则按 3、6、12、24 s 退避（AirPlay 期间压制要防的就是这个）；关着时手机关闭会话则什么都不寻呼，直到再打开。
9. 桥只经 **Bluetooth LE** 连接，没有承载选择。iPad 蓝牙关闭 / 未授权 / 不支持时，Pair ESP32 页、详情页、Add iPhone 状态行和 ESP32 卡片显示说明。`NSBluetoothAlwaysUsageDescription` 是 "Connects to your ESP32 bridge over Bluetooth."（第一次点 Pair 时出现系统权限提示）。BLE 配对路径（候选筛选、确认、时限、记住首选桥）见上面「流程」和 §5.1a。
10. 全屏菜单按钮可拖动：看得见的控件自己写、直接拖动，菜单本身仍是系统 `UIMenu`，不加菜单项。不采用的做法：在 `showsMenuAsPrimaryAction` 的 `UIButton` 上加拖动手势——系统菜单在按下时就打开，要靠未写明的手势仲裁才能让点按仍开菜单，而菜单是唯一的断开途径；菜单里加 "Move Button" 进入移动模式——会多一个菜单项。两种布置由 `viewDidLoad` 里唯一一处 `if #available(iOS 17.4, *)` 选定：
    - **iOS 17.4 起（可拖动）**：看得见、接收触摸的是 `FloatingMenuButton`（`UIView` 子类，自己的 `touches*`，没有手势识别器、没有上下文菜单）：按下只显示按下外观（略缩小；只缩放不改透明度，玻璃在 alpha < 1 时显示不正确），手指移动超过 10 pt 才变成拖动（拖动中略放大），在此之前抬起（且在边界外 16 pt 以内）是点按；一次触摸只能是点按或拖动之一。外观是内部一个不接收触摸的 `UIButton`（`Glass.iconButton(image: "ellipsis")`），与固定布置的原生按钮相同，正方形且 ≥ 44 pt。系统菜单的宿主是控件下层的真正 `UIButton`（`MenuHostButton`，同一个 `UIDeferredMenuElement.uncached` 菜单、`showsMenuAsPrimaryAction = true`），不隐藏、alpha 1，不是无障碍元素，被控件完全盖住；点按时调用 `menuHost.performPrimaryAction()`（iOS 17.4 API），菜单出现在控件处。头文件没写明它一定弹出菜单，所以有兜底：只有 `MenuHostButton` 覆盖的 `contextMenuInteraction(_:willDisplayMenuFor:animator:)` 算菜单已显示的证据，`willEndFor` 记下关闭；请求后 0.8 s 内没有 will-display（且场景前台活跃）、报告已显示却不在屏幕上（`dismissMenu()` 后 0.8 s 仍无 will-end），或连续两次显示后不到 0.3 s 就关闭且未执行菜单项时，本次会话之后改用 action sheet（iPad 上是指向控件的 popover），并在 Activity 记一行 `menu: …` 原因。菜单与 sheet 由同一个 `menuEntries()` 生成（sheet 里为 Show / Hide Statistics、"Fit to Window (Reconnects iPhone)"、Disconnect），所以即使 `performPrimaryAction()` 不弹菜单，也总能 Disconnect。会话结束时打开着的菜单和 sheet 都会关掉。
    - **iOS 17.4 之前**（部署目标 16.4）：没有程序化打开菜单的 API，原生按钮就是看得见的控件，固定在右上角，按下即开菜单，不可拖动。

    位置（可拖动布置）：默认右上角（安全区内 12 pt）；拖动时按下的那一点留在手指下，松手停在原处（不吸附），整个按钮始终在安全区内、离边 12 pt。位置存为归一化锚点 `MenuButtonAnchor`（`DeviceModel/MenuButtonPlacement.swift`：可移动区域内的比例，x 从前缘到后缘、y 从上到下，0…1；UserDefaults 键 `fullscreenMenuButtonAnchor`，默认值不存），下一次会话恢复；旋转 / 缩放窗口 / 安全区变化时按同一锚点重新放置（`viewDidLayoutSubviews`）。按钮尺寸取自内容与自身约束（`systemLayoutSizeFitting`），与位置无关，常量变化超过 0.01 pt 才写，不会布局循环。iPadOS 26 窗口模式：只避开窗口控件占的那个顶角（`MenuButtonPlacement.keepOut`，由 `edgeInsets(for: .safeArea(cornerAdaptation:))` 算出），落在角内时沿位移较短的轴推出；锚点本身不变，切回全屏后按钮回到原位。从控件开始的触摸只属于控件（`FloatingMenuButton` 不往上传，`H264Surface` 是兄弟视图），拖动不会传给手机。VoiceOver：控件是按钮元素，激活走点按路径；自定义操作 "Reset Position" 回到右上角（唯一的复位途径）。触控板 / 鼠标：`UIPointerInteraction` 的系统悬停效果。

**Setup 与 Activity。** 两页各自是独立的控制器（不在 `ReceiverViewController` 里），界面是系统列表。
- **`SetupViewController`**：inset-grouped `UICollectionView` 列表（托管在 `HostingListCell` 里的常驻控件 `FieldRowView` / `SwitchRowView` / `PopUpRowView`；内容行 `BridgeListRow`；diffable 数据源只在行增减时重建快照、否则只重配内容变了的行；静态脚注、动态文字放在行里）。区：会话中的锁定横幅（"Settings can’t be changed while CarPlay is connected."）· Wi-Fi（Network Name、Password（眼睛按钮显示 / 隐藏，离开页签或 App 失去活跃时自动隐藏）、Open Network、Connect 发现的问题（红色说明行 + 输入框旁红色标记）、Keychain 状态行、Forget Saved Password、只读的 IP Address）· Picture（Resolution、Aspect Ratio、Frame Rate、Video Codec，都是带菜单的弹出按钮（`showsMenuAsPrimaryAction` + `changesSelectionAsPrimaryAction`），加一行结果；选项、结果行与脚注见 §9b.2）· Driving（Driver’s Seat，同样是弹出按钮）· Audio（Play Audio on This iPad，没有副标题和脚注）· Receiver（Name；脚注 "The name of this CarPlay display."）· Language（§9c，没有脚注）· About（最后一区，没有脚注：一行只读的 Version，`BridgeListRow` 的 `.value` 样式，值是 `BundleVersion.display`，如 "0.1.1 (57, abc1234)"，§9；不随锁定状态变化）。
  存储：`wifiSSID`、`receiverName`（默认 `ReceiverConfiguration.defaultName` = "ESPCarKit"；这个名字用于 Bonjour `_airplay._tcp` 实例名、`/info` 的 `name` 和 iAP2 识别的名称；`/info` 的 `model` "TDSCarKit1,1"、`manufacturer` "TDS Car Kit" 和 HID 名 "TDS Car Kit Touchscreen" 沿用上游）、`speakerAudio`（默认开）与 Keychain 里的 Wi-Fi 密码只在 Connect 时保存（`saveForConnect`）；`rightHandDrive`（默认 false，即左舵；Connect 时写进 `/info` 的 `rightHandDrive`）、`pictureSettings`（默认见 §9b.1）只在用户从菜单选择时保存，Connect 不保存它们，所以从没选过的安装一直跟随当前默认值，存过的值原样使用。改 Network Name 清空密码、Open Network 和 Keychain 状态并刷新 Display 页的网络说明；离开 Network Name 时从 Keychain 读该网络的密码；启动时读一次。IP Address 只读：Connect 总是使用本机当前地址。
  `ReceiverViewController` 的接口：Connect 读 `setup.entries`（`SetupEntries`）组 `ReceiverConfiguration`、校验；密码为空且非开放网络，或 `validate()` 失败时 `revealSettings(focus:problem:)`：切到 Setup，`setup.reveal` 在 Wi-Fi 区显示问题、滚动到并聚焦对应输入框（密码 / 网络名为空时；IP 问题只显示说明），手机卡片上也显示提示（iPhone 不发所请求的画面时同一接口以 `.resolution` 把说明放在 Picture 区 Resolution 行下方，§9b.7）；`setEditing(false/true)` → `setup.isLocked`（全部控件禁用；锁定时画面 / 驾驶位的改动被拒绝）。窗口尺寸变化由 `ReceiverViewController.viewDidLayoutSubviews` 检测（只在尺寸变化且没有会话时），Setup 只在结果文字变化时于下一个主队列轮次重配那一行，不重载区，打开着的菜单或键盘不受影响。
  键盘：列表底边贴 `keyboardLayoutGuide`（iOS 17+ 设 `usesBottomSafeArea = false`，无键盘时列表伸到底边），聚焦行滚到可见处；Network Name 上 Return 跳到 Password。没有输入框上方的 Done 工具条，也没有点空白收键盘的手势（iPad 键盘自带收起键，列表可下拉收起）。
  Wi-Fi 区脚注："The iPhone joins this network for CarPlay video and sound, so this iPad must be on the same network. This app only passes the name and password to the iPhone — it does not join or create the network."
- **`ActivityViewController`**：日志时间线。数据源是 `DiagnosticLog`（与 ESP32 页 View Log 和导出同源，已限流），经 `ActivityLogSource` 协议读取（`revision` + `lines(after:)`；`DiagnosticLog` 有一个启动以来的行号计数，`clear()` 不重置）。解析、严重程度、200 行上限和过滤在 `DeviceModel/ActivityTimeline.swift`（有 Linux 测试）：行格式 `HH:mm:ss.SSS [MODULE] message`；严重程度沿用 `ChattyLogLines` 的「问题词」（整词，后接 "=" 的计数名不算）加 session 日志的 `error:` / `timeout:` 前缀，其余为普通。
  行：`ActivityLogCell`（等宽数字的时间、按模块着色的标签胶囊（系统色）、可换行的消息；错误 / 警告在消息前加红 / 橙 SF Symbol；辅助功能字号上下排列）。更新：4 Hz 定时器，只在本页显示且没有全屏画面时运行，每次只取上次之后的新行；行以日志行号为标识，更新是 diffable 追加（加上超出 200 行的删除），不重载。只有停在底部时才跟随；向上阅读（或拖动 / 减速）时不应用新行。浮动的 "Latest" 按钮（`Glass.iconButton`，iOS 26 为玻璃）在列表离底部超过约一行（44 pt）时显示——不管有没有新行——回到底部时隐藏，点它回到最新并继续跟随。导航栏：筛选菜单（All Activity / Issues Only）、••• 菜单（Copy All、Share…（`UIActivityViewController`，iPad 上锚在该按钮）、Clear——只清空本页，诊断日志、导出和 ESP32 页的日志不受影响）、搜索框（`UISearchController`）；长按一行可复制。空状态：iOS 17+ 用 `UIContentUnavailableConfiguration`，iOS 16 用列表背景里的居中文字。

**Liquid Glass（iOS 26）。** 前提是二进制盖的 SDK 版本 ≥ 26（第 1 条）。部署目标 iOS 16.4，iOS 26 符号只出现在 `#available(iOS 26.0, *)` 分支里：`Glass.swift`（`UIButton.Configuration.glass()`、`UIGlassEffect(style:)`、`UIView.cornerConfiguration` / `UICornerRadius.fixed(_:)` / `.containerConcentric(minimum:)`），另有 `FullscreenSessionViewController` 的 `layoutGuide(for: .safeArea(cornerAdaptation:))` 与 `edgeInsets(for: .safeArea(cornerAdaptation:))`。
回退：iOS 26 之前全屏菜单按钮为深色模糊的 `.filled()` 胶囊，面板为 `UIBlurEffect(.systemThinMaterialDark)`，圆角为 `layer.cornerRadius` + continuous。
按 HIG，玻璃只用于浮在内容之上的控件层：全屏菜单按钮、统计面板、Activity 的 "Latest" 按钮，以及系统自己渲染的导航栏 / 页签栏。卡片、Add iPhone 页和详情页是内容：实心 `secondarySystemGroupedBackground` 背景，按钮在所有系统版本上都是 `.filled()`（主操作：Connect、Pair、Add iPhone、Search…）/ `.tinted()`（次操作、红色的 Cancel / Disconnect）胶囊，不用玻璃。全屏面板与卡片内的图标底板用 `containerConcentric` 圆角，与容器（窗口 / 卡片）同心。
## 9b. 画质选项与视频编码

### 9b.1 显示协商

- 接收端在 `/info`（`CarPlayInfo.build`）里声明一块显示：`widthPixels` / `heightPixels`、`viewAreas[0]`（同尺寸，含 `safeArea`）、
  `widthPhysical` 180 mm 与按宽高比算出的 `heightPhysical`、`maxFPS`，以及触控 HID 描述符的逻辑最大值（= 宽 / 高）；选 H.265 时另有 `hevcInfo`（§9b.4）。
  手机按这个尺寸编码屏幕流（类型 110），VideoConfig 记录（类型 1，明文）在流内带来参数集，之后每帧是加密的、4 字节长度前缀的 NAL 单元（`ScreenStream`）。
  SETUP 响应的 `enabledFeatures` 是 `["viewAreas"]`，请求 H.265 时为 `["hevc", "viewAreas"]`（§9b.4）。
- iPad 侧 `H264Surface` 以 `.resizeAspect` 显示；触控从**解码画面在当前 bounds 里的 aspect-fit 矩形**换算（`H264Surface.send`，`AVMakeRect`，与显示层是同一个矩形），
  矩形外的点钳到最近的边。所以画面比例与窗口不一致时（固定比例、窗口缩放或旋转）黑边在矩形外，矩形内的映射仍是线性且精确的。
  换算目标是协商尺寸（`H264Surface.touchSize`，= 描述符最大值，每个会话都设置），手机发来别的尺寸时触控仍落在描述符的坐标系里。
- 默认画质选项（`PictureSettings.standard`，没有存过画质选项时使用）：长边 1920、Adaptive、`maxFPS` 60、H.265。
  在支持硬件 HEVC 解码的 iPad 上，默认值下 `/info` 声明全屏窗口形状的 1920 长边尺寸（例如 1389 × 970 pt 横向为 1920 × 1344）、`maxFPS` 60，并带 `hevcInfo`；
  不支持时同样的尺寸和帧率，但不带 `hevcInfo`，即请求 H.264（§9b.4）。
- 安全基线（`PictureSettings.baseline`）：长边 1280、Adaptive、`maxFPS` 30、H.264，即上游 TDS Car Kit 固定使用的画面。它不是默认值，
  只用作「是否超出基线」的参照：只有超出基线的画面才可能被认作「iPhone 不发这个画面」（§9b.7）。默认值在长边、帧率和编码上都超出基线（是否可能被认作拒绝只看长边和编码，§9b.7）。

### 9b.2 Setup 的「Picture」组

`SetupViewController` 列表里的 Picture 区（见 §9a）：Resolution（长边）、Aspect Ratio、Frame Rate（30 / 60 fps）、
Video Codec（H.264 / H.265 (HEVC)），都是弹出按钮行；区里最后一行是实时结果「Picture: 1600 × 1104 at up to 60 fps, H.264」（`PictureSettings.summary`），区脚注：
"Higher resolutions and 60 fps need a stronger Wi-Fi link; use lower values if the picture stutters."。会话进行中与其它 Setup 控件一起锁定（`setup.isLocked`），锁定时拒绝改动。
改动即保存为 UserDefaults 的一个 JSON 值 `pictureSettings`（`PictureSettings.storageKey`），四项一起存；Connect 不保存它。没有存过或读不出时用默认值（`PictureSettings.standard`），
已存的值原样使用，不被默认值替换；不在可选范围内的长边 / 帧率换成最近的可选值（`sanitized`）。
改任一 Picture 选项都清除「画面被拒」说明（§9b.7）。

**Adaptive 跟随 App 的窗口。**
iPadOS 26 的窗口可以缩放，所以 Adaptive 取全屏画面实际占用的区域（`ReceiverViewController.pictureAreaSize`）：`ReceiverViewController` 是窗口的根，全屏控制器的视图钉在它的视图四边，两者的 bounds 和安全区相同。
iPad 上 `H264Surface` 也钉在视图四边（不是安全区，画面画在状态栏 / Home 指示条下面），所以取的就是 `view.bounds` 本身，单位 pt，只用其形状。
非 iPad（iPhone，`FullscreenSessionViewController.pictureFillsSafeAreaOnly`）上画面区域是安全区（`view.bounds` 去掉 `safeAreaInsets`），全屏时 `H264Surface` 也钉在安全区内，所以协商的尺寸与实际显示画面的矩形一致。
理由：Face ID iPhone 的传感器外壳（灵动岛 / 刘海）和显示屏圆角压在屏幕边缘，而 CarPlay 的程序坞、状态栏和触控目标正好画在这些边上，底边又是系统的回主屏手势区；安全区以外显示全屏视图的黑底（等待遮罩仍盖满整个视图）。
已知后果：带 Home 键的 iPhone 竖持时，全屏之外的安全区包含 20 pt 的状态栏，而全屏隐藏状态栏，所以协商出的画面比全屏的安全区略矮（上下有细黑边），全屏菜单会提供 Fit to Window（快速路径在全屏中重新协商，能消除这一差；回退的完整重连（§9b.6）回到非全屏状态再 Connect，差仍在）；Face ID iPhone 的顶部内距两种状态下相同，没有这个问题。
窗口的形状同时决定方向：高大于宽 → 竖向画面；正方形算横向。
未在会话中时，「Picture:」结果行随画面区域变化（窗口缩放、旋转、安全区变化）更新（`viewDidLayoutSubviews`、`viewSafeAreaInsetsDidChange`，只在画面区域变化时重算），显示下一次 Connect 会协商的尺寸。
会话中尺寸不变（Connect 时由 `configureDisplay` 定下）：窗口缩放或旋转时画面保持 aspect-fit 留黑边，触控按 §9b.1 换算，不自动重连；需要时由用户在全屏菜单选 Fit to Window（§9b.6）。

**竖向画面用宽高比表示。** `PictureAspect` 依次是 Adaptive、16:9、4:3、8:3、9:16、3:4（菜单标题 "Adaptive (fill this window)" / "Fixed 16:9" … "Fixed 3:4"，8:3 带 "(ultra-wide)"）；
两个竖向固定比例 `ratio9x16` 与 `ratio3x4` 的 `isPortrait` 为真，其余固定比例是横向。行的说明："Adaptive follows the window’s shape. 9:16 and 3:4 are portrait pictures."。
没有 3:8（8:3 没有竖向版本）。

尺寸由纯函数 `PictureSizing.size(longSide:aspect:windowWidth:windowHeight:)` 计算（UIKit 无关，`PictureSettingsTests`）：

- 比例：Adaptive 用画面区域（`pictureAreaSize`，见上）的 短边/长边（iPad 上窗口占满屏幕时就是屏幕的比例），方向由窗口形状决定；窗口尺寸不可用（0、负数、非有限）时退回 720/1280 横向（`fallbackShortOverLong`）。
  固定比例忽略窗口、方向由 `aspect.isPortrait` 决定。竖向时长边是高。
- 长边：按选项取值，钳到 640…3840，向下取整到 16；短边 = 长边 × 比例，**四舍五入到 16 的倍数**，且不小于 320（800 + 8:3 → 800 × 320）。
- 画面必须放进 **3840 × 2160 的框**（见下面「上限」）：短边超过 2160 时长边每次减 16 重算，即取短边不超过 2160 的最大长边。
  例：3840 + 16:9 → 3840 × 2160；3840 + 4:3 → 2880 × 2160；3840 + 8:3 → 3840 × 1440；3840 + Adaptive（1389 × 970 pt 的窗口）→ 3104 × 2160（3120 会得到 2176）；
  正方形窗口 + 2240 及以上 → 2160 × 2160；1920 + 16:9 → 1920 × 1088（1080 不是 16 的倍数）。

**分辨率档位。**
`PictureSettings.longSideOptions`：800 / 960 / 1280（基线）/ 1600 / 1920（默认，菜单里标 "(default)"）/ 2240 / 2560 / 2880 / 3840。长边最多 3840（PlayPort 的最大预设，§9b.3），尺寸上限与帧率和编码无关。

**帧率不收紧尺寸。** H.264 Level 5.1（iPhone 在 SETUP 的 `features` 里提出 `h.264Level5.1`，§9b.4）：MaxFS 36 864 宏块，MaxMBPS 983 040 宏块/秒——
即 60 fps 时每帧至多 16 384 宏块（例如 2560 × 1600），30 fps 时 32 768（ITU-T H.264 表 A-1）。尺寸不按帧率收紧：`maxFPS` 只是上限，实际帧率由手机决定；
PlayPort 也不这样限制（尺寸与帧率互不限制），并说明手机会把做不到的尺寸缩小（「Stream resolution lower than requested — The iPhone clamps to what its encoder supports」，PlayPort `README.md:217`、`:294`）；
手机对 `hevc` 没给级别，按 H.264 的吞吐量限制 H.265 没有依据；按帧率收紧还会让 60 fps 时 2560 / 2880 / 3840 三档变成同一个尺寸。
所以 H.264 下每帧超过 16 384 宏块又选 60 fps 时（下表中 2560、2880、3840 的 Adaptive 与 2880、3840 的 16:9）超出 Level 5.1 的吞吐量，手机可能降低帧率或发来更小的画面；
框内的尺寸在 30 fps 下都不超过 32 768 宏块。全屏统计的 Picture 行显示实际收到的尺寸（与协商尺寸不同时写作「W × H (asked W × H)」）。

**上限：3840 × 2160 的框**（`PictureSizing.maximumLongSide` / `maximumShortSide`）。
- 依据（实测）：iPhone 不发 3664 × 2560 的画面（36 640 宏块，满足 H.264 Level 5.1 的 MaxFS）——H.265 时 RECORD 被接受后随即发来会话级 TEARDOWN、一帧视频都没有，H.264 时会话保持却一帧都没有；
  而 2240 × 1568、2560 × 1792、2880 × 2016、3104 × 2160 与 3840 × 2160 都按协商尺寸原样发来。推断 iPhone 的 CarPlay 编码器最多接受 3840 × 2160（4K）的框，高度 2560 超出了它。
  另一种可能是按面积：3664 × 2560 = 9.4 MP 也大于 4K 的 8.3 MP，并超过 H.265 Level 5 的 MaxLumaPs 8 912 896；框内的尺寸同时满足这两种解释。
- 规则：**横向宽 ≤ 3840 且高 ≤ 2160，竖向宽 ≤ 2160 且高 ≤ 3840**（正方形算横向），与帧率和编码无关。2160 = 135 × 16，框本身就是合法尺寸
  （16:9 的 3840 档正好是 PlayPort 预设的 3840 × 2160），算出的短边可以等于 2160（4:3 → 2880 × 2160）。
  框内的尺寸都在 H.264 Level 5.1 的 MaxFS 和 H.265 Level 5 的 MaxLumaPs 之内。
- 框只缩小短边本会超过 2160 的组合：3840 档的 Adaptive 与 4:3、正方形窗口的 2240 / 2560 / 2880、比 4:3 更方的窗口的 2880。
- 手机不发画面时，App 会认出并提示（§9b.7），不反复重新邀请。

以 1389 × 970 pt 的窗口（Adaptive）与 16:9 为例，各档的协商尺寸（竖向为同一尺寸转 90°）：

| 长边 | Adaptive 1389 × 970 | 宏块 | 16:9 | 宏块 |
|---|---|---|---|---|
| 800 | 800 × 560 | 1 750 | 800 × 448 | 1 400 |
| 960 | 960 × 672 | 2 520 | 960 × 544 | 2 040 |
| 1280（基线） | 1280 × 896 | 4 480 | 1280 × 720 | 3 600 |
| 1600 | 1600 × 1120 | 7 000 | 1600 × 896 | 5 600 |
| 1920（默认） | 1920 × 1344 | 10 080 | 1920 × 1088 | 8 160 |
| 2240 | 2240 × 1568 | 13 720 | 2240 × 1264 | 11 060 |
| 2560 | 2560 × 1792 | 17 920 | 2560 × 1440 | 14 400 |
| 2880 | 2880 × 2016 | 22 680 | 2880 × 1616 | 18 180 |
| 3840 | 3104 × 2160（框） | 26 190 | 3840 × 2160 | 32 400 |

Setup 的 Resolution 菜单列出全部档位；长边 ≥ 这台 iPad 屏幕像素长边（`windowScene.screen.nativeBounds`，页面进入窗口后才知道，`viewDidAppear` 时重建菜单）的档位带副标题
"Above this iPad’s screen"（比屏幕更清晰的画面只多耗 Wi-Fi 带宽）；例如屏幕 2360 × 1640 像素时 2560 / 2880 / 3840 带此说明。

大尺寸在下游的余量：触控 HID 描述符的逻辑最大值是 2 字节（`0x26`，有符号 16 位），触控报告是 16 位、`UInt16(clamping:)` 换算，3840 以内无溢出；`H264Surface` 直接把压缩帧交给
`AVSampleBufferDisplayLayer`（硬件解码，没有像素缓冲池）；单帧上限 8 MiB（`ScreenStream`、`AnnexB`）与显示队列 16 MiB 字节上限对 4K 的单帧足够。

**默认值与基线**：默认 1920 / Adaptive / 60 / H.265 在 1389 × 970 pt 的全屏窗口下是 1920 × 1344（1180 × 820 pt 时 1920 × 1328）。
基线 1280 / Adaptive / 30 / H.264 在全屏窗口下得到的尺寸与按屏幕比例计算的结果一致（`PictureSettingsTests`；例如 1389 × 970 pt 横向为 1280 × 896）。

依赖帧率的帧数阈值由所选帧率推导：接收端积压上限 `PictureSettings.receiverBacklogLimit`（约 1 s：30 → 30，60 → 60，默认值下为 60）；
显示层队列上限 `displayBacklogLimit`（约 2 s：30 → 60，60 → 120，默认值下为 120；另有 16 MiB 字节上限）。按秒计的阈值（`NativeReceiver.keyframeWaitRequestUIDelay` 3 s、
`keyframeWaitGiveUp` 8 s、`forceKeyFrame` 每秒至多一次）、统计面板的 fps（按时间窗口计算）、显示层（`DisplayImmediately`，无时间戳调度）与帧率无关。

诊断：接收端每次启动记录一次「Receiver display W×H at up to N fps; video H.264 / H.265 offered (H.264 also accepted); audio …」；显示层每次新格式记录「display: H.264 picture W×H」，
与协商尺寸不同时注明；全屏统计有一行 Picture（`pictureStatistics`：协商尺寸，不同时先写实际解码尺寸；maxFPS；实际编码）。

### 9b.3 尺寸与帧率选项的依据

| 事实 | 出处 |
|---|---|
| 尺寸按 16 对齐；宽 ≥ 640；最宽 1920 | Showcase `source/Showcase.m:990-991`、`:1027-1029`、`:1052-1060`，`README.md:115` |
| 预设 800×480 … 3840×2160，各边 480…3840；尺寸与帧率互不限制；「手机会钳到其编码器支持的尺寸」 | PlayPort `server/.../DisplayState.kt:36-57`、`README.md:217`、`:294` |
| 1920×720（8:3）作为横向预设 | PlayPort `DisplayState.kt:50` |
| `maxFPS` 在 30…60；没有参考工程向手机发低于 30 的值（PlayPort 服务器接受 24，但发送前钳到 30） | Showcase `source/carplay_services.m:163-166`、`README.md:116`；PlayPort `protocol/.../AirPlayDisplaySettings.kt:15-29`、`server/.../DisplayState.kt:43`；CarWithin `App/CarPlayInfo.swift:22-26` |

由此选定：两边都是 16 的倍数、长边下限 640；比例 Adaptive（默认）/ 16:9 / 4:3 / 8:3 及竖向 9:16 / 3:4；帧率 30 / 60（默认），不提供更低档位；长边上限 3840（PlayPort 的最大预设）。
没有找到 Apple 对 CarPlay 编码器尺寸 / 帧率的成文上限；实测得到的 3840 × 2160 框见 §9b.2。

### 9b.4 H.265（HEVC）

来源：请求 H.265 的两个字段是从 PlayPort（GPL-3.0，可改编，代码注释中注明出处）学到的；另一个接收端 CarWithin（AGPL-3.0-only）也有同样的 H.265 选项，
可作为这两个字段确实可用的旁证。码流与记录格式按公开标准处理：NAL 头按 ITU-T H.264 §7.3.1 / H.265 §7.3.1.2，avcC / hvcC 按 ISO/IEC 14496-15。
本仓库的实现（`ScreenCodec.swift`、`ScreenCodecTests.swift`、`CarPlayInfo` / `CarPlayMediaSession` 中的两处）是对照上述标准和 PlayPort 独立编写的，
不参考 CarWithin 的代码（AGPL）；本仓库不含 CarWithin 的代码。

| 事实 | 出处 |
|---|---|
| 请求 H.265：`/info` 顶层加空字典 `hevcInfo` | PlayPort `protocol/.../AirPlayInfoPlist.kt:71`，测试 `AirPlayInfoPlistTest.kt:38-48` |
| 同时在首个 SETUP（无 streams）的响应 `enabledFeatures` 里加 `"hevc"` | PlayPort `protocol/.../AirPlaySession.kt:475-476`（`["hevc", "iAPChannel", "viewAreas"]`） |
| 手机发 H.265 时 VideoConfig 是 hvcC 记录（可能带 `hvcC` 四字符码），否则 avcC；帧仍是 4 字节长度前缀 NAL | PlayPort `ScreenStream.kt:13`、`:105-111`、`:178-195` |
| H.265 关键帧 = IRAP（NAL 类型 16…21）；参数集 VPS 32 / SPS 33 / PPS 34；SEI 39 / 40 | ITU-T H.265 表 7-1；PlayPort `server/.../Wire.kt:129-150`（IRAP） |
| hvcC：22 字节固定部分（最后一字节低 2 位为 lengthSizeMinusOne）、numOfArrays、各数组（类型字节、16 位个数、每个 NAL 前 16 位长度） | ISO/IEC 14496-15 HEVCDecoderConfigurationRecord |

Showcase 没有 H.265（`docs/SHOWCASE_NOTES.md` 中「HEVC」一行）。
实测 iPhone 的 SETUP 请求里带 `features`：`uiContext, viewAreas, cornerMasks, focusTransfer, h.264Level5.1, mainBuffered, altScreen, enhancedSiri, hevc, fileTransfer, uiSync,
vehicleStateProtocol, sessionManagement, videoPlayback, logTransfer, iAPChannel`；请求 H.265 时手机发来 HEVC（hvcC 记录）。

**请求**：只在 Setup 选了 H.265 且 `VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)` 为真时（`SetupViewController.requestsHEVC`）请求；
不支持时菜单里 H.265 禁用（副标题 "Not supported by this iPad"），Video Codec 行的说明写明总是用 H.264；存着的选择（包括默认的 H.265）不改写，
但菜单勾选的、「Picture:」结果行显示的和发给手机的都是 H.264（不带 `hevcInfo`，`enabledFeatures` 只有 `viewAreas`）。请求时 `/info` 加 `hevcInfo = {}`（`CarPlayInfo.build`），
首个 SETUP 响应 `enabledFeatures = ["hevc", "viewAreas"]`（`CarPlayMediaSession.setup`）；手机 SETUP 里若带 `features` 数组，记录一行。

**解码**：无论请求了什么，都按实际收到的记录解码。`VideoConfigRecord(body:)`（TDSCarKitCore `ScreenCodec.swift`）先按 avcC 解析（`avcAnnexB`）；只有 avcC 解析失败的记录才按 hvcC 解析
（有 `hvcC` 四字符码时先试其后的字节，再试整段）。hvcC 解析逐个数组做边界检查，只输出 NAL 头类型为 VPS / SPS / PPS 的单元（SEI 等数组跳过，不会被当作画面入队）；
三者缺一、lengthSizeMinusOne ≠ 3、截断、长度越界、长度 < 2 都抛错。两者都不是：抛出「video configuration is neither H.264 (avcC) nor H.265 (hvcC)」，经「Video rejected」记录并结束该视频流。
两种编码的 NAL 表在 `VideoStreamCodec`（`.avc` / `.hevc`：`NALLayout` 移位与掩码、`keyFrameTypes`、按 CoreMedia 顺序排列的 `parameterSetTypes`）。
编码经 `ScreenStream.onCodec` → `CarPlayMediaSession.onVideoCodec` → `NativeReceiver`（会话记住编码，积压重同步按它识别关键帧 / 参数集；与请求不符时记一行日志；
只有驱动显示的会话才转给主线程）→ `H264Surface.codec`，与访问单元同经主队列，所以在参数集之前到达；切换编码时清空参数集、格式、队列与解码尺寸。
`H264Surface` 按 NAL 类型保存参数集，取齐后建格式（`CMVideoFormatDescriptionCreateFromH264ParameterSets` / `…FromHEVCParameterSets`，NAL 长度 4）；
积压、`forceKeyFrame`、`requestUI`、等关键帧放弃等逻辑两种编码共用。

### 9b.5 会话中改变画面区域：参考工程里的依据

会话中窗口缩放或旋转后画面留黑边；要按新窗口协商只能开始新的 AirPlay 会话（§9b.6）。依据是在 GPL 参考工程里查 `viewArea|changeViewArea|uiContext|altScreen` 的结果（CarWithin 未查）：

| 事实 | 出处 |
|---|---|
| PlayPort 每块显示只声明一个 view area，`initialViewArea` 固定 0；view area 是显示面板内的矩形（宽高 = 面板减去插入，带原点和 `safeArea`），不是另一种码流尺寸 | `protocol/.../AirPlayInfoPlist.kt:170-171`、`:176-197` |
| SETUP 应答的 `enabledFeatures` 总有 `viewAreas`（"so /info must always describe one"）；有仪表盘第二屏时再加 `altScreen` | `AirPlaySession.kt:475-480`、`AirPlayInfoPlist.kt:177` |
| `altScreen` 是第二块显示（仪表盘，stream 111、自己的 UUID 与 view area），运行中只用 `showUI` / `stopUI` + `forceKeyFrame` 切换它显示与否（"The stream stays up either way"），不改尺寸 | `AirPlaySession.kt:129-140`、`AirPlayInfoPlist.kt:11`、`:31` |
| 改变显示尺寸 / 帧率 / 编码时，PlayPort 服务器关闭当前会话并重启无线引导，「restarts CarPlay so the phone re-negotiates the display」 | `server/.../CarPlayServer.kt:290-305`（`restartWireless` `:307-324`） |
| Showcase 不声明 `viewAreas`，尺寸只在启动参数里给（`--width`），运行中不变；运行中与屏幕有关的命令只有 `requestUI` / `forceKeyFrame`（`:3701`、`:3707`）和 `changeModes`（MainScreen Take，`:3717-3731`），都不改变尺寸 | `source/carplay_services.m:132`、`:154-157`、`:1248-1261`、`:3701`、`:3707`、`:3717-3731` |
| 两个工程都没有运行中切换 view area 或改变显示尺寸的命令，也没有处理 `uiContext` | 上述 grep 无结果 |

结论：参考工程里**没有**不重连就改变画面区域或尺寸的已知方法。`/info` 可以声明多个 view area，但它们都是同一块固定尺寸显示里的矩形
（码流尺寸不变），切换所用的命令在参考工程里没有依据，所以本 App 不声明多个 view area，也不构造切换命令。改变尺寸的做法与 PlayPort 相同：结束 AirPlay 会话、重新邀请手机（§9b.6）。

### 9b.6 Fit to Window：全屏菜单里手动重新协商

- **为什么是手动的**：协议里没有会话中改变显示尺寸的命令（§9b.5），所以适应新窗口就是一次新的 AirPlay 会话，期间 CarPlay 的画面、触控和声音（正在播放的音频、导航提示）都中断。
  自动做会在每次缩放 / 旋转窗口时打断用户，所以由用户自己选。
- **何时出现**：全屏菜单（§9a）里，位于 Show Statistics 与 Disconnect 之间，标题 "Fit to Window"、副标题 "Reconnects the iPhone"、SF Symbol `arrow.up.left.and.arrow.down.right`
  （兜底的 action sheet 没有副标题，标题写作 "Fit to Window (Reconnects iPhone)"）。
  只在以下条件同时成立时出现（`ReceiverViewController.fitToWindowSize`）：比例为 Adaptive（会话中 Picture 选项被锁定，所以就是本次会话的选择）、会话正在显示视频（`displayedVideo`）且快速路径没有在进行、
  按**当前**窗口计算的尺寸与本次会话协商的尺寸宽或高不同。比较是纯函数 `PictureSizing.fitToWindow(negotiated:longSide:aspect:windowWidth:windowHeight:)`（`PictureSettingsTests`）：
  两者都是 16 的倍数，窗口只差几个点时通常取整到同一尺寸，所以普通的不等比较本身就是滞回；横竖翻转交换宽高，总算作不同（只有正方形画面两种方向相同）；
  固定比例、窗口尺寸不可用（0、负数、非有限）时不提供。
- **菜单内容**：菜单由 `UIDeferredMenuElement.uncached` 生成，每次打开时重新求值，所以打开那一刻的窗口尺寸和会话状态决定有没有这一项，窗口或会话状态变化时不重建菜单。
- **快速路径**：蓝牙在 CarPlay 期间保持（§6），所以先只重建 AirPlay 一侧，经仍打开的 iAP2 链路再次邀请手机；不行就走一次完整重连（「回退」）。
  阶段与超时在纯逻辑 `FastRefitMachine`（WirelessCarPlay 包，`FastRefitMachineTests`），由 `ReceiverViewController.startFastRefit` / `driveFastRefit` 执行，每一步写一行 `fast refit [+N ms]: …`（N 为自选中起的毫秒数）：
  1. **前提**（`WirelessBridgeCoordinator.fastRefitUnavailableReason`，在拆任何东西之前判断）：引导在运行、没有因 RFCOMM 在 AirPlay 中被关而压制自动连接、
     自动连接按 `BridgeAutoConnectPolicy` 是开的、RFCOMM 会话打开、有 AirPlay 会话、iAP2 链路 `normal` 且已识别 + 认证（`WirelessCarPlaySession.invitationUnavailableReason`）。不满足 → 立即回退。
  2. **结束 AirPlay 一侧**（`endAirPlayForRefit`）：`coordinator.beginFastRefit()`（置 `fastRefitActive`：控制连接关闭不触发 4 s 放行，也不算恢复策略的「AirPlay 结束」；视频计数归 0）→
     **全屏不退出**，显示等待遮罩 → `NativeReceiver.stop()`（控制连接、各流、监听器）。**不**调 `receiverStopped()`：引导、桥链路、RFCOMM、恢复策略都不动。
     旧会话已排进主队列的视频帧被丢弃（`FastRefitMachine.dropsVideo`）。
  3. **停顿 `FastRefitConfiguration.defaultPauseSeconds` = 0.3 s**（自选。PlayPort 改显示时关闭会话后等 750 ms 才开始新的引导（`CarPlayServer.kt` `restartWireless`，见 §9b.5），
     但它的 0x4301 还要在一次完整的 RFCOMM + iAP2 建立之后；这里停顿后直接邀请）。停顿也让主队列处理完旧会话的回调。
  4. **重新监听**（`restartReceiverForRefit`）：沿用会话的接收端配置（名称、地址、deviceID、Wi-Fi、端口），只经 `configureDisplay`（与 Connect 同一段代码）换显示尺寸与帧率 / 编码选项，
     同时换触控尺寸、重置统计 → `NativeReceiver.start`（同端口，被占用时换空闲端口）。
  5. **再次邀请**：监听就绪后 `coordinator.fastRefitInvite`（再查一次第 1 步的自动连接 / 压制 / RFCOMM 条件）→ `session.updateReceiverEndpoint`（端口 / pk）→
     放开 StartSession 扣留 → `session.inviteAgain` 发 0x4301——与引导时同一段 `sendStartSession` 代码；若会话中手机发过 0x4300（被扣住），这就是对它的应答，否则是不请自来的 0x4301。
     随后照常有 `StartSession (0x4301) sent (#n)` 日志、15 s 看门狗与恢复策略输入。
  6. **等手机**：RTSP 控制连接最多 `controlConnectionTimeout` = **8 s**（实测 0x4301 → RTSP 约 1 s；8 s 约为 15 s「无 RTSP 控制连接」看门狗 `controlConnectionGraceSeconds` 的一半，自选；
     重新监听的等待也用这个值），之后首帧最多 `firstFrameTimeout` = 15 s（同看门狗）。新会话的**第一个真正的画面**到达时等待遮罩消失、新画面取代旧画面，日志 `first video frame; done in N ms`。
     「第一个画面」是 `H264Surface.hasPicture`：自上次 `reset` 以来有一个画面访问单元（不只是参数集）交给了显示层——只含参数集的 VideoConfig 记录、等关键帧期间被丢掉的画面都不算。
  - **等待期间的全屏**（留在全屏原地等待，不回到 Display 页）：
    - **画面**：保留旧会话的最后一帧并调暗。`AVSampleBufferDisplayLayer.flush()` 只丢弃排队的帧、保留正在显示的图像（`flushAndRemoveImage()` 才清掉），所以第 2 步用
      `H264Surface.reset(keepingImage: true)`：队列、格式、参数集、解码尺寸照常清空，只用 `flush()`，并进入等关键帧（新会话 IDR 之前的画面被丢弃并请求关键帧，不会以没有参考帧的 P 帧糊在旧图上）。
      新尺寸的首帧直接取代旧图。其它会话结束（Disconnect、回退、后台）走 `stop()` 的 `reset()`（`flushAndRemoveImage()`）。
    - **遮罩**：`FullscreenSessionViewController` 的半透明黑色视图（35 %，铺满）加居中的白色 large `UIActivityIndicatorView`，在 `viewDidLoad` 里连同约束一起建好，
      层级在画面之上、统计面板与菜单按钮之下；等待时只切换显示和转圈（`setWaitingForPicture`）。
    - **触控**：等待期间不转发（`videoSurface.onTouch` 在 `fastRefit` 非空时丢弃，遮罩本身也接收触控）；`touchSize` 在第 4 步换成新尺寸。
      `reset` 时正在进行的旧触摸此后的移动 / 抬起都不发送（`ignoresCurrentTouch`，下一次按下时清除），新会话不会收到没有按下的抬起。
    - **菜单**：Disconnect 照常；Fit to Window 不出现；Show Statistics 照常，面板显示新会话的数据（时长在首帧前为 —）。
  - **回退**（恰好一次，不循环）：前提不满足、监听 8 s 内未就绪、接收端失败、0x4301 发不出去、8 s 内没有控制连接、首帧前控制连接全部关闭、15 s 内没有首帧 →
    日志 `fast refit: <原因>; falling back to a full reconnect`（`FastRefitFallbackReason`）；停顿可能是原因的三种（没有控制连接、首帧前连接全部关闭、没有首帧）在原因后注明
    ` (pause before the new invitation: 300 ms)`。然后是下面的完整重连（`fullReconnect`）；回退本身不会再启动快速路径。
  - **自动连接**：快速路径不碰它（引导没有停，策略的输入不变）。RFCOMM 会话若在旧控制连接全部关闭之后才断开，不进入压制，桥按常规重连，新的引导照常识别 / 认证、0x4300 被扣住；
    新链路识别 + 认证完成之前快速路径的邀请不可用（`invitationUnavailableReason`），这时就回退。
  - **算作会话**：快速路径期间 `fastRefitActive` 计入 `receiverSessionActive`：不能 Forget / 配对桥 / 删 bond；会话那台手机的卡片不提供 Pair Again
    （`DeviceStatusInput.fastRefitActive`，这时控制连接数可能为 0）。
  - **取消**：快速路径期间全屏不退出，取消的入口是全屏菜单的 Disconnect，另有进入后台或任何其它 `stop()`：先记 `fast refit [+N ms]: cancelled while <阶段>; stopping everything`，
    再照常全部停止（引导、到 iPhone 的蓝牙；桥链路保持，§3b；全屏连同等待遮罩退出、回到 Display 页）。
- **完整重连（回退）**：与用户手动操作相同——先走菜单 Disconnect 的 `stop()`（退出全屏、回到 Display 页），再对同一台 iPhone 调用卡片 Connect 的 `connect(_:)`，没有自己的拆除或启动代码。
  新会话在那次 Connect 执行时读取窗口（`configureDisplay`）。
- **两步之间等 4 s**（`refitSettleSeconds`）：`stop()` 在 App 内同步复位所有状态，但 `NativeReceiver.stop()` 在接收端自己的队列上异步执行、没有完成回调，
  旧会话已排进主队列的视频帧会在 `running` 重新置位之后到达，所以 Connect 不与 Disconnect 在同一个主队列轮次里执行。4 s 与协调器在 AirPlay 会话结束到下一次邀请手机之间的等待相同
  （`WirelessBridgeCoordinator.releaseHoldDebounceSeconds`），也给手机结束旧会话的时间；没有可以观察的「已结束」状态，所以是固定等待。
  等待期间该手机的卡片显示 Connect 的第 1 步 "Connecting to bridge" 和 Cancel；Cancel、App 进入后台或任何其它 `stop()` 都取消这次 Connect（日志 `Fit to Window: reconnect cancelled`）。
  Connect 启动不了时（例如缺 Wi-Fi 密码）显示与普通 Connect 相同的问题文字；之后与普通 Connect 完全相同。
- **等待期间算作会话**：这 4 s 里接收端没有运行，但协调器的 `connectPending` 为真（只经 `ReceiverViewController.refitConnect` 的 `didSet` 置位 / 清除），计入 `receiverSessionActive`：
  ESP32 详情页的 Forget This Bridge 与已配对设备列表的删除不可用；桥链路空闲时 ESP32 卡片和详情页标题区显示 "Connecting…"（`DeviceStatusInput.connectPending`）。
- **防重入**：选中后 `fastRefit` / `refitConnect` 已设置，再次选择不起作用；从打开菜单到选择之间窗口又变回了协商时的形状，则只记一行日志、不断开。
- **日志**：每次使用一行 `Fit to Window: picture 1280 × 896 → 1280 × 1104 (window 700 × 600 pt); fast path: …`，之后是 `fast refit [+N ms]: …` 各行；
  回退时 `Fit to Window: disconnecting, then connecting <iPhone> again` 和 Disconnect / Connect 自己的日志。
- 完整重连期间手机卡片沿用普通 Connect 的进度文字，不另设「正在适应窗口」之类的文字。

### 9b.7 「iPhone 不发这个画面」的识别与提示

iPhone 不发某个尺寸的画面时（实测，§9b.2「上限」），H.265 下它在 RECORD 之后立即发会话级 TEARDOWN、一帧不发——若当作普通的「AirPlay 结束」，自动恢复会一次次重置 RFCOMM、重新邀请（寻呼手机）；
H.264 下会话挂着却没有画面。这两种情形被认作「手机拒绝了这个画面」：停止整个会话并说明原因，不重新邀请，不自动改设置。

- **事实从哪里来**：`NativeReceiver` 对每个控制会话记下最近一次 RECORD 的时刻和之后收到的视频访问单元数（参数集也算），经 `onRecordedSessionReport`（主线程）报告
  `RecordedSessionReport`（DeviceModel）：会话结束时（手机的会话级 TEARDOWN → `phoneTeardown`；控制连接被手机正常关闭 → `phoneClosedConnection`；连接失败 / keepalive / 看门狗超时 / 协议拒绝 → `connectionFailed`；
  接收端自己停止 → `closedByReceiver`；每次 RECORD 只报一次结束），以及 RECORD 后 `PictureRefusal.noVideoTimeoutSeconds` = 15 s 仍无任何视频、连接仍开着时（`stillOpen`，
  同时记一行 `No video 15 s after RECORD; the control connection is still open`）。
- **判定**是纯函数 `PictureRefusal.classify(_:context:)`（`PictureRefusalTests`），`ReceiverViewController.recordedSessionReported` 补上 App 知道的事实（`PictureRefusalContext`）：本次 Connect 的
  Resolution 档位、是否请求了 H.265、本次 Connect 里是否已有过视频、此前「手机很快结束且无视频」的次数、App 是否正在自己结束会话。结果 `.pictureRefused` / `.normalEnd` / `.undetermined`，保守：
  1. App 自己结束的会话一律不算：Disconnect / Cancel / 接收端失败（`stop()` 先清 `running`）、App 进入后台（`applicationState == .background`；后台时 `stop()` 也会先运行）、Fit to Window 快速路径进行中（`fastRefit`）及其完整重连的等待（`refitConnect`）；
     `closedByReceiver` 也一律不算。没到 RECORD 的不算。
  2. 本次 Connect 里出现过任何视频（包括之前的 AirPlay 会话）→ `.normalEnd`，以后不再判定。
  3. 只有超出安全基线（`PictureSettings.baseline`，§9b.1）的画面才可能怪到画面上（`PictureRefusal.isSuspect`）：Resolution 档位不是 1280（比例、帧率不算），或请求了 H.265。
     基线画面下网络不稳导致的失败永远不归咎于画面，照旧交给自动恢复。默认值（1920、H.265；不支持硬件 HEVC 的 iPad 上是 1920、H.264）超出基线，所以默认值下手机不出画面也会按下面的规则判定并提示。
     提示文字只写协商的尺寸和编码，不说是用户改过的设置，默认值下同样适用。
  4. `connectionFailed` 永远不算（网络 / 协议问题）。
  5. 手机在 RECORD 后 `quickEndSeconds` = 5 s 内发会话级 TEARDOWN、没有视频 → **一次即判定**（实测的模式：同一秒内）。
  6. 手机在 5 s 内只是关闭控制连接、没有 TEARDOWN、没有视频 → 只有作为本次 Connect 里**出视频之前的第二次快速关闭**才判定（`earlierQuickEndsWithoutVideo` ≥ 1：之前有过一次不是 App 造成的、5 s 内无视频的手机端结束；中间别的结束不清零，出过视频则不再判定。拒绝时没观察到这种形式；手机关 Wi-Fi 时也会正常关闭连接）。
  7. RECORD 后整整 15 s 没有任何视频、控制连接仍开着 → 判定。依据：实测会话的第一帧都在 RECORD 后 ≤ 1 s 到达（debug 构建较慢的 pair-setup 在 RECORD 之前）；
     15 s 是给异常慢的首帧（例如手机上的提示）留的大余量。5 s / 15 s 都是自选值。
- **判定为拒绝时**（`ReceiverViewController.pictureRefused`）：记一行 `PictureRefusal.logLine`（例如 `Picture refused by the iPhone: the iPhone sent TEARDOWN 0.0 s after RECORD with no video (asked 3664 × 2560, H.265); stopping without reconnecting — choose a lower resolution in Setup`），
  然后走与 Disconnect 相同的 `stop()`：停止接收端、引导、恢复策略和 RFCOMM 自动连接，关闭到 iPhone 的 RFCOMM；桥链路本身保持（§3b）——所以没有任何东西再邀请或寻呼手机。
  随后切到 Setup 页，在 Picture 区 Resolution 行**正下方**显示红色说明行并滚动到那里（`SetupViewController.reveal(.resolution, problem:)`；弹出菜单不能被程序打开，所以不聚焦、不改值），
  同一句也显示在该 iPhone 的卡片上（`devices.connectProblem`）：`PictureRefusal.message`，"The iPhone did not send a picture at W × H (H.265). Choose a lower resolution, or H.264; 1280 with H.264 is the most compatible. If the iPhone was showing a prompt, connect again."
  （请求 H.264 时为 "… (H.264). Choose a lower resolution."；尺寸是本次协商的尺寸）。
  说明行在改任一 Picture 选项或下一次 Connect 时消失，改 Wi-Fi 信息不清除它；改 Picture 选项时 Setup 经 `onPictureProblemCleared` 通知宿主，
  卡片仍显示正是这一句时也随之清除（`pictureRefusalOnCard`）。
- **为什么不会在别的时候触发**：快速路径、用户 Disconnect、进入后台都使 `appEndingSession` 为真，接收端自己停止报 `closedByReceiver`（`PictureRefusalTests`）；
  无视频检查只在会话仍在、仍是同一次 RECORD、仍无视频时才报告，接收端停止后不会迟到。
  Fit to Window 只在已出画面时才能开始，`videoSeenThisConnect` 只在 Connect 时清零，所以快速路径的新会话报告一律 `.normalEnd`；回退的完整重连是新的 Connect，重新开始判定。

## 9c. 界面语言（英文 / 简体中文）

### 9c.1 机制

- **`ios/Packages/AppLocalization`**（无依赖，Linux 可测，`scripts/test-ios.sh --package AppLocalization`）：
  `AppLanguage`（`.english` = "en"、`.simplifiedChinese` = "zh-Hans"；`nativeName` 是语言自己的名字 "English" / "简体中文"，菜单里不随界面语言变化；
  `displayLocale` 给用户可见的日期格式化用（系统 locale 的语言与界面语言一致时原样返回 `Locale.current`，保留地区格式和 12/24 小时制；不一致时只换语言、地区取自当前 locale）；`resolve(preferredLanguages:)` 按顺序取第一个语言代码为 zh 或 en 的条目——"-" 与 "_" 都接受、不区分大小写，
  zh 一律（含 zh-Hant / zh-TW）→ 简体中文，都没有 → 英文）、`AppLocalization.language`（NSLock 保护，任意线程可读写，默认 `.english`，
  Linux 测试依赖这个默认值）、`L(english, chinese)`（按当前语言返回其一）。App 自己的文字不用 .strings 表：每句都在原处写成 `L("English", "中文")`，
  在显示时求值，所以切换语言只需改 `AppLocalization.language` 再重画。DeviceModel 依赖它（Setup 的画面文字、画面被拒的提示、ESP32 详情页和诊断页的文字在那里生成）。
  另有 `LocalizedText`（`english` / `chinese` 两份、`current` 取当前语言、`description` 与字符串插值取英文、`init(verbatim:)` 两份相同、`+` 逐语言拼接），
  给「存成状态、又写日志」的整句用（规则 10）。ESPBridge 也依赖它（失败提示、配对失败、桥不受支持、关闭原因、搜索错误的 `userText` 在那里生成）；
  WirelessCarPlay 不依赖（它只有日志和协议文字）。
- **唯一的真相来源是 App 自己域里的 `AppleLanguages`**（`AppLanguageSettings.swift`）：当前选择 = 该键第一项经 `resolve` 得到的语言；没有这个键 = 「跟随系统」。
  App 包里有 `en.lproj` 和 `zh-Hans.lproj`（Info.plist 的 `CFBundleLocalizations`），iPadOS 因此在「设置 › App › ESPCarKit › 语言」里提供这一项（未确认，§11 第 35 项）；
  系统改它时写的是同一个键并重启 App（未确认，§11 第 35 项），所以 Setup 里的选项和系统设置永远是同一个值，不会两处打架。
- **启动时机**：`AppDelegate.application(_:didFinishLaunchingWithOptions:)` 第一件事调 `AppLanguageSettings.applyAtLaunch()`
  （有选择用选择，否则用 `Locale.preferredLanguages`），在任何界面、任何文字生成之前。
- **Setup 的「Language」组**（最后一组，在 Receiver 之后）：一行弹出菜单，"System" / English / 简体中文，当前选择打勾；**不受 `isLocked` 影响**
  （会话进行中也能改，只影响界面文字）。选择后 `AppLanguageSettings.choose(_:)`：固定语言写 `AppleLanguages = [rawValue]`，跟随系统删掉这个键，
  再用 `UserDefaults.standard.stringArray(forKey: "AppleLanguages") ?? Locale.preferredLanguages`（删掉 App 域后读到的是全局域的系统语言列表）解析；
  设置 `AppLocalization.language`，记一行英文日志（`[APP] Language: zh-Hans (chosen in Setup)`），在主线程 post `.appLanguageDidChange`。
  选择和语言都没变就什么都不做。
- **实时切换**：`ReceiverViewController.languageChanged` 观察 `.appLanguageDidChange`：重设三个页签的标题，
  对三个根页面（`DevicesViewController`、`SetupViewController`、`ActivityViewController`，都实现 `LanguageRefreshing.applyLanguage()`）重画，
  再重新生成设备页的网络说明和身份文件横幅（会话进行中不动「Picture」行）。各页的导航标题在各自的 `applyLanguage()` 里重设；设备页的导航标题 "ESPCarKit" 是 App 名，不翻译。
  Setup 重设所有行标题、副标题、占位文字、菜单、内容行和可见的表头表脚（不可见的在滚入时按新语言配置）；
  Activity 重设标题、搜索框占位、栏按钮、筛选菜单、空状态和「最新」按钮，并重新配置列表的行（VoiceOver 的「错误。/ 警告。」前缀）。
- **取舍**：
  - ESP32 详情、配对页和诊断子页由 `DevicesViewController.presentBridgeScreen` 模态显示，模态会挡住页签栏，而语言只能在 Setup 页签里改，所以它们不会在语言切换时开着，不需要实时切换；
    三个页签自己的导航栈里没有子页面（`languageChanged` 里对未选中页签的 `popToRootViewController` 只是防御）。
  - 已经作为 `String` 状态存起来的整句文字保持原语言，直到被替换：例如 `devices.connectProblem`（Connect 发现的问题）、`pictureRefusalOnCard`、
    Setup 的 `problem` 行（由宿主传入的文字）。桥接器这一侧存成 `LocalizedText` 的（传输层的 `lastError`、配对失败原因、钥匙串问题、
    桥接器的搜索结果说明 `scanNote`）切换后也跟着变。
  - **系统错误描述**：App 包声明了 zh-Hans，所以界面是中文时（从下次启动起），系统框架给出的错误描述（`localizedDescription`、`SecCopyErrorMessageString`，例如 CoreBluetooth、Network、钥匙串）也会是中文，包括写进日志的那部分。我们自己写的日志文字仍是英文。
  - **繁体中文**：zh-Hant 用户的界面是简体中文。但 iPadOS 为该用户选择 App 包的本地化时，未必会落到 zh-Hans，可能落到 en，于是权限弹窗和系统按钮可能是英文。未确认。
  - 来自 iPadOS 本身的文字（共享面板、系统菜单项、搜索框的「取消」、权限弹窗）跟随 `AppleLanguages`，**下次启动 App 时**才切换；
    不在界面上说明。权限弹窗的说明文字来自 `InfoPlist.strings`（见下）。
  - `AppLanguageSettings.choice` 在启动时从 `persistentDomain(forName:)` 读一次并缓存（仅主线程；`choose(_:)` 写入后同时更新缓存），因为 `set(_:forKey: "AppleLanguages")` 后该域是否立即读到新值未确认。
- **打包**：Info.plist 声明 `CFBundleDevelopmentRegion = en`、`CFBundleLocalizations = [en, zh-Hans]`；`ios/Resources/en.lproj/InfoPlist.strings`
  （与 Info.plist 原文逐字相同）和 `ios/Resources/zh-Hans.lproj/InfoPlist.strings` 给三个权限说明（蓝牙、本地网络、麦克风）；
  `ios/xtool.yml` 的 `resources` 把两个目录以最后一级名字复制到 `ESPCarKit.app/` 根下。

### 9c.2 翻译规则（以后新增界面文字必须用 `L()`）

1. 每个**用户可见**的字符串都写成 `L("English", "中文")`，在显示的时候求值。英文是原文（测试和文档按它引用），中文是译文。
2. 不翻译：日志（`DiagnosticLog` / `DeviceLog` / `NSLog` / `print` / `onLog` 回调、Activity 时间线里显示的日志行本身、导出的日志文件内容和文件名）；
   发给 iPhone 或 ESP32 的任何东西（协议字段、接收端名称默认值 "ESPCarKit"、型号 "TDSCarKit1,1"、"TDS Car Kit"、HID 名称）；
   UserDefaults / Keychain 键、标识符、SF Symbol 名；导航标题 "ESPCarKit"。
3. 同一句话既写日志又显示在界面上：日志保持英文，界面用 `L()`。日志绝不能变成中文（例：`ConfigurationError.message` 写日志，`errorDescription` 显示；
   `PictureRefusal.logLine` 英文、`PictureRefusal.message` 双语）。
4. 文字必须在显示时求值：界面文字常量写成计算属性（`static var x: String { L(...) }`）或函数，不用 `static let` / 存储的 `let`。
5. 插值：每种语言写完整句子——`L("Paired on \(date)", "配对于 \(date)")`；不要把翻译过的片段按英文语序拼接。英文的单复数分支保留，中文不分单复数。
6. 用户可见的日期用 `AppLocalization.language.displayLocale` 在格式化时设置 locale；日志用的格式化器保持 `en_US_POSIX`。
7. 单位和技术记号不变：fps、ms、kbps、s、H.264、H.265、`1280 × 720`、IP、SSID、RTSP、iAP2、RFCOMM、BOOT、MAC 地址格式。
8. 中文风格：简体中文，按 Apple 中文界面惯例——全角标点（，。：；！？（）“”），中文与拉丁字母 / 数字之间加一个半角空格（"添加 iPhone"、"第 2 步"），
   省略号用 "…"，称呼用「你」，语气简洁。按钮和标题不加句号。
9. 术语表（必须统一使用）：

| 英文 | 中文 |
| --- | --- |
| 页签 Display / Setup / Activity | 设备 / 设置 / 日志 |
| CarPlay、AirPlay、iPhone、iPad、iPadOS、ESP32、Wi-Fi、Siri、BOOT、H.264、H.265 | 保持原文 |
| bridge / ESP32 Bridge | 桥接器 / ESP32 桥接器 |
| Bluetooth / Bluetooth address / Bluetooth LE | 蓝牙 / 蓝牙地址 / 低功耗蓝牙 |
| Keychain | 钥匙串 |
| Pair / Pairing / Paired / Pair Again | 配对 / 配对 / 已配对 / 重新配对 |
| Forget This Bridge | 忽略此桥接器 |
| Connect / Disconnect | 连接 / 断开连接 |
| Connected / Connecting… / Connecting / Not connected / Can't connect | 已连接 / 正在连接… / 正在连接 / 未连接 / 无法连接 |
| Reconnecting… | 正在重新连接… |
| Add iPhone / Delete iPhone | 添加 iPhone / 删除 iPhone |
| Reaching iPhone（连接步骤） / Contacting the iPhone… / reach（iPhone、ESP32） | 正在通过蓝牙连接 iPhone / 正在连接 iPhone… / 连接（不用「联系」） |
| Searching for the ESP32… | 正在搜索 ESP32… |
| Cancel / Done / OK / Continue / Try Again / Close / Remove / Delete / Stop / Accept / Reject / More | 取消 / 完成 / 好 / 继续 / 重试 / 关闭 / 移除 / 删除 / 停止 / 接受 / 拒绝 / 更多 |
| Copy / Copy All / Share… / Clear / Filter / Latest / Jump to Latest / Export Log… / Search | 拷贝 / 全部拷贝 / 共享… / 清除 / 筛选 / 最新 / 跳到最新 / 导出日志… / 搜索 |
| Actions / Show（菜单标题） | 操作 / 显示 |
| All Activity / Issues Only / No Issues / No Results | 全部日志 / 仅问题 / 没有问题 / 无结果 |
| Network Name（Wi-Fi 组第一行） / Password / Open Network / Show Password / Hide Password / Forget Saved Password / IP Address | 网络名称 / 密码 / 开放网络 / 显示密码 / 隐藏密码 / 删除已存储的密码 / IP 地址 |
| Required / Not available | 必填 / 不可用 |
| Picture / Resolution / Aspect Ratio / Adaptive / Frame Rate / Video Codec / Fit to Window | 画面 / 分辨率 / 宽高比 / 自适应 / 帧率 / 视频编码 / 适应窗口 |
| Fixed 16:9 / (default) / (ultra-wide) / up to N fps / (asked W × H) | 固定 16:9 / （默认） / （超宽） / 最高 N fps / （请求 W × H） |
| Statistics / Show Statistics / Hide Statistics | 统计信息 / 显示统计信息 / 隐藏统计信息 |
| Driving / Right-hand drive / Left-hand drive / Driver’s Seat | 驾驶 / 右舵 / 左舵 / 驾驶座 |
| Audio / Receiver / Name / Firmware / Diagnostics / Session / Key / Encryption / Authentication / Invitation / Recovery | 音频 / 接收端 / 名称 / 固件 / 诊断 / 会话 / 密钥 / 加密 / 认证 / CarPlay 请求 / 恢复 |
| Invitation（CarPlay StartSession，0x4301；含 Invitation sent / inviting the iPhone again 等） | CarPlay 请求（已发送 CarPlay 请求 / 重新向 iPhone 发送请求；不用「邀请」「联系」） |
| Language / System | 语言 / 跟随系统 |
| About / Version（Setup 最后一区；值是版本字符串，不翻译） | 关于 / 版本 |
| Unknown device / Unnamed device / Other device | 未知设备 / 未命名设备 / 其他设备 |
| Step 2 of 4 | 第 2 步（共 4 步） |
| phone（指用户的 iPhone） | iPhone |
| flush（解码器） | 清空解码器 |
| pairing slot | 配对位置 |
| 系统设置路径 | `“设置”>“蓝牙”`（各级都加中文引号） |
| this iPad / this display | 这台 iPad / 此显示屏 |
| advertised as / the name of this CarPlay display（接收端名称） | CarPlay 显示屏的名称（不用「对外广播的名称」） |
| tap Connect（说明文字里） | 轻点“连接” |
| Save / Saved（存储） | 存储 / 已存储 |
| Error. / Warning.（VoiceOver 前缀） | 错误。/ 警告。 |
| Unavailable / Not supported（卡片状态） | 不可用 / 不支持 |
| Inviting / Starting CarPlay / Connecting to bridge（连接步骤） | 正在请求 CarPlay / 正在启动 CarPlay / 正在连接桥接器 |
| Last connected 5 minutes ago | 上次连接：5 分钟前（相对时间用 `AppLocalization.language.displayLocale` 格式化） |
| Dropped / Keyframe requests / RTSP request gap / underruns（统计面板） | 丢帧 / 关键帧请求 / RTSP 请求间隔 / 欠载 |
| Bandwidth（统计面板） | 带宽 |
| Bandwidth trend（统计面板的走势小图） | 带宽走势 |
| Reset Position / Codes Match / Unnamed device | 重置位置 / 代码一致 / 未命名设备 |
| bond（桥接器上的蓝牙配对） / Stored Pairings / Remove Pairing | 配对 / 已存储的配对 / 移除配对 |
| scan / Scan for iPhone（桥接器的 INQUIRY） | 搜索 |
| pairing window / press BOOT / briefly press BOOT | 配对窗口 / 按 BOOT 按钮 / 短按 BOOT 按钮 |
| Pair ESP32 / Cancel Pairing / Keep Pairing / Stop Pairing | 配对 ESP32 / 取消配对 / 继续配对 / 停止配对 |
| Nothing was stored. | 未存储任何内容。 |
| link key mismatch | 链路密钥不匹配 |
| BLE / LE / L2CAP / GATT / PSK / MAC / ERROR、协议消息名（HELLO_ACK、AUTH_OK、INQUIRY_COMPLETE…） | 保持原文 |
| Counters / Last Errors / Last Attempt / Skipped Bridges（诊断页分组与行） | 计数 / 最近的错误 / 上次尝试 / 已跳过的桥接器 |
| CarPlay Setup / CarPlay Session（诊断页） | CarPlay 建立 / CarPlay 会话 |
| Signal: Strong / Medium / Weak / Unknown | 信号：强 / 中 / 弱 / 未知（配对选择里：信号强 / 信号中等 / 信号弱 / 信号未知） |
| Protocol / Version 1 / Versions 1–2 | 协议 / 版本 1 / 版本 1–2 |
| Log / View Log / Export Logs / New lines ↓ | 日志 / 查看日志 / 导出日志 / 新内容 ↓ |

10. **存成状态、又写日志的整句用 `LocalizedText`**（`AppLocalization`）：先存 `LocalizedText("English", "中文")`，日志一律取 `.english`，界面取 `.current`——切换语言后已存的文字也跟着变。技术细节（系统错误描述、协议名、地址、桥选择器的原因）用
    `LocalizedText(verbatim:)` 或放进两种语言的同一位置，不翻译。生成它的类型用英文属性给日志（`description` / `message` /
    `describe(transportName:)`），另加 `userText`（`BridgeFailureHint`、`BridgePairingFailure`、`BridgeUnsupportedReason`、`BridgeInquiryError`、
    `BridgeInquiryAbortReason`，`BridgeLinkCloseReason.userText(transportName:transportDetail:)`，`BridgeBLESelector.notFoundText()`），
    其 `.english` 必须等于英文属性（`ESPBridge` 的 `LocalizationTests` 逐个断言）。App 里：`ESP32Transport` 的 `lastError`、`credentialsError`、
    `ESP32PairingState.failed`、`startPairing` / `choosePairingBridge` 的拒绝原因，`BLEBridgeCarrier` 的事件、可用性、`lastProblem`、发送错误，
    `WirelessBridgeCoordinator.scanNote` 与配对 / 忘记的拒绝原因都是 `LocalizedText`；`AccessoryTransportState.failed` 与 `onGaveUp` 只带英文
    （它们只进日志）。英文文字被用来判断（`hasPrefix`、相等比较）时一律比 `.english`。
11. 诊断页：行标题、分组标题、按钮、提示、状态描述用 `L()`；技术原始值照原样显示——地址、固件版本、计数、协议 / 状态码名、
    桥接器 ERROR 帧（`lastFatalBridgeError`）、无线会话自己的错误（`WirelessCarPlayStatus.lastError`）、接收端的 Bonjour / 媒体状态串、
    自动恢复策略自己的状态读数（`BootstrapRecoveryPolicy` 的 `description`）。iPhone 卡片在引导失败时：英文显示会话的错误；
    中文显示失败阶段，后面括号里附会话的英文错误（`BridgeStatusPresentation.bootstrapFailureText`）。

## 10. 私有 API 与 entitlements

**App 不使用任何私有 API，也不使用任何 entitlement。** 只用公开 API：Network.framework（AirPlay 接收端的 `NWListener`、音频的 UDP `NWConnection` 等；不用于桥）、CoreBluetooth（BLE 承载：`CBCentralManager`、`CBPeripheral.openL2CAPChannel`、`CBL2CAPChannel`）、Security（Keychain `SecItem*`、配件身份密钥）、CryptoKit
（`TDSCarKitCore` 的 AirPlay 配对与媒体加密、桥的会话加密与配对密钥协商）、AVFoundation（`AVSampleBufferDisplayLayer` 显示、音频）。VideoToolbox 只用 `VTIsHardwareDecodeSupported` 判断能否提供 H.265 选项；解码由 `AVSampleBufferDisplayLayer` 完成。
源码里没有 `dlopen`、`objc_msgSend`、`NSClassFromString`，也不导入 ExternalAccessory 框架；名字里带 ExternalAccessory 的只有 `ExternalAccessoryProtocolDeclaration`
（`WirelessCarPlay` 包的数据类型，是发给手机的 iAP2 参数）。

`Info.plist` 声明：`NSBonjourServices`（只有 `_airplay._tcp`）、`NSLocalNetworkUsageDescription`（AirPlay 接收端需要）、
蓝牙和麦克风的用途说明（`NSBluetoothAlwaysUsageDescription` 只说经蓝牙连接 ESP32 桥接器）；不声明任何后台模式。

**不包含的上游路径**：上游 iPhone 同机模式用 `DirectAccessoryTransport.m` 加载私有 `CoreAccessories.framework` 并用 `objc_msgSend` 调 `ACCTransportClient`（`SameDeviceProbe`）；
这部分不在本仓库中，源码可在固定的上游 commit 查到（`THIRD_PARTY_NOTICES.md`）。上游的 Wi-Fi 名称检测（`NEHotspotNetwork` + 定位权限，需
`com.apple.developer.networking.wifi-info`）也不在本仓库中，所以不需要定位权限。

**签名**：用 `xtool auth login` 的免费 Apple ID：profile 7 天过期，设备上 Bundle ID 带 `XTL-<TeamID>.` 前缀，**拿不到私有 entitlements**，所以 App 不能依赖它们。
实测 Keychain 在该签名下可用。

## 11. 已知缺口与未验证假设

下面列出尚未实现、尚未确认或从未在真机上测试过的事项。

**协议与 CarPlay 会话**

1. **AirPlay stream type 130（AirPlay 内的 iAP2 隧道）与 `iAPChannel` 特性没有实现**：`CarPlayMediaSession.setup` 只处理 100/101/102（且需 `audioEnabled`）和 110，其余类型抛 `unsupported media stream type`；130 例外：记录日志 `Media stream type 130 (iAP2 over AirPlay) requested but NOT implemented; skipping this stream`（MEDIA）并跳过该 stream，不关闭 RTSP 会话。`IAP2LinkConfiguration.tunnel` 预设已存在，但没有接线；是否必需见 `PROTOCOL_DIFF.md` §10 第 9 项。观察到的会话里 iPhone 只请求了 stream type 110（视频）和 102（音频）（我们的 SETUP 响应不宣告 `iAPChannel`），手机是否容忍缺失的应答未确认；若手机因此断开会话，这是第一个要实现的功能。
2. **Wi-Fi 信道发 0**（「未知」；App 读不到所连 Wi-Fi 的真实信道），BSSID 不发：只在一个网络上测过，其它网络是否可用未测试。
3. **EAK 载荷语义**：`IAP2LinkEngine` 实现了 EAK（`0x20`）的收发，但载荷格式依据 PlayPort，没有对照真机；TDS 把 `0x20` 当复位（见 §5.4）。未确认。
4. 手机 CarPlay 设置里的车辆条目 / PIN 3939 配对流程（`PROTOCOL_DIFF.md` H7 的一部分）未确认。
5. 其余协议层未确认项：`PROTOCOL_DIFF.md` §10 与 §11（H1–H8）。ESP32 侧请求：`PROTOCOL_DIFF.md` §12。
6. 1280 以上尺寸、60 fps、H.265 与尺寸上限只在一台 iPhone 上测过；更多机型与 iOS 版本未测。默认值（1920、60 fps、H.265，§9b.1）本身超出安全基线，所以这一条也适用于默认值；其它 iPhone 不出画面时会按 §9b.7 提示。
7. 尺寸上限到底是 3840 × 2160 的框、面积还是编码级别未确认（§9b.2）。
8. 大画面在 60 fps 时的实际帧率、iPad 解码 / 显示大画面时的负载与延迟、Wi-Fi 带宽是否够用未测量。默认值（1920、60 fps，§9b.1）同样未测量。
9. H.265：hvcC 是否带四字符码未确认；H.265 下的锁屏恢复（`forceKeyFrame` / `requestUI`），以及 H.265 会话之后再开 H.264 会话，都未在真机上测试。默认请求 H.265（§9b.1），所以这些是默认路径。
10. 「iPhone 不发这个画面」的识别与提示（§9b.7）从未在真机上运行（3840 × 2160 的框内不会发生）；正常会话是否可能在 RECORD 后 15 s 内都不发视频（例如首次使用 CarPlay 时手机上的确认提示出现在 RECORD 之后，超出基线的画面——包括默认值——下会被误报）未确认。
11. Fit to Window 快速路径的回退路径与等待新画面期间的取消（§9b.6）未在真机上运行。
12. 会话中不重连就改变画面区域在参考工程里没有依据（§9b.5），手机是否接受多个 view area 未知。
13. iPhone 不在 iPad 所在网络时，经 0x5703 让它加入的路径未测试（测过的会话里 iPhone 已在同一网络；对应 `PROTOCOL_DIFF.md` H2）。
14. iPhone 首次连接时判定不能经 Wi-Fi 进行 CarPlay、不建立 RTSP 的原因未证实（App 有提示，见 §9a「邀请无回应提示」）。

**恢复与连接**

15. **自动恢复**（见 §6）：半开控制连接检测（keepalive / 看门狗）与视频积压重同步 / `forceKeyFrame` 路径从未在真机上触发；链路死亡 / 引导停滞后的自动重置只有 Linux 单元测试；数值（除 PlayPort 的 20 s 外）是自选的、未经验证的取值。
16. CarPlay（AirPlay）期间手机自己断开 RFCOMM 的情形，即压住自动连接、AirPlay 结束才重连的路径，未在真机上触发。
17. 长时间会话（十分钟以上，soak）以及与 2.4 GHz Wi-Fi 的共存、走开再回来的重连、App 退到后台再回前台，都未在真机上测试。
18. 通话与 Siri（麦克风上行）未在真机上测试。
19. **桥链路常驻（§3b）**，以下未在真机上测试：长时间空闲链路（心跳之外 iOS 或固件是否另有断开条件）；找不到桥时的放慢节奏与 CarPlay 期间暂停搜索；回前台重连；iPhone 自己连入 RFCOMM（§3b 末段）；手机主动断开 RFCOMM；会话之外的 RFCOMM 被关闭；不可重试的链路失败（密钥被拒 / 不支持的桥）；蓝牙关 / 开。

**桥与蓝牙**

20. 桥转发的配对确认弹窗（`PAIRING_CONFIRM_REQUEST`）、已配对设备列表，未在真机上测试。
21. **扫描找手机（INQUIRY_START，§5.2a）**：固件的名称补报（`BRIDGE_PROTOCOL.md` §6.9）在 App 侧按地址更新的逻辑未在真机上观察到；旧固件回 UNSUPPORTED，App 据此禁用该功能，此时需手工填写手机地址。iPhone 自己连入约 1.3 s 后断开 ACL 只是 ESP32 固件一侧的观察，本仓库未复现；所以首次仍是对（扫描选出或手工填写的）地址发 RFCOMM_CONNECT，由配件发起配对（iPhone 须解锁并停在设置 > 蓝牙），之后自动连接只连选中的手机，没有选中的手机时为 `noTarget`（§4 第 5 步）。
22. **与 Bridge 配对（§5.1a，规范 §4.5）**：失败路径、先点 Pair 再按 BOOT 的各种情形、范围内有多块桥 / 多块桥同时开窗、确认框到期，都未在真机上测试；协议引擎、X25519 / HKDF（RFC 7748 §5.2 / §6.1、RFC 5869 A.1–A.3、规范 §11.17 与 vectors.json `pairing` 向量）和全部失败情形只有 Linux 单元测试。CryptoKit 对低阶点是抛错还是返回全 0 未确认（两种都按中止处理）。纯 Swift X25519 在 Debug 构建下约 15 ms 一次，只在没有注入 CryptoKit 时用于设备。
23. **会话加密（§5.1b，规范 §4.6）是必选的**：拒绝路径（旧固件、关闭认证的桥）、「Not supported」提示状态、没有密钥就不连接的规则只有 Linux 单元测试（引擎、卡片逻辑）与交叉编译（App）；解密失败处理与「连续 3 次后停止」、真实桥上 4080 字节 DATA 的大流量吞吐未测试；设备上 `CryptoKitAEAD` 与纯 Swift 实现的逐字节一致没有单独比对（两端都能解开对方的帧）。纯 Swift ChaCha20-Poly1305 对 RFC 8439 §2.3.2 / §2.4.2 / §2.5.2 / §2.6.2 / §2.8.2、A.1 #1–#5、A.3 #1 与 #5–#11、A.4 #1、A.5 以及一张 OpenSSL 结果表测试；`encryption` 向量的案例逐帧经过引擎，负例全部拒绝。已知限制见 §5.1b「保护什么、不保护什么」（无前向保密、握手明文、截断不可分辨、流量特征可见）。
24. **BLE 承载（§3a）**：L2CAP 通道偶发关闭的原因未查明（一种与经典蓝牙寻呼同时，一种伴随 CoreBluetooth 错误 708）；App 自动重连。
25. BLE 上未测试：长时间运行、Wi-Fi 丢失后的会话恢复、iPad 关闭蓝牙、范围内有第二块桥、PSK 不同的桥。
26. CoreBluetooth 部分没有自动化测试（只有纯解析 / 选桥逻辑有 Linux 单元测试）；未确认的假设：关闭流后 iOS 是否立即发 L2CAP 断开、`cancelPeripheralConnection` 是否立即断开 LE 链路（其它 App / 系统也连着该外设时 iOS 会保留链路）；关闭前刚写入输出流的最后几个字节（例如最终的 ERROR 帧）可能发不出去。
27. 没有后台模式：App 退到后台后 BLE 承载随时可能停止；BLE 吞吐量很小，只够握手 + iAP2 引导用。
28. 依赖固件按实际 K-frame 计 credit（§3a 第 6 步）：否则同一 L2CAP 通道多次引导后会卡住直到 IDLE_TIMEOUT，App 换新通道，不做规避。

**界面**

29. 以下界面行为未在真机上检查：全屏中旋转（方向不锁定）、缩放窗口里的触控落点、动态字体变化、iPadOS 26 之前的回退外观、多指触控。
30. 可拖动的全屏菜单按钮（§9a 第 10 条）：iPadOS 26 上 `performPrimaryAction()` 实测弹出原生菜单、拖动正常；兜底 sheet 路径与 iOS 17.4 之前的布置未在真机上运行。
31. 统计面板在动态字体调大时的外观、iPadOS 26 窗口化时面板避开窗口控制按钮，未在真机上检查；带宽走势在大字号、矮窗口、VoiceOver 下未专门检查。
32. 竖向固定比例 9:16 / 3:4 未在真机上检查。
33. 邀请无回应提示（§9a）在控制连接到达后是否消失，未在真机上确认。
34. Setup 与 Activity 页未在真机上逐项检查。
35. 界面语言（§9c）：系统「设置」里是否出现语言项、系统改语言后是否重启 App、zh-Hant 用户的系统文字落到哪种本地化，都未在真机上确认；中文译文未在真机上逐项查看。
36. 在 iPhone 上作为接收端运行（安全区内的画面区域与 Fit to Window、窄屏下各页的布局、界面文字里写的「iPad」）从未在真机上运行。

**工具与签名**

37. **Apple-only 单元测试**（依赖 CryptoKit / Security）在 Linux 被 `#if canImport` 编译掉，目前**没有任何地方运行它们**。
38. `xtool launch` 在 iPadOS 26 上不可用（`DebugserverClient.Error.unknown`），装完需手动点开 App。
39. 免费签名的 profile 7 天过期，需要每周重新部署。
