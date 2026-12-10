// SPDX-License-Identifier: GPL-3.0-or-later
//
// Points of the revised BRIDGE_PROTOCOL.md and of the ESP32 firmware's hardware findings that
// are not covered elsewhere: §3 RESPONSE-before-events order, §4 nothing before BRIDGE_READY, §5.6 pairing
// mode closes outside WORKING, all-zero local_addr is "unknown".
import Foundation
import XCTest
@testable import ESPBridge

final class SpecRevisionTests: XCTestCase {
    private func autoConfig() -> BridgeClientConfiguration {
        var c = Harness.defaultConfig(autoConnect: true)
        c.autoConnect.phoneAddress = Fixed.phone
        c.autoConnect.initialDelay = 0
        c.autoConnect.retryDelay = 3
        return c
    }

    /// §3: the events a command causes always come after its RESPONSE, typically in the same read. That
    /// order must give exactly one outcome per attempt (the reversed order is tolerated elsewhere:
    /// `testOutcomeOvertakingResponseDoesNotRegress`).
    func testResponseThenOutcomeInOneRead() {
        let m = ManualLink(config: autoConfig())
        m.handshake()
        XCTAssertEqual(m.written(.rfcommConnect).count, 1)
        m.receive(.response(id: m.lastID(.rfcommConnect)!, BridgeResponse(status: .ok)),
                  .event(.rfcommConnectFailed(RfcommConnectFailedEvent(address: Fixed.phone, error: .btError, btStatus: 0x04,
                                                                       stage: .sdpQuery))))
        XCTAssertEqual(m.engine.rfcommState, .idle)
        XCTAssertEqual(m.engine.autoConnectStatus, .waitingToRetry(until: m.now + 3, failures: 1), "counted once")
        m.advance(by: 3)
        XCTAssertEqual(m.written(.rfcommConnect).count, 2)
        m.receive(.response(id: m.lastID(.rfcommConnect)!, BridgeResponse(status: .ok)),
                  .event(.aclConnected(ACLConnectedEvent(address: Fixed.phone, direction: .outgoing))),
                  .event(.rfcommOpened(RfcommOpenedEvent(sessionID: 4, address: Fixed.phone, channel: 2,
                                                         direction: .outgoing, mtu: 990))))
        XCTAssertEqual(m.engine.currentSession?.sessionID, 4)
        let states = m.events.compactMap { if case .rfcommStateChanged(let s) = $0 { return s } else { return nil } }
        XCTAssertEqual(states.suffix(2), [.connecting(Fixed.phone), .open(m.engine.currentSession!)])
        // RFCOMM_DISCONNECT: RESPONSE, then RFCOMM_CLOSED(HOST_REQUEST).
        var result: Result<Void, BridgeCommandError>?
        m.engine.rfcommDisconnect(now: m.now) { result = $0 }
        m.receive(.response(id: m.lastID(.rfcommDisconnect)!, BridgeResponse(status: .ok)),
                  .event(.rfcommClosed(RfcommClosedEvent(sessionID: 4, reason: .hostRequest))))
        guard case .success? = result else { return XCTFail("\(String(describing: result))") }
        XCTAssertEqual(m.engine.rfcommState, .idle)
    }

    /// §4: the Host must wait for BRIDGE_READY before commands or DATA (earlier frames may be dropped).
    func testNothingButHandshakeIsWrittenBeforeBridgeReady() {
        let m = ManualLink(config: autoConfig())
        m.connect()
        m.receive(.helloAck(ManualLink.helloAck()))
        let mac = BridgeAuth.macBridge(psk: BridgeAuth.pskBytes(Fixed.psk), clientNonce: Fixed.clientNonce,
                                       serverNonce: Fixed.serverNonce)
        m.receive(.authOk(AuthMACBody(mac: mac)))
        XCTAssertEqual(m.engine.phase, .awaitingBridgeReady)
        var command: Result<BridgeStatusBody, BridgeCommandError>?
        var ping: Result<Data, BridgeCommandError>?
        m.engine.getStatus(now: m.now) { command = $0 }
        m.engine.ping(now: m.now) { ping = $0 }
        XCTAssertEqual(m.engine.send(Data([1, 2, 3]), now: m.now), .rejected(.notReady))
        m.engine.retryAutoConnectNow(now: m.now)
        m.advance(by: 4.9)   // heartbeat / auto-connect timers must not fire either
        guard case .failure(.notReady)? = command, case .failure(.notReady)? = ping else {
            return XCTFail("\(String(describing: command)) \(String(describing: ping))")
        }
        XCTAssertEqual(m.written.map(\.type), [.hello, .auth])
        m.receive(event: .bridgeReady(ManualLink.status()))
        XCTAssertEqual(m.written(.rfcommConnect).count, 1, "auto-connect starts once READY")
    }

    /// §5.6: pairing mode closes when the controller leaves WORKING ("discoverable" = pairing mode and WORKING).
    func testPairingModeClosesWhenControllerLeavesWorking() {
        let m = ManualLink(config: Harness.defaultConfig())
        m.handshake(idle: 0, ready: ManualLink.status(flags: [.connectable, .discoverable, .pairingMode]))
        XCTAssertTrue(m.engine.state.pairingMode)
        // Even if a BT_STATE leaving WORKING still carried the bits, they do not survive locally.
        m.receive(event: .btState(BTStateEvent(btState: .error, flags: [.discoverable, .pairingMode, .connectable],
                                               localAddress: .zero, pairingRemainingSeconds: 42)))
        XCTAssertFalse(m.engine.state.pairingMode)
        XCTAssertFalse(m.engine.state.flags.contains(.discoverable))
        XCTAssertTrue(m.engine.state.flags.contains(.connectable))
        XCTAssertEqual(m.engine.state.pairingRemainingSeconds, 0)
        // Back to WORKING: stays off until the Host enables it again (the Bridge reports that via BT_STATE).
        m.receive(event: .btState(BTStateEvent(btState: .working, flags: [.connectable], localAddress: Fixed.bridgeAddr,
                                               pairingRemainingSeconds: 0)))
        XCTAssertFalse(m.engine.state.pairingMode)
        // Same rule for a snapshot.
        let m2 = ManualLink(config: Harness.defaultConfig())
        m2.handshake(idle: 0, ready: ManualLink.status(flags: [.discoverable, .pairingMode], bt: .initializing))
        XCTAssertFalse(m2.engine.state.pairingMode)
        XCTAssertFalse(m2.engine.state.flags.contains(.discoverable))
    }

    /// local_addr is all-zero until bt_state == WORKING: never use it as an address (e.g. for the session's
    /// `localAddress`, which the app puts into iAP2 identification).
    func testAllZeroLocalAddressIsNeverUsed() {
        XCTAssertNil(RfcommSession(sessionID: 1, remoteAddress: Fixed.phone, localAddress: .zero, channel: 1,
                                   direction: .incoming, mtu: 990).localAddress)
        var snapshot = ManualLink.status(bt: .initializing)
        snapshot.localAddress = .zero
        let m = ManualLink(config: Harness.defaultConfig())
        m.handshake(idle: 0, ready: snapshot)
        XCTAssertNil(m.engine.state.localAddress)
        m.receive(event: .rfcommOpened(RfcommOpenedEvent(sessionID: 1, address: Fixed.phone, channel: 1,
                                                         direction: .incoming, mtu: 990)))
        XCTAssertNotNil(m.engine.currentSession)
        XCTAssertNil(m.engine.currentSession?.localAddress)
        // WORKING with the real address, then a controller restart that reports zero again.
        m.receive(event: .btState(BTStateEvent(btState: .working, flags: [.connectable], localAddress: Fixed.bridgeAddr,
                                               pairingRemainingSeconds: 0)))
        XCTAssertEqual(m.engine.state.localAddress, Fixed.bridgeAddr)
        m.receive(event: .btState(BTStateEvent(btState: .initializing, flags: [], localAddress: .zero,
                                               pairingRemainingSeconds: 0)))
        XCTAssertNil(m.engine.state.localAddress)
        // A snapshot that adopts a session while local_addr is zero.
        var withSession = ManualLink.status(sessionID: 9, bt: .initializing)
        withSession.localAddress = .zero
        let m3 = ManualLink(config: Harness.defaultConfig())
        m3.handshake(idle: 0, ready: withSession)
        XCTAssertEqual(m3.engine.currentSession?.sessionID, 9)
        XCTAssertNil(m3.engine.currentSession?.localAddress)
    }
}
