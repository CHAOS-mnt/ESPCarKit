// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
@testable import ESPBridge

// MARK: - Hex

func hexBytes(_ s: String) -> [UInt8] {
    let clean = s.filter { $0.isHexDigit }
    precondition(clean.count % 2 == 0, "odd hex length")
    var out: [UInt8] = []
    var i = clean.startIndex
    while i < clean.endIndex {
        let j = clean.index(i, offsetBy: 2)
        out.append(UInt8(clean[i..<j], radix: 16)!)
        i = j
    }
    return out
}

func hexData(_ s: String) -> Data { Data(hexBytes(s)) }

extension Collection where Element == UInt8 {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

func addr(_ s: String) -> BDAddr { BDAddr(string: s)! }

// MARK: - JSON (heterogeneous vectors.json)

enum JSONValue: Decodable, Equatable {
    case string(String), number(Double), bool(Bool), array([JSONValue]), object([String: JSONValue]), null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    var string: String? { if case .string(let s) = self { return s }; return nil }
    var int: Int? { if case .number(let n) = self { return Int(exactly: n) }; return nil }
    var array: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    var object: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }
    var bytes: [UInt8]? { string.map(hexBytes) }
}

enum TestVectors {
    /// Snapshot of the ESP32 firmware repository's tools/tests/vectors.json (Resources/bridge-protocol-vectors.origin.txt).
    static func load(file: StaticString = #filePath, line: UInt = #line) throws -> JSONValue {
        var url = Bundle.module.url(forResource: "bridge-protocol-vectors", withExtension: "json")
        if url == nil {
            url = URL(fileURLWithPath: "\(file)").deletingLastPathComponent()
                .appendingPathComponent("Resources/bridge-protocol-vectors.json")
        }
        let data = try Data(contentsOf: try XCTUnwrap(url, file: file, line: line))
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }
}

// MARK: - Fixed handshake parameters of §11

enum Fixed {
    static let psk = "test-psk"
    static let clientNonce = hexBytes("000102030405060708090a0b0c0d0e0f")
    static let serverNonce = hexBytes("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff")
    static let phone = addr("AA:BB:CC:DD:EE:FF")
    static let bridgeAddr = addr("24:0A:C4:00:00:01")
}

// MARK: - Fake bridge

/// A small, deterministic implementation of the Bridge side of the protocol, enough to drive the
/// engine end to end in memory: handshake + auth, all commands, PING, DATA, a simulated phone.
final class FakeBridge {
    struct Config {
        var psk: String? = Fixed.psk
        var authRequired = true
        var supportedVersions: ClosedRange<UInt8> = 1...1
        var idleTimeout: UInt16 = 15
        var maxPayload: UInt16 = 4096
        var serverNonce = Fixed.serverNonce
        var name = "ESP32 Bridge"
        var firmware = HelloAckMessage.FirmwareVersion(0, 1, 0)
        var localAddress = Fixed.bridgeAddr
        var phoneAddress = Fixed.phone
        var bonds: [BondEntry] = [BondEntry(address: Fixed.phone, linkKeyType: 7)]
        var btState: BTControllerState = .working
        /// AUTH_OK carries a wrong MAC.
        var corruptBridgeMAC = false
        /// RFCOMM_CONNECT → RESPONSE(OK) and then RFCOMM_OPENED (outgoing).
        var openOnConnect = true
        /// RFCOMM_CONNECT → RESPONSE(OK) then RFCOMM_CONNECT_FAILED with this error…
        var connectFailure: BridgeErrorCode?
        /// …and this bt_status (default 0x04, page timeout)…
        var connectFailureBTStatus: UInt8 = 0x04
        /// …preceded by PAIRING_COMPLETE(status, bonded 0) when set (§3: events after the RESPONSE).
        var pairingFailureStatus: UInt8?
        /// Commands get no RESPONSE at all.
        var silent = false
        /// PINGs get no PONG.
        var ignorePings = false
        var aclPeer: BDAddr? = nil
        /// DATA frames to the host are at most this long (§8.1: ≤ 1024).
        var dataChunk = 1024
        /// Old firmware: INQUIRY_START / INQUIRY_CANCEL get RESPONSE(UNSUPPORTED) (§2, §5.11).
        var inquiryUnsupported = false
        /// Devices a scan finds; all reported right after RESPONSE(OK) (the test ends the scan with `completeInquiry`).
        var scanDevices: [InquiryResultEvent] = []
        /// The next N INQUIRY_START get BUSY.
        var inquiryBusyCount = 0
        /// RFCOMM_CONNECT → RESPONSE(OK) and the outgoing connect stays in progress (no event) until
        /// `finishPendingConnect` or RFCOMM_DISCONNECT(0) (→ RFCOMM_CONNECT_FAILED(CANCELLED)). Overrides
        /// `openOnConnect` / `connectFailure`.
        var connectStaysPending = false
        /// The phone connects in (RFCOMM_OPENED) just before the next N INQUIRY_START are processed while no session
        /// is open, so they get BUSY (the phone reconnecting after the Host closed its session for a scan).
        var phoneReconnectsBeforeInquiryStart = 0

        // Pairing (§4.5). Defaults: firmware without pairing, i.e. HELLO_ACK.flags exactly as before (0x01 / 0x00).
        /// HELLO_ACK PAIRING_SUPPORTED; false = every PAIR_REQUEST gets ERROR(UNEXPECTED_MESSAGE) (§4.5).
        var pairingSupported = false
        /// The pairing window (checked when PAIR_REQUEST arrives); closed after a successful pairing.
        var pairingWindowOpen = false
        /// HELLO_ACK.flags sent as is (a rogue / inconsistent bridge), instead of the ones derived above (incl. ENCRYPTED).
        var helloAckFlagsOverride: UInt8?
        /// The bridge's ephemeral private key (RFC 7748 §6.1 Bob for the vector tests); nil = random per pairing.
        var pairingPrivateKey: [UInt8]?
        /// PAIR_RESPONSE payload sent instead of the real public key (short / low-order keys).
        var pairResponsePayloadOverride: [UInt8]?
        /// PAIR_RESPONSE is held until `releasePairResponse()` (the bridge computing for ~1 s).
        var holdPairResponse = false
        /// Another pairing is running / internal failure: PAIR_REQUEST gets PAIRING_NOT_ALLOWED although the window is open.
        var pairingBusy = false
        /// After AUTH with the new PSK verified (and saved), close without AUTH_OK (AUTH_OK lost in transit).
        var dropAuthOkAfterPairing = false

        // Session encryption (§4.6). Default: firmware with §4.6, i.e. every session the engine completes is encrypted.
        /// Selects encryption when HELLO requests it and authentication is on (HELLO_ACK.flags bit3). false: firmware
        /// without §4.6 (HELLO.flags ignored, never ENCRYPTED), which the engine must refuse.
        var encryptionSupported = true
        /// A device on the path clears the HELLO request bit before the bridge sees it (downgrade attempt): the bridge
        /// then answers without ENCRYPTED, and its key derivation uses the altered flags byte.
        var pathStripsEncryptionRequest = false
    }

    enum Phase { case connected, authenticating, ready, closed }

    var config: Config
    private(set) var phase: Phase = .connected
    private var decoder = BridgeFrameDecoder()
    private var outbox = Data()
    private(set) var received: [BridgeFrame] = []
    private(set) var clientNonce: [UInt8] = []
    private(set) var sessionID: UInt16 = 0
    private var nextSessionID: UInt16 = 1
    /// Bytes the "phone" received over RFCOMM.
    private(set) var phoneReceived: [UInt8] = []
    /// Host DATA dropped because of a session ID mismatch (§8.2).
    private(set) var droppedBytes = 0
    private(set) var errorSent: BridgeErrorCode?
    /// ERROR frames the host sent us.
    private(set) var errorsReceived: [BridgeErrorMessage] = []
    private(set) var pairingMode = false
    private(set) var hostConfirms = false
    private(set) var connectable = true
    private(set) var pairingReplies: [(BDAddr, Bool)] = []
    /// A scan is running (§5.11).
    private(set) var inquiring = false
    private var inquiryReported = 0
    /// An outgoing RFCOMM connect in progress (`connectStaysPending`).
    private(set) var outgoingConnect: BDAddr?
    /// Pairing state of the current connection.
    private(set) var pairRequestsReceived = 0
    /// The PSK derived by the current connection's pairing, not yet confirmed by AUTH.
    private(set) var pairingCandidate: String?
    private var heldPairResponse: [UInt8]?
    /// Successful pairings (the bridge's PSK was replaced).
    private(set) var pairingsCompleted = 0
    // Session encryption (§4.6), per connection.
    /// HELLO.flags as received and HELLO_ACK.flags as sent.
    private(set) var helloFlags: UInt8 = 0
    private(set) var helloAckFlagsSent: UInt8 = 0
    /// This connection selected encryption (HELLO_ACK bit3 sent).
    private(set) var encrypted = false
    /// Bridge → Host: sealing after AUTH_OK went out. Host → Bridge: opening after AUTH was accepted.
    private(set) var txCipher: BridgeFrameCipher?
    private(set) var rxCipher: BridgeFrameCipher?
    /// The Host → Bridge key of this connection (for the harness's wire tap, which opens the host's frames itself).
    private(set) var hostToBridgeKey: [UInt8]?
    private var txActive = false
    private var rxActive = false
    /// Every byte the host wrote on this connection (the wire, i.e. ciphertext in an encrypted session).
    private(set) var wireReceived = Data()
    /// Host frames that did not verify (each one ends the connection with ERROR(DECRYPT_FAILED)).
    private(set) var decryptFailures = 0

    init(config: Config = Config()) { self.config = config }

    /// Sends a PAIR_RESPONSE held by `holdPairResponse`.
    func releasePairResponse() {
        guard let payload = heldPairResponse else { return }
        heldPairResponse = nil
        send(.pairResponse(PairPublicKeyBody(publicKey: payload)))
    }

    private var helloAckFlags: UInt8 {
        if let override = config.helloAckFlagsOverride { return override }
        var flags: UInt8 = config.authRequired ? 0x01 : 0x00
        // §4.5: a bridge with authentication disabled does not support pairing.
        if config.authRequired, config.pairingSupported {
            flags |= 0x02
            if config.pairingWindowOpen { flags |= 0x04 }
        }
        return flags
    }

    /// §4.5 bridge side, in the documented check order: duplicate / misplaced → length → support → window / busy →
    /// all-zero shared secret.
    private func handlePairRequest(_ f: BridgeFrame) {
        pairRequestsReceived += 1
        guard pairRequestsReceived == 1 else { return fatal(.unexpectedMessage, "duplicate PAIR_REQUEST") }
        guard config.authRequired, config.pairingSupported else { return fatal(.unexpectedMessage, "unexpected message") }
        guard f.payload.count == 32 else { return fatal(.unexpectedMessage, "bad PAIR_REQUEST length") }
        guard config.pairingWindowOpen, !config.pairingBusy else {
            return fatal(.pairingNotAllowed, "pairing window closed")
        }
        let agreement = config.pairingPrivateKey.map { X25519KeyAgreement(fixedPrivateKey: $0) } ?? X25519KeyAgreement()
        let bridgePublic = try! agreement.makeEphemeralPublicKey()
        let hostPublic = [UInt8](f.payload)
        let shared = try! agreement.sharedSecret(with: hostPublic)
        guard !BridgePairing.isAllZero(shared) else { return fatal(.unexpectedMessage, "all-zero shared secret") }
        pairingCandidate = BridgePairing.derivePSK(sharedSecret: shared, clientNonce: clientNonce,
                                                   serverNonce: config.serverNonce, hostPublicKey: hostPublic,
                                                   bridgePublicKey: bridgePublic)
        if let override = config.pairResponsePayloadOverride {
            send(.unknown(BridgeFrame(type: .pairResponse, payload: Data(override))))
        } else if config.holdPairResponse {
            heldPairResponse = bridgePublic
        } else {
            send(.pairResponse(PairPublicKeyBody(publicKey: bridgePublic)))
        }
    }

    /// The pending outgoing connect ends: RFCOMM_OPENED, or RFCOMM_CONNECT_FAILED with `error`.
    func finishPendingConnect(error: BridgeErrorCode? = nil) {
        guard let address = outgoingConnect else { return }
        outgoingConnect = nil
        if let error {
            send(.rfcommConnectFailed(RfcommConnectFailedEvent(address: address, error: error, btStatus: 0x04,
                                                                stage: .rfcommSetup)))
        } else {
            config.phoneAddress = address
            openSession(direction: .outgoing)
        }
    }

    /// A new TCP connection (state that belongs to the Host session is reset, Bluetooth state kept).
    func newConnection() {
        phase = .connected
        decoder.reset()
        outbox.removeAll()
        received.removeAll()
        errorSent = nil
        pairRequestsReceived = 0
        pairingCandidate = nil
        heldPairResponse = nil
        helloFlags = 0
        helloAckFlagsSent = 0
        encrypted = false
        txCipher = nil
        rxCipher = nil
        hostToBridgeKey = nil
        txActive = false
        rxActive = false
        wireReceived = Data()
        inquiring = false   // §5.11: the scan is cancelled with the Host session, without INQUIRY_COMPLETE
        if sessionID != 0 { sessionID = 0 }   // §9.3: the Host session ended → RFCOMM closed
        outgoingConnect = nil
    }

    /// The running scan ends: INQUIRY_COMPLETE (§6.10).
    func completeInquiry(reason: InquiryCompleteEvent.Reason = .timeElapsed) {
        guard inquiring else { return }
        inquiring = false
        send(.inquiryComplete(InquiryCompleteEvent(reason: reason, reported: UInt8(min(inquiryReported, 255)))))
    }

    var wantsClose: Bool { phase == .closed }
    /// True when nothing is waiting to be delivered to the host.
    var outboxIsEmpty: Bool { outbox.isEmpty }

    func takeOutput() -> Data {
        defer { outbox.removeAll() }
        return outbox
    }

    /// The Host closed TCP.
    func hostDisconnected() {
        phase = .closed
        sessionID = 0
        inquiring = false
        outgoingConnect = nil
    }

    func receive(_ bytes: Data) {
        guard phase != .closed else { return }
        wireReceived.append(bytes)
        let out = decoder.feed(bytes)
        for wire in out.frames {
            guard phase != .closed else { return }
            var f = wire
            if rxActive, let rx = rxCipher {
                // §4.6: framing first, then open; a frame that does not verify is fatal (sealed ERROR, close).
                switch rx.open(wire) {
                case .success(let plain): f = plain
                case .failure:
                    decryptFailures += 1
                    return fatal(.decryptFailed, "frame does not verify")
                }
            }
            received.append(f)
            handle(f)
        }
        if let e = out.error { fatal(e.code, "framing") }
    }

    // MARK: Bridge → Host helpers

    /// Sealed once this connection's AUTH_OK has gone out (§4.6), in clear before.
    func send(_ message: BridgeMessage) {
        let frame = message.frame()
        if txActive, let tx = txCipher {
            precondition(tx.seal(frame, appendingTo: &outbox), "test bridge could not seal")
        } else {
            frame.append(to: &outbox)
        }
    }
    func send(_ event: BridgeEvent) { send(.event(event)) }
    func sendRaw(_ bytes: [UInt8]) { outbox.append(contentsOf: bytes) }

    func fatal(_ code: BridgeErrorCode, _ msg: String = "", detail: UInt16 = 0) {
        send(.error(BridgeErrorMessage(code: code, detail: detail, message: msg)))
        errorSent = code
        phase = .closed
        sessionID = 0
    }

    func statusBody() -> BridgeStatusBody {
        var flags: BridgeStatusFlags = [.connectable]
        if pairingMode { flags.insert([.pairingMode, .discoverable]) }
        if hostConfirms { flags.insert(.hostConfirms) }
        if config.aclPeer != nil { flags.insert(.aclConnected) }
        if sessionID != 0 { flags.insert(.rfcommOpen) }
        if outgoingConnect != nil { flags.insert(.connecting) }
        return BridgeStatusBody(btState: config.btState, flags: flags,
                                localAddress: config.btState == .working ? config.localAddress : .zero,
                                bondCount: UInt8(config.bonds.count), serverChannel: 1,
                                aclPeer: config.aclPeer ?? .zero, sessionID: sessionID,
                                rfcommPeer: sessionID != 0 ? config.phoneAddress : .zero,
                                rfcommChannel: sessionID != 0 ? 1 : 0, rfcommDirection: .incoming,
                                rfcommMTU: sessionID != 0 ? 990 : 0, uptimeSeconds: 42, freeHeap: 150_000,
                                minFreeHeap: 140_000, droppedBytes: UInt32(droppedBytes), b2hCapacity: 8192,
                                h2bCapacity: 8192, wifiRSSI: -50, name: config.name)
    }

    /// The phone connects in (RFCOMM_OPENED direction 0).
    @discardableResult
    func phoneConnectIn() -> UInt16 {
        openSession(direction: .incoming)
    }

    func phoneSend(_ bytes: [UInt8]) {
        precondition(sessionID != 0, "no session")
        var i = 0
        while i < bytes.count {
            let end = min(i + config.dataChunk, bytes.count)
            send(.data(sessionID: sessionID, payload: Data(bytes[i..<end])))
            i = end
        }
    }

    func phoneClose(reason: RfcommCloseReason = .remote, hci: UInt8 = 0) {
        guard sessionID != 0 else { return }
        send(.rfcommClosed(RfcommClosedEvent(sessionID: sessionID, reason: reason, hciReason: hci)))
        sessionID = 0
    }

    func aclConnect(_ a: BDAddr, direction: BridgeLinkDirection = .incoming) {
        config.aclPeer = a
        send(.aclConnected(ACLConnectedEvent(address: a, direction: direction)))
    }

    func aclDrop(hci: UInt8 = 0x08) {
        if sessionID != 0 { phoneClose(reason: .aclLost, hci: hci) }
        if let a = config.aclPeer {
            send(.aclDisconnected(ACLDisconnectedEvent(address: a, hciReason: hci)))
            config.aclPeer = nil
        }
    }

    // MARK: Host → Bridge handling

    private func handle(_ f: BridgeFrame) {
        switch phase {
        case .connected:
            guard f.type == .hello, let hello = try? HelloMessage(body: [UInt8](f.payload)) else {
                return fatal(.unexpectedMessage)
            }
            let lo = max(hello.minVersion, config.supportedVersions.lowerBound)
            let hi = min(hello.maxVersion, config.supportedVersions.upperBound)
            guard lo <= hi else {
                return fatal(.unsupportedVersion, "", detail: UInt16(config.supportedVersions.lowerBound) << 8
                                | UInt16(config.supportedVersions.upperBound))
            }
            // §4.6: firmware without encryption ignores HELLO.flags.
            var seenFlags = hello.flags
            if config.pathStripsEncryptionRequest { seenFlags &= ~HelloMessage.flagEncryption }
            let requested = config.encryptionSupported && seenFlags & HelloMessage.flagEncryption != 0
            clientNonce = hello.clientNonce
            helloFlags = seenFlags
            // An override is sent as is: the bridge then encrypts exactly when it says ENCRYPTED (and authenticates).
            encrypted = config.authRequired
                && (config.helloAckFlagsOverride.map { $0 & HelloAckMessage.flagEncrypted != 0 } ?? requested)
            var flags = helloAckFlags
            if encrypted { flags |= HelloAckMessage.flagEncrypted }
            helloAckFlagsSent = flags
            send(.helloAck(HelloAckMessage(version: hi, flags: flags, maxPayload: config.maxPayload,
                                           idleTimeoutSeconds: config.idleTimeout, firmwareVersion: config.firmware,
                                           serverNonce: config.serverNonce, name: config.name)))
            phase = .authenticating
        case .authenticating:
            if f.type == .pairRequest { return handlePairRequest(f) }
            guard f.type == .auth, let auth = try? AuthMACBody(body: [UInt8](f.payload), type: .auth) else {
                if f.type == .error { errorsReceived.append(BridgeErrorMessage.lenient(body: [UInt8](f.payload))); phase = .closed; return }
                return fatal(.unexpectedMessage)
            }
            // §4.5: AUTH before our PAIR_RESPONSE went out is UNEXPECTED_MESSAGE.
            if pairRequestsReceived > 0, heldPairResponse != nil || pairingCandidate == nil {
                return fatal(.unexpectedMessage, "AUTH before PAIR_RESPONSE")
            }
            if config.authRequired {
                // A pairing connection authenticates with the candidate; it is saved only once AUTH verifies.
                let pskText = pairingCandidate ?? config.psk ?? ""
                let psk = BridgeAuth.pskBytes(pskText)
                guard BridgeAuth.verifyHost(mac: auth.mac, psk: psk, clientNonce: clientNonce,
                                            serverNonce: config.serverNonce) else {
                    return fatal(.authFailed, "bad mac")
                }
                if encrypted {
                    // §4.6: keys from the PSK AUTH proved (a pairing's new one), both nonces, both flags bytes. Every
                    // host frame after AUTH is sealed; ours from BRIDGE_READY on.
                    let keys = BridgeSessionEncryption.deriveKeys(psk: psk, clientNonce: clientNonce,
                                                                  serverNonce: config.serverNonce, helloFlags: helloFlags,
                                                                  helloAckFlags: helloAckFlagsSent)
                    rxCipher = BridgeFrameCipher(key: keys.hostToBridge)
                    txCipher = BridgeFrameCipher(key: keys.bridgeToHost)
                    hostToBridgeKey = keys.hostToBridge
                    rxActive = true
                }
                if pairingCandidate != nil {
                    config.psk = pskText
                    config.pairingWindowOpen = false
                    pairingCandidate = nil
                    pairingsCompleted += 1
                    if config.dropAuthOkAfterPairing {
                        phase = .closed   // AUTH_OK lost: the connection ends without it
                        return
                    }
                }
                var mac = BridgeAuth.macBridge(psk: psk, clientNonce: clientNonce, serverNonce: config.serverNonce)
                if config.corruptBridgeMAC { mac[0] ^= 0xFF }
                send(.authOk(AuthMACBody(mac: mac)))   // in clear
                if encrypted { txActive = true }
            } else {
                send(.authOk(AuthMACBody(mac: [UInt8](repeating: 0, count: 32))))
            }
            phase = .ready
            send(.bridgeReady(statusBody()))
        case .ready:
            handleReady(f)
        case .closed:
            break
        }
    }

    private func handleReady(_ f: BridgeFrame) {
        switch f.type {
        case .ping:
            if !config.ignorePings { send(.pong(id: f.id, payload: f.payload)) }
        case .data:
            guard !f.payload.isEmpty else { return }
            if sessionID != 0 && f.id == sessionID { phoneReceived += f.payload } else { droppedBytes += f.payload.count }
        case .error:
            errorsReceived.append(BridgeErrorMessage.lenient(body: [UInt8](f.payload)))
            phase = .closed
        case let t where t.isCommand:
            guard !config.silent else { return }
            guard let command = try? BridgeCommand(type: t, body: [UInt8](f.payload)) else {
                return respond(f.id, .invalidParam)
            }
            execute(command, id: f.id)
        case .hello, .auth:
            fatal(.unexpectedMessage)
        default:
            break
        }
    }

    private func respond(_ id: UInt16, _ status: BridgeErrorCode, detail: UInt16 = 0, body: [UInt8] = []) {
        send(.response(id: id, BridgeResponse(status: status, detail: detail, body: body)))
    }

    @discardableResult
    private func openSession(direction: BridgeLinkDirection) -> UInt16 {
        sessionID = nextSessionID
        nextSessionID = nextSessionID == 0xFFFF ? 1 : nextSessionID + 1
        send(.rfcommOpened(RfcommOpenedEvent(sessionID: sessionID, address: config.phoneAddress, channel: 1,
                                             direction: direction, mtu: 990)))
        return sessionID
    }

    private func execute(_ command: BridgeCommand, id: UInt16) {
        switch command {
        case .getStatus:
            respond(id, .ok, body: statusBody().encodeBody())
        case let .rfcommConnect(address, _):
            if config.btState != .working { return respond(id, .btNotReady) }
            // §5.11: scan excludes RFCOMM; one connect at a time.
            if sessionID != 0 || inquiring || outgoingConnect != nil { return respond(id, .busy) }
            respond(id, .ok)
            if config.connectStaysPending {
                outgoingConnect = address
            } else if let failure = config.connectFailure {
                if let status = config.pairingFailureStatus {
                    send(.pairingComplete(PairingCompleteEvent(address: address, status: status, bonded: false)))
                }
                send(.rfcommConnectFailed(RfcommConnectFailedEvent(address: address, error: failure,
                                                                    btStatus: config.connectFailureBTStatus,
                                                                    stage: .rfcommSetup)))
            } else if config.openOnConnect {
                config.phoneAddress = address
                openSession(direction: .outgoing)
            }
        case .rfcommDisconnect(let sid):
            if sid == 0, sessionID == 0, outgoingConnect != nil {
                respond(id, .ok)   // §5.4: 0 also cancels the outgoing connect in progress
                return finishPendingConnect(error: .cancelled)
            }
            guard sessionID != 0, sid == 0 || sid == sessionID else { return respond(id, .notConnected) }
            respond(id, .ok)
            phoneClose(reason: .hostRequest)
        case .btDisconnect:
            guard config.aclPeer != nil else { return respond(id, .notConnected) }
            respond(id, .ok)
            if sessionID != 0 { phoneClose(reason: .hostRequest) }
            aclDrop(hci: 0x16)
        case let .setPairingMode(enable, confirms, _):
            pairingMode = enable
            hostConfirms = confirms
            respond(id, .ok)
            send(.btState(BTStateEvent(btState: .working, flags: statusBody().flags.intersection(.btStateMask),
                                       localAddress: config.localAddress, pairingRemainingSeconds: enable ? 120 : 0)))
        case .setConnectable(let on):
            connectable = on
            respond(id, .ok)
        case let .pairingReply(address, accept):
            pairingReplies.append((address, accept))
            respond(id, .ok)
        case .listBonds:
            respond(id, .ok, body: BondEntry.encodeList(config.bonds))
        case .deleteBond(let a):
            guard config.bonds.contains(where: { $0.address == a }) else { return respond(id, .notFound) }
            config.bonds.removeAll { $0.address == a }
            respond(id, .ok)
        case .clearBonds:
            config.bonds.removeAll()
            respond(id, .ok)
        case let .inquiryStart(duration, flags):
            // The mock's order: INVALID_PARAM → BT_NOT_READY → BUSY.
            if config.inquiryUnsupported { return respond(id, .unsupported) }
            guard BridgeProtocol.inquiryDurationRange.contains(duration), flags == 0 else { return respond(id, .invalidParam) }
            if config.btState != .working { return respond(id, .btNotReady) }
            if config.phoneReconnectsBeforeInquiryStart > 0, sessionID == 0 {
                config.phoneReconnectsBeforeInquiryStart -= 1
                phoneConnectIn()
            }
            if config.inquiryBusyCount > 0 {
                config.inquiryBusyCount -= 1
                return respond(id, .busy)
            }
            // §5.11: BUSY while an RFCOMM session exists or is being set up (incl. an outgoing connect).
            if inquiring || sessionID != 0 || outgoingConnect != nil { return respond(id, .busy) }
            respond(id, .ok)
            inquiring = true
            inquiryReported = 0
            for device in config.scanDevices {
                send(.inquiryResult(device))
                inquiryReported += 1
            }
        case .inquiryCancel:
            if config.inquiryUnsupported { return respond(id, .unsupported) }
            guard inquiring else { return respond(id, .notConnected) }
            respond(id, .ok)
            completeInquiry(reason: .cancelled)
        }
    }
}

// MARK: - Harness: engine + fake bridge + simulated clock

final class Harness {
    var now: Double = 1000
    let engine: BridgeClientEngine
    let bridge: FakeBridge
    private(set) var events: [BridgeEngineEvent] = []
    /// Bytes the host wrote, one entry per write, and when.
    private(set) var writes: [Data] = []
    private(set) var writeTimes: [Double] = []
    private(set) var connected = false
    /// How bridge output is split into reads (default: one read per pump).
    var splitReads: (Data) -> [Data] = { [$0] }
    /// Complete each write as soon as it is handed out (false: tests call `completeWrite()`).
    var autoCompleteWrites = true
    private(set) var writeOutstanding = false
    /// Reconnect automatically with this policy after `.linkClosed` / bridge close.
    var reconnectPolicy: ReconnectPolicy?
    private(set) var reconnectAt: Double?
    private(set) var reconnectDelays: [Double] = []
    private(set) var stoppedReason: BridgeLinkCloseReason?
    /// Data delivered to the "upper layer" per session.
    private(set) var received: [UInt16: [UInt8]] = [:]
    /// Every chunk of bytes the bridge sent to the host (the wire, all connections).
    private(set) var bridgeWire: [Data] = []
    /// Wire tap on the host's writes (all connections): every frame as the host meant it, i.e. opened after AUTH with
    /// this connection's Host → Bridge key (taken from the bridge once it accepted AUTH) and its own counter.
    private(set) var hostFrames: [(time: Double, frame: BridgeFrame)] = []
    /// Host frames after AUTH the tap could not open (no key: the bridge never accepted AUTH; or not sealed properly).
    /// Each one fails the test: it is kept in `hostFrames` by its clear header only, so an assertion on type / id alone
    /// would otherwise pass with broken sealing. (No test needs such frames; add an explicit opt-out if one ever does.)
    private(set) var unopenedHostFrames = 0
    private var tapDecoder = BridgeFrameDecoder()
    private var tapOpener: BridgeFrameCipher?
    private var tapAfterAuth = false

    init(config: BridgeClientConfiguration = Harness.defaultConfig(), bridge: FakeBridge.Config = FakeBridge.Config(),
         nonce: [UInt8] = Fixed.clientNonce) {
        engine = BridgeClientEngine(configuration: config, nonceSource: { _ in nonce })
        self.bridge = FakeBridge(config: bridge)
        engine.onEvent = { [unowned self] e in
            self.events.append(e)
            switch e {
            case .data(let sid, let d): self.received[sid, default: []] += d
            case .ready: self.reconnectPolicy?.linkReady()
            default: break
            }
        }
    }

    static func defaultConfig(psk: String? = Fixed.psk, autoConnect: Bool = false) -> BridgeClientConfiguration {
        var c = BridgeClientConfiguration(clientName: "py", psk: psk)
        c.autoConnect.enabled = autoConnect
        return c
    }

    func connect(pairing: BridgeKeyAgreement? = nil, usingPendingPairingKey: Bool = false) {
        bridge.newConnection()
        connected = true
        reconnectAt = nil
        tapDecoder.reset()
        tapOpener = nil
        tapAfterAuth = false
        engine.transportConnected(now: now, pairing: pairing, usingPendingPairingKey: usingPendingPairingKey)
        pump()
    }

    /// The tap's view of one host write (called after the bridge processed it, so the bridge has its keys by then).
    private func tap(_ write: Data) {
        for wire in tapDecoder.feed(write).frames {
            guard tapAfterAuth else {
                hostFrames.append((now, wire))
                if wire.type == .auth {
                    tapAfterAuth = true
                    tapOpener = bridge.hostToBridgeKey.map { BridgeFrameCipher(key: $0) }
                }
                continue
            }
            if let opener = tapOpener, case .success(let plain) = opener.open(wire) {
                hostFrames.append((now, plain))
            } else {
                unopenedHostFrames += 1
                XCTFail("host frame after AUTH did not open (\(wire.type))")
                hostFrames.append((now, wire))
            }
        }
    }

    /// Moves bytes both ways until nothing changes.
    func pump() {
        for _ in 0..<10_000 {
            var progress = false
            if connected, !writeOutstanding, let w = engine.nextWrite(now: now) {
                writes.append(w)
                writeTimes.append(now)
                bridge.receive(w)
                tap(w)
                writeOutstanding = true
                progress = true
                if autoCompleteWrites { completeWrite() }
            }
            let out = bridge.takeOutput()
            if connected, !out.isEmpty {
                bridgeWire.append(out)
                for chunk in splitReads(out) { engine.transportReceived(chunk, now: now) }
                progress = true
            }
            if connected, engine.closeRequested, !engine.hasPendingOutput || !autoCompleteWrites {
                closeTransport(error: nil, byHost: true)
                progress = true
            } else if connected, bridge.wantsClose, bridge.outboxIsEmpty {
                closeTransport(error: "closed by bridge", byHost: false)
                progress = true
            }
            if !progress { return }
        }
        XCTFail("pump did not settle")
    }

    func completeWrite() {
        guard writeOutstanding else { return }
        writeOutstanding = false
        engine.writeCompleted(now: now)
    }

    /// TCP drops (no ERROR frame).
    func dropTCP(error: String = "connection reset") {
        closeTransport(error: error, byHost: false)
    }

    private func closeTransport(error: String?, byHost: Bool) {
        guard connected else { return }
        connected = false
        writeOutstanding = false
        bridge.hostDisconnected()
        engine.transportClosed(now: now, error: error)
        if var policy = reconnectPolicy {
            switch policy.decide(after: engine.lastCloseReason) {
            case .retry(let delay):
                reconnectAt = now + delay
                reconnectDelays.append(delay)
            case .stop(let r):
                stoppedReason = r
            }
            reconnectPolicy = policy
        }
    }

    /// Advances the clock, firing engine timers (and scheduled reconnects) in order.
    func advance(by dt: Double) {
        let target = now + dt
        var guardCount = 0
        while true {
            guardCount += 1
            if guardCount > 100_000 { XCTFail("advance did not settle"); return }
            let engineDeadline = connected ? engine.nextDeadline : nil
            let next = [engineDeadline, reconnectAt].compactMap { $0 }.min()
            guard let t = next, t <= target else { break }
            now = max(now, t)
            if let r = reconnectAt, r <= now, !connected {
                connect()
            } else {
                engine.tick(now: now)
                pump()
            }
        }
        now = target
        if connected { engine.tick(now: now) }
        pump()
    }

    // MARK: Event helpers

    func clearEvents() { events.removeAll() }

    var linkCloseReasons: [BridgeLinkCloseReason] {
        events.compactMap { if case .linkClosed(let r) = $0 { return r } else { return nil } }
    }

    var openedSessions: [RfcommSession] {
        events.compactMap { if case .sessionOpened(let s) = $0 { return s } else { return nil } }
    }

    var closedSessions: [(RfcommSession, RfcommSessionEndReason)] {
        events.compactMap { if case let .sessionClosed(s, r) = $0 { return (s, r) } else { return nil } }
    }

    /// Frames the host sent, as plaintext (the wire tap opens every frame after AUTH).
    var sentFrames: [BridgeFrame] { hostFrames.map(\.frame) }

    func sentFrames(ofType t: BridgeMessageType) -> [BridgeFrame] { sentFrames.filter { $0.type == t } }

    /// (time, plaintext frame) for every frame the host wrote.
    var timedFrames: [(Double, BridgeFrame)] { hostFrames.map { ($0.time, $0.frame) } }

    /// The host's wire frames as written (after AUTH: header with length + 16, ciphertext and tag).
    var wireFrames: [BridgeFrame] {
        var d = BridgeFrameDecoder()
        return writes.flatMap { d.feed($0).frames }
    }
}

// MARK: - ManualLink: the engine against hand-written Bridge frames

/// Drives the engine directly with frames written by the test (no bridge logic): for exact ordering,
/// malformed input and timing tests.
///
/// It is the bridge end of an encrypted session (§4.6) like the real one: once a HELLO_ACK with ENCRYPTED was received,
/// every message after AUTH_OK is sealed (`receive`, `receiveRaw`) and every host frame after AUTH is opened (`written`).
/// The keys come from `sessionPSK`, the nonces and both flags bytes as they were on the wire. `receiveWire` delivers bytes
/// exactly as given (framing errors, hand-sealed or tampered frames).
final class ManualLink {
    var now: Double = 0
    let engine: BridgeClientEngine
    private(set) var events: [BridgeEngineEvent] = []
    /// Frames the host wrote, as plaintext (reading it first writes whatever the engine has queued).
    var written: [BridgeFrame] {
        flush()
        return log
    }
    private var log: [BridgeFrame] = []
    private var decoder = BridgeFrameDecoder()
    /// false: writes stay in flight until `completeWrite()`.
    var autoComplete = true
    private var inFlight = false
    /// Every buffer the engine handed out, as bytes (the wire).
    private(set) var rawWrites: [Data] = []
    /// The PSK the session keys come from: reset to the configured one by `connect`; a pairing or pending-key test sets
    /// the one AUTH will use after `connect` and before AUTH goes out.
    var sessionPSK: String
    private let clientNonce: [UInt8]
    /// This connection's HELLO.flags (as written) and the last HELLO_ACK received.
    private var helloFlags: UInt8 = 0
    private var ack: HelloAckMessage?
    /// Bridge → Host sealing (after AUTH_OK) and Host → Bridge opening (after AUTH), with their own counters.
    private(set) var bridgeSealer: BridgeFrameCipher?
    private(set) var hostOpener: BridgeFrameCipher?
    private var hostAuthSeen = false
    /// Host frames after AUTH that did not open (kept in `written` as they were on the wire, i.e. by their clear header
    /// only). Each one fails the test (no test needs such frames; add an explicit opt-out if one ever does).
    private(set) var unopenedHostFrames = 0

    init(config: BridgeClientConfiguration = Harness.defaultConfig(), nonce: [UInt8] = Fixed.clientNonce) {
        engine = BridgeClientEngine(configuration: config, nonceSource: { _ in nonce })
        sessionPSK = config.psk ?? Fixed.psk
        clientNonce = nonce
        engine.onEvent = { [unowned self] in self.events.append($0) }
    }

    func connect(pairing: BridgeKeyAgreement? = nil, usingPendingPairingKey: Bool = false) {
        decoder.reset()
        inFlight = false
        helloFlags = 0
        ack = nil
        bridgeSealer = nil
        hostOpener = nil
        hostAuthSeen = false
        sessionPSK = engine.configuration.psk ?? Fixed.psk
        engine.transportConnected(now: now, pairing: pairing, usingPendingPairingKey: usingPendingPairingKey)
        flush()
    }

    /// Both session keys of this connection (§4.6).
    func sessionKeys() -> BridgeSessionKeys? {
        guard let ack, ack.encrypted else { return nil }
        return BridgeSessionEncryption.deriveKeys(psk: BridgeAuth.pskBytes(sessionPSK), clientNonce: clientNonce,
                                                  serverNonce: ack.serverNonce, helloFlags: helloFlags,
                                                  helloAckFlags: ack.flags)
    }

    /// Writes everything the engine has (completing each write unless `autoComplete` is false).
    func flush() {
        while !inFlight, let w = engine.nextWrite(now: now) {
            rawWrites.append(w)
            for wire in decoder.feed(w).frames {
                guard hostAuthSeen else {
                    log.append(wire)
                    if wire.type == .hello, let hello = try? HelloMessage(body: [UInt8](wire.payload)) { helloFlags = hello.flags }
                    if wire.type == .auth {
                        hostAuthSeen = true
                        hostOpener = sessionKeys().map { BridgeFrameCipher(key: $0.hostToBridge) }
                    }
                    continue
                }
                if let opener = hostOpener, case .success(let plain) = opener.open(wire) {
                    log.append(plain)
                } else {
                    unopenedHostFrames += 1
                    XCTFail("host frame after AUTH did not open (\(wire.type))")
                    log.append(wire)
                }
            }
            inFlight = true
            if autoComplete { completeWrite() }
        }
    }

    func completeWrite() {
        guard inFlight else { return }
        inFlight = false
        engine.writeCompleted(now: now)
        flush()
    }

    /// The messages as the bridge would send them: in clear up to AUTH_OK, sealed after it.
    func receive(_ messages: BridgeMessage...) {
        var bytes = Data()
        for m in messages { append(m.frame(), to: &bytes) }
        engine.transportReceived(bytes, now: now)
        flush()
    }

    func receive(event: BridgeEvent) { receive(.event(event)) }

    /// Plaintext frame bytes (one or more complete frames), sealed like `receive` once the session is encrypted.
    func receiveRaw(_ bytes: [UInt8]) {
        var d = BridgeFrameDecoder()
        let parsed = d.feed(Data(bytes))
        precondition(parsed.error == nil, "receiveRaw takes complete frames; use receiveWire for framing errors")
        var out = Data()
        for f in parsed.frames { append(f, to: &out) }
        engine.transportReceived(out, now: now)
        flush()
    }

    /// Bytes exactly as given (no sealing): framing errors, hand-sealed or tampered frames.
    func receiveWire(_ bytes: [UInt8]) {
        engine.transportReceived(Data(bytes), now: now)
        flush()
    }

    private func append(_ frame: BridgeFrame, to bytes: inout Data) {
        if let sealer = bridgeSealer {
            precondition(sealer.seal(frame, appendingTo: &bytes), "test link could not seal")
        } else {
            frame.append(to: &bytes)
        }
        if frame.type == .helloAck, let a = try? HelloAckMessage(body: [UInt8](frame.payload)) { ack = a }
        if frame.type == .authOk, bridgeSealer == nil { bridgeSealer = sessionKeys().map { BridgeFrameCipher(key: $0.bridgeToHost) } }
    }

    /// A HELLO_ACK with the §11 parameters. `encrypted` defaults to `auth` (a bridge with §4.6 support; one with
    /// authentication disabled never selects encryption).
    static func helloAck(idle: UInt16 = 15, auth: Bool = true, encrypted: Bool? = nil, version: UInt8 = 1,
                         maxPayload: UInt16 = 4096) -> HelloAckMessage {
        let flags: UInt8 = (auth ? HelloAckMessage.flagAuthRequired : 0) | ((encrypted ?? auth) ? HelloAckMessage.flagEncrypted : 0)
        return HelloAckMessage(version: version, flags: flags, maxPayload: maxPayload, idleTimeoutSeconds: idle,
                               firmwareVersion: .init(0, 1, 0), serverNonce: Fixed.serverNonce, name: "ESP32 Bridge")
    }

    static func status(sessionID: UInt16 = 0, bonds: UInt8 = 1, acl: BDAddr = .zero, flags: BridgeStatusFlags = [.connectable],
                       bt: BTControllerState = .working) -> BridgeStatusBody {
        BridgeStatusBody(btState: bt, flags: flags, localAddress: Fixed.bridgeAddr, bondCount: bonds, serverChannel: 1,
                         aclPeer: acl, sessionID: sessionID, rfcommPeer: sessionID != 0 ? Fixed.phone : .zero,
                         rfcommChannel: sessionID != 0 ? 1 : 0, rfcommDirection: .incoming,
                         rfcommMTU: sessionID != 0 ? 990 : 0, name: "ESP32 Bridge")
    }

    /// Full handshake with the §11 parameters.
    func handshake(idle: UInt16 = 15, maxPayload: UInt16 = 4096, ready: BridgeStatusBody = ManualLink.status()) {
        connect()
        receive(.helloAck(Self.helloAck(idle: idle, maxPayload: maxPayload)))
        let mac = BridgeAuth.macBridge(psk: BridgeAuth.pskBytes(Fixed.psk), clientNonce: Fixed.clientNonce,
                                       serverNonce: Fixed.serverNonce)
        receive(.authOk(AuthMACBody(mac: mac)), .event(.bridgeReady(ready)))
        XCTAssertEqual(engine.phase, .ready)
    }

    func advance(to t: Double) {
        var n = 0
        while let d = engine.nextDeadline, d <= t {
            n += 1
            if n > 100_000 { XCTFail("timers did not settle"); return }
            now = max(now, d)
            engine.tick(now: now)
            flush()
        }
        now = t
        engine.tick(now: now)
        flush()
    }

    func advance(by dt: Double) { advance(to: now + dt) }

    func clear() {
        flush()
        events.removeAll()
        log.removeAll()
    }

    func written(_ t: BridgeMessageType) -> [BridgeFrame] { written.filter { $0.type == t } }

    var linkClosed: BridgeLinkCloseReason? {
        events.lazy.compactMap { if case .linkClosed(let r) = $0 { return r } else { return nil } }.first
    }

    var warnings: [String] { events.compactMap { if case .warning(let w) = $0 { return w } else { return nil } } }

    /// Last request id the host used for a frame of type `t`.
    func lastID(_ t: BridgeMessageType) -> UInt16? { written(t).last?.id }
}
