# TDS Car Kit 源码架构调查

本文记录上游 TDS Car Kit 中本项目仍沿用的部分（`ios/Packages/TDSCarKit` 协议库、`NativeReceiver` 及其媒体管线、身份文件与 deviceID）的源码事实，
以及上游 iAP2 实现与 CarWithin 差异的结论。当前实现见 `docs/IOS_ARCHITECTURE.md`；构建方式、Linux 可编译性与上游文件修改清单见 `docs/IOS_DEVELOPMENT.md`。

- 调查对象：`thomasdye12/tds-car-kit`（https://github.com/thomasdye12/tds-car-kit）@ `d383a1b`（主基础）；`xmz28/CarWithin`（https://github.com/xmz28/CarWithin）@ `b5d2acd`（差异对比）。
  iAP2 链路常量的交叉核对引用了 `youcci/playport`（https://github.com/youcci/playport）@ `9a0882d` 的一处定义（§3.2），其余 PlayPort 分析见 `docs/PROTOCOL_DIFF.md`。
- 行号均指上述 commit。标注「未确认」的内容是推断，源码无法证实。
- 缩写：RVC=`App/ReceiverViewController.swift`，NR=`App/NativeReceiver.swift`，CMS=`App/CarPlayMediaSession.swift`，
  SDP=`App/SameDeviceProbe.swift`，AM=`Sources/TDSCarKitCore/AccessoryMessages.swift`，Core=`Sources/TDSCarKitCore`，CW=CarWithin。
- 上游的 iPhone 同机 / 发送到 iPad 模式（`SameDeviceProbe`）、私有 API 传输（`DirectAccessoryTransport`、`LegacyAccessoryTransport`）、
  实验性 BLE 引导（`BLEBootstrap`）、浏览器显示（`LocalWebDisplay`）、`_tds-carkit._tcp` / `_carplay-ctrl._tcp` 浏览、欢迎页与 Wi-Fi 名称检测**不在本项目中**
  （删除清单见 `THIRD_PARTY_NOTICES.md` 与 `IOS_DEVELOPMENT.md`「上游文件修改清单」）；本文只在说明上游 iAP2 行为时提到它们。

## 0. 结论摘要

1. TDS 的 iAP2 **只在 iPhone 上运行**（SDP 经私有 `CoreAccessories` 在本机注入虚拟配件）；上游的 iPad 接收端只有 AirPlay/RTSP，没有 iAP2。
   本项目把 iAP2 放到 iPad 上，经 ESP32 的 RFCOMM 承载（`docs/IOS_ARCHITECTURE.md` §2–§4）。
2. iAP2 分帧与消息编码（`Core/IAP2.swift`、AM）完整，只依赖 Foundation，本项目沿用。SDP 里内联的链路层是为无损本机端点写的极简实现
   （无重传、不检查对端 ACK、无窗口、解析器不重同步、把 `0x20` 当复位），不适用于 RFCOMM；本项目另写了链路层与会话状态机（§3.2）。
3. 接收端（NR、CMS、`CarPlayAudio`、`MediaSockets`、`H264Surface`、`CarPlayInfo`、`AirPlayCredentials`）只用公开 API，本项目沿用并有修改（§4–§6）。
4. TDS 用**同一个** `deviceID`（随机生成、本地管理的 MAC 格式字符串）填 iAP2 识别的 Bluetooth 组件 MAC、StartSession、AirPlay TXT `deviceid`、
   `/info` 的 `deviceID` / `bluetoothIDs`。本项目的识别组件 MAC 改用 ESP32 的 BD_ADDR，其余仍用 iPad 的 deviceID（§7.3）。
5. CW **没有改动**任何 iAP2、认证或 RTSP 核心文件；它的改进都在媒体侧（§9.2）。CW 的组合程序按 **AGPL-3.0-only** 分发（§9.4），本项目不复制其代码。

## 1. 模块关系

上游 App 中本项目保留的部分（上游是单一 Xcode target，Core、BigInt、C 加密源码与 App 同一模块编译；本项目拆成 App 包与 `TDSCarKit` 协议包）：

```text
ReceiverViewController
  ├─ NativeReceiver  [queue "TDSCarKit.receiver"]
  │    ├─ NWListener TCP(默认 7000) + _airplay._tcp 广告
  │    ├─ SessionState/连接：RTSPParser → PairSetup / PairVerify → ControlCipher；/auth-setup → MFiSAP(AccessoryIdentity)
  │    └─ CarPlayMediaSession
  │          ├─ MediaTiming (UDP，NTP 式时钟)                    ┐
  │          ├─ event：MediaTCPListener/Connection + ControlCipher │ App/MediaSockets.swift
  │          ├─ video：MediaTCPListener + ScreenStream ─▶ onVideo ┘
  │          └─ CarPlayAudio×N：UDP + AudioStream + AVAudioEngine；NativeMicrophone(上行)  [queue "TDSCarKit.audio"]
  ├─ H264Surface（AVSampleBufferDisplayLayer；触控 ─▶ NativeReceiver.touch）
  └─ WiFiCredentials / AirPlayCredentials（Keychain）
Sources/TDSCarKitCore（协议、加密、分帧）  Sources/CTDSCarKitCrypto（CommonCrypto AES-CTR）
```

## 2. 角色与模式

上游有三种模式（RVC:650-720）：Receive（iPad 唯一可用的模式，只跑接收端）、Display on this iPhone（同机）、Send to an iPad（iPhone 跑 iAP2，
0x4301 里填 iPad 的地址、端口和 deviceID，iPhone 随后经 IP 连 iPad）。本项目只保留 Receive，并在 iPad 上加了 iAP2 引导。

## 3. iAP2 实现

### 3.1 分帧（`Core/IAP2.swift`，102 行，仅 Foundation）

- **`IAP2Packet`（4-27）**：帧格式为 `FF 5A | len BE16 | control | seq | ack | session | 头校验和 | [payload | 载荷校验和]`。
  - 校验和算法为 `0 &- Σbytes`。
  - presence 常量为 `FF 55 02 00 EE 10`（本项目的链路层用它作检测序列，`IAP2Link.detectSequence`）。
- **`IAP2Parser`（32-61）**：
  - 增量解析，缓冲上限 131072 字节。
  - 校验头校验和与载荷校验和，并要求 `length >= 9 && length != 10`；能识别 presence。
  - **前缀既不是 FF5A 也不是 FF55 时直接抛错，不做重同步。** 本项目的 `IAP2LinkEngine` 不用它，自带可重同步的解析。
- **`IAP2Parameter`（63-83）**：`len BE16`（含 4 字节头）+ `id BE16`。
- **`IAP2Message`（85-102）**：`40 40 | len | msgId | params`。
- 测试：`Tests/.../ProtocolTests.swift:7-24` 覆盖了逐字节分片和校验和篡改。

### 3.2 链路层（内联在 SDP 中）

TDS 的链路层是 `SameDeviceProbe` 里的几十行（SDP:35-109），在本机 CoreAccessories 端点上可用（README 声明）：

- 先发 presence，0.1 s 后发一次 SYN（`control 0x80, seq 0x10`，SDP:35-43）。SYN 负载 `01 05 08 00 07 D0 00 FA 03 03 01 00 01`（SDP:40），
  按 PlayPort `SynchronizationPayload` 的布局（`Iap2LinkEngine.kt:47-103`）解读为 version 1、maxOutgoing 5、maxLength 2048、重传超时 2000 ms、
  ACK 超时 250 ms、最大重传 3、最大累计 ACK 3、session `{id 1, type 0, version 1}`（**解读未确认**）。
- 收到任何带 0x80 的包就取 `payload[10]` 作会话 ID，不采纳其余参数（SDP:89-94）；每个载荷包立即单独 ACK（SDP:87, 96）。
- 不检查对端 ACK、无重传、无窗口、无链路超时；去重只比较上一个 seq；其他 session 的包不处理也不 ACK（SDP:95-98）。
- `control & 0x20` 时当作复位拆除会话（SDP:88）；PlayPort 定义 `0x20`=EAK、`0x10`=RST（`Iap2LinkEngine.kt:645-646`）。
- 全部在 main queue 上，定时器用 `DispatchQueue.main.asyncAfter` + `generation`（SDP:3, 36, 44）。

所以本项目另写了按 PlayPort 行为实现的 `IAP2LinkEngine`（`docs/IOS_ARCHITECTURE.md` §5.4）与 `WirelessCarPlaySession`（§5.5、§5.6），逐项差异见 `docs/PROTOCOL_DIFF.md` §2.3。

### 3.3 消息内容（AM）

- **0x1D01 Identification（AM:24-39）**：
  - 字符串参数：0 = name，1 = `"CP-Receiver-1"`，2 = `"OEM"`，3 = `"SN000001"`，4 = `"1.0.0"`，5 = `"1.0.0"`，12 = `"en"`，13 = `"en"`。
  - 字节参数：6 = `43 01`，7 = `43 00`（字节值等于消息 ID 0x4301/0x4300，参数语义未确认），8 = `00`，9 = `00 00`。
  - 传输组件组：16 = `{0:[0,1], 1:"USBHost", 2:∅, 3:[1], 4:∅}`；17 = `{0:[0,2], 1:"Bluetooth", 2:∅, 3:MAC(6 字节)}`；
    24 = `{0:[0,3], 1:"WiFiCarPlay", 2:∅, 4:∅}`。
  - 组 16/17/24 的 transport ID 分别为 1/2/3，由 `AccessoryMessagesTests.swift:39-48` 断言。
- **0x4301 StartSession（AM:40-52）**：
  - 0 = `{0: address}`。
  - 1（可选的无线组）= `{0: ssid, 1: password, 2: channel(1 字节), 3: address, 4: security(开放网络为 0，否则为 2)}`。
  - 2 = port，编码为 UInt32 BE（源码注释："sendCarPlayStartSessionManual calls appendU32TLV"）。
  - 3 = deviceID，4 = `""`，5 = `"509.11"`。
- **`WiFi` 校验（AM:9-16）**：SSID 1-32 字节；密码为空或 8-63 字节；信道 1-196。

本项目默认发 PlayPort 式的无线识别与 StartSession（`WirelessMessages`，`docs/PROTOCOL_DIFF.md` §3.2、§5.2）；AM 的这两个函数只在调试旋钮
`identification.profile = .tdsCompatible` / `startSessionEncoding = .tdsCompatible` 下使用（`docs/IOS_ARCHITECTURE.md` §8）。

## 4. AirPlay 接收端

### 4.1 启动条件

1. 已成功加载 `identity`（RVC:697）。
2. 配置校验通过：IPv4 合法且属于本机，需要时校验 SSID/密码（`ReceiverConfiguration.swift:70-83`）；`saveSettings` 写 Keychain 成功（RVC:613-624）。
3. 在 NR 队列上：`AirPlayCredentials()` 能读取或创建 Keychain 条目（`local.tds.carkit.airplay`，`AirPlayCredentials.swift:70-88`），
   失败则整个接收端启动失败（NR:27-28）。免费 Apple ID 签名下 Keychain 可用（实测）。
4. `audioEnabled` 时，AAC/Opus 解码器和 Opus 编码器必须能创建（NR:29-38）。
5. `NWListener` 进入 `.ready`。最多接受 8 个连接（NR:87）。
6. App 必须在前台：`didEnterBackground` 会调用 `stop()`（RVC:804-808），且 Info.plist 没有 `UIBackgroundModes`。

### 4.2 RTSP 服务器（`NativeReceiver.respond`，NR:181-254；解析器在 `Core/RTSP.swift`）

| 请求 | 前置条件（代码强制） | 处理 |
|---|---|---|
| `OPTIONS *` | — | 200；附带 `Public: OPTIONS, GET, POST, SETUP, RECORD, TEARDOWN`（RTSP.swift:71） |
| `GET/POST /info` | — | 返回 `CarPlayInfo.build` 的 binary plist |
| `POST /pair-setup` | 尚未加密 | `PairSetup.handle`（M1/M3/M5）。SRP-6a 3072 位，SHA-512，用户名 `Pair-Setup`，密码 `3939`（PairSetup.swift:8, 35, 50）。只接受 method 0 且无 flags（:79-81）。M5 完成后用 Keychain 保存控制端 Ed25519 公钥 |
| `POST /pair-verify` | 尚未加密 | X25519 + Ed25519（Pairing.swift:108-145）。未知控制端一律拒绝。M4 以明文发出，之后切换到 ControlCipher：ChaCha20-Poly1305，每帧 ≤16384 字节，以 2 字节 LE 长度作 AAD，nonce = 4 字节 0 + LE64 计数器 |
| `POST /auth-setup` | — | MFiSAP：请求为 33 字节（`0x01` + X25519 公钥）；响应为 `ephPk(32) \| BE32 len \| certificateChain \| BE32 len \| AES-128-CTR(ECDSA(SHA256(ephPk‖peerPk)))`，密钥/IV 为 `SHA1("AES-KEY"/"AES-IV"‖shared)[:16]`（MFiSAP.swift:11-28）。完成后置 `state.authenticated` |
| `SETUP`（无 `streams`） | 已加密 **且** 已 `authenticated` **且** 有 `mediaSecret` | 创建 timing（UDP）和 event 监听；回复 `{eventPort, timingPort, enabledFeatures:["viewAreas"]}`（CMS:87-96） |
| `SETUP`（`streams`） | 同上，且 event 监听已建立 | type 110 → 视频监听，回复 `{type, dataPort}`；type 100/101/102 且开启音频 → `CarPlayAudio`，回复 `{type, dataPort, controlPort, streamConnectionID}`。**音频关闭时收到音频流请求会抛错并断开连接**（CMS:40, 59-61） |
| `RECORD` | 已有 media | 200 |
| `POST /feedback` | — | 有音频时返回 `streams[{type, sampleRate, sampleTime, timestamp, streamConnectionID}]` |
| `POST /command` | 已加密 | 只记日志（`modesChanged` 会列出资源），返回 200 |
| `TEARDOWN` | — | 无 body：停止全部媒体；带 `streams`：只停指定类型（CMS:137-146） |
| 其他 | — | 501 |

- **请求顺序**：源码只通过上表的前置条件约束顺序。能通过的最短顺序是：`/info` →（控制端未知时）`/pair-setup`×3 → `/pair-verify`×2 →
  `/auth-setup` → `SETUP` → `SETUP(streams)` → `RECORD`。`/auth-setup` 也可能出现在 pair-verify 之前（以明文形式）。
  **真实 iPhone 的请求顺序未确认**。
- **请求处理方式**：每次只处理 1 个请求（`maximumRequests: 1`），这样在 pair-verify 的边界上可以把已缓冲的密文交给新 cipher（NR:157, 166-171）。
- **本项目的改动**（`docs/IOS_ARCHITECTURE.md` §4 第 14 步、§9b、§11）：选 H.265 时 `enabledFeatures` 前加 `"hevc"`；stream type 130 记录日志后跳过，
  不再抛错断开；`FLUSH` 回 200（不冲刷音频）；手机的 `/command`（控制连接与事件通道）统一由 `CarPlayCommand` 解析，`disableBluetooth` 见 `IOS_ARCHITECTURE.md` §6；
  RECORD 之后在事件通道发 `requestUI`；控制连接加 TCP keepalive 与活动看门狗（`IOS_ARCHITECTURE.md` §6「手机消失的检测」）。

## 5. 网络发现

| 服务 | 谁使用 | 方式 | TXT / 内容 | 代码 |
|---|---|---|---|---|
| `_airplay._tcp` | 接收端发布 | `NWListener.Service`，名称取 `configuration.name` | `deviceid`；`features`=`"0x%x,0x%x"`（`0x615653aee2` 的低/高 32 位，关闭音频时掩掉 `0x10004540a00`）；`flags`=`0x4`；`model`=`TDSCarKit1,1`；`srcvers`=`509.11`；`protovers`=`1.1`；`pi`=AirPlay 标识 UUID；`pk`=Ed25519 公钥 hex | NR:47-54；CarPlayInfo.swift:7 |

上游另发布 `_tds-carkit._tcp`（`NetService`，供 iPhone 的发送到 iPad 模式发现 iPad）并浏览 `_carplay-ctrl._tcp`（只记日志），还有一条实验性的 BLE 引导
（`BLEBootstrap.swift`：GATT 服务 `FC94` + 不加密的 L2CAP + OPACK，iOS 是否会按它连接未确认）。本项目都不包含，`NSBonjourServices` 只有 `_airplay._tcp`。

## 6. 媒体管线

### 6.1 视频

**协商（CMS:59-85）**：`SETUP` 中 stream type 110 携带 `streamConnectionID`，接收端建立 `MediaTCPListener`。
该监听只接受来自 RTSP 对端 IP 的连接（`MediaSockets.swift:28`），并在回复中给出 `dataPort`。

**线格式（`Core/ScreenStream.swift`）**：每条记录 = 128 字节头 + body。头中 0-3 字节为 LE 长度（上限 8 MiB），第 4 字节为类型。
- **类型 0（加密帧）**：ChaCha20-Poly1305。
  - 密钥 = `HKDF-SHA512(mediaSecret, salt "DataStream-Salt<connID>", info "DataStream-Output-Encryption-Key")`。
  - nonce = 4 字节 0 + LE64 计数器；AAD = 整个 128 字节头。
  - 明文是 4 字节 BE 长度前缀的 NAL 序列（或已是 Annex-B），解密后转成 Annex-B。
- **类型 1**：avcC 记录（可以带 `avcC` 标记），转成 Annex-B 形式的 SPS/PPS。
- **其他类型**：忽略。

**投递**：CMS `onVideo` → NR:192-197（`DispatchSemaphore(3)`，满时丢弃该访问单元）→ main → RVC:333-346。

**显示（`H264Surface.swift:27-99`）**：
- `AnnexB.units` 拆出 NAL，跟踪 SPS(7) 和 PPS(8)，据此创建 `CMVideoFormatDescription`。
- 其余 NAL 转成 4 字节长度前缀，构造无时间戳的 `CMSampleBuffer`，标记 `DisplayImmediately`。
- 送入 `AVSampleBufferDisplayLayer`，通过 `requestMediaDataWhenReady` 排队。
- 出现 layer 失败、积压达到 60 帧或超过 16 MiB 时，flush 并等待下一个 IDR（NAL 5）。

**注意**：H264Surface 的注释明确说丢弃任意 P 帧会损坏后续画面，但 NR 的信号量丢帧恰好会丢 P 帧；而且 TDS 没有任何请求关键帧的手段。
本项目去掉了信号量：积压超过约 1 s 才丢帧，且一直丢到下一个关键帧并经事件通道请求 `forceKeyFrame` / `requestUI`；显示层的积压上限随帧率变化，
并支持 H.265（`docs/IOS_ARCHITECTURE.md` §9b.2、§9b.4）。

### 6.2 音频（`App/CarPlayAudio.swift`、`Core/AudioStream.swift`）

- **建流**：每个流有 data 和 control 两个 UDP 端口，只接收对端 IP 的包，SO_RCVBUF 为 512 KiB（:8-43）。
  control 端口没有设置 `onPacket`，收到的包**全部忽略**（:87, 93）。
- **包格式**：
  - RTP 头 12 字节，第 0 字节为 0x80。
  - 密文位于 `[12, n-24)`，之后是 16 字节 tag，最后 8 字节是 LE nonce（实际 nonce = 4 字节 0 + 这 8 字节）。
  - AAD 为头部 `[4, 12)`；密钥用 `…-Output-…` 那一路 HKDF 派生。
  - 带 64 包的防重放窗口（AudioStream.swift:46-67）。
- **格式**（AudioStream.swift:19-35）：`0x400000`/`0x800000` → AAC-LC 44.1/48 kHz 立体声；`0x10000000`/`0x20000000`/`0x40000000` → Opus 16/24/48 kHz 单声道；
  其余按 PCM 位图解析（AudioStream.swift:10-12）。
- **解码**（:187-243）：
  - AAC 为裸 AU，经 AVAudioConverter 解码，magic cookie 写死。
  - Opus 用 Apple 自带的编解码器。
  - PCM 为大端 Int16，转为 Float32。
- **播放**（:95-155）：
  - 收到第一个包时设置 `AVAudioSession`：普通情况为 `.playback`；有麦克风时为 `.playAndRecord` + `.defaultToSpeaker`。
  - 预缓冲：AAC 180 ms，其他 40 ms；积压上限 2 s；欠载时暂停等待补足。
- **麦克风上行**（CMS:45-47；CarPlayAudio.swift:247-353）：
  - 触发条件：type 100，`audioType` 属于 `telephony`/`speechrecognition`/`default`，并且 `input==true` 或 `dataPort>0`。
    另外要求编码格式不是 AAC，且为单声道。
  - 采集 20 ms 帧，转成 PCM 或 Opus，由 `MicrophonePacketizer` 用 `…-Input-…` 密钥加密，
    组成 `[0x80, 100, seq, ts, 0×4] + 密文 + tag + nonce`，用 `NWConnection` UDP 发到对端的 `dataPort`。
- **feedback**：`CarPlayAudio.feedback` 在 receiver 队列上对音频队列做 `queue.sync`（:156-166），可能阻塞 RTSP 处理（CW 改为加锁，见 §9.2；本项目未改）。

### 6.3 触控 / HID

1. **坐标映射**（`H264Surface.swift:100-114`）：`touches.first`（**单点**）通过 `AVMakeRect` 把视图坐标映射到视频像素坐标
   （按解码后的尺寸，clamp 到 0…w-1 / 0…h-1）。began/moved 时 `down=true`，ended/cancelled 时 `down=false`。
2. **路由**：经 RVC:378-380 到 `NativeReceiver.touch`（NR:119-121），交给第一个有 media 的会话。
3. **报文**（CMS:115-125）：
   - 12 字节 report：`[0, tip, xL, xH, yL, yH, 1, 0, 0, 0, 0, 0]`，即两个"手指"槽、每槽 6 字节，第二槽固定为抬起。
     与 `CarPlayInfo.descriptor` 中的双指描述符对应（CarPlayInfo.swift:55-62）。
   - 包装成 binary plist `{"type":"hidSendReport","uuid":"2a2a2a2a","hidReport":…}`，
     作为 `POST /command RTSP/1.0` 在 event 通道上发送。
   - event 通道用 `Events-Salt` / `Events-Read|Write-Encryption-Key` 派生的 ControlCipher 加密。
   - 没有 event 通道时触控被**静默丢弃**。
4. **event 通道的入站请求**：一律回 200；入站的响应直接忽略（CMS:105-111）。
5. **`/info` 中的 HID 与显示声明**（CarPlayInfo.swift:8-28）：
   - 一个触摸屏 HID：`uuid 2a2a2a2a`，绑定 displayUUID。
   - 显示：`type 110`，`maxFPS 30`，`widthPhysical 180`，`features 8`，`primaryInputDevice 1`，一个全幅 viewArea。
     本项目的 `maxFPS` 与尺寸来自设置页的画质选项（`docs/IOS_ARCHITECTURE.md` §9b）。

### 6.4 时钟（`MediaSockets.swift:73-140`）

- **端口**：UDP，本地端口在首个 SETUP 的回复中给出。
- **对时**：对端 `timingPort ≠ 0` 时，每 1 s 发送一个 32 字节请求（第 1 字节 = 210），对端的 210 请求用 211 回复。
- **偏移**：只在 RTT < 1 s 时更新。`timestamp()` 的结果用于 `/feedback`。

### 6.5 线程模型

| 部件 | 所在队列 |
|---|---|
| 监听、RTSP、加密、媒体会话、视频 TCP、timing | `TDSCarKit.receiver`（串行） |
| 所有音频 socket 与解码 | 共享的静态 `TDSCarKit.audio`（`.userInteractive`） |
| 麦克风 | main |
| NetService、UI 回调 | main |

## 7. 身份文件与 deviceID

### 7.1 配件身份文件（不涉及任何密钥内容）

- **来源**：上游由 Xcode Run Script 把 `certificate.p7b`、`leaf.cer`、`private.x963` 拷进 `<App>.app/Identity/`（`project.pbxproj:256-269`），
  `ReceiverViewController.loadIdentity()`（RVC:625-637）从那里读取。本项目先找 `Documents/Identity/`，再找 bundle 的 `Identity/`
  （`IdentityFiles.locate()`，`docs/IOS_ARCHITECTURE.md` §7、`IOS_DEVELOPMENT.md`「配件身份文件」）。
- **构造 `AccessoryIdentity`**（`Core/AccessoryIdentity.swift:11-33`）：
  - 证书链不超过 64 KiB；`private.x963` 必须恰好 97 字节，经 `SecKeyCreateWithData` 生成 P-256 私钥；公钥用 `SecCertificateCopyKey(leaf)` 取得。
  - 构造时用 32 字节 `0x5A` 做一次签名并验签，自检私钥与证书是否匹配。
  - 日志只输出 "Certificate and private key match"，不输出任何密钥内容。
- **用途**：
  - iAP2：0xAA01 发送证书链，0xAA03 发送 `sign(challenge)`（SDP:118-122；本项目经 `AccessoryAuthenticator`，`docs/IOS_ARCHITECTURE.md` §7）。
  - AirPlay：`/auth-setup` 中的 MFiSAP 签名和证书链（`MFiSAP.swift:22-26`）。
  - 签名算法为 `.ecdsaSignatureRFC4754`，输出 64 字节原始 r‖s（测试 `ProtocolTests.swift:64`），且只接受 32 字节输入。
  - TDS 中 iPhone（iAP2）和 iPad（MFiSAP）**都**要持有身份文件；本项目两者都在 iPad 上，用同一份文件。

### 7.2 deviceID 的生成与用途

| # | 位置 | 用法 |
|---|---|---|
| 1 | `ReceiverConfiguration.swift:61-69` | 生成：6 个随机字节（`SecRandomCopyBytes`），首字节 `(b\|0x02)&0xFE`（本地管理、单播），格式化为大写 `XX:XX:XX:XX:XX:XX`，持久化到 UserDefaults `receiverDeviceID` |
| 2 | SDP:125 → AM:25-26, 34-35 | 0x1D01 组 17（"Bluetooth"）的 param 3：6 字节 MAC |
| 3 | SDP:66-67 → AM:50 | 0x4301 param 3：deviceID 字符串 |
| 4 | NR:49 | `_airplay._tcp` TXT `deviceid` |
| 5 | `CarPlayInfo.swift:25-26` | `/info` 中的 `deviceID` 和 `bluetoothIDs: [deviceID]` |

上游另把它用作 CoreAccessories 连接的 identifier、`_tds-carkit._tcp` TXT、BLE 引导的 `authSerial`；发送到 iPad 模式下 iPhone 直接用 iPad TXT 里的值。这些路径本项目不包含。

### 7.3 本项目的取法

TDS 让上表所有字段取同一个值，但这个 MAC 背后**没有真实蓝牙链路**。本项目的 iAP2 跑在 ESP32 的真实 BT Classic 链路上，取法是：
0x1D01 组 17 的 MAC = ESP32 的 BD_ADDR（`bluetoothAddressPolicy = .adapterLocalAddress`，取不到时回落为 deviceID）；0x4301 的 deviceIdentifier、TXT `deviceid`、
`/info` 的 `deviceID` / `bluetoothIDs` = iPad 自己的持久 deviceID（`ReceiverConfiguration.persistentDeviceID`）。这种拆分被 iPhone 接受（实测，
`docs/PROTOCOL_DIFF.md` §5.7、§11 H1）；`bluetoothIDs` 改用 ESP32 BD_ADDR 是否更好见 `docs/SHOWCASE_NOTES.md` P2-2。

## 8. 平台依赖

上游的私有 API 只在 `App/DirectAccessoryTransport.m`（`ACCTransportClient`，经 `NSBundle load` 与 `objc_msgSend` 调用）；CW 另有
`App/TDSCarKitVolumeControl.m`（私有 `AVSystemController`）。接收端只用公开 API，也不需要特殊 entitlement。本项目不使用私有 API 与 entitlement
（`docs/IOS_ARCHITECTURE.md` §10）；上游依赖 Xcode 的部分（单模块编译、桥接头、Info.plist 变量、Run Script）在 SwiftPM / xtool 下的处理，
以及协议库各文件在 Linux 上的编译情况，见 `docs/IOS_DEVELOPMENT.md`。

## 9. CarWithin 差异

### 9.1 未改动（逐文件 diff 核对）

- Core：`IAP2.swift`、`AccessoryMessages.swift`、`MFiSAP.swift`、`Pairing.swift`、`PairSetup.swift`、`RTSP.swift`、
  `AudioStream.swift`、`OPACK.swift`、`BLEFrame.swift`、`AnnexB.swift`、`Vendor/BigInt` 全部未变。
- `DirectAccessoryTransport.m` 只改了一条错误文案；`.h` 未变。
- **结论：CW 中没有可以借鉴的 iAP2 链路层或认证改进。**

### 9.2 媒体侧改进（路径均指 CW）

本项目不复制 CW 代码（§9.4）；「本项目」列的「已有」都是依据 Showcase、PlayPort 或标准的独立实现。

| 主题 | CW 位置 | CW 的做法 | 本项目 |
|---|---|---|---|
| 首帧恢复 / forceKeyFrame | `App/CarPlayMediaSession.swift:209-231`、`:289-291` | 视频和 event 通道都连上后 2 s / 再 3 s 仍无首帧，经 event 通道发 `{"type":"forceKeyFrame"}`；注释称 CarPlay 只在开流时发一个关键帧（未确认） | 已有：RECORD 后发 `requestUI`，等关键帧时发 `forceKeyFrame`（`docs/IOS_ARCHITECTURE.md` §4 第 14 步、§9b.2） |
| 显示背压与关键帧请求 | `App/NativeReceiver.swift:13-16, 47-51, 535-594, 814-842` | 用「跳到下一关键帧并请求关键帧」代替 TDS 的信号量丢帧；请求节流 250 ms，最多重试 8 次 | 已有（同上） |
| 解码失败恢复 | `App/H264Surface.swift:46-79` | 监听 `FailedToDecode` 与 `RequiresFlushToResumeDecodingDidChange`，flush 后等关键帧 | 已有：渲染层失败或需要 flush 时清空并等关键帧、请求 `forceKeyFrame` |
| 配置记录容错、HEVC | `Sources/TDSCarKitCore/ScreenStream.swift:50-60, 73-80, 120+`；`VideoCodec.swift` | 允许只有头部的配置记录；`finish()` 区分 EOF 时是否残留半条记录；HEVC（`hvcC`、`hevcInfo`、`enabledFeatures:"hevc"`） | HEVC 已有（`IOS_ARCHITECTURE.md` §9b.4）；配置记录容错未采用 |
| 音频不阻塞 RTSP 队列 | `App/CarPlayAudio.swift:56-57`、`:209-230`、`:232` | 延迟创建 AVAudioEngine（注释称 SETUP 时创建会因路由切换阻塞数秒，未确认）；feedback 改用锁；stop 改为异步 | 未采用（§6.2） |
| TCP_NODELAY | `App/MediaSockets.swift:51` | 降低触控 HID 小包的延迟 | 已有：事件通道 `TCP_NODELAY` + 语音级 QoS（`docs/SHOWCASE_NOTES.md` §6.2） |
| Keychain -34018 回退 | `App/AirPlayCredentials.swift:5-24, 51-55` | 无 Keychain 权限时 Wi-Fi 密码只存内存 | 未采用：免费 Apple ID 签名下 Keychain 可用（实测） |
| 身份导入 Keychain | `Sources/TDSCarKitCore/AccessoryIdentity.swift:11-40`；`App/AccessoryIdentityStore.swift` | 从 `Documents/IdentityImport` 导入 Keychain 并删除暂存文件 | 未采用：本项目直接读 `Documents/Identity/`（§7.1） |
| 多点触控与 HID 键 | `App/CarPlayInfo.swift:8-19, 109-166`；`App/CarPlayControls.swift:47` | 双指（地图缩放）；旋钮、媒体键、电话键 | 未采用（单点触控） |
| `/info` 字段调整 | `App/CarPlayInfo.swift:23-27, 41-47, 58` | maxFPS 30-60；可配 widthPhysical；`uiAppearanceMode`；`extendedFeatures` | maxFPS 30 / 60 已有（设置页）；其余未采用 |

CW 对 `SameDeviceProbe` 的超时修正（已认证、已识别时不再因 20 s 超时结束）只涉及本项目不包含的同机模式。

### 9.3 忽略

CW 中与 iPad 接收端无关的部分：摩托车 / 仪表输出、CarLife（AGPL）等其他投屏与中继、BMS、浏览器投屏、Widget / Live Activity / AppIntents、
`BackgroundKeepAlive`（静音音频保活）、`TDSCarKitVolumeControl.m`（私有 API）等。

### 9.4 许可注意

- **CW 的声明**：`README.md:267` 写明"完整组合程序按 AGPL-3.0-only 分发。原有 GPL-3.0-or-later 代码及第三方组件保留各自许可"；
  根目录 `LICENSE` 是 AGPL-3.0 全文。
- **共享文件**：仍带 `SPDX-License-Identifier: GPL-3.0-or-later` 的有 `CarPlayAudio`、`CarPlayInfo`、`CarPlayMediaSession`、`ScreenStream` 等。
- **无 SPDX 头的文件**：`NativeReceiver`、`H264Surface`、`MediaSockets`、`AirPlayCredentials`、`SameDeviceProbe`、
  `AccessoryIdentityStore`、`VideoCodec`、`CarPlayControls`。CW 对这些文件所做修改的许可**未确认**。
- 直接引入 AGPL-3.0-only 代码会使整个 App 必须满足 AGPL，所以本项目不引入 CW 代码，需要的功能按 TDS / PlayPort / Showcase 的依据自行实现。

## 10. 许可证与第三方清单

本项目完整的第三方声明见 `THIRD_PARTY_NOTICES.md`。

| 组件 | 许可 | 位置 / 说明 |
|---|---|---|
| TDS Car Kit | `LICENSE` 为 GPL-3.0 全文；README 写作 GPL-3.0-or-later | 本项目据此按 GPL-3.0-or-later 分发 |
| BigInt v5.4.0（attaswift，commit `88071df`） | MIT | `Sources/TDSCarKitCore/Vendor/BigInt`（22 个文件，未修改）；许可证在 `ThirdParty/BigInt-LICENSE.md` |
| PlayPort / DiPlay / xcertplay 的移植部分 | GPL-3.0（以 GPL-3.0-or-later 分发） | MFiSAP、Pairing、PairSetup、ScreenStream、CMS、CarPlayInfo、MediaTiming、AudioStream、CarPlayAudio（`THIRD_PARTY_NOTICES.txt:1-25`） |
| 配件身份文件 | 不在源码许可范围内 | 放在 `.local/`，被 `.gitignore` 排除（TDS `.gitignore` 也排除 `*.p7b *.cer *.x963`） |
| 外部 SwiftPM 依赖 | 无 | `Package.swift` 没有 `dependencies` |
| CarWithin | 组合程序为 AGPL-3.0-only；另含 MIT/Apache/AGPL 等多种第三方许可 | 见 §9.4 |
