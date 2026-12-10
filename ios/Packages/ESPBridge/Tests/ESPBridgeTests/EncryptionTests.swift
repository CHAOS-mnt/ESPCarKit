// SPDX-License-Identifier: GPL-3.0-or-later
//
// Session encryption (§4.6) in the engine, where it is mandatory: every HELLO requests it; a bridge that does not select
// it (old firmware, or a path that stripped the request bit) or has authentication disabled is refused before AUTH /
// PAIR_REQUEST (exactly the HELLO frame on the wire) and never retried, on normal, pairing and pending-key connections;
// full encrypted sessions against the test bridge (heartbeat, commands, DATA split at 4080, pairing-then-encrypted and
// the pending-key recovery), no plaintext on the wire after AUTH, decrypt failures, ENCRYPTION_REQUIRED, every
// ENCRYPTED × AUTH_REQUIRED combination, counter continuity across queue drops / many frames / the final ERROR, and the
// reconnect bound for decrypt failures.
import Foundation
import XCTest
@testable import ESPBridge

final class EncryptionTests: XCTestCase {
    /// The §11.2 HELLO (fixed nonce, name "py") with the ENCRYPTION request bit (payload byte 6 = 0x01).
    private let hello = "454201000000001b4542524701010100000102030405060708090a0b0c0d0e0f027079"
    private let hostMarker = Array("HOST-SECRET-IAP2-0123456789".utf8)
    private let phoneMarker = Array("PHONE-SECRET-WIFI-PASSPHRASE".utf8)

    private func bridge(_ change: (inout FakeBridge.Config) -> Void = { _ in }) -> FakeBridge.Config {
        var b = FakeBridge.Config()
        change(&b)
        return b
    }

    private func contains(_ chunks: [Data], _ needle: [UInt8]) -> Bool {
        chunks.reduce(Data(), +).range(of: Data(needle)) != nil
    }

    private func pairingVector() throws -> JSONValue { try XCTUnwrap(TestVectors.load()["pairing"]) }

    // MARK: - The request

    /// Every HELLO requests encryption: normal, pairing and pending-key connections alike; nothing else in it changed.
    func testEveryHelloRequestsEncryption() {
        let normal = ManualLink()
        normal.connect()
        XCTAssertEqual(normal.rawWrites.first?.hex, hello)
        let pairing = ManualLink()
        pairing.connect(pairing: X25519KeyAgreement())
        XCTAssertEqual(pairing.rawWrites.first?.hex, hello)
        let pending = ManualLink()
        pending.connect(usingPendingPairingKey: true)
        XCTAssertEqual(pending.rawWrites.first?.hex, hello)
    }

    // MARK: - Refusals

    /// Old firmware (HELLO.flags ignored) and a path that strips the request bit (downgrade attempt) look the same: no
    /// ENCRYPTED in HELLO_ACK. The connection ends right there — nothing but HELLO went out — with the typed failure,
    /// and it is not retried.
    func testBridgeWithoutEncryptionIsRefusedBeforeAuth() {
        let configs = [bridge { $0.encryptionSupported = false }, bridge { $0.pathStripsEncryptionRequest = true }]
        for (i, b) in configs.enumerated() {
            let h = Harness(bridge: b)
            h.reconnectPolicy = ReconnectPolicy()
            h.connect()
            XCTAssertEqual(h.linkCloseReasons, [.bridgeUnsupported(.noEncryption)], "\(i)")
            XCTAssertEqual(h.writes.map(\.hex), [hello], "\(i): exactly the HELLO frame — no AUTH, no ERROR")
            XCTAssertEqual(h.bridge.wireReceived.hex, hello, "\(i)")
            XCTAssertEqual(h.stoppedReason, .bridgeUnsupported(.noEncryption), "\(i): not retried")
            XCTAssertNil(h.reconnectAt, "\(i)")
            XCTAssertNotEqual(h.engine.phase, .ready, "\(i)")
            XCTAssertFalse(h.bridge.encrypted, "\(i)")
            XCTAssertEqual(h.linkCloseReasons.first?.description,
                           "This bridge does not support encrypted sessions. Update the ESP32 firmware.")
            XCTAssertFalse(BridgeLinkCloseReason.bridgeUnsupported(.noEncryption).isRetryable)
            XCTAssertTrue(BridgeLinkCloseReason.bridgeUnsupported(.noEncryption).requiresConfigurationChange)
        }
        // A pairing connection: no PAIR_REQUEST either, and the same failure (not a pairing failure).
        let h = Harness(config: Harness.defaultConfig(psk: nil), bridge: bridge {
            $0.encryptionSupported = false
            $0.pairingSupported = true
            $0.pairingWindowOpen = true
        })
        h.reconnectPolicy = ReconnectPolicy()
        h.connect(pairing: X25519KeyAgreement())
        XCTAssertEqual(h.linkCloseReasons, [.bridgeUnsupported(.noEncryption)])
        XCTAssertEqual(h.writes.map(\.hex), [hello], "exactly the HELLO frame — no PAIR_REQUEST, no ERROR")
        XCTAssertEqual(h.bridge.pairRequestsReceived, 0)
        XCTAssertNotNil(h.stoppedReason)
        XCTAssertNil(h.engine.configuration.psk, "nothing stored")
    }

    /// A bridge built without authentication never encrypts; it is refused on a pairing connection too, and also when
    /// its HELLO_ACK claims ENCRYPTED anyway (§4.6 forbids that combination; the bridge is unusable either way): the
    /// same non-retryable refusal, not a protocol error with a retry.
    func testBridgeWithAuthenticationDisabledIsRefused() {
        for claimsEncrypted in [false, true] {
            let b = bridge {
                $0.authRequired = false
                $0.pairingSupported = true
                $0.pairingWindowOpen = true
                if claimsEncrypted { $0.helloAckFlagsOverride = HelloAckMessage.flagEncrypted }
            }
            for pairing in [false, true] {
                let label = "ENCRYPTED \(claimsEncrypted), pairing \(pairing)"
                let h = Harness(config: Harness.defaultConfig(psk: pairing ? nil : Fixed.psk), bridge: b)
                h.reconnectPolicy = ReconnectPolicy()
                h.connect(pairing: pairing ? X25519KeyAgreement() : nil)
                XCTAssertEqual(h.bridge.helloAckFlagsSent, claimsEncrypted ? HelloAckMessage.flagEncrypted : 0, label)
                XCTAssertEqual(h.linkCloseReasons, [.bridgeUnsupported(.authenticationDisabled)], label)
                XCTAssertEqual(h.writes.map(\.hex), [hello], "\(label): exactly the HELLO frame — no AUTH, no ERROR")
                XCTAssertTrue(h.bridge.errorsReceived.isEmpty, label)
                XCTAssertEqual(h.bridge.pairRequestsReceived, 0, label)
                XCTAssertEqual(h.stoppedReason, .bridgeUnsupported(.authenticationDisabled), label)
                XCTAssertNil(h.reconnectAt, label)
            }
        }
        XCTAssertEqual(BridgeLinkCloseReason.bridgeUnsupported(.authenticationDisabled).description,
                       "This bridge was built without authentication and cannot be used.")
    }

    /// The one recovery connection with the pending key of an interrupted pairing is refused like any other connection
    /// by a bridge this Host cannot use: exactly the HELLO frame (no AUTH, no ERROR), not retried, nothing promoted, the
    /// stored key kept and the pending key gone (one try only).
    func testPendingPairingKeyConnectionIsRefusedLikeAnyOther() throws {
        let vector = try pairingVector()
        for refusal in [BridgeUnsupportedReason.noEncryption, .authenticationDisabled] {
            let b = bridge {
                $0.pairingSupported = true
                $0.pairingWindowOpen = true
                $0.pairingPrivateKey = vector["bridge_private_key"]?.bytes
                $0.dropAuthOkAfterPairing = true
            }
            let h = Harness(bridge: b)
            h.connect(pairing: X25519KeyAgreement(fixedPrivateKey: try XCTUnwrap(vector["host_private_key"]?.bytes)))
            XCTAssertTrue(h.engine.hasPendingPairingKey, "\(refusal)")
            // What answers now cannot be used: firmware without §4.6, or a build without authentication.
            h.bridge.config.dropAuthOkAfterPairing = false
            switch refusal {
            case .noEncryption: h.bridge.config.encryptionSupported = false
            case .authenticationDisabled: h.bridge.config.authRequired = false
            }
            let earlierWrites = h.writes.count
            h.clearEvents()
            h.reconnectPolicy = ReconnectPolicy()
            h.connect(usingPendingPairingKey: true)
            XCTAssertEqual(h.linkCloseReasons, [.bridgeUnsupported(refusal)], "\(refusal)")
            XCTAssertEqual(h.writes.dropFirst(earlierWrites).map(\.hex), [hello], "\(refusal): exactly the HELLO frame")
            XCTAssertEqual(h.bridge.wireReceived.hex, hello, "\(refusal)")
            XCTAssertEqual(h.stoppedReason, .bridgeUnsupported(refusal), "\(refusal): not retried")
            XCTAssertNil(h.reconnectAt, "\(refusal)")
            XCTAssertFalse(h.events.contains { if case .paired = $0 { return true } else { return false } }, "\(refusal)")
            XCTAssertFalse(h.engine.hasPendingPairingKey, "\(refusal): one try only")
            XCTAssertEqual(h.engine.configuration.psk, Fixed.psk, "\(refusal): stored key kept")
        }
    }

    /// ERROR(ENCRYPTION_REQUIRED) can only mean the bridge did not see our HELLO as sent: reported as such, not retried.
    func testEncryptionRequiredErrorMeansTheHelloWasAltered() {
        let m = ManualLink()
        m.connect()
        m.receive(.error(BridgeErrorMessage(code: .encryptionRequired, message: "this bridge only accepts encrypted sessions")))
        guard case .bridgeError(let e)? = m.linkClosed else { return XCTFail("\(String(describing: m.linkClosed))") }
        XCTAssertEqual(e.code, .encryptionRequired)
        XCTAssertEqual(e.code.name, "ENCRYPTION_REQUIRED")
        XCTAssertFalse(m.linkClosed!.isRetryable)
        XCTAssertTrue(m.linkClosed!.description.contains("this app always does"))
        XCTAssertTrue(m.linkClosed!.description.contains("ENCRYPTION_REQUIRED"))
        XCTAssertTrue(m.written(.error).isEmpty, "no ERROR in answer to the bridge's ERROR")
        var p = ReconnectPolicy()
        XCTAssertEqual(p.decide(after: m.linkClosed!), .stop(m.linkClosed!))
    }

    /// Every combination of HELLO_ACK ENCRYPTED × AUTH_REQUIRED, and ENCRYPTED although HELLO did not request it.
    func testEveryNegotiationCombination() {
        for encrypted in [false, true] {
            for auth in [false, true] {
                let label = "ENCRYPTED=\(encrypted) AUTH_REQUIRED=\(auth)"
                let m = ManualLink()
                m.connect()
                m.receive(.helloAck(ManualLink.helloAck(auth: auth, encrypted: encrypted)))
                let auths = m.written(.auth).count
                switch (encrypted, auth) {
                case (_, false):
                    // No authentication — also with ENCRYPTED, which §4.6 forbids then: the bridge is unusable either
                    // way, so the same non-retryable refusal with exactly the HELLO frame written (no ERROR).
                    XCTAssertEqual(m.linkClosed, .bridgeUnsupported(.authenticationDisabled), label)
                    XCTAssertFalse(m.linkClosed!.isRetryable, label)
                    XCTAssertEqual(m.rawWrites.map(\.hex), [hello], label)
                case (false, true):
                    XCTAssertEqual(m.linkClosed, .bridgeUnsupported(.noEncryption), label)
                    XCTAssertEqual(m.rawWrites.map(\.hex), [hello], label)
                case (true, true):
                    XCTAssertNil(m.linkClosed, label)
                    XCTAssertEqual(auths, 1, label)
                    XCTAssertEqual(m.engine.maxPayload, 4080, label)
                }
            }
        }
        // ENCRYPTED that answers no request (only reachable with a test override of HELLO.flags).
        let m = ManualLink()
        m.engine.helloFlagsOverrideForTesting = 0
        m.connect()
        m.receive(.helloAck(ManualLink.helloAck()))
        guard case .protocolViolation(let why)? = m.linkClosed else { return XCTFail("\(String(describing: m.linkClosed))") }
        XCTAssertTrue(why.contains("without the HELLO request"))
        XCTAssertTrue(m.written(.auth).isEmpty)
    }

    // MARK: - Encrypted sessions

    /// A full session against the test bridge: handshake, Status Body, commands, PING, the heartbeat, DATA both ways
    /// (host DATA split at 4080). After AUTH no host frame is in clear, after AUTH_OK no bridge frame; nothing
    /// recognisable is on the wire in either direction.
    func testFullEncryptedSessionHasNoPlaintextOnTheWire() throws {
        let h = Harness(bridge: bridge())
        h.connect()
        XCTAssertEqual(h.engine.phase, .ready)
        XCTAssertTrue(h.bridge.encrypted)
        XCTAssertEqual(h.engine.maxPayload, 4080)
        // The Status Body arrived (BRIDGE_READY, then GET_STATUS) — decrypted on our side only.
        let readyStatus = try XCTUnwrap(h.engine.state.lastStatus)
        var status: BridgeStatusBody?
        h.engine.getStatus(now: h.now) { status = try? $0.get() }
        var bonds: Result<[BondEntry], BridgeCommandError>?
        h.engine.listBonds(now: h.now) { bonds = $0 }
        var pong: Data?
        h.engine.ping(payload: Data([1, 2, 3]), now: h.now) { pong = try? $0.get() }
        h.pump()
        XCTAssertEqual(status?.localAddress, readyStatus.localAddress)
        XCTAssertEqual(try bonds?.get(), [BondEntry(address: Fixed.phone, linkKeyType: 7)])
        XCTAssertEqual(pong, Data([1, 2, 3]))
        // DATA both ways.
        h.bridge.phoneConnectIn()
        h.pump()
        let sid = try XCTUnwrap(h.engine.currentSession?.sessionID)
        let upstream = hostMarker + (0..<10_000).map { UInt8(truncatingIfNeeded: $0) }
        let before = h.bridge.received.count
        XCTAssertTrue(h.engine.send(Data(upstream), now: h.now).wasQueued)
        h.pump()
        XCTAssertEqual(h.bridge.phoneReceived, upstream)
        XCTAssertEqual(h.bridge.received[before...].filter { $0.type == .data }.map(\.payload.count), [4080, 4080, 1867])
        let downstream = phoneMarker + [UInt8](repeating: 0x33, count: 2500)
        h.bridge.phoneSend(downstream)
        h.pump()
        XCTAssertEqual(h.received[sid], downstream)
        let pingsBefore = h.sentFrames(ofType: .ping).count
        h.advance(by: 16)   // heartbeats (PING / PONG) sealed as well
        XCTAssertGreaterThan(h.sentFrames(ofType: .ping).count, pingsBefore)
        XCTAssertEqual(h.engine.phase, .ready)
        XCTAssertEqual(h.bridge.decryptFailures, 0)
        XCTAssertEqual(h.unopenedHostFrames, 0)
        // Nothing recognisable on the wire, in either direction.
        XCTAssertFalse(contains(h.writes, hostMarker), "host DATA in clear on the wire")
        XCTAssertFalse(contains(h.bridgeWire, phoneMarker), "phone DATA in clear on the wire")
        XCTAssertFalse(contains(h.bridgeWire, Array(readyStatus.encodeBody().prefix(40))), "Status Body in clear on the wire")
        // Host → Bridge: HELLO and AUTH in clear, every later frame sealed (wire = plaintext + 16, and it opened).
        let wire = h.wireFrames
        let auth = try XCTUnwrap(wire.firstIndex { $0.type == .auth })
        XCTAssertEqual(auth, 1)
        XCTAssertEqual(wire[auth].payload.count, 32, "AUTH in clear")
        XCTAssertEqual(UInt64(wire.count - auth - 1), h.bridge.rxCipher?.counter)
        let plain = h.sentFrames
        XCTAssertEqual(plain.count, wire.count)
        for (w, p) in zip(wire[(auth + 1)...], plain[(auth + 1)...]) {
            XCTAssertEqual(w.type, p.type)
            XCTAssertEqual(w.payload.count, p.payload.count + 16)
            if !p.payload.isEmpty { XCTAssertNotEqual(w.payload.prefix(p.payload.count), p.payload, "\(p.type) in clear") }
        }
        // Bridge → Host: HELLO_ACK and AUTH_OK in clear, everything after sealed (the engine opened every one).
        var d = BridgeFrameDecoder()
        let bridgeFrames = h.bridgeWire.flatMap { d.feed($0).frames }
        XCTAssertEqual(bridgeFrames.prefix(2).map(\.type), [.helloAck, .authOk])
        XCTAssertEqual(UInt64(bridgeFrames.count - 2), h.bridge.txCipher?.counter)
        XCTAssertGreaterThan(h.engine.counters.framesReceived, 2)
        // Session end: keys gone.
        h.engine.close(now: h.now)
        h.pump()
        XCTAssertEqual(h.engine.phase, .disconnected)
    }

    /// DATA is split at 4080 (wire length ≤ 4096): 0 is rejected, 1, 4080, 4081 (→ 4080 + 1), 8161 (→ 4080 + 4080 + 1).
    func testDataIsSplitAt4080() throws {
        let h = Harness()
        h.connect()
        h.bridge.phoneConnectIn()
        h.pump()
        XCTAssertEqual(h.engine.send(Data(), now: h.now), .rejected(.empty))
        for (size, expected) in [(1, [1]), (4080, [4080]), (4081, [4080, 1]), (8161, [4080, 4080, 1])] {
            let before = h.bridge.received.count
            let writesBefore = h.writes.count
            XCTAssertTrue(h.engine.send(Data(repeating: 0x42, count: size), now: h.now).wasQueued, "\(size)")
            h.pump()
            let data = h.bridge.received[before...].filter { $0.type == .data }
            XCTAssertEqual(data.map(\.payload.count), expected, "\(size)")
            var d = BridgeFrameDecoder()
            _ = d.feed(h.writes[..<writesBefore].reduce(Data(), +))
            let wire = h.writes[writesBefore...].flatMap { d.feed($0).frames }.filter { $0.type == .data }
            XCTAssertEqual(wire.map(\.payload.count), expected.map { $0 + 16 }, "\(size): wire lengths")
            XCTAssertLessThanOrEqual(wire.map(\.payload.count).max() ?? 0, 4096)
        }
        XCTAssertEqual(h.bridge.decryptFailures, 0)
        // A bridge announcing a smaller max_payload: its limit less the tag.
        let small = Harness(bridge: bridge { $0.maxPayload = 1024 })
        small.connect()
        XCTAssertEqual(small.engine.maxPayload, 1008)
    }

    /// §4.5 + §4.6: the pairing connection's session keys come from the PSK it derived (the bridge derives its keys from
    /// the new PSK; frames only verify if ours came from the same one); the next (normal) connection uses the stored key
    /// and is encrypted too.
    func testPairingThenEncrypted() throws {
        let vector = try pairingVector()
        let b = bridge {
            $0.pairingSupported = true
            $0.pairingWindowOpen = true
            $0.pairingPrivateKey = vector["bridge_private_key"]?.bytes
        }
        let h = Harness(config: Harness.defaultConfig(psk: nil), bridge: b)
        h.connect(pairing: X25519KeyAgreement(fixedPrivateKey: try XCTUnwrap(vector["host_private_key"]?.bytes)))
        XCTAssertEqual(h.engine.phase, .ready)
        XCTAssertTrue(h.bridge.encrypted)
        XCTAssertEqual(h.sentFrames.prefix(3).map(\.type), [.hello, .pairRequest, .auth], "the handshake in clear")
        XCTAssertTrue(h.events.contains(.paired(BridgePairedKey(psk: try XCTUnwrap(vector["psk"]?.string)))))
        XCTAssertEqual(h.engine.configuration.psk, vector["psk"]?.string)
        var pong: Data?
        h.engine.ping(payload: Data([9]), now: h.now) { pong = try? $0.get() }
        h.pump()
        XCTAssertEqual(pong, Data([9]))
        XCTAssertEqual(h.bridge.decryptFailures, 0)
        XCTAssertEqual(h.unopenedHostFrames, 0)
        h.engine.close(now: h.now)
        h.pump()
        h.connect()
        XCTAssertEqual(h.engine.phase, .ready)
        XCTAssertTrue(h.bridge.encrypted)
        XCTAssertEqual(h.bridge.pairRequestsReceived, 0)
        XCTAssertEqual(h.bridge.decryptFailures, 0)
    }

    /// `BridgeFrameCipher` never prints its key (string, debug string, dump).
    func testFrameCipherOutputHasNoKeyBytes() {
        let key = (0..<32).map { UInt8(0xA0 + $0 % 7) }
        let cipher = BridgeFrameCipher(key: key)
        var dumped = ""
        dump(cipher, to: &dumped)
        let outputs = [String(describing: cipher), String(reflecting: cipher), dumped]
        let hex = key.map { String(format: "%02x", $0) }.joined()
        for text in outputs {
            XCTAssertTrue(text.contains("<redacted>"))
            XCTAssertFalse(text.contains(hex))
            XCTAssertFalse(text.contains(key.map(String.init).joined(separator: ", ")))
            XCTAssertFalse(text.contains("\(key)"))
        }
    }

    /// The pending key of a pairing whose AUTH_OK was lost: the one recovery connection authenticates — and derives the
    /// session keys — with it.
    func testPendingPairingKeyRecoveryIsEncrypted() throws {
        let vector = try pairingVector()
        let b = bridge {
            $0.pairingSupported = true
            $0.pairingWindowOpen = true
            $0.pairingPrivateKey = vector["bridge_private_key"]?.bytes
            $0.dropAuthOkAfterPairing = true
        }
        let h = Harness(bridge: b)
        h.connect(pairing: X25519KeyAgreement(fixedPrivateKey: try XCTUnwrap(vector["host_private_key"]?.bytes)))
        XCTAssertTrue(h.engine.hasPendingPairingKey)
        XCTAssertEqual(h.engine.configuration.psk, Fixed.psk)
        h.bridge.config.dropAuthOkAfterPairing = false
        h.clearEvents()
        h.connect(usingPendingPairingKey: true)
        XCTAssertEqual(h.engine.phase, .ready)
        XCTAssertTrue(h.bridge.encrypted)
        XCTAssertEqual(h.engine.configuration.psk, vector["psk"]?.string)
        XCTAssertTrue(h.events.contains(.paired(BridgePairedKey(psk: try XCTUnwrap(vector["psk"]?.string)))))
        h.engine.getStatus(now: h.now)
        h.pump()
        XCTAssertEqual(h.bridge.decryptFailures, 0)
        XCTAssertEqual(h.unopenedHostFrames, 0)
        XCTAssertEqual(h.engine.phase, .ready)
    }

    // MARK: - Decrypt failures

    func testTamperedFrameIsNotActedOnAndEndsTheLinkWithASealedError() throws {
        for tamper in ["tag", "header", "ciphertext", "clear frame", "replay", "short"] {
            let m = ManualLink()
            m.handshake()   // BRIDGE_READY took the bridge's counter 0
            m.receive(.response(id: 99, BridgeResponse(status: .ok)))   // counter 1
            let tx = try XCTUnwrap(m.bridgeSealer)
            let opened = BridgeMessage.event(.rfcommOpened(RfcommOpenedEvent(sessionID: 5, address: Fixed.phone, channel: 1,
                                                                             direction: .incoming, mtu: 990))).frame()
            var wire: [UInt8]
            switch tamper {
            case "tag": wire = [UInt8](tx.seal(opened)!); wire[wire.count - 1] ^= 1
            case "header": wire = [UInt8](tx.seal(opened)!); wire[3] ^= 0x80   // the flags byte is AAD
            case "ciphertext": wire = [UInt8](tx.seal(opened)!); wire[10] ^= 4
            case "clear frame": wire = [UInt8](opened.encoded())
            case "replay": wire = [UInt8](BridgeFrameCipher(key: try XCTUnwrap(m.sessionKeys()).bridgeToHost)
                .seal(opened)!)   // genuine, but counter 0 again
            default: wire = [0x45, 0x42, 0x46, 0, 0, 0, 0, 15] + [UInt8](repeating: 0, count: 15)
            }
            m.clear()
            m.receiveWire(wire)
            guard case .decryptFailed(let why)? = m.linkClosed else { return XCTFail("\(tamper): \(String(describing: m.linkClosed))") }
            let expected: BridgeDecryptError
            switch tamper {
            case "short": expected = .tooShort(wireLength: 15)
            case "clear frame": expected = .tooShort(wireLength: opened.payload.count)   // RFCOMM_OPENED: 12 bytes
            default: expected = .authenticationFailed
            }
            XCTAssertEqual(why, expected, tamper)
            XCTAssertNil(m.engine.currentSession, "\(tamper): the frame was acted on")
            XCTAssertFalse(m.events.contains { if case .sessionOpened = $0 { return true } else { return false } }, tamper)
            XCTAssertTrue(m.linkClosed?.isRetryable == true, tamper)
            XCTAssertTrue(m.linkClosed?.isDecryptFailure == true, tamper)
            // The ERROR(DECRYPT_FAILED) is sealed: it opens with the host's next counter (0: nothing else was sent).
            XCTAssertEqual(m.written.map(\.type), [.error], tamper)
            XCTAssertEqual(m.unopenedHostFrames, 0, tamper)
            XCTAssertEqual(m.hostOpener?.counter, 1, tamper)
            XCTAssertEqual(try BridgeErrorMessage(body: [UInt8](try XCTUnwrap(m.written.last).payload)).code, .decryptFailed)
            XCTAssertEqual(try BridgeErrorMessage(body: [UInt8](try XCTUnwrap(m.written.last).payload)).message,
                           "frame does not verify")
        }
    }

    /// Frames after the failing one in the same read are not processed, even one that would verify at the position
    /// the failed frame took (the engine's counter did not advance).
    func testNothingAfterAFailedFrameIsProcessed() throws {
        let m = ManualLink()
        m.handshake()
        var bad = [UInt8](try XCTUnwrap(m.bridgeSealer?.seal(BridgeMessage.response(id: 1, BridgeResponse(status: .ok)).frame())))
        bad[bad.count - 2] ^= 0x10   // counter 1, does not verify
        let second = BridgeFrameCipher(key: try XCTUnwrap(m.sessionKeys()).bridgeToHost)
        _ = second.seal(BridgeMessage.event(.bridgeReady(ManualLink.status())).frame())   // counter 0
        let opened = BridgeMessage.event(.rfcommOpened(RfcommOpenedEvent(sessionID: 5, address: Fixed.phone, channel: 1,
                                                                         direction: .incoming, mtu: 990))).frame()
        let good = [UInt8](try XCTUnwrap(second.seal(opened)))   // counter 1: would verify
        m.receiveWire(bad + good)
        XCTAssertNil(m.engine.currentSession)
        guard case .decryptFailed? = m.linkClosed else { return XCTFail() }
    }

    func testBridgeDecryptFailedErrorIsReportedAndRetriedBoundedly() throws {
        let m = ManualLink()
        m.handshake()
        m.receive(.error(BridgeErrorMessage(code: .decryptFailed, message: "frame does not verify")))   // sealed
        guard case .bridgeError(let e)? = m.linkClosed else { return XCTFail("\(String(describing: m.linkClosed))") }
        XCTAssertEqual(e.code, .decryptFailed)
        XCTAssertTrue(m.linkClosed!.isRetryable)
        XCTAssertTrue(m.linkClosed!.isDecryptFailure)
        XCTAssertTrue(m.linkClosed!.description.contains("DECRYPT_FAILED"))
        XCTAssertTrue(m.written(.error).isEmpty, "no ERROR in answer to the bridge's ERROR")
    }

    func testReconnectPolicyStopsAfterThreeDecryptFailuresInARow() {
        var p = ReconnectPolicy()
        let local = BridgeLinkCloseReason.decryptFailed(.authenticationFailed)
        let remote = BridgeLinkCloseReason.bridgeError(BridgeErrorMessage(code: .decryptFailed))
        guard case .retry = p.decide(after: local), case .retry = p.decide(after: remote) else { return XCTFail() }
        p.linkReady()   // a READY in between does not reset the count
        XCTAssertEqual(p.decide(after: local), .stop(local))
        // Another kind of link end, a failed connect or the user's Connect start over.
        var q = ReconnectPolicy()
        _ = q.decide(after: local); _ = q.decide(after: local)
        _ = q.decide(after: .transportLost(nil))
        guard case .retry = q.decide(after: local), case .retry = q.decide(after: local) else { return XCTFail() }
        q.reset()
        guard case .retry = q.decide(after: local) else { return XCTFail() }
        _ = q.decide(after: nil)
        guard case .retry = q.decide(after: local), case .retry = q.decide(after: local) else { return XCTFail() }
        XCTAssertEqual(q.decide(after: local), .stop(local))
    }

    /// A path that corrupts a frame after every handshake: each connection reaches READY, then fails; the harness
    /// reconnects with the policy, which stops at the third decrypt failure in a row.
    func testDecryptFailuresStopReconnectingThroughTheHarness() {
        let h = Harness()
        h.reconnectPolicy = ReconnectPolicy()
        h.connect()
        for _ in 0..<5 {
            XCTAssertEqual(h.engine.phase, .ready)
            h.bridge.sendRaw([0x45, 0x42, 0x41, 0, 0, 0, 0, 3, 1, 2, 3])   // too short for a sealed frame
            h.pump()
            if h.stoppedReason != nil { break }
            h.advance(by: 6)   // the scheduled reconnect
        }
        XCTAssertEqual(h.stoppedReason, .decryptFailed(.tooShort(wireLength: 3)))
        XCTAssertEqual(h.linkCloseReasons.filter(\.isDecryptFailure).count, 3)
        XCTAssertEqual(h.bridge.errorsReceived.last?.code, .decryptFailed, "the bridge got our sealed ERROR")
    }

    func testCodecFlagsAndErrorCodes() throws {
        let hello = HelloMessage(minVersion: 1, maxVersion: 1, clientNonce: Fixed.clientNonce, name: "py", flags: 0x81)
        let decoded = try HelloMessage(body: hello.encodeBody())
        XCTAssertEqual(decoded.flags, 0x81, "unknown bits kept as on the wire")
        XCTAssertTrue(decoded.requestsEncryption)
        XCTAssertEqual(hello.encodeBody()[6], 0x81)
        XCTAssertEqual(hello.encodeBody()[7], 0x00)
        XCTAssertTrue(HelloAckMessage(version: 1, flags: 0x8B, maxPayload: 4096, idleTimeoutSeconds: 0,
                                      firmwareVersion: .init(0, 1, 0), serverNonce: Fixed.serverNonce, name: "").encrypted)
        XCTAssertEqual(BridgeErrorCode.encryptionRequired.rawValue, 0x010B)
        XCTAssertEqual(BridgeErrorCode.decryptFailed.rawValue, 0x010C)
        XCTAssertEqual(BridgeErrorCode.decryptFailed.name, "DECRYPT_FAILED")
        XCTAssertTrue(BridgeErrorCode.encryptionRequired.isFatal)
        XCTAssertFalse(BridgeErrorCode.encryptionRequired.isRetryable)
        XCTAssertTrue(BridgeErrorCode.decryptFailed.isRetryable)
        XCTAssertEqual(BridgeSessionEncryption.maxPlaintextPayload, 4080)
        for reason in [BridgeUnsupportedReason.noEncryption, .authenticationDisabled] {
            XCTAssertFalse(BridgeLinkCloseReason.bridgeUnsupported(reason).isRetryable)
            XCTAssertTrue(BridgeBLESelector.excludes(after: .bridgeUnsupported(reason)))
        }
        XCTAssertFalse(BridgeBLESelector.excludes(after: .decryptFailed(.authenticationFailed)))
    }

    // MARK: - Counters

    /// Counters on the wire stay gap-free and unique: frames dropped from the queue before being handed out (session
    /// close, a request timing out behind a stuck write) take none, the heartbeat's frames take theirs in order, many
    /// frames in a row, and the final ERROR takes the next one. The test bridge opens every frame with its own
    /// sequential counter, so any gap or reuse would show as a decrypt failure there.
    func testCountersStayContiguousAcrossDropsAndTheFinalError() throws {
        let h = Harness()
        h.connect()
        h.bridge.phoneConnectIn()
        h.pump()
        h.autoCompleteWrites = false
        for i in 0..<40 { h.engine.send(Data(repeating: UInt8(i), count: 3000), now: h.now) }
        h.pump()   // one write in flight, the rest queued
        XCTAssertGreaterThan(h.engine.dataBacklogBytes, 0)
        h.bridge.phoneClose()   // RFCOMM_CLOSED → queued DATA of the session is dropped before hand-out
        h.pump()
        XCTAssertEqual(h.engine.dataBacklogBytes, 0)
        var timedOut = false
        h.engine.sendCommand(.getStatus, now: h.now, timeout: 1) { if case .failure(.timeout) = $0 { timedOut = true } }
        h.advance(by: 3)   // the queued GET_STATUS times out and is withdrawn; heartbeat PINGs queue meanwhile
        XCTAssertTrue(timedOut)
        h.autoCompleteWrites = true
        h.completeWrite()
        h.pump()
        for i in 0..<300 { h.engine.ping(payload: Data([UInt8(truncatingIfNeeded: i)]), now: h.now); h.pump() }
        XCTAssertEqual(h.bridge.decryptFailures, 0)
        XCTAssertEqual(h.engine.phase, .ready)
        let frames = h.wireFrames
        let auth = try XCTUnwrap(frames.firstIndex { $0.type == .auth })
        XCTAssertGreaterThan(frames.count - auth - 1, 300)
        XCTAssertEqual(h.bridge.rxCipher?.counter, UInt64(frames.count - auth - 1), "every frame on the wire, in order")
        XCTAssertFalse(h.bridge.received.contains { $0.type == .getStatus }, "the withdrawn GET_STATUS never went out")
        // The final ERROR: a framing error from the bridge's side makes the host send ERROR(BAD_MAGIC) — sealed with the
        // next counter (the bridge opens it).
        let before = h.bridge.rxCipher?.counter
        h.bridge.sendRaw([0x00, 0x01])
        h.pump()
        XCTAssertEqual(h.bridge.errorsReceived.last?.code, .badMagic)
        XCTAssertEqual(h.bridge.rxCipher?.counter, before.map { $0 + 1 })
        XCTAssertEqual(h.bridge.decryptFailures, 0)
    }

    /// The final ERROR before AUTH went out stays in clear (the Host sends nothing sealed before AUTH); after AUTH it is
    /// sealed.
    func testErrorBeforeAuthIsInClearAndErrorAfterAuthIsSealed() throws {
        let m = ManualLink()
        m.autoComplete = false
        m.connect()   // HELLO in flight
        m.receive(.helloAck(ManualLink.helloAck()))   // keys derived, AUTH queued behind the HELLO write
        m.receiveWire([0x00])   // BAD_MAGIC before AUTH was handed out: AUTH dropped, ERROR in clear
        m.completeWrite()
        var d = BridgeFrameDecoder()
        let frames = m.rawWrites.flatMap { d.feed($0).frames }
        XCTAssertEqual(frames.map(\.type), [.hello, .error])
        XCTAssertEqual(try BridgeErrorMessage(body: [UInt8](frames[1].payload)).code, .badMagic, "readable: in clear")
        // After AUTH: sealed.
        let link = ManualLink()
        link.handshake()
        link.clear()
        link.receiveWire([0x00])
        XCTAssertEqual(link.written.map(\.type), [.error])
        XCTAssertEqual(link.hostOpener?.counter, 1, "opened with the host's key")
        XCTAssertEqual(link.unopenedHostFrames, 0)
    }
}
