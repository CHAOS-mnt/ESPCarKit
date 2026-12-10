// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition.
//
// What the Display tab's cards show, derived from a plain snapshot of the bridge / receiver status
// (`DeviceStatusInput`, filled by the app from `WirelessBridgeStatus`). Pure functions, no state: the app polls the
// coordinator, builds the input, and updates a card only when its derived state changed.
//
// Wording: a state line is shown only when it tells the user something — connecting, connected, or something that
// needs them (key rejected, unreachable after an attempt, Bluetooth off, …). Being disconnected is the normal state of
// a phone card between sessions, so the idle state has no state text at all ("Not connected" with a grey dot
// looked like a fault); the idle ESP32 card shows only its name (no "Connects over Bluetooth" line: the bridge is
// reached over Bluetooth LE only, so it would say nothing), the idle detail
// header only the icon and the name, and a phone card when it was last connected. The ESP32 card's
// link is kept up while the app is in the foreground (`BridgeLinkPolicy`), so it normally reads "Connected"; while the
// bridge cannot be found the card says, calmly, that the app is searching for it. The texts of failures are the
// existing hint texts
// (`BridgeFailureHint.userText`, the bridge's close reason, the bootstrap's last error — in the interface language,
// made by the app), passed in unchanged.
import Foundation
import ESPBridge
import AppLocalization

/// The bridge link in the few states the cards distinguish.
public enum BridgeLinkState: Equatable, Sendable {
    case idle
    case connecting(reconnecting: Bool)
    /// Still trying, and the last search did not find the bridge (switched off, out of range): the app keeps looking by
    /// itself (the link is kept up while the app is in the foreground, `BridgeLinkPolicy`).
    case searching
    case ready
    /// Not retried any more; the reason in words.
    case failed(String)
}

/// The bridge's Bluetooth (RFCOMM) session with a phone.
public enum PhoneLinkState: Equatable, Sendable {
    case idle
    case connecting(BDAddr?)
    case open(BDAddr?)
}

/// The wireless CarPlay bootstrap of the running receiver, coarsely.
public enum BootstrapProgress: Equatable, Sendable {
    /// No bootstrap session.
    case none
    /// Waiting for the phone's Bluetooth session.
    case waiting
    /// iAP2 link, identification, authentication, Wi-Fi details.
    case linking
    /// StartSession sent (the phone was invited) or later.
    case invited
    /// Identification rejected / authentication failed / link failed; the session's last error.
    case failed(String)
}

public struct DeviceStatusInput: Equatable, Sendable {
    /// A bridge key is stored in the Keychain.
    public var bridgeKeyStored = false
    /// The Keychain could not be read (a key may exist): treated as paired, with a hint.
    public var keychainUnreadable = false
    /// Pairing with the bridge (§4.5) is in progress.
    public var bridgePairing = false
    /// The bridge rejected the stored key ("pair again").
    public var bridgeKeyRejected = false
    /// The bridge cannot be used (session encryption is mandatory, §4.6: firmware without it, or a bridge built without
    /// authentication): the text for the user. The connection was refused and is not retried automatically.
    public var bridgeUnsupportedText: String?
    public var bridgeLink: BridgeLinkState = .idle
    public var phoneLink: PhoneLinkState = .idle
    /// The current Bluetooth failure hint (`BridgeFailureHint.message`) and the phone it is about.
    public var phoneHint: String?
    public var phoneHintAddress: BDAddr?
    /// The hint is a link key mismatch: deleting the bond is the fix.
    public var phoneHintSuggestsDeletingBond = false
    /// Bluetooth is off during CarPlay at the iPhone's request (not a failure).
    public var bluetoothOffDuringCarPlay = false
    /// The iPad's own Bluetooth cannot be used to reach a Bluetooth LE bridge (off, permission denied, unsupported),
    /// in words with what to do; nil when it is usable or not known yet.
    public var bridgeBluetoothProblem: String?
    public var receiverRunning = false
    /// The phone the receiver was started for (Connect).
    public var sessionPhone: BDAddr?
    public var bootstrap: BootstrapProgress = .none
    public var controlConnections = 0
    public var videoFrames = 0
    /// Fit to Window waits between its Disconnect and its Connect (a few seconds): the session's phone card shows Connect's
    /// first step, so an ESP32 card whose link happens to be idle then shows it as connecting. (The
    /// bridge link stays up across Disconnect, so this is rarely visible.)
    public var connectPending = false
    /// Fit to Window's fast path runs: CarPlay was running and is being re-invited over the kept
    /// Bluetooth link, so between the old session's end and the new one's first frame there may be no control connection;
    /// the session's phone card shows Connect's progress, but Pair Again stays unavailable (it would delete the bond of
    /// the link the refit uses).
    public var fastRefitActive = false
    /// StartSession was sent but the phone made no RTSP control connection within the grace time (15 s).
    public var invitationUnanswered = false

    public init() {}

    /// The ESP32 card is a real device card (not the placeholder): a key is stored, or one may be (Keychain unreadable).
    public var bridgePaired: Bool { bridgeKeyStored || keychainUnreadable }
}

/// The progress steps shown on a phone card while connecting.
public enum ConnectStep: Int, CaseIterable, Sendable {
    case connectingToBridge, reachingPhone, inviting, startingCarPlay

    public var title: String {
        switch self {
        case .connectingToBridge: return L("Connecting to bridge", "正在连接桥接器")
        case .reachingPhone: return L("Reaching iPhone", "正在通过蓝牙连接 iPhone")
        case .inviting: return L("Inviting", "正在请求 CarPlay")
        case .startingCarPlay: return L("Starting CarPlay", "正在启动 CarPlay")
        }
    }

    /// 1-based, for "Step 2 of 4".
    public var number: Int { rawValue + 1 }
    public static var count: Int { allCases.count }
}

public enum PhoneConnection: Equatable, Sendable {
    case connected
    case connecting(ConnectStep)
    /// Not connected and nothing wrong: the normal state between sessions. No state line is shown.
    case idle
    /// Connect cannot work until the user fixes something (no paired bridge, the bridge rejected its key).
    case unavailable

    /// The state line; nil for `.idle` (nothing to say).
    public var title: String? {
        switch self {
        case .connected: return L("Connected", "已连接")
        case .connecting: return L("Connecting…", "正在连接…")
        case .idle: return nil
        case .unavailable: return L("Unavailable", "不可用")
        }
    }
}

/// The phone card's main button.
public enum PhoneCardAction: Equatable, Sendable {
    case connect(enabled: Bool)
    case cancel
    case disconnect
}

public struct PhoneCardState: Equatable, Sendable {
    public var connection: PhoneConnection
    /// A secondary line ("Step 2 of 4 · Reaching iPhone", "Bluetooth connected", "Pair the ESP32 first", …).
    public var detail: String?
    /// A failure to show (the existing hint texts).
    public var problem: String?
    public var action: PhoneCardAction
    /// Delete iPhone… is available: never for the phone of the running receiver, and not for any other phone while
    /// the receiver runs (connecting or CarPlay), so nothing touches the bridge's bonds during a session.
    public var canDelete: Bool
    /// Offer "Pair Again" (delete the bridge's bond, then reconnect): the hint is a link key mismatch for this phone.
    public var offersBondRepair: Bool
    /// Pair Again… (menu) is available: the bridge is paired and usable, and no session runs — or the session is this
    /// phone's own and CarPlay has not started yet (then the bond repair is the fix for its failing connection).
    public var canRepair: Bool

    public init(connection: PhoneConnection, detail: String?, problem: String?, action: PhoneCardAction, canDelete: Bool,
                offersBondRepair: Bool, canRepair: Bool) {
        self.connection = connection
        self.detail = detail
        self.problem = problem
        self.action = action
        self.canDelete = canDelete
        self.offersBondRepair = offersBondRepair
        self.canRepair = canRepair
    }
}

public enum BridgeIndicator: Equatable, Sendable {
    case good, busy, attention, idle
}

public struct BridgeCardState: Equatable, Sendable {
    /// `.idle`: no coloured state — either no state line at all (the card shows only its name) or the calm "Searching for the ESP32…" line.
    public var indicator: BridgeIndicator
    /// "Connected", "Connecting…", "Searching for the ESP32…", "Can't connect", "Bluetooth unavailable", …; nil while idle.
    public var stateText: String?
    /// Something that needs the user (shown highlighted), nil when all is well.
    public var hint: String?
}

public enum DeviceCardLogic {
    public static var pairAgainText: String { L("The bridge no longer accepts this key — pair again.", "桥接器不再接受此密钥，请重新配对。") }
    public static var keychainUnreadableText: String {
        L("The bridge key cannot be read from the Keychain right now. Unlock the iPad and try again.",
          "暂时无法从钥匙串读取桥接器密钥。请解锁 iPad 后重试。")
    }
    public static var pairBridgeFirstText: String { L("Pair the ESP32 first.", "请先配对 ESP32。") }
    public static var otherPhoneInUseText: String { L("Another iPhone is using CarPlay.", "另一部 iPhone 正在使用 CarPlay。") }
    public static var bluetoothUnavailableText: String { L("Bluetooth unavailable", "蓝牙不可用") }
    /// §4.6: the bridge does not support encrypted sessions, or has authentication disabled (`bridgeUnsupportedText`).
    public static var bridgeUnsupportedStateText: String { L("Not supported", "不支持") }
    /// The phone got StartSession but has not connected over Wi-Fi after the grace time.
    public static var invitationUnansweredText: String {
        L("The iPhone got the invitation but has not connected over Wi-Fi. Check that it is on the same Wi-Fi as this iPad. If the CarPlay prompt on the iPhone spins and then disappears, turn the iPhone's Wi-Fi off and on, then connect again.",
          "iPhone 已收到 CarPlay 请求，但还没有通过 Wi-Fi 连过来。请确认它和这台 iPad 在同一个 Wi-Fi 上。如果 iPhone 上的 CarPlay 提示转圈后消失，请在 iPhone 上关闭再打开 Wi-Fi，然后重新连接。")
    }

    /// The bridge is not found (switched off, out of range) and the app keeps looking: calm, not an alarm (a
    /// "Not connected" with a grey dot looked like a fault), so no dot and no spinner.
    public static var searchingStateText: String { L("Searching for the ESP32…", "正在搜索 ESP32…") }

    // MARK: ESP32 card

    /// nil: not paired, the placeholder card is shown.
    public static func bridgeCard(_ s: DeviceStatusInput) -> BridgeCardState? {
        guard s.bridgePaired else { return nil }
        if s.bridgePairing { return BridgeCardState(indicator: .busy, stateText: L("Pairing…", "正在配对…"), hint: nil) }
        if !s.bridgeKeyStored, s.keychainUnreadable {
            return BridgeCardState(indicator: .attention, stateText: L("Key unavailable", "密钥不可用"), hint: keychainUnreadableText)
        }
        if s.bridgeKeyRejected, s.bridgeLink != .ready {
            return BridgeCardState(indicator: .attention, stateText: L("Needs pairing again", "需要重新配对"), hint: pairAgainText)
        }
        if let unsupported = s.bridgeUnsupportedText, s.bridgeLink != .ready {
            return BridgeCardState(indicator: .attention, stateText: bridgeUnsupportedStateText, hint: unsupported)
        }
        if let problem = s.bridgeBluetoothProblem, s.bridgeLink != .ready {
            return BridgeCardState(indicator: .attention, stateText: bluetoothUnavailableText, hint: problem)
        }
        switch s.bridgeLink {
        case .ready:
            return BridgeCardState(indicator: .good, stateText: L("Connected", "已连接"), hint: nil)
        case .connecting(let reconnecting):
            return BridgeCardState(indicator: .busy, stateText: reconnecting ? L("Reconnecting…", "正在重新连接…") : L("Connecting…", "正在连接…"), hint: nil)
        case .searching:
            return BridgeCardState(indicator: .idle, stateText: searchingStateText, hint: nil)
        case .failed(let why):
            return BridgeCardState(indicator: .attention, stateText: L("Can't connect", "无法连接"), hint: why)
        case .idle where s.connectPending:
            return BridgeCardState(indicator: .busy, stateText: L("Connecting…", "正在连接…"), hint: nil)   // Fit to Window's wait
        case .idle:
            return BridgeCardState(indicator: .idle, stateText: nil, hint: nil)
        }
    }

    // MARK: iPhone cards

    /// The connect step of the running receiver (meaningful while connecting).
    public static func connectStep(_ s: DeviceStatusInput) -> ConnectStep {
        if s.controlConnections > 0 || s.bootstrap == .invited { return .startingCarPlay }
        if case .open = s.phoneLink { return .inviting }
        if s.bootstrap == .linking { return .inviting }
        if s.bridgeLink == .ready { return .reachingPhone }
        return .connectingToBridge
    }

    public static func phoneCard(address: BDAddr, _ s: DeviceStatusInput) -> PhoneCardState {
        let isSession = s.receiverRunning && s.sessionPhone == address
        let hintForPhone = s.phoneHint.flatMap { hint -> String? in
            if let hinted = s.phoneHintAddress { return hinted == address ? hint : nil }
            return isSession ? hint : nil   // e.g. "phone address needed" while this phone's session runs
        }
        let carPlayActive = isSession && (s.controlConnections > 0 || s.fastRefitActive)
        // The bond can be repaired only over a usable bridge, and never under another phone's session.
        let bridgeUsable = s.bridgePaired && !(s.bridgeKeyRejected && s.bridgeLink != .ready)
            && !(!s.bridgeKeyStored && s.keychainUnreadable)
        let repairAllowed = bridgeUsable && (!s.receiverRunning || (isSession && !carPlayActive))
        let bondRepair = s.phoneHintSuggestsDeletingBond && s.phoneHintAddress == address && repairAllowed

        if isSession {
            if s.controlConnections > 0, s.videoFrames > 0 {
                return PhoneCardState(connection: .connected, detail: L("CarPlay is running", "CarPlay 正在运行"), problem: nil, action: .disconnect,
                                      canDelete: false, offersBondRepair: false, canRepair: false)
            }
            let step = connectStep(s)
            var problem = hintForPhone
            if problem == nil, case .failed(let why) = s.bridgeLink { problem = why }
            if problem == nil, s.bridgeKeyRejected, s.bridgeLink != .ready { problem = pairAgainText }
            if problem == nil, !s.bridgeKeyStored, s.keychainUnreadable { problem = keychainUnreadableText }
            if problem == nil, s.bridgeLink != .ready, let bluetooth = s.bridgeBluetoothProblem { problem = bluetooth }
            if problem == nil, case .failed(let why) = s.bootstrap { problem = why }
            if problem == nil, s.bootstrap == .invited, s.invitationUnanswered, s.controlConnections == 0 { problem = invitationUnansweredText }
            return PhoneCardState(connection: .connecting(step),
                                  detail: L("Step \(step.number) of \(ConnectStep.count) · \(step.title)",
                                            "第 \(step.number) 步（共 \(ConnectStep.count) 步）· \(step.title)"),
                                  problem: problem, action: .cancel, canDelete: false, offersBondRepair: bondRepair,
                                  canRepair: repairAllowed)
        }

        if s.receiverRunning {
            // Another phone's session is connecting or running: no Delete / Pair Again here (both touch the bridge's
            // bonds and Bluetooth link while that session needs them), whatever the bridge's pairing state.
            return PhoneCardState(connection: .idle, detail: otherPhoneInUseText, problem: nil,
                                  action: .connect(enabled: false), canDelete: false, offersBondRepair: false,
                                  canRepair: false)
        }
        guard s.bridgePaired else {
            return PhoneCardState(connection: .unavailable, detail: pairBridgeFirstText, problem: nil,
                                  action: .connect(enabled: false), canDelete: true, offersBondRepair: false, canRepair: false)
        }
        if s.bridgeKeyRejected, s.bridgeLink != .ready {
            return PhoneCardState(connection: .unavailable, detail: nil, problem: pairAgainText,
                                  action: .connect(enabled: false), canDelete: true, offersBondRepair: false, canRepair: false)
        }
        var detail: String?
        switch s.phoneLink {
        case .open(let peer) where peer == address: detail = L("Bluetooth connected", "蓝牙已连接")
        case .connecting(let peer) where peer == address: detail = L("Bluetooth connecting…", "蓝牙正在连接…")
        default: break
        }
        return PhoneCardState(connection: .idle, detail: detail, problem: hintForPhone,
                              action: .connect(enabled: true), canDelete: true, offersBondRepair: bondRepair,
                              canRepair: repairAllowed)
    }
}
