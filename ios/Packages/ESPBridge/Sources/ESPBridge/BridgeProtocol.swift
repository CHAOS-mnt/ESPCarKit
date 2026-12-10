// SPDX-License-Identifier: GPL-3.0-or-later
//
// Constants and small value types of the ESP32 Bluetooth Classic Bridge Protocol v1.
// Source of truth: the ESP32 firmware (ESPCarKit-bridge repository, https://github.com/CHAOS-mnt/ESPCarKit-bridge),
// docs/BRIDGE_PROTOCOL.md (section numbers in comments).
import Foundation

/// Protocol constants (§1, §2, §4, §5, §8, §9).
public enum BridgeProtocol {
    /// The protocol version this client implements (§4.2: negotiated in HELLO / HELLO_ACK).
    public static let version: UInt8 = 1

    public static let frameMagic0: UInt8 = 0x45 // 'E'
    public static let frameMagic1: UInt8 = 0x42 // 'B'
    public static let headerSize = 8
    /// MAX_PAYLOAD (§2). `length > 4096` is FRAME_TOO_LARGE.
    public static let maxPayload = 4096
    /// DATA frames sent by the Bridge carry at most this many bytes (§8.1, informational).
    public static let bridgeDataEmitMax = 1024
    /// PING payload is 0..16 bytes (§5.12).
    public static let pingMaxPayload = 16

    /// HELLO.magic = "EBRG" (§4.1).
    public static let helloMagic: [UInt8] = [0x45, 0x42, 0x52, 0x47]
    /// HELLO.name_len is 0..32 (§4.1).
    public static let helloNameMax = 32
    /// ERROR.msg_len is 0..64 (§10).
    public static let errorMessageMax = 64
    public static let nonceLength = 16
    public static let macLength = 32
    /// HMAC labels (§4.3), ASCII without terminator.
    public static let authLabelHost: [UInt8] = Array("EBRG1 host".utf8)
    public static let authLabelBridge: [UInt8] = Array("EBRG1 bridge".utf8)

    /// The Bridge closes a connection that has not finished HELLO + AUTH within 5 s (§4).
    public static let bridgeHandshakeTimeout: Double = 5
    /// Default HELLO_ACK.idle_timeout_s (§9.2).
    public static let defaultIdleTimeout: Double = 15
    /// Pairing confirmations are auto-rejected by the Bridge after 25 s (§5.8).
    public static let pairingConfirmTimeout: Double = 25
    /// Bridge-internal guard timeout of RFCOMM_CONNECT (§5.3).
    public static let rfcommConnectGuardTimeout: Double = 30
    /// §8.4: the Bridge closes an RFCOMM session (RFCOMM_CLOSED(TX_STALL)) once it has stopped reading TCP
    /// and RFCOMM has not sent a byte for this long. A Host that wants out sooner must abort the TCP
    /// connection with a reset; a graceful FIN queues behind the data the Bridge has not read.
    public static let txStallTimeout: Double = 10
    /// §8.3: the Bridge drops a Host that has not accepted a single byte for this long (so keep reading).
    public static let slowHostTimeout: Double = 10
    /// Reconnect back-off recommendation (§9.4).
    public static let reconnectBackoffInitial: Double = 0.5
    public static let reconnectBackoffMaximum: Double = 5

    /// The iPhone's wireless iAP2 service UUID that RFCOMM_CONNECT(mode = 1) looks up via SDP
    /// (§11.5; docs/PROTOCOL_DIFF.md §1).
    public static let iAP2ServiceUUID = UUID(uuidString: "00000000-DECA-FADE-DECA-DEAFDECACAFE")!

    /// INQUIRY_START.duration is in units of 1.28 s, 1...48 (§5.11); other values are INVALID_PARAM.
    public static let inquiryDurationRange: ClosedRange<UInt8> = 1...48
    public static let inquiryDurationUnit: Double = 1.28
    /// 8 units ≈ 10.2 s (the §11.12 example).
    public static let inquiryDefaultDuration: UInt8 = 8
    /// INQUIRY_RESULT.name carries at most 32 bytes (§6.9).
    public static let inquiryNameMax = 32
    /// INQUIRY_RESULT.rssi value meaning "unknown" (§6.9).
    public static let inquiryRSSIUnknown: Int8 = 0x7F
    /// §5.11: a BUSY answer to INQUIRY_START / RFCOMM_CONNECT is temporary; retry after about 1 s.
    public static let inquiryBusyRetryDelay: Double = 1
}

/// Message types (§3).
public struct BridgeMessageType: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
    public var rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public init(_ rawValue: UInt8) { self.rawValue = rawValue }

    public static let hello = Self(0x01)
    public static let helloAck = Self(0x02)
    public static let auth = Self(0x03)
    public static let authOk = Self(0x04)
    public static let ping = Self(0x05)
    public static let pong = Self(0x06)
    /// Pairing (§4.5, optional, added to v1 after its release): the Host's / Bridge's ephemeral X25519 public key.
    public static let pairRequest = Self(0x07)
    public static let pairResponse = Self(0x08)
    public static let error = Self(0x0F)
    public static let getStatus = Self(0x20)
    public static let rfcommConnect = Self(0x21)
    public static let rfcommDisconnect = Self(0x22)
    public static let btDisconnect = Self(0x23)
    public static let setPairingMode = Self(0x24)
    public static let setConnectable = Self(0x25)
    public static let pairingReply = Self(0x26)
    public static let listBonds = Self(0x27)
    public static let deleteBond = Self(0x28)
    public static let clearBonds = Self(0x29)
    /// Added to v1 after its release (§5.11, §15): old firmware answers RESPONSE(UNSUPPORTED).
    public static let inquiryStart = Self(0x2A)
    public static let inquiryCancel = Self(0x2B)
    public static let response = Self(0x30)
    public static let bridgeReady = Self(0x40)
    public static let btState = Self(0x41)
    public static let aclConnected = Self(0x42)
    public static let aclDisconnected = Self(0x43)
    public static let pairingConfirmRequest = Self(0x44)
    public static let pairingComplete = Self(0x45)
    public static let rfcommOpened = Self(0x46)
    public static let rfcommClosed = Self(0x47)
    public static let rfcommConnectFailed = Self(0x48)
    public static let inquiryResult = Self(0x49)
    public static let inquiryComplete = Self(0x4A)
    public static let data = Self(0x50)

    /// Every type defined by protocol v1 (including the inquiry and pairing additions, §15).
    public static let allKnown: [BridgeMessageType] = [
        .hello, .helloAck, .auth, .authOk, .ping, .pong, .pairRequest, .pairResponse, .error,
        .getStatus, .rfcommConnect, .rfcommDisconnect, .btDisconnect, .setPairingMode, .setConnectable,
        .pairingReply, .listBonds, .deleteBond, .clearBonds, .inquiryStart, .inquiryCancel, .response,
        .bridgeReady, .btState, .aclConnected, .aclDisconnected, .pairingConfirmRequest, .pairingComplete,
        .rfcommOpened, .rfcommClosed, .rfcommConnectFailed, .inquiryResult, .inquiryComplete, .data,
    ]

    public var isKnown: Bool { Self.allKnown.contains(self) }
    /// 0x20...0x2B: commands (H→B, id = request id).
    public var isCommand: Bool { (0x20...0x2B).contains(rawValue) }
    /// 0x40...0x4A: events (B→H, id = 0).
    public var isEvent: Bool { (0x40...0x4A).contains(rawValue) }
    /// HELLO … AUTH_OK and PAIR_REQUEST / PAIR_RESPONSE (§4, §4.5).
    public var isHandshake: Bool { (0x01...0x04).contains(rawValue) || (0x07...0x08).contains(rawValue) }

    public var name: String {
        switch self {
        case .hello: return "HELLO"
        case .helloAck: return "HELLO_ACK"
        case .auth: return "AUTH"
        case .authOk: return "AUTH_OK"
        case .ping: return "PING"
        case .pong: return "PONG"
        case .pairRequest: return "PAIR_REQUEST"
        case .pairResponse: return "PAIR_RESPONSE"
        case .error: return "ERROR"
        case .getStatus: return "GET_STATUS"
        case .rfcommConnect: return "RFCOMM_CONNECT"
        case .rfcommDisconnect: return "RFCOMM_DISCONNECT"
        case .btDisconnect: return "BT_DISCONNECT"
        case .setPairingMode: return "SET_PAIRING_MODE"
        case .setConnectable: return "SET_CONNECTABLE"
        case .pairingReply: return "PAIRING_REPLY"
        case .listBonds: return "LIST_BONDS"
        case .deleteBond: return "DELETE_BOND"
        case .clearBonds: return "CLEAR_BONDS"
        case .inquiryStart: return "INQUIRY_START"
        case .inquiryCancel: return "INQUIRY_CANCEL"
        case .response: return "RESPONSE"
        case .bridgeReady: return "BRIDGE_READY"
        case .btState: return "BT_STATE"
        case .aclConnected: return "ACL_CONNECTED"
        case .aclDisconnected: return "ACL_DISCONNECTED"
        case .pairingConfirmRequest: return "PAIRING_CONFIRM_REQUEST"
        case .pairingComplete: return "PAIRING_COMPLETE"
        case .rfcommOpened: return "RFCOMM_OPENED"
        case .rfcommClosed: return "RFCOMM_CLOSED"
        case .rfcommConnectFailed: return "RFCOMM_CONNECT_FAILED"
        case .inquiryResult: return "INQUIRY_RESULT"
        case .inquiryComplete: return "INQUIRY_COMPLETE"
        case .data: return "DATA"
        default: return String(format: "TYPE_0x%02X", rawValue)
        }
    }

    public var description: String { name }
}

/// 16-bit error / status codes (§10). `0x0000–0x00FF` appear in RESPONSE.status and event `error`
/// fields (non-fatal); `0x0100–0x01FF` only in ERROR frames (fatal, the connection closes).
public struct BridgeErrorCode: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
    public var rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }
    public init(_ rawValue: UInt16) { self.rawValue = rawValue }

    public static let ok = Self(0x0000)
    public static let unsupported = Self(0x0001)
    public static let invalidParam = Self(0x0002)
    public static let busy = Self(0x0003)
    public static let notConnected = Self(0x0004)
    public static let btNotReady = Self(0x0005)
    public static let notFound = Self(0x0006)
    public static let timeout = Self(0x0007)
    public static let btError = Self(0x0008)
    public static let `internal` = Self(0x0009)
    public static let cancelled = Self(0x000A)
    public static let badMagic = Self(0x0100)
    public static let frameTooLarge = Self(0x0101)
    public static let unsupportedVersion = Self(0x0102)
    public static let authFailed = Self(0x0103)
    public static let handshakeTimeout = Self(0x0104)
    public static let unexpectedMessage = Self(0x0105)
    public static let sessionReplaced = Self(0x0106)
    public static let idleTimeout = Self(0x0107)
    public static let slowConsumer = Self(0x0108)
    public static let shuttingDown = Self(0x0109)
    /// §4.5: PAIR_REQUEST while the pairing window is closed, or while another pairing is being computed.
    public static let pairingNotAllowed = Self(0x010A)
    /// §4.6: the Bridge only accepts encrypted sessions and the HELLO did not request encryption.
    public static let encryptionRequired = Self(0x010B)
    /// §4.6: a frame of an encrypted session did not verify or was shorter than 16 bytes.
    public static let decryptFailed = Self(0x010C)

    public static let allKnown: [BridgeErrorCode] = [
        .ok, .unsupported, .invalidParam, .busy, .notConnected, .btNotReady, .notFound, .timeout, .btError,
        .internal, .cancelled, .badMagic, .frameTooLarge, .unsupportedVersion, .authFailed, .handshakeTimeout,
        .unexpectedMessage, .sessionReplaced, .idleTimeout, .slowConsumer, .shuttingDown, .pairingNotAllowed,
        .encryptionRequired, .decryptFailed,
    ]

    /// Codes in `0x0100–0x01FF` are fatal (ERROR frames only).
    public var isFatal: Bool { (0x0100...0x01FF).contains(rawValue) }

    /// §9.4: after AUTH_FAILED or UNSUPPORTED_VERSION a reconnect cannot succeed without a
    /// configuration change (PSK, firmware / app version), so they must not be retried automatically.
    /// SESSION_REPLACED means another Host with the same PSK is working (§4.4 / §9.4): reconnecting
    /// automatically would make the two Hosts replace each other endlessly, so it waits for the user too.
    /// PAIRING_NOT_ALLOWED only answers a PAIR_REQUEST, and pairing is never retried automatically (§4.5).
    /// ENCRYPTION_REQUIRED: this Host always requests encryption (§4.6), so the bridge did not get our HELLO as sent;
    /// retrying over the same path would get the same answer.
    /// DECRYPT_FAILED is retried, but `ReconnectPolicy` stops after a few in a row (no resync, §4.6).
    /// Every other fatal code (timeouts, SLOW_CONSUMER, SHUTTING_DOWN, framing errors…) is retried with back-off.
    public var isRetryable: Bool {
        self != .authFailed && self != .unsupportedVersion && self != .sessionReplaced && self != .pairingNotAllowed
            && self != .encryptionRequired
    }

    public var name: String {
        switch self {
        case .ok: return "OK"
        case .unsupported: return "UNSUPPORTED"
        case .invalidParam: return "INVALID_PARAM"
        case .busy: return "BUSY"
        case .notConnected: return "NOT_CONNECTED"
        case .btNotReady: return "BT_NOT_READY"
        case .notFound: return "NOT_FOUND"
        case .timeout: return "TIMEOUT"
        case .btError: return "BT_ERROR"
        case .internal: return "INTERNAL"
        case .cancelled: return "CANCELLED"
        case .badMagic: return "BAD_MAGIC"
        case .frameTooLarge: return "FRAME_TOO_LARGE"
        case .unsupportedVersion: return "UNSUPPORTED_VERSION"
        case .authFailed: return "AUTH_FAILED"
        case .handshakeTimeout: return "HANDSHAKE_TIMEOUT"
        case .unexpectedMessage: return "UNEXPECTED_MESSAGE"
        case .sessionReplaced: return "SESSION_REPLACED"
        case .idleTimeout: return "IDLE_TIMEOUT"
        case .slowConsumer: return "SLOW_CONSUMER"
        case .shuttingDown: return "SHUTTING_DOWN"
        case .pairingNotAllowed: return "PAIRING_NOT_ALLOWED"
        case .encryptionRequired: return "ENCRYPTION_REQUIRED"
        case .decryptFailed: return "DECRYPT_FAILED"
        default: return String(format: "ERROR_0x%04X", rawValue)
        }
    }

    public var description: String { name }
}

/// Bluetooth controller state (§6.2, §7).
public enum BTControllerState: Equatable, Hashable, Sendable, CustomStringConvertible {
    case off, initializing, working, error
    case unknown(UInt8)

    public init(rawValue: UInt8) {
        switch rawValue {
        case 0: self = .off
        case 1: self = .initializing
        case 2: self = .working
        case 3: self = .error
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: UInt8 {
        switch self {
        case .off: return 0
        case .initializing: return 1
        case .working: return 2
        case .error: return 3
        case .unknown(let v): return v
        }
    }

    public var description: String {
        switch self {
        case .off: return "OFF"
        case .initializing: return "INITIALIZING"
        case .working: return "WORKING"
        case .error: return "ERROR"
        case .unknown(let v): return "STATE_\(v)"
        }
    }
}

/// Status Body / BT_STATE `flags` (§7; BT_STATE only uses bits 0, 1, 2, 6).
public struct BridgeStatusFlags: OptionSet, Hashable, Sendable {
    public var rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let discoverable = Self(rawValue: 0x01)
    public static let connectable = Self(rawValue: 0x02)
    public static let pairingMode = Self(rawValue: 0x04)
    public static let aclConnected = Self(rawValue: 0x08)
    public static let rfcommOpen = Self(rawValue: 0x10)
    public static let connecting = Self(rawValue: 0x20)
    public static let hostConfirms = Self(rawValue: 0x40)

    /// The bits that are meaningful in a BT_STATE event (§6.2).
    public static let btStateMask = Self(rawValue: 0x47)
}

/// RFCOMM_CLOSED.reason (§6.7).
public enum RfcommCloseReason: Equatable, Hashable, Sendable, CustomStringConvertible {
    case remote, hostRequest, aclLost, txStall, bridgeError
    case unknown(UInt8)

    public init(rawValue: UInt8) {
        switch rawValue {
        case 0: self = .remote
        case 1: self = .hostRequest
        case 2: self = .aclLost
        case 3: self = .txStall
        case 4: self = .bridgeError
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: UInt8 {
        switch self {
        case .remote: return 0
        case .hostRequest: return 1
        case .aclLost: return 2
        case .txStall: return 3
        case .bridgeError: return 4
        case .unknown(let v): return v
        }
    }

    public var description: String {
        switch self {
        case .remote: return "REMOTE"
        case .hostRequest: return "HOST_REQUEST"
        case .aclLost: return "ACL_LOST"
        case .txStall: return "TX_STALL"
        case .bridgeError: return "BRIDGE_ERROR"
        case .unknown(let v): return "REASON_\(v)"
        }
    }
}

/// Who initiated an ACL link or RFCOMM session (§6.3, §6.6).
public enum BridgeLinkDirection: Equatable, Hashable, Sendable, CustomStringConvertible {
    /// 0: the peer (phone) connected in.
    case incoming
    /// 1: the Bridge connected out.
    case outgoing
    case unknown(UInt8)

    public init(rawValue: UInt8) {
        switch rawValue {
        case 0: self = .incoming
        case 1: self = .outgoing
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: UInt8 {
        switch self {
        case .incoming: return 0
        case .outgoing: return 1
        case .unknown(let v): return v
        }
    }

    public var description: String {
        switch self {
        case .incoming: return "incoming"
        case .outgoing: return "outgoing"
        case .unknown(let v): return "direction_\(v)"
        }
    }
}

/// A Bluetooth device address (§3 "BD_ADDR"): 6 bytes in written order,
/// `AA:BB:CC:DD:EE:FF` is encoded as `AA BB CC DD EE FF`. All zero means "none".
public struct BDAddr: Hashable, Sendable, CustomStringConvertible, Comparable {
    public let bytes: [UInt8]

    public static let zero = BDAddr(unchecked: [0, 0, 0, 0, 0, 0])

    private init(unchecked bytes: [UInt8]) { self.bytes = bytes }

    /// Exactly 6 bytes, otherwise nil.
    public init?<C: Collection>(bytes: C) where C.Element == UInt8 {
        guard bytes.count == 6 else { return nil }
        self.bytes = Array(bytes)
    }

    /// Parses `AA:BB:CC:DD:EE:FF` (also accepts `-` separators or 12 bare hex digits, any case).
    public init?(string: String) {
        let hex = string.filter { $0 != ":" && $0 != "-" && !$0.isWhitespace }
        guard hex.count == 12 else { return nil }
        var out: [UInt8] = []
        var index = hex.startIndex
        for _ in 0..<6 {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        bytes = out
    }

    public var isZero: Bool { bytes.allSatisfy { $0 == 0 } }

    /// nil for the all-zero "none" address.
    public var nonZero: BDAddr? { isZero ? nil : self }

    /// Upper-case `AA:BB:CC:DD:EE:FF`.
    public var description: String { bytes.map { String(format: "%02X", $0) }.joined(separator: ":") }

    public static func < (lhs: BDAddr, rhs: BDAddr) -> Bool { lhs.bytes.lexicographicallyPrecedes(rhs.bytes) }
}

extension UUID {
    /// The 16 bytes in written (big-endian) order, as UUID128 is encoded on the wire (§3).
    public var bridgeBytes: [UInt8] {
        let u = uuid
        return [u.0, u.1, u.2, u.3, u.4, u.5, u.6, u.7, u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15]
    }

    /// Decodes 16 bytes in written order.
    public init?<C: Collection>(bridgeBytes b: C) where C.Element == UInt8 {
        guard b.count == 16 else { return nil }
        let a = Array(b)
        self.init(uuid: (a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7],
                         a[8], a[9], a[10], a[11], a[12], a[13], a[14], a[15]))
    }

    /// A 16-bit Bluetooth UUID expanded with the Bluetooth Base UUID
    /// (`0000XXXX-0000-1000-8000-00805F9B34FB`, §3).
    public static func bluetoothBase(_ short: UInt16) -> UUID {
        UUID(uuidString: String(format: "0000%04X-0000-1000-8000-00805F9B34FB", short))!
    }

    public static let bridgeZero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
}
