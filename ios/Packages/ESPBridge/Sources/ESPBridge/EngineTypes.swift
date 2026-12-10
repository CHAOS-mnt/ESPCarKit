// SPDX-License-Identifier: GPL-3.0-or-later
//
// Public value types of BridgeClientEngine: configuration, states, events, errors, counters.
//
// Language (docs/IOS_ARCHITECTURE.md §9c): `description` / `describe(transportName:)` stay English (the log); the texts
// a screen shows come from `userText` (both languages, `LocalizedText`). Protocol names, codes and addresses inside them
// stay as they are.
import Foundation
import AppLocalization

/// Engine configuration. The PSK is never printed (`description` redacts it).
public struct BridgeClientConfiguration: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    /// HELLO.name, log only on the Bridge (≤ 32 UTF-8 bytes on the wire).
    public var clientName: String
    public var minVersion: UInt8
    public var maxVersion: UInt8
    /// The access token (§4.3: HMAC key = its UTF-8 bytes; also the key material of the §4.6 session keys). nil = none
    /// configured: only a pairing connection (§4.5, which derives one) or the one try with an interrupted pairing's key
    /// can then authenticate; any other connection ends with `.pskRequired`.
    public var psk: String?
    /// Our own limit for HELLO → BRIDGE_READY (the Bridge's own limit for HELLO + AUTH is 5 s, §4).
    public var handshakeTimeout: Double
    /// Per-command timeout (RESPONSE only means "accepted", so it is normally immediate).
    public var commandTimeout: Double
    /// Commands without a RESPONSE yet (PINGs included); more are refused with `.tooManyPending`.
    public var maxPendingRequests: Int
    /// Heartbeat basis when HELLO_ACK.idle_timeout_s = 0 (the Bridge has no idle timeout): PING every
    /// value / 3 and treat the link as dead after value seconds without any frame. Default nil, as §9.2
    /// says: with idle_timeout_s = 0 the Host sends no heartbeat and applies no liveness rule (TCP
    /// keepalive only). Setting it deviates from the spec deliberately.
    public var heartbeatFallbackIdleTimeout: Double?
    /// Overrides the dead-link timeout (default: the idle timeout, §9.2 recommendation).
    public var deadLinkTimeout: Double?
    /// §8.4 / §9.2: the dead-link rule is suspended while a write is in flight. A write that took at least
    /// this long counts as blocked by backpressure (the Bridge could not answer our PINGs meanwhile), so
    /// the silence window restarts when it completes (same threshold as bridge_client.py).
    public var blockedWriteThreshold: Double
    public var queueLimits: BridgeOutboundQueue.Limits
    public var autoConnect: RfcommAutoConnectConfiguration
    /// Answer PAIRING_CONFIRM_REQUEST with accept automatically (the event is still reported).
    public var autoAcceptPairingRequests: Bool
    /// Host-side guard: CONNECTING without RFCOMM_OPENED / RFCOMM_CONNECT_FAILED for this long counts as
    /// a failed attempt (the Bridge's own guard is 30 s, §5.3).
    public var connectingGuardTimeout: Double
    /// §5.11: BUSY to INQUIRY_START is temporary (an RFCOMM session being torn down: up to ~10 s, §5.3; a scan
    /// of the previous Host session being stopped: up to ~5 s). Retried every `BridgeProtocol.inquiryBusyRetryDelay`
    /// until this long after the first INQUIRY_START actually sent (not after the `startInquiry` call: the support
    /// probe and closing RFCOMM for the scan do not count), then reported as `.busy`.
    public var inquiryBusyRetryWindow: Double
    /// Host-side guard: a running scan without INQUIRY_COMPLETE for duration × 1.28 s + this long is treated as
    /// ended (`.aborted(.noCompletion)`), so RFCOMM auto-connect cannot stay paused forever.
    public var inquiryCompletionGrace: Double
    /// `startInquiry(disconnectingRFCOMM: true)`: how long to wait for the RFCOMM session / outgoing connect to
    /// be gone before giving up with `.rfcommActive`.
    public var inquiryRFCOMMReleaseTimeout: Double
    /// At most this many devices are kept in `inquiryResults` per scan; further new addresses are only counted
    /// (`inquiryResultsNotShown`).
    public var inquiryMaxResults: Int

    public init(clientName: String = "ESPCarKit", minVersion: UInt8 = BridgeProtocol.version,
                maxVersion: UInt8 = BridgeProtocol.version, psk: String? = nil,
                handshakeTimeout: Double = BridgeProtocol.bridgeHandshakeTimeout, commandTimeout: Double = 5,
                maxPendingRequests: Int = 32, heartbeatFallbackIdleTimeout: Double? = nil,
                deadLinkTimeout: Double? = nil, blockedWriteThreshold: Double = 0.1,
                queueLimits: BridgeOutboundQueue.Limits = .init(),
                autoConnect: RfcommAutoConnectConfiguration = .init(), autoAcceptPairingRequests: Bool = false,
                connectingGuardTimeout: Double = BridgeProtocol.rfcommConnectGuardTimeout + 10,
                inquiryBusyRetryWindow: Double = 12, inquiryCompletionGrace: Double = 15,
                inquiryRFCOMMReleaseTimeout: Double = 15, inquiryMaxResults: Int = 64) {
        self.clientName = clientName
        self.minVersion = minVersion
        self.maxVersion = maxVersion
        self.psk = psk
        self.handshakeTimeout = handshakeTimeout
        self.commandTimeout = commandTimeout
        self.maxPendingRequests = max(1, maxPendingRequests)
        self.heartbeatFallbackIdleTimeout = heartbeatFallbackIdleTimeout
        self.deadLinkTimeout = deadLinkTimeout
        self.blockedWriteThreshold = max(0, blockedWriteThreshold)
        self.queueLimits = queueLimits
        self.autoConnect = autoConnect
        self.autoAcceptPairingRequests = autoAcceptPairingRequests
        self.connectingGuardTimeout = connectingGuardTimeout
        self.inquiryBusyRetryWindow = max(0, inquiryBusyRetryWindow)
        self.inquiryCompletionGrace = max(0, inquiryCompletionGrace)
        self.inquiryRFCOMMReleaseTimeout = max(0, inquiryRFCOMMReleaseTimeout)
        self.inquiryMaxResults = max(0, inquiryMaxResults)
    }

    public var description: String {
        "BridgeClientConfiguration(name: \(clientName), versions: \(minVersion)...\(maxVersion), "
            + "psk: \(psk == nil ? "none" : "<redacted>"), autoConnect: \(autoConnect.enabled))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}

/// Connection phase of the Host session (§9.1, Host view).
public enum BridgeLinkPhase: Equatable, Sendable, CustomStringConvertible {
    /// No TCP connection (initial, or after the link closed).
    case disconnected
    /// HELLO sent.
    case awaitingHelloAck
    /// Pairing connections only (§4.5): PAIR_REQUEST sent instead of AUTH.
    case awaitingPairResponse
    /// AUTH sent.
    case awaitingAuthOk
    /// AUTH_OK verified, waiting for the snapshot.
    case awaitingBridgeReady
    /// BRIDGE_READY received; commands and DATA allowed.
    case ready

    public var isHandshaking: Bool {
        self == .awaitingHelloAck || self == .awaitingPairResponse || self == .awaitingAuthOk
            || self == .awaitingBridgeReady
    }

    public var description: String {
        switch self {
        case .disconnected: return "disconnected"
        case .awaitingHelloAck: return "awaiting HELLO_ACK"
        case .awaitingPairResponse: return "awaiting PAIR_RESPONSE"
        case .awaitingAuthOk: return "awaiting AUTH_OK"
        case .awaitingBridgeReady: return "awaiting BRIDGE_READY"
        case .ready: return "ready"
        }
    }
}

/// Why the Bridge link (TCP Host session) ended.
public enum BridgeLinkCloseReason: Equatable, Sendable, CustomStringConvertible {
    /// `close()` was called.
    case localRequest
    /// The TCP connection failed or was closed without an ERROR frame.
    case transportLost(String?)
    /// The Bridge sent a fatal ERROR frame (§10).
    case bridgeError(BridgeErrorMessage)
    /// No BRIDGE_READY within `handshakeTimeout`.
    case handshakeTimeout
    /// No frame received for the dead-link timeout (§9.2).
    case deadLink(silentFor: Double)
    /// HELLO_ACK selected a version outside our range.
    case versionMismatch(bridgeVersion: UInt8)
    /// HELLO_ACK shows a bridge this app cannot use, because session encryption is mandatory (§4.6): closed before
    /// anything but HELLO was sent (no AUTH, no PAIR_REQUEST). Never retried automatically; on a pairing connection too.
    case bridgeUnsupported(BridgeUnsupportedReason)
    /// The Bridge requires authentication but no PSK is configured.
    case pskRequired
    /// AUTH_OK's mac_bridge does not verify: the Bridge does not hold our PSK.
    case bridgeAuthenticationFailed
    /// Framing error (BAD_MAGIC / FRAME_TOO_LARGE), unexpected or malformed handshake message.
    case protocolViolation(String)
    /// A pairing connection (§4.5) ended before the new PSK was verified. Never retried automatically.
    case pairingFailed(BridgePairingFailure)
    /// A frame of the encrypted session did not verify or was shorter than 16 bytes (§4.6): ERROR(DECRYPT_FAILED) was
    /// sent (sealed) and the link closed; no resync. Retried with back-off, but `ReconnectPolicy` stops after
    /// `maxConsecutiveDecryptFailures` in a row.
    case decryptFailed(BridgeDecryptError)

    /// false: retrying cannot succeed without a configuration change (§9.4); do not reconnect automatically.
    public var isRetryable: Bool {
        switch self {
        case .bridgeError(let e): return e.code.isRetryable
        case .versionMismatch, .bridgeUnsupported, .pskRequired, .bridgeAuthenticationFailed, .pairingFailed:
            return false
        case .localRequest, .transportLost, .handshakeTimeout, .deadLink, .protocolViolation, .decryptFailed: return true
        }
    }

    public var requiresConfigurationChange: Bool { !isRetryable }

    /// A frame of an encrypted session did not verify, on our side (`.decryptFailed`) or on the Bridge's
    /// (ERROR(DECRYPT_FAILED)). `ReconnectPolicy` bounds the retries of these.
    public var isDecryptFailure: Bool {
        switch self {
        case .decryptFailed: return true
        case .bridgeError(let e): return e.code == .decryptFailed
        default: return false
        }
    }

    /// The Bridge does not (or no longer) accept the PSK this connection used: AUTH_FAILED during the handshake or
    /// later (a long press on the bridge clears its binding and drops the online Host with AUTH_FAILED, §4.5), or
    /// AUTH_OK's MAC does not verify (the bridge holds another PSK). With a stored key this means "pair again".
    /// Not retryable either way (unchanged).
    public var suggestsPairingAgain: Bool {
        switch self {
        case .bridgeError(let e): return e.code == .authFailed
        case .bridgeAuthenticationFailed: return true
        default: return false
        }
    }

    public var description: String { describe(transportName: "Bridge") }

    /// Same text as `description`, with the name of the byte-stream bearer (the app passes "Bluetooth LE", §14) in the
    /// `transportLost` case.
    public func describe(transportName: String) -> String {
        switch self {
        case .localRequest: return "closed by the app"
        case .transportLost(let why): return "\(transportName) connection lost" + (why.map { ": \($0)" } ?? "")
        case .bridgeError(let e) where e.code == .encryptionRequired:
            // We always request encryption, so the bridge did not see our HELLO as sent.
            return "the bridge says this connection did not request encryption, although this app always does "
                + "(ERROR ENCRYPTION_REQUIRED): something on the way may have altered the handshake"
        case .bridgeError(let e) where e.code == .decryptFailed:
            return "the bridge could not verify an encrypted frame from this device (ERROR DECRYPT_FAILED)"
        case .bridgeError(let e): return "bridge sent ERROR \(e)"
        case .handshakeTimeout: return "handshake timed out"
        case .deadLink(let s): return String(format: "no frame from the bridge for %.1f s", s)
        case .versionMismatch(let v): return "bridge selected unsupported protocol version \(v)"
        case .bridgeUnsupported(let why): return why.description
        case .pskRequired: return "the bridge requires a PSK but none is configured"
        case .bridgeAuthenticationFailed: return "the bridge's AUTH_OK MAC does not verify (different PSK)"
        case .protocolViolation(let why): return "protocol violation: \(why)"
        case .pairingFailed(let failure): return "pairing failed: \(failure)"
        case .decryptFailed(let why): return "a frame from the bridge did not verify (DECRYPT_FAILED: \(why))"
        }
    }

    /// `describe(transportName:)` in both languages (its `english` is exactly that text). `transportDetail`: the bearer's
    /// own text for `transportLost`, in both languages; its `english` must be the reason's string (the app passes what
    /// it handed to `transportClosed(now:error:)`). Without it the reason's string is shown as it is.
    public func userText(transportName: LocalizedText, transportDetail: LocalizedText? = nil) -> LocalizedText {
        switch self {
        case .localRequest: return LocalizedText("closed by the app", "已由 App 关闭")
        case .transportLost(let why):
            let detail = transportDetail ?? why.map(LocalizedText.init(verbatim:))
            return LocalizedText("\(transportName.english) connection lost", "\(transportName.chinese)连接中断")
                + (detail.map { LocalizedText(": ", "：") + $0 } ?? LocalizedText(verbatim: ""))
        case .bridgeError(let e) where e.code == .encryptionRequired:
            return LocalizedText(describe(transportName: transportName.english),
                                 "桥接器报告此连接没有请求加密，但本 App 总是会请求（ERROR ENCRYPTION_REQUIRED）："
                                    + "传输途中握手内容可能被篡改")
        case .bridgeError(let e) where e.code == .decryptFailed:
            return LocalizedText(describe(transportName: transportName.english),
                                 "桥接器无法验证来自此设备的加密帧（ERROR DECRYPT_FAILED）")
        case .bridgeError(let e): return LocalizedText("bridge sent ERROR \(e)", "桥接器发送了 ERROR \(e)")
        case .handshakeTimeout: return LocalizedText("handshake timed out", "握手超时")
        case .deadLink(let s):
            return LocalizedText(String(format: "no frame from the bridge for %.1f s", s),
                                 String(format: "%.1f 秒内没有收到桥接器的任何帧", s))
        case .versionMismatch(let v):
            return LocalizedText("bridge selected unsupported protocol version \(v)", "桥接器选择了不支持的协议版本 \(v)")
        case .bridgeUnsupported(let why): return why.userText
        case .pskRequired: return LocalizedText("the bridge requires a PSK but none is configured", "桥接器要求 PSK，但没有配置")
        case .bridgeAuthenticationFailed:
            return LocalizedText("the bridge's AUTH_OK MAC does not verify (different PSK)", "桥接器的 AUTH_OK MAC 验证失败（PSK 不同）")
        case .protocolViolation(let why): return LocalizedText("protocol violation: \(why)", "协议错误：\(why)")
        case .pairingFailed(let failure): return LocalizedText("pairing failed: ", "配对失败：") + failure.userText
        case .decryptFailed(let why):
            return LocalizedText("a frame from the bridge did not verify (DECRYPT_FAILED: \(why))",
                                 "来自桥接器的一帧未通过验证（DECRYPT_FAILED：\(why)）")
        }
    }
}

/// Why a bridge cannot be used at all (`BridgeLinkCloseReason.bridgeUnsupported`): session encryption (§4.6) is
/// mandatory. `description` is the English text (the log); screens show `userText.current`.
public enum BridgeUnsupportedReason: Equatable, Sendable, CustomStringConvertible {
    /// HELLO_ACK lacks ENCRYPTED although HELLO requested it: firmware without §4.6 — or a path that stripped the request
    /// bit, which looks exactly the same.
    case noEncryption
    /// HELLO_ACK has AUTH_REQUIRED = 0: the bridge was built without authentication (it has no PSK, so it cannot encrypt).
    case authenticationDisabled

    public var description: String { userText.english }

    /// The text for the user, in both languages.
    public var userText: LocalizedText {
        switch self {
        case .noEncryption:
            return LocalizedText("This bridge does not support encrypted sessions. Update the ESP32 firmware.",
                                 "此桥接器不支持加密会话。请更新 ESP32 固件。")
        case .authenticationDisabled:
            return LocalizedText("This bridge was built without authentication and cannot be used.",
                                 "此桥接器构建时未启用认证，无法使用。")
        }
    }
}

/// One RFCOMM session as seen by the Host.
public struct RfcommSession: Equatable, Sendable {
    public var sessionID: UInt16
    /// The phone.
    public var remoteAddress: BDAddr
    /// The Bridge's own BD_ADDR (from BRIDGE_READY / BT_STATE), if known. Never all-zero: the Bridge reports
    /// zero until its controller is WORKING (§6.2 / §7), which means "unknown" (nil), not an address.
    public var localAddress: BDAddr?
    public var channel: UInt8
    public var direction: BridgeLinkDirection
    public var mtu: UInt16
    /// Adopted from a Status Body snapshot instead of an RFCOMM_OPENED event.
    public var fromSnapshot: Bool

    public init(sessionID: UInt16, remoteAddress: BDAddr, localAddress: BDAddr?, channel: UInt8,
                direction: BridgeLinkDirection, mtu: UInt16, fromSnapshot: Bool = false) {
        self.sessionID = sessionID
        self.remoteAddress = remoteAddress
        self.localAddress = localAddress?.nonZero
        self.channel = channel
        self.direction = direction
        self.mtu = mtu
        self.fromSnapshot = fromSnapshot
    }
}

/// §9.5 RFCOMM session state (Host view).
public enum RfcommSessionState: Equatable, Sendable, CustomStringConvertible {
    case idle
    /// RFCOMM_CONNECT accepted (address nil when only known from a snapshot's "connecting" flag).
    case connecting(BDAddr?)
    case open(RfcommSession)

    public var session: RfcommSession? {
        if case .open(let s) = self { return s }
        return nil
    }

    public var description: String {
        switch self {
        case .idle: return "IDLE"
        case .connecting(let a): return "CONNECTING" + (a.map { " \($0)" } ?? "")
        case .open(let s): return "OPEN session \(s.sessionID) \(s.remoteAddress)"
        }
    }
}

/// Why an RFCOMM session ended, from the Host's point of view.
public enum RfcommSessionEndReason: Equatable, Sendable, CustomStringConvertible {
    /// RFCOMM_CLOSED from the Bridge.
    case bridge(RfcommCloseReason, hciReason: UInt8)
    /// The Bridge link ended (the Bridge closes RFCOMM when the Host session ends, §9.3).
    case linkClosed(BridgeLinkCloseReason)
    /// RFCOMM_OPENED for another session arrived while this one was open (the Bridge supports one session).
    case superseded(byNewSessionID: UInt16)
    /// A BRIDGE_READY snapshot no longer lists this session.
    case resynchronized

    public var description: String {
        switch self {
        case let .bridge(reason, hci): return "RFCOMM_CLOSED \(reason)" + (hci != 0 ? String(format: " hci=0x%02X", hci) : "")
        case .linkClosed(let r): return "bridge link closed (\(r))"
        case .superseded(let sid): return "superseded by session \(sid)"
        case .resynchronized: return "not in BRIDGE_READY snapshot"
        }
    }
}

/// Failure of a command issued through the engine.
public enum BridgeCommandError: Error, Equatable, Sendable, CustomStringConvertible {
    /// Not READY.
    case notReady
    /// `maxPendingRequests` reached, or no free request ID.
    case tooManyPending
    case timeout
    /// The link closed before the RESPONSE arrived.
    case linkClosed
    /// RESPONSE with status ≠ OK.
    case failed(status: BridgeErrorCode, detail: UInt16)
    /// RESPONSE (or its body) too short / malformed (§2: too-short responses are an error).
    case malformedResponse(String)
    case invalidArgument(String)

    public var description: String {
        switch self {
        case .notReady: return "bridge not ready"
        case .tooManyPending: return "too many pending requests"
        case .timeout: return "no RESPONSE in time"
        case .linkClosed: return "bridge link closed"
        case let .failed(status, detail): return "\(status.name)" + (detail != 0 ? String(format: " (detail 0x%04X)", detail) : "")
        case .malformedResponse(let why): return "malformed RESPONSE: \(why)"
        case .invalidArgument(let why): return "invalid argument: \(why)"
        }
    }
}

/// Why `BridgeClientEngine.startInquiry` / `cancelInquiry` failed (§5.11).
public enum BridgeInquiryError: Error, Equatable, Sendable, CustomStringConvertible {
    /// RESPONSE(UNSUPPORTED): the bridge firmware does not support scanning. Remembered for the connection
    /// (`inquirySupported == false`); later calls fail locally with this error.
    case unsupported
    /// Refused locally: an RFCOMM session is open or being connected (scan and RFCOMM are mutually exclusive,
    /// §5.11). The session is left alone; `startInquiry(disconnectingRFCOMM: true)` closes it first.
    case rfcommActive(RfcommSessionState)
    /// `startInquiry(disconnectingRFCOMM: true)`: the phone opened a new RFCOMM session again after each
    /// RFCOMM_DISCONNECT for the scan (the original one plus `reopened` more, the limit); given up.
    case rfcommKeptReopening(reopened: Int)
    /// Refused locally: a scan is already running or being started.
    case alreadyScanning
    /// RESPONSE(BUSY) still after `inquiryBusyRetryWindow` of 1 s retries.
    case busy
    /// `durationUnits` outside 1...48.
    case invalidDuration(UInt8)
    /// RESPONSE(BT_NOT_READY): the Bluetooth controller is not WORKING.
    case bluetoothNotReady
    /// RESPONSE(BT_ERROR): the controller refused to start; `detail` is the stack / HCI status.
    case bluetoothError(detail: UInt16)
    /// `cancelInquiry()` before the Bridge accepted the scan.
    case cancelled
    /// A new BRIDGE_READY snapshot arrived before the Bridge accepted the scan.
    case resynchronized
    /// Not READY, link closed, timeout, other RESPONSE status…
    case command(BridgeCommandError)

    public var description: String {
        switch self {
        case .unsupported: return "the bridge firmware does not support scanning"
        case .rfcommActive(let s): return "an RFCOMM session is active (\(s)); disconnect the phone first"
        case .rfcommKeptReopening(let n):
            return "the phone reconnected over RFCOMM \(n) times while its session was being closed for the scan; "
                + "gave up (try again, or switch the phone's Bluetooth off first)"
        case .alreadyScanning: return "a scan is already running"
        case .busy: return "the bridge stayed BUSY"
        case .invalidDuration(let d): return "scan duration \(d) outside 1...48"
        case .bluetoothNotReady: return "Bluetooth controller not ready"
        case .bluetoothError(let d): return String(format: "Bluetooth controller refused the scan (0x%04X)", d)
        case .cancelled: return "scan cancelled before it started"
        case .resynchronized: return "bridge state resynchronised before the scan started"
        case .command(let e): return "\(e)"
        }
    }

    /// `description` in both languages (its `english` is exactly that text), for a screen. RFCOMM states and command
    /// errors (status code names) stay as they are.
    public var userText: LocalizedText {
        switch self {
        case .unsupported: return LocalizedText(description, "桥接器固件不支持搜索")
        case .rfcommActive(let s): return LocalizedText(description, "有一个 RFCOMM 会话正在进行（\(s)），请先断开 iPhone")
        case .rfcommKeptReopening(let n):
            return LocalizedText(description, "为搜索关闭会话时，iPhone 通过 RFCOMM 重新连接了 \(n) 次，已放弃（请重试，或先关闭 iPhone 的蓝牙）")
        case .alreadyScanning: return LocalizedText(description, "搜索已在进行")
        case .busy: return LocalizedText(description, "桥接器一直处于 BUSY")
        case .invalidDuration(let d): return LocalizedText(description, "搜索时长 \(d) 不在 1...48 之内")
        case .bluetoothNotReady: return LocalizedText(description, "蓝牙控制器未就绪")
        case .bluetoothError(let d): return LocalizedText(description, String(format: "蓝牙控制器拒绝了搜索（0x%04X）", d))
        case .cancelled: return LocalizedText(description, "搜索在开始前已取消")
        case .resynchronized: return LocalizedText(description, "搜索开始前桥接器状态已重新同步")
        case .command: return LocalizedText(verbatim: description)
        }
    }
}

/// Successful result of `BridgeClientEngine.cancelInquiry`.
public enum BridgeInquiryCancelResult: Equatable, Sendable {
    /// RESPONSE(OK): the scan is stopping; INQUIRY_COMPLETE follows (reason usually 1, 2 if the controller did
    /// not confirm).
    case stopping
    /// No scan to stop: none was running, it had already ended (INQUIRY_COMPLETE(0) may overtake the cancel,
    /// whose RESPONSE is then NOT_CONNECTED, §5.11), or a scan still being started was abandoned locally.
    case notRunning
}

/// Why the engine ended a scan without INQUIRY_COMPLETE.
public enum BridgeInquiryAbortReason: Equatable, Sendable, CustomStringConvertible {
    /// The Bridge link closed (the Bridge cancels the scan when the Host session ends, §5.11).
    case linkClosed
    /// A new BRIDGE_READY snapshot (the scan belonged to the state before it).
    case resynchronized
    /// No INQUIRY_COMPLETE within duration × 1.28 s + `inquiryCompletionGrace`.
    case noCompletion
    /// INQUIRY_CANCEL was answered NOT_CONNECTED although no INQUIRY_COMPLETE had arrived.
    case notRunningOnBridge

    public var description: String {
        switch self {
        case .linkClosed: return "bridge link closed"
        case .resynchronized: return "bridge state resynchronised"
        case .noCompletion: return "no INQUIRY_COMPLETE in time"
        case .notRunningOnBridge: return "bridge reports no scan running"
        }
    }

    /// `description` in both languages (its `english` is exactly that text), for a screen.
    public var userText: LocalizedText {
        switch self {
        case .linkClosed: return LocalizedText(description, "桥接器连接已关闭")
        case .resynchronized: return LocalizedText(description, "桥接器状态已重新同步")
        case .noCompletion: return LocalizedText(description, "未及时收到 INQUIRY_COMPLETE")
        case .notRunningOnBridge: return LocalizedText(description, "桥接器报告没有正在进行的搜索")
        }
    }
}

/// How a scan that the Bridge accepted ended.
public enum BridgeInquiryEnd: Equatable, Sendable, CustomStringConvertible {
    case completed(InquiryCompleteEvent)
    case aborted(BridgeInquiryAbortReason)

    public var description: String {
        switch self {
        case .completed(let e): return "INQUIRY_COMPLETE \(e)"
        case .aborted(let r): return "aborted (\(r))"
        }
    }
}

/// Bridge-side state as rebuilt from BRIDGE_READY and the incremental events (for UI / policy).
public struct BridgeStateModel: Equatable, Sendable {
    public var btState: BTControllerState?
    public var flags: BridgeStatusFlags = []
    public var localAddress: BDAddr?
    public var aclPeer: BDAddr?
    public var aclDirection: BridgeLinkDirection?
    /// nil = unknown (e.g. after a pairing completed).
    public var bondCount: Int?
    /// Last LIST_BONDS result; nil when unknown or stale.
    public var bonds: [BondEntry]?
    public var serverChannel: UInt8 = 0
    public var pairingRemainingSeconds: UInt16 = 0
    /// Bluetooth local name from the last Status Body.
    public var name: String?
    /// Last BRIDGE_READY or GET_STATUS body.
    public var lastStatus: BridgeStatusBody?
    public var lastStatusTime: Double?
    /// A PAIRING_CONFIRM_REQUEST waiting for `replyToPairing` (cleared by PAIRING_COMPLETE / reconnect).
    public var pendingPairingConfirm: PairingConfirmRequestEvent?
    public var lastPairingResult: PairingCompleteEvent?

    public init() {}

    public var pairingMode: Bool { flags.contains(.pairingMode) }
    public var bluetoothWorking: Bool { btState == .working }
}

/// Counters for diagnostics. Byte counts are of payloads unless named otherwise.
public struct BridgeCounters: Equatable, Sendable {
    /// TCP connections started (`transportConnected`).
    public var connections = 0
    /// Handshakes that reached BRIDGE_READY.
    public var readyCount = 0
    public var bytesReceived = 0
    public var bytesSent = 0
    public var framesReceived = 0
    public var framesSent = 0
    public var dataBytesReceived = 0
    /// DATA payload bytes handed to the transport.
    public var dataBytesSent = 0
    /// DATA frames / bytes received for a session that is not the current one (§8.2).
    public var droppedDataFrames = 0
    public var droppedDataBytes = 0
    /// Queued outbound DATA discarded because its session closed.
    public var discardedOutboundDataBytes = 0
    public var sendsRejected = 0
    public var unknownFrames = 0
    /// Events / frames that could not be decoded or were not allowed in the current state (ignored).
    public var ignoredFrames = 0
    /// Duplicate or stale events tolerated (repeated RFCOMM_OPENED, CLOSED for another session…).
    public var toleratedEvents = 0
    public var unmatchedResponses = 0
    public var commandsSent = 0
    public var commandTimeouts = 0
    public var pingsSent = 0
    public var pongsReceived = 0
    public var lastPingRoundTrip: Double?
    public var rfcommConnectAttempts = 0
    public var rfcommSessionsOpened = 0
    public var errorFramesSent = 0

    public init() {}
}

/// Everything the engine reports. Delivered through `BridgeClientEngine.onEvent`, in order, after the
/// engine's state is consistent (never re-entrantly in the middle of processing an input).
public enum BridgeEngineEvent: Equatable, Sendable {
    case phaseChanged(BridgeLinkPhase)
    /// HELLO_ACK accepted (bridge name, firmware, limits).
    case helloAccepted(HelloAckMessage)
    /// Pairing connections only (§4.5): AUTH_OK's mac_bridge verified with the PSK this pairing derived, so the Bridge
    /// has stored it too. Store it now (it replaces any earlier PSK); the engine already uses it for this and later
    /// connections (`configuration.psk`). Follows `.phaseChanged(.awaitingBridgeReady)`, precedes `.ready`.
    case paired(BridgePairedKey)
    /// BRIDGE_READY: the Host session is READY (always encrypted, §4.6); local state was rebuilt from this snapshot.
    case ready(BridgeStatusBody)
    case btStateChanged(BTStateEvent)
    case aclConnected(ACLConnectedEvent)
    case aclDisconnected(ACLDisconnectedEvent)
    /// Show to the user and answer with `replyToPairing` (unless auto-accept is configured).
    case pairingConfirmRequest(PairingConfirmRequestEvent)
    case pairingComplete(PairingCompleteEvent)
    case rfcommStateChanged(RfcommSessionState)
    /// Precedes every `.data` of that session.
    case sessionOpened(RfcommSession)
    case sessionClosed(RfcommSession, RfcommSessionEndReason)
    case rfcommConnectFailed(RfcommConnectFailedEvent)
    /// RFCOMM bytes of the current session (arbitrary chunking).
    case data(sessionID: UInt16, Data)
    /// The DATA backlog drained to the low-water mark after a `.queuedAboveHighWater` send result.
    case sendWindowOpened
    case autoConnectStatusChanged(RfcommAutoConnectStatus)
    case bondsUpdated([BondEntry])
    /// GET_STATUS result (also stored in `state.lastStatus`).
    case statusUpdated(BridgeStatusBody)
    /// `BridgeClientEngine.failureHint` changed (nil: cleared, e.g. because an RFCOMM session opened).
    case failureHintChanged(BridgeFailureHint?)
    /// RESPONSE(OK) to INQUIRY_START: the Bridge is scanning; results follow, then `.inquiryEnded`.
    case inquiryStarted(durationUnits: UInt8)
    /// A device found by the running scan. Reported again for an address already reported when a later
    /// INQUIRY_RESULT carries a non-empty name that differs from the stored one (§6.9: the Bridge re-reports a
    /// device once when its first response had no name): consumers replace the entry by address. Repeats with
    /// nothing new are dropped, as are new addresses beyond `inquiryMaxResults` (counted in
    /// `inquiryResultsNotShown`).
    case inquiryResult(InquiryResultEvent)
    /// The running scan is over (INQUIRY_COMPLETE, or ended locally). RFCOMM auto-connect resumes.
    case inquiryEnded(BridgeInquiryEnd)
    /// The link is down; the I/O layer must close the TCP connection (after flushing `nextWrite`, which
    /// may hold a final ERROR frame) and decide about reconnecting (`ReconnectPolicy`).
    case linkClosed(BridgeLinkCloseReason)
    /// Non-fatal diagnostic (tolerated protocol oddities, auto-connect failures…). Never contains secrets
    /// or payload bytes.
    case warning(String)
}
