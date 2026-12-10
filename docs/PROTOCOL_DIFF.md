# PROTOCOL_DIFF — 无线 CarPlay 协议差异分析

本文逐层对比 **TDS Car Kit 的本机（同一台 iPhone、私有 CoreAccessories 端点）iAP2 流程** 与
**PlayPort 的真实 Bluetooth Classic RFCOMM 无线 CarPlay 流程**，记录本项目 iAP2 链路层与无线引导所依据的协议事实与理由，以及仍未确认的细节（§10、§11）。
TDS 的本机流程（`SameDeviceProbe` + 私有 `DirectAccessoryTransport`）不在本项目中，这里只作对照；当前实现见 `docs/IOS_ARCHITECTURE.md`。
所有结论都附源码位置；源码里没有的写「源码中未见」，推测写「推断」，在真机上观察到的写「实测」。本文不含任何密钥 / 证书内容。

> PlayPort README 自称已在 macOS + iPhone 上验证无线引导（`PP:README.md` L334-336），TDS README 自称 iPhone→iPad 可用（`TDS:README.md` L39-48）。

## 0. 来源与引用约定

| 简写 | 上游仓库 | commit |
|---|---|---|
| `PP:` | `youcci/playport`（https://github.com/youcci/playport） | `9a0882d` |
| `PPt/` | `PP:protocol/src/main/java/com/shilapi/xcertplay/transport/` | |
| `PPi/` | `PP:protocol/src/main/java/com/shilapi/xcertplay/iap2/`（子目录 `wire/` `body/` `message/` `catalog/` `session/`） | |
| `PPa/` | `PP:protocol/src/main/java/com/shilapi/xcertplay/airplay/` | |
| `PPm/` | `PP:protocol/src/main/java/com/shilapi/xcertplay/mfi/` | |
| `PPn/` | `PP:protocol/src/main/java/com/shilapi/xcertplay/network/` | |
| `PPs/` | `PP:server/src/main/kotlin/com/playport/server/` | |
| `PPbt` | `PP:macos/bt-bridge/main.swift`（macOS IOBluetooth RFCOMM 辅助进程） | |
| `TDS:` / `TDSc/` / `TDSa/` | `thomasdye12/tds-car-kit`（https://github.com/thomasdye12/tds-car-kit） / 其 `Sources/TDSCarKitCore/` / 其 `App/` | `d383a1b` |
| `CW:` | `xmz28/CarWithin`（https://github.com/xmz28/CarWithin） | `b5d2acd` |
| `BP` / `FA` | ESP32 固件（[ESPCarKit-bridge](https://github.com/CHAOS-mnt/ESPCarKit-bridge) 仓库）的 `docs/BRIDGE_PROTOCOL.md` / `docs/FIRMWARE_ARCHITECTURE.md`（作背景） | |

`Lnn` 指行号，`Lnn-mm` 指行区间。

### 0.1 CarWithin 与 TDS 的差异（结论：与本题相关的部分基本相同）

- `CW:Sources/TDSCarKitCore/IAP2.swift`、`AccessoryMessages.swift`、`MFiSAP.swift`、`Pairing.swift`、`PairSetup.swift`、`RTSP.swift`
  与 TDS **逐字相同**（`diff -q` 无输出）。
- `CW:App/SameDeviceProbe.swift` 只改了本地化字符串和两处超时判断（注释 “Older iPhones may finish identification before announcing CarPlay availability”）；
  链路层与消息处理逻辑与 TDS 相同（同样把 `control & 0x20` 当作复位）。
- `CW:App/CarPlayMediaSession.swift` L113-117：初始 SETUP 的 `enabledFeatures` 可加 `"hevc"`；**仍不支持** stream type 130、不声明 `iAPChannel`。
- CarWithin 没有任何 Bluetooth Classic / RFCOMM 传输（与 `FA` §1 的调查结论一致）。

下文以 TDS 为准，CarWithin 只在有差异处提及。

### 0.2 一句话结论

TDS 的 iAP2 **消息层**（CSM 编解码、认证签名、MFiSAP、AirPlay 接收端）可以复用，本项目沿用；**链路层**是为无损本机端点写的
“只发不收确认”的简化实现，**不能**跑在 RFCOMM 上，本项目按 PlayPort 的行为另写了 `IAP2LinkEngine`；**识别参数和无线引导消息集**按 PlayPort 的无线配置
（Bluetooth + WirelessCarPlay 组件、0x5702/0x5703、0x4E0D/0x4E0E）实现（`WirelessMessages`、`WirelessCarPlaySession`）。PlayPort 的 AirPlay 内 iAP2 隧道没有实现（§5.6）。

---

## 1. iAP2 传输层

### 1.1 对比

TDS 的传输是私有 `ACCTransportClient` 在 iPhone 本机发布的 transportType 2 端点（调用方注释 “transport type 2 for a Wi-Fi accessory connection”，
`TDSa/SameDeviceProbe.swift` L32-33；`TDSa/DirectAccessoryTransport.m` L38-73），没有蓝牙、没有连接事件，本项目不包含。下表对比 PlayPort 与 ESP32 Bridge。

| 项 | PlayPort（真实 RFCOMM） | ESP32 Bridge（`BP`） |
|---|---|---|
| 建立方式 | Mac 作为 RFCOMM **客户端**：在已配对 iPhone 上做 SDP 查询 UUID `00000000-deca-fade-deca-deafdecacafe`，取 RFCOMM channel，`openRFCOMMChannelAsync`（`PPbt` L18、`Bridge.start` L84-111） | `RFCOMM_CONNECT(mode=1, uuid)` 做同样的 SDP 查询后主动连出（`BP` §5.3、§11.5 的示例正是该 UUID）；也支持对端连入（`direction=0`） |
| 谁发起 RFCOMM | **配件发起**（`PPbt` L103）。手机主动连入配件的路径：源码中未见 | 两种都支持 |
| 配件侧 SDP record / CoD / EIR / 设备名 | **不发布任何 SDP record，不设置 CoD / EIR / 名称**，使用 macOS 默认值（`PPbt` 全文无相关 API；`FA` §1 同结论） | 见 `FA` §9 |
| 配对 | 配件侧发起：inquiry（`Scanner` L172-206）→ `IOBluetoothDevicePair`，数值比较由配件**自动确认**（`Pairer.devicePairingUserConfirmationRequest` L293-298），要求 iPhone 停留在“设置 > 蓝牙”页面（L166-170、`PP:README.md` L139-141） | `SET_PAIRING_MODE` / `PAIRING_CONFIRM_REQUEST` / `PAIRING_REPLY`；`RFCOMM_CONNECT` 视为对目标地址的配对授权（`BP` §5.3、§5.6） |
| 找到手机地址 | `--bt-address` 或 `bt-bridge --list` 中名称含 “iphone” 的第一条（`PPs/WirelessBootstrap.kt` `findPairedIphone` L153-162） | `LIST_BONDS` 只有地址、无名称（`BP` §5.9）；`INQUIRY_START` 扫描（`BP` §5.11，名称由 §6.9 补报） |
| 发送接口 | `BlockingDuplexByteStream.send`（`PPt/BlockingDuplexByteStream.kt` L12-17）；实现为写 bt-bridge 的 stdin（`PPs/ProcessByteStream.kt` L63-68），bt-bridge 再 `writeSync` 到 RFCOMM（`PPbt` L113-128，写失败只打日志） | `DATA` 帧（≤4096 B，加密会话 ≤4080 B，Host 自行切分，`BP` §4.6、§8.1） |
| 接收接口 | `recv(maxBytes, timeout)`：超时返回 `null`，EOF 返回空数组（`BlockingDuplexByteStream.kt` L8-9；`ProcessByteStream.recv` L70-84） | `DATA`（Bridge→Host ≤1024 B/帧，边界无意义，`BP` §8.1） |
| 连接状态 / 生命周期 | 无显式事件；RFCOMM 关闭 → bt-bridge `exit(0)`（`PPbt` L143-146）→ stdout EOF → `recv` 返回空 → 链路 `feedEof()` → Dead（`PPt/Iap2LinkChannel.kt` L158-164） | `RFCOMM_OPENED` / `RFCOMM_CLOSED(reason)` / `ACL_*`，Session ID 防串话（`BP` §6.6-6.8、§8.2） |
| 对端设备信息 | 只有 iPhone 地址（配置或已配对列表）和本机适配器地址（`bt-bridge --print-address`，`PPs/WirelessBootstrap.kt` L67、`BluetoothBridge.localAddress` L146-151） | `RFCOMM_OPENED.addr/channel/mtu`、`BRIDGE_READY.local_addr` |
| 包边界 | 明确“任意切分 / 合并”（`BlockingDuplexByteStream.kt` L9）；链路引擎按 `FF 5A` + 长度重组（`PPt/Iap2LinkEngine.kt` `parseAvailable` L256-304） | 字节流切片，不插入不丢弃（`BP` §8.1、§12） |

### 1.2 谁先说话（`FF 55 02 00 EE 10`）

| | TDS | PlayPort 无线 RFCOMM | PlayPort AirPlay 隧道 |
|---|---|---|---|
| 第一个字节 | 配件 → iOS 发检测序列（`SameDeviceProbe.swift` L35） | 配件 → iPhone 发检测序列，`start()` 时立即写出（`Iap2LinkEngine.start` L167-173） | 配件 → iPhone，立即写出 |
| 重发 | 不重发 | DETECTING 状态下每 **1000 ms** 重发（`advanceTime` L208-215，`MARKER_RESEND_MILLIS` L648） | 同左，但随即进入协商 |
| 等待对端检测序列 | 不等。对端回的检测序列只打日志（`SameDeviceProbe.swift` L85） | **必须**先收到对端 6 字节检测序列；DETECTING 中收到的头 6 字节不是检测序列则链路 die（`parseAvailable` L258-266） | 不等（`initiateNegotiation=true`，`Iap2LinkChannel.kt` L369-371） |
| 何时发 SYN | 固定延迟 **100 ms** 后发一次（`SameDeviceProbe.swift` L36-43） | 收到对端检测序列后立即发，之后每 **500 ms** 重发直到收到 ACK（`enterNegotiating` L306-313、`advanceTime` L217-225） | 检测序列后立即发 SYN（`start` L172） |

注意：`Iap2LinkChannel.openWireless` 的注释说 “lets the phone initiate synchronization”（`PPt/Iap2LinkChannel.kt` L357-360），
但代码实际是“等手机回检测序列后由配件发 SYN”（`Iap2LinkEngine` L167-173、L258-266、L306-313）；手机是否同时也发 SYN 由
`handleSynchronization` 处理（L344-351）。**以代码为准**。本项目按 PlayPort 无线列实现（`IAP2LinkEngine`，`docs/IOS_ARCHITECTURE.md` §5.4）。

### 1.3 本项目的做法

1. 链路只在 RFCOMM 会话打开后启动：`ESP32Transport` 在 `RFCOMM_OPENED` 后发 `.sessionOpened`，`WirelessCarPlaySession` 为每个会话起一条新链路；
   `RFCOMM_CLOSED` 或桥链路（Bluetooth LE）断开 → `.sessionClosed`，当前链路结束（`docs/IOS_ARCHITECTURE.md` §4 第 6 步、§6）。
2. RFCOMM 由 iPad 经 `RFCOMM_CONNECT(mode=1, uuid=00000000-DECA-FADE-DECA-DEAFDECACAFE)` 主动发起（`RfcommAutoConnectPolicy`，与 PlayPort 一致）；
   不依赖手机连入（无源码依据）。
3. 识别消息里的蓝牙地址取 ESP32 的 BD_ADDR（见 §3），来自 `BRIDGE_READY` / `BT_STATE` 的 `local_addr`（`BP` §6.2、§7），经 `.sessionOpened` 的 peer 传给会话。

---

## 2. iAP2 链路层

### 2.1 帧格式（两者一致）

`FF 5A | u16 length | control | seq | ack | sessionID | headerChecksum | payload | payloadChecksum`，
checksum 为补码和（`TDSc/IAP2.swift` `encoded()` L16-26；`PPt/Iap2LinkEngine.kt` `writePacket` L501-522、`checksum` L669-670）。
TDS 解析器拒绝 `length == 10`（L48），PlayPort 对 `length < 9` 的头直接丢弃（L293）。

控制位（PlayPort 常量，`Iap2LinkEngine.kt` L643-646）：`SYN 0x80`、`ACK 0x40`、`EAK 0x20`、`RST 0x10`。
**SLP（睡眠）：两个项目源码中均未见。**

### 2.2 SYN 负载（链路参数）逐字节

格式：`version(1) maxOutstanding(1) maxPacketLength(2) retransmitTimeout_ms(2) cumulativeAckTimeout_ms(2) maxRetransmissions(1) maxCumulativeAcks(1) {sessionID, sessionType, sessionVersion}*`
（`Iap2LinkEngine.SynchronizationPayload.encode/decode` L65-102）。

| 偏移 | 字段 | TDS（`SameDeviceProbe.swift` L39-40） | PlayPort 无线 RFCOMM（`WIRELESS_LINK_CONFIG`） | PlayPort AirPlay 隧道 / 有线（`WIRED_LINK_CONFIG`） |
|---:|---|---|---|---|
| 0 | version | `01` | `01`（`SYNCHRONIZATION_VERSION` L640） | `01` |
| 1 | maxOutstandingPackets | `05` | `04`（`Iap2LinkChannel.kt` L347-350） | `04`（L342-346） |
| 2-3 | maxPacketLength | `08 00` = 2048 | `FF FF` = 65535（`localSynchronization` L571） | 65535 |
| 4-5 | retransmitTimeout | `07 D0` = 2000 ms | `0F A0` = 4000 ms（`DEFAULT_RETRANSMISSION_TIMEOUT_MILLIS` L650） | `00 00`（zeroAcknowledgements） |
| 6-7 | cumulativeAckTimeout | `00 FA` = 250 ms | `01 F4` = 500 ms（`Iap2LinkConfig.acknowledgementTimeoutMillis` 默认 L692） | `00 00` |
| 8 | maxRetransmissions | `03` | `04`（L651） | `00` |
| 9 | maxCumulativeAcks | `03` | `03`（L652） | `00` |
| 10.. | session 描述符 | `(01,00,01)`：id 1 / 控制 / v1 | `(0A,00,02)` 控制 v2、`(0B,02,01)` EA、`(0C,01,02)` 文件传输（L576-580；id 常量 L628-630；控制会话版本 2 来自 L349） | 同无线 |

会话类型取值依据 PlayPort：控制=0、文件传输=1、External Accessory=2（`localSynchronization` L577-579 与常量名的对应关系）。
本项目的默认链路参数取 PlayPort 无线列（`IAP2LinkConfiguration`，`docs/IOS_ARCHITECTURE.md` §8 的 `link.*`），被手机接受（实测，§10 第 3 项）。

按源码常量推算的完整 SYN 帧（**推算**，用作 `IAP2LinkEngineTests` 的测试向量）：

```text
TDS       : FF 5A 00 17 80 10 00 00 00 | 01 05 08 00 07 D0 00 FA 03 03 01 00 01 | 19
PlayPort  : FF 5A 00 1D 80 63 00 00 A7 | 01 04 FF FF 0F A0 01 F4 04 03 0A 00 02 0B 02 01 0C 01 02 | 29
            （PlayPort 初始序号 99 = 0x63，INITIAL_SEQUENCE L647；SYN 的 ack 字节 = lastReceivedInOrder = 0）
```

### 2.3 行为对比

| 机制 | TDS（`SameDeviceProbe`） | PlayPort（`Iap2LinkEngine` + `Iap2LinkChannel`） | 差异 / 影响 |
|---|---|---|---|
| 状态机 | 布尔量 `linked` / `authenticated` / `identified`（L9-11） | `IDLE → DETECTING → NEGOTIATING → NORMAL → DEAD`（L21-27） | TDS 无显式链路状态 |
| 收到对端 SYN | 只要 `control & 0x80` 就取 `payload[10]` 作为会话 ID、置 `linked`、回 ACK（L89-94）；不校验也不采纳其它参数 | NEGOTIATING 时保存为 `peerSynchronization`、回 ACK（L344-351）；之后所有定时器、窗口、分片都用**对端**参数（L369、L378、L402、L440、L459、L475） | TDS 忽略手机协商出的窗口 / 超时 / 包长 |
| 进入正常态 | 收到 SYN 即视为连上 | 收到 ACK 且已收到对端 SYN、对端 maxLength 可用，才进入 NORMAL 并 `writable`（L353-362）；只收到 ACK 没收到对端 SYN → die（L355-357） | |
| 初始序号 | 0x10，首个数据包 0x11（L12、L75） | 99，首个数据包 100（L125、L456） | 取值无协议意义（推断） |
| 数据包 control | `0x40`（数据带 ACK，L76-77） | `0x40`（`sendData` L497-499） | 一致：数据包捎带 ACK |
| ack 字节 | 最近收到的任意包的 seq（L87，含乱序/重复包） | `lastReceivedInOrder`（L512） | TDS 可能确认未按序收到的包 |
| 发送窗口 / 排队 | 无；`send` 直接写出（L74-79） | 未确认数 > 对端 maxOutstanding 时排队，收到 ACK 后放行（`sendPacket` L444-455、`handleAcknowledgement` L378-382），队列上限 64（L695） | **TDS 缺失** |
| 重传 | 无；不跟踪对端对自己的 ACK | 每包记 deadline = now + 对端 retransmitTimeout；超时重传最早到期的包，次数达对端 maxRetransmissions → die（`retransmitDuePacket` L471-483、`sendPacket` L459-468） | **TDS 缺失**——RFCOMM 上任何一次手机侧丢弃 / 超时都会导致手机重传或拆链 |
| 确认策略 | 每收到一个数据包立刻发一个独立 ACK（L96） | 延迟确认：对端 ackTimeout 到期发累积 ACK（L440、L227-233）；未确认收包数达到 `max(1, 对端 maxOutstanding − maxOutgoingDelta)` 时立即 ACK（L434-438）；累计收到的带 ACK 位包数达对端 maxCumulativeAcks 时发 ACK（L335-341）；发数据时捎带（L460-462） | TDS 简单但合法；可能让手机侧收到过多 ACK（推断，影响未知） |
| 重复包 | 只过滤与上一个完全相同 seq 的包（L97-98） | 距离 0 或超窗 → 重发 ACK 并丢弃（L401-405）；已在乱序缓冲中的丢弃（L406） | |
| 乱序 / EAK | 不处理 | 乱序包缓存（上限 64，L407-411）；缺口 ≥ 对端 maxOutstanding 时发 EAK（payload = 缺失 seq 列表，L412-423、L493-495）；收到 EAK 重传所列包（L385-398） | **TDS 缺失** |
| RST | 把 **`0x20`** 当作“iOS 重置链路”并结束会话（L88）——按 PlayPort 常量 0x20 是 **EAK**；`0x10` 被忽略 | 收到 `0x10` → die（L316-319）；从不主动发 RST | **TDS 位定义与 PlayPort 冲突**；本项目以 PlayPort 为准 |
| 失步 / 校验错 | 任何 sync / 长度 / 校验错误都抛异常并结束会话（`IAP2.swift` L42、L45、L48-49、L52-54） | 丢字节直到 `FF 5A` 重新同步（L285-289）；头校验错丢弃该头（L293、L655-657）；负载校验错静默丢包，靠对端重传（L275-281） | TDS 对噪声零容忍 |
| 检测序列处理 | 任何时刻遇到 `FF 55` 前缀都当检测序列（L40-44） | 仅 DETECTING 状态处理 | |
| 会话 ID | 用对端 SYN 第一个描述符的 id（L91）；只处理该会话，**其它会话的数据不 ACK 直接丢**（L95） | 固定用 10 发送（`sendControl` L253）；所有会话的数据都参与序号 / ACK，只把会话 10 的交给上层（L430） | TDS 若收到非控制会话数据会让手机重传（推断） |
| 控制消息分片 | 不分片：一条 CSM 一个包（L74-77）；接收侧按 CSM 长度跨包重组（L99-109） | 发送按对端 `maxLength − 10` 切片（`Iap2CsmChannel.send` L62-86、`Iap2LinkChannel` L205、`Iap2CsmFramer.splitForLink` L144-153）；接收按 `40 40` 重组并在失步时逐字节重找（`Iap2CsmFramer.drain` L35-52） | **TDS 缺失发送分片** |
| 包长上限 | 编码允许到 65535（`IAP2.swift` L18），不看对端 maxLength | 发送前校验对端 maxLength（`sendControl` L248-252） | |
| 链路建立超时 | 20 s 内未完成 0x4301 请求就结束（L44-47） | 引擎本身无总超时；由上层 `identify()` 超时约束（`Iap2IdentificationClient.identify` L129-136） | |
| 链路死亡后 | `finish()` → 整个接收端 `stop()`（`TDSa/ReceiverViewController.swift` L413-416） | 通道关闭 → 控制循环返回 `CHANNEL_CLOSED`，由监督线程按需重新邀请（§5.6） | **TDS 把 iAP2 生命周期与 AirPlay 生命周期绑死** |
| 零确认模式 | 无 | 隧道 / 有线：本端 SYN 全零定时参数；若对端 maxRetransmissions=0 则不跟踪未确认包（L463-468），对端 maxCumulativeAcks=0 则不发延迟 ACK（L433） | 只用于 AirPlay 隧道 |

### 2.4 结论

TDS 的链路层依赖“本机端点无损、按序、及时”的前提。RFCOMM 经过 ESP32 再经 Bridge 承载（Bluetooth LE L2CAP）后，时延与抖动都远大于本机端点（`FA` §7 提到共存下 Wi-Fi 时延上升），
所以需要上表 PlayPort 列的全部机制：检测序列握手与重发、SYN 重发、对端参数采纳、发送窗口、重传定时器、延迟 / 累积 ACK、EAK、RST、失步恢复、CSM 分片、
所有会话的 ACK。本项目的 `IAP2LinkEngine`（sans-IO，注入时钟，Linux 可测）按 PlayPort 的行为用 Swift 重写了这些机制（`docs/IOS_ARCHITECTURE.md` §5.4）；
与 PlayPort 的有意偏离（发送窗口、超前 ACK、重复 SYN、接收窗口上限 127、坏头只丢 1 字节、重传超时下限 100 ms 等）在 `IAP2LinkEngine.swift` 文件头逐条列出；检测序列不符、早到 ACK 另有可调策略（`IOS_ARCHITECTURE.md` §8）。

---

## 3. 配件识别（0x1D00–0x1D03）

### 3.1 流程

| | TDS | PlayPort |
|---|---|---|
| 触发 | 收到 0x1D00 即发 0x1D01（`SameDeviceProbe.handle` L125） | `Iap2IdentificationClient.identify`：等链路就绪，收 0x1D00 → 发 0x1D01，收 0x1D02 返回、0x1D03 抛 `Rejected`（列出被拒参数 ID），**收到其它任何消息抛 `UnexpectedMessage`**（`PPt/Iap2IdentificationClient.kt` L129-151） |
| 与认证的先后 | 事件驱动，不强制顺序；只在 0x4300 时要求两者都已完成（L131） | 代码顺序固定为**先识别、后认证**（`Iap2WirelessControlClient.run` L50、L54）。由于 `identify()` 遇到 0xAA00 会抛异常，这隐含“无线时手机先发 0x1D00”——这是 PlayPort 代码隐含的假设，**未见抓包证据** |
| 0x1D03 处理 | 记录被拒参数后结束（L127-129） | 抛 `Rejected`，注释称“最小配置没有可删减的可选组件”（L108-113） |
| 0x1D05 / 0x1D06 | 源码中未见使用 | 仅在目录中登记（`PPi/catalog/Iap2Endpoint.kt` L162-173），未使用 |

实测手机先发 0x1D00，识别完成后才开始认证（§10 第 2 项）。本项目按事件处理、不预设顺序（`WirelessCarPlaySession.handleMessage`，`docs/IOS_ARCHITECTURE.md` §4、§5.6）。

### 3.2 0x1D01 参数逐项（★ = 与物理蓝牙设备相关；◆ = 与网络接口相关；● = 与接收端身份相关）

参数编码：字符串以 NUL 结尾（`TDSc/AccessoryMessages.swift` L18-20；`PPi/wire/Iap2WireCodec.kt` L67-70），u16 列表为大端（`Iap2WireCodec.u16List` L78-87）。
PlayPort 字段名取自其目录 `Iap2Endpoint.kt` L76-149。

| ID | 字段 | TDS（`TDSc/AccessoryMessages.swift` `identification` L24-39） | PlayPort 无线（`Iap2IdentificationClient.identificationInformation` L164-260，取值来自 `PPs/WirelessBootstrap.kt` L74-82） |
|---:|---|---|---|
| 0 | name ● | `configuration.name`（默认 “TDS Car Kit”，`ReceiverConfiguration.swift` L5） | `config.deviceName`（默认 “PlayPort”，`ServerConfig.kt` L9）——同时是 mDNS 实例名 |
| 1 | modelIdentifier | `"CP-Receiver-1"` | `config.model`（默认 “playport”） |
| 2 | manufacturer | `"OEM"` | `config.manufacturer`（默认 “playport”） |
| 3 | serialNumber ● | `"SN000001"` | `"CARPLAYWEB-" + deviceId 去冒号`（WirelessBootstrap L78）——由 AirPlay 公钥派生（§5.7） |
| 4 | firmwareVersion | `"1.0.0"` | `"1.0.0"` |
| 5 | hardwareVersion | `"1.0.0"` | `"1.0"` |
| 6 | MessagesSentByAccessory | **只有 `0x4301`**（L29） | `AA01 AA03 5000 5002 5200 5203 AE00 AE02 4157 4159 4154 4156 4301` + `5703`（无线时去掉 `AE03`）（L190-198、L269-284） |
| 7 | MessagesReceivedFromDevice | **只有 `0x4300`**（L29） | `AA00 AA02 AA04 AA05 EA00 EA01 5001 5201 5202 AE01 4158 4155 4300` + `4E0D 4E0E 5702`（L199-206、L285-299、L307） |
| 8 | powerProvidingCapability | u8 `0` | u8 `0`（无线；有线为 2，L207） |
| 9 | maximumCurrentDrawnFromDevice | u16 `0` | u16 `20`（L208） |
| 10 | externalAccessoryProtocols（组） | 无 | `{0: u8 1, 1: "com.shilapi.xcertplay", 2: u8 0}`（L209-213；注释称刻意不声明 CarPlay EA 标志，L48） |
| 12 | currentLanguage | `"en"` | `"en"` |
| 13 | supportedLanguages | `"en"` | `["en"]`（编码与 TDS 相同） |
| 16 | USBHostTransport（组） | **有**：`{0: u16 1, 1: "USBHost", 2: void, 3: u8 1, 4: void}`（L32-33） | 无线时**不发**（测试 `Iap2WirelessControlClientTest` L55 断言不存在）；有线为 `{0: u16 0, 1: "USBHostTransport", 2: void, 3: u8 接口号, 4: void}`（L216-223） |
| 17 | BluetoothTransport（组）★ | `{0: u16 2, 1: "Bluetooth", 2: void(isSupported), 3: 6 字节 MAC}`（L34-35）；**MAC = `ReceiverConfiguration.deviceID`，随机生成的持久 ID，不是任何真实蓝牙地址**（`ReceiverConfiguration.swift` L61-69）；无 4、5 | `{0: u16 0, 1: "blue", 2: void, 3: 6 字节 MAC, 4: "blue"(transportName), 5: void(isAvailable)}`（L225-232）；**MAC = 本机蓝牙适配器真实地址**（`bt-bridge --print-address`，取不到时退回 `server.deviceId`，WirelessBootstrap L67） |
| 24 | WirelessCarPlayTransport（组）◆ | `{0: u16 3, 1: "WiFiCarPlay", 2: void, 4: void}`（L36-37）；**参数 1 填的是字面量 “WiFiCarPlay”**，没有 3、5 | `{0: u16 1, 1: SSID, 2: void(isSupported), 3: u16 1(transportIdentifier), 4: void(isAvailable), 5: void(isEnabled)}`（L233-240）；**参数 1 是 Wi-Fi SSID**（目录 L124-134 定义为 `SSID`） |
| 30 | RouteGuidanceDisplayComponent（组） | 无 | `{0: u16 42, 1: "RouteGuidance", 2: u16 64, 4: u16 64, 6: u16 8}`（L251-258） |
| 20/21/22 | Vehicle* / Location（组） | 无 | 仅在开启车辆状态 / 定位时发送（L242-250）；WirelessBootstrap 未开启 |

要点：

- **组件 ID 取值不同**：TDS 用 1/2/3；PlayPort 用 BT=0、WirelessCarPlay=1，且 `transportIdentifier=1`。组 24 参数 3 的语义（指向哪个组件）源码中未见说明。
- **TDS 的 MessagesSent / Received 不包含 AA01/AA03/AA00…**，但它照样收发这些消息（L118-124）。手机是否校验“已声明”：源码中未见。
- **识别时就需要 SSID**（PlayPort 组 24 参数 1），所以 Wi-Fi 配置必须在 RFCOMM 建立前确定。
- ★ 字段：组 17 参数 3。两种做法各有源码先例（PlayPort 用真实适配器地址；TDS 用与 receiver 相同的 deviceID）。本项目默认取 **ESP32 的 BD_ADDR**
  （`bluetoothAddressPolicy = .adapterLocalAddress`），被手机接受（实测，§11 H1）。

本项目默认发 PlayPort 列（`WirelessMessages.identificationInformation`，`identification.profile = .playPortWireless`），被手机接受（实测，§10 第 4 项）；
与 PlayPort 不同的取值（名称、型号、厂商、序列号）和可切换为 TDS 式识别的旋钮见 `docs/IOS_ARCHITECTURE.md` §8。

---

## 4. 认证（0xAA00–0xAA05）与 RTSP `/auth-setup`

### 4.1 iAP2 认证

| | TDS（`SameDeviceProbe.handle` L118-124） | PlayPort（`PPm/Iap2MfiAuthenticationClient.kt` `run` L19-70） |
|---|---|---|
| 0xAA00 → 0xAA01 | `{0: identity.certificateChain}` | `{0: certificate}`（`Iap2AuthenticationMessages.accessoryCertificate` `PPi/message/Iap2Messages.kt` L209-212）；BAA 类型另有三字段布局（L218-233） |
| 0xAA02 → 0xAA03 | 取参数 0 的挑战，`identity.sign` 后 `{0: signature}` | 取参数 0（长度 1..128，L51-54、L110），`signChallenge` 后 `{0: signature}`（L235-238） |
| 0xAA04 | 结束会话 | 抛 `Iap2MfiAuthenticationException` |
| 0xAA05 | `authenticated = true` | 返回，进入订阅 |
| 其它消息 | 事件驱动，均可处理 | 抛 “Unexpected iAP2 MFi message”（L65-67） |
| 0xAA06 / 0xAA10-15（设备认证） | 源码中未见 | 仅目录登记（`Iap2Endpoint.kt` L214-256），未使用 |
| 超时 | 并入 20 s 总超时 | 默认 30 s（L112）；无线引导时由上层 NO_TIMEOUT 换算为最多 5 min |

### 4.2 证书格式与签名

| | TDS | PlayPort |
|---|---|---|
| 证书文件 | `certificate.p7b`（整体作为 AA01 / MFiSAP 中的证书，≤65536 B）+ `leaf.cer`（DER，仅用于取公钥自检）（`TDSc/AccessoryIdentity.swift` L11-15；`TDSa/ReceiverViewController.swift` L628-630） | `certificate.p7b`（要求解析出**恰好一张** X.509 证书，P-256；原样作为 AA01 发送）（`PPm/LocalMfiAuthenticationClient.kt` L56-65、L25-30） |
| 私钥 | `private.x963`：97 字节 X9.63 表示，`SecKeyCreateWithData`（L12、L18-26） | `identity.pk8`：PKCS#8 EC（L50-55） |
| 签名 | `SecKeyCreateSignature(.ecdsaSignatureRFC4754)`，输入必须 32 字节（L34-42） | `NONEwithECDSA` 对 32 字节摘要直接签名，DER 转 64 字节 `r‖s`（L32-41、`derToRaw` L90-103） |
| 自检 | 固定 32 字节挑战签名后用证书公钥验签（L28-32） | 随机 32 字节挑战签名 / 验签（L66-74） |
| 协议主版本 | 隐含 v3（错误信息 “MFi v3 challenge must be 32 bytes”，L35） | `protocolMajor() == 3`，服务器启动时检查（`PPs/MfiIdentity.kt` L28） |

两者都输出 64 字节 `r‖s`、都不再对 32 字节输入做哈希。`.ecdsaSignatureRFC4754` 把输入当作摘要是 Apple Security 框架的定义（非本仓库源码，**推断**两者等价）。

### 4.3 RTSP `/auth-setup`（MFiSAP）

TDS `MFiSAP.respond`（`TDSc/MFiSAP.swift` L11-28）与 PlayPort `MfiSapAuthSetup.handle` 的 MFI 分支（`PPa/MfiSapAuthSetup.kt` L25-50、`buildMfiResponse` L69-81）结构一致：
请求 `01 || 32 字节 X25519 公钥` → 临时 X25519 → `AES-KEY` / `AES-IV` = SHA-1 前缀派生 → 对 `SHA-256(本端公钥‖对端公钥)` 签名 → AES-128-CTR 加密 →
响应 `公钥(32) ‖ u32 证书长 ‖ 证书 ‖ u32 签名长 ‖ 加密签名`。差异：PlayPort 另支持 v2（SHA-1 摘要，L39-41）和 BAA（L52-65）；TDS 只实现 v3/MFI。
TDS 文件头声明改编自 PlayPort（`MFiSAP.swift` L1-3）。

### 4.4 可复用性与凭据提供

- TDS 的 `AccessoryIdentity.sign`、`MFiSAP.respond` 本项目原样沿用（依赖 Security / CryptoKit / CommonCrypto 的 C AES-CTR，只能在 Apple 平台编译）。
- PlayPort 把认证逻辑与凭据提供分开：接口 `MfiAuthenticator`（`readCertificate` / `signChallenge` / `protocolMajor` / `certificateType`，`PPm/MfiAuthenticator.kt` L19-37），
  实现有本地文件 `LocalMfiAuthenticationClient` 与远程 HTTP 服务 `RemoteMfiAuthenticationClient`（`PPm/RemoteMfiAuthenticationClient.kt` L14-20），由 `PPs/MfiIdentity.load` L15-30 选择；
  **同一个 authenticator 同时用于 iAP2 认证和 RTSP `/auth-setup`**（`PPs/CarPlayServer.kt` L55、L169；`WirelessBootstrap.kt` L99；`PPa/AirPlaySession.kt` L371-375）。
- 本项目采用同样的分层（`AccessoryAuthenticator` + 包装 `AccessoryIdentity` 的 `AccessoryIdentityAuthenticator`，同一份身份文件用于 iAP2 与 `/auth-setup`），
  见 `docs/IOS_ARCHITECTURE.md` §7。文件格式是 TDS 的 `certificate.p7b` + `leaf.cer` + `private.x963`；PlayPort 格式（`identity.pk8` + `certificate.p7b`）需要离线转换。

---

## 5. 无线引导

### 5.1 iAP2 消息全集（仅列源码中实际出现的）

| ID | 名称（PlayPort 目录） | 方向 | TDS | PlayPort | 参数布局（PlayPort 目录 / 编码器） |
|---|---|---|---|---|---|
| 0x4300 | CarPlayAvailability | P→A | 处理：要求已认证+已识别，逐组记录参数 0，然后发 0x4301（`SameDeviceProbe` L130-153） | 每收到一次就发一次 0x4301（`Iap2WirelessControlClient` L168-174），不解析内容 | 组 0 wired `{0 u8 available, 1 str usbIdentifier}`、组 1 wireless `{0 u8 available, 1 str bluetoothIdentifier}`、组 2 themeAssets `{0 u8}`（`Iap2Endpoint.kt` L258-289；解码器 `Iap2CarPlayMessages.availability` `Iap2Messages.kt` L102-131，未被引导流程调用） |
| 0x4301 | CarPlayStartSession | A→P | 见 §5.2 | 见 §5.2 | |
| 0x5700 | RequestWiFiInformation | A→P | 源码中未见 | 仅目录登记（L347-352），未发送 | 无参数 |
| 0x5701 | WiFiInformation | P→A | 源码中未见 | 有解码器（`Iap2WirelessMessages.wifiInformation` L169-182），引导流程未用 | `{0 u8 status, 1 u8 securityType, 2 str SSID, 3 str passphrase}` |
| 0x5702 | RequestAccessoryWiFiConfigurationInformation | P→A | 源码中未见（未声明，不处理） | 收到即回 0x5703；“传输通知”前最多 5 次、后最多 2 次（L131-166、L287-288） | 无参数 |
| 0x5703 | AccessoryWiFiConfigurationInformation | A→P | 源码中未见 | 见上；另在收到 0x4E0E 时主动重发（L182-212） | `{0 bytes BSSID(可选，PlayPort 不发), 1 str SSID, 2 str passphrase, 3 u8 securityType, 4 u8 channel}`（`Iap2WirelessMessages.accessoryWiFiConfiguration` L155-167；测试向量 `Iap2WirelessControlClientTest` L16-23） |
| 0x4E0D | WirelessCarPlayUpdate | P→A | 源码中未见 | 读 `{0 u8 availability}`（0/1），只记录 `wirelessCarPlayAvailableSeen`（L176-180；`Iap2Messages.kt` L184-193） | |
| 0x4E0E | DeviceTransportIdentifierNotification | P→A | 源码中未见 | 读 `{0 str bluetoothMAC, 1 str usbTransportIdentifier}`（手机自己的标识），然后重发 0x5703（L182-212；`Iap2Messages.kt` L195-204） | |
| 0x4E01 / 0x4E03-05 | BluetoothComponentInfo / Bluetooth connection updates | — | 源码中未见 | **仅目录登记**（`Iap2Endpoint.kt` L655-678），从未发送或处理 | 无 schema |
| 0x5000/0x5200/0xAE00/0x4157/0x4154 | 各类 Start*Updates | A→P | 源码中未见 | 认证成功后依次发送（`Iap2WirelessControlClient` L58-60；内容 `Iap2ControlMessages.subscriptions` `Iap2Messages.kt` L278-310） | NowPlaying `{组0: void 1,4,6,12,26; 组1: void 0,1,7}`；RouteGuidance `{0 u16 42, void 1, void 2}`；Power `{void 4,5,6}`；Communications `{void 0,4,5}`；CallState `{void 0,1,2,3,4,11}` |
| 0xFFFA-0xFFFC、0xA100-0xA102 | Location / VehicleStatus | — | 源码中未见 | 实现了，但 WirelessBootstrap 未启用 | — |

PlayPort 控制循环中，不认识的消息只记日志并转给 `onIncoming`（L235-239），不回复。
本项目按 PlayPort 列处理（0x5702→0x5703 前 5 / 后 2 次、0x4300→0x4301 每次都回、0x4E0D 记录、0x4E0E 记录后重发 0x5703、认证后发五条订阅，
不认识的消息计数、不回复），见 `docs/IOS_ARCHITECTURE.md` §4 第 9–12 步。

### 5.2 0x4301 CarPlayStartSession 参数对比

| ID | 字段（PlayPort 目录 `Iap2Endpoint.kt` L290-333） | TDS（`TDSc/AccessoryMessages.swift` `startSession` L40-52） | PlayPort（`Iap2CarPlayMessages.startSession` `Iap2Messages.kt` L55-100，取值 `WirelessBootstrap.kt` L83-93） |
|---:|---|---|---|
| 0 | wired（组）`{0 str wiredIP(可重复), 1 u32 reserved}` | **发送**：`{0: 接收端 IPv4 字符串}` | 无线时**不发**（仅当有 wired 地址时才发，L72-77） |
| 1 | wireless（组）`{0 SSID, 1 passphrase, 2 u8 channel, 3 str wirelessIP(可重复), 4 u8 securityType}` | 有 Wi-Fi 时发：SSID、密码、channel（1..196，默认 36）、**同一个 IPv4**、security = 密码为空 ? 0 : 2（L44-49；`WiFi` 校验 L9-16） | SSID、passphrase、channel（0..255，默认 0=未知）、`server.bindAddress`（列表）、security（默认 2=WPA/WPA2）；`Iap2WirelessSessionParameters` 要求 passphrase **非空**（L36），开放网络时会构造失败 |
| 2 | airPlayPort（u32） | 接收端端口（L42、L50） | `config.airPlayPort`（默认 7000） |
| 3 | deviceIdentifier ● | `configuration.deviceID` | `server.deviceId`（`02:` + SHA-256(AirPlay 公钥) 前 5 字节，`AirPlayIdentityStore.deviceId` L65-70） |
| 4 | publicKey ● | **空字符串 `""`** | AirPlay Ed25519 公钥 hex（`server.identity.publicKeyHex`；与 mDNS TXT `pk` 相同）；编码器要求非空（L68） |
| 5 | sourceVersion | `"509.11"` | `config.sourceVersion` = `"366.0"`（`ServerConfig.kt` L12） |
| 6 | SDKVersion | 无 | 无（编码器支持，引导未用） |
| 7 | clusterAsset（组） | 无 | 无 |
| 8 | mutualAuth（u8） | 无 | 无 |

PlayPort 测试向量（`Iap2WirelessControlClientTest.kt` L26-35）确认了无线 0x4301 的字节布局（组 1 → 2 → 3 → 4 → 5）。
TDS 在 `startSession` 注释中称参数 2 来自 `sendCarPlayStartSessionManual` 的 `appendU32TLV`（L41），出处源码中未见。

本项目默认按 PlayPort 布局编码（`WirelessMessages.carPlayStartSession`，`startSessionEncoding = .playPort`）：组 1（信道 0；密码为空时安全类型 0，
PlayPort 不允许）、端口、iPad 的 deviceID、AirPlay 公钥、sourceVersion `509.11`（与 TXT `srcvers` 相同）。这组取值被手机接受（实测，§10 第 6 项）。

### 5.3 Wi-Fi 参数如何到达手机

| | TDS | PlayPort |
|---|---|---|
| 载体 | **只有** 0x4301 组 1 | **两处**：0x5703（应手机 0x5702 请求，及 0x4E0E 之后）和 0x4301 组 1；另外识别组 24 参数 1 带 SSID |
| SSID 来源 | 用户输入或 `NEHotspotNetwork.fetchCurrent`（`TDSa/ReceiverViewController.swift` L577-606） | `--wifi-ssid` 或读取 Mac 当前 Wi-Fi（`PPs/WifiInfo.kt` `detect` L11-16、`currentSsid` L18-51） |
| 密码 | 用户输入，存 Keychain（`TDSa/AirPlayCredentials.swift` `WiFiCredentials` L6-39） | `--wifi-passphrase`；未配置时警告“手机必须已认识该网络”（`WirelessBootstrap.kt` L50-52） |
| 安全类型 | 0 或 2 | 枚举 `NONE 0 / WEP 1 / WPA_WPA2 2 / WPA3_TRANSITION 3 / WPA3_ONLY 4`（`Iap2WirelessControlClient.kt` L343-349），默认 2 |
| 信道 | 默认 36 | `--wifi-channel` 或 `system_profiler` 读取，失败为 0（`WifiInfo.kt` L14、L63-66） |
| BSSID | 源码中未见 | 0x5703 参数 0 可选，**PlayPort 不发**（注释 “BSSID is omitted when the platform does not expose it”，L291） |
| IP 地址 | `personalHotspotAddress()`（`bridge*` 接口）或首个 IPv4（en0 优先）（`ReceiverConfiguration.swift` L18-60；`ReceiverViewController.swift` L672） | `Networks.detectLanAddress`：跳过 `utun/awdl/llw/bridge/ap1`、回环、链路本地，取第一个 IPv4（`PPs/Networks.kt` L10-31） |

本项目的载体同 PlayPort（0x5703、0x4301 组 1，识别组 24 带 SSID）；SSID 与密码来自设置页（密码存 Keychain），安全类型 WPA/WPA2（密码为空时为开放网络），
信道发常量 0（App 读不到真实信道），不发 BSSID，IP 为接收端地址（`docs/IOS_ARCHITECTURE.md` §7、§8）。

### 5.4 网络模型：配件 AP 还是现有局域网

- **PlayPort 运行时假设“现有局域网”**：SSID 取自 Mac 当前所连网络、IP 取局域网地址、README 要求 “iPhone and Mac on the same Wi-Fi network”（`PP:README.md` L120、L149）。
  PlayPort 不创建热点（源码中未见任何 AP 相关代码）。
- PlayPort 测试向量里的 “LIVI” 参考值使用 `192.168.2.1`、WPA3 transition、信道 36（`Iap2WirelessControlClientTest.kt` L108-118），形似“配件自建 AP”的车机——**推断**，源码无说明。
- **TDS** 支持现有局域网（iPhone 与 iPad 同一 Wi-Fi，`TDS:README.md` L39-47）或 iPhone 个人热点（本机模式，`ReceiverConfiguration.personalHotspotAddress` L38-60）；
  README 明确 “TDS Car Kit does not join or create the Wi-Fi network for you”（L52-57）。
- TDS 的 “Send to iPad” 模式（`ReceiverViewController.swift` L650-668）让 0x4301 指向**另一台设备（iPad）**的 IP / 端口 / deviceID，但不经过真实蓝牙。
- 本项目用现有局域网，iPhone、iPad 在同一网络上可用（实测，§11 H2）；不创建热点。

### 5.5 接收端发现与 AirPlay 会话开始时机

| | TDS | PlayPort |
|---|---|---|
| mDNS | `_airplay._tcp`，TXT `deviceid / features / flags=0x4 / model=TDSCarKit1,1 / srcvers=509.11 / protovers=1.1 / pi / pk`（`TDSa/NativeReceiver.swift` L47-53）；另发布私有 `_tds-carkit._tcp`（`app`、`deviceid`，L64-72） | `_airplay._tcp`，TXT `deviceid / features="0x44540380,0x61" / flags=0x4 / model / srcvers=366.0 / protovers=1.1 / pi / pk`（`PPn/CarPlayBonjourProtocol.kt` L11-23；macOS 用 `dns-sd -R`，`PPs/ServiceAdvertiser.kt` L49-89；其它平台 JmDNS，`PPs/MdnsAdvertiser.kt` L17-58） |
| TXT `features` | 由 `/info` 的 0x615653aee2 拆成 `"0x5653aee2,0x61"`（`NativeReceiver.swift` L48-50、`CarPlayInfo.swift` L7） | 固定 `"0x44540380,0x61"`，**与其 `/info` 的 0x615653aee2 不同**（`AirPlayInfoPlist.kt` L17） |
| `_carplay-ctrl._tcp` | 只做诊断浏览（`CarPlayControlBrowser` L7-24） | 常量与 `GET /ctrl-int/1/connect` 探测请求构造器存在（`CarPlayBonjourProtocol.kt` L9、L25-57），**只在测试中调用** |
| IP + 端口直接下发 | 0x4301 | 0x4301（以及 0x5703 只有 Wi-Fi） |
| 启动顺序 | 先起 RTSP 监听，拿到端口后再启动 iAP2 会话（`ReceiverViewController.swift` L688-694） | 先起 RTSP 监听与 mDNS，再启动蓝牙引导（`CarPlayServer.start` L131-135） |
| 何时连 RTSP | 发 0x4301 后等待 TCP 连入（本机模式 3/6/9 s 重发 0x4301，45 s 无连接则失败，`SameDeviceProbe` L48-51、L140-149） | 发 0x4301 后日志 “waiting for the Wi-Fi handoff”（`WirelessBootstrap.kt` L104）；RTSP 连入时间由手机决定 |
| 手机用 mDNS 还是 0x4301 的 IP | 源码中未见结论 | 源码中未见结论（两者都同时提供） |

本项目只发布 `_airplay._tcp`（TXT 同 TDS 列），不浏览 `_carplay-ctrl._tcp`；与两者一样先起 RTSP 监听、拿到端口后再开始引导（`docs/IOS_ARCHITECTURE.md` §4 第 2–3 步）。

### 5.6 蓝牙会话与 IP 会话的关系

- **PlayPort**：
  1. 0x4301 之后 RFCOMM 上的控制循环继续运行，直到通道关闭或超时（`Iap2WirelessControlClient.run` L75-241；`WirelessBootstrap` 用 `NO_TIMEOUT_MILLIS`，L103）。
     通道关闭只记日志 “wireless RFCOMM channel closed stage=… handoffSeen=…”（L108-114），**不影响已建立的 AirPlay 会话**。
  2. AirPlay 建立后，iAP2 控制会话**再开一条**：手机在 SETUP 中请求 stream type 130（`clientTypeUUID = E9459FD0-BCAD-4C45-820F-1E72447EF2F2`，带 `seed`），
     PlayPort 回 `dataPort`（`PPa/CarPlayMediaEngine.kt` `onDataStream` L174-235、L389）；SETUP 响应发出后启动隧道链路（`onSetupResponseSent` L237-250 → `CarPlayServer.handleWirelessTunnel` L212-251）。
     隧道入向：手机连到 `dataPort` 的 TCP，帧为 `u16 LE 长度 + ChaCha20-Poly1305 密文 + 16 字节 tag`，解出的 APTransportPackage 头 32 字节、偏移 16 处 `messageType == "comm"` 时其后即 iAP2 字节
     （`PPa/IapTunnel.kt` L164-199、L210-218）；密钥 = HKDF-SHA512(pair-verify 共享密钥, `"DataStream-Salt"+seed`, `"DataStream-Output-Encryption-Key"`)（`CarPlayMediaEngine.kt` L183-188）。
     出向：经加密事件通道发 `POST /command {type: "iAPSendMessage", params: {data}}`（`PPa/AirPlaySession.kt` `sendIapMessage` L213-246；`AirPlayIapTunnelStream.send` L54-69）。
     隧道链路用零确认配置、配件先发检测序列和 SYN（`Iap2LinkChannel.openTunnel` L365-371），然后**重跑完整控制序列**（识别 → 认证 → 订阅 → 0x5702/0x4300/0x4E0D/0x4E0E 处理），日志 “wireless iAP2 tunnel ready; CarPlay is live”（`CarPlayServer.kt` L224-236）。
     该能力通过初始 SETUP 响应的 `enabledFeatures` 包含 `"iAPChannel"` 宣告（`AirPlaySession.handleSetup` L475-480）。
  3. 监督线程每 5 s 检查：没有活动 AirPlay 会话、没有引导在跑、距上次引导 ≥20 s，则重开 RFCOMM 重新邀请（`CarPlayServer.startSupervisor` L258-288、`restartWireless` L307-324、常量 L375-376）。
     有活动 AirPlay 会话时**不**因蓝牙断开而做任何事。
- **TDS**：iAP2 会话失败 / 结束 → `onFinished` → 整个接收端 `stop()`（`ReceiverViewController.swift` L413-416、L731）；不支持 type 130——`CarPlayMediaSession.setup` 对非 100/101/102/110 类型抛异常（`TDSa/CarPlayMediaSession.swift` L59-61）；对 100/101/102 在音频被禁用时同样抛异常（同文件 L40、L59-61），
  NativeReceiver 随即关闭该控制连接（`NativeReceiver.swift` L176-178）；`enabledFeatures` 只有 `["viewAreas"]`（L94）。
- **本项目**：iAP2 / RFCOMM 与 AirPlay 生命周期解耦，AirPlay 活跃时不碰蓝牙、结束后按 PlayPort 的监督规则重新邀请（间隔自选，`BootstrapRecoveryPolicy`，`docs/IOS_ARCHITECTURE.md` §6）；
  type 130 记录日志后跳过，不宣告 `iAPChannel`，隧道没有实现（`IOS_ARCHITECTURE.md` §11 第 1 项）。
- 实测：Wi-Fi 接管后手机不自己关闭 RFCOMM，而是在每个会话的 RECORD 之后发 `disableBluetooth`（§10 第 11 项）；本项目不照做，保持链路（`IOS_ARCHITECTURE.md` §6「CarPlay 期间保持蓝牙」）。

### 5.7 配件身份与 IP 接收端身份的绑定

| 标识 | PlayPort 取值 | TDS 取值 |
|---|---|---|
| 0x1D01 组 17 BT MAC | **真实蓝牙适配器地址**（`WirelessBootstrap.kt` L67） | `deviceID`（随机持久） |
| 0x1D01 serialNumber | `CARPLAYWEB-<deviceId>` | `SN000001` |
| 0x4301 deviceIdentifier | `deviceId` = `02:` + SHA-256(Ed25519 公钥)[0..4]（`AirPlayIdentityStore.deviceId` L65-70；`CarPlayServer.kt` L39-40） | `deviceID` |
| 0x4301 publicKey | Ed25519 公钥 hex | `""` |
| mDNS TXT `deviceid` / `pk` / `pi` | `deviceId` / 同一公钥 / pairingId（UUID）（`CarPlayBonjourProtocol.kt` L15-22；`AirPlayIdentity.generate` `PPa/AirPlayIdentity.kt` L14-17） | `deviceID` / Ed25519 公钥 / UUID（`AirPlayCredentials.swift` L70-88） |
| `/info` `deviceID` / `bluetoothIDs` | `deviceId` / **`[deviceId]`**（`AirPlayConfig.btMac = deviceId`，`CarPlayServer.kt` L66-68；`AirPlayInfoPlist.kt` L39-40） | `deviceID` / `[deviceID]`（`CarPlayInfo.swift` L25-26） |
| MFi 证书（iAP2 AA01 与 RTSP auth-setup） | 同一 `MfiAuthenticator` | 同一 `AccessoryIdentity` |
| RTSP 中手机给出的标识 | SETUP 的 `deviceID`（PlayPort 存为 `deviceBtMac`）与 `macAddress`（`AirPlaySession.kt` L457-465） | 不读取 |

观察：

- **PlayPort 中 iAP2 识别里的 BT MAC 与 `/info` 的 `bluetoothIDs` 不相等**（前者真实适配器地址，后者由 AirPlay 公钥派生）。这说明“`bluetoothIDs` 必须等于识别里的 BT MAC”至少不是 PlayPort 依赖的条件；
  但 PlayPort 的蓝牙端和 IP 端是同一台 Mac，不能据此推出可以跨设备拆分。
- TDS 的做法是让识别 BT MAC、0x4301 deviceIdentifier、TXT `deviceid`、`/info` `deviceID` / `bluetoothIDs` 全部相同（同一个随机 ID），并在 “Send to iPad” 模式下跨设备使用（不经真实蓝牙）。
- **本项目**：组 17 BT MAC = ESP32 的 BD_ADDR；serialNumber = `CARPLAYWEB-<deviceID 去冒号>`；0x4301 deviceIdentifier、TXT `deviceid`、`/info` `deviceID` / `bluetoothIDs` = iPad 的持久随机 deviceID；
  0x4301 publicKey 与 TXT `pk` 同为 AirPlay Ed25519 公钥。蓝牙端与 IP 端分属 ESP32 与 iPad，手机接受（实测，§11 H1）。MFi 证书只在 iPad 上使用，iAP2 与 RTSP 两处一致。

---

## 6. AirPlay / RTSP / 媒体会话（简述）

TDS 的接收端明确改编自 PlayPort（`TDS:THIRD_PARTY_NOTICES.txt`：MFiSAP / Pairing / PairSetup / ScreenStream / CarPlayMediaSession / CarPlayInfo / MediaTiming / AudioStream 均注明来源；
`TDSa/CarPlayInfo.swift` L1-2、`TDSa/CarPlayMediaSession.swift` L1-2）。与本项目相关的差异：

| 项 | TDS | PlayPort | 影响 |
|---|---|---|---|
| 初始 SETUP `enabledFeatures` | `["viewAreas"]`（`CarPlayMediaSession.swift` L94） | `["hevc"?, "iAPChannel", "viewAreas", "altScreen"?]`（`AirPlaySession.kt` L475-480） | 是否需要 `iAPChannel` 见 §10 第 9 项 |
| stream type 130（iAP2 隧道） | 抛异常 → 控制连接被关闭（L59-61） | 支持（§5.6） | 若手机请求 130，TDS 会断开整个会话；本项目改为记录日志后跳过该流 |
| SETUP 中 `keepAliveLowPower` | 忽略 | 开 UDP `keepAlivePort`（L472-474、L581-602） | `/info` 两者都声明 `keepAliveLowPower: false` |
| 未知请求 | 501（`NativeReceiver.swift` L250-253） | 200（`AirPlaySession.kt` L410） | 可能影响手机行为（未确认）；本项目对 `FLUSH` 回 200，其余仍 501 |
| SETUP 前置条件 | 必须已 pair-verify 且已 auth-setup（L185-188） | 无 | |
| `/info` | 单触摸 HID、display features=8、maxFPS=30、无 `extendedFeatures`（`CarPlayInfo.swift` L8-54） | 触摸 / 旋钮 / 媒体 / 电话四个 HID、display features=0x0A、fps 可配、`extendedFeatures=["vocoderInfo","enhancedRequestCarUI"]`（`AirPlayInfoPlist.kt` L27-73） | 音频格式位数值不同（L29-52 对 L93-144）；本项目的 maxFPS 与尺寸来自设置页（`docs/IOS_ARCHITECTURE.md` §9b） |
| sourceVersion | 509.11 | 366.0 | 未知是否影响 |
| pair-setup PIN | 3939（`TDSc/PairSetup.swift` L35） | 3939（`PPa/PairSetup.kt` L126） | 一致 |
| 并发连接 | 最多 8 条控制连接，媒体 socket 只接受 RTSP 对端 IP（`NativeReceiver.swift` L86-87；`MediaSockets.swift` L28） | 单 `activeSession` | |

结论：TDS 的 RTSP / 配对 / 加密 / 视频路径与 PlayPort 同源，本项目沿用；`iAPChannel` 隧道是否必需见 §10 第 9 项。

---

## 7. 端到端消息序列

### 7.1 PlayPort 真实无线 CarPlay 建立过程（重建）

A = 配件（PlayPort），P = iPhone。顺序以代码执行顺序为准；标「手机驱动」的步骤，其相对顺序由手机决定，代码不强制。

| # | 方向 | 内容 | 关键参数 | 依据 |
|---:|---|---|---|---|
| 0 | A↔P | （一次性）配件 inquiry + 发起配对，数值比较配件自动确认 | iPhone 停在设置 > 蓝牙 | `PPbt` L172-318；README L139-141 |
| 1 | A | 启动 RTSP 监听（LAN IP:7000）与 `_airplay._tcp` 广播 | TXT 见 §5.5 | `CarPlayServer.start` L131-132 |
| 2 | A | 读取当前 Wi-Fi SSID / 信道；取已配对 iPhone 地址；取本机 BT 地址 | | `WirelessBootstrap.run` L40-67 |
| 3 | A→P | SDP 查询 `00000000-deca-fade-deca-deafdecacafe`，打开 RFCOMM | 配件发起 | `PPbt` L92-107 |
| 4 | A→P | `FF 55 02 00 EE 10`，每 1 s 重发 | | `Iap2LinkEngine` L167-173、L208-215 |
| 5 | P→A | `FF 55 02 00 EE 10` | 必须是收到的头 6 字节 | L258-266 |
| 6 | A→P | SYN（0x80，seq 99），负载见 §2.2，每 500 ms 重发 | maxOut 4 / len 65535 / 4000 ms / 500 ms / 4 / 3 / 会话 10,11,12 | L306-313、L569-581 |
| 7 | P→A | 手机 SYN 与 ACK（可同包或分包；具体值源码中未见） | 手机参数成为对端参数 | L344-362 |
| 8 | A→P | ACK（0x40）；链路进入 NORMAL | | L350、L359-361 |
| 9 | P→A | 0x1D00 StartIdentification | | `Iap2IdentificationClient.identify` L138-142 |
| 10 | A→P | 0x1D01 IdentificationInformation（无线配置） | §3.2 | L164-260 |
| 11 | P→A | 0x1D02 IdentificationAccepted（或 0x1D03） | | L143-147 |
| 12 | P→A | 0xAA00 RequestAuthenticationCertificate | | `Iap2MfiAuthenticationClient.run` L45-49 |
| 13 | A→P | 0xAA01 `{0: certificate.p7b}` | | |
| 14 | P→A | 0xAA02 `{0: challenge}` | 本地签名器要求 32 B | L50-56 |
| 15 | A→P | 0xAA03 `{0: r‖s 64 B}` | | L57 |
| 16 | P→A | 0xAA05 AuthenticationSucceeded | | L60-63 |
| 17 | A→P | 0x5000、0x5200、0xAE00、0x4157、0x4154 | §5.1 | `Iap2WirelessControlClient.run` L58-60 |
| 18 | P→A→P | （手机驱动）0x5702 → 0x5703 `{SSID, passphrase, security, channel}` | 前 5 次 | L131-166 |
| 19 | P→A→P | （手机驱动）0x4300 → 0x4301 `{组1 wireless{SSID, pass, ch, IP, sec}, port, deviceId, pk, "366.0"}` | 每次都回 | L168-174 |
| 20 | P→A | （手机驱动）0x4E0D `{availability}` | 仅记录 | L176-180 |
| 21 | P→A→P | （手机驱动）0x4E0E `{手机 BT MAC, USB 标识}` → 再发 0x5703 | 后 2 次 | L182-212 |
| 22 | P | 加入 / 确认所给 Wi-Fi（推断，源码中未见） | | |
| 23 | P→A | TCP 连接 RTSP 端口；pair-setup（首次，PIN 3939）/ pair-verify → 控制通道加密；`/info`；`/auth-setup`（MFiSAP） | 请求顺序由手机决定 | `AirPlaySession.handle` L351-412 |
| 24 | P→A | SETUP（会话级）→ 回 `timingPort` / `eventPort` / `enabledFeatures`（含 `iAPChannel`）；手机连事件端口 | | L440-485 |
| 25 | P→A | SETUP streams：110 屏幕、100/101/102 音频、130 iAP 数据流 → 各自端口 | | L487-530 |
| 26 | P→A | RECORD → 会话激活；视频经 110 的数据端口到达 | | L354-357 |
| 27 | A↔P | 130 隧道内：配件发检测序列 + SYN（零确认），重跑 #9-#21 | 入：dataPort TCP；出：`iAPSendMessage` | `CarPlayServer.handleWirelessTunnel` L212-251 |
| 28 | A/P | RFCOMM 上控制循环持续到通道关闭；之后无 AirPlay 会话时 20 s 冷却后回到 #3 | | `WirelessBootstrap.run` L107-117；`startSupervisor` L258-288 |

---

## 10. 尚未确认的协议细节

（每项末尾的「状态」：「实测」= 在实际 iPhone、ESP32、iPad 上观察到的结论；**open** = 尚无观察。）

1. **手机对检测序列与 SYN 的真实响应**：是否总是回 `FF 55 02 00 EE 10`；SYN 与 ACK 是否同包（0xC0）；手机 SYN 里的具体参数（maxLength、超时、会话描述符）——源码中未见抓包。
   **状态：部分（实测）**——iAP2 链路能建立；手机 SYN 的具体参数、SYN/ACK 是否同包 **open**。
2. **识别与认证谁先**：手机先发 0x1D00，识别（0x1D00/1D01/1D02）完成后才开始认证（0xAA00–AA05），与 PlayPort 代码隐含的顺序一致（§3.1）。
   **状态：已确认（实测）**。
3. **控制会话版本 1 还是 2**、会话 ID 1 还是 10、是否必须声明 EA / 文件传输会话（TDS `(1,0,1)` vs PlayPort `(10,0,2)+(11,2,1)+(12,1,2)`）。
   **状态：部分（实测）**——默认声明（控制 10 v2 + EA 11 + 文件传输 12）被手机接受；其它组合是否可行、是否必须 **open**。
4. **0x1D01 的最低要求**：是否必须声明 AA01/AA03 等收发消息；组 17 参数 1/4 的名字、组 24 参数 1 是否必须为真实 SSID、参数 3 `transportIdentifier` 的含义、组件 ID 取值；是否必须带组 10（EA 协议）与组 30。
   **状态：部分（实测）**——默认 PlayPort 识别 profile 被手机接受；最低要求 **open**。
5. **0x5702 是否一定出现**：配件不是 Wi-Fi AP 时手机是否仍请求 0x5703；0x5703 与 0x4301 组 1 是否二选一即可。
   **状态：部分（实测）**——在现有路由器网络（配件不是 AP）下出现 0x5702/0x5703；是否「一定」出现、0x5703 与 0x4301 组 1 是否二选一 **open**。
6. **0x4301 的必需字段**：`publicKey` 为空（TDS）是否可行；是否需要组 0（TDS 发、PlayPort 不发）；`sourceVersion` 366.0 / 509.11 是否有影响；`channel = 0` 是否被接受；开放网络（security 0、空密码）是否可行（PlayPort 编码器不允许空密码）。
   **状态：部分（实测）**——`channel = 0` 被接受（仅一个网络 / 一台路由器）；PlayPort 布局（组 1 + pk）配 `sourceVersion` 509.11 被接受；空 `publicKey`、组 0、开放网络 **open**。
7. **0x4E0D / 0x4E0E 的出现时机**与它们在流程中的意义（PlayPort 的阶段枚举暗示 0x5703 → 0x4301 → 0x4E0E 的先后，`Iap2WirelessControlStage` L387-395，推断）。
   **状态：已观察，与推断不符（实测）**——一次完整握手中的顺序为 0x5702/5703 → 0x4E0D → 0x4E0E → 0x5703 → 0x4300/4301，即 0x4E0E 在 0x4301 之前，而不是上面推断的 0x4301 → 0x4E0E；两者在流程中的意义仍 **open**。
8. **mDNS 是否必需**：手机用 0x4301 的 IP / 端口直连，还是仍依赖 `_airplay._tcp` 解析；TXT `features` 取值差异（§5.5）的影响。
   **状态：open**。
9. **`iAPChannel` / type 130 隧道是否为无线 CarPlay 必需**：TDS 没有它也声称能出画面；PlayPort 依赖它承载 Wi-Fi 接管后的 iAP2。
   **状态：在已测配置中不是必需（实测）**——本项目的 SETUP 响应不宣告 `iAPChannel`；观察到的会话中手机只请求 stream type 110 和 102，没有 130，画面 / 音频 / 触控正常；其它机型 / iOS 版本 **open**。
10. **订阅消息（0x5000 等）是否必需**：TDS 不发。
   **状态：open**（本项目默认发送订阅，`sendUpdateSubscriptions`）。
11. **Wi-Fi 接管后手机是否关闭 RFCOMM**；RFCOMM 断开是否导致手机结束 CarPlay。
   **状态：已确认（实测）**——手机自己不关闭 RFCOMM（AirPlay 期间 iAP2 链路继续收到 NowPlayingUpdate）；它在每个会话的 RECORD 之后发 `disableBluetooth`；配件关闭 RFCOMM 后 iPhone 约 1–2 s 断开 ACL。RFCOMM 被关闭、iPhone 蓝牙关闭 > 2 分钟、ESP32 断电都不结束 CarPlay。
12. **0x4300 的内容**：无线组参数 1 `bluetoothIdentifier` 在真实蓝牙下的取值（TDS 只记录参数 0）。
   **状态：open**。
13. **签名算法等价性**：`.ecdsaSignatureRFC4754`（TDS）与 `NONEwithECDSA` + DER→raw（PlayPort）输出格式一致（§4.2，推断）。
   **状态：open（对本项目无影响）**——两种签名实现的输出等价没有对照。旁证（实测）：本项目的实现（TDS `AccessoryIdentity`，`.ecdsaSignatureRFC4754`）被手机接受，0xAA00–AA05 之后流程继续。
14. **SLP（0x08）**：两项目都未实现，手机是否会发——源码中未见。
   **状态：open**。

---

## 11. 需要真机验证的假设

| # | 假设 | 现有源码证据 | 验证方法 | 状态 |
|---:|---|---|---|---|
| H1 | **蓝牙配件身份（ESP32 BD_ADDR）与 IP 接收端身份（iPad 的 deviceID / pk / `/info`）可以分属两台设备** | PlayPort：识别 BT MAC ≠ `/info` `bluetoothIDs`，但两端同一台 Mac（§5.7）；TDS：配件会话（iPhone 本机）与接收端（iPad）跨设备，但不经真实蓝牙，且所有 ID 统一为 iPad 的 deviceID（§5.4） | 分别试 (a) 组 17 = ESP32 BD_ADDR、其余 = iPad deviceID；(b) 全部 = iPad deviceID；(c) 全部 = ESP32 BD_ADDR。记录手机是否发 0x4300、是否连 RTSP、是否出画面 | **已确认（实测）**：默认配置（组 17 参数 3 = ESP32 真实 BD_ADDR，接收端为 iPad）下手机发 0x4300、连 RTSP、出画面；(b)(c) **open** |
| H2 | **可以使用现有路由器局域网，而非配件自建 AP** | PlayPort 运行时即用现有 LAN（§5.4）；TDS 同 | iPhone、iPad、ESP32 同在家用路由器下测试；再测 iPhone 当前不在该 SSID 时的行为 | **已确认（实测）**：现有路由器局域网可用（iPhone 的 RTSP URL 指向 iPad 在路由器网段上的地址）；iPhone 不在该 SSID 时的行为 **open** |
| H3 | **SSID / BSSID / 接口约束**：手机是否要求所给 SSID 与其当前网络一致、是否需要 BSSID、5 GHz 信道值是否需准确、iPad 必须用 en0 上的 IPv4、路由器不得有客户端隔离 | PlayPort 不发 BSSID、信道可为 0；TDS 默认信道 36、优先 en0（§5.3） | 改变信道值 / 安全类型 / 是否带密码，观察手机是否加入与连接；检查路由器 AP 隔离 | **部分（实测）**：信道 0 在一台路由器的网络上可用，不发 BSSID 也可用；信道值是否需准确、其它安全类型、其它网络、AP 隔离、所给 SSID 是否须与手机当前网络一致、iPad 是否必须用 en0 **open** |
| H4 | iPhone 接受由 ESP32（BTstack）发起的配对与到 `…DECAFADE…CAFE` 的 RFCOMM 连接 | PlayPort 只在 macOS IOBluetooth 上实现（`PPbt`）；`FA` §9 标为未验证 | ESP32 与 iPhone 实机联调 | **已确认（实测）**：iPhone 接受 ESP32 发起的配对与 RFCOMM 连接 |
| H5 | 经 ESP32 + Bridge 承载（Bluetooth LE）的往返时延不触发 iAP2 重传风暴 / 拆链 | 无；PlayPort 本端提议 4000 ms 重传，手机参数未知 | 测量 RTT；记录手机 SYN 参数 | **open** |
| H6 | iPadOS App 在前台期间能同时保持到 ESP32 的桥链路（Bluetooth LE）、RTSP 监听与媒体流；后台行为 | TDS 在 iPad 上作为接收端运行（README L39-48），但没有到 ESP32 的链路 | 实机；后台场景单独测 | **部分（实测）**：前台下桥链路、RTSP 监听与媒体可同时运行；长时间会话与后台行为 **open** |
| H7 | iPad 的接收端在手机看来可以与“蓝牙配件”关联（手机 CarPlay 设置里的车辆条目、PIN 3939 配对流程） | PlayPort README L155 | 实机 | **部分（实测）**：iPhone 接受蓝牙配件与 IP 接收端分离并出画面（同 H1）；手机 CarPlay 设置里的车辆条目 / PIN 3939 配对流程 **open** |
| H8 | RFCOMM 在 CarPlay 运行期间断开不会结束 CarPlay | PlayPort 监督逻辑不因蓝牙断开拆会话（§5.6），手机侧未知 | 实机：CarPlay 运行中断开 ESP32 | **已确认（实测）**：iPhone 蓝牙关闭 > 2 分钟、ESP32 断电、按 `disableBluetooth` 关闭 RFCOMM 后 CarPlay 都继续运行 |

---

## 12. 对 ESP32 侧的要求

以下是 iPad 端对桥 / 固件行为的依赖，规范以 `BP` / `FA` 为准。

1. **RFCOMM 由配件发起**：PlayPort 只有“配件发起、SDP 查询 `00000000-DECA-FADE-DECA-DEAFDECACAFE`”这一条路径（`PPbt` L18、L92-107）。iPad 端依赖固件的 `RFCOMM_CONNECT(mode=1)` 把这一 UUID 原样用于 SDP 查询、主动连出，并在 `RFCOMM_OPENED.channel` 中报告查到的 channel（`BP` §5.3、§11.5）。
2. **iPhone 地址**：PlayPort 用 inquiry（带名称）和“已配对列表中名称含 iphone”两种方式找到手机（`PPbt` L172-206；`WirelessBootstrap.kt` L153-162）。iPad 端需要从桥得到 iPhone 的 BD_ADDR；`LIST_BONDS` 只有地址、不带名称（`BP` §5.9）。现状：桥已有 INQUIRY（`BP` §5.11，§6.9 补报名称），App 靠它或用户手输取得手机地址。
3. **配对由配件发起**：PlayPort 由配件发起配对，iPhone 需停留在“设置 > 蓝牙”页面，数值比较由配件自动确认（`PPbt` L166-170、L293-298）。iPad 端依赖 `RFCOMM_CONNECT` 对未配对目标触发同样的配对（`BP` §5.3）；`HOST_CONFIRMS` 关闭时由固件自动接受（未确认）。
4. **不依赖手机发起配对 / 连入**：PlayPort 不发布 SDP record，也不设置名称 / CoD / EIR（`FA` §1），手机连入路径没有源码依据。iPad 端不依赖该路径；建议固件保持该路径可配置、默认不依赖它（`FA` §9）。让 iPhone 在蓝牙列表里看到 ESP32 并完成配对所需的 CoD / EIR / 名称未确认。
5. **本机 BD_ADDR 稳定**：iPad 端把 `BRIDGE_READY` / `BT_STATE` 的 `local_addr`（`BP` §6.2、§7）写入 iAP2 识别（组 17 参数 3，§3.2），要求它是固定的公开地址（eFuse），重启、清除配对后不变，并在 `BRIDGE_READY` 中始终有效（固件侧保证未确认）。
6. **检测阶段的字节流**：PlayPort 的链路在检测阶段要求收到的**头 6 个字节**正好是 `FF 55 02 00 EE 10`，否则拆链（`Iap2LinkEngine` L258-266）。因此桥在 `RFCOMM_OPENED` 之后、第一个 `DATA` 之前不得丢弃手机已发出的字节（包括手机在 RFCOMM 建立瞬间就回检测序列的情况）。`BP` §8.1、§12 规定字节流不插入不丢弃；建立瞬间的边界未确认。
7. **时延**：iAP2 重传超时由双方 SYN 协商（PlayPort 本端提议 4000 ms 重传、500 ms 累积确认，§2.2），手机侧参数未知。iPad 端依赖 RFCOMM ↔ Host 承载（BLE L2CAP）的时延与抖动远小于协商出的重传超时；实际时延与抖动未确认（§11 H5；`FA` §7 提到 inquiry / page 期间时延上升）。
8. **Host 断开即关闭 RFCOMM**（`BP` §9.3）：PlayPort 在 0x4301 之后仍保持 RFCOMM，直到手机关闭（§5.6）。桥链路（BLE）断开时 RFCOMM 随之关闭；RFCOMM 关闭不结束已建立的 CarPlay（§11 H8）。iPad 端用 `RFCOMM_CLOSED.reason` 区分“被 Host 断开”（`HOST_REQUEST`）与“被手机关闭”（`REMOTE`）；手机主动关闭时报告 `REMOTE`（未确认）。
9. **反复连接无副作用**：PlayPort 在没有 AirPlay 会话时每 20 s 重开一次 RFCOMM（`CarPlayServer.kt` L258-288、L375-376）。iPad 端的重新邀请依赖桥对同一已配对 iPhone 的反复 `RFCOMM_CONNECT` / `RFCOMM_DISCONNECT` 没有冷却或配对状态上的副作用（未确认）。
10. **安全级别**：`FA` §6 要求 RFCOMM 链路已认证并加密（security level 2）。PlayPort 使用 macOS 默认安全设置，源码中未见具体级别。主动连出 iPhone 时同样满足该要求且不额外弹出配对（未确认）。
11. **名称**：PlayPort 的蓝牙名称是 macOS 默认主机名，iAP2 识别里的 `name`（参数 0）才是 CarPlay 显示名（推断）。因此固件的蓝牙本地名可以与 iAP2 名称不同。

---

## 附录 A：本文推算 / 推断项汇总

- §2.2 两条完整 SYN 帧字节：按源码常量计算（校验和已用脚本复核），未经实际运行 TDS / PlayPort 或真机抓包验证。
- §1.2 / §7.1 #7：手机对 SYN 的具体响应形式。
- §4.2：两种 ECDSA 签名输出等价。
- §5.4：LIVI 测试向量对应“配件自建 AP”。
- §5.7：PlayPort 的 ID 不一致不能推出可跨设备拆分（拆分已实测可行，§11 H1）。
- §12 第 11 条：iAP2 `name` 决定 CarPlay 显示名。
