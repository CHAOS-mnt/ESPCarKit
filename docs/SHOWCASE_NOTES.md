# SHOWCASE_NOTES — 以 Showcase 为参照检查我们的无线 CarPlay 接收端

## 0. 来源、许可与引用约定

| 项 | 内容 |
|---|---|
| 参照项目 | Showcase，https://github.com/amineross/showcase |
| 提交 | `ce9d1d50758f67307deb3f00c901a8e82894930c` |
| 许可 | `LICENSE` 为 GPL-3.0 全文；`README.md:223` 声明 GPL-3.0-or-later。我们是 GPL-3.0-or-later，**可以带署名改写其逻辑**（改写处注明出处，如 `Adapted from Showcase (amineross/showcase@ce9d1d5), GPL-3.0-or-later`） |
| 运行环境 | **仅越狱设备**：接收端是越狱 iPhone/iPad，用捆绑的 BTstack 接管本机蓝牙、用本机 Personal Hotspot 当 AP（`README.md:58`、`README.md:82`、`REQUIREMENTS.md:9-12`） |

引用约定：Showcase 的路径相对其仓库根目录（如 `source/carplay_services.m:5445`），行号指上述提交。「我们」一侧用类型 / 方法名指代，
`NativeReceiver`、`CarPlayMediaSession`、`MediaSockets`（`MediaTCPListener` 等）、`H264Surface`、`CarPlayInfo`、`WirelessBridgeCoordinator` 在 `ios/Sources/CarPlayApp/`，
`WirelessMessages`、`WirelessCarPlaySession`、`IAP2LinkConfiguration`、`IAP2LinkEngine`、`BootstrapRecoveryPolicy` 在 `ios/Packages/WirelessCarPlay/Sources/WirelessCarPlay/`。
「源码中未见」= 在该提交里找不到对应实现；「推断」= 根据代码做的推理，没有源码或实测直接证明。本文不含任何密钥材料。
我们的当前设计以 `docs/IOS_ARCHITECTURE.md` 为准；本文只保留 Showcase 的事实、与我们的差异和尚未采用的建议（§8）。

### 0.1 Showcase 依赖私有 API / entitlement 的技术（我们的免费签名侧载 App 不能用）

| 技术 | Showcase 证据 | 能否移植 |
|---|---|---|
| 卸载 `bluetoothd`、用 BTstack 直接驱动本机蓝牙控制器（HCI/RFCOMM/SDP） | `source/Showcase.m:4732-4752`（`launchctl unload`）、`source/ent_btdaemon.xml:13-21`（`com.apple.bluetooth.control`、`AppleBluetoothModule.user-access`）、`source/ent_bt.xml:10-14` | 否。我们的蓝牙在 ESP32 上，不需要 |
| 用设备自身的 BAA（Basic Attestation）证书做 iAP2 认证与 MFi-SAP | `source/carplay_bt.m:300-318`、`source/carplay_services.m:327-360`、`source/ent_svc.xml:10-18`（`mobileactivationd.*`、`com.apple.security.attestation.access`） | 否。我们用配件身份文件（`docs/IOS_ARCHITECTURE.md` §7） |
| 自动开关 Personal Hotspot、设置可发现状态、开关 Wi-Fi 电源 | `source/Showcase.m:1417-1456`（`MISManager`、`WiFiManagerClientSetMISDiscoveryState`、`WiFiManagerClientSetPower`）、`source/ent_app.xml:17-20` | 否；我们用现有局域网，也不需要 |
| 会话期间把本机从其他 Wi-Fi 断开（Dedicated radio） | `source/Showcase.m:1242-1275`（`WiFiDeviceClientDisassociate`） | 否 |
| 首帧后把 `awdl0`/`llw0` 置 down，每 10 s 重申 | `source/Showcase.m:1561-1629`、`source/Showcase.m:4295-4316`（`SIOCSIFFLAGS`，需 root） | 否（只能建议用户关掉 iPad 的 AirDrop，推断有类似效果） |
| `SO_TRAFFIC_CLASS` | `source/carplay_services.m:2101-2103` | 推断为私有 socket 选项；`SO_NET_SERVICE_TYPE`、`IP_TOS` 是公开的，可用 |
| setuid root 辅助进程、`platform-application`、`no-sandbox` | `source/ent_*.xml`、`source/Showcase.m:4358-4362` | 否 |

可直接借鉴的都是普通 BSD socket / Network / DNS-SD / AVFoundation 用法：TCP keepalive 参数、`TCP_NODELAY`、`SO_RCVBUF`、`IP_TOS`、`SO_NET_SERVICE_TYPE`、`DNSServiceBrowse/Resolve`、`AVSampleBufferDisplayLayer` 的 `DoNotDisplay`、AirPlay 层的 RTSP 处理逻辑。

---

## 1. 检测 AirPlay 会话已经消失

### 1.1 Showcase 的做法（逐个信号）

| 信号 | Showcase 怎么用 | 证据 |
|---|---|---|
| RTSP 控制连接的内核 TCP keepalive | **唯一的「手机消失」探测手段**。注释明确写着「iPhone 离开 Wi-Fi 时从不关闭连接」，所以 idle 10 s 后开始探测、每 3 s 一次、3 次不回即断：最坏约 10 + 3×3 = **19 s**（从最后一次被 ACK 的流量算起） | `source/carplay_services.m:5445-5452` |
| 控制连接上的应用层静默 | **不作为断开条件**。`SO_RCVTIMEO` 设 600 s，但加密阶段（pair-verify 之后）收超时返回 `-2`，只打印 "Encrypted channel idle, still alive" 后继续读；只有未加密阶段 600 s 无数据才断 | `source/carplay_services.m:5440-5443`、`:5459-5463`、`:736-737`（`-2`）、`:5514-5522` |
| `/feedback` 节奏 | 只在注释里作为前提：「会话期间 iPhone 每 2 s POST 一次 /feedback」——也就是说正常会话里控制连接永远不会空闲 10 s，keepalive 探测只在手机真不见时才触发。**没有对 /feedback 设超时** | `source/carplay_services.m:5446-5447`；处理函数 `:5240-5291` |
| 控制连接结束（FIN、RST、keepalive 超时、recv 出错） | 加密会话的控制连接一结束，`carplay_services` 进程就 `exit(0)`；App 端 IPC 断开，若此前处于 Active（已出首帧）就标记 `restartAfterStop` 并 `stopFlow` → 自动 `startFlow` | `source/carplay_services.m:5562-5569`；`source/Showcase.m:5546-5556`、`:4756-4809` |
| 事件通道（event port）关闭 | **不当作会话结束**：只 `close` 并回到 `accept` 等下一个连接。事件 socket 只开 `SO_KEEPALIVE`（系统默认计时）+ `SO_RCVTIMEO` 120 s（超时同样 `-2` 继续） | `source/carplay_services.m:2729-2749`、`:2796-2800` |
| 视频（screen）socket | `select` 250 ms 循环无限等；只有 `recv<=0` 才结束线程，线程结束也不结束会话 | `source/carplay_services.m:2971-3002`、`:4394-4400` |
| 计时通道（UDP 210/211） | RECORD 后每 2.5 s 发一次 NTP 请求，回包只计数，**没有超时** | `source/carplay_services.m:4525-4549`、`:2644-2672` |
| keepAliveLowPower 的 UDP keepalive 端口 | 只原样回显，不计时 | `source/carplay_services.m:2813-2844`、`:4649-4652` |
| 显式 `TEARDOWN` | 带 `streams` 的只停对应音频；不带的停全部音频和计时维护，回 200，**不关连接**（之后由手机关连接 → 上面的 exit 路径） | `source/carplay_services.m:4952-5009` |
| iAP2 消息（0x4E0D availability 等） | 会话期间根本没有 iAP2：收到手机的 `disableBluetooth` 命令后整个蓝牙栈被卸掉；0x4E0D 只打日志 | `source/carplay_services.m:5192-5196`、`source/Showcase.m:4717-4753`、`source/carplay_bt.m:1048-1094` |
| 热点客户端离开 | 源码中未见（不监听 hostapd/station 事件） | — |
| 区分「无音频 / 屏幕空闲 / 锁屏 / 通话」与「手机不在」 | 源码中未见。不需要区分，因为它只认 TCP 层的可达性 | — |

关键代码（`source/carplay_services.m:5445-5452`）：

```c
/* TCP keepalive. An iPhone that leaves Wi-Fi never closes the
 * connection, so probe after 10 s of silence and give up after 3 misses.
 * The iPhone posts /feedback every 2 s while a session runs. */
int yes = 1, idle = 10, interval = 3, count = 3;
setsockopt(c, SOL_SOCKET, SO_KEEPALIVE, &yes, sizeof(yes));
setsockopt(c, IPPROTO_TCP, TCP_KEEPALIVE, &idle, sizeof(idle));
setsockopt(c, IPPROTO_TCP, TCP_KEEPINTVL, &interval, sizeof(interval));
setsockopt(c, IPPROTO_TCP, TCP_KEEPCNT, &count, sizeof(count));
```

### 1.2 我们

见 `docs/IOS_ARCHITECTURE.md` §6「手机消失的检测」（`NativeReceiver` 的 `keepaliveIdle` … `requestGapLogThreshold`；`watchdogLateThreshold` 5 s、`eventCloseActivityMargin` 0.5 s、`requestGapLogThreshold` 5 s 等取值也在那里）。事件通道 socket 另开 `SO_KEEPALIVE`（系统默认计时）、
`TCP_NODELAY` 与语音级 QoS（`MediaTCPListener` 的 `lowLatency`）；视频 socket 没有 keepalive，也没有超时。

### 1.3 对比与结论

| 维度 | Showcase | 我们 |
|---|---|---|
| 主判据 | 内核 keepalive 10/3/3 ≈ 19 s | 同一组 keepalive（取自 Showcase），另设连接丢弃时间 15 s |
| 未 ACK 数据在途时 | keepalive 不生效，改由重传计时器决定（Darwin 默认可达分钟级）。推断：极少数「手机刚收到请求就消失」的时序下 Showcase 会远慢于 19 s | 连接丢弃时间 15 s 覆盖此情形 |
| 应用层静默 | 从不作为断开条件 | 只作兜底：RECORD 后**任一通道** 30 s 无入站活动才关闭；从不只凭控制连接静默关闭，所以不依赖「每 2 s 一次 /feedback」 |
| 事件通道关闭 | 不算结束 | RECORD 后事件通道关闭且 6 s 内任何通道都无活动才关闭（3 个 /feedback 周期；无 Showcase 依据） |

注意 `keepAliveLowPower`：Showcase 在 `/info` 里设 `YES`（`source/carplay_services.m:1119`）并在 SETUP 回 `keepAlivePort`（`:4649-4652`），而注释仍说 /feedback 每 2 s 一次；
我们设 `false`（`CarPlayInfo.build`）。推断：开启低功耗 keepalive 不会停掉 /feedback，但**如果以后改成 `true`，必须重新验证依赖 /feedback 节奏的 6 s 规则**。

---

## 2. 「像车一样」自动重连

### 2.1 Showcase 的做法

| 环节 | 做法 | 证据 |
|---|---|---|
| 会话结束后由谁发起 | 接收端（「车」）。会话结束 → 服务进程退出 → App 若曾 Active 则 `stopFlow` 后立刻 `startFlow`：重开热点、重启 BTstack 辅助进程、整套重新引导 | `source/Showcase.m:5546-5556`、`:4756-4809`（`restart && state==Idle && baaReady && 没有弹出的界面` 时调 `startFlow`）、`:4181-4201` |
| 蓝牙侧 | 记住「最后一次通过认证（0xAA05）」的 iPhone 地址（持久化到文件）；蓝牙就绪 1 s 后开始「寻呼」：SDP 查询手机的 iAP2 服务 UUID → `rfcomm_create_channel` 主动开 RFCOMM → 检测序列 → SYN → 识别 → 认证 → 0x5702/0x5703 → 0x4E0E。注释：「车会主动寻呼它认识的手机，手机自己不会重连」 | `source/carplay_bt.m:161-176`、`:439-489`、`:942`（AA05 时 `save_last_iphone`）、`:414-415`、`:1432-1448` |
| 重试节奏 | 固定 `PAGE_RETRY_MS = 10000`（10 s）：SDP 找不到、RFCOMM 打开失败、RFCOMM 关闭、ACL 断开都排下一次寻呼。**无退避、无上限** | `source/carplay_bt.m:166`、`:1374-1379`、`:1443-1447`、`:1455-1460`、`:1474-1478` |
| 是否复用旧 iAP2 链路 / 重发 0x4301 | 否。会话期间蓝牙已被卸掉（`disableBluetooth` → handoff），重连一律是新 RFCOMM + 全新引导。0x4301 在生产构建里**根本不发**（`SHOWCASE_ENABLE_4301 0`），也不等 0x4300 | `source/carplay_bt.m:103-112`、`:831-838`、`:1019-1041`；`source/Showcase.m:4717-4753` |
| Wi-Fi 侧等手机回来 | 引导完成后，`_carplay-ctrl._tcp` 连接线程每 1 s 解析并探测一次手机的控制服务，**无限期**等手机上网；见到 `ECONNREFUSED`（主机在线、端口过期）后进入 10 轮 × 3 次、间隔 2 s 的重解析/连接 | `source/carplay_services.m:5874-5966`、`:185-187` |
| Wi-Fi 交接卡住 | 只有诊断：post-transport 0x5703 发出 15 s 后仍未进入网络阶段就打印「STUCK」，不重置 | `source/carplay_bt.m:642-671` |
| 启动即连 | 「Start CarPlay Automatically」：每次启动、BAA 就绪后自动 `startFlow` 一次 | `source/Showcase.m:4151-4167` |
| 用户主动结束时如何不再邀请 | 只有接收端的 Stop 按钮（`stopFlow` 时 `restartAfterStop` 为 NO）。**手机端结束 CarPlay（包括用户在手机上断开）与「手机离开」不作区分**：只要此前 Active 就重启并重新寻呼——源码中未见任何「用户意图」判断；连接期间失败（非 Active）则不重启 | `source/Showcase.m:5548-5556`、`:4756-4758` |
| 网络变化 | 只用于在 BAA 获取失败后重试认证，5 s 节流 | `source/Showcase.m:3425-3438` |

### 2.2 与我们的对比

我们的规则见 `docs/IOS_ARCHITECTURE.md` §6（自动恢复 `BootstrapRecoveryPolicy`、「CarPlay 期间保持蓝牙」）。

| 情形 | Showcase | 我们 |
|---|---|---|
| 会话结束后多久重新邀请 | 立即全流程重启，蓝牙就绪后 1 s 寻呼（推断：总计几秒到十几秒） | 控制连接全关 4 s 后放行；会话期间手机发过 0x4300 则立即在原链路上回 0x4301（不寻呼），否则 5 s 后重置 RFCOMM 一次 |
| 手机不在蓝牙范围 | 每 10 s 寻呼一次，永不放弃 | 会话进行中（Connect 之后）RFCOMM 自动连接 3 s 起翻倍、上限 30 s，不放弃（`RfcommAutoConnectPolicy`） |
| 链路健康、手机不来连 AirPlay | 不重置，无限期等手机上 Wi-Fi（只打 STUCK 日志） | StartSession 后 75 s 无 RTSP → 重置；引导 30 s 无进展 → 重置；连续重置间隔 20 s 起翻倍、上限 120 s，8 次后放弃 |
| iAP2 链路死亡 | 对端 RST：500 ms 后在**同一条 RFCOMM** 上重发 SYN（`source/carplay_bt.m:1272-1278`）；RFCOMM/ACL 断开 → 10 s 后寻呼 | 2 s 后重置 RFCOMM |
| AirPlay 期间的蓝牙 | 按 `disableBluetooth` 卸掉蓝牙栈 | 不照做，RFCOMM 与 iAP2 链路保持（§3.3） |
| 用户意图 | 只有本地 Stop | 本机 Disconnect / 停止；手机端结束同样会被重新邀请 |

要点：Showcase 的「像车一样」本质是 **(a) 车端主动开 RFCOMM（对已知手机永远重试）+ (b) 链路健康时耐心等待，不反复拆链**。我们的 (a) 由 ESP32 的 RFCOMM 自动连接承担；
(b) 上，75 s / 30 s 规则 + 8 次上限会在「手机蓝牙连着但 Wi-Fi 关着」时反复拆链、最终放弃（手机一侧关闭 RFCOMM、下一次 Connect、AirPlay 会话建立或桥设置变更才清除），而 Showcase 会一直挂着等（见 P1-6）。

---

## 3. iAP2 细节

### 3.1 链路层

| 项 | Showcase | 我们（本端通告的参数；实际生效的取手机 SYN 的值） |
|---|---|---|
| SYN 参数 | version 1、maxOutstanding 5、maxPacketLength 2048、retransmitTimeout 1500 ms、cumulativeAckTimeout 73 ms、maxRetransmissions 30、maxCumulativeAcks 3（`source/carplay_bt.m:506-512`） | 4、0xFFFF、4000 ms、500 ms、4、3 |
| 会话声明 | id 1 control v2、id 3 EA v1（`:510-511`） | id 10 control v2、11 EA v1、12 文件传输 v2 |
| 检测序列 | `FF 55 02 00 EE 10`，RFCOMM 打开 100 ms 后发，每 1 s 重发、最多 10 次（`:159`、`:1468-1471`、`:907-910`） | 每 1000 ms 重发 |
| 初始 PSN | 随机 1..254（`:1264-1267`） | 固定 99 |
| ACK | 每个带负载的包立即单独 ACK（`:1290-1293`、`:500-504`） | 延迟 / 累积 ACK，计时与包数取手机 SYN 的参数（本端通告 500 ms / 3） |
| 自身重传 | 源码中未见（发出即 PSN+1，无重传队列，`:522-539`）。推断：作者认为 RFCOMM 本身可靠 | 有：超时与次数取手机 SYN 的参数，超时下限 100 ms（本端通告 4000 ms / 4 次） |
| RST | 500 ms 后换新 PSN 重发 SYN，链路不拆（`:1272-1278`） | 链路 dead → 2 s 后换 RFCOMM 会话 |
| EAK（0x20） | 源码中未见（只处理 0x10 RST、0xC0 SYN-ACK、0x40 ACK/数据，`:1270-1301`） | 已实现，语义依 PlayPort（未证实） |
| 链路 keepalive / sleep | 源码中未见 | — |

### 3.2 识别（0x1D01）

| 参数 | Showcase（`source/carplay_bt.m:679-777`） | 我们（`WirelessMessages.identificationInformation`） |
|---|---|---|
| 0–5 字符串 | 名称、"RL-100"、"RoadLink Labs"、序列号、"1.0"、"1.0" | 同结构，值不同 |
| 6 发送消息 | `AA01 AA03 4E01 5703 EA03`——**不声明 0x4301**；注释称 iPhone 16 Pro / iOS 18 在 msgs_sent 含 0x4301 时拒绝识别，且 0x4300/0x4301 必须成对（`:690-707`） | `AA01 AA03` +（订阅时）`5000 5002 5200 5203 AE00 AE02 4157 4159 4154 4156` + `4301 5703` |
| 7 接收消息 | `AA00 AA02 AA04 AA05 5702 4E0B 4E0D 4E0E EA00 EA01` | `AA00 AA02 AA04 AA05 EA00 EA01` + 订阅回复 + `4300 4E0D 4E0E 5702` |
| 10 EA 协议组 | `{0:id=1, 1:"com.apple.carplay", 2:match=0}`（`:728-735`） | `{0, 1:"com.shilapi.xcertplay", 2}` |
| 12/13 语言 | "en" / ["en"]（列表末尾多一个 NUL，`:737-741`、`:238-254`） | 同类 |
| 17 蓝牙传输组 | `{0:u16 0, 1:"RoadLink BT", 2:void, 3:本机 BD_ADDR}`，无 4/5（`:743-755`） | `{0,1,2,3, 4:传输名, 5:void}` |
| 24 无线 CarPlay 传输组 | `{0:u16 1, 1:"RoadLink WiFi", 2:void, 4:void}`（`:764-772`） | `{0, 1:SSID, 2:void, 3:u16 transportId, 4:void, 5:void}` |
| 30 路线引导 | 源码中未见 | 有（可关） |

我们声明了 0x4300/0x4301 且实测能用，与 Showcase 注释的「iOS 18 拒绝」相矛盾。推断：拒绝与否还取决于其他组（例如我们的组 24 带 SSID 和 transportId）。这是一个风险提示：如果某台手机 0x1D03 拒绝了参数 6/7，Showcase 的消息表是一个已知可用的备选（P2-12）。

### 3.3 引导消息

| 消息 | Showcase | 我们 |
|---|---|---|
| 0x1D02 之后 | 发 0x4E01 BluetoothComponentInformation `{0:u16 0}`（`source/carplay_bt.m:952-956`、`:782-788`） | 不发 |
| 0x5702 | 0x4E0E 之前收到 → 发「pre-transport」0x5703；之后收到 → 再发一次「post-transport」；总上限 5 次（`:990-1017`、`:73`、`:580-586`） | 上限：transport 前 5、后 2 |
| 0x5703 参数 | `1:SSID, 2:密码, 3:u8 安全类型(2=WPA/WPA2)`；`4:信道` 与 `5:BSSID` 只在调试宏打开且值已知时才带，**生产构建两者都不发**（`:570-640`、`:65-71`） | `0:BSSID(可选), 1:SSID, 2:密码, 3:安全类型, 4:信道`，信道恒发 0，不发 BSSID（`WirelessMessages.accessoryWiFiConfiguration`） |
| 0x4E0E | 再发一次 0x5703 并（若启用）发 0x4301（`:1097-1151`）；解析为 `{0:u16 组件 ID, 1:传输标识字节}`（`:1108-1120`，标签是作者的推测） | 解析为 `{0:str 蓝牙 MAC, 1:str USB 标识}`（`WirelessMessages.deviceTransportIdentifiers`）——两边对参数 0 的类型理解不同，均未证实 |
| 0x4E0D | 参数 0 当作 0..5 的状态枚举打印（Idle/Connecting/Connected/Error/Disconnecting/Disconnected，名称是作者的推测）；=1 时置 `connecting_seen`；不据此拆会话（`:1048-1094`） | 只接受 0/1，其他值抛错（只记日志，不影响流程）（`WirelessMessages.wirelessCarPlayAvailability`） |
| 0x4300 / 0x4301 | 0x4300 只打印；0x4301 默认禁用。启用时布局：`1:{0 SSID,1 密码,2 信道(可选),3 链路本地 IPv6}`、`2:u32 端口`、`3:设备 ID`、`4:pk 十六进制`、`5:srcvers`（`:790-895`） | 每次 0x4300 都回 0x4301：组 1 另含 `4:u8 安全类型`、IP 为 IPv4（`WirelessMessages.carPlayStartSession`） |
| EA00 → EA03 | 回 `EA03 {0:u16 会话 ID, 1:u8 0=OK}`（`:1167-1207`） | 声明接收 EA00 但不回 EA03 |
| 订阅（NowPlaying / Power / CallState / Communications / RouteGuidance） | 源码中未见（不声明、不发送） | `playPortWireless` 下发送五条 Start*Updates（`WirelessMessages.subscriptions`） |
| 0x4E0B DeviceTimeUpdate | 声明接收，只打印（`:1043-1045`） | 未声明 |
| AirPlay 期间的蓝牙链路 | 收到 `disableBluetooth` 即杀 BT 辅助进程、卸载 BTstack，之后忽略手机的蓝牙重连、不再寻呼；作者理由：留着蓝牙会让本机 combo 芯片分 2.4 GHz 空口、造成视频卡顿（`source/carplay_services.m:5192-5196`、`source/Showcase.m:4717-4753`、`source/carplay_bt.m:475`、`:1357-1359`） | 不照做，RFCOMM 与 iAP2 链路在 CarPlay 期间保持（`docs/IOS_ARCHITECTURE.md` §6「CarPlay 期间保持蓝牙」）；Showcase 的理由（2.4 GHz 空口共存）在我们这里未确认 |

---

## 4. AirPlay / RTSP 细节

### 4.1 `/info`

| 字段 | Showcase（`source/carplay_services.m:1084-1400`） | 我们（`CarPlayInfo.build`） |
|---|---|---|
| `features` | `0x2104040280`（启用 HomeKit 配对时 `0x6104040280`）（`:1091`；TXT `:235-236`） | `0x615653aee2`（音频关时去掉若干位） |
| `model` / `sourceVersion` / `protocolVersion` | `AirPlayGeneric1,1` / `509.0` / `1.1`（`:126`、`:184`、`:1101`） | `TDSCarKit1,1` / `509.11` / 无（TXT 有 `protovers`） |
| `statusFlags` | 4（`:1105`） | 4 |
| `bluetoothIDs` | **接收端自己蓝牙控制器的 BD_ADDR**，与 iAP2 识别组 17 的地址相同（`:1106-1117`；来源 `source/carplay_bt.m:1316-1333`） | `[config.deviceID]`，即 iPad 的 AirPlay deviceID，而识别组 17 用的是 ESP32 的 BD_ADDR |
| `keepAliveLowPower` / `keepAliveSendStatsAsBody` | `YES` / `YES`（`:1119-1120`） | `false` / `false` |
| `extendedFeatures` | `["vocoderInfo"]`（`:1129`） | 无 |
| `mainBufferedInfo` | 接收端音频模式下 `{}`（启用类型 103）（`:1136-1137`） | 无 |
| OEM 图标 | `oemIcon`、`oemIconLabel`、`oemIconVisible`、`oemIcons[{120×120, prerendered}]`（`:1153-1205`） | 无 |
| 其他 | `limitedUI NO`、`nightMode NO`、`OSInfo`、固件/硬件版本、`initialVolume -20`、`macAddress`（`:1124-1128`、`:1206`、`:1375`） | 无；选 H.265 时另有 `hevcInfo` |
| `modes.resources` | MainScreen：Take、优先级 **500**（UserInitiated）；MainAudio：接收端音频时 100，发送端音频时 500（`:1231-1246`）；无 `appStates` | MainScreen/MainAudio 都是 100，另带 `unborrowConstraint` 与 `appStates` |
| `displays` | `widthPixels/heightPixels` 按屏幕比例选、`physical 0/0`、`maxFPS` 30 或 60、`features 0x08`、`primaryInputDevice 1`、`overscanned NO`（`:1249-1261`） | 尺寸与 `maxFPS`（30 / 60）来自设置页（`docs/IOS_ARCHITECTURE.md` §9b）、物理宽 180 mm、`viewAreas`+`safeArea` |
| `audioFormats` | 无线表：100 default Opus 收发、101 Opus、102 media AAC-LC、103 media AAC-LC、100 alert/telephony/speechRecognition Opus（`:1263-1345`） | 另含 compatibility 行（PCM/AAC-ELD 等），无 103 |

### 4.2 SETUP / 流类型

| 项 | Showcase | 我们 |
|---|---|---|
| 初始 SETUP（无 streams） | 记录手机 timingPort 与对端地址，分配 timing/event/keepalive 端口；只有手机请求 `mainBuffered` 时才回 `enabledFeatures:["mainBuffered"]`；手机带 `keepAliveLowPower` 时回 `keepAlivePort`（`source/carplay_services.m:4578-4656`） | 回 `eventPort`、`timingPort`、`enabledFeatures:["viewAreas"]`（选 H.265 时前加 `"hevc"`） |
| 110 屏幕 | TCP，按对端地址族绑定；`latencyMs` 20..500 采纳；`SO_RCVBUF` 在 listen 前设为 176 KiB（HSIC 设备 128 KiB）（`:4677-4715`、`:2269-2310`、`:135`） | TCP，仅 IPv4，系统默认缓冲 |
| 100/101/102 | UDP；102 额外配 RTCP `controlPort`（`:4716-4848`） | 100/101/102 UDP（需 `audioEnabled`） |
| 103 MainBuffered | TCP，密钥取 SETUP 里的 `shk`，回 `audioBufferSize 8 MiB`（`:4722-4836`） | 未实现（也未声明） |
| 130 / `iAPChannel` | **源码中未见**：未知类型一律绑 UDP 数据口+控制口并回应（`:4849-4868`） | 记录日志后跳过该流 |
| 替换 SETUP | 旧屏幕线程仍在清理时排队重启，不拖慢 SETUP 应答（`:4403-4422`） | 先停旧视频再建新监听 |

### 4.3 其他方法

| 方法 | Showcase | 我们 |
|---|---|---|
| RECORD | **先阻塞完成计时协商**：5 个 NTP 请求、间隔 100 ms，最多等 2 s 拿到 ≥3 个回包，再回 200；注释称先回 200 手机会立即拆会话；随后在事件通道发 `requestUI`（`source/carplay_services.m:4907-4950`、`:4464-4552`） | 立即回 200，随后在事件通道发 `requestUI`（事件通道尚未连上时等它连上再发）；计时请求从初始 SETUP 起每 1 s 一次（`MediaTiming`），所以 RECORD 时通常已有回包 |
| FLUSH | 落入通用处理，回 **200 OK**；OPTIONS 的 `Public` 也列出 FLUSH（`:5377-5380`、`:5158-5172`、`:1915-1916`） | 回 200（不冲刷音频）；其他未知方法 501 |
| SETRATE / SETRATEANCHORTIME / FLUSHBUFFERED | 为 103 实现（`:5011-5156`） | 501（未声明 103，手机理应不发） |
| `/feedback` 应答 | 始终回二进制 plist `{streams:[...]}`；每个活动音频流给 `type`、`sampleRate`，渲染进度可用时再给 `streamConnectionID`、`timestamp`、`timestampRawNs`、`sampleTime`；无音频时 `streams` 为空数组（`:5240-5291`） | 有音频时类似；无音频时回空 200（`CarPlayMediaSession.feedback`） |
| `/command`（手机发来） | `modesChanged` 保存状态；`disableBluetooth` 触发蓝牙交接；`duckAudio/unduckAudio`、`forceKeyFrame` 只记录（`:5181-5205`）；事件通道上的命令同样解析（`:5207-5238`） | 控制连接与事件通道上的命令都由 `CarPlayCommand` 解析并记录 `type`（`modesChanged` 另列资源）；`disableBluetooth` 见 §3.3（只记录，保持链路）；其余命令只记录 |
| 接收端发给手机的命令 | `requestUI`（RECORD 后、回到前台）、`forceKeyFrame`（渲染器失败/需要重同步）、`changeModes` MainScreen Take（App 进后台），走事件通道 `POST /command`（`:3657-3732`、`:3974-3992`、`:4947-4949`） | `hidSendReport`；`requestUI`（RECORD 后、等关键帧 3 s 仍无）；`forceKeyFrame`（等关键帧时，每秒至多一次）（`CarPlayMediaSession.sendCommand`）。不发 `changeModes`（进后台即停止接收端） |

### 4.4 计时、视频与帧率

| 项 | Showcase | 我们 |
|---|---|---|
| 时钟 | NTP 线格式，但秒 = NTP 纪元偏移 + 单调运行时间（与 Apple 模拟器一致），不用墙钟（`source/carplay_services.m:2494-2505`） | 启动时墙钟 + 单调增量（`MediaTiming`） |
| 维护请求 | 每 2.5 s（`:4525-4549`） | 每 1 s |
| 掉帧策略 | **从不丢帧**：迟到的帧照样入队，以免破坏 H.264 参考链；严重落后时给样本加 `DoNotDisplay`，只解码不显示，直到追上（`source/Showcase.m:5728-5756`、`:5783-5786`、`:5823-5831`） | 不丢单帧：接收端积压约 1 s、显示层积压约 2 s 或渲染失败时，丢到下一个关键帧并请求关键帧，8 s 仍无关键帧则恢复送解码（`docs/IOS_ARCHITECTURE.md` §9b.2）；不用 `DoNotDisplay` |
| 请求关键帧 | 渲染层失败 → `flushAndRemoveImage` + IPC → `forceKeyFrame`（`source/Showcase.m:5858-5866`、`source/carplay_services.m:3986-3992`） | 同样发 `forceKeyFrame`，另在久等时发 `requestUI`（§4.3） |
| 显示时序 | 手机置 RespectTimestamps 时按发送端时间轴配合 timebase 排程（`source/Showcase.m:5783-5813`） | `DisplayImmediately` |
| 分辨率 / 帧率 | 按屏幕宽高比列出若干尺寸（最宽 1920、像素不超过 1080p）；30 或 60 fps，HSIC Wi-Fi 的设备默认 30（`README.md:113-120`、`source/Showcase.m:1100-1158`）；变更后需重连 | 设置页的画质选项（长边、比例、30 / 60 fps）与 Fit to Window（`docs/IOS_ARCHITECTURE.md` §9b） |
| HEVC | 源码中未见（只用 `CMVideoFormatDescriptionCreateFromH264ParameterSets`，`source/Showcase.m:5620`） | 可选 H.265（`docs/IOS_ARCHITECTURE.md` §9b.4） |

---

## 5. 音频

| 项 | Showcase | 我们 |
|---|---|---|
| 流类型 | 100/101/102/103（`source/carplay_services.m:3225-3228`、`:4716-4848`） | 100/101/102 |
| 解码 | 每个流一个 AudioQueue，直接吃 AAC-LC/AAC-ELD/Opus/PCM 包（`source/Showcase.m:2102-2260`） | `CarPlayAudio` 自带解码 |
| 麦克风上行（Siri / 通话） | `/info` 声明了 Opus 输入格式（`source/carplay_services.m:1302-1345`），但**采集与上行源码中未见**（AVAudioSession 只设 `Playback`，`source/Showcase.m:2262-2271`）。推断：Siri/通话的麦克风在 Showcase 上不可用 | 已实现（`CarPlayMediaSession` 按音频流的 `microphonePort` 起上行） |
| 音频路由选择 | 「receiver / sender」开关：sender 模式下 MainAudio 优先级 500、只给旧格式行、不给 `mainBufferedInfo`，手机不发音频 SETUP，声音留在手机（`source/carplay_services.m:1136-1140`、`:1208-1246`、`:1281-1300`；`source/Showcase.m:4689`） | `audioEnabled` 关时不声明 MainAudio 资源、不发 `audioFormats` |
| 暂停/冲刷 | 103 的 SETRATE(0)/FLUSHBUFFERED 映射到 AudioQueue 暂停/冲刷（`source/Showcase.m:5980-5995`） | 不适用 |

注意 Showcase 的注释（`source/carplay_services.m:1209-1218`）：**省略 MainAudio 资源**会让 iOS 从 controller/controller 开始、跳过音频 SETUP、声音留在手机——这正是我们音频关闭时想要的效果，与我们的实现一致。

---

## 6. 网络模型（热点 vs 路由器 LAN）

### 6.1 只因「接收端自己当热点」才成立的东西（不能照搬）

| 机制 | 证据 |
|---|---|
| 手机靠 0x5703 里的 SSID/密码自动加入接收端热点；接收端的 IP 就是网关，手机不需要 0x4301 里的地址 | `source/carplay_bt.m:570-640`、`:103-112` |
| 在 `bridge100` 上注册 `_airplay._tcp`/`_raop._tcp`、浏览 `_carplay-ctrl._tcp`；`bridge100` 上 IPv6 出站连接不通，强制 IPv4 | `source/carplay_services.m:6402-6506`、`:5641-5643` |
| 热点可发现状态每 5 s 刷新（wifid 会撤掉无客户端的可发现热点） | `source/Showcase.m:4277-4293` |
| 手机加入前持续重新公告 mDNS | `source/carplay_services.m:6309-6344`、`:6480-6483` |
| 会话期间断开本机的其他 Wi-Fi、压制 AWDL、HSIC 总线缓冲限制 | `source/Showcase.m:1242-1275`、`:4295-4327`、`:4639-4661` |
| 热点信道/频段：iOS 自己决定，Beta 4 移除了 5 GHz 选项；信道只从 `hostapd.conf` 读出来写日志 | `README.md:55`；`source/Showcase.m:4334-4342` |

### 6.2 可迁移的结论

1. **信道可以不发**：生产构建的 0x5703 不带信道和 BSSID（`source/carplay_bt.m:65-71`、`:604-618`），0x4301 也不发，照样工作。我们发「信道 0 = 未知」实测可用；若某台手机因此出问题，备选是**省略参数 4** 而不是发 0（P2-1）。
2. 两边对 0x5703 的 BSSID 参数 ID 理解不同（Showcase 认为是 5，我们按 PlayPort 用 0），都未证实；我们不发 BSSID，所以目前无影响。
3. 视频 socket 的 `SO_RCVBUF` 限制在约 176 KiB（Apple 接收端用「160 KiB 帧的 110%」）：作者实测缓冲过大时在途视频可达数秒，发送端因此跳帧（`source/Showcase.m:4639-4661`）。路由器 LAN 上同样适用（推断，P2-3）。
4. 事件通道 `TCP_NODELAY` + 语音级 QoS（`IP_TOS 0xC0`、`SO_NET_SERVICE_TYPE` VO）：没有 `TCP_NODELAY` 时 Nagle 把连续触摸报告攒在一起，滑动呈台阶状（`source/carplay_services.m:2726-2732`、`:2096-2118`）。我们已采用（§1.2）。
5. `_carplay-ctrl._tcp` + `GET /ctrl-int/1/connect`（`AirPlay-Receiver-Device-ID` 为十进制整数）是 Showcase **代替 0x4301** 触发手机连 AirPlay 的方式（`source/carplay_services.m:5766-5786`、`source/carplay_bt.m:665-668`）。
   我们不浏览该服务。推断：在路由器 LAN 上，手机回到 Wi-Fi 后若重新发布 `_carplay-ctrl`，接收端可以直接发起 ctrl-int 连接，绕过蓝牙重新引导——未确认（P2-6）。

---

## 7. 其他能预防我们还没遇到的故障

| 问题 | Showcase 的处理 | 我们的状况 |
|---|---|---|
| iOS 27 把一个请求拆在多个加密记录里（832 字节的 SETUP 体分成 816+16） | 先拼明文再按请求切分（`source/carplay_services.m:5487-5509`；`tests/test_request_framing.py:36-40`） | `ControlCipher.receive` 与 `RTSPParser.append` 都会缓冲不完整数据（`TDSCarKitCore` 的 `Pairing.swift`、`RTSP.swift`），推断已覆盖；没有专门的单元测试（P2-14） |
| 首个 RECORD 前计时没同步，手机立即拆会话 | RECORD 阻塞到 ≥3 个计时回包（≤2 s）（`source/carplay_services.m:4927-4932`） | 我们靠 1 s 一次的请求早已同步，暂无问题；如果手机把 RECORD 放得很靠前，可能出问题（推断，P2-10） |
| 渲染层失败后黑屏/花屏很久 | `forceKeyFrame` + 等 IDR（见 §4.4） | 同样请求关键帧并等 IDR（§4.4） |
| App 回前台后 H.264 依赖链断裂 | 进后台发 `changeModes`（MainScreen Take），回前台发 `requestUI`，并只从 IDR 开始显示（`source/carplay_services.m:3712-3732`、`:3974-3985`；`source/Showcase.m:3575-3600`） | 我们进后台直接停接收端（`ReceiverViewController` 的 `backgrounded`），不适用；`requestUI` 用于久等关键帧的情形（§4.3） |
| 连接失败时 `close()` 改写 errno，误把「端口过期」当「主机不在」 | 保存 `lastError`（`source/carplay_services.m:5706`；`tests/test_control_connect.py`） | 只有在实现 ctrl-int 时才相关 |
| 触摸在拥塞时堆积 | 拥塞时只保留最多 3 个待发 move（`source/carplay_services.m:3734-3740`） | 不合并：事件通道输出队列上限 256 KiB（`MediaTCPConnection.outputLimit`），放不下的报告直接丢弃 |
| 蓝牙辅助进程崩溃后系统蓝牙恢复 | 守护脚本（`tests/test_bluetooth_recovery.py`） | 不适用（ESP32） |
| 蓝牙客户端在系统蓝牙被卸载时疯狂重连 | `tweak/BTQuiet.m:1-20` | 不适用 |

---

## 8. 建议清单（按优先级）

### 已采用

| 编号 | 建议 | 现状 |
|---|---|---|
| P0-1 | 记录 RECORD 后的最大请求间隔（`requestGapLogThreshold` 5 s） | 已实现；应用层兜底为任一通道 30 s（§1.3） |
| P0-2 | 事件通道关闭后的缩短时限 ≥ 2 个 /feedback 周期 | 6 s（§1.3） |
| P0-3 | 保留内核 keepalive 作为防线 | 主判据，取 Showcase 的 10/3/3（§1.3） |
| P1-1 | `NativeReceiver` 不悄悄丢单帧 | 已改（§4.4） |
| P1-2 | 需要关键帧时发 `forceKeyFrame`；RECORD 之后发 `requestUI` | 已实现（§4.3） |
| P1-3 | FLUSH 等未知 RTSP 方法回 200 | `FLUSH` 回 200；`PAUSE`、`SET_PARAMETER`、`GET_PARAMETER` 等仍 501 |
| P1-4 | 事件通道 `TCP_NODELAY` + 语音级 QoS | 已实现（不用 `SO_TRAFFIC_CLASS`） |
| P1-5 | 处理手机的 `disableBluetooth` | 解析并记录，不关蓝牙（§3.3）；Showcase 所说的 2.4 GHz 共存影响在我们这里未确认 |
| P2-4 | 60 fps 选项、按比例给分辨率档位 | 已实现（`docs/IOS_ARCHITECTURE.md` §9b） |

### P1 —— 尚未完成

**P1-6 链路健康时少拆链、不要永久放弃。**
- 改动：`BootstrapRecoveryPolicy`：(a) StartSession 已发、iAP2 链路健康时，75 s 无 RTSP 不立即重置，改为更长的间隔或在手机再次发 0x5702/0x4300/0x4E0D 时重发 0x4301；(b) 「gave up」之后还能被更多外部信号唤醒（目前的清除条件是手机一侧关闭 RFCOMM、下一次 Connect、AirPlay 会话建立、桥设置变更），例如 `_carplay-ctrl` 重新出现。
- Showcase 证据：从不拆健康链路，只打 STUCK 日志（`source/carplay_bt.m:642-671`）；对已知手机每 10 s 寻呼、无上限（`:166`、`:1374-1379`、`:1443-1447`）；Wi-Fi 侧无限期等手机（`source/carplay_services.m:5877-5922`）；会话结束即重启（`source/Showcase.m:5546-5556`）。
- 风险：中。等得太久可能错过「需要换新 RFCOMM 才能恢复」的情况；建议先把阈值做成可调，再看真机日志。

### P2 —— 兼容性/质量改进或备选方案（均未采用）

| 编号 | 改动（我们的类型） | Showcase 证据 | 风险 |
|---|---|---|---|
| P2-1 | 信道未知时在 0x5703 / 0x4301 中**省略**参数 4，而不是发 0（`WirelessMessages.accessoryWiFiConfiguration` / `carPlayStartSession`、`WirelessBridgeCoordinator.wifiChannel`）；只在出现兼容问题时做 | `source/carplay_bt.m:65-71`、`:604-618`、`:859-861` | 低；现有「发 0」已能用，不要无故改 |
| P2-2 | `/info` 的 `bluetoothIDs` 改为（或加上）ESP32 的 BD_ADDR，与识别组 17 一致（`CarPlayInfo.build`） | `source/carplay_services.m:1106-1117`、`source/carplay_bt.m:1316-1333`、`:743-755`。推断：手机可能用它把 AirPlay 接收端和蓝牙配件对应成「同一辆车」，影响重连 | 中；改动需真机验证 |
| P2-3 | 视频监听 socket 在 `listen` 前设 `SO_RCVBUF` 约 176 KiB（`MediaTCPListener`，仅视频用） | `source/carplay_services.m:135`、`:2269-2310`；`source/Showcase.m:4639-4661` | 低 |
| P2-5 | `/feedback` 在无音频时也回 `{streams: []}` plist（`CarPlayMediaSession.feedback`） | `source/carplay_services.m:5240-5291` | 低 |
| P2-6 | 实验：手机的 `_carplay-ctrl._tcp` 重新出现时，主动 `GET /ctrl-int/1/connect`（十进制 `AirPlay-Receiver-Device-ID`），作为不走蓝牙的重新邀请（需新增浏览） | `source/carplay_services.m:5766-5786`、`:5874-5966`、`:6485-6506` | 中/未知；在路由器 LAN 上是否有效完全未确认 |
| P2-7 | iAP2 对端 RST：先在同一 RFCOMM 上 500 ms 后重发 SYN，失败再走「换 RFCOMM」（`IAP2LinkEngine`） | `source/carplay_bt.m:1272-1278` | 低 |
| P2-8 | 0x4E0D 参数 0 接受 0..5（只把 0/1 映射到 availability，其余只记录），不抛错（`WirelessMessages.wirelessCarPlayAvailability`） | `source/carplay_bt.m:1059-1069`（枚举名为作者推测） | 低 |
| P2-9 | 计时时钟改为「NTP 偏移 + 单调运行时间」，不混墙钟（`MediaTiming`） | `source/carplay_services.m:2494-2505` | 低；只影响 A/V 锚点 |
| P2-10 | RECORD 回应前确认已有 ≥1 个计时回包（最多等 2 s）（`NativeReceiver` 的 RECORD 处理） | `source/carplay_services.m:4927-4932`、`:4497-4520` | 低；目前无故障 |
| P2-11 | MainScreen 资源 `transferPriority` 改 500（UserInitiated）（`CarPlayInfo.build`） | `source/carplay_services.m:1220-1238` | 中；现值能用，只在 UI 交接异常时尝试 |
| P2-12 | 识别备选：若某台手机 0x1D03 拒绝参数 6/7，用 Showcase 的消息表（不声明 0x4300/0x4301，加 0x4E01/0xEA03/0x4E0B）试验；并在识别通过后发 0x4E01、对 EA00 回 EA03 | `source/carplay_bt.m:690-717`、`:782-788`、`:952-956`、`:1167-1207` | 中；我们当前声明 0x4301 实测可用，只作备选 |
| P2-13 | 若以后要接收端放缓冲音乐：实现类型 103（TCP、`shk` 密钥、SETRATE/SETRATEANCHORTIME/FLUSHBUFFERED、带 `sampleTime` 的 feedback）并声明 `mainBufferedInfo` | `source/carplay_services.m:1130-1137`、`:4716-4848`、`:5011-5156`、`:5240-5291` | 中；工作量大 |
| P2-14 | 补单元测试：一个 RTSP 请求跨两个加密记录（816+16） | `tests/test_request_framing.py:36-40` | 无 |

不建议照搬：Showcase 的 iAP2「不重传、每包即 ACK」链路层（`source/carplay_bt.m:500-539`）——它直接跑在本机 RFCOMM 上，我们中间隔着 ESP32 和桥链路；以及 `keepAliveLowPower = YES`（会改变手机的保活行为，与 §1.3 的 6 s 规则相互影响，需单独验证）。
