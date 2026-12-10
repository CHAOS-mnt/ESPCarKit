<div align="center">

# ESPCarKit

**用一块 ESP32，让 iPad 变成无线 CarPlay 屏幕。**  
iPhone 端免装 App，iPad 端免越狱、无私有权限。

[![License: GPL-3.0-or-later](https://img.shields.io/badge/license-GPL--3.0--or--later-blue.svg)](LICENSE)
[![Platform: iPadOS 16.4+](https://img.shields.io/badge/platform-iPadOS%2016.4%2B-lightgrey.svg)](#准备条件)

[English](README.md) | 简体中文

</div>

ESPCarKit 在 iPad 上直接运行 CarPlay 接收端，并由一块 ESP32 开发板负责经典蓝牙握手。iPhone 侧直接走系统原生的无线 CarPlay，不需要安装任何配套 App。

> **上游说明**：本项目基于 [TDS Car Kit](https://github.com/thomasdye12/tds-car-kit)（GPL-3.0）改造，只使用公开 iOS API；无线引导与 iAP2 链路层部分参考并改编自 [PlayPort](https://github.com/youcci/playport)（GPL-3.0）。完整来源见 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)。

---

## 目录

- [主要功能](#主要功能)
- [准备条件](#准备条件)
- [安装与快速上手](#安装与快速上手)
- [工作原理](#工作原理)
- [自行编译](#自行编译)
- [配件身份文件](#配件身份文件)
- [目录结构与文档](#目录结构与文档)
- [已知限制](#已知限制)
- [致谢与许可证](#致谢与许可证)

---

## 主要功能

- **原生无线 CarPlay**：iPhone 免装 App，iPad 免越狱，不依赖私有权限。
- **灵活的画面配置**：分辨率长边支持 800 到 3840 像素（3840 × 2160 以内），比例支持跟随窗口的自适应或固定 16:9 / 4:3 / 8:3 / 9:16 / 3:4；帧率支持 30 / 60 fps；编码支持 H.264 和 H.265。
- **触控与音频**：完整映射 CarPlay 画面触控，声音直接在 iPad 上播放。

## 准备条件

| 项目 | 要求 |
|---|---|
| iPad | iPadOS 16.4 及以上 |
| ESP32 开发板 | 原版 ESP32（WROOM-32 / WROOM-32E，4 MB Flash），必须同时带经典蓝牙和 BLE；**不支持** ESP32-S3 / C3 / C6 |
| iPhone | 支持无线 CarPlay，与 iPad 连在同一个 Wi-Fi 下（该 iPhone 本身必须连接 Wi-Fi，不能由它自身开热点） |

## 安装与快速上手

### 1. 安装固件与 App

1. **给 ESP32 刷固件并通电**：固件及烧录说明见 [ESPCarKit-bridge](https://github.com/CHAOS-mnt/ESPCarKit-bridge)。
2. **安装 iPad App**：从 [Releases](https://github.com/CHAOS-mnt/ESPCarKit/releases) 下载 `.ipa` 并通过侧载工具（如 AltStore、SideStore、Sideloadly 等）安装到 iPad，或参考下文[自行编译](#自行编译)。首次运行需在 iPad 系统设置中开启「开发者模式」并信任开发者证书。

### 2. 配对与连接

1. **配对 ESP32**：在「设备」页的 ESP32 卡片上点 **配对** 并允许蓝牙权限。看到提示后短按一下 ESP32 的 **BOOT** 键（全新刷好的板子，或者长按 BOOT 5–15 秒清过配对的板子，5 分钟内不用按键也能直接配），在列表里确认即可。
2. **添加 iPhone**：解锁 iPhone 并打开 *设置 › 蓝牙*。在 App 里点 **添加 iPhone** → **搜索 iPhone**（或 **手动输入地址**），选中后在 iPhone 上确认配对。
3. **填写 Wi-Fi**：在「设置」页填入 iPad 当前连着的 Wi-Fi 名称和密码（要连接 CarPlay 的 iPhone 本身必须连在 Wi-Fi 下，不能由它自己开热点）。App 只负责把它们转给 iPhone，自己不会加入或创建热点。
4. **发起连接**：点 iPhone 卡片上的 **连接**。

## 工作原理

```text
           经典蓝牙（RFCOMM）                              Wi-Fi 局域网（直连）
    ┌──────────────────────────────────────┐   ┌──────────────────────────────────────────┐
    │  iPhone ⇄ ESP32 (ESPCarKit-bridge)   │   │  mDNS 广播（_airplay._tcp）              │
    │  经加密 BLE L2CAP 转发原始字节流     │   │  AirPlay RTSP：配对、/info、SETUP        │
    │  （Bridge Protocol）                 │   │  H.264 / H.265 视频 + RTP 音频 + 触控    │
    └──────────────────────────────────────┘   └──────────────────────────────────────────┘
                       │                                            │
                       ▼                                            ▼
             ┌────────────────────────────────────────────────────────────────────┐
             │  ESPCarKit（iPadOS App，仅使用公开 API）                           │
             │  · iAP2 链路层、设备识别、MFi 认证、Wi-Fi 信息下发                 │
             │  · AirPlay / RTSP 接收端、硬件视频解码、音频播放、触控回传         │
             └────────────────────────────────────────────────────────────────────┘
```

无线 CarPlay 的握手必须走经典蓝牙（RFCOMM 上的 iAP2）。iPadOS App 无法直接暴露经典蓝牙服务，因此由运行 [ESPCarKit-bridge](https://github.com/CHAOS-mnt/ESPCarKit-bridge) 的 ESP32 当中继，把原始字节流经加密的 BLE L2CAP 通道转发给 iPad（协议规范见固件仓库的 `docs/BRIDGE_PROTOCOL.md`）。

字节流之上的全部协议都在 iPad App 内完成。握手结束后，iPhone 经同一局域网 Wi-Fi 直连 iPad，画面、声音和触控都不经过 ESP32。

## 自行编译

项目完全在 Linux 或 WSL 下用 SwiftPM + [xtool](https://github.com/xtool-org/xtool) 交叉编译、签名和装机，不需要 Mac，也不需要 Xcode。

前置工具：Swift（经 `swiftly`）、`xtool`、从 Xcode 提取的 Darwin SDK、`usbmuxd` / `libimobiledevice`，并用 `xtool auth login` 登录 Apple ID（免费账号即可）。具体版本和环境搭建见 [`docs/IOS_DEVELOPMENT.md`](docs/IOS_DEVELOPMENT.md)。

在仓库根目录执行：

```bash
scripts/test-ios.sh             # 在 Linux 上运行 ios/Packages 下的单元测试
scripts/build-ios.sh            # 构建未签名的 ios/xtool/ESPCarKit.ipa（默认 debug）
scripts/deploy-ios.sh release   # 编译、签名、经 USB 安装到 iPad 并启动
scripts/log-ios.sh              # 查看真机日志
```

说明：
- 实际使用请用 **`release`** 构建，debug 构建下配对和加密明显更慢。
- `deploy-ios.sh` 和 `log-ios.sh` 需要 iPad 的 UDID：用 `xtool devices --usb` 查出后写入 `.local/device.env`（`DEVICE_UDID=<UDID>`），或设置同名环境变量。
- 在 WSL 下使用时，需开启镜像网络（mirrored networking）并在 Windows 上运行 Apple Mobile Device Service（脚本默认经 `USBMUXD_SOCKET_ADDRESS=127.0.0.1:27015` 连接，见 `scripts/env.sh`）。

## 配件身份文件

源码仓库不包含配件身份文件。自行编译或需要替换为自己的证书与私钥时，准备以下三个文件：

```text
certificate.p7b
leaf.cer
private.x963
```

获取方式可参考 [PlayPort — Accessory identity](https://github.com/youcci/playport#accessory-identity-required)（其中 `leaf.cer` 和 `private.x963` 可分别从 `certificate.p7b` 与 `identity.pk8` 转换得到）。

提供方式二选一：

1. **直接放进 iPad（`Documents/Identity/`）**：通过“文件”App 放到 *我的 iPad › ESPCarKit › Identity*，或通过 USB 文件共享传入。App 每次回到前台都会自动读取，无需重新编译。
2. **编译时打包（`.local/Identity/`）**：把三个文件放到仓库的 `.local/Identity/`（已 gitignore）再运行 `scripts/build-ios.sh` 或 `scripts/deploy-ios.sh`。

详细说明见 [`docs/IOS_DEVELOPMENT.md`](docs/IOS_DEVELOPMENT.md)。

## 目录结构与文档

```text
ios/
  Package.swift, xtool.yml, Info.plist, AppIcon.png
  Sources/CarPlayApp/         UIKit 应用层与 CarPlay 界面/接收端
  Packages/
    TDSCarKit/                上游协议库（iAP2、RTSP、配对、音视频流）
    ESPBridge/                ESP32 Bridge Protocol v1 客户端（sans-IO，可在 Linux 测试）
    WirelessCarPlay/          Transport 抽象、iAP2 链路层、无线引导会话
    DeviceModel/              纯 Swift 状态与逻辑（设备列表、桥策略、统计、画质设置）
    AppLocalization/          中英双语本地化辅助
scripts/                      env.sh、test-ios.sh、build-ios.sh、deploy-ios.sh、log-ios.sh
docs/                         设计与开发文档（中文）
```

- [`docs/IOS_ARCHITECTURE.md`](docs/IOS_ARCHITECTURE.md)：架构、启动时序、状态机、桥配对与加密、界面、画质选项、双语及已知缺口（§11）
- [`docs/IOS_DEVELOPMENT.md`](docs/IOS_DEVELOPMENT.md)：无 Xcode 构建/签名/安装/测试指南、SDK 版本盖章、身份文件及上游文件修改清单
- [`docs/PROTOCOL_DIFF.md`](docs/PROTOCOL_DIFF.md)：无线 CarPlay 协议笔记（TDS Car Kit 与 PlayPort 对比、iAP2 参数）
- [`docs/SHOWCASE_NOTES.md`](docs/SHOWCASE_NOTES.md)：接收端与 Showcase 的对照笔记
- [`docs/TDS_ARCHITECTURE.md`](docs/TDS_ARCHITECTURE.md)：仍在使用的上游 TDS Car Kit 源码梳理

## 已知限制

- **仅限前台运行**：App 未声明后台模式，切到后台会结束 CarPlay 会话。
- **通话与 Siri**：麦克风上行通路尚未验证。
- 更多技术细节和待完善项见 [`docs/IOS_ARCHITECTURE.md`](docs/IOS_ARCHITECTURE.md) §11。

## 致谢与许可证

本项目采用 **GNU 通用公共许可证第 3 版或更高版本（GPL-3.0-or-later）**，详见 [`LICENSE`](LICENSE) 和 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)。配件身份文件不属于本源码仓库，不受本许可证覆盖。配套的 ESP32 固件 [ESPCarKit-bridge](https://github.com/CHAOS-mnt/ESPCarKit-bridge) 为独立项目并采用各自许可证（编译固件链接了 BTstack，仅限非商业用途）。

- [TDS Car Kit](https://github.com/thomasdye12/tds-car-kit)：基础协议库与 AirPlay 接收端。
- [PlayPort](https://github.com/youcci/playport)：协议参考，`WirelessCarPlay` 里的 iAP2 链路层、控制帧编解码和无线引导流程，以及部分 TDS Car Kit 代码改编自它；其中的 MFi SAP 认证、pair-verify 与控制通道加密代码又源自 [DiPlay](https://github.com/shihabal3amri/DiPlay) 和 [xcertplay](https://github.com/shilapi/xcertplay)。
- [Showcase](https://github.com/amineross/showcase)：协议行为与参数参考（未包含其代码）。
- [CarWithin](https://github.com/xmz28/CarWithin)：仅作对照参考（未包含其代码）。
- [BigInt](https://github.com/attaswift/BigInt)：原样收录（MIT）。

本项目为非官方项目，与 Apple Inc. 无关。CarPlay、AirPlay、iPhone、iPad 和 iPadOS 均为 Apple Inc. 的商标。驾车时请专注路况，遵守当地交通法规。
