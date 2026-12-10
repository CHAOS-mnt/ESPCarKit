// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// The app-side half of the ESP32 screen's presentation: maps a `WirelessBridgeStatus` snapshot onto the plain inputs of
// `BridgeDetailLogic` (DeviceModel package, where the wording is decided and tested): the pairing step, the facts of
// the Diagnostics screen. Pure mapping: no state, no side effects. Also the wireless setup stage in words (Diagnostics,
// the iPhone cards' failure text).
//
// Language (docs/IOS_ARCHITECTURE.md §9c): everything here is made in the current language when asked for (nothing is
// logged from here). Kept as they are: the receiver's Bonjour / media state strings and the wireless session's own error
// text (`WirelessCarPlayStatus.lastError`, protocol detail), which are also log lines.
import UIKit
import ESPBridge
import WirelessCarPlay
import DeviceModel
import AppLocalization

/// Colour of a state indicator. Semantic system tints only.
enum BridgeTone: Hashable {
    case ready, progress, failure, idle

    var color: UIColor {
        switch self {
        case .ready: return .systemGreen
        case .progress: return .systemOrange
        case .failure: return .systemRed
        case .idle: return .systemGray
        }
    }

    /// The card indicator's tone; nil while idle (the symbol keeps the app's tint, like the ESP32 card's icon).
    init?(_ indicator: BridgeIndicator) {
        switch indicator {
        case .good: self = .ready
        case .busy: self = .progress
        case .attention: self = .failure
        case .idle: return nil
        }
    }
}

enum BridgeStatusPresentation {
    /// The transport's pairing state in the steps the screens show.
    static func pairingStep(_ state: ESP32PairingState) -> BridgePairingStep {
        switch state {
        case .idle: return .idle
        case .waitingForBluetooth: return .waitingForBluetooth
        case .waitingForPairingWindow: return .waitingForPairingWindow
        case .lookingForBridge: return .lookingForBridge
        case .choosingBridge(let list): return .choosingBridge(count: list.count)
        case .connecting: return .connecting
        case .exchangingKeys: return .exchangingKeys
        case .verifying: return .verifying
        case .paired, .interruptedPairingCompleted: return .paired
        case .failed(let why): return .failed(why.current)
        case .cancelled: return .cancelled
        }
    }

    /// The facts of the Diagnostics screen (`BridgeDetailLogic.diagnostics` formats them).
    static func diagnosticsInput(_ s: WirelessBridgeStatus) -> BridgeDiagnosticsInput {
        let t = s.transport
        let cards = DevicesViewController.bridgeStatusInput(s)
        var d = BridgeDiagnosticsInput()
        d.name = t.bridgeName ?? UserDefaults.standard.string(forKey: WirelessBridgeCoordinator.lastBridgeNameDefaultsKey)
        d.bluetoothAddress = t.ble.bridgeAddress ?? t.bleBridgeAddress ?? t.pskPairedBridgeAddress
        d.rssi = t.ble.rssi
        d.firmwareVersion = t.firmwareVersion
        d.protocolVersions = t.ble.versions
        d.link = cards.bridgeLink
        d.reconnectAttempts = t.reconnectAttempts
        d.unsupported = t.unsupportedBridge
        d.keyStored = t.pskStored
        d.keychainUnreadable = s.configuration.pskUnavailable
        d.keychainError = t.credentialsError?.current
        d.keyRejected = t.needsPairing
        d.keyPairedAt = t.pskPairedAt
        d.storedPairings = t.bondCount
        d.bytesReceived = t.rxBytes
        d.bytesSent = t.txBytes
        d.lastError = t.lastError?.current
        d.lastBridgeError = t.lastFatalBridgeError   // the bridge's ERROR frame (code and its own text): technical
        d.lastAttemptProblem = t.ble.lastProblem?.current
        d.skippedBridges = t.bleRejectedBridges
        d.sessionRunning = s.started || s.receiver.running
        let rfcomm = t.rfcommState.split(separator: " ", maxSplits: 1).map(String.init)
        switch rfcomm.first {
        case "OPEN": d.phoneLink = .open(t.sessionRemoteAddress.flatMap(BDAddr.init(string:)))
        case "CONNECTING": d.phoneLink = .connecting(rfcomm.count > 1 ? BDAddr(string: rfcomm[1]) : nil)
        default: d.phoneLink = .idle
        }
        // `d.bluetoothOffDuringCarPlay` stays false: Bluetooth is kept during CarPlay (the
        // field and its text stay in DeviceModel).
        d.phoneAutoConnect = ESP32Transport.screenDescription(t.autoConnectStatus)
        if let session = s.session {
            d.setupStage = describe(session.stage)
                + (s.startSessionHeld ? L(" · invitation held while CarPlay runs", " · CarPlay 运行期间暂缓发送 CarPlay 请求") : "")
            d.setupError = session.lastError   // the session's protocol-level text (also its log line): technical
        } else if s.started {
            d.setupStage = L("Starting", "正在启动")
        }
        d.invitation = s.invitationNote
        d.recovery = s.recoveryState
        d.automaticResets = s.automaticResets
        if s.receiver.running {
            d.receiverPort = s.receiver.listeningPort
            d.bonjour = s.receiver.bonjourState
            d.media = s.receiver.mediaState
        }
        d.controlConnections = s.receiver.controlConnections
        d.videoFrames = s.receiver.videoFrames
        return d
    }

    /// The wireless bootstrap stage in words (Diagnostics, and the iPhone card's problem when the setup failed without an
    /// error text). Not logged.
    static func describe(_ stage: BootstrapStage) -> String {
        switch stage {
        case .stopped: return L("Stopped", "已停止")
        case .waitingForTransport: return L("Waiting for iPhone", "正在等待 iPhone")
        case .linking: return L("Linking with iPhone", "正在与 iPhone 建立链路")
        case .identifying: return L("Identifying", "正在识别")
        case .authenticating: return L("Authenticating", "正在认证")
        case .identificationRejected: return L("Identification rejected", "识别被拒绝")
        case .authenticationFailed: return L("Authentication failed", "认证失败")
        case .linkFailed: return L("Link failed", "链路失败")
        case .ready: return L("Identified and authenticated", "已识别并认证")
        case .wifiConfigurationSent: return L("Wi-Fi info sent", "已发送 Wi-Fi 信息")
        case .sessionRequested: return L("Invitation sent", "已发送 CarPlay 请求")
        case .transportNotified: return L("iPhone joining over Wi-Fi", "iPhone 正在通过 Wi-Fi 加入")
        case .postTransportWiFiConfigurationSent: return L("Wi-Fi info sent again", "已再次发送 Wi-Fi 信息")
        }
    }

    /// The iPhone card's problem when the wireless setup failed (identification rejected, authentication failed, link
    /// failed). English: the session's own error text, else the stage (as before). The session's error text is protocol
    /// detail in English (it is also its log line), so Chinese names the failed stage and adds that text in brackets.
    static func bootstrapFailureText(stage: BootstrapStage, lastError: String?) -> String {
        guard let lastError else { return describe(stage) }
        return L(lastError, "\(describe(stage))（\(lastError)）")
    }
}
