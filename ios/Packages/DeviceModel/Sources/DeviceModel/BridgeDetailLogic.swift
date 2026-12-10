// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition.
//
// What the ESP32 screen shows (`BridgeDetailViewController`: the detail screen opened from the ESP32 card, and the
// "Pair ESP32" sheet of the empty card), derived from the same plain snapshot as the cards (`DeviceStatusInput`) plus
// a few screen-only facts. Pure functions, no state.
//
// The main screen is for the user, so it stays simple: a header
// (name, one plain status line — none while idle —, firmware), the devices paired with the ESP32 that the user cannot see anywhere else,
// Pair Again / Try Again, Forget This Bridge, and one Diagnostics row. Every technical fact lives on the Diagnostics
// screen (`diagnostics`), read-only.
//
// Language (docs/IOS_ARCHITECTURE.md §9c): every title and description is built with `L()` when it is asked for; the
// technical values passed in (addresses, firmware, protocol and state names, the error texts the app hands over) are
// shown as they are given.
import Foundation
import ESPBridge
import AppLocalization

// MARK: - Header

/// The ESP32 screen's header: the status line under the bridge's name (no such line while idle).
public struct BridgeDetailHeader: Equatable, Sendable {
    public var indicator: BridgeIndicator
    /// One plain line (none while idle): the card's state text ("Connected", "Connecting…", "Can't connect", "Needs pairing again", …); nil
    /// while nothing happens: no status line then, and never "Not connected" (being disconnected is the normal state).
    /// The idle header is just the icon and the name (no "Connects over Bluetooth" line: the bridge is
    /// reached over Bluetooth LE only, so it would say nothing).
    public var status: String?
    /// What the user has to do (the card's hint) or the pairing step; nil when all is well.
    public var hint: String?
    /// A spinner next to the status (connecting, or a pairing step that waits for something other than the user).
    public var showsActivity: Bool

    public init(indicator: BridgeIndicator, status: String?, hint: String?, showsActivity: Bool) {
        self.indicator = indicator
        self.status = status
        self.hint = hint
        self.showsActivity = showsActivity
    }
}

// MARK: - Pairing with the bridge

/// The pairing attempt (BRIDGE_PROTOCOL.md §4.5) in the steps the screens distinguish (the app maps its
/// `ESP32PairingState` onto this).
public enum BridgePairingStep: Equatable, Sendable {
    case idle
    /// Bluetooth is not usable yet (off, not allowed, or its state not known yet).
    case waitingForBluetooth
    /// The search runs and has not seen a bridge with an open pairing window: press BOOT now.
    case waitingForPairingWindow
    /// A bridge with an open window was seen; the search collects a little longer.
    case lookingForBridge
    /// The user confirms the one candidate / picks one of `count` (a prompt is up). Never chosen automatically.
    case choosingBridge(count: Int)
    case connecting, exchangingKeys, verifying
    case paired
    case failed(String)
    case cancelled

    public var isActive: Bool {
        switch self {
        case .waitingForBluetooth, .waitingForPairingWindow, .lookingForBridge, .choosingBridge, .connecting,
             .exchangingKeys, .verifying:
            return true
        case .idle, .paired, .failed, .cancelled:
            return false
        }
    }
}

/// The button of the "Pair ESP32" sheet.
public enum BridgePairingButton: Equatable, Sendable {
    case pair, cancel, tryAgain

    public var title: String {
        switch self {
        case .pair: return L("Pair", "配对")
        case .cancel: return L("Cancel Pairing", "取消配对")
        case .tryAgain: return L("Try Again", "重试")
        }
    }
}

/// What the "Pair ESP32" sheet shows: one status row and one button.
public struct BridgePairingSheetState: Equatable, Sendable {
    public var indicator: BridgeIndicator
    public var title: String
    public var detail: String?
    public var showsActivity: Bool
    public var button: BridgePairingButton
}

// MARK: - Actions

/// What the Pair row of the detail screen does.
public enum BridgeDetailPairAction: Equatable, Sendable {
    /// Pair Again… (asks first; the new key replaces the stored one only once it is verified).
    case pairAgain
    /// A pairing started here runs: cancel it.
    case cancelPairing
}

public struct BridgeDetailActions: Equatable, Sendable {
    public var pair: BridgeDetailPairAction
    /// The Pair row can be tapped. Pair Again is not while an iPhone is connecting or CarPlay runs (pairing replaces the
    /// bridge link the session uses; the row says why, `BridgeDetailLogic.pairUnavailableDuringSessionText`); Cancel
    /// Pairing always is while a pairing runs.
    public var pairEnabled: Bool
    /// Connect again after the connection was given up (failed, refused bridge, Keychain unreadable), or look for a bridge
    /// that was not found right away (searching) instead of after the back-off.
    public var tryAgain: Bool
    public var forgetEnabled: Bool
    /// Forget is unavailable because an iPhone is connecting or CarPlay runs (the note says so).
    public var forgetBlockedBySession: Bool
}

// MARK: - Diagnostics

/// The facts the Diagnostics screen formats, filled by the app from its status snapshot.
public struct BridgeDiagnosticsInput: Equatable, Sendable {
    public var name: String?
    /// The bridge's Bluetooth (BR/EDR) address, from its characteristic or the remembered bridge.
    public var bluetoothAddress: String?
    public var rssi: Int?
    public var firmwareVersion: String?
    /// The protocol versions the bridge advertises ("1…1" from the carrier: minimum…maximum).
    public var protocolVersions: String?
    public var link: BridgeLinkState = .idle
    public var reconnectAttempts = 0
    /// §4.6: why the bridge was refused, if it was.
    public var unsupported: BridgeUnsupportedReason?
    public var keyStored = false
    public var keychainUnreadable = false
    /// Why the Keychain could not be read (never the key).
    public var keychainError: String?
    public var keyRejected = false
    /// When the stored key was set by pairing (nil: a key from before pairing existed, or none).
    public var keyPairedAt: Date?
    /// The pairings (bonds) the bridge reports, and how many it can keep.
    public var storedPairings: Int?
    public var maximumPairings = PhoneStore.maximumPhones
    public var bytesReceived = 0
    public var bytesSent = 0
    /// Why the connection was given up / last closed, the last ERROR frame of the bridge, why the last Bluetooth LE
    /// attempt ended, bridges skipped because they rejected a handshake.
    public var lastError: String?
    public var lastBridgeError: String?
    public var lastAttemptProblem: String?
    public var skippedBridges: [String] = []
    /// A CarPlay session (Connect on an iPhone card) runs: its section is shown.
    public var sessionRunning = false
    public var phoneLink: PhoneLinkState = .idle
    public var bluetoothOffDuringCarPlay = false
    /// What the bridge's automatic Bluetooth connection to the phone is doing ("connecting to …", "no target", …).
    public var phoneAutoConnect: String?
    /// The wireless setup stage in words, the invitation's fate ("StartSession sent 20 s ago; NO RTSP control
    /// connection from the phone"), the stage's last error, the automatic recovery's state.
    public var setupStage: String?
    public var invitation: String?
    public var setupError: String?
    public var recovery: String?
    public var automaticResets = 0
    /// The AirPlay receiver: listening port, Bonjour state, media session state.
    public var receiverPort: UInt16?
    public var bonjour: String?
    public var media: String?
    public var controlConnections = 0
    public var videoFrames = 0

    public init() {}
}

public struct BridgeDiagnosticsRow: Equatable, Hashable, Sendable {
    /// Unique within its section (the screen identifies rows by "section.row").
    public var id: String
    public var title: String
    public var value: String
    /// Monospaced digits (addresses, counters).
    public var numeric: Bool

    public init(id: String, title: String, value: String, numeric: Bool = false) {
        self.id = id
        self.title = title
        self.value = value
        self.numeric = numeric
    }
}

public struct BridgeDiagnosticsSection: Equatable, Sendable {
    public var id: String
    public var title: String
    public var rows: [BridgeDiagnosticsRow]
}

public enum BridgeDetailLogic {
    /// The one-sentence pairing instruction (the firmware opens pairing for 60 s on a short press of BOOT; the search
    /// waits for it after the tap, so the order does not matter).
    public static var pairInstruction: String {
        L("Tap Pair, then briefly press the BOOT button on the ESP32.", "轻点“配对”，然后短按 ESP32 上的 BOOT 按钮。")
    }
    /// Under the "press BOOT now" step: a new or reset bridge is open for pairing anyway.
    public static var newBridgeNote: String {
        L("A new or reset ESP32 also accepts pairing for 5 minutes after power-on.", "新的或已重置的 ESP32 在通电后 5 分钟内也接受配对。")
    }
    /// Under the disabled Pair Again row while a session owns the bridge link.
    public static var pairUnavailableDuringSessionText: String {
        L("Not available while CarPlay is connecting or connected", "CarPlay 正在连接或已连接时不可用")
    }

    // MARK: Header

    /// `pairingStep`: the running pairing attempt (Pair Again on this screen), else `.idle`.
    public static func header(_ s: DeviceStatusInput, pairingStep: BridgePairingStep = .idle,
                              bluetoothProblem: String? = nil) -> BridgeDetailHeader {
        if s.bridgePairing || pairingStep.isActive {
            let status = pairingStatus(pairingStep, bluetoothProblem: bluetoothProblem)
            return BridgeDetailHeader(indicator: status.indicator == .attention ? .attention : .busy,
                                      status: L("Pairing…", "正在配对…"), hint: status.title,
                                      showsActivity: status.showsActivity)
        }
        guard let card = DeviceCardLogic.bridgeCard(s) else {
            // Not paired (the screen is closed by the Display tab right after Forget).
            return BridgeDetailHeader(indicator: .idle, status: L("Not paired", "未配对"), hint: nil, showsActivity: false)
        }
        return BridgeDetailHeader(indicator: card.indicator, status: card.stateText, hint: card.hint,
                                  showsActivity: card.indicator == .busy)
    }

    // MARK: Pairing

    /// The pairing step in words: `title` is the one line (the sheet's status row, the detail header's hint).
    public static func pairingStatus(_ step: BridgePairingStep, bluetoothProblem: String?) -> BridgePairingSheetState {
        switch step {
        case .idle, .cancelled:
            return BridgePairingSheetState(indicator: .idle, title: L("Pair with your ESP32", "与你的 ESP32 配对"),
                                           detail: pairInstruction, showsActivity: false, button: .pair)
        case .waitingForBluetooth:
            if let bluetoothProblem {
                return BridgePairingSheetState(indicator: .attention, title: DeviceCardLogic.bluetoothUnavailableText,
                                               detail: bluetoothProblem, showsActivity: false, button: .cancel)
            }
            return BridgePairingSheetState(indicator: .busy, title: L("Waiting for Bluetooth…", "正在等待蓝牙…"), detail: nil,
                                           showsActivity: true, button: .cancel)
        case .waitingForPairingWindow:
            return BridgePairingSheetState(indicator: .busy,
                                           title: L("Press the BOOT button on the ESP32 now.", "现在请按 ESP32 上的 BOOT 按钮。"),
                                           detail: newBridgeNote, showsActivity: true, button: .cancel)
        case .lookingForBridge:
            return BridgePairingSheetState(indicator: .busy, title: L("Looking for your ESP32…", "正在查找你的 ESP32…"),
                                           detail: nil, showsActivity: true, button: .cancel)
        case .choosingBridge(let count):
            return BridgePairingSheetState(indicator: .busy,
                                           title: count == 1 ? L("Confirm the bridge to pair with.", "请确认要配对的桥接器。")
                                            : L("Choose the bridge to pair with.", "请选择要配对的桥接器。"),
                                           detail: nil, showsActivity: false, button: .cancel)
        case .connecting, .exchangingKeys, .verifying:
            return BridgePairingSheetState(indicator: .busy, title: L("Pairing…", "正在配对…"), detail: nil,
                                           showsActivity: true, button: .cancel)
        case .paired:
            return BridgePairingSheetState(indicator: .good, title: L("Paired", "已配对"), detail: nil, showsActivity: false,
                                           button: .pair)
        case .failed(let why):
            return BridgePairingSheetState(indicator: .attention, title: L("Pairing failed", "配对失败"), detail: why,
                                           showsActivity: false, button: .tryAgain)
        }
    }

    // MARK: Actions

    /// `sessionActive`: an iPhone is connecting or CarPlay runs (the receiver owns the bridge link).
    public static func actions(_ s: DeviceStatusInput, pairingActive: Bool, sessionActive: Bool) -> BridgeDetailActions {
        let pairing = s.bridgePairing || pairingActive
        var tryAgain = false
        // Also during a session: the bridge link is not the session's any more (it is kept while the app is in the
        // foreground), and a session waiting for it gains from the immediate attempt.
        if !pairing, !s.bridgeKeyRejected {
            if case .failed = s.bridgeLink { tryAgain = true }
            if s.bridgeUnsupportedText != nil, s.bridgeLink != .ready { tryAgain = true }
            if !s.bridgeKeyStored, s.keychainUnreadable, s.bridgeLink == .idle { tryAgain = true }
            // Searching (not found; the next attempt may be up to the back-off's maximum away): look again now.
            if s.bridgeLink == .searching { tryAgain = true }
        }
        return BridgeDetailActions(pair: pairing ? .cancelPairing : .pairAgain, pairEnabled: pairing || !sessionActive,
                                   tryAgain: tryAgain, forgetEnabled: !pairing && !sessionActive,
                                   forgetBlockedBySession: sessionActive)
    }

    // (The screen does not connect when it opens: the bridge link is kept up while the app is in the foreground,
    // `BridgeLinkPolicy`, so the screen only shows its state.)

    // MARK: Devices paired with the bridge

    /// The bridge's pairings that belong to no iPhone in the app's list (old phones, other devices): the user can
    /// see and remove them nowhere else, and they count toward the bridge's limit. The iPhones in the list are
    /// managed from their cards (Delete removes the pairing, Pair Again repairs it), so they are not repeated here.
    /// Neither are the pairings of iPhones deleted from the app whose removal from the bridge is still queued
    /// (`pendingDeletions`, `PhoneStore.pendingBondDeletions`): the app removes those itself.
    /// Unique (a duplicate would be a duplicate list identifier), sorted.
    public static func otherPairedDevices(bonds: [BDAddr], phones: [BDAddr], pendingDeletions: [BDAddr] = []) -> [BDAddr] {
        let known = Set(phones).union(pendingDeletions)
        return Array(Set(bonds).subtracting(known)).sorted()
    }

    // MARK: Diagnostics

    public static func diagnostics(_ d: BridgeDiagnosticsInput) -> [BridgeDiagnosticsSection] {
        var sections: [BridgeDiagnosticsSection] = []

        var bridge: [BridgeDiagnosticsRow] = []
        if let name = d.name, !name.isEmpty { bridge.append(.init(id: "name", title: L("Name", "名称"), value: name)) }
        if let address = d.bluetoothAddress {
            bridge.append(.init(id: "address", title: L("Bluetooth Address", "蓝牙地址"), value: address, numeric: true))
        }
        if let rssi = d.rssi, rssi != 127 {
            let signal = signalDescription(BridgeSignalStrength(rssi: rssi))
            bridge.append(.init(id: "signal", title: L("Signal", "信号"), value: "\(signal) · \(rssi) dBm", numeric: true))
        }
        if let firmware = d.firmwareVersion, !firmware.isEmpty {
            bridge.append(.init(id: "firmware", title: L("Firmware", "固件"), value: firmware))
        }
        if let versions = d.protocolVersions.flatMap(protocolDescription) {
            bridge.append(.init(id: "protocol", title: L("Protocol", "协议"), value: versions, numeric: true))
        }
        bridge.append(.init(id: "connection", title: L("Connection", "连接"), value: connectionDescription(d)))
        bridge.append(.init(id: "encryption", title: L("Encryption", "加密"), value: encryptionDescription(d)))
        bridge.append(.init(id: "key", title: L("Key", "密钥"), value: keyDescription(d)))
        if let stored = d.storedPairings {
            bridge.append(.init(id: "pairings", title: L("Stored Pairings", "已存储的配对"),
                                value: L("\(stored) of \(d.maximumPairings)", "\(stored) / \(d.maximumPairings)"),
                                numeric: true))
        }
        sections.append(BridgeDiagnosticsSection(id: "bridge", title: "ESP32", rows: bridge))

        sections.append(BridgeDiagnosticsSection(id: "counters", title: L("Counters", "计数"), rows: [
            .init(id: "reconnects", title: L("Reconnect Attempts", "重新连接次数"), value: "\(d.reconnectAttempts)", numeric: true),
            .init(id: "rx", title: L("Received", "已接收"), value: byteCount(d.bytesReceived), numeric: true),
            .init(id: "tx", title: L("Sent", "已发送"), value: byteCount(d.bytesSent), numeric: true),
            .init(id: "resets", title: L("Automatic Session Resets", "自动会话重置次数"), value: "\(d.automaticResets)",
                  numeric: true),
        ]))

        if d.sessionRunning {
            var session: [BridgeDiagnosticsRow] = [
                .init(id: "phone", title: L("iPhone Bluetooth", "iPhone 蓝牙"), value: phoneLinkDescription(d), numeric: true),
            ]
            if let auto = d.phoneAutoConnect, !auto.isEmpty {
                session.append(.init(id: "auto", title: L("Bluetooth Auto-Connect", "蓝牙自动连接"), value: auto, numeric: true))
            }
            if let stage = d.setupStage {
                session.append(.init(id: "setup", title: L("CarPlay Setup", "CarPlay 建立"), value: stage))
            }
            if let invitation = d.invitation {
                session.append(.init(id: "invitation", title: L("Invitation", "CarPlay 请求"), value: invitation))
            }
            if let recovery = d.recovery { session.append(.init(id: "recovery", title: L("Recovery", "恢复"), value: recovery)) }
            if d.receiverPort != nil || d.bonjour != nil {
                let parts = [d.receiverPort.map { L("Port \($0)", "端口 \($0)") }, d.bonjour.map { "Bonjour \($0)" }]
                    .compactMap { $0 }
                session.append(.init(id: "receiver", title: L("Receiver", "接收端"), value: parts.joined(separator: " · "),
                                     numeric: true))
            }
            session.append(.init(id: "airplay", title: "AirPlay",
                                 value: L("\(d.controlConnections) connection\(d.controlConnections == 1 ? "" : "s") · "
                                            + "\(d.videoFrames) frames",
                                          "\(d.controlConnections) 个连接 · \(d.videoFrames) 帧"),
                                 numeric: true))
            if let media = d.media { session.append(.init(id: "media", title: L("Media", "媒体"), value: media)) }
            sections.append(BridgeDiagnosticsSection(id: "session", title: L("CarPlay Session", "CarPlay 会话"), rows: session))
        }

        var errors: [BridgeDiagnosticsRow] = []
        if let error = d.lastError { errors.append(.init(id: "link", title: L("Connection", "连接"), value: error)) }
        if let error = d.lastBridgeError {
            errors.append(.init(id: "bridge", title: L("ESP32 Error", "ESP32 错误"), value: error))
        }
        if let problem = d.lastAttemptProblem {
            errors.append(.init(id: "attempt", title: L("Last Attempt", "上次尝试"), value: problem))
        }
        if let error = d.setupError { errors.append(.init(id: "setup", title: L("CarPlay Setup", "CarPlay 建立"), value: error)) }
        if !d.skippedBridges.isEmpty {
            errors.append(.init(id: "skipped", title: L("Skipped Bridges", "已跳过的桥接器"),
                                value: d.skippedBridges.joined(separator: ", "), numeric: true))
        }
        if !errors.isEmpty {
            sections.append(BridgeDiagnosticsSection(id: "errors", title: L("Last Errors", "最近的错误"), rows: errors))
        }
        return sections
    }

    /// The signal strength in words ("Strong" / "强", …).
    static func signalDescription(_ signal: BridgeSignalStrength) -> String {
        switch signal {
        case .strong: return L("Strong", "强")
        case .medium: return L("Medium", "中")
        case .weak: return L("Weak", "弱")
        case .unknown: return L("Unknown", "未知")
        }
    }

    /// "1…1" → "Version 1"; "1…2" → "Versions 1–2"; anything else as it is. nil when empty.
    static func protocolDescription(_ versions: String) -> String? {
        let parts = versions.components(separatedBy: "…")
        guard !versions.isEmpty else { return nil }
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return versions }
        return parts[0] == parts[1] ? L("Version \(parts[0])", "版本 \(parts[0])")
            : L("Versions \(parts[0])–\(parts[1])", "版本 \(parts[0])–\(parts[1])")
    }

    static func connectionDescription(_ d: BridgeDiagnosticsInput) -> String {
        switch d.link {
        case .ready: return L("Connected", "已连接")
        case .connecting(let reconnecting):
            return reconnecting && d.reconnectAttempts > 0
                ? L("Reconnecting (attempt \(d.reconnectAttempts))", "正在重新连接（第 \(d.reconnectAttempts) 次尝试）")
                : L("Connecting", "正在连接")
        case .searching:
            return L("Searching (attempt \(d.reconnectAttempts); not found last time)",
                     "正在搜索（第 \(d.reconnectAttempts) 次尝试；上次未找到）")
        case .failed: return L("Stopped (see Last Errors)", "已停止（见“最近的错误”）")
        case .idle: return L("Not connected", "未连接")
        }
    }

    static func encryptionDescription(_ d: BridgeDiagnosticsInput) -> String {
        let algorithm = BridgeSessionEncryption.algorithmName
        if d.link == .ready { return algorithm }
        switch d.unsupported {
        case .noEncryption?: return L("Not supported by this ESP32 (\(algorithm) required)", "此 ESP32 不支持（需要 \(algorithm)）")
        case .authenticationDisabled?: return L("Not possible: this ESP32 has no authentication", "无法加密：此 ESP32 没有认证")
        case nil: return L("\(algorithm) (always)", "\(algorithm)（始终）")
        }
    }

    /// In the interface language (§9c rule 6), so made when it is used.
    private static func pairedDateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = AppLocalization.language.displayLocale
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: date)
    }

    /// Where the key came from and whether it works — never the key.
    static func keyDescription(_ d: BridgeDiagnosticsInput) -> String {
        guard d.keyStored else {
            guard d.keychainUnreadable else { return L("None", "无") }
            return L("Can't be read from the Keychain right now" + (d.keychainError.map { " (\($0))" } ?? ""),
                     "暂时无法从钥匙串读取" + (d.keychainError.map { "（\($0)）" } ?? ""))
        }
        var text = d.keyPairedAt.map { date in
            let when = pairedDateText(date)
            return L("Paired on \(when)", "配对于 \(when)")
        } ?? L("Stored", "已存储")
        if d.keyRejected { text += L(" · rejected by the ESP32", " · 已被 ESP32 拒绝") }
        return text
    }

    static func phoneLinkDescription(_ d: BridgeDiagnosticsInput) -> String {
        if d.bluetoothOffDuringCarPlay { return L("Off during CarPlay (iPhone's request)", "CarPlay 期间关闭（iPhone 的请求）") }
        switch d.phoneLink {
        case .idle: return L("Not connected", "未连接")
        case .connecting(let address): return L("Connecting", "正在连接") + (address.map { " · \($0)" } ?? "")
        case .open(let address): return L("Connected", "已连接") + (address.map { " · \($0)" } ?? "")
        }
    }

    /// "512 bytes", "12.3 KB", "4.5 MB" (decimal units; the numbers are formatted locale-independently, only the word
    /// "bytes" follows the interface language).
    static func byteCount(_ bytes: Int) -> String {
        if bytes < 1_000 { return L("\(bytes) bytes", "\(bytes) 字节") }
        if bytes < 1_000_000 { return String(format: "%.1f KB", Double(bytes) / 1_000) }
        return String(format: "%.1f MB", Double(bytes) / 1_000_000)
    }
}
