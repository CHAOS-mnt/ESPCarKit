// SPDX-License-Identifier: GPL-3.0-or-later
//
// Handshake (§4), refusal of bridges without authentication, version negotiation, timeouts, fatal ERROR frames (§10),
// framing errors, BRIDGE_READY state rebuild (§6.1, §9.4). Every session is encrypted (§4.6, mandatory).
import Foundation
import XCTest
@testable import ESPBridge

final class EngineHandshakeTests: XCTestCase {
    func testHappyPathWithFixedNoncesIsByteExact() throws {
        let h = Harness()
        h.connect()
        XCTAssertEqual(h.engine.phase, .ready)
        // HELLO is the §11.2 vector (name "py", nonce 00..0f) with the ENCRYPTION request bit (payload byte 6), AUTH the
        // §11.4 frame (the MAC does not cover the flags). Both stay in clear.
        XCTAssertEqual(h.writes[0].hex, "454201000000001b4542524701010100000102030405060708090a0b0c0d0e0f027079")
        XCTAssertEqual(h.writes[1].hex,
                       "454203000000002041918f07af50e245a035fd6d883e312b8da1953c4488c5dea2130a55412587c8")
        XCTAssertEqual(h.writes.count, 2, "nothing else before BRIDGE_READY")
        // The fake bridge's HELLO_ACK is the §11.3 vector plus ENCRYPTED.
        XCTAssertEqual(h.engine.helloAck?.flags, 0x09)
        XCTAssertEqual(h.engine.helloAck?.name, "ESP32 Bridge")
        XCTAssertEqual(h.engine.helloAck?.firmwareVersion.description, "0.1.0")
        XCTAssertEqual(h.engine.effectiveIdleTimeout, 15)
        XCTAssertEqual(h.engine.maxPayload, 4080)
        XCTAssertTrue(h.bridge.encrypted)
        XCTAssertEqual(h.engine.state.localAddress, Fixed.bridgeAddr)
        XCTAssertEqual(h.engine.state.bondCount, 1)
        XCTAssertEqual(h.engine.rfcommState, .idle)
        XCTAssertEqual(h.engine.counters.readyCount, 1)
        let phases = h.events.compactMap { if case .phaseChanged(let p) = $0 { return p } else { return nil } }
        XCTAssertEqual(phases, [.awaitingHelloAck, .awaitingAuthOk, .awaitingBridgeReady, .ready])
        XCTAssertTrue(h.events.contains { if case .ready = $0 { return true } else { return false } })
        XCTAssertNil(h.engine.lastCloseReason)
    }

    func testBridgeRejectsWrongPSK() {
        let h = Harness(config: Harness.defaultConfig(psk: "wrong"))
        h.reconnectPolicy = ReconnectPolicy()
        h.connect()
        XCTAssertEqual(h.engine.phase, .disconnected)
        guard case .bridgeError(let e)? = h.linkCloseReasons.first else { return XCTFail("\(h.linkCloseReasons)") }
        XCTAssertEqual(e.code, .authFailed)
        XCTAssertEqual(e.message, "bad mac")
        XCTAssertFalse(h.linkCloseReasons[0].isRetryable)
        XCTAssertEqual(h.stoppedReason, h.linkCloseReasons[0])
        XCTAssertNil(h.reconnectAt)
    }

    func testBridgeMACMismatchIsRefusedAndReported() {
        var b = FakeBridge.Config()
        b.corruptBridgeMAC = true
        let h = Harness(bridge: b)
        h.connect()
        XCTAssertEqual(h.linkCloseReasons, [.bridgeAuthenticationFailed])
        XCTAssertFalse(BridgeLinkCloseReason.bridgeAuthenticationFailed.isRetryable)
        // The host told the bridge why (best effort ERROR before closing).
        XCTAssertEqual(h.bridge.errorsReceived.map(\.code), [.authFailed])
        XCTAssertEqual(h.engine.counters.errorFramesSent, 1)
        XCTAssertFalse(h.events.contains { if case .ready = $0 { return true } else { return false } })
    }

    func testBridgeReportsUnsupportedVersion() {
        var c = Harness.defaultConfig()
        c.minVersion = 2
        c.maxVersion = 3
        let h = Harness(config: c)
        h.reconnectPolicy = ReconnectPolicy()
        h.connect()
        guard case .bridgeError(let e)? = h.linkCloseReasons.first else { return XCTFail() }
        XCTAssertEqual(e.code, .unsupportedVersion)
        XCTAssertEqual(e.versionRange, 1...1)
        XCTAssertFalse(h.linkCloseReasons[0].isRetryable)
        XCTAssertNotNil(h.stoppedReason)
    }

    func testHelloAckWithVersionOutsideOurRange() {
        let m = ManualLink()
        m.connect()
        m.receive(.helloAck(ManualLink.helloAck(version: 9)))
        XCTAssertEqual(m.linkClosed, .versionMismatch(bridgeVersion: 9))
        XCTAssertFalse(m.linkClosed!.isRetryable)
        let error = try? BridgeErrorMessage(body: [UInt8](m.written(.error).first?.payload ?? Data()))
        XCTAssertEqual(error?.code, .unsupportedVersion)
        XCTAssertEqual(error?.detail, 0x0101)
        XCTAssertTrue(m.written(.auth).isEmpty)
    }

    /// A bridge built without authentication (AUTH_REQUIRED = 0, so it never encrypts) is refused whether or not a PSK
    /// is configured, and also if its HELLO_ACK claims ENCRYPTED anyway: exactly the HELLO frame on the wire (no AUTH,
    /// no ERROR), the typed failure, no automatic retry.
    func testBridgeWithoutAuthenticationIsRefused() {
        let helloHex = "454201000000001b4542524701010100000102030405060708090a0b0c0d0e0f027079"
        for psk in [Fixed.psk, nil] as [String?] {
            for flagsOverride in [nil, HelloAckMessage.flagEncrypted] as [UInt8?] {
                let label = "psk \(String(describing: psk)), HELLO_ACK flags \(String(describing: flagsOverride))"
                var b = FakeBridge.Config()
                b.authRequired = false
                b.helloAckFlagsOverride = flagsOverride
                let h = Harness(config: Harness.defaultConfig(psk: psk), bridge: b)
                h.reconnectPolicy = ReconnectPolicy()
                h.connect()
                XCTAssertEqual(h.linkCloseReasons, [.bridgeUnsupported(.authenticationDisabled)], label)
                XCTAssertEqual(h.writes.map(\.hex), [helloHex], "\(label): exactly the HELLO frame")
                XCTAssertTrue(h.bridge.errorsReceived.isEmpty, label)
                XCTAssertEqual(h.stoppedReason, .bridgeUnsupported(.authenticationDisabled), label)
                XCTAssertNil(h.reconnectAt, label)
                XCTAssertEqual(h.linkCloseReasons.first?.description,
                               "This bridge was built without authentication and cannot be used.")
            }
        }
    }

    func testPSKRequiredButNotConfigured() {
        let h = Harness(config: Harness.defaultConfig(psk: nil))
        h.connect()
        XCTAssertEqual(h.linkCloseReasons, [.pskRequired])
        XCTAssertFalse(BridgeLinkCloseReason.pskRequired.isRetryable)
    }

    func testHandshakeTimeout() {
        let m = ManualLink()
        m.now = 100
        m.connect()
        XCTAssertEqual(m.engine.nextDeadline, 105)
        m.advance(to: 104.9)
        XCTAssertEqual(m.engine.phase, .awaitingHelloAck)
        m.advance(to: 105)
        XCTAssertEqual(m.linkClosed, .handshakeTimeout)
        XCTAssertTrue(m.linkClosed!.isRetryable)
        XCTAssertTrue(m.engine.closeRequested)
        XCTAssertNil(m.engine.nextDeadline)
    }

    func testHandshakeTimeoutCoversTheWholeHandshake() {
        var c = Harness.defaultConfig()
        c.handshakeTimeout = 3
        let m = ManualLink(config: c)
        m.connect()
        m.advance(to: 1)
        m.receive(.helloAck(ManualLink.helloAck()))
        XCTAssertEqual(m.engine.phase, .awaitingAuthOk)
        m.advance(to: 3)
        XCTAssertEqual(m.linkClosed, .handshakeTimeout)
    }

    func testUnexpectedMessageDuringHandshake() {
        let m = ManualLink()
        m.connect()
        m.receive(.data(sessionID: 1, payload: Data([1])))
        guard case .protocolViolation? = m.linkClosed else { return XCTFail("\(String(describing: m.linkClosed))") }
        XCTAssertEqual((try? BridgeErrorMessage(body: [UInt8](m.written(.error)[0].payload)))?.code, .unexpectedMessage)
    }

    func testUnknownTypeDuringHandshakeIsSkipped() {
        let m = ManualLink()
        m.connect()
        m.receive(.unknown(BridgeFrame(type: BridgeMessageType(0x7E), payload: Data([1, 2, 3]))))
        XCTAssertNil(m.linkClosed)
        XCTAssertEqual(m.engine.counters.unknownFrames, 1)
        m.receive(.helloAck(ManualLink.helloAck()))
        XCTAssertEqual(m.engine.phase, .awaitingAuthOk)
    }

    func testMalformedHelloAckAndAuthOk() {
        let m = ManualLink()
        m.connect()
        m.receive(.unknown(BridgeFrame(type: .helloAck, payload: Data(count: 26))))
        guard case .protocolViolation? = m.linkClosed else { return XCTFail() }

        let m2 = ManualLink()
        m2.connect()
        m2.receive(.helloAck(ManualLink.helloAck()))
        m2.receive(.unknown(BridgeFrame(type: .authOk, payload: Data(count: 31))))
        guard case .protocolViolation? = m2.linkClosed else { return XCTFail() }
    }

    func testShortBridgeReadyIsIgnoredThenHandshakeTimesOut() {
        let m = ManualLink()
        m.connect()
        m.receive(.helloAck(ManualLink.helloAck()))
        let mac = BridgeAuth.macBridge(psk: BridgeAuth.pskBytes(Fixed.psk), clientNonce: Fixed.clientNonce,
                                       serverNonce: Fixed.serverNonce)
        m.receive(.authOk(AuthMACBody(mac: mac)))
        m.receive(.unknown(BridgeFrame(type: .bridgeReady, payload: Data(count: 63))))
        XCTAssertEqual(m.engine.phase, .awaitingBridgeReady)
        XCTAssertEqual(m.engine.counters.ignoredFrames, 1)
        m.advance(by: 5)
        XCTAssertEqual(m.linkClosed, .handshakeTimeout)
    }

    func testErrorDuringHandshake() {
        let m = ManualLink()
        m.connect()
        m.receive(.error(BridgeErrorMessage(code: .handshakeTimeout, message: "too slow")))
        XCTAssertEqual(m.linkClosed, .bridgeError(BridgeErrorMessage(code: .handshakeTimeout, message: "too slow")))
        XCTAssertTrue(m.linkClosed!.isRetryable)
        XCTAssertTrue(m.written(.error).isEmpty, "never answer an ERROR with an ERROR")
    }

    /// §2 framing comes before §4.6 opening: a valid (sealed) PONG followed by garbage is BAD_MAGIC, a wire length over
    /// 4096 is FRAME_TOO_LARGE. The final ERROR is sealed (it opens with the host's key).
    func testFramingErrorFromBridgeIsFatal() throws {
        let m = ManualLink()
        m.handshake()
        m.clear()
        let pong = try XCTUnwrap(m.bridgeSealer?.seal(BridgeFrame(type: .pong, id: 1, payload: Data("abcd".utf8))))
        m.receiveWire([UInt8](pong) + hexBytes("4858"))
        guard case .protocolViolation? = m.linkClosed else { return XCTFail() }
        XCTAssertEqual((try? BridgeErrorMessage(body: [UInt8](m.written(.error)[0].payload)))?.code, .badMagic)
        XCTAssertEqual(m.unopenedHostFrames, 0)

        let m2 = ManualLink()
        m2.handshake()
        m2.receiveWire(hexBytes("4542500000031001"))
        XCTAssertEqual((try? BridgeErrorMessage(body: [UInt8](m2.written(.error)[0].payload)))?.code, .frameTooLarge)
        XCTAssertEqual(m2.unopenedHostFrames, 0)
    }

    func testFatalErrorFramesWhileReady() {
        for code in [BridgeErrorCode.sessionReplaced, .idleTimeout, .slowConsumer, .shuttingDown, .authFailed,
                     .unsupportedVersion, BridgeErrorCode(0x01FF)] {
            let m = ManualLink()
            m.handshake()
            m.receive(event: .rfcommOpened(RfcommOpenedEvent(sessionID: 4, address: Fixed.phone, channel: 1,
                                                              direction: .incoming, mtu: 990)))
            var statusResult: Result<BridgeStatusBody, BridgeCommandError>?
            m.engine.getStatus(now: m.now) { statusResult = $0 }
            m.clear()
            m.receive(.error(BridgeErrorMessage(code: code, detail: 7, message: "bye")))
            guard case .bridgeError(let e)? = m.linkClosed else { return XCTFail(code.name) }
            XCTAssertEqual(e.code, code)
            XCTAssertEqual(e.detail, 7)
            XCTAssertEqual(e.message, "bye")
            XCTAssertEqual(m.linkClosed!.isRetryable, code != .authFailed && code != .unsupportedVersion && code != .sessionReplaced,
                           code.name)
            guard case .failure(.linkClosed)? = statusResult else { return XCTFail("\(String(describing: statusResult))") }
            // The open session ends with the link.
            guard case let .sessionClosed(s, reason)? = m.events.first(where: {
                if case .sessionClosed = $0 { return true } else { return false } }) else { return XCTFail() }
            XCTAssertEqual(s.sessionID, 4)
            XCTAssertEqual(reason, .linkClosed(.bridgeError(e)))
            XCTAssertEqual(m.engine.rfcommState, .idle)
            XCTAssertTrue(m.written.isEmpty)
        }
    }

    func testBytesAfterCloseAreIgnored() {
        let m = ManualLink()
        m.handshake()
        m.receive(.error(BridgeErrorMessage(code: .shuttingDown)), .event(.btState(BTStateEvent(
            btState: .off, flags: [], localAddress: .zero, pairingRemainingSeconds: 0))))
        XCTAssertEqual(m.engine.state.btState, .working, "frames after ERROR are not processed")
        m.receive(.pong(id: 1, payload: Data()))
        XCTAssertEqual(m.engine.counters.framesReceived, 4)   // HELLO_ACK, AUTH_OK, BRIDGE_READY, ERROR
    }

    func testBridgeReadyRebuildsStateOnReconnect() {
        let h = Harness()
        h.bridge.config.aclPeer = Fixed.phone
        h.connect()
        let sid = h.bridge.phoneConnectIn()
        h.bridge.send(.pairingConfirmRequest(PairingConfirmRequestEvent(address: Fixed.phone, numericValue: 1, flags: 1)))
        h.pump()
        XCTAssertEqual(h.engine.currentSession?.sessionID, sid)
        XCTAssertNotNil(h.engine.state.pendingPairingConfirm)
        h.clearEvents()

        h.dropTCP()
        XCTAssertEqual(h.linkCloseReasons, [.transportLost("connection reset")])
        XCTAssertEqual(h.closedSessions.first?.1, .linkClosed(.transportLost("connection reset")))
        XCTAssertEqual(h.engine.rfcommState, .idle)
        XCTAssertNil(h.engine.state.pendingPairingConfirm)

        // Reconnect: the bridge closed RFCOMM with the old Host session (§9.3); state comes from the snapshot.
        h.bridge.config.aclPeer = nil
        h.connect()
        XCTAssertEqual(h.engine.phase, .ready)
        XCTAssertEqual(h.engine.rfcommState, .idle)
        XCTAssertNil(h.engine.state.aclPeer)
        XCTAssertEqual(h.engine.counters.connections, 2)
        // DATA tagged with the old session ID is dropped (§8.2).
        h.bridge.send(.data(sessionID: sid, payload: Data([1, 2, 3])))
        h.pump()
        XCTAssertEqual(h.engine.counters.droppedDataBytes, 3)
        XCTAssertTrue(h.received[sid, default: []].isEmpty, "nothing delivered")
    }

    func testSecondBridgeReadyOnSameConnectionResynchronises() {
        let m = ManualLink()
        m.handshake()
        m.receive(event: .rfcommOpened(RfcommOpenedEvent(sessionID: 2, address: Fixed.phone, channel: 1,
                                                          direction: .incoming, mtu: 990)))
        m.clear()
        m.receive(event: .bridgeReady(ManualLink.status(sessionID: 0, acl: Fixed.phone)))
        XCTAssertEqual(m.engine.rfcommState, .idle)
        XCTAssertEqual(m.engine.state.aclPeer, Fixed.phone)
        guard case let .sessionClosed(s, r)? = m.events.first(where: { if case .sessionClosed = $0 { return true } else { return false } })
        else { return XCTFail() }
        XCTAssertEqual(s.sessionID, 2)
        XCTAssertEqual(r, .resynchronized)
    }

    func testSnapshotWithSessionIsAdopted() {
        // §9.4 says a new Host session never inherits an RFCOMM session; if a snapshot lists one anyway,
        // the engine adopts it (and says so) instead of dropping its DATA.
        let m = ManualLink()
        m.handshake(ready: ManualLink.status(sessionID: 9))
        XCTAssertEqual(m.engine.currentSession?.sessionID, 9)
        XCTAssertEqual(m.engine.currentSession?.fromSnapshot, true)
        m.receive(.data(sessionID: 9, payload: Data([7])))
        XCTAssertTrue(m.events.contains(.data(sessionID: 9, Data([7]))))
    }

    func testSnapshotConnectingFlag() {
        let m = ManualLink()
        m.handshake(ready: ManualLink.status(flags: [.connectable, .connecting]))
        XCTAssertEqual(m.engine.rfcommState, .connecting(nil))
    }

    func testLocalCloseIsNotRetried() {
        let m = ManualLink()
        m.handshake()
        m.engine.close(now: m.now)
        XCTAssertEqual(m.linkClosed, .localRequest)
        var p = ReconnectPolicy()
        XCTAssertEqual(p.decide(after: .localRequest), .stop(.localRequest))
        m.engine.transportClosed(now: m.now, error: nil)
        XCTAssertFalse(m.engine.closeRequested)
        XCTAssertEqual(m.engine.lastCloseReason, .localRequest)
    }

    func testConfigurationDescriptionRedactsPSK() {
        let c = BridgeClientConfiguration(psk: "super-secret-token")
        XCTAssertFalse(c.description.contains("super-secret"))
        XCTAssertFalse(String(reflecting: c).contains("super-secret"))
        XCTAssertFalse("\(c)".contains("super-secret"))
        XCTAssertTrue(c.description.contains("<redacted>"))
    }
}
