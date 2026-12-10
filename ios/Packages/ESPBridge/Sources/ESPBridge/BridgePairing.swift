// SPDX-License-Identifier: GPL-3.0-or-later
//
// Pairing (BRIDGE_PROTOCOL.md §4.5, optional): instead of a typed PSK, Host and Bridge run one X25519 key exchange
// inside the handshake while the Bridge's pairing window is open and both derive a new PSK:
//
//     shared = X25519(own private key, peer public key)               32 bytes; all zero → abort
//     okm    = HKDF-SHA256(IKM  = shared,
//                          salt = client_nonce || server_nonce,       this handshake's nonces, 32 bytes
//                          info = "EBRG1 pair" || host_pub || bridge_pub,  10 + 32 + 32 bytes
//                          L    = 32)
//     PSK    = lower-case hex text of okm                              64 ASCII characters
//
// The PSK is an ordinary token string (§4.3: its UTF-8 bytes are the HMAC key); the AUTH / AUTH_OK of the same
// connection use it with the same nonces. The engine side is `BridgeClientEngine.transportConnected(now:pairing:)`.
//
// Secrets: the private key, the shared secret, the okm and the PSK are never logged or printed (`BridgePairedKey`
// redacts itself); local copies are overwritten after use (best effort).
import Foundation
import AppLocalization

// MARK: - HKDF (RFC 5869)

/// HKDF with HMAC-SHA256 (RFC 5869), on top of the package's pure-Swift HMAC.
public enum HKDFSHA256 {
    public static let hashLength = SHA256Digest.digestSize
    /// RFC 5869 §2.3: L ≤ 255 · HashLen.
    public static let maximumOutputLength = 255 * SHA256Digest.digestSize

    /// PRK = HMAC-Hash(salt, IKM). An empty salt is HashLen zero bytes (RFC 5869 §2.2), which HMAC's zero padding of
    /// the key already gives.
    public static func extract(salt: [UInt8], inputKeyMaterial ikm: [UInt8]) -> [UInt8] {
        HMACSHA256.authenticationCode(key: salt.isEmpty ? [UInt8](repeating: 0, count: hashLength) : salt, message: ikm)
    }

    /// OKM = T(1) || T(2) || … truncated to `length` (≤ `maximumOutputLength`).
    public static func expand(pseudoRandomKey prk: [UInt8], info: [UInt8], length: Int) -> [UInt8] {
        precondition(length >= 0 && length <= maximumOutputLength, "HKDF output length \(length) out of range")
        var okm: [UInt8] = []
        okm.reserveCapacity(length)
        var previous: [UInt8] = []
        var counter: UInt8 = 1
        while okm.count < length {
            previous = HMACSHA256.authenticationCode(key: prk, message: previous + info + [counter])
            okm.append(contentsOf: previous.prefix(length - okm.count))
            counter &+= 1
        }
        for i in previous.indices { previous[i] = 0 }
        return okm
    }

    public static func deriveKey(inputKeyMaterial ikm: [UInt8], salt: [UInt8], info: [UInt8], length: Int) -> [UInt8] {
        var prk = extract(salt: salt, inputKeyMaterial: ikm)
        defer { for i in prk.indices { prk[i] = 0 } }
        return expand(pseudoRandomKey: prk, info: info, length: length)
    }
}

// MARK: - §4.5 derivation

public enum BridgePairing {
    /// PAIR_REQUEST / PAIR_RESPONSE payload: an X25519 public key (RFC 7748 encoding).
    public static let publicKeyLength = X25519.keyLength
    /// HKDF info label, ASCII without terminator.
    public static let label: [UInt8] = Array("EBRG1 pair".utf8)
    /// okm length; the PSK is twice as many hex characters.
    public static let keyLength = 32

    /// client_nonce || server_nonce.
    public static func salt(clientNonce: [UInt8], serverNonce: [UInt8]) -> [UInt8] { clientNonce + serverNonce }

    /// "EBRG1 pair" || host_pub || bridge_pub.
    public static func info(hostPublicKey: [UInt8], bridgePublicKey: [UInt8]) -> [UInt8] {
        label + hostPublicKey + bridgePublicKey
    }

    /// The new PSK: lower-case hex of okm (64 ASCII characters).
    public static func derivePSK(sharedSecret: [UInt8], clientNonce: [UInt8], serverNonce: [UInt8],
                                 hostPublicKey: [UInt8], bridgePublicKey: [UInt8]) -> String {
        var okm = HKDFSHA256.deriveKey(inputKeyMaterial: sharedSecret,
                                       salt: salt(clientNonce: clientNonce, serverNonce: serverNonce),
                                       info: info(hostPublicKey: hostPublicKey, bridgePublicKey: bridgePublicKey),
                                       length: keyLength)
        defer { for i in okm.indices { okm[i] = 0 } }
        return lowercaseHex(okm)
    }

    /// Hex without a lookup table indexed by secret nibbles (branch-free arithmetic per nibble).
    public static func lowercaseHex(_ bytes: [UInt8]) -> String {
        var scalars: [UInt8] = []
        scalars.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            for nibble in [Int(byte >> 4), Int(byte & 0x0F)] {
                // '0' + n, plus 0x27 ('a' - '0' - 10) when n > 9: (9 - n) >> 8 is -1 exactly then.
                scalars.append(UInt8(truncatingIfNeeded: nibble &+ 0x30 &+ (((9 &- nibble) >> 8) & 0x27)))
            }
        }
        let text = String(decoding: scalars, as: UTF8.self)
        for i in scalars.indices { scalars[i] = 0 }
        return text
    }

    /// Whether every byte is zero, in time independent of the contents (§4.5: an all-zero shared secret aborts).
    public static func isAllZero(_ bytes: [UInt8]) -> Bool {
        var acc: UInt8 = 0
        for b in bytes { acc |= b }
        return acc == 0
    }
}

// MARK: - Key agreement

/// The X25519 key agreement the engine uses for one pairing. One instance per pairing attempt: the engine asks for a
/// fresh ephemeral key pair after HELLO_ACK, computes the shared secret with the Bridge's public key from
/// PAIR_RESPONSE, then discards the private key. Implementations must never log key material.
public protocol BridgeKeyAgreement: AnyObject {
    /// Creates a new ephemeral key pair (replacing any previous one) and returns the 32-byte public key.
    func makeEphemeralPublicKey() throws -> [UInt8]
    /// X25519(own private key, `peerPublicKey`), 32 bytes. May return all zero for a low-order peer key (the engine
    /// checks) or throw.
    func sharedSecret(with peerPublicKey: [UInt8]) throws -> [UInt8]
    /// Forgets the private key (called once the shared secret is computed, and when the attempt ends).
    func discardPrivateKey()
}

public enum BridgeKeyAgreementError: Error, Equatable, Sendable, CustomStringConvertible {
    case noKeyPair
    case invalidPeerKeyLength(Int)
    case randomSourceFailed

    public var description: String {
        switch self {
        case .noKeyPair: return "no ephemeral key pair"
        case .invalidPeerKeyLength(let n): return "peer public key is \(n) bytes, expected 32"
        case .randomSourceFailed: return "the random number source failed"
        }
    }
}

/// Pure-Swift `BridgeKeyAgreement` (`X25519`), usable everywhere; the default of the package. The private key is
/// 32 bytes from `randomBytes` (default: the system's cryptographically secure generator), or a fixed key for tests.
public final class X25519KeyAgreement: BridgeKeyAgreement {
    public typealias RandomSource = (_ count: Int) -> [UInt8]

    private let randomBytes: RandomSource
    private var fixedPrivateKey: [UInt8]?
    private var privateKey: [UInt8]?

    public init(randomBytes: @escaping RandomSource = BridgeClientEngine.systemRandomBytes) {
        self.randomBytes = randomBytes
    }

    /// Tests only (`@testable import`): `makeEphemeralPublicKey` uses this private key (e.g. the RFC 7748 §6.1 test keys).
    init(fixedPrivateKey: [UInt8]) {
        randomBytes = { _ in [] }
        self.fixedPrivateKey = fixedPrivateKey
    }

    deinit {
        discardPrivateKey()
        if fixedPrivateKey != nil { Field.wipe(&fixedPrivateKey!) }
    }

    public func makeEphemeralPublicKey() throws -> [UInt8] {
        discardPrivateKey()
        var key = fixedPrivateKey ?? randomBytes(X25519.keyLength)
        guard key.count == X25519.keyLength else {
            Field.wipe(&key)
            throw BridgeKeyAgreementError.randomSourceFailed
        }
        privateKey = key
        let publicKey = try X25519.publicKey(privateKey: key)
        Field.wipe(&key)
        return publicKey
    }

    public func sharedSecret(with peerPublicKey: [UInt8]) throws -> [UInt8] {
        guard let key = privateKey else { throw BridgeKeyAgreementError.noKeyPair }
        guard peerPublicKey.count == X25519.keyLength else {
            throw BridgeKeyAgreementError.invalidPeerKeyLength(peerPublicKey.count)
        }
        return try X25519.scalarMultiply(scalar: key, point: peerPublicKey)
    }

    public func discardPrivateKey() {
        if privateKey != nil { Field.wipe(&privateKey!) }
        privateKey = nil
    }
}

// MARK: - Engine-facing value types

/// The PSK established by a pairing (64 lower-case hex characters), handed to the app to store. Never printed:
/// `description`, `debugDescription` and the mirror show its length only.
public struct BridgePairedKey: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    public let psk: String

    public init(psk: String) { self.psk = psk }

    public var description: String { "PSK(<redacted>, \(psk.utf8.count) characters)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["psk": "<redacted>"]) }
}

/// Where a pairing connection is (`BridgeClientEngine.pairingStage`).
public enum BridgePairingStage: Equatable, Sendable, CustomStringConvertible {
    /// HELLO sent, waiting for HELLO_ACK (its flags decide whether pairing is possible).
    case awaitingHelloAck
    /// PAIR_REQUEST sent, waiting for PAIR_RESPONSE (the Bridge may need about 1 s, §4.5).
    case exchangingKeys
    /// The new PSK is derived, AUTH sent with it, waiting for AUTH_OK.
    case verifying
    /// mac_bridge verified with the new PSK: the Bridge holds it too (`.paired` has been emitted).
    case paired

    public var description: String {
        switch self {
        case .awaitingHelloAck: return "waiting for HELLO_ACK"
        case .exchangingKeys: return "exchanging keys"
        case .verifying: return "verifying"
        case .paired: return "paired"
        }
    }
}

/// Why a pairing connection ended before the new PSK was verified. Nothing has been stored on the Host in any of
/// these cases, and none is retried automatically (`BridgeLinkCloseReason.pairingFailed` is not retryable). A bridge
/// without authentication or without encryption ends a pairing connection as `.bridgeUnsupported`, like any other.
public enum BridgePairingFailure: Equatable, Sendable, CustomStringConvertible {
    /// HELLO_ACK has PAIRING_SUPPORTED = 0 (no PAIR_REQUEST sent), or the Bridge answered PAIR_REQUEST with
    /// ERROR(UNEXPECTED_MESSAGE) (firmware without pairing, §4.5).
    case notSupported
    /// PAIRING_SUPPORTED = 1 but PAIRING_OPEN = 0 (no PAIR_REQUEST sent).
    case windowClosed
    /// ERROR(PAIRING_NOT_ALLOWED): the window closed meanwhile, or another pairing is in progress (§4.5, §10).
    case notAllowed
    /// The Bridge's public key gives an all-zero shared secret, or the key agreement rejected it.
    case invalidBridgeKey
    /// PAIR_RESPONSE shorter than 32 bytes.
    case malformedResponse
    /// AUTH with the new PSK was rejected (ERROR(AUTH_FAILED)) or AUTH_OK's mac_bridge did not verify.
    case notCompleted
    /// No ephemeral key pair could be created.
    case keyGenerationFailed(String)
    /// The connection ended for another reason before the new PSK was verified (transport loss, timeout, …).
    case interrupted(String)

    /// What happened and what to do, in English (the log). Screens show `userText.current`.
    public var description: String { userText.english }

    /// For the user: what happened and what to do, in both languages. The technical detail of `keyGenerationFailed` /
    /// `interrupted` stays as it is (English) inside the Chinese sentence.
    public var userText: LocalizedText {
        switch self {
        case .notSupported:
            return LocalizedText("The bridge firmware does not support pairing. Update the ESP32 firmware.",
                                 "桥接器固件不支持配对。请更新 ESP32 固件。")
        case .windowClosed:
            return LocalizedText("The bridge's pairing window is closed — press the button on the bridge, then try again.",
                                 "桥接器的配对窗口已关闭。请按一下桥接器上的按钮，然后重试。")
        case .notAllowed:
            return LocalizedText("The bridge refused pairing: its pairing window closed, or another device is pairing with "
                                    + "it right now — press the button on the bridge, then try again.",
                                 "桥接器拒绝了配对：它的配对窗口已关闭，或另一台设备正在与它配对。请按一下桥接器上的按钮，然后重试。")
        case .invalidBridgeKey:
            return LocalizedText("The bridge sent an invalid key, so pairing was stopped. Try again; if it keeps happening, "
                                    + "something else may be answering as the bridge.",
                                 "桥接器发送了无效的密钥，配对已停止。请重试；如果反复出现，可能有其他设备在冒充桥接器。")
        case .malformedResponse:
            return LocalizedText("The bridge's pairing answer was malformed. Try again.", "桥接器的配对应答格式有误。请重试。")
        case .notCompleted:
            return LocalizedText("Pairing did not complete, try again. Nothing was stored.", "配对未完成，请重试。未存储任何内容。")
        case .keyGenerationFailed(let why):
            return LocalizedText("Could not create a key for pairing (\(why)).", "无法创建用于配对的密钥（\(why)）。")
        case .interrupted(let why):
            return LocalizedText("Pairing was interrupted (\(why)). Nothing was stored — try again.",
                                 "配对中断（\(why)）。未存储任何内容，请重试。")
        }
    }
}
