// SPDX-License-Identifier: GPL-3.0-or-later
//
// Session encryption (BRIDGE_PROTOCOL.md §4.6; optional in the protocol, mandatory for this Host): ChaCha20-Poly1305
// over every frame after AUTH (Host → Bridge) and after AUTH_OK (Bridge → Host), keyed from the PSK the handshake just
// proved:
//
//     salt    = client_nonce || server_nonce                                        32 bytes
//     fl      = HELLO.flags || HELLO_ACK.flags                                      2 bytes, as on the wire
//     key_h2b = HKDF-SHA256(ikm = PSK, salt, info = "EBRG1 enc h2b" || fl, L = 32)  Host → Bridge
//     key_b2h = HKDF-SHA256(ikm = PSK, salt, info = "EBRG1 enc b2h" || fl, L = 32)  Bridge → Host
//
//     wire frame = H' || C || T     H' = the plaintext header with length = n + 16 (it is the AAD, in clear)
//     nonce      = 00 00 00 00 || counter (64-bit big endian), per direction from 0, +1 per frame, not transmitted
//
// The wire length limit stays 4096, so a plaintext payload is at most 4080 bytes. A wire length < 16 or a tag that
// does not verify is fatal (DECRYPT_FAILED); there is no resynchronisation.
//
// The engine side is `BridgeClientEngine` (the request in every HELLO, the refusal of a bridge that does not select
// encryption, sealing at hand-out in `nextWrite`, opening before dispatch). Secrets: keys and the PSK are never logged
// or printed (`BridgeSessionKeys` redacts itself); local copies are overwritten when done and the ciphers are wiped when
// the connection ends (best effort).
import Foundation

public enum BridgeSessionEncryption {
    /// Poly1305 tag bytes appended to every sealed payload.
    public static let tagLength = 16
    /// The plaintext payload limit of a session: MAX_PAYLOAD (4096, the wire limit) − 16.
    public static let maxPlaintextPayload = BridgeProtocol.maxPayload - tagLength
    public static let keyLength = 32
    public static let nonceLength = 12
    /// HKDF info labels (13 ASCII bytes each, no terminator).
    public static let labelHostToBridge: [UInt8] = Array("EBRG1 enc h2b".utf8)
    public static let labelBridgeToHost: [UInt8] = Array("EBRG1 enc b2h".utf8)
    /// For the UI / logs.
    public static let algorithmName = "ChaCha20-Poly1305"

    /// client_nonce || server_nonce (32 bytes).
    public static func salt(clientNonce: [UInt8], serverNonce: [UInt8]) -> [UInt8] { clientNonce + serverNonce }

    /// label || HELLO.flags || HELLO_ACK.flags (15 bytes), the flags bytes exactly as on the wire.
    public static func info(label: [UInt8], helloFlags: UInt8, helloAckFlags: UInt8) -> [UInt8] {
        label + [helloFlags, helloAckFlags]
    }

    /// HKDF-Extract(salt, IKM = PSK bytes): shared by both directions (a debugging intermediate of the vectors).
    public static func pseudoRandomKey(psk: [UInt8], clientNonce: [UInt8], serverNonce: [UInt8]) -> [UInt8] {
        HKDFSHA256.extract(salt: salt(clientNonce: clientNonce, serverNonce: serverNonce), inputKeyMaterial: psk)
    }

    /// Both session keys. `psk`: the PSK's UTF-8 bytes, i.e. the HMAC key of §4.3 (on a pairing connection the PSK
    /// that pairing derived).
    public static func deriveKeys(psk: [UInt8], clientNonce: [UInt8], serverNonce: [UInt8], helloFlags: UInt8,
                                  helloAckFlags: UInt8) -> BridgeSessionKeys {
        var prk = pseudoRandomKey(psk: psk, clientNonce: clientNonce, serverNonce: serverNonce)
        defer { for i in prk.indices { prk[i] = 0 } }
        let h2b = HKDFSHA256.expand(pseudoRandomKey: prk,
                                    info: info(label: labelHostToBridge, helloFlags: helloFlags, helloAckFlags: helloAckFlags),
                                    length: keyLength)
        let b2h = HKDFSHA256.expand(pseudoRandomKey: prk,
                                    info: info(label: labelBridgeToHost, helloFlags: helloFlags, helloAckFlags: helloAckFlags),
                                    length: keyLength)
        return BridgeSessionKeys(hostToBridge: h2b, bridgeToHost: b2h)
    }

    /// 00 00 00 00 || counter (big endian).
    public static func nonce(counter: UInt64) -> [UInt8] {
        [0, 0, 0, 0] + (0..<8).map { UInt8(truncatingIfNeeded: counter >> (8 * UInt64(7 - $0))) }
    }

    /// The 8-byte frame header with `length` (on the wire: the AAD, with length = plaintext length + 16).
    public static func header(type: BridgeMessageType, flags: UInt8, id: UInt16, length: Int) -> [UInt8] {
        var out = Data(capacity: BridgeProtocol.headerSize)
        BridgeFrame.appendHeader(to: &out, type: type, flags: flags, id: id, length: UInt16(length))
        return [UInt8](out)
    }
}

/// The two directions' keys. Never printed.
public struct BridgeSessionKeys: Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var hostToBridge: [UInt8]
    public var bridgeToHost: [UInt8]

    public init(hostToBridge: [UInt8], bridgeToHost: [UInt8]) {
        self.hostToBridge = hostToBridge
        self.bridgeToHost = bridgeToHost
    }

    public mutating func wipe() {
        for i in hostToBridge.indices { hostToBridge[i] = 0 }
        for i in bridgeToHost.indices { bridgeToHost[i] = 0 }
    }

    public var description: String { "BridgeSessionKeys(<redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["keys": "<redacted>"]) }
}

/// Why a received frame was rejected (`DECRYPT_FAILED`).
public enum BridgeDecryptError: Error, Equatable, Sendable, CustomStringConvertible {
    /// Wire length below the 16-byte tag.
    case tooShort(wireLength: Int)
    /// The tag does not verify: tampered / injected / replayed / reordered frame, or different keys.
    case authenticationFailed
    /// The 64-bit counter is exhausted (cannot happen in practice).
    case counterExhausted

    public var description: String {
        switch self {
        case .tooShort(let n): return "frame of \(n) bytes is shorter than the 16-byte tag"
        case .authenticationFailed: return "frame does not verify"
        case .counterExhausted: return "frame counter exhausted"
        }
    }
}

/// One direction of an encrypted session: its key and frame counter (§4.6). The counter advances only for a frame
/// that was sealed / opened successfully; a failed open leaves it unchanged (the connection then ends anyway).
/// Not thread-safe; owned by the engine (or the test bridge).
public final class BridgeFrameCipher: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The counter the next frame uses.
    public private(set) var counter: UInt64 = 0
    private var key: [UInt8]
    private let aead: BridgeAEAD

    public init(key: [UInt8], aead: BridgeAEAD = ChaCha20Poly1305()) {
        self.key = key
        self.aead = aead
    }

    deinit { wipe() }

    public var description: String { "BridgeFrameCipher(counter: \(counter), key: <redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["counter": counter, "key": "<redacted>"]) }

    /// Overwrites the key; every later seal / open fails.
    public func wipe() {
        for i in key.indices { key[i] = 0 }
        key = []
    }

    public var isWiped: Bool { key.isEmpty }

    /// Appends H' || C || T for `frame` (payload ≤ 4080) sealed with the current counter, then advances the counter.
    /// Returns false and appends nothing (counter unchanged) when it cannot seal: payload too large, wiped key,
    /// counter exhausted, or the AEAD failed.
    @discardableResult
    public func seal(_ frame: BridgeFrame, appendingTo out: inout Data) -> Bool {
        let n = frame.payload.count
        guard n <= BridgeSessionEncryption.maxPlaintextPayload, key.count == BridgeSessionEncryption.keyLength,
              counter < UInt64.max else { return false }
        let aad = BridgeSessionEncryption.header(type: frame.type, flags: frame.flags, id: frame.id,
                                                 length: n + BridgeSessionEncryption.tagLength)
        guard let sealed = aead.seal(key: key, nonce: BridgeSessionEncryption.nonce(counter: counter), aad: aad,
                                     plaintext: [UInt8](frame.payload)),
              sealed.ciphertext.count == n, sealed.tag.count == BridgeSessionEncryption.tagLength else { return false }
        out.append(contentsOf: aad)
        out.append(contentsOf: sealed.ciphertext)
        out.append(contentsOf: sealed.tag)
        counter += 1
        return true
    }

    /// `seal` into a new buffer (nil when it cannot seal).
    public func seal(_ frame: BridgeFrame) -> Data? {
        var out = Data()
        return seal(frame, appendingTo: &out) ? out : nil
    }

    /// Opens a frame as the §2 parser delivered it (header fields + wire payload C || T): checks the wire length
    /// (≥ 16), verifies the tag with the expected counter, and returns the plaintext frame (length = wire − 16).
    /// The counter advances only on success. The returned frame's payload is never the unverified bytes.
    public func open(_ wire: BridgeFrame) -> Result<BridgeFrame, BridgeDecryptError> {
        let n = wire.payload.count
        guard n >= BridgeSessionEncryption.tagLength else { return .failure(.tooShort(wireLength: n)) }
        guard counter < UInt64.max else { return .failure(.counterExhausted) }
        guard key.count == BridgeSessionEncryption.keyLength else { return .failure(.authenticationFailed) }
        let aad = BridgeSessionEncryption.header(type: wire.type, flags: wire.flags, id: wire.id, length: n)
        let bytes = [UInt8](wire.payload)
        let split = n - BridgeSessionEncryption.tagLength
        guard let plain = aead.open(key: key, nonce: BridgeSessionEncryption.nonce(counter: counter), aad: aad,
                                    ciphertext: Array(bytes[..<split]), tag: Array(bytes[split...])),
              plain.count == split else { return .failure(.authenticationFailed) }
        counter += 1
        return .success(BridgeFrame(type: wire.type, id: wire.id, payload: Data(plain), flags: wire.flags))
    }
}
