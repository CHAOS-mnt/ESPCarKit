// SPDX-License-Identifier: GPL-3.0-or-later
//
// Commands (§5): request IDs, correlation, typed results, timeouts, wraparound. Events (§6) and the
// §9.5 RFCOMM session state machine, including duplicate / unexpected events.
import Foundation
import XCTest
@testable import ESPBridge

/// No heartbeat: request IDs are used by commands only.
private func quietConfig() -> BridgeClientConfiguration {
    var c = Harness.defaultConfig()
    c.heartbeatFallbackIdleTimeout = nil
    return c
}

final class EngineCommandTests: XCTestCase {
    func testTypedResultsThroughFakeBridge() {
        let h = Harness()
        h.connect()
        var status: BridgeStatusBody?
        var bonds: [BondEntry]?
        h.engine.getStatus(now: h.now) { status = try? $0.get() }
        h.engine.listBonds(now: h.now) { bonds = try? $0.get() }
        h.pump()
        XCTAssertEqual(status?.name, "ESP32 Bridge")
        XCTAssertEqual(status?.localAddress, Fixed.bridgeAddr)
        XCTAssertEqual(bonds, [BondEntry(address: Fixed.phone, linkKeyType: 7)])
        XCTAssertEqual(h.engine.state.bonds, bonds)
        XCTAssertEqual(h.engine.state.lastStatus, status)
        XCTAssertTrue(h.events.contains(.statusUpdated(status!)))
        XCTAssertTrue(h.events.contains(.bondsUpdated(bonds!)))
    }

    func testEveryCommandEncodesPerSpec() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0)
        m.clear()
        m.engine.getStatus(now: 0)
        m.engine.rfcommConnect(address: Fixed.phone, now: 0)
        m.engine.rfcommConnect(address: addr("11:22:33:44:55:66"), mode: .channel(5), now: 0)
        m.engine.rfcommDisconnect(sessionID: 3, now: 0)
        m.engine.btDisconnect(now: 0)
        m.engine.setPairingMode(enabled: true, hostConfirms: true, timeoutSeconds: 120, now: 0)
        m.engine.setPairingMode(enabled: false, timeoutSeconds: 0, now: 0)
        m.engine.setConnectable(false, now: 0)
        m.engine.replyToPairing(address: Fixed.phone, accept: true, now: 0)
        m.engine.listBonds(now: 0)
        m.engine.deleteBond(address: addr("11:22:33:44:55:66"), now: 0)
        m.engine.clearBonds(now: 0)
        let got = m.written.map { "\($0.type.name) \($0.payload.hex)" }
        XCTAssertEqual(got, [
            "GET_STATUS ",
            "RFCOMM_CONNECT aabbccddeeff010000000000decafadedecadeafdecacafe",
            "RFCOMM_CONNECT 112233445566000500000000000000000000000000000000",
            "RFCOMM_DISCONNECT 0003",
            "BT_DISCONNECT 000000000000",
            "SET_PAIRING_MODE 030078",
            "SET_PAIRING_MODE 000000",
            "SET_CONNECTABLE 00",
            "PAIRING_REPLY aabbccddeeff01",
            "LIST_BONDS ",
            "DELETE_BOND 112233445566",
            "CLEAR_BONDS ",
        ])
        // Request IDs: non-zero, increasing, unique.
        XCTAssertEqual(m.written.map(\.id), Array(1...12))
    }

    func testOutOfOrderResponsesAreCorrelatedById() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0)
        var results: [String] = []
        m.engine.getStatus(now: 0) { r in results.append("status \((try? r.get())?.uptimeSeconds ?? 0)") }
        m.engine.listBonds(now: 0) { r in results.append("bonds \((try? r.get())?.count ?? -1)") }
        m.engine.setConnectable(true, now: 0) { r in
            if case .failure(.failed(let status, _)) = r { results.append("connectable \(status.name)") }
        }
        let ids = m.written.suffix(3).map(\.id)
        var s = ManualLink.status()
        s.uptimeSeconds = 77
        m.receive(.response(id: ids[2], BridgeResponse(status: .busy)),
                  .response(id: ids[0], BridgeResponse(status: .ok, body: s.encodeBody())),
                  .response(id: ids[1], BridgeResponse(status: .ok, body: BondEntry.encodeList([]))))
        XCTAssertEqual(results, ["connectable BUSY", "status 77", "bonds 0"])
        XCTAssertEqual(m.engine.pendingRequestCount, 0)
    }

    func testUnmatchedAndLateResponsesAreIgnored() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0)
        var result: Result<BridgeResponse, BridgeCommandError>?
        let id = m.engine.sendCommand(.getStatus, now: 0, timeout: 2) { result = $0 }!
        m.receive(.response(id: id &+ 100, BridgeResponse(status: .ok)))
        XCTAssertNil(result)
        XCTAssertEqual(m.engine.counters.unmatchedResponses, 1)
        m.advance(to: 1.9)
        XCTAssertNil(result)
        m.advance(to: 2)
        guard case .failure(.timeout)? = result else { return XCTFail("\(String(describing: result))") }
        XCTAssertEqual(m.engine.counters.commandTimeouts, 1)
        // Late response after the timeout: ignored, no second completion.
        result = nil
        m.receive(.response(id: id, BridgeResponse(status: .ok)))
        XCTAssertNil(result)
        XCTAssertEqual(m.engine.counters.unmatchedResponses, 2)
        XCTAssertEqual(m.engine.phase, .ready, "a timed-out command does not kill the link")
    }

    func testRequestIDWrapsToOneAndSkipsPendingIDs() {
        var c = quietConfig()
        c.maxPendingRequests = 4
        let m = ManualLink(config: c)
        m.handshake(idle: 0)
        m.clear()
        // id 1 stays pending through the whole wrap.
        let held = m.engine.sendCommand(.getStatus, now: 0, timeout: 1e9)!
        XCTAssertEqual(held, 1)
        var last: UInt16 = held
        for _ in 0..<(0xFFFF - 1) {
            let id = m.engine.sendCommand(.clearBonds, now: 0)!
            XCTAssertNotEqual(id, 0)
            XCTAssertEqual(id, last + 1)
            last = id
            m.receive(.response(id: id, BridgeResponse(status: .ok)))
        }
        XCTAssertEqual(last, 0xFFFF)
        // 0xFFFF → wraps to 1, which is pending → 2.
        XCTAssertEqual(m.engine.sendCommand(.clearBonds, now: 0), 2)
        XCTAssertFalse(m.written.contains { $0.id == 0 })
    }

    func testTooManyPendingAndNotReady() {
        var c = quietConfig()
        c.maxPendingRequests = 2
        let m = ManualLink(config: c)
        var early: Result<Void, BridgeCommandError>?
        m.engine.setConnectable(true, now: 0) { early = $0 }
        guard case .failure(.notReady)? = early else { return XCTFail() }
        m.handshake(idle: 0)
        m.engine.getStatus(now: 0)
        m.engine.getStatus(now: 0)
        var third: Result<BridgeStatusBody, BridgeCommandError>?
        m.engine.getStatus(now: 0) { third = $0 }
        guard case .failure(.tooManyPending)? = third else { return XCTFail() }
    }

    func testMalformedResponsesAreErrors() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0)
        var raw: Result<BridgeResponse, BridgeCommandError>?
        let id1 = m.engine.sendCommand(.getStatus, now: 0) { raw = $0 }!
        m.receive(.unknown(BridgeFrame(type: .response, id: id1, payload: Data([0, 0, 0]))))
        guard case .failure(.malformedResponse)? = raw else { return XCTFail() }

        var bonds: Result<[BondEntry], BridgeCommandError>?
        m.engine.listBonds(now: 0) { bonds = $0 }
        m.receive(.response(id: m.lastID(.listBonds)!, BridgeResponse(status: .ok, body: hexBytes("02aabbccddeeff07"))))
        guard case .failure(.malformedResponse)? = bonds else { return XCTFail("\(String(describing: bonds))") }

        var status: Result<BridgeStatusBody, BridgeCommandError>?
        m.engine.getStatus(now: 0) { status = $0 }
        m.receive(.response(id: m.lastID(.getStatus)!, BridgeResponse(status: .ok, body: [UInt8](repeating: 0, count: 63))))
        guard case .failure(.malformedResponse)? = status else { return XCTFail() }
        XCTAssertEqual(m.engine.phase, .ready)
    }

    func testStatusErrorsCarryDetail() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0)
        var r: Result<Void, BridgeCommandError>?
        m.engine.rfcommConnect(address: Fixed.phone, now: 0) { r = $0 }
        m.receive(.response(id: m.lastID(.rfcommConnect)!, BridgeResponse(status: .btError, detail: 4)))
        guard case .failure(.failed(status: .btError, detail: 4))? = r else { return XCTFail("\(String(describing: r))") }
        XCTAssertEqual(m.engine.rfcommState, .idle)
    }

    func testInvalidArgumentsAreRefusedLocally() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0)
        m.clear()
        var a: Result<Void, BridgeCommandError>?, b: Result<Void, BridgeCommandError>?, c: Result<Data, BridgeCommandError>?
        m.engine.rfcommConnect(address: .zero, now: 0) { a = $0 }
        m.engine.rfcommConnect(address: Fixed.phone, mode: .channel(31), now: 0) { b = $0 }
        m.engine.ping(payload: Data(count: 17), now: 0) { c = $0 }
        guard case .failure(.invalidArgument)? = a, case .failure(.invalidArgument)? = b,
              case .failure(.invalidArgument)? = c else { return XCTFail() }
        XCTAssertTrue(m.written.isEmpty)
    }

    func testCompletionsRunAfterStateIsConsistentAndMayReenter() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0)
        var order: [String] = []
        m.engine.getStatus(now: 0) { _ in
            order.append("status, pending=\(m.engine.pendingRequestCount)")
            m.engine.listBonds(now: 0) { _ in order.append("bonds") }
        }
        m.receive(.response(id: m.lastID(.getStatus)!, BridgeResponse(status: .ok, body: ManualLink.status().encodeBody())))
        XCTAssertEqual(order, ["status, pending=0"])
        XCTAssertEqual(m.written(.listBonds).count, 1, "command issued from a completion is sent")
        m.receive(.response(id: m.lastID(.listBonds)!, BridgeResponse(status: .ok, body: [0])))
        XCTAssertEqual(order, ["status, pending=0", "bonds"])
    }
}

final class EngineEventTests: XCTestCase {
    private func opened(_ sid: UInt16, _ dir: BridgeLinkDirection = .incoming) -> BridgeMessage {
        .event(.rfcommOpened(RfcommOpenedEvent(sessionID: sid, address: Fixed.phone, channel: 1, direction: dir, mtu: 990)))
    }

    private func closed(_ sid: UInt16, _ reason: RfcommCloseReason = .remote, hci: UInt8 = 0) -> BridgeMessage {
        .event(.rfcommClosed(RfcommClosedEvent(sessionID: sid, reason: reason, hciReason: hci)))
    }

    func testEveryEventVectorReachesTheEngine() throws {
        let vectors = try TestVectors.load()
        for v in try XCTUnwrap(vectors["frames"]?.array) {
            guard let type = v["type"]?.int, BridgeMessageType(UInt8(type)).isEvent else { continue }
            let m = ManualLink(config: quietConfig())
            m.handshake(idle: 0)
            m.clear()
            m.receiveRaw(try XCTUnwrap(v["frame"]?.bytes))
            let name = v["name"]!.string!
            XCTAssertNil(m.linkClosed, name)
            let expected = try expectedMessage(type: type, id: 0, fields: v["fields"]!)
            guard case .event(let e) = expected else { return XCTFail(name) }
            let reported: Bool
            switch e {
            case .bridgeReady(let s): reported = m.events.contains(.ready(s))
            case .btState(let x): reported = m.events.contains(.btStateChanged(x))
            case .aclConnected(let x): reported = m.events.contains(.aclConnected(x))
            case .aclDisconnected(let x): reported = m.events.contains(.aclDisconnected(x))
            case .pairingConfirmRequest(let x): reported = m.events.contains(.pairingConfirmRequest(x))
            case .pairingComplete(let x): reported = m.events.contains(.pairingComplete(x))
            case .rfcommOpened(let x): reported = m.engine.currentSession?.sessionID == x.sessionID
            case .rfcommClosed: reported = m.engine.counters.toleratedEvents == 1   // no such session: tolerated
            case .rfcommConnectFailed(let x): reported = m.events.contains(.rfcommConnectFailed(x))
            case .inquiryResult(let x): reported = m.events.contains(.inquiryResult(x))   // adopted as a running scan
            case .inquiryComplete: reported = m.engine.counters.toleratedEvents == 1   // no scan known: tolerated
            }
            XCTAssertTrue(reported, name)
        }
    }

    func testMalformedEventsAreIgnored() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0)
        m.receiveRaw(hexBytes("4542410000000009 0247240ac400000100"))   // BT_STATE, 9 < 10 bytes
        m.receiveRaw(hexBytes("454246000000000b 0003aabbccddeeff010103"))   // RFCOMM_OPENED, 11 < 12
        XCTAssertNil(m.linkClosed)
        XCTAssertEqual(m.engine.counters.ignoredFrames, 2)
        XCTAssertEqual(m.engine.rfcommState, .idle)
        XCTAssertEqual(m.engine.state.btState, .working)
    }

    func testUnknownAndUnexpectedTypesWhileReady() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0)
        m.receive(.unknown(BridgeFrame(type: BridgeMessageType(0x7E), id: 5, payload: Data([9]))),
                  .helloAck(ManualLink.helloAck()),
                  .command(id: 3, .getStatus))
        XCTAssertNil(m.linkClosed)
        XCTAssertEqual(m.engine.counters.unknownFrames, 1)
        XCTAssertEqual(m.engine.counters.ignoredFrames, 2)
    }

    func testBTStateAndACLTracking() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0, ready: ManualLink.status(flags: [.connectable, .rfcommOpen]))
        m.receive(event: .btState(BTStateEvent(btState: .working, flags: [.discoverable, .connectable, .pairingMode, .hostConfirms],
                                               localAddress: Fixed.bridgeAddr, pairingRemainingSeconds: 60)))
        XCTAssertEqual(m.engine.state.flags, [.discoverable, .connectable, .pairingMode, .hostConfirms, .rfcommOpen],
                       "BT_STATE only replaces bits 0, 1, 2, 6")
        XCTAssertEqual(m.engine.state.pairingRemainingSeconds, 60)
        XCTAssertTrue(m.engine.state.pairingMode)
        m.receive(event: .aclConnected(ACLConnectedEvent(address: Fixed.phone, direction: .incoming)))
        m.receive(event: .aclConnected(ACLConnectedEvent(address: Fixed.phone, direction: .incoming)))   // duplicate
        XCTAssertEqual(m.engine.state.aclPeer, Fixed.phone)
        XCTAssertEqual(m.engine.counters.toleratedEvents, 1)
        m.receive(event: .aclDisconnected(ACLDisconnectedEvent(address: addr("01:02:03:04:05:06"), hciReason: 0x13)))
        XCTAssertEqual(m.engine.state.aclPeer, Fixed.phone, "disconnect of another device does not clear the peer")
        m.receive(event: .aclDisconnected(ACLDisconnectedEvent(address: Fixed.phone, hciReason: 0x13)))
        XCTAssertNil(m.engine.state.aclPeer)
        XCTAssertFalse(m.engine.state.flags.contains(.aclConnected))
        m.receive(event: .btState(BTStateEvent(btState: .off, flags: [], localAddress: .zero, pairingRemainingSeconds: 0)))
        XCTAssertEqual(m.engine.state.btState, .off)
        XCTAssertNil(m.engine.state.localAddress)
    }

    func testPairingConfirmationFlow() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0)
        let request = PairingConfirmRequestEvent(address: Fixed.phone, numericValue: 123_456, flags: 1)
        m.receive(event: .pairingConfirmRequest(request))
        XCTAssertEqual(m.engine.state.pendingPairingConfirm, request)
        XCTAssertTrue(request.showNumeric)
        XCTAssertTrue(m.written(.pairingReply).isEmpty, "no auto-accept by default")
        m.engine.replyToPairing(address: Fixed.phone, accept: true, now: 0)
        XCTAssertEqual(m.written(.pairingReply).last?.payload.hex, "aabbccddeeff01")
        m.receive(.response(id: m.lastID(.pairingReply)!, BridgeResponse(status: .ok)))
        XCTAssertNil(m.engine.state.pendingPairingConfirm)
        m.receive(event: .pairingComplete(PairingCompleteEvent(address: Fixed.phone, status: 0, bonded: true)))
        XCTAssertEqual(m.engine.state.lastPairingResult?.bonded, true)
        XCTAssertNil(m.engine.state.bondCount, "bond list must be re-read after a new bond")
    }

    func testPairingAutoAccept() {
        var c = quietConfig()
        c.autoAcceptPairingRequests = true
        let m = ManualLink(config: c)
        m.handshake(idle: 0)
        m.receive(event: .pairingConfirmRequest(PairingConfirmRequestEvent(address: Fixed.phone, numericValue: 1, flags: 0)))
        XCTAssertEqual(m.written(.pairingReply).map { $0.payload.hex }, ["aabbccddeeff01"])
        XCTAssertTrue(m.events.contains { if case .pairingConfirmRequest = $0 { return true } else { return false } })
    }

    // §9.5 transitions.

    func testOutgoingConnectStateMachine() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0)
        m.engine.rfcommConnect(address: Fixed.phone, now: 0)
        XCTAssertEqual(m.engine.rfcommState, .idle, "CONNECTING only after RESPONSE(OK)")
        m.receive(.response(id: m.lastID(.rfcommConnect)!, BridgeResponse(status: .ok)))
        XCTAssertEqual(m.engine.rfcommState, .connecting(Fixed.phone))
        m.receive(opened(3, .outgoing))
        XCTAssertEqual(m.engine.currentSession?.sessionID, 3)
        XCTAssertEqual(m.engine.currentSession?.direction, .outgoing)
        XCTAssertEqual(m.engine.currentSession?.localAddress, Fixed.bridgeAddr)
        XCTAssertEqual(m.engine.currentSession?.mtu, 990)
        m.receive(closed(3, .aclLost, hci: 0x08))
        XCTAssertEqual(m.engine.rfcommState, .idle)
        let states = m.events.compactMap { if case .rfcommStateChanged(let s) = $0 { return s } else { return nil } }
        XCTAssertEqual(states.count, 3)
        guard case let .sessionClosed(_, reason)? = m.events.last(where: { if case .sessionClosed = $0 { return true } else { return false } })
        else { return XCTFail() }
        XCTAssertEqual(reason, .bridge(.aclLost, hciReason: 8))
    }

    func testConnectFailedReturnsToIdle() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0)
        m.engine.rfcommConnect(address: Fixed.phone, now: 0)
        m.receive(.response(id: m.lastID(.rfcommConnect)!, BridgeResponse(status: .ok)))
        let failure = RfcommConnectFailedEvent(address: Fixed.phone, error: .notFound, btStatus: 0, stage: .sdpQuery)
        m.receive(event: .rfcommConnectFailed(failure))
        XCTAssertEqual(m.engine.rfcommState, .idle)
        XCTAssertTrue(m.events.contains(.rfcommConnectFailed(failure)))
    }

    func testIncomingSessionFromIdle() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0)
        m.receive(opened(1, .incoming))
        XCTAssertEqual(m.engine.currentSession?.direction, .incoming)
        XCTAssertEqual(m.engine.counters.rfcommSessionsOpened, 1)
    }

    func testOutcomeOvertakingResponseDoesNotRegress() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0)
        m.engine.rfcommConnect(address: Fixed.phone, now: 0)
        let id = m.lastID(.rfcommConnect)!
        // Events before the RESPONSE. §3 now guarantees RESPONSE first (SpecRevisionTests), but the reversed
        // order of older bridges / mocks stays tolerated: stay OPEN.
        m.receive(opened(5, .outgoing), .response(id: id, BridgeResponse(status: .ok)))
        XCTAssertEqual(m.engine.currentSession?.sessionID, 5)
        // Failure before the RESPONSE: stay IDLE, not CONNECTING.
        m.receive(closed(5))
        m.engine.rfcommConnect(address: Fixed.phone, now: 0)
        m.receive(.event(.rfcommConnectFailed(RfcommConnectFailedEvent(address: Fixed.phone, error: .btError, btStatus: 4,
                                                                         stage: .rfcommSetup))),
                  .response(id: m.lastID(.rfcommConnect)!, BridgeResponse(status: .ok)))
        XCTAssertEqual(m.engine.rfcommState, .idle)
    }

    func testDuplicateAndStaleRfcommEventsAreTolerated() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0)
        m.receive(opened(7))
        m.clear()
        m.receive(opened(7))                                   // duplicate OPENED
        m.receive(closed(6))                                   // CLOSED for a non-current session
        m.receive(.event(.rfcommConnectFailed(RfcommConnectFailedEvent(address: Fixed.phone, error: .cancelled,
                                                                         btStatus: 0, stage: .rfcommSetup))))   // stale failure
        XCTAssertEqual(m.engine.currentSession?.sessionID, 7)
        XCTAssertEqual(m.engine.counters.toleratedEvents, 3)
        XCTAssertFalse(m.events.contains { if case .sessionOpened = $0 { return true } else { return false } })
        XCTAssertFalse(m.events.contains { if case .sessionClosed = $0 { return true } else { return false } })
        m.receive(closed(7))
        m.receive(closed(7))                                   // duplicate CLOSED
        XCTAssertEqual(m.engine.rfcommState, .idle)
        XCTAssertEqual(m.engine.counters.toleratedEvents, 4)
        // OPENED with session 0 is invalid.
        m.receive(opened(0))
        XCTAssertEqual(m.engine.rfcommState, .idle)
    }

    func testNewSessionSupersedesOpenOne() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0)
        m.receive(opened(1))
        m.clear()
        m.receive(opened(2))
        XCTAssertEqual(m.engine.currentSession?.sessionID, 2)
        let closes = m.events.compactMap { if case let .sessionClosed(s, r) = $0 { return (s.sessionID, r) } else { return nil } }
        XCTAssertEqual(closes.count, 1)
        XCTAssertEqual(closes.first?.0, 1)
        XCTAssertEqual(closes.first?.1, .superseded(byNewSessionID: 2))
        // Order: close of the old session before open of the new one.
        let kinds = m.events.compactMap { e -> String? in
            if case .sessionClosed = e { return "closed" }
            if case .sessionOpened = e { return "opened" }
            return nil
        }
        XCTAssertEqual(kinds, ["closed", "opened"])
    }

    func testConnectingGuardTimeout() {
        var c = quietConfig()
        c.connectingGuardTimeout = 40
        let m = ManualLink(config: c)
        m.handshake(idle: 0)
        m.engine.rfcommConnect(address: Fixed.phone, now: 0)
        m.receive(.response(id: m.lastID(.rfcommConnect)!, BridgeResponse(status: .ok)))
        m.advance(to: 39.9)
        XCTAssertEqual(m.engine.rfcommState, .connecting(Fixed.phone))
        m.advance(to: 40)
        XCTAssertEqual(m.engine.rfcommState, .idle)
        XCTAssertFalse(m.warnings.isEmpty)
    }
}

final class EngineRobustnessTests: XCTestCase {
    /// A command that timed out before its frame was handed out is withdrawn, never sent later.
    func testTimedOutUnwrittenCommandIsWithdrawn() {
        let m = ManualLink()
        m.handshake(idle: 0)
        m.autoComplete = false
        var statusResult: Result<BridgeStatusBody, BridgeCommandError>?
        var disconnectResult: Result<Void, BridgeCommandError>?
        m.engine.getStatus(now: m.now) { statusResult = $0 }
        m.flush()   // GET_STATUS is now the write in flight (stalled)
        m.engine.rfcommDisconnect(now: m.now) { disconnectResult = $0 }
        m.flush()
        m.advance(by: 5)
        XCTAssertEqual(disconnectResult.map { if case .failure(.timeout) = $0 { return true } else { return false } }, true)
        XCTAssertNotNil(statusResult)
        XCTAssertEqual(m.engine.pendingRequestCount, 0)
        m.autoComplete = true
        m.completeWrite()
        XCTAssertEqual(m.written(.getStatus).count, 1, "already handed out: stays written")
        XCTAssertTrue(m.written(.rfcommDisconnect).isEmpty, "timed out while queued: withdrawn")
        XCTAssertFalse(m.engine.hasPendingOutput)
    }

    /// `transportConnected` without `transportClosed` ends the old link without a `.linkClosed` event
    /// (which would make the I/O layer close the new connection).
    func testTransportConnectedWhileUpDoesNotAnnounceLinkClosed() {
        let m = ManualLink()
        m.handshake()
        var result: Result<BridgeStatusBody, BridgeCommandError>?
        m.engine.getStatus(now: m.now) { result = $0 }
        m.clear()
        m.connect()
        XCTAssertNil(m.linkClosed)
        XCTAssertFalse(m.warnings.isEmpty)
        XCTAssertEqual(m.engine.phase, .awaitingHelloAck)
        XCTAssertFalse(m.engine.closeRequested)
        XCTAssertEqual(result.map { if case .failure(.linkClosed) = $0 { return true } else { return false } }, true)
        XCTAssertEqual(m.written(.hello).count, 1)
    }
}
