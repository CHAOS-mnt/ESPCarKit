// SPDX-License-Identifier: GPL-3.0-or-later
//
// Pairing (BRIDGE_PROTOCOL.md §4.5): X25519 (RFC 7748 §5.2 / §6.1, low-order points), HKDF (RFC 5869 A.1–A.3), the
// spec's KDF vector (vectors.json "pairing", §11.17), the pairing frames (§11.15–§11.18), and the engine against the
// pairing-capable FakeBridge / hand-written frames: happy path, every failure case, the host rules of §4.5 (pair only
// when asked; keep the stored key until mac_bridge verified; wait for PAIR_RESPONSE before AUTH; a lost AUTH_OK).
import Foundation
import XCTest
@testable import ESPBridge

private enum RFC7748 {
    static let alicePrivate = hexBytes("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
    static let alicePublic = hexBytes("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a")
    static let bobPrivate = hexBytes("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb")
    static let bobPublic = hexBytes("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f")
    static let shared = "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742"
}

/// §11.17, typed in independently of vectors.json.
private let specPSK = "398a07fae2bdd3f80a533c86dd3e5695d65e9344d148be9998f745bd43eb4410"

final class X25519Tests: XCTestCase {
    func testRFC7748Section5_2Vectors() throws {
        let cases = [
            ("a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4",
             "e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c",
             "c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552"),
            ("4b66e9d4d1b4673c5ad22691957d6af5c11b6421e0ea01d42ca4169e7918ba0d",
             "e5210f12786811d3f4b7959d0538ae2c31dbe7106fc03c3efc4cd549c715a493",
             "95cbde9476e8907d7aade45cb4b873f88b595a68799fa152e6f8f7647aac7957"),
        ]
        for (k, u, out) in cases {
            XCTAssertEqual(try X25519.scalarMultiply(scalar: hexBytes(k), point: hexBytes(u)).hex, out)
        }
    }

    /// RFC 7748 §5.2 iterated: k = u = 9; k, u = X25519(k, u), k. 1 and 1000 iterations (the 1,000,000 one is skipped).
    func testRFC7748Section5_2Iterated() throws {
        var k = X25519.basePoint, u = X25519.basePoint
        func step() throws { (k, u) = (try X25519.scalarMultiply(scalar: k, point: u), k) }
        try step()
        XCTAssertEqual(k.hex, "422c8e7a6227d7bca1350b3e2bb7279f7897b87bb6854b783c60e80311ae3079")
        for _ in 1..<1000 { try step() }
        XCTAssertEqual(k.hex, "684cf59ba83309552800ef566f2f4d3c1c3887c49360e3875f2eb94d99532c51")
    }

    func testRFC7748Section6_1AliceAndBob() throws {
        XCTAssertEqual(try X25519.publicKey(privateKey: RFC7748.alicePrivate), RFC7748.alicePublic)
        XCTAssertEqual(try X25519.publicKey(privateKey: RFC7748.bobPrivate), RFC7748.bobPublic)
        XCTAssertEqual(try X25519.scalarMultiply(scalar: RFC7748.alicePrivate, point: RFC7748.bobPublic).hex, RFC7748.shared)
        XCTAssertEqual(try X25519.scalarMultiply(scalar: RFC7748.bobPrivate, point: RFC7748.alicePublic).hex, RFC7748.shared)
    }

    func testClampingTopBitMaskingAndLengths() throws {
        let clamped = X25519.clamp([UInt8](repeating: 0xFF, count: 32))
        XCTAssertEqual(clamped.first, 0xF8)
        XCTAssertEqual(clamped.last, 0x7F)
        XCTAssertEqual(X25519.clamp([UInt8](repeating: 0, count: 32)).last, 0x40)
        // The top bit of u is ignored (RFC 7748 §5).
        var masked = RFC7748.bobPublic
        masked[31] |= 0x80
        XCTAssertEqual(try X25519.scalarMultiply(scalar: RFC7748.alicePrivate, point: masked).hex, RFC7748.shared)
        // Scalar bits cleared by clamping do not matter.
        var unclamped = RFC7748.alicePrivate
        unclamped[0] |= 0x07
        unclamped[31] |= 0x80
        XCTAssertEqual(try X25519.scalarMultiply(scalar: unclamped, point: RFC7748.bobPublic).hex, RFC7748.shared)
        for bad in [[UInt8](), [UInt8](repeating: 0, count: 31), [UInt8](repeating: 0, count: 33)] {
            XCTAssertThrowsError(try X25519.scalarMultiply(scalar: bad, point: X25519.basePoint))
            XCTAssertThrowsError(try X25519.scalarMultiply(scalar: RFC7748.alicePrivate, point: bad))
        }
    }

    /// vectors.json `zero_shared_public_keys` (low-order points, incl. the non-canonical p and p + 1): all zero with
    /// any private key.
    func testLowOrderPointsGiveAllZero() throws {
        let p = try XCTUnwrap(TestVectors.load()["pairing"])
        let keys = try XCTUnwrap(p["zero_shared_public_keys"]?.array).compactMap(\.bytes)
        XCTAssertEqual(keys.count, 7)
        for u in keys {
            for k in [RFC7748.alicePrivate, RFC7748.bobPrivate, BridgeClientEngine.systemRandomBytes(32)] {
                XCTAssertTrue(BridgePairing.isAllZero(try X25519.scalarMultiply(scalar: k, point: u)), u.hex)
            }
        }
    }

    func testKeyAgreementMakesFreshKeysAndDiscards() throws {
        let a = X25519KeyAgreement()
        let first = try a.makeEphemeralPublicKey()
        let second = try a.makeEphemeralPublicKey()
        XCTAssertNotEqual(first, second, "a fresh key pair per call")
        let b = X25519KeyAgreement()
        let bPublic = try b.makeEphemeralPublicKey()
        XCTAssertEqual(try a.sharedSecret(with: bPublic), try b.sharedSecret(with: second))
        XCTAssertThrowsError(try a.sharedSecret(with: [1, 2, 3]))
        a.discardPrivateKey()
        XCTAssertThrowsError(try a.sharedSecret(with: bPublic)) {
            XCTAssertEqual($0 as? BridgeKeyAgreementError, .noKeyPair)
        }
        let broken = X25519KeyAgreement(randomBytes: { _ in [1, 2] })
        XCTAssertThrowsError(try broken.makeEphemeralPublicKey())
    }
}

final class HKDFTests: XCTestCase {
    func testRFC5869Case1() {
        let ikm = [UInt8](repeating: 0x0B, count: 22), salt = Array(UInt8(0x00)...UInt8(0x0C)), info = Array(UInt8(0xF0)...UInt8(0xF9))
        XCTAssertEqual(HKDFSHA256.extract(salt: salt, inputKeyMaterial: ikm).hex,
                       "077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5")
        XCTAssertEqual(HKDFSHA256.deriveKey(inputKeyMaterial: ikm, salt: salt, info: info, length: 42).hex,
                       "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")
    }

    func testRFC5869Case2() {
        let ikm = Array(UInt8(0x00)...UInt8(0x4F)), salt = Array(UInt8(0x60)...UInt8(0xAF)), info = Array(UInt8(0xB0)...UInt8(0xFF))
        XCTAssertEqual(HKDFSHA256.extract(salt: salt, inputKeyMaterial: ikm).hex,
                       "06a6b88c5853361a06104c9ceb35b45cef760014904671014a193f40c15fc244")
        XCTAssertEqual(HKDFSHA256.deriveKey(inputKeyMaterial: ikm, salt: salt, info: info, length: 82).hex,
                       "b11e398dc80327a1c8e7f78c596a49344f012eda2d4efad8a050cc4c19afa97c"
                       + "59045a99cac7827271cb41c65e590e09da3275600c2f09b8367793a9aca3db71"
                       + "cc30c58179ec3e87c14c01d5c1f3434f1d87")
    }

    func testRFC5869Case3EmptySaltAndInfo() {
        let ikm = [UInt8](repeating: 0x0B, count: 22)
        XCTAssertEqual(HKDFSHA256.extract(salt: [], inputKeyMaterial: ikm).hex,
                       "19ef24a32c717b167f33a91d6f648bdf96596776afdb6377ac434c1c293ccb04")
        XCTAssertEqual(HKDFSHA256.deriveKey(inputKeyMaterial: ikm, salt: [], info: [], length: 42).hex,
                       "8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8")
    }

    func testOutputLengths() {
        XCTAssertEqual(HKDFSHA256.expand(pseudoRandomKey: [UInt8](repeating: 0, count: 32), info: [], length: 0), [])
        XCTAssertEqual(HKDFSHA256.expand(pseudoRandomKey: [UInt8](repeating: 0, count: 32), info: [],
                                         length: HKDFSHA256.maximumOutputLength).count, 255 * 32)
    }
}

final class PairingKDFTests: XCTestCase {
    /// vectors.json "pairing" (one complete §4.5 derivation), recomputed with the package's X25519 / HKDF / MACs.
    func testKDFVector() throws {
        let p = try XCTUnwrap(TestVectors.load()["pairing"])
        func b(_ k: String) throws -> [UInt8] { try XCTUnwrap(p[k]?.bytes, k) }
        let hostPrivate = try b("host_private_key"), bridgePrivate = try b("bridge_private_key")
        let hostPublic = try b("host_public_key"), bridgePublic = try b("bridge_public_key")
        let cn = try b("client_nonce"), sn = try b("server_nonce")
        XCTAssertEqual(cn, Fixed.clientNonce)
        XCTAssertEqual(sn, Fixed.serverNonce)
        XCTAssertEqual(try X25519.publicKey(privateKey: hostPrivate), hostPublic)
        XCTAssertEqual(try X25519.publicKey(privateKey: bridgePrivate), bridgePublic)
        let shared = try X25519.scalarMultiply(scalar: hostPrivate, point: bridgePublic)
        XCTAssertEqual(shared, try b("shared_secret"))
        XCTAssertEqual(try X25519.scalarMultiply(scalar: bridgePrivate, point: hostPublic), shared)
        XCTAssertEqual(Array(try XCTUnwrap(p["label_pair"]?.string).utf8), BridgePairing.label)
        XCTAssertEqual(BridgePairing.salt(clientNonce: cn, serverNonce: sn), try b("hkdf_salt"))
        let info = BridgePairing.info(hostPublicKey: hostPublic, bridgePublicKey: bridgePublic)
        XCTAssertEqual(info, try b("hkdf_info"))
        XCTAssertEqual(info.count, 10 + 32 + 32)
        XCTAssertEqual(HKDFSHA256.extract(salt: try b("hkdf_salt"), inputKeyMaterial: shared), try b("hkdf_prk"))
        XCTAssertEqual(HKDFSHA256.deriveKey(inputKeyMaterial: shared, salt: try b("hkdf_salt"), info: info, length: 32),
                       try b("okm"))
        let psk = BridgePairing.derivePSK(sharedSecret: shared, clientNonce: cn, serverNonce: sn,
                                          hostPublicKey: hostPublic, bridgePublicKey: bridgePublic)
        XCTAssertEqual(psk, p["psk"]?.string)
        XCTAssertEqual(psk.utf8.count, 64)
        XCTAssertEqual(BridgeAuth.pskBytes(psk), try b("psk_hex"))
        let macHost = BridgeAuth.macHost(psk: BridgeAuth.pskBytes(psk), clientNonce: cn, serverNonce: sn)
        let macBridge = BridgeAuth.macBridge(psk: BridgeAuth.pskBytes(psk), clientNonce: cn, serverNonce: sn)
        XCTAssertEqual(macHost, try b("mac_host"))
        XCTAssertEqual(macBridge, try b("mac_bridge"))
        XCTAssertEqual(BridgeMessage.pairRequest(PairPublicKeyBody(publicKey: hostPublic)).frame().encoded().hex,
                       p["pair_request_frame"]?.string)
        XCTAssertEqual(BridgeMessage.pairResponse(PairPublicKeyBody(publicKey: bridgePublic)).frame().encoded().hex,
                       p["pair_response_frame"]?.string)
        XCTAssertEqual(BridgeMessage.auth(AuthMACBody(mac: macHost)).frame().encoded().hex, p["auth_frame"]?.string)
        XCTAssertEqual(BridgeMessage.authOk(AuthMACBody(mac: macBridge)).frame().encoded().hex, p["auth_ok_frame"]?.string)
    }

    /// §11.17 as printed in the spec.
    func testSpecSection11_17() throws {
        let shared = try X25519.scalarMultiply(scalar: RFC7748.alicePrivate, point: RFC7748.bobPublic)
        XCTAssertEqual(HKDFSHA256.extract(salt: Fixed.clientNonce + Fixed.serverNonce, inputKeyMaterial: shared).hex,
                       "66a5c287ef63a912de4c1d0efb5a4d8d1f443cb1164dfbbaacfe1610db8f25cb")
        let psk = BridgePairing.derivePSK(sharedSecret: shared, clientNonce: Fixed.clientNonce, serverNonce: Fixed.serverNonce,
                                          hostPublicKey: RFC7748.alicePublic, bridgePublicKey: RFC7748.bobPublic)
        XCTAssertEqual(psk, specPSK)
        XCTAssertEqual(BridgeAuth.macHost(psk: BridgeAuth.pskBytes(psk), clientNonce: Fixed.clientNonce,
                                          serverNonce: Fixed.serverNonce).hex,
                       "7cf5eac62a005e189f4681cd4f1c7f13c5464c9f63bca6617a6e212be52c165c")
        XCTAssertEqual(BridgeAuth.macBridge(psk: BridgeAuth.pskBytes(psk), clientNonce: Fixed.clientNonce,
                                            serverNonce: Fixed.serverNonce).hex,
                       "3609a7ce5f067b2e56690dcfeee9314af17a254a62c2e30baded709020ec840e")
    }

    func testHexAndZeroHelpers() {
        XCTAssertEqual(BridgePairing.lowercaseHex(Array(0...255)), (0...255).map { String(format: "%02x", $0) }.joined())
        XCTAssertTrue(BridgePairing.isAllZero([UInt8](repeating: 0, count: 32)))
        XCTAssertFalse(BridgePairing.isAllZero([UInt8](repeating: 0, count: 31) + [1]))
    }

    func testPairedKeyNeverPrintsThePSK() {
        let key = BridgePairedKey(psk: specPSK)
        var dumped = ""
        dump(key, to: &dumped)
        for text in [key.description, key.debugDescription, "\(key)", String(reflecting: key), dumped,
                     "\(BridgeEngineEvent.paired(key))"] {
            XCTAssertFalse(text.contains(specPSK), text)
            XCTAssertFalse(text.contains("398a07"), text)
        }
        XCTAssertTrue(key.description.contains("64"))
    }
}

final class PairingVectorTests: XCTestCase {
    private func frames() throws -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        for v in try XCTUnwrap(TestVectors.load()["frames"]?.array) { if let n = v["name"]?.string { out[n] = v } }
        return out
    }

    private func decode(_ v: JSONValue?) throws -> BridgeMessage {
        var d = BridgeFrameDecoder()
        let out = d.feed(Data(try XCTUnwrap(v?["frame"]?.bytes)))
        return try BridgeMessage(frame: try XCTUnwrap(out.frames.first))
    }

    func testPairingFrameVectors() throws {
        let f = try frames()
        guard case .helloAck(let open) = try decode(f["hello_ack_pairing_open"]) else { return XCTFail() }
        XCTAssertEqual(open.flags, 0x07)
        XCTAssertTrue(open.authRequired && open.pairingSupported && open.pairingOpen)
        guard case .helloAck(let closed) = try decode(f["hello_ack_pairing_closed"]) else { return XCTFail() }
        XCTAssertEqual(closed.flags, 0x03)
        XCTAssertTrue(closed.authRequired && closed.pairingSupported)
        XCTAssertFalse(closed.pairingOpen)
        XCTAssertEqual(try decode(f["pair_request"]), .pairRequest(PairPublicKeyBody(publicKey: RFC7748.alicePublic)))
        XCTAssertEqual(try decode(f["pair_response"]), .pairResponse(PairPublicKeyBody(publicKey: RFC7748.bobPublic)))
        guard case .error(let e) = try decode(f["error_pairing_not_allowed"]) else { return XCTFail() }
        XCTAssertEqual(e.code, .pairingNotAllowed)
        XCTAssertEqual(e.code.name, "PAIRING_NOT_ALLOWED")
        XCTAssertTrue(e.code.isFatal)
        XCTAssertFalse(e.code.isRetryable)
        XCTAssertEqual(e.message, "pairing window closed")
        XCTAssertEqual(f["pair_request"]?["direction"]?.string, "H2B")
        XCTAssertEqual(f["pair_response"]?["direction"]?.string, "B2H")
    }

    /// §4.2: reserved HELLO_ACK flag bits are decoded unchanged and ignored. The vector (0xF7) lacks ENCRYPTED (bit3), so
    /// this Host refuses it before AUTH; with bit3 added a normal connection proceeds with AUTH and the reserved bits
    /// change nothing.
    func testReservedHelloAckFlagsAreIgnored() throws {
        let v = try XCTUnwrap(try frames()["hello_ack_reserved_flags"])
        XCTAssertEqual(v["direction"]?.string, "none")
        guard case .helloAck(let ack) = try decode(v) else { return XCTFail() }
        XCTAssertEqual(ack.flags, 0xF7)
        XCTAssertEqual(BridgeMessage.helloAck(ack).frame().encoded().hex, v["frame"]?.string)
        let refused = ManualLink()
        refused.connect()
        refused.receiveRaw(try XCTUnwrap(v["frame"]?.bytes))
        XCTAssertEqual(refused.linkClosed, .bridgeUnsupported(.noEncryption))
        XCTAssertEqual(refused.written.map(\.type), [.hello])

        var encrypted = ack
        encrypted.flags |= HelloAckMessage.flagEncrypted
        let m = ManualLink()
        m.connect()
        m.receive(.helloAck(encrypted))
        XCTAssertNil(m.linkClosed)
        XCTAssertEqual(m.engine.phase, .awaitingAuthOk)
        XCTAssertEqual(m.written(.auth).count, 1)
        XCTAssertTrue(m.written(.pairRequest).isEmpty)
    }

    /// PAIRING_OPEN is bit2 of HELLO_ACK.flags but bit0 of the BLE characteristic's flags byte (§4.2 vs §14.2).
    func testPairingOpenBitDiffersBetweenHelloAckAndBLE() throws {
        func ack(_ flags: UInt8) -> HelloAckMessage { var a = ManualLink.helloAck(); a.flags = flags; return a }
        XCTAssertFalse(ack(0x01).pairingOpen, "bit0 is AUTH_REQUIRED in HELLO_ACK")
        XCTAssertFalse(ack(0x03).pairingOpen)
        XCTAssertTrue(ack(0x04).pairingOpen)
        XCTAssertFalse(ack(0x04).pairingSupported)
        XCTAssertTrue(ack(0x02).pairingSupported)
        let base: [UInt8] = [0x00, 0x81, 1, 1, 0x24, 0x6F, 0x28, 0xAA, 0xBB, 0xCC]
        XCTAssertEqual(try BridgeBLEAdvertisedInfo(parsing: base + [0x01]).pairingOpen, true, "bit0 in the BLE value")
        XCTAssertEqual(try BridgeBLEAdvertisedInfo(parsing: base + [0x04]).pairingOpen, false, "bit2 means nothing there")
    }

    func testSpecSection11_15To11_18() throws {
        func roundTrip(_ message: BridgeMessage, _ hex: String) throws {
            XCTAssertEqual(message.frame().encoded().hex, hexBytes(hex).hex)
            var d = BridgeFrameDecoder()
            XCTAssertEqual(try BridgeMessage(frame: try XCTUnwrap(d.feed(hexData(hex)).frames.first)), message)
        }
        var ack = ManualLink.helloAck()
        ack.flags = 0x07
        try roundTrip(.helloAck(ack), """
            45 42 02 00 00 00 00 27
            01  07  10 00  00 0f  00 01 00  00
            f0 f1 f2 f3 f4 f5 f6 f7 f8 f9 fa fb fc fd fe ff
            0c  45 53 50 33 32 20 42 72 69 64 67 65
            """)
        try roundTrip(.pairRequest(PairPublicKeyBody(publicKey: RFC7748.alicePublic)), """
            45 42 07 00 00 00 00 20
            85 20 f0 09 89 30 a7 54 74 8b 7d dc b4 3e f7 5a
            0d bf 3a 0d 26 38 1a f4 eb a4 a9 8e aa 9b 4e 6a
            """)
        try roundTrip(.pairResponse(PairPublicKeyBody(publicKey: RFC7748.bobPublic)), """
            45 42 08 00 00 00 00 20
            de 9e db 7d 7b 7d c1 b4 d3 5b 61 c2 ec e4 35 37
            3f 83 43 c8 5b 78 67 4d ad fc 7e 14 6f 88 2b 4f
            """)
        try roundTrip(.error(BridgeErrorMessage(code: .pairingNotAllowed, message: "pairing window closed")), """
            45 42 0f 00 00 00 00 1a   01 0a  00 00  15
            70 61 69 72 69 6e 67 20 77 69 6e 64 6f 77 20 63 6c 6f 73 65 64
            """)
    }

    func testPairResponseTrailingBytesIgnoredShortRejected() throws {
        XCTAssertEqual(try PairPublicKeyBody(body: RFC7748.bobPublic + [0xAA], type: .pairResponse).publicKey, RFC7748.bobPublic)
        XCTAssertThrowsError(try PairPublicKeyBody(body: Array(RFC7748.bobPublic.prefix(31)), type: .pairResponse)) {
            XCTAssertEqual($0 as? BridgeDecodeError, .tooShort(.pairResponse, needed: 32, got: 31))
        }
    }
}

// MARK: - Engine

final class EnginePairingTests: XCTestCase {
    private func pairingBridge(open: Bool = true, fixedKey: Bool = true) -> FakeBridge.Config {
        var b = FakeBridge.Config()
        b.pairingSupported = true
        b.pairingWindowOpen = open
        if fixedKey { b.pairingPrivateKey = RFC7748.bobPrivate }
        return b
    }

    private func alice() -> X25519KeyAgreement { X25519KeyAgreement(fixedPrivateKey: RFC7748.alicePrivate) }

    private func pairedKeys(_ events: [BridgeEngineEvent]) -> [String] {
        events.compactMap { if case .paired(let k) = $0 { return k.psk } else { return nil } }
    }

    private func phases(_ events: [BridgeEngineEvent]) -> [BridgeLinkPhase] {
        events.compactMap { if case .phaseChanged(let p) = $0 { return p } else { return nil } }
    }

    /// The complete §11.15–§11.17 exchange, byte for byte (HELLO with the encryption request bit; PAIR_REQUEST and AUTH
    /// in clear), then the stored PSK authenticates a normal connection.
    func testHappyPathWithSpecVectorsAndStoredPSKWorksNextTime() throws {
        let h = Harness(bridge: pairingBridge())   // the engine has the old key "test-psk" stored
        h.connect(pairing: alice())
        XCTAssertEqual(h.engine.phase, .ready)
        XCTAssertEqual(h.writes[0].hex, "454201000000001b4542524701010100000102030405060708090a0b0c0d0e0f027079")
        XCTAssertEqual(h.writes[1].hex, "45420700000000208520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a")
        XCTAssertEqual(h.writes[2].hex, "45420300000000207cf5eac62a005e189f4681cd4f1c7f13c5464c9f63bca6617a6e212be52c165c")
        XCTAssertTrue(h.bridge.encrypted, "the pairing connection itself is encrypted")
        XCTAssertEqual(phases(h.events), [.awaitingHelloAck, .awaitingPairResponse, .awaitingAuthOk, .awaitingBridgeReady, .ready])
        // `.paired` right after AUTH_OK verified, before `.ready`.
        let pairedIndex = try XCTUnwrap(h.events.firstIndex { if case .paired = $0 { return true } else { return false } })
        let readyIndex = try XCTUnwrap(h.events.firstIndex { if case .ready = $0 { return true } else { return false } })
        XCTAssertEqual(h.events[pairedIndex - 1], .phaseChanged(.awaitingBridgeReady))
        XCTAssertLessThan(pairedIndex, readyIndex)
        XCTAssertEqual(pairedKeys(h.events), [specPSK])
        XCTAssertEqual(h.engine.configuration.psk, specPSK)
        XCTAssertEqual(h.engine.pairingStage, .paired)
        XCTAssertEqual(h.bridge.config.psk, specPSK)
        XCTAssertFalse(h.bridge.config.pairingWindowOpen, "the window closes after a successful pairing")
        XCTAssertFalse(h.engine.hasPendingPairingKey)

        // A later connection is a normal one (no PAIR_REQUEST) with the new PSK.
        h.dropTCP()
        h.clearEvents()
        h.connect()
        XCTAssertEqual(h.engine.phase, .ready)
        XCTAssertEqual(h.sentFrames(ofType: .pairRequest).count, 1, "only the first connection paired")
        XCTAssertTrue(pairedKeys(h.events).isEmpty)
        XCTAssertNil(h.engine.pairingStage)
        // …and a fresh engine with the stored key authenticates too, the old key no longer does.
        let next = Harness(config: Harness.defaultConfig(psk: specPSK), bridge: h.bridge.config)
        next.connect()
        XCTAssertEqual(next.engine.phase, .ready)
        let old = Harness(config: Harness.defaultConfig(psk: Fixed.psk), bridge: h.bridge.config)
        old.connect()
        XCTAssertEqual(old.linkCloseReasons.first.map(\.suggestsPairingAgain), true)
    }

    func testRandomKeysWithoutStoredPSK() {
        let h = Harness(config: Harness.defaultConfig(psk: nil), bridge: pairingBridge(fixedKey: false))
        h.connect(pairing: X25519KeyAgreement())
        XCTAssertEqual(h.engine.phase, .ready)
        let psk = pairedKeys(h.events)
        XCTAssertEqual(psk.count, 1)
        XCTAssertEqual(psk.first?.count, 64)
        XCTAssertTrue(psk.first!.allSatisfy { "0123456789abcdef".contains($0) }, "lower-case hex")
        XCTAssertEqual(h.bridge.config.psk, psk.first)
        let next = Harness(config: Harness.defaultConfig(psk: psk.first), bridge: h.bridge.config)
        next.connect()
        XCTAssertEqual(next.engine.phase, .ready)
    }

    /// Rule: wait for PAIR_RESPONSE before AUTH; it may take ~1 s; the 5 s handshake deadline still counts from connect.
    func testPairResponseMayArriveLaterAndAuthWaitsForIt() {
        var b = pairingBridge()
        b.holdPairResponse = true
        let h = Harness(bridge: b)
        h.connect(pairing: alice())
        XCTAssertEqual(h.engine.phase, .awaitingPairResponse)
        XCTAssertEqual(h.engine.pairingStage, .exchangingKeys)
        XCTAssertEqual(h.engine.nextDeadline, 1000 + BridgeProtocol.bridgeHandshakeTimeout, "from connect, unchanged")
        h.advance(by: 1.2)
        XCTAssertTrue(h.sentFrames(ofType: .auth).isEmpty, "no AUTH before PAIR_RESPONSE")
        h.bridge.releasePairResponse()
        h.pump()
        XCTAssertEqual(h.engine.phase, .ready)
        XCTAssertEqual(pairedKeys(h.events), [specPSK])
    }

    func testNoPairResponseTimesOutAsPairingFailure() {
        var b = pairingBridge()
        b.holdPairResponse = true
        let h = Harness(bridge: b)
        h.reconnectPolicy = ReconnectPolicy()
        h.connect(pairing: alice())
        h.advance(by: 5)
        XCTAssertEqual(h.linkCloseReasons, [.pairingFailed(.interrupted("handshake timed out"))])
        XCTAssertNotNil(h.stoppedReason, "never retried automatically")
        XCTAssertNil(h.reconnectAt)
        XCTAssertEqual(h.engine.configuration.psk, Fixed.psk, "stored key kept")
        XCTAssertFalse(h.engine.hasPendingPairingKey, "AUTH was never sent")
    }

    /// Flags clear / auth disabled / no encryption: no PAIR_REQUEST, no AUTH, a typed non-retryable failure, nothing
    /// stored. A bridge this Host cannot use at all ends a pairing connection with the same refusal as any other.
    func testRefusedBeforeSendingAnything() {
        var notSupported = FakeBridge.Config()
        notSupported.pairingSupported = false
        var closed = pairingBridge(open: false)
        closed.pairingPrivateKey = nil
        var authOff = pairingBridge()
        authOff.authRequired = false
        var rogue = pairingBridge()
        rogue.helloAckFlagsOverride = 0x06   // pairing bits without AUTH_REQUIRED
        var oldFirmware = pairingBridge()
        oldFirmware.encryptionSupported = false   // pairing (§4.5) but no session encryption (§4.6)
        let cases: [(FakeBridge.Config, BridgeLinkCloseReason)] = [
            (notSupported, .pairingFailed(.notSupported)), (closed, .pairingFailed(.windowClosed)),
            (authOff, .bridgeUnsupported(.authenticationDisabled)), (rogue, .bridgeUnsupported(.authenticationDisabled)),
            (oldFirmware, .bridgeUnsupported(.noEncryption)),
        ]
        for (bridge, reason) in cases {
            let h = Harness(bridge: bridge)
            h.reconnectPolicy = ReconnectPolicy()
            h.connect(pairing: alice())
            XCTAssertEqual(h.linkCloseReasons, [reason], "\(reason)")
            XCTAssertTrue(h.sentFrames(ofType: .pairRequest).isEmpty, "\(reason)")
            XCTAssertTrue(h.sentFrames(ofType: .auth).isEmpty, "\(reason)")
            XCTAssertTrue(h.sentFrames(ofType: .error).isEmpty, "\(reason)")
            XCTAssertFalse(h.linkCloseReasons[0].isRetryable)
            XCTAssertEqual(h.stoppedReason, h.linkCloseReasons[0])
            XCTAssertEqual(h.engine.configuration.psk, Fixed.psk)
            XCTAssertEqual(h.bridge.config.psk, Fixed.psk)
            XCTAssertEqual(h.bridge.pairRequestsReceived, 0)
            XCTAssertFalse(reason.description.isEmpty)
        }
    }

    func testBridgeAnswersPairRequestWithErrors() {
        var busy = pairingBridge()
        busy.pairingBusy = true   // another pairing / internal failure: PAIRING_NOT_ALLOWED
        var oldFirmware = pairingBridge()
        oldFirmware.pairingSupported = false
        oldFirmware.helloAckFlagsOverride = 0x0F   // claims support, rejects like old firmware
        for (bridge, failure) in [(busy, BridgePairingFailure.notAllowed), (oldFirmware, .notSupported)] {
            let h = Harness(bridge: bridge)
            h.reconnectPolicy = ReconnectPolicy()
            h.connect(pairing: alice())
            XCTAssertEqual(h.linkCloseReasons, [.pairingFailed(failure)])
            XCTAssertEqual(h.sentFrames(ofType: .pairRequest).count, 1)
            XCTAssertTrue(h.sentFrames(ofType: .auth).isEmpty)
            XCTAssertNotNil(h.stoppedReason)
            XCTAssertEqual(h.engine.configuration.psk, Fixed.psk)
        }
        XCTAssertTrue(BridgePairingFailure.notAllowed.description.contains("press the button"))
    }

    /// Every vectors.json low-order key: abort, ERROR(UNEXPECTED_MESSAGE), no AUTH, nothing stored.
    func testAllZeroSharedSecretAborts() throws {
        let keys = try XCTUnwrap(TestVectors.load()["pairing"]?["zero_shared_public_keys"]?.array).compactMap(\.bytes)
        for key in keys {
            var b = pairingBridge()
            b.pairResponsePayloadOverride = key
            let h = Harness(bridge: b)
            h.connect(pairing: alice())
            XCTAssertEqual(h.linkCloseReasons, [.pairingFailed(.invalidBridgeKey)], key.hex)
            XCTAssertTrue(h.sentFrames(ofType: .auth).isEmpty)
            XCTAssertEqual(h.bridge.errorsReceived.map(\.code), [.unexpectedMessage])
            XCTAssertEqual(h.engine.configuration.psk, Fixed.psk)
            XCTAssertFalse(h.engine.hasPendingPairingKey)
        }
    }

    func testShortPairResponseAbortsAndTrailingBytesAreIgnored() {
        var short = pairingBridge()
        short.pairResponsePayloadOverride = Array(RFC7748.bobPublic.prefix(31))
        let h = Harness(bridge: short)
        h.connect(pairing: alice())
        XCTAssertEqual(h.linkCloseReasons, [.pairingFailed(.malformedResponse)])
        XCTAssertTrue(h.sentFrames(ofType: .auth).isEmpty)
        XCTAssertEqual(h.bridge.errorsReceived.map(\.code), [.unexpectedMessage])

        var long = pairingBridge()
        long.pairResponsePayloadOverride = RFC7748.bobPublic + [0xAA, 0xBB]
        let ok = Harness(bridge: long)
        ok.connect(pairing: alice())
        XCTAssertEqual(ok.engine.phase, .ready)
        XCTAssertEqual(pairedKeys(ok.events), [specPSK])
    }

    /// AUTH with the new PSK rejected, or a wrong mac_bridge: "pairing did not complete", nothing stored, no pending key.
    func testAuthFailureAfterExchange() {
        for wrongMAC in [false, true] {
            let m = ManualLink()
            m.connect(pairing: alice())
            m.sessionPSK = specPSK   // AUTH and the session keys use the PSK this pairing derives
            var ack = ManualLink.helloAck()
            ack.flags = 0x0F
            m.receive(.helloAck(ack))
            XCTAssertEqual(m.written(.pairRequest).count, 1)
            XCTAssertTrue(m.written(.auth).isEmpty)
            m.receive(.pairResponse(PairPublicKeyBody(publicKey: RFC7748.bobPublic)))
            XCTAssertEqual(m.engine.pairingStage, .verifying)
            XCTAssertEqual(m.written(.auth).first?.payload.hex,
                           "7cf5eac62a005e189f4681cd4f1c7f13c5464c9f63bca6617a6e212be52c165c")
            if wrongMAC {
                m.receive(.authOk(AuthMACBody(mac: [UInt8](repeating: 7, count: 32))))
                // Our ERROR comes after AUTH, so it is sealed with the keys of the new PSK.
                XCTAssertEqual(try? BridgeErrorMessage(body: [UInt8](m.written(.error).first?.payload ?? Data())).code, .authFailed)
                XCTAssertEqual(m.unopenedHostFrames, 0)
            } else {
                m.receive(.error(BridgeErrorMessage(code: .authFailed, message: "bad mac")))
            }
            XCTAssertEqual(m.linkClosed, .pairingFailed(.notCompleted))
            XCTAssertFalse(m.linkClosed!.isRetryable)
            XCTAssertFalse(m.events.contains { if case .paired = $0 { return true } else { return false } })
            XCTAssertEqual(m.engine.configuration.psk, Fixed.psk)
            XCTAssertFalse(m.engine.hasPendingPairingKey)
            XCTAssertTrue(BridgePairingFailure.notCompleted.description.hasPrefix("Pairing did not complete, try again"))
        }
    }

    func testTransportLossMidPairingIsNotRetried() {
        let h = Harness(bridge: { var b = pairingBridge(); b.holdPairResponse = true; return b }())
        h.reconnectPolicy = ReconnectPolicy()
        h.connect(pairing: alice())
        h.dropTCP()
        XCTAssertEqual(h.linkCloseReasons, [.pairingFailed(.interrupted("connection lost: connection reset"))])
        XCTAssertNotNil(h.stoppedReason)
        XCTAssertNil(h.reconnectAt)
        XCTAssertEqual(h.engine.configuration.psk, Fixed.psk)
        XCTAssertFalse(h.engine.hasPendingPairingKey)
        XCTAssertNil(h.engine.pairingStage)
    }

    func testCancelDuringPairingIsALocalClose() {
        let m = ManualLink()
        m.connect(pairing: alice())
        m.engine.close(now: m.now)
        XCTAssertEqual(m.linkClosed, .localRequest)
        XCTAssertNil(m.engine.pairingStage)
    }

    /// PAIR_RESPONSE on a connection that is not pairing: a protocol error like any unexpected handshake frame;
    /// after READY it is ignored.
    func testUnexpectedPairResponse() {
        for afterHelloAck in [false, true] {
            let m = ManualLink()
            m.connect()
            if afterHelloAck { m.receive(.helloAck(ManualLink.helloAck())) }
            m.receive(.pairResponse(PairPublicKeyBody(publicKey: RFC7748.bobPublic)))
            guard case .protocolViolation? = m.linkClosed else { return XCTFail("\(String(describing: m.linkClosed))") }
            XCTAssertEqual(try? BridgeErrorMessage(body: [UInt8](m.written(.error).first?.payload ?? Data())).code,
                           .unexpectedMessage)
        }
        let m = ManualLink()
        m.handshake()
        m.receive(.pairResponse(PairPublicKeyBody(publicKey: RFC7748.bobPublic)))
        XCTAssertNil(m.linkClosed)
        XCTAssertEqual(m.engine.phase, .ready)
    }

    /// §4.5 host rule 1: with a stored PSK and pairing not requested, no PAIR_REQUEST whatever HELLO_ACK.flags say —
    /// also after AUTH_FAILED, and also on a pending-key connection without a pending key.
    func testNeverPairsWithoutAnExplicitRequest() {
        for flags in 0...255 {
            let m = ManualLink()
            m.connect()
            var ack = ManualLink.helloAck()
            ack.flags = UInt8(flags)
            m.receive(.helloAck(ack))
            XCTAssertTrue(m.written(.pairRequest).isEmpty, "flags \(flags)")
            switch (flags & 0x01 != 0, flags & 0x08 != 0) {   // AUTH_REQUIRED, ENCRYPTED (§4.6)
            case (true, true):
                XCTAssertEqual(m.written(.auth).count, 1, "flags \(flags)")
                XCTAssertEqual(m.written(.auth).first?.payload.hex,
                               "41918f07af50e245a035fd6d883e312b8da1953c4488c5dea2130a55412587c8", "the stored key")
            case (true, false):
                XCTAssertEqual(m.linkClosed, .bridgeUnsupported(.noEncryption), "flags \(flags)")
                XCTAssertEqual(m.written.map(\.type), [.hello], "flags \(flags)")
            case (false, _):
                // Without authentication, with or without ENCRYPTED (which §4.6 forbids then): unusable, nothing sent.
                XCTAssertEqual(m.linkClosed, .bridgeUnsupported(.authenticationDisabled), "flags \(flags)")
                XCTAssertEqual(m.written.map(\.type), [.hello], "flags \(flags)")
            }
        }
        // Against a bridge whose window is open and that rejects the stored key.
        var b = pairingBridge()
        b.psk = "another key"
        let h = Harness(bridge: b)
        h.reconnectPolicy = ReconnectPolicy()
        h.connect()
        XCTAssertEqual(h.linkCloseReasons.last.map(\.suggestsPairingAgain), true)
        XCTAssertNotNil(h.stoppedReason)
        h.connect()
        h.connect(usingPendingPairingKey: true)
        XCTAssertTrue(h.sentFrames(ofType: .pairRequest).isEmpty)
        XCTAssertTrue(pairedKeys(h.events).isEmpty)
        XCTAssertEqual(h.bridge.config.psk, "another key")
        XCTAssertEqual(h.engine.configuration.psk, Fixed.psk)
    }

    /// The non-pairing handshake is frame-for-frame and event-for-event the same whether or not the bridge offers
    /// pairing. (The clear handshake frames are byte-identical; the sealed bytes after AUTH differ by design, as both
    /// HELLO_ACK flags bytes go into the session keys, §4.6.)
    func testNormalConnectionIgnoresPairingFlags() {
        let plain = Harness()
        plain.connect()
        let offering = Harness(bridge: pairingBridge())
        offering.connect()
        XCTAssertEqual(plain.writes.prefix(2), offering.writes.prefix(2), "HELLO and AUTH")
        XCTAssertEqual(plain.writes.map(\.count), offering.writes.map(\.count))
        XCTAssertEqual(plain.sentFrames, offering.sentFrames)
        func normalized(_ events: [BridgeEngineEvent]) -> [BridgeEngineEvent] {
            events.map { if case .helloAccepted(var a) = $0 { a.flags &= 0x09; return .helloAccepted(a) } else { return $0 } }
        }
        XCTAssertEqual(normalized(plain.events), normalized(offering.events))
        XCTAssertEqual(offering.engine.helloAck?.flags, 0x0F)
        XCTAssertNil(offering.engine.pairingStage)
        XCTAssertEqual(offering.bridge.config.psk, Fixed.psk)
    }

    /// §4.5 "lost AUTH_OK": the bridge stored the new key but the host never saw AUTH_OK. The next normal connection
    /// gets AUTH_FAILED; one connection with the pending key (no PAIR_REQUEST) promotes it once mac_bridge verifies.
    func testLostAuthOkPendingKeyIsTriedOnceAfterAuthFailed() {
        var b = pairingBridge()
        b.dropAuthOkAfterPairing = true
        let h = Harness(bridge: b)
        h.reconnectPolicy = ReconnectPolicy()
        h.connect(pairing: alice())
        XCTAssertEqual(h.bridge.pairingsCompleted, 1)
        guard case .pairingFailed(.interrupted)? = h.linkCloseReasons.last else { return XCTFail("\(h.linkCloseReasons)") }
        XCTAssertTrue(pairedKeys(h.events).isEmpty)
        XCTAssertEqual(h.engine.configuration.psk, Fixed.psk, "the stored key is kept")
        XCTAssertTrue(h.engine.hasPendingPairingKey)
        h.bridge.config.dropAuthOkAfterPairing = false

        h.connect()   // normal: the stored key is rejected now
        XCTAssertEqual(h.linkCloseReasons.last.map(\.suggestsPairingAgain), true)
        XCTAssertTrue(h.engine.hasPendingPairingKey)
        let pairRequestsBefore = h.sentFrames(ofType: .pairRequest).count
        h.clearEvents()
        h.connect(usingPendingPairingKey: true)
        XCTAssertEqual(h.engine.phase, .ready)
        XCTAssertEqual(h.sentFrames(ofType: .pairRequest).count, pairRequestsBefore, "no new PAIR_REQUEST")
        XCTAssertEqual(pairedKeys(h.events), [specPSK])
        XCTAssertEqual(h.engine.configuration.psk, specPSK)
        XCTAssertFalse(h.engine.hasPendingPairingKey)
        XCTAssertNil(h.engine.pairingStage)
    }

    func testPendingKeyIsDiscardedAfterOneFailedTry() {
        var b = pairingBridge()
        b.dropAuthOkAfterPairing = true
        let h = Harness(bridge: b)
        h.connect(pairing: alice())
        XCTAssertTrue(h.engine.hasPendingPairingKey)
        h.bridge.config.psk = "replaced again"   // e.g. someone else paired meanwhile
        h.bridge.config.dropAuthOkAfterPairing = false
        h.connect(usingPendingPairingKey: true)
        XCTAssertEqual(h.linkCloseReasons.last.map(\.suggestsPairingAgain), true)
        XCTAssertFalse(h.engine.hasPendingPairingKey, "one try only")
        XCTAssertEqual(h.engine.configuration.psk, Fixed.psk)
        XCTAssertTrue(pairedKeys(h.events).isEmpty)
        // A new pairing also drops an unconfirmed one; discardPendingPairingKey works.
        let other = Harness(bridge: b)
        other.connect(pairing: alice())
        XCTAssertTrue(other.engine.hasPendingPairingKey)
        other.engine.discardPendingPairingKey()
        XCTAssertFalse(other.engine.hasPendingPairingKey)
    }

    /// A pairing connection that has sent AUTH with the new key and waits for AUTH_OK (`.verifying`).
    private func verifyingLink(config: BridgeClientConfiguration = Harness.defaultConfig()) -> ManualLink {
        let m = ManualLink(config: config)
        m.connect(pairing: alice())
        m.sessionPSK = specPSK
        var ack = ManualLink.helloAck()
        ack.flags = 0x0F
        m.receive(.helloAck(ack))
        m.receive(.pairResponse(PairPublicKeyBody(publicKey: RFC7748.bobPublic)))
        XCTAssertEqual(m.engine.pairingStage, .verifying)
        XCTAssertEqual(m.written(.auth).count, 1)
        return m
    }

    /// AUTH with the stored key, §11 nonces.
    private let storedKeyAuth = "41918f07af50e245a035fd6d883e312b8da1953c4488c5dea2130a55412587c8"

    /// The bridge did not commit the interrupted pairing: the next normal connection authenticates with the stored key,
    /// and the pending key is dropped for good (a later AUTH_FAILED must not make the app try it).
    func testNormalAuthenticationDropsPendingKey() {
        let m = verifyingLink()
        m.engine.transportClosed(now: m.now, error: "connection reset")
        XCTAssertTrue(m.engine.hasPendingPairingKey)
        m.handshake()
        XCTAssertFalse(m.engine.hasPendingPairingKey)
        XCTAssertEqual(m.engine.configuration.psk, Fixed.psk)
        XCTAssertFalse(m.events.contains { if case .paired = $0 { return true } else { return false } })
        // A later rejection: nothing to try.
        m.receive(.error(BridgeErrorMessage(code: .authFailed, message: "bad mac")))
        XCTAssertFalse(m.engine.hasPendingPairingKey)
    }

    /// Interrupted pairing → normal connect succeeds (bridge-level) → no pending key.
    func testInterruptedPairingThenNormalConnectClearsPendingKey() {
        var b = pairingBridge()
        b.holdPairResponse = true
        let h = Harness(bridge: b)
        h.connect(pairing: alice())
        h.bridge.releasePairResponse()
        // Lose the connection right after AUTH went out, before the bridge processed it.
        h.engine.transportReceived(h.bridge.takeOutput(), now: h.now)
        XCTAssertEqual(h.engine.pairingStage, .verifying)
        _ = h.engine.nextWrite(now: h.now)   // AUTH handed to the transport, never delivered
        h.dropTCP()
        XCTAssertTrue(h.engine.hasPendingPairingKey)
        XCTAssertEqual(h.bridge.config.psk, Fixed.psk, "the bridge kept its key")
        h.connect()
        XCTAssertEqual(h.engine.phase, .ready)
        XCTAssertFalse(h.engine.hasPendingPairingKey)
        XCTAssertEqual(h.engine.configuration.psk, Fixed.psk)
    }

    func testPendingKeyExpiresAfterFiveMinutes() {
        XCTAssertEqual(BridgeClientEngine.pendingPairingKeyLifetime, 300)
        let m = verifyingLink()
        m.engine.transportClosed(now: m.now, error: nil)   // now = 0
        XCTAssertTrue(m.engine.hasUsablePendingPairingKey(now: 299.9))
        XCTAssertTrue(m.engine.hasPendingPairingKey)
        XCTAssertFalse(m.engine.hasUsablePendingPairingKey(now: 300))
        XCTAssertFalse(m.engine.hasPendingPairingKey)

        // Expired by the next input too: a pending-key connection then is a normal one with the stored key.
        let n = verifyingLink()
        n.engine.transportClosed(now: n.now, error: nil)
        n.now = 301
        n.clear()
        n.connect(usingPendingPairingKey: true)
        XCTAssertFalse(n.engine.hasPendingPairingKey)
        n.receive(.helloAck(ManualLink.helloAck()))
        XCTAssertEqual(n.written(.auth).first?.payload.hex, storedKeyAuth)
        XCTAssertTrue(n.written(.pairRequest).isEmpty)
    }

    /// An explicit answer from the bridge while verifying (ERROR of any kind, or another frame): nothing was committed.
    func testBridgeAnswerWhileVerifyingKeepsNoPendingKey() {
        for code in [BridgeErrorCode.pairingNotAllowed, .authFailed, .unexpectedMessage, .sessionReplaced] {
            let m = verifyingLink()
            m.receive(.error(BridgeErrorMessage(code: code, message: "no")))
            XCTAssertNotNil(m.linkClosed, "\(code)")
            XCTAssertFalse(m.engine.hasPendingPairingKey, "\(code)")
        }
        let m = verifyingLink()
        m.receive(.pong(id: 1, payload: Data()))   // a known frame that does not belong here: protocol violation
        guard case .pairingFailed? = m.linkClosed else { return XCTFail("\(String(describing: m.linkClosed))") }
        XCTAssertFalse(m.engine.hasPendingPairingKey)
    }

    /// No answer after AUTH: lost connection, handshake timeout, or a local cancel keep the key (one later try).
    func testNoAnswerWhileVerifyingKeepsPendingKey() {
        let cancelled = verifyingLink()
        cancelled.engine.close(now: cancelled.now)
        XCTAssertEqual(cancelled.linkClosed, .localRequest)
        XCTAssertTrue(cancelled.engine.hasPendingPairingKey)

        let timedOut = verifyingLink()
        timedOut.advance(by: BridgeProtocol.bridgeHandshakeTimeout)
        guard case .pairingFailed(.interrupted)? = timedOut.linkClosed else {
            return XCTFail("\(String(describing: timedOut.linkClosed))")
        }
        XCTAssertTrue(timedOut.engine.hasPendingPairingKey)

        let lost = verifyingLink()
        lost.engine.transportClosed(now: lost.now, error: "connection reset")
        XCTAssertTrue(lost.engine.hasPendingPairingKey)
    }

    /// No PSK stored (first pairing) and AUTH_OK lost: a normal connection ends with `.pskRequired` after HELLO_ACK, so
    /// the I/O layer connects once with the pending key: no PAIR_REQUEST, promoted on success, discarded on failure.
    func testFirstPairingLostAuthOkIsRecoveredWithoutStoredPSK() {
        var b = pairingBridge()
        b.dropAuthOkAfterPairing = true
        let h = Harness(config: Harness.defaultConfig(psk: nil), bridge: b)
        h.connect(pairing: alice())
        XCTAssertEqual(h.bridge.pairingsCompleted, 1)
        XCTAssertTrue(h.engine.hasPendingPairingKey)
        XCTAssertNil(h.engine.configuration.psk)
        h.bridge.config.dropAuthOkAfterPairing = false
        let pairRequests = h.sentFrames(ofType: .pairRequest).count
        let auths = h.sentFrames(ofType: .auth).count

        h.connect()   // without the flag: unchanged, nothing but HELLO
        XCTAssertEqual(h.linkCloseReasons.last, .pskRequired)
        XCTAssertEqual(h.sentFrames(ofType: .auth).count, auths)
        XCTAssertTrue(h.engine.hasPendingPairingKey)

        h.clearEvents()
        h.connect(usingPendingPairingKey: true)
        XCTAssertEqual(h.engine.phase, .ready)
        XCTAssertEqual(h.sentFrames(ofType: .pairRequest).count, pairRequests, "no PAIR_REQUEST")
        XCTAssertEqual(pairedKeys(h.events), [specPSK])
        XCTAssertEqual(h.engine.configuration.psk, specPSK)
        XCTAssertNil(h.engine.pairingStage)
        XCTAssertFalse(h.engine.hasPendingPairingKey)

        // Failure: the bridge holds another key → AUTH_FAILED, the key is gone, nothing stored.
        let f = Harness(config: Harness.defaultConfig(psk: nil), bridge: b)
        f.connect(pairing: alice())
        XCTAssertTrue(f.engine.hasPendingPairingKey)
        f.bridge.config.dropAuthOkAfterPairing = false
        f.bridge.config.psk = "someone else's key"
        f.clearEvents()
        f.connect(usingPendingPairingKey: true)
        XCTAssertEqual(f.linkCloseReasons.last.map(\.suggestsPairingAgain), true)
        XCTAssertFalse(f.engine.hasPendingPairingKey)
        XCTAssertNil(f.engine.configuration.psk)
        XCTAssertTrue(pairedKeys(f.events).isEmpty)

        // Without a pending key the flag changes nothing: HELLO only, then `.pskRequired`.
        let none = Harness(config: Harness.defaultConfig(psk: nil), bridge: pairingBridge())
        none.connect(usingPendingPairingKey: true)
        XCTAssertEqual(none.linkCloseReasons, [.pskRequired])
        XCTAssertEqual(none.sentFrames.map(\.type), [.hello])
    }

    func testCloseReasonClassification() {
        XCTAssertTrue(BridgeLinkCloseReason.bridgeError(BridgeErrorMessage(code: .authFailed)).suggestsPairingAgain)
        XCTAssertTrue(BridgeLinkCloseReason.bridgeAuthenticationFailed.suggestsPairingAgain)
        XCTAssertFalse(BridgeLinkCloseReason.bridgeError(BridgeErrorMessage(code: .sessionReplaced)).suggestsPairingAgain)
        XCTAssertFalse(BridgeLinkCloseReason.pskRequired.suggestsPairingAgain)
        XCTAssertFalse(BridgeLinkCloseReason.pairingFailed(.windowClosed).isRetryable)
        XCTAssertFalse(BridgeBLESelector.excludes(after: .pairingFailed(.notCompleted)))
        XCTAssertEqual(BridgeLinkPhase.awaitingPairResponse.description, "awaiting PAIR_RESPONSE")
        XCTAssertTrue(BridgeLinkPhase.awaitingPairResponse.isHandshaking)
    }
}
