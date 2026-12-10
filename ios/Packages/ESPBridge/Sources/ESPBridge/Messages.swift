// SPDX-License-Identifier: GPL-3.0-or-later
//
// Typed bodies of every protocol v1 message (§4–§8, §10). Each body type encodes and decodes in both
// directions (the Host only sends H→B messages, but the in-memory test bridge and the vector tests need
// the other direction too).
//
// Forward compatibility (§2): decoders read the documented fields and ignore trailing bytes; a body
// shorter than its documented minimum (or a length-prefixed field that runs past the end) throws
// `BridgeDecodeError.tooShort`.
import Foundation

// MARK: - Handshake (§4)

/// HELLO (0x01, H→B, §4.1). Minimum body 25 bytes.
public struct HelloMessage: Equatable, Sendable {
    public var minVersion: UInt8
    public var maxVersion: UInt8
    public var clientNonce: [UInt8]
    /// Client name for the Bridge's log; encoded as at most 32 UTF-8 bytes.
    public var name: String
    /// Payload byte 6 (§4.1): bit0 `ENCRYPTION` = the Host supports and requests session encryption (§4.6); other bits
    /// reserved (0). Old Bridges ignore the byte. The codec default 0 is the §11.2 vector; `BridgeClientEngine` always
    /// sends bit0 (encryption is mandatory for it).
    public var flags: UInt8

    public static let minimumLength = 25
    /// §4.1 / §4.6: HELLO.flags bit0.
    public static let flagEncryption: UInt8 = 0x01

    public var requestsEncryption: Bool { flags & Self.flagEncryption != 0 }

    public init(minVersion: UInt8, maxVersion: UInt8, clientNonce: [UInt8], name: String, flags: UInt8 = 0) {
        self.minVersion = minVersion
        self.maxVersion = maxVersion
        self.clientNonce = clientNonce
        self.name = name
        self.flags = flags
    }

    public init(body: [UInt8]) throws {
        var r = ByteReader(body, type: .hello)
        try r.requireMinimum(Self.minimumLength)
        guard try r.raw(4) == BridgeProtocol.helloMagic else {
            throw BridgeDecodeError.invalidField(.hello, "bad HELLO magic")
        }
        minVersion = try r.u8()
        maxVersion = try r.u8()
        flags = try r.u8()
        try r.skip(1)
        clientNonce = try r.raw(BridgeProtocol.nonceLength)
        name = try r.string()
    }

    public func encodeBody() -> [UInt8] {
        var w = ByteWriter(capacity: 25 + BridgeProtocol.helloNameMax)
        w.raw(BridgeProtocol.helloMagic)
        w.u8(minVersion)
        w.u8(maxVersion)
        w.u8(flags)
        w.zeros(1)
        w.fixed(clientNonce, count: BridgeProtocol.nonceLength)
        w.string(name, maxBytes: BridgeProtocol.helloNameMax)
        return w.bytes
    }
}

/// HELLO_ACK (0x02, B→H, §4.2). Minimum body 27 bytes.
public struct HelloAckMessage: Equatable, Sendable {
    public struct FirmwareVersion: Equatable, Hashable, Sendable, CustomStringConvertible {
        public var major: UInt8, minor: UInt8, patch: UInt8
        public init(_ major: UInt8, _ minor: UInt8, _ patch: UInt8) {
            self.major = major; self.minor = minor; self.patch = patch
        }
        public var description: String { "\(major).\(minor).\(patch)" }
    }

    public static let flagAuthRequired: UInt8 = 0x01
    /// bit1: the Bridge supports pairing (§4.5). Older firmware leaves it 0.
    public static let flagPairingSupported: UInt8 = 0x02
    /// bit2: the pairing window is open right now (§4.5). Other bits are reserved and ignored (§4.2).
    public static let flagPairingOpen: UInt8 = 0x04
    /// bit3: this session is encrypted (§4.6); only ever set when HELLO requested it, never with AUTH_REQUIRED = 0.
    public static let flagEncrypted: UInt8 = 0x08
    public static let minimumLength = 27

    public var version: UInt8
    public var flags: UInt8
    public var maxPayload: UInt16
    /// 0 = the Bridge has no idle timeout (§9.2).
    public var idleTimeoutSeconds: UInt16
    public var firmwareVersion: FirmwareVersion
    public var serverNonce: [UInt8]
    /// The Bridge's Bluetooth local name.
    public var name: String

    public var authRequired: Bool { flags & Self.flagAuthRequired != 0 }
    public var pairingSupported: Bool { flags & Self.flagPairingSupported != 0 }
    public var pairingOpen: Bool { flags & Self.flagPairingOpen != 0 }
    public var encrypted: Bool { flags & Self.flagEncrypted != 0 }

    public init(version: UInt8, flags: UInt8, maxPayload: UInt16, idleTimeoutSeconds: UInt16,
                firmwareVersion: FirmwareVersion, serverNonce: [UInt8], name: String) {
        self.version = version
        self.flags = flags
        self.maxPayload = maxPayload
        self.idleTimeoutSeconds = idleTimeoutSeconds
        self.firmwareVersion = firmwareVersion
        self.serverNonce = serverNonce
        self.name = name
    }

    public init(body: [UInt8]) throws {
        var r = ByteReader(body, type: .helloAck)
        try r.requireMinimum(Self.minimumLength)
        version = try r.u8()
        flags = try r.u8()
        maxPayload = try r.u16()
        idleTimeoutSeconds = try r.u16()
        firmwareVersion = FirmwareVersion(try r.u8(), try r.u8(), try r.u8())
        try r.skip(1)
        serverNonce = try r.raw(BridgeProtocol.nonceLength)
        name = try r.string()
    }

    public func encodeBody() -> [UInt8] {
        var w = ByteWriter(capacity: 27 + name.utf8.count)
        w.u8(version)
        w.u8(flags)
        w.u16(maxPayload)
        w.u16(idleTimeoutSeconds)
        w.u8(firmwareVersion.major); w.u8(firmwareVersion.minor); w.u8(firmwareVersion.patch)
        w.zeros(1)
        w.fixed(serverNonce, count: BridgeProtocol.nonceLength)
        w.string(name)
        return w.bytes
    }
}

/// AUTH (0x03) and AUTH_OK (0x04) bodies: a 32-byte MAC (§4.3). Minimum body 32 bytes.
public struct AuthMACBody: Equatable, Sendable, CustomStringConvertible {
    public var mac: [UInt8]

    public init(mac: [UInt8]) { self.mac = mac }

    public init(body: [UInt8], type: BridgeMessageType) throws {
        var r = ByteReader(body, type: type)
        try r.requireMinimum(BridgeProtocol.macLength)
        mac = try r.raw(BridgeProtocol.macLength)
    }

    public func encodeBody() -> [UInt8] {
        var w = ByteWriter(capacity: BridgeProtocol.macLength)
        w.fixed(mac, count: BridgeProtocol.macLength)
        return w.bytes
    }

    /// Never prints the MAC.
    public var description: String { "MAC(\(mac.count) bytes)" }
}

/// PAIR_REQUEST (0x07, H→B) and PAIR_RESPONSE (0x08, B→H) bodies: a 32-byte X25519 public key in the RFC 7748
/// encoding (§4.5). Minimum body 32 bytes; like every decoder here, trailing bytes are ignored (§2; the Bridge itself
/// requires a PAIR_REQUEST of exactly 32 bytes, which the Host always sends).
public struct PairPublicKeyBody: Equatable, Sendable {
    public var publicKey: [UInt8]

    public init(publicKey: [UInt8]) { self.publicKey = publicKey }

    public init(body: [UInt8], type: BridgeMessageType) throws {
        var r = ByteReader(body, type: type)
        try r.requireMinimum(BridgePairing.publicKeyLength)
        publicKey = try r.raw(BridgePairing.publicKeyLength)
    }

    public func encodeBody() -> [UInt8] {
        var w = ByteWriter(capacity: BridgePairing.publicKeyLength)
        w.fixed(publicKey, count: BridgePairing.publicKeyLength)
        return w.bytes
    }
}

// MARK: - ERROR (§10)

/// ERROR (0x0F, both directions): fatal, the sender closes the connection right after it.
public struct BridgeErrorMessage: Equatable, Sendable, CustomStringConvertible {
    public var code: BridgeErrorCode
    /// UNSUPPORTED_VERSION: `min << 8 | max` of the sender; otherwise 0.
    public var detail: UInt16
    /// Human-readable ASCII, log only (≤ 64 bytes on the wire).
    public var message: String

    public static let minimumLength = 5

    public init(code: BridgeErrorCode, detail: UInt16 = 0, message: String = "") {
        self.code = code
        self.detail = detail
        self.message = message
    }

    public init(body: [UInt8]) throws {
        var r = ByteReader(body, type: .error)
        try r.requireMinimum(Self.minimumLength)
        code = BridgeErrorCode(try r.u16())
        detail = try r.u16()
        message = try r.string()
    }

    /// ERROR is best effort and the connection is closing anyway, so a malformed body still yields
    /// the code when at least 2 bytes are present (same choice as the ESP32 firmware's bridge_client.py).
    public static func lenient(body: [UInt8]) -> BridgeErrorMessage {
        if let decoded = try? BridgeErrorMessage(body: body) { return decoded }
        let code = body.count >= 2 ? UInt16(body[0]) << 8 | UInt16(body[1]) : 0
        let detail = body.count >= 4 ? UInt16(body[2]) << 8 | UInt16(body[3]) : 0
        return BridgeErrorMessage(code: BridgeErrorCode(code), detail: detail, message: "(malformed ERROR frame)")
    }

    public func encodeBody() -> [UInt8] {
        var w = ByteWriter(capacity: 5 + message.utf8.count)
        w.u16(code.rawValue)
        w.u16(detail)
        // ASCII only; anything else becomes '?'.
        let ascii = String(message.unicodeScalars.map { $0.isASCII ? Character($0) : "?" })
        w.string(ascii, maxBytes: BridgeProtocol.errorMessageMax)
        return w.bytes
    }

    /// For UNSUPPORTED_VERSION: the sender's supported range from `detail`.
    public var versionRange: ClosedRange<UInt8>? {
        guard code == .unsupportedVersion else { return nil }
        let lo = UInt8(detail >> 8), hi = UInt8(detail & 0xFF)
        return lo <= hi ? lo...hi : nil
    }

    public var description: String {
        var text = "\(code.name)"
        if detail != 0 { text += String(format: " detail=0x%04X", detail) }
        if !message.isEmpty { text += " \"\(message)\"" }
        return text
    }
}

// MARK: - Commands (§5)

/// RFCOMM_CONNECT.mode (§5.3).
public enum RfcommConnectMode: Equatable, Hashable, Sendable {
    /// mode 0: connect to `channel` directly (1...30).
    case channel(UInt8)
    /// mode 1: SDP query for `uuid` first.
    case sdp(UUID)
}

/// Host → Bridge commands (0x20–0x2B). The frame `id` is the request ID.
public enum BridgeCommand: Equatable, Sendable {
    case getStatus
    case rfcommConnect(address: BDAddr, mode: RfcommConnectMode)
    /// 0 = the current session or the outgoing connect in progress.
    case rfcommDisconnect(sessionID: UInt16)
    /// All-zero address = the current ACL peer.
    case btDisconnect(address: BDAddr)
    case setPairingMode(enable: Bool, hostConfirms: Bool, timeoutSeconds: UInt16)
    case setConnectable(Bool)
    case pairingReply(address: BDAddr, accept: Bool)
    case listBonds
    case deleteBond(address: BDAddr)
    case clearBonds
    /// INQUIRY_START (0x2A, §5.11): `duration` in units of 1.28 s (1...48); `flags` is reserved and must be 0.
    case inquiryStart(duration: UInt8, flags: UInt8)
    /// INQUIRY_CANCEL (0x2B, §5.11).
    case inquiryCancel

    public static let pairingFlagEnable: UInt8 = 0x01
    public static let pairingFlagHostConfirms: UInt8 = 0x02

    public var type: BridgeMessageType {
        switch self {
        case .getStatus: return .getStatus
        case .rfcommConnect: return .rfcommConnect
        case .rfcommDisconnect: return .rfcommDisconnect
        case .btDisconnect: return .btDisconnect
        case .setPairingMode: return .setPairingMode
        case .setConnectable: return .setConnectable
        case .pairingReply: return .pairingReply
        case .listBonds: return .listBonds
        case .deleteBond: return .deleteBond
        case .clearBonds: return .clearBonds
        case .inquiryStart: return .inquiryStart
        case .inquiryCancel: return .inquiryCancel
        }
    }

    /// Documented minimum body length per command type (§5).
    public static func minimumLength(of type: BridgeMessageType) -> Int? {
        switch type {
        case .getStatus, .listBonds, .clearBonds, .inquiryCancel: return 0
        case .rfcommConnect: return 24
        case .rfcommDisconnect: return 2
        case .btDisconnect, .deleteBond: return 6
        case .setPairingMode: return 3
        case .setConnectable: return 1
        case .pairingReply: return 7
        case .inquiryStart: return 2
        default: return nil
        }
    }

    public func encodeBody() -> [UInt8] {
        var w = ByteWriter(capacity: 24)
        switch self {
        case .getStatus, .listBonds, .clearBonds, .inquiryCancel:
            break
        case let .inquiryStart(duration, flags):
            w.u8(duration); w.u8(flags)
        case let .rfcommConnect(address, mode):
            w.addr(address)
            switch mode {
            case .channel(let ch):
                w.u8(0); w.u8(ch); w.uuid(.bridgeZero)
            case .sdp(let uuid):
                w.u8(1); w.u8(0); w.uuid(uuid)
            }
        case .rfcommDisconnect(let sid):
            w.u16(sid)
        case .btDisconnect(let a), .deleteBond(let a):
            w.addr(a)
        case let .setPairingMode(enable, hostConfirms, timeout):
            w.u8((enable ? Self.pairingFlagEnable : 0) | (hostConfirms ? Self.pairingFlagHostConfirms : 0))
            w.u16(timeout)
        case .setConnectable(let enable):
            w.u8(enable ? 1 : 0)
        case let .pairingReply(address, accept):
            w.addr(address); w.u8(accept ? 1 : 0)
        }
        return w.bytes
    }

    /// Decodes a command body (Bridge side; used by the test bridge and the vectors).
    /// Field values the Bridge would reject with INVALID_PARAM other than length are not checked here.
    public init(type: BridgeMessageType, body: [UInt8]) throws {
        var r = ByteReader(body, type: type)
        guard let minimum = Self.minimumLength(of: type) else {
            throw BridgeDecodeError.invalidField(type, "not a command type")
        }
        try r.requireMinimum(minimum)
        switch type {
        case .getStatus: self = .getStatus
        case .listBonds: self = .listBonds
        case .clearBonds: self = .clearBonds
        case .inquiryCancel: self = .inquiryCancel
        case .inquiryStart: self = .inquiryStart(duration: try r.u8(), flags: try r.u8())
        case .rfcommConnect:
            let addr = try r.addr()
            let mode = try r.u8()
            let channel = try r.u8()
            let uuid = try r.uuid()
            switch mode {
            case 0: self = .rfcommConnect(address: addr, mode: .channel(channel))
            case 1: self = .rfcommConnect(address: addr, mode: .sdp(uuid))
            default: throw BridgeDecodeError.invalidField(type, "mode \(mode)")
            }
        case .rfcommDisconnect: self = .rfcommDisconnect(sessionID: try r.u16())
        case .btDisconnect: self = .btDisconnect(address: try r.addr())
        case .deleteBond: self = .deleteBond(address: try r.addr())
        case .setPairingMode:
            let flags = try r.u8()
            self = .setPairingMode(enable: flags & Self.pairingFlagEnable != 0,
                                   hostConfirms: flags & Self.pairingFlagHostConfirms != 0,
                                   timeoutSeconds: try r.u16())
        case .setConnectable: self = .setConnectable(try r.u8() != 0)
        case .pairingReply: self = .pairingReply(address: try r.addr(), accept: try r.u8() != 0)
        default: throw BridgeDecodeError.invalidField(type, "not a command type")
        }
    }
}

/// RESPONSE (0x30, B→H, §5.1). Minimum body 4 bytes.
public struct BridgeResponse: Equatable, Sendable {
    public var status: BridgeErrorCode
    /// `status = BT_ERROR`: Bluetooth stack / HCI status; otherwise 0.
    public var detail: UInt16
    public var body: [UInt8]

    public static let minimumLength = 4

    public init(status: BridgeErrorCode, detail: UInt16 = 0, body: [UInt8] = []) {
        self.status = status
        self.detail = detail
        self.body = body
    }

    public init(body payload: [UInt8]) throws {
        var r = ByteReader(payload, type: .response)
        try r.requireMinimum(Self.minimumLength)
        status = BridgeErrorCode(try r.u16())
        detail = try r.u16()
        body = r.rest()
    }

    public func encodeBody() -> [UInt8] {
        var w = ByteWriter(capacity: 4 + body.count)
        w.u16(status.rawValue)
        w.u16(detail)
        w.raw(body)
        return w.bytes
    }

    public var isOK: Bool { status == .ok }
}

/// One LIST_BONDS entry (§5.9). Link keys themselves never cross the protocol.
public struct BondEntry: Equatable, Hashable, Sendable, CustomStringConvertible {
    public var address: BDAddr
    /// HCI Link Key Type.
    public var linkKeyType: UInt8

    public init(address: BDAddr, linkKeyType: UInt8) {
        self.address = address
        self.linkKeyType = linkKeyType
    }

    public var description: String { "\(address) (key type 0x\(String(format: "%02X", linkKeyType)))" }

    /// LIST_BONDS response body: count(1) + 7 × count. A truncated list throws.
    public static func decodeList(_ body: [UInt8]) throws -> [BondEntry] {
        var r = ByteReader(body, type: .response)
        try r.requireMinimum(1)
        let count = Int(try r.u8())
        var out: [BondEntry] = []
        out.reserveCapacity(count)
        for _ in 0..<count {
            out.append(BondEntry(address: try r.addr(), linkKeyType: try r.u8()))
        }
        return out
    }

    public static func encodeList(_ bonds: [BondEntry]) -> [UInt8] {
        var w = ByteWriter(capacity: 1 + 7 * bonds.count)
        w.u8(UInt8(min(bonds.count, 255)))
        for b in bonds.prefix(255) { w.addr(b.address); w.u8(b.linkKeyType) }
        return w.bytes
    }
}

// MARK: - Status Body (§7)

/// BRIDGE_READY payload and GET_STATUS response body. Minimum 64 bytes; the body ends with `name`, and any bytes after
/// it are ignored (§2 forward compatibility: a receiver must ignore trailing bytes it does not know).
public struct BridgeStatusBody: Equatable, Sendable {
    public var btState: BTControllerState
    public var flags: BridgeStatusFlags
    public var localAddress: BDAddr
    public var bondCount: UInt8
    /// 0 = the Bridge does not listen.
    public var serverChannel: UInt8
    public var aclPeer: BDAddr
    /// 0 = no RFCOMM session.
    public var sessionID: UInt16
    public var rfcommPeer: BDAddr
    public var rfcommChannel: UInt8
    public var rfcommDirection: BridgeLinkDirection
    public var rfcommMTU: UInt16
    public var uptimeSeconds: UInt32
    public var freeHeap: UInt32
    public var minFreeHeap: UInt32
    /// RFCOMM → Host bytes (mod 2^32).
    public var rxBytes: UInt32
    /// Host → RFCOMM bytes (mod 2^32).
    public var txBytes: UInt32
    /// Host DATA bytes dropped because of a session ID mismatch.
    public var droppedBytes: UInt32
    public var b2hUsed: UInt16
    public var b2hCapacity: UInt16
    public var h2bUsed: UInt16
    public var h2bCapacity: UInt16
    public var pairingRemainingSeconds: UInt16
    /// dBm; 0 = unavailable.
    public var wifiRSSI: Int8
    public var name: String

    public static let minimumLength = 64

    public init(btState: BTControllerState = .working, flags: BridgeStatusFlags = [], localAddress: BDAddr = .zero,
                bondCount: UInt8 = 0, serverChannel: UInt8 = 0, aclPeer: BDAddr = .zero, sessionID: UInt16 = 0,
                rfcommPeer: BDAddr = .zero, rfcommChannel: UInt8 = 0, rfcommDirection: BridgeLinkDirection = .incoming,
                rfcommMTU: UInt16 = 0, uptimeSeconds: UInt32 = 0, freeHeap: UInt32 = 0, minFreeHeap: UInt32 = 0,
                rxBytes: UInt32 = 0, txBytes: UInt32 = 0, droppedBytes: UInt32 = 0, b2hUsed: UInt16 = 0,
                b2hCapacity: UInt16 = 0, h2bUsed: UInt16 = 0, h2bCapacity: UInt16 = 0,
                pairingRemainingSeconds: UInt16 = 0, wifiRSSI: Int8 = 0, name: String = "") {
        self.btState = btState
        self.flags = flags
        self.localAddress = localAddress
        self.bondCount = bondCount
        self.serverChannel = serverChannel
        self.aclPeer = aclPeer
        self.sessionID = sessionID
        self.rfcommPeer = rfcommPeer
        self.rfcommChannel = rfcommChannel
        self.rfcommDirection = rfcommDirection
        self.rfcommMTU = rfcommMTU
        self.uptimeSeconds = uptimeSeconds
        self.freeHeap = freeHeap
        self.minFreeHeap = minFreeHeap
        self.rxBytes = rxBytes
        self.txBytes = txBytes
        self.droppedBytes = droppedBytes
        self.b2hUsed = b2hUsed
        self.b2hCapacity = b2hCapacity
        self.h2bUsed = h2bUsed
        self.h2bCapacity = h2bCapacity
        self.pairingRemainingSeconds = pairingRemainingSeconds
        self.wifiRSSI = wifiRSSI
        self.name = name
    }

    public init(body: [UInt8], type: BridgeMessageType = .bridgeReady) throws {
        var r = ByteReader(body, type: type)
        try r.requireMinimum(Self.minimumLength)
        btState = BTControllerState(rawValue: try r.u8())
        flags = BridgeStatusFlags(rawValue: try r.u8())
        localAddress = try r.addr()
        bondCount = try r.u8()
        serverChannel = try r.u8()
        aclPeer = try r.addr()
        sessionID = try r.u16()
        rfcommPeer = try r.addr()
        rfcommChannel = try r.u8()
        rfcommDirection = BridgeLinkDirection(rawValue: try r.u8())
        rfcommMTU = try r.u16()
        uptimeSeconds = try r.u32()
        freeHeap = try r.u32()
        minFreeHeap = try r.u32()
        rxBytes = try r.u32()
        txBytes = try r.u32()
        droppedBytes = try r.u32()
        b2hUsed = try r.u16()
        b2hCapacity = try r.u16()
        h2bUsed = try r.u16()
        h2bCapacity = try r.u16()
        pairingRemainingSeconds = try r.u16()
        wifiRSSI = try r.i8()
        name = try r.string()
        // Bytes after `name` are not read: §2 requires a receiver to ignore trailing bytes it does not know.
    }

    public func encodeBody() -> [UInt8] {
        var w = ByteWriter(capacity: 64 + name.utf8.count)
        w.u8(btState.rawValue)
        w.u8(flags.rawValue)
        w.addr(localAddress)
        w.u8(bondCount)
        w.u8(serverChannel)
        w.addr(aclPeer)
        w.u16(sessionID)
        w.addr(rfcommPeer)
        w.u8(rfcommChannel)
        w.u8(rfcommDirection.rawValue)
        w.u16(rfcommMTU)
        w.u32(uptimeSeconds)
        w.u32(freeHeap)
        w.u32(minFreeHeap)
        w.u32(rxBytes)
        w.u32(txBytes)
        w.u32(droppedBytes)
        w.u16(b2hUsed)
        w.u16(b2hCapacity)
        w.u16(h2bUsed)
        w.u16(h2bCapacity)
        w.u16(pairingRemainingSeconds)
        w.i8(wifiRSSI)
        w.string(name)
        return w.bytes
    }
}

// MARK: - Events (§6)

/// BT_STATE (0x41). Minimum 10 bytes.
public struct BTStateEvent: Equatable, Sendable {
    public var btState: BTControllerState
    /// Only bits 0, 1, 2, 6 are meaningful.
    public var flags: BridgeStatusFlags
    /// 0 while the controller is not ready.
    public var localAddress: BDAddr
    public var pairingRemainingSeconds: UInt16

    public static let minimumLength = 10

    public init(btState: BTControllerState, flags: BridgeStatusFlags, localAddress: BDAddr, pairingRemainingSeconds: UInt16) {
        self.btState = btState
        self.flags = flags
        self.localAddress = localAddress
        self.pairingRemainingSeconds = pairingRemainingSeconds
    }

    public init(body: [UInt8]) throws {
        var r = ByteReader(body, type: .btState)
        try r.requireMinimum(Self.minimumLength)
        btState = BTControllerState(rawValue: try r.u8())
        flags = BridgeStatusFlags(rawValue: try r.u8())
        localAddress = try r.addr()
        pairingRemainingSeconds = try r.u16()
    }

    public func encodeBody() -> [UInt8] {
        var w = ByteWriter(capacity: 10)
        w.u8(btState.rawValue); w.u8(flags.rawValue); w.addr(localAddress); w.u16(pairingRemainingSeconds)
        return w.bytes
    }
}

/// ACL_CONNECTED (0x42). Minimum 7 bytes.
public struct ACLConnectedEvent: Equatable, Sendable {
    public var address: BDAddr
    public var direction: BridgeLinkDirection

    public init(address: BDAddr, direction: BridgeLinkDirection) {
        self.address = address
        self.direction = direction
    }

    public init(body: [UInt8]) throws {
        var r = ByteReader(body, type: .aclConnected)
        try r.requireMinimum(7)
        address = try r.addr()
        direction = BridgeLinkDirection(rawValue: try r.u8())
    }

    public func encodeBody() -> [UInt8] { address.bytes + [direction.rawValue] }
}

/// ACL_DISCONNECTED (0x43). Minimum 7 bytes.
public struct ACLDisconnectedEvent: Equatable, Sendable {
    public var address: BDAddr
    /// HCI disconnect reason, e.g. 0x08 connection timeout, 0x13 remote user, 0x16 local host.
    public var hciReason: UInt8

    public init(address: BDAddr, hciReason: UInt8) {
        self.address = address
        self.hciReason = hciReason
    }

    public init(body: [UInt8]) throws {
        var r = ByteReader(body, type: .aclDisconnected)
        try r.requireMinimum(7)
        address = try r.addr()
        hciReason = try r.u8()
    }

    public func encodeBody() -> [UInt8] { address.bytes + [hciReason] }
}

/// PAIRING_CONFIRM_REQUEST (0x44). Minimum 11 bytes. Only sent while HOST_CONFIRMS is on;
/// the Host must answer with PAIRING_REPLY within 25 s.
public struct PairingConfirmRequestEvent: Equatable, Sendable {
    public static let flagShowNumeric: UInt8 = 0x01

    public var address: BDAddr
    /// Six digits (0...999999).
    public var numericValue: UInt32
    public var flags: UInt8

    /// true: the phone shows the same number, let the user compare it; false: Just Works (number meaningless).
    public var showNumeric: Bool { flags & Self.flagShowNumeric != 0 }

    public init(address: BDAddr, numericValue: UInt32, flags: UInt8) {
        self.address = address
        self.numericValue = numericValue
        self.flags = flags
    }

    public init(body: [UInt8]) throws {
        var r = ByteReader(body, type: .pairingConfirmRequest)
        try r.requireMinimum(11)
        address = try r.addr()
        numericValue = try r.u32()
        flags = try r.u8()
    }

    public func encodeBody() -> [UInt8] {
        var w = ByteWriter(capacity: 11)
        w.addr(address); w.u32(numericValue); w.u8(flags)
        return w.bytes
    }
}

/// PAIRING_COMPLETE (0x45). Minimum 8 bytes.
public struct PairingCompleteEvent: Equatable, Sendable {
    public var address: BDAddr
    /// 0 = success, otherwise an HCI error (0x05 authentication failure, 0x18 pairing not allowed…).
    public var status: UInt8
    /// The link key was stored.
    public var bonded: Bool

    public init(address: BDAddr, status: UInt8, bonded: Bool) {
        self.address = address
        self.status = status
        self.bonded = bonded
    }

    public init(body: [UInt8]) throws {
        var r = ByteReader(body, type: .pairingComplete)
        try r.requireMinimum(8)
        address = try r.addr()
        status = try r.u8()
        bonded = try r.u8() != 0
    }

    public func encodeBody() -> [UInt8] { address.bytes + [status, bonded ? 1 : 0] }
}

/// RFCOMM_OPENED (0x46). Minimum 12 bytes.
public struct RfcommOpenedEvent: Equatable, Sendable {
    /// Non-zero.
    public var sessionID: UInt16
    public var address: BDAddr
    public var channel: UInt8
    public var direction: BridgeLinkDirection
    /// Informational; the Host does not need to split by it.
    public var mtu: UInt16

    public static let minimumLength = 12

    public init(sessionID: UInt16, address: BDAddr, channel: UInt8, direction: BridgeLinkDirection, mtu: UInt16) {
        self.sessionID = sessionID
        self.address = address
        self.channel = channel
        self.direction = direction
        self.mtu = mtu
    }

    public init(body: [UInt8]) throws {
        var r = ByteReader(body, type: .rfcommOpened)
        try r.requireMinimum(Self.minimumLength)
        sessionID = try r.u16()
        address = try r.addr()
        channel = try r.u8()
        direction = BridgeLinkDirection(rawValue: try r.u8())
        mtu = try r.u16()
    }

    public func encodeBody() -> [UInt8] {
        var w = ByteWriter(capacity: 12)
        w.u16(sessionID); w.addr(address); w.u8(channel); w.u8(direction.rawValue); w.u16(mtu)
        return w.bytes
    }
}

/// RFCOMM_CLOSED (0x47). Minimum 4 bytes.
public struct RfcommClosedEvent: Equatable, Sendable {
    public var sessionID: UInt16
    public var reason: RfcommCloseReason
    /// HCI reason when `reason = ACL_LOST`, otherwise 0.
    public var hciReason: UInt8

    public init(sessionID: UInt16, reason: RfcommCloseReason, hciReason: UInt8 = 0) {
        self.sessionID = sessionID
        self.reason = reason
        self.hciReason = hciReason
    }

    public init(body: [UInt8]) throws {
        var r = ByteReader(body, type: .rfcommClosed)
        try r.requireMinimum(4)
        sessionID = try r.u16()
        reason = RfcommCloseReason(rawValue: try r.u8())
        hciReason = try r.u8()
    }

    public func encodeBody() -> [UInt8] {
        var w = ByteWriter(capacity: 4)
        w.u16(sessionID); w.u8(reason.rawValue); w.u8(hciReason)
        return w.bytes
    }
}

/// RFCOMM_CONNECT_FAILED (0x48). Minimum 10 bytes.
public struct RfcommConnectFailedEvent: Equatable, Sendable {
    /// §6.8: the operation that was in progress when the attempt failed. It says *when*, not *why*: the cause
    /// is in `error` / `btStatus` (a page timeout, for example, can be reported with either stage).
    public enum Stage: Equatable, Hashable, Sendable, CustomStringConvertible {
        /// 0: mode 1 and no RFCOMM channel obtained yet, i.e. the SDP query, including paging / ACL setup
        /// done in order to query.
        case sdpQuery
        /// 1: everything else: RFCOMM setup, including paging / ACL setup in mode 0 and pairing in either mode.
        case rfcommSetup
        case unknown(UInt8)
        public init(rawValue: UInt8) {
            self = rawValue == 0 ? .sdpQuery : rawValue == 1 ? .rfcommSetup : .unknown(rawValue)
        }
        public var rawValue: UInt8 {
            switch self { case .sdpQuery: return 0; case .rfcommSetup: return 1; case .unknown(let v): return v }
        }
        public var description: String {
            switch self {
            case .sdpQuery: return "during SDP query"
            case .rfcommSetup: return "during RFCOMM setup"
            case .unknown(let v): return "stage \(v)"
            }
        }
    }

    public var address: BDAddr
    /// The cause: BT_ERROR (details in `btStatus`), NOT_FOUND (SDP found no such service), TIMEOUT (the
    /// Bridge's 30 s guard), CANCELLED (RFCOMM_DISCONNECT / BT_DISCONNECT)…
    public var error: BridgeErrorCode
    /// Bluetooth stack / HCI status (e.g. 0x04 page timeout, 0x05 authentication failure), 0 if none.
    public var btStatus: UInt8
    /// When it failed (not why; see `Stage`).
    public var stage: Stage

    public init(address: BDAddr, error: BridgeErrorCode, btStatus: UInt8, stage: Stage) {
        self.address = address
        self.error = error
        self.btStatus = btStatus
        self.stage = stage
    }

    public init(body: [UInt8]) throws {
        var r = ByteReader(body, type: .rfcommConnectFailed)
        try r.requireMinimum(10)
        address = try r.addr()
        error = BridgeErrorCode(try r.u16())
        btStatus = try r.u8()
        stage = Stage(rawValue: try r.u8())
    }

    public func encodeBody() -> [UInt8] {
        var w = ByteWriter(capacity: 10)
        w.addr(address); w.u16(error.rawValue); w.u8(btStatus); w.u8(stage.rawValue)
        return w.bytes
    }
}

/// INQUIRY_RESULT (0x49, §6.9): one discoverable device found by INQUIRY_START. Minimum 11 bytes.
/// The Bridge reports each address at most once per scan and may drop results (counted in
/// INQUIRY_COMPLETE.dropped).
public struct InquiryResultEvent: Equatable, Hashable, Sendable, CustomStringConvertible {
    /// Major device class "Phone" in the Class of Device (Bluetooth Assigned Numbers, bits 12–8).
    public static let majorDeviceClassPhone: UInt8 = 0x02
    public static let minimumLength = 11

    public var address: BDAddr
    /// Class of Device, 24 bits (sent big-endian).
    public var classOfDevice: UInt32
    /// dBm as sent (signed 8 bit); `BridgeProtocol.inquiryRSSIUnknown` (0x7F) = unknown, see `rssiDBm`.
    public var rssi: Int8
    /// From the device's extended inquiry response (≤ 32 bytes on the wire); empty when the response carried
    /// none, which does not mean the device has no name (§6.9).
    public var name: String

    public init(address: BDAddr, classOfDevice: UInt32, rssi: Int8, name: String) {
        self.address = address
        self.classOfDevice = classOfDevice & 0xFF_FFFF
        self.rssi = rssi
        self.name = name
    }

    /// Decoding: trailing bytes are ignored (§2); a name running past the end throws `tooShort`. The name is
    /// cut at the first NUL byte (§6.9) and invalid UTF-8 is decoded leniently (U+FFFD), never rejected.
    /// A name longer than 32 bytes is accepted as sent.
    public init(body: [UInt8]) throws {
        var r = ByteReader(body, type: .inquiryResult)
        try r.requireMinimum(Self.minimumLength)
        address = try r.addr()
        let cod = try r.raw(3)
        classOfDevice = UInt32(cod[0]) << 16 | UInt32(cod[1]) << 8 | UInt32(cod[2])
        rssi = try r.i8()
        let nameBytes = try r.raw(Int(try r.u8()))
        name = String(decoding: nameBytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// The name is truncated to 32 bytes on a UTF-8 boundary, as the Bridge does.
    public func encodeBody() -> [UInt8] {
        var w = ByteWriter(capacity: Self.minimumLength + BridgeProtocol.inquiryNameMax)
        w.addr(address)
        w.u8(UInt8((classOfDevice >> 16) & 0xFF)); w.u8(UInt8((classOfDevice >> 8) & 0xFF)); w.u8(UInt8(classOfDevice & 0xFF))
        w.i8(rssi)
        w.string(name, maxBytes: BridgeProtocol.inquiryNameMax)
        return w.bytes
    }

    /// nil when the Bridge reported 0x7F (unknown).
    public var rssiDBm: Int? { rssi == BridgeProtocol.inquiryRSSIUnknown ? nil : Int(rssi) }
    /// Major device class (CoD bits 12–8).
    public var majorDeviceClass: UInt8 { UInt8((classOfDevice >> 8) & 0x1F) }
    /// The major device class is Phone (0x02).
    public var isPhone: Bool { majorDeviceClass == Self.majorDeviceClassPhone }

    public var description: String {
        "\(address) cod 0x\(String(format: "%06X", classOfDevice))\(isPhone ? " (phone)" : "") rssi "
            + (rssiDBm.map { "\($0) dBm" } ?? "unknown") + " name \"\(name)\""
    }
}

/// INQUIRY_COMPLETE (0x4A, §6.10): exactly one per accepted INQUIRY_START, after all its results. Minimum 4 bytes.
public struct InquiryCompleteEvent: Equatable, Hashable, Sendable, CustomStringConvertible {
    public enum Reason: Equatable, Hashable, Sendable, CustomStringConvertible {
        /// 0: the scan time elapsed (normal end).
        case timeElapsed
        /// 1: stopped by INQUIRY_CANCEL.
        case cancelled
        /// 2: error, or aborted by the Bridge (controller left WORKING / refused, or it did not confirm a
        /// cancel in time).
        case error
        case unknown(UInt8)

        public init(rawValue: UInt8) {
            switch rawValue {
            case 0: self = .timeElapsed
            case 1: self = .cancelled
            case 2: self = .error
            default: self = .unknown(rawValue)
            }
        }

        public var rawValue: UInt8 {
            switch self {
            case .timeElapsed: return 0
            case .cancelled: return 1
            case .error: return 2
            case .unknown(let v): return v
            }
        }

        public var description: String {
            switch self {
            case .timeElapsed: return "time elapsed"
            case .cancelled: return "cancelled"
            case .error: return "error"
            case .unknown(let v): return "reason \(v)"
            }
        }
    }

    public static let minimumLength = 4

    public var reason: Reason
    /// HCI status, 0 if none.
    public var btStatus: UInt8
    /// INQUIRY_RESULT events sent for this scan (saturates at 255).
    public var reported: UInt8
    /// Results not reported (queue space / device limit); an upper bound, not a device count (saturates at 255).
    public var dropped: UInt8

    public init(reason: Reason, btStatus: UInt8 = 0, reported: UInt8, dropped: UInt8 = 0) {
        self.reason = reason
        self.btStatus = btStatus
        self.reported = reported
        self.dropped = dropped
    }

    public init(body: [UInt8]) throws {
        var r = ByteReader(body, type: .inquiryComplete)
        try r.requireMinimum(Self.minimumLength)
        reason = Reason(rawValue: try r.u8())
        btStatus = try r.u8()
        reported = try r.u8()
        dropped = try r.u8()
    }

    public func encodeBody() -> [UInt8] { [reason.rawValue, btStatus, reported, dropped] }

    public var description: String {
        "\(reason), \(reported) reported, \(dropped) dropped" + (btStatus != 0 ? String(format: ", bt_status 0x%02X", btStatus) : "")
    }
}

/// Events 0x40–0x4A (B→H, id = 0).
public enum BridgeEvent: Equatable, Sendable {
    case bridgeReady(BridgeStatusBody)
    case btState(BTStateEvent)
    case aclConnected(ACLConnectedEvent)
    case aclDisconnected(ACLDisconnectedEvent)
    case pairingConfirmRequest(PairingConfirmRequestEvent)
    case pairingComplete(PairingCompleteEvent)
    case rfcommOpened(RfcommOpenedEvent)
    case rfcommClosed(RfcommClosedEvent)
    case rfcommConnectFailed(RfcommConnectFailedEvent)
    case inquiryResult(InquiryResultEvent)
    case inquiryComplete(InquiryCompleteEvent)

    public var type: BridgeMessageType {
        switch self {
        case .bridgeReady: return .bridgeReady
        case .btState: return .btState
        case .aclConnected: return .aclConnected
        case .aclDisconnected: return .aclDisconnected
        case .pairingConfirmRequest: return .pairingConfirmRequest
        case .pairingComplete: return .pairingComplete
        case .rfcommOpened: return .rfcommOpened
        case .rfcommClosed: return .rfcommClosed
        case .rfcommConnectFailed: return .rfcommConnectFailed
        case .inquiryResult: return .inquiryResult
        case .inquiryComplete: return .inquiryComplete
        }
    }

    public init(type: BridgeMessageType, body: [UInt8]) throws {
        switch type {
        case .bridgeReady: self = .bridgeReady(try BridgeStatusBody(body: body, type: .bridgeReady))
        case .btState: self = .btState(try BTStateEvent(body: body))
        case .aclConnected: self = .aclConnected(try ACLConnectedEvent(body: body))
        case .aclDisconnected: self = .aclDisconnected(try ACLDisconnectedEvent(body: body))
        case .pairingConfirmRequest: self = .pairingConfirmRequest(try PairingConfirmRequestEvent(body: body))
        case .pairingComplete: self = .pairingComplete(try PairingCompleteEvent(body: body))
        case .rfcommOpened: self = .rfcommOpened(try RfcommOpenedEvent(body: body))
        case .rfcommClosed: self = .rfcommClosed(try RfcommClosedEvent(body: body))
        case .rfcommConnectFailed: self = .rfcommConnectFailed(try RfcommConnectFailedEvent(body: body))
        case .inquiryResult: self = .inquiryResult(try InquiryResultEvent(body: body))
        case .inquiryComplete: self = .inquiryComplete(try InquiryCompleteEvent(body: body))
        default: throw BridgeDecodeError.invalidField(type, "not an event type")
        }
    }

    public func encodeBody() -> [UInt8] {
        switch self {
        case .bridgeReady(let v): return v.encodeBody()
        case .btState(let v): return v.encodeBody()
        case .aclConnected(let v): return v.encodeBody()
        case .aclDisconnected(let v): return v.encodeBody()
        case .pairingConfirmRequest(let v): return v.encodeBody()
        case .pairingComplete(let v): return v.encodeBody()
        case .rfcommOpened(let v): return v.encodeBody()
        case .rfcommClosed(let v): return v.encodeBody()
        case .rfcommConnectFailed(let v): return v.encodeBody()
        case .inquiryResult(let v): return v.encodeBody()
        case .inquiryComplete(let v): return v.encodeBody()
        }
    }
}

// MARK: - Any message

/// A decoded frame of any type.
public enum BridgeMessage: Equatable, Sendable {
    case hello(HelloMessage)
    case helloAck(HelloAckMessage)
    case auth(AuthMACBody)
    case authOk(AuthMACBody)
    case ping(id: UInt16, payload: Data)
    case pong(id: UInt16, payload: Data)
    case pairRequest(PairPublicKeyBody)
    case pairResponse(PairPublicKeyBody)
    case error(BridgeErrorMessage)
    case command(id: UInt16, BridgeCommand)
    case response(id: UInt16, BridgeResponse)
    case event(BridgeEvent)
    case data(sessionID: UInt16, payload: Data)
    /// A type this implementation does not know (§2: skip it).
    case unknown(BridgeFrame)

    /// Decodes the payload according to `frame.type`. Throws `BridgeDecodeError` for bodies that are too
    /// short / malformed; unknown types are not an error.
    public init(frame: BridgeFrame) throws {
        let body = [UInt8](frame.payload)
        switch frame.type {
        case .hello: self = .hello(try HelloMessage(body: body))
        case .helloAck: self = .helloAck(try HelloAckMessage(body: body))
        case .auth: self = .auth(try AuthMACBody(body: body, type: .auth))
        case .authOk: self = .authOk(try AuthMACBody(body: body, type: .authOk))
        case .ping: self = .ping(id: frame.id, payload: frame.payload)
        case .pong: self = .pong(id: frame.id, payload: frame.payload)
        case .pairRequest: self = .pairRequest(try PairPublicKeyBody(body: body, type: .pairRequest))
        case .pairResponse: self = .pairResponse(try PairPublicKeyBody(body: body, type: .pairResponse))
        case .error: self = .error(try BridgeErrorMessage(body: body))
        case .response: self = .response(id: frame.id, try BridgeResponse(body: body))
        case .data: self = .data(sessionID: frame.id, payload: frame.payload)
        case let t where t.isCommand: self = .command(id: frame.id, try BridgeCommand(type: t, body: body))
        case let t where t.isEvent: self = .event(try BridgeEvent(type: t, body: body))
        default: self = .unknown(frame)
        }
    }

    public var type: BridgeMessageType {
        switch self {
        case .hello: return .hello
        case .helloAck: return .helloAck
        case .auth: return .auth
        case .authOk: return .authOk
        case .ping: return .ping
        case .pong: return .pong
        case .pairRequest: return .pairRequest
        case .pairResponse: return .pairResponse
        case .error: return .error
        case .command(_, let c): return c.type
        case .response: return .response
        case .event(let e): return e.type
        case .data: return .data
        case .unknown(let f): return f.type
        }
    }

    public func frame() -> BridgeFrame {
        switch self {
        case .hello(let m): return BridgeFrame(type: .hello, payload: Data(m.encodeBody()))
        case .helloAck(let m): return BridgeFrame(type: .helloAck, payload: Data(m.encodeBody()))
        case .auth(let m): return BridgeFrame(type: .auth, payload: Data(m.encodeBody()))
        case .authOk(let m): return BridgeFrame(type: .authOk, payload: Data(m.encodeBody()))
        case let .ping(id, payload): return BridgeFrame(type: .ping, id: id, payload: payload)
        case let .pong(id, payload): return BridgeFrame(type: .pong, id: id, payload: payload)
        case .pairRequest(let m): return BridgeFrame(type: .pairRequest, payload: Data(m.encodeBody()))
        case .pairResponse(let m): return BridgeFrame(type: .pairResponse, payload: Data(m.encodeBody()))
        case .error(let m): return BridgeFrame(type: .error, payload: Data(m.encodeBody()))
        case let .command(id, c): return BridgeFrame(type: c.type, id: id, payload: Data(c.encodeBody()))
        case let .response(id, r): return BridgeFrame(type: .response, id: id, payload: Data(r.encodeBody()))
        case .event(let e): return BridgeFrame(type: e.type, payload: Data(e.encodeBody()))
        case let .data(sid, payload): return BridgeFrame(type: .data, id: sid, payload: payload)
        case .unknown(let f): return f
        }
    }
}
