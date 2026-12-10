// SPDX-License-Identifier: GPL-3.0-or-later
//
// Session encryption (§4.6) against the ESP32 firmware's "encryption" vectors (Resources/bridge-protocol-vectors.json, see
// bridge-protocol-vectors.origin.txt): all four cases (psk64_session, short_psk, paired_psk, reserved_flag_bits) and all
// 16 "negative" entries.
//
// * Key derivation intermediates (PRK, both infos, both keys; paired_psk's PSK is the "pairing" vector's).
// * Every frame with the engine's `BridgeFrameCipher`: nonce / AAD / tag fields, seal(plain) == wire and open(wire) ==
//   plain at the listed counters.
// * Every case end to end through `BridgeClientEngine` (ManualLink): HELLO with the case's flags, HELLO_ACK, (pairing,)
//   AUTH, AUTH_OK in clear; then each Bridge → Host wire frame is fed to the engine (which must open it and act on the
//   plaintext) and each Host → Bridge frame is produced by the engine itself (GET_STATUS / PING through the public API,
//   the Host ERROR by a decrypt failure, DATA — for which no RFCOMM session exists in these vectors — through the
//   normal queue via `enqueueFrameForTesting`) and compared byte for byte with the vector's wire bytes, so the
//   counters on the wire are the engine's.
// * Negatives: rejected by the cipher without advancing its counter; the Bridge → Host ones also through the engine
//   (DECRYPT_FAILED, sealed ERROR, nothing acted on).
import Foundation
import XCTest
@testable import ESPBridge

final class EncryptionVectorTests: XCTestCase {
    struct VectorFrame {
        let dir: String, counter: UInt64, plain: [UInt8], wire: [UInt8], nonce: [UInt8], aad: [UInt8], tag: [UInt8]
    }

    struct Negative {
        let name: String, dir: String, counter: UInt64, wire: [UInt8], reason: String
    }

    struct Case {
        let name: String, psk: String, clientNonce: [UInt8], serverNonce: [UInt8]
        let helloFlags: UInt8, helloAckFlags: UInt8
        let prk: [UInt8], infoH2B: [UInt8], infoB2H: [UInt8], keyH2B: [UInt8], keyB2H: [UInt8]
        let pairingVector: String?
        let frames: [VectorFrame]
        let negatives: [Negative]
    }

    private var vectors: JSONValue!
    private var cases: [Case] = []

    override func setUpWithError() throws {
        vectors = try TestVectors.load()
        cases = try XCTUnwrap(vectors["encryption"]?.array).map(Self.parseCase)
    }

    private static func parseCase(_ v: JSONValue) throws -> Case {
        func bytes(_ key: String) throws -> [UInt8] { try XCTUnwrap(v[key]?.bytes, key) }
        func u8(_ key: String) throws -> UInt8 { UInt8(try XCTUnwrap(v[key]?.int, key)) }
        let frames = try XCTUnwrap(v["frames"]?.array).map { f -> VectorFrame in
            func b(_ key: String) throws -> [UInt8] { try XCTUnwrap(f[key]?.bytes, key) }
            return VectorFrame(dir: try XCTUnwrap(f["dir"]?.string), counter: UInt64(try XCTUnwrap(f["counter"]?.int)),
                               plain: try b("plain_hex"), wire: try b("wire_hex"), nonce: try b("nonce_hex"),
                               aad: try b("aad_hex"), tag: try b("tag_hex"))
        }
        let negatives = try (v["negative"]?.array ?? []).map { n -> Negative in
            Negative(name: try XCTUnwrap(n["name"]?.string), dir: try XCTUnwrap(n["dir"]?.string),
                     counter: UInt64(try XCTUnwrap(n["counter"]?.int)), wire: try XCTUnwrap(n["wire_hex"]?.bytes),
                     reason: try XCTUnwrap(n["reason"]?.string))
        }
        return Case(name: try XCTUnwrap(v["name"]?.string), psk: try XCTUnwrap(v["psk"]?.string),
                    clientNonce: try bytes("client_nonce_hex"), serverNonce: try bytes("server_nonce_hex"),
                    helloFlags: try u8("hello_flags"), helloAckFlags: try u8("hello_ack_flags"), prk: try bytes("prk_hex"),
                    infoH2B: try bytes("info_h2b_hex"), infoB2H: try bytes("info_b2h_hex"),
                    keyH2B: try bytes("key_h2b_hex"), keyB2H: try bytes("key_b2h_hex"),
                    pairingVector: v["psk_from_pairing_vector"]?.string, frames: frames, negatives: negatives)
    }

    /// One complete wire / plaintext frame → the parser's frame (header fields kept, incl. flags).
    private func parse(_ bytes: [UInt8], file: StaticString = #filePath, line: UInt = #line) throws -> BridgeFrame {
        var decoder = BridgeFrameDecoder()
        let out = decoder.feed(Data(bytes))
        XCTAssertNil(out.error, file: file, line: line)
        XCTAssertEqual(out.frames.count, 1, file: file, line: line)
        XCTAssertEqual(decoder.bufferedByteCount, 0, file: file, line: line)
        return try XCTUnwrap(out.frames.first, file: file, line: line)
    }

    private func key(_ c: Case, _ dir: String) -> [UInt8] { dir == "h2b" ? c.keyH2B : c.keyB2H }

    // MARK: - Content

    func testAllFourCasesAndSixteenNegativesArePresent() {
        XCTAssertEqual(cases.map(\.name), ["psk64_session", "short_psk", "paired_psk", "reserved_flag_bits"])
        XCTAssertEqual(cases.reduce(0) { $0 + $1.negatives.count }, 16)
        XCTAssertEqual(cases.reduce(0) { $0 + $1.frames.count }, 10 + 5 + 4 + 4)
        let psk64 = cases[0]
        // The documented boundary frames: an empty payload (wire length 16), 4080 plaintext bytes (wire length 4096).
        XCTAssertTrue(psk64.frames.contains { $0.plain.count == 8 && $0.wire.count == 8 + 16 })
        XCTAssertTrue(psk64.frames.contains { $0.plain.count == 8 + 4080 && $0.wire.count == 8 + 4096 })
    }

    // MARK: - Key derivation

    func testKeyDerivationIntermediates() throws {
        for c in cases {
            let psk = BridgeAuth.pskBytes(c.psk)
            XCTAssertEqual(BridgeSessionEncryption.pseudoRandomKey(psk: psk, clientNonce: c.clientNonce,
                                                                   serverNonce: c.serverNonce), c.prk, c.name)
            XCTAssertEqual(BridgeSessionEncryption.info(label: BridgeSessionEncryption.labelHostToBridge,
                                                        helloFlags: c.helloFlags, helloAckFlags: c.helloAckFlags), c.infoH2B, c.name)
            XCTAssertEqual(BridgeSessionEncryption.info(label: BridgeSessionEncryption.labelBridgeToHost,
                                                        helloFlags: c.helloFlags, helloAckFlags: c.helloAckFlags), c.infoB2H, c.name)
            XCTAssertEqual(c.infoH2B.count, 15, c.name)
            let keys = BridgeSessionEncryption.deriveKeys(psk: psk, clientNonce: c.clientNonce, serverNonce: c.serverNonce,
                                                          helloFlags: c.helloFlags, helloAckFlags: c.helloAckFlags)
            XCTAssertEqual(keys.hostToBridge, c.keyH2B, c.name)
            XCTAssertEqual(keys.bridgeToHost, c.keyB2H, c.name)
            XCTAssertFalse("\(keys)".contains(c.keyH2B.hex), "keys never printed")
            if let source = c.pairingVector {
                // pairing → PSK → session keys is one chain.
                let pairing = try XCTUnwrap(vectors[source])
                XCTAssertEqual(pairing["psk"]?.string, c.psk)
                XCTAssertEqual(pairing["client_nonce"]?.bytes, c.clientNonce)
                XCTAssertEqual(pairing["server_nonce"]?.bytes, c.serverNonce)
            }
        }
        // reserved_flag_bits differs from psk64_session only by the flags: same PRK, other keys.
        XCTAssertEqual(cases[3].prk, cases[0].prk)
        XCTAssertNotEqual(cases[3].keyH2B, cases[0].keyH2B)
    }

    // MARK: - Frames with the cipher

    func testEveryFrameSealsAndOpensAtItsCounter() throws {
        for c in cases {
            let sealers = ["h2b": BridgeFrameCipher(key: c.keyH2B), "b2h": BridgeFrameCipher(key: c.keyB2H)]
            let openers = ["h2b": BridgeFrameCipher(key: c.keyH2B), "b2h": BridgeFrameCipher(key: c.keyB2H)]
            for (i, f) in c.frames.enumerated() {
                let label = "\(c.name) frame \(i) (\(f.dir) \(f.counter))"
                let sealer = try XCTUnwrap(sealers[f.dir]), opener = try XCTUnwrap(openers[f.dir])
                XCTAssertEqual(sealer.counter, f.counter, label)
                XCTAssertEqual(BridgeSessionEncryption.nonce(counter: f.counter), f.nonce, label)
                XCTAssertEqual(Array(f.wire.prefix(8)), f.aad, label)
                XCTAssertEqual(Array(f.wire.suffix(16)), f.tag, label)
                XCTAssertEqual(f.wire.count, f.plain.count + 16, label)
                let plain = try parse(f.plain)
                XCTAssertEqual(BridgeSessionEncryption.header(type: plain.type, flags: plain.flags, id: plain.id,
                                                              length: plain.payload.count + 16), f.aad, label)
                XCTAssertEqual(try XCTUnwrap(sealer.seal(plain), label).hex, f.wire.hex, label)
                guard case .success(let opened) = opener.open(try parse(f.wire)) else { return XCTFail(label) }
                XCTAssertEqual(opened.encoded().hex, f.plain.hex, label)
                XCTAssertEqual(opener.counter, f.counter + 1, label)
            }
        }
    }

    // MARK: - Negatives

    func testEveryNegativeIsRejectedWithoutAdvancingTheCounter() throws {
        var checked = 0
        for c in cases {
            for n in c.negatives {
                let label = "\(c.name) \(n.name)"
                let cipher = BridgeFrameCipher(key: key(c, n.dir))
                // Bring the receiver to the negative's position with the genuine frames of that direction.
                let genuine = c.frames.filter { $0.dir == n.dir }
                for f in genuine.prefix(Int(n.counter)) {
                    guard case .success = cipher.open(try parse(f.wire)) else { return XCTFail(label) }
                }
                XCTAssertEqual(cipher.counter, n.counter, label)
                let result = cipher.open(try parse(n.wire))   // passes §2 framing
                switch (n.reason, result) {
                case ("too_short", .failure(.tooShort(let length))):
                    XCTAssertLessThan(length, 16, label)
                case ("tag_mismatch", .failure(.authenticationFailed)), ("wrong_counter", .failure(.authenticationFailed)):
                    break
                default:
                    XCTFail("\(label): \(n.reason) gave \(result)")
                }
                XCTAssertEqual(cipher.counter, n.counter, "\(label): the counter must not advance")
                // The genuine frame at that position still opens (nothing was consumed).
                if let next = genuine.first(where: { $0.counter == n.counter }) {
                    guard case .success = cipher.open(try parse(next.wire)) else { return XCTFail("\(label): genuine frame") }
                }
                checked += 1
            }
        }
        XCTAssertEqual(checked, 16)
    }

    // MARK: - Through the engine

    /// The engine after AUTH_OK of the case's handshake (HELLO.flags = the case's, idle timeout 0 so no heartbeat
    /// interferes). Checks HELLO's flags byte and that AUTH / AUTH_OK were in clear. The test link's own key derivation
    /// must give the vector's keys too. Frames after AUTH_OK are fed with `receiveWire` (already sealed).
    private func engineAfterAuthOK(_ c: Case, file: StaticString = #filePath, line: UInt = #line) throws -> ManualLink {
        let pairing = try c.pairingVector.map { try XCTUnwrap(vectors[$0]) }
        let m = ManualLink(config: Harness.defaultConfig(psk: pairing == nil ? c.psk : nil), nonce: c.clientNonce)
        m.engine.helloFlagsOverrideForTesting = c.helloFlags
        if let pairing {
            m.connect(pairing: X25519KeyAgreement(fixedPrivateKey: try XCTUnwrap(pairing["host_private_key"]?.bytes)))
        } else {
            m.connect()
        }
        m.sessionPSK = c.psk
        let hello = try XCTUnwrap(m.written(.hello).first, file: file, line: line)
        XCTAssertEqual(hello.payload[hello.payload.startIndex + 6], c.helloFlags, "HELLO.flags", file: file, line: line)
        m.receive(.helloAck(HelloAckMessage(version: 1, flags: c.helloAckFlags, maxPayload: 4096, idleTimeoutSeconds: 0,
                                            firmwareVersion: .init(0, 1, 0), serverNonce: c.serverNonce, name: "ESP32 Bridge")))
        if let pairing {
            XCTAssertEqual(m.written(.pairRequest).first?.payload.hex, pairing["host_public_key"]?.string, file: file, line: line)
            m.receive(.pairResponse(PairPublicKeyBody(publicKey: try XCTUnwrap(pairing["bridge_public_key"]?.bytes))))
        }
        let psk = BridgeAuth.pskBytes(c.psk)
        XCTAssertEqual(m.written(.auth).first?.payload.hex,
                       BridgeAuth.macHost(psk: psk, clientNonce: c.clientNonce, serverNonce: c.serverNonce).hex,
                       "AUTH in clear", file: file, line: line)
        m.receive(.authOk(AuthMACBody(mac: BridgeAuth.macBridge(psk: psk, clientNonce: c.clientNonce,
                                                                serverNonce: c.serverNonce))))
        XCTAssertNil(m.linkClosed, file: file, line: line)
        XCTAssertEqual(m.sessionKeys()?.hostToBridge, c.keyH2B, file: file, line: line)
        XCTAssertEqual(m.sessionKeys()?.bridgeToHost, c.keyB2H, file: file, line: line)
        XCTAssertEqual(m.engine.maxPayload, 4080, file: file, line: line)
        if pairing != nil { XCTAssertEqual(m.engine.configuration.psk, c.psk, "paired", file: file, line: line) }
        return m
    }

    /// Feeds / produces the case's frames in order. `hostErrorByDecryptFailure`: the Host ERROR frame is produced by
    /// feeding a frame that does not verify (and the run ends there); false: that frame is skipped.
    private func runEngine(_ c: Case, hostErrorByDecryptFailure: Bool) throws -> ManualLink {
        let m = try engineAfterAuthOK(c)
        var statusResult: BridgeStatusBody?
        var pingResult: Data?
        for (i, f) in c.frames.enumerated() {
            let label = "\(c.name) frame \(i) (\(f.dir) \(f.counter))"
            let plain = try parse(f.plain)
            if f.dir == "b2h" {
                m.clear()
                m.receiveWire(f.wire)
                // The engine opened it and acted on the plaintext.
                switch plain.type {
                case .bridgeReady:
                    XCTAssertEqual(m.engine.phase, .ready, label)
                    let snapshot = try BridgeStatusBody(body: [UInt8](plain.payload))
                    XCTAssertNotNil(m.events.firstIndex(of: .ready(snapshot)), label)
                case .response:
                    let body = try BridgeResponse(body: [UInt8](plain.payload)).body
                    XCTAssertEqual(statusResult, try BridgeStatusBody(body: body, type: .response), label)
                case .pong:
                    XCTAssertEqual(pingResult, plain.payload, label)
                case .data:
                    XCTAssertEqual(m.engine.counters.droppedDataBytes, plain.payload.count, "no session: dropped, \(label)")
                case .error:
                    XCTAssertEqual(m.linkClosed, .bridgeError(BridgeErrorMessage.lenient(body: [UInt8](plain.payload))), label)
                default:
                    XCTFail("unexpected vector frame type \(plain.type), \(label)")
                }
                if plain.type != .error { XCTAssertNil(m.linkClosed, label) }
                continue
            }
            // Host → Bridge: the engine produces it.
            let before = m.rawWrites.count
            switch plain.type {
            case .getStatus:
                m.engine.getStatus(now: m.now) { statusResult = try? $0.get() }
                m.flush()
            case .ping:
                m.engine.ping(payload: plain.payload, now: m.now) { pingResult = try? $0.get() }
                m.flush()
            case .data:
                m.engine.enqueueFrameForTesting(plain, now: m.now)
                m.flush()
            case .error:
                guard hostErrorByDecryptFailure else { continue }
                m.receiveWire([0x45, 0x42, 0x50, 0x00, 0x00, 0x01, 0x00, 0x00])   // DATA with wire length 0
                XCTAssertEqual(m.linkClosed, .decryptFailed(.tooShort(wireLength: 0)), label)
            default:
                XCTFail("unexpected vector frame type \(plain.type), \(label)")
            }
            let produced = m.rawWrites[before...].reduce(Data(), +)
            XCTAssertEqual(produced.hex, f.wire.hex, label)
            if plain.type == .error { break }
        }
        return m
    }

    func testEveryCaseEndToEndThroughTheEngine() throws {
        for c in cases {
            _ = try runEngine(c, hostErrorByDecryptFailure: true)
        }
        // psk64_session's last Bridge frame (ERROR SESSION_REPLACED, b2h 4) follows the Host ERROR in the vector; a
        // second run skips the Host ERROR so the engine receives it.
        let m = try runEngine(cases[0], hostErrorByDecryptFailure: false)
        guard case .bridgeError(let e)? = m.linkClosed else { return XCTFail("\(String(describing: m.linkClosed))") }
        XCTAssertEqual(e.code, .sessionReplaced)
    }

    /// The Bridge → Host negatives through the engine: DECRYPT_FAILED, a sealed ERROR(DECRYPT_FAILED), and nothing of
    /// the rejected frame acted on.
    func testBridgeToHostNegativesThroughTheEngine() throws {
        var checked = 0
        for c in cases {
            for n in c.negatives where n.dir == "b2h" {
                let label = "\(c.name) \(n.name)"
                let m = try engineAfterAuthOK(c)
                for f in c.frames.filter({ $0.dir == "b2h" }).prefix(Int(n.counter)) { m.receiveWire(f.wire) }
                XCTAssertNil(m.linkClosed, label)
                let phase = m.engine.phase
                let writesBefore = m.rawWrites.count
                m.clear()
                m.receiveWire(n.wire)
                guard case .decryptFailed(let why)? = m.linkClosed else { return XCTFail("\(label): \(String(describing: m.linkClosed))") }
                XCTAssertEqual(n.reason == "too_short", { if case .tooShort = why { return true } else { return false } }(), label)
                XCTAssertFalse(m.events.contains { if case .ready = $0 { return true } else { return false } }, label)
                XCTAssertFalse(phase != .ready && m.engine.state.lastStatus != nil, label)
                // The final ERROR is sealed with the Host's next counter (0 here: nothing else was sent after AUTH).
                let error = m.rawWrites[writesBefore...].reduce(Data(), +)
                let opener = BridgeFrameCipher(key: c.keyH2B)
                guard case .success(let plain) = opener.open(try parse([UInt8](error))) else { return XCTFail("\(label): ERROR not sealed") }
                XCTAssertEqual(plain.type, .error, label)
                XCTAssertEqual(try BridgeErrorMessage(body: [UInt8](plain.payload)).code, .decryptFailed, label)
                checked += 1
            }
        }
        XCTAssertEqual(checked, 7)   // the Bridge → Host negatives: 5 + 1 + 1 + 0
    }
}
