// SPDX-License-Identifier: GPL-3.0-or-later
//
// ReconnectPolicy (§9.4) and RfcommAutoConnectPolicy, as pure types and integrated in the engine.
import Foundation
import XCTest
@testable import ESPBridge

final class ReconnectPolicyTests: XCTestCase {
    func testBackoffSequenceAndReset() {
        var b = ReconnectBackoff()
        XCTAssertEqual((0..<7).map { _ in b.nextDelay() }, [0.5, 1, 2, 4, 5, 5, 5])
        XCTAssertEqual(b.attempts, 7)
        b.reset()
        XCTAssertEqual(b.nextDelay(), 0.5)
    }

    func testDecisions() {
        var p = ReconnectPolicy()
        XCTAssertEqual(p.decide(after: nil), .retry(after: 0.5), "TCP connect failed")
        XCTAssertEqual(p.decide(after: .transportLost("reset")), .retry(after: 1))
        XCTAssertEqual(p.decide(after: .deadLink(silentFor: 15)), .retry(after: 2))
        XCTAssertEqual(p.decide(after: .handshakeTimeout), .retry(after: 4))
        let replaced = BridgeLinkCloseReason.bridgeError(BridgeErrorMessage(code: .sessionReplaced))
        XCTAssertEqual(p.decide(after: replaced), .stop(replaced), "§4.4: another Host is working, never auto-reconnect")
        XCTAssertEqual(p.decide(after: .protocolViolation("x")), .retry(after: 5))
        p.linkReady()
        XCTAssertEqual(p.decide(after: .bridgeError(BridgeErrorMessage(code: .shuttingDown))), .retry(after: 0.5))
        for reason: BridgeLinkCloseReason in [.localRequest, .bridgeUnsupported(.noEncryption),
                                               .bridgeUnsupported(.authenticationDisabled), .pskRequired,
                                               .bridgeAuthenticationFailed,
                                               .versionMismatch(bridgeVersion: 2),
                                               .bridgeError(BridgeErrorMessage(code: .authFailed)),
                                               .bridgeError(BridgeErrorMessage(code: .unsupportedVersion, detail: 0x0101))] {
            XCTAssertEqual(p.decide(after: reason), .stop(reason), "\(reason)")
        }
    }

    func testHarnessReconnectsWithBackoffAndResetsOnReady() {
        let h = Harness()
        h.reconnectPolicy = ReconnectPolicy()
        h.connect()
        h.dropTCP()
        XCTAssertEqual(h.reconnectDelays, [0.5])
        h.advance(by: 0.5)
        XCTAssertEqual(h.engine.phase, .ready)
        XCTAssertEqual(h.engine.counters.connections, 2)
        h.dropTCP()
        XCTAssertEqual(h.reconnectDelays, [0.5, 0.5], "back-off was reset by BRIDGE_READY")
        // Failing handshakes (wrong PSK on the bridge side is not retried; a timeout is).
        h.bridge.config.silent = true
        h.advance(by: 0.5)
        XCTAssertEqual(h.engine.phase, .ready, "silent commands do not affect the handshake")
    }
}

final class AutoConnectPolicyTests: XCTestCase {
    private func inputs(ready: Bool = true, bt: Bool = true, rfcomm: RfcommSessionState = .idle, acl: BDAddr? = nil,
                        bondCount: Int? = nil, bonds: [BondEntry]? = nil, inFlight: Bool = false) -> RfcommAutoConnectPolicy.Inputs {
        .init(linkReady: ready, bluetoothWorking: bt, rfcomm: rfcomm, aclPeer: acl, bondCount: bondCount, bonds: bonds,
              requestInFlight: inFlight)
    }

    private let other = addr("11:22:33:44:55:66")

    func testTargetPrecedence() {
        var p = RfcommAutoConnectPolicy(configuration: .init(phoneAddress: Fixed.phone, initialDelay: 0))
        p.reset(now: 0)
        let bond = [BondEntry(address: addr("01:01:01:01:01:01"), linkKeyType: 7)]
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(acl: other, bonds: bond)), .connect(.configured(Fixed.phone)))
        p.configuration.phoneAddress = nil
        let bondedACL = bond + [BondEntry(address: other, linkKeyType: 7)]
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(acl: other, bonds: bondedACL)), .connect(.aclPeer(other)))
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(bonds: bond)), .connect(.singleBond(bond[0].address)))
        XCTAssertEqual(p.status, .connecting(bond[0].address))
        p.configuration.useACLPeer = false
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(acl: other, bonds: bond)), .connect(.singleBond(bond[0].address)))
        p.configuration.useSingleBond = false
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(acl: other, bonds: bond)), .none)
        XCTAssertEqual(p.status, .noTarget)
    }

    /// §5.3: RFCOMM_CONNECT authorises pairing, so only a bonded ACL peer is a target.
    func testACLPeerMustBeBonded() {
        var p = RfcommAutoConnectPolicy(configuration: .init(initialDelay: 0))
        let phoneBond = BondEntry(address: Fixed.phone, linkKeyType: 7)
        // Bonded ACL peer (even with several bonds).
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(acl: other, bonds: [phoneBond, BondEntry(address: other, linkKeyType: 7)])),
                       .connect(.aclPeer(other)))
        // Unbonded ACL peer: ignored; falls back to the single bond.
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(acl: other, bonds: [phoneBond])), .connect(.singleBond(Fixed.phone)))
        // Unbonded ACL peer and no bonds at all: nothing to connect to.
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(acl: other, bondCount: 0)), .none)
        XCTAssertEqual(p.status, .needsPairing)
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(acl: other, bonds: [])), .none)
        XCTAssertEqual(p.status, .needsPairing)
        // Unknown bond list: LIST_BONDS first, also with useSingleBond off.
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(acl: other, bondCount: 3)), .listBonds)
        p.configuration.useSingleBond = false
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(acl: other)), .listBonds)
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(acl: other, bonds: [phoneBond])), .none)
        XCTAssertEqual(p.status, .noTarget)
        // The configured phone address needs no bond check.
        p.configuration.phoneAddress = other
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(acl: other, bonds: [])), .connect(.configured(other)))
    }

    func testBusyIsRetriedEverySecondWithoutBackoff() {
        var p = RfcommAutoConnectPolicy(configuration: .init(phoneAddress: Fixed.phone, initialDelay: 0, retryDelay: 3,
                                                             busyRetryDelay: 1, maxBusyRetries: 3))
        p.reset(now: 0)
        for i in 1...3 {
            p.attemptBusy(now: Double(i))
            XCTAssertEqual(p.notBefore, Double(i) + 1)
            XCTAssertEqual(p.consecutiveFailures, 0)
        }
        p.attemptBusy(now: 4)
        XCTAssertEqual(p.notBefore, 7, "after maxBusyRetries a BUSY counts as a failure")
        XCTAssertEqual(p.consecutiveFailures, 1)
        p.attemptBusy(now: 7)
        XCTAssertEqual(p.notBefore, 8, "BUSY counter restarted by the failure")
    }

    func testBondDiscovery() {
        var p = RfcommAutoConnectPolicy(configuration: .init(initialDelay: 0))
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(bondCount: 2)), .listBonds)
        XCTAssertEqual(p.status, .queryingBonds)
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(bondCount: 0)), .none)
        XCTAssertEqual(p.status, .needsPairing)
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(bonds: [])), .none)
        XCTAssertEqual(p.status, .needsPairing)
        let two = [BondEntry(address: Fixed.phone, linkKeyType: 7), BondEntry(address: other, linkKeyType: 8)]
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(bonds: two)), .none)
        XCTAssertEqual(p.status, .ambiguousBonds(count: 2))
        XCTAssertNil(p.wakeUpTime, "nothing to wait for without a target")
    }

    func testGatesAndInboundSessions() {
        var p = RfcommAutoConnectPolicy(configuration: .init(phoneAddress: Fixed.phone, initialDelay: 0))
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(ready: false)), .none)
        XCTAssertEqual(p.status, .waitingForBridge)
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(bt: false)), .none)
        XCTAssertEqual(p.status, .waitingForBluetooth)
        let s = RfcommSession(sessionID: 1, remoteAddress: other, localAddress: nil, channel: 1, direction: .incoming, mtu: 990)
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(rfcomm: .open(s))), .none, "an inbound session is accepted as-is")
        XCTAssertEqual(p.status, .sessionOpen)
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(rfcomm: .connecting(nil))), .none)
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs(inFlight: true)), .none)
        p.configuration.enabled = false
        XCTAssertEqual(p.evaluate(now: 0, inputs: inputs()), .none)
        XCTAssertEqual(p.status, .disabled)
    }

    func testRetryDelays() {
        var p = RfcommAutoConnectPolicy(configuration: .init(phoneAddress: Fixed.phone, initialDelay: 0.5, retryDelay: 3,
                                                             maxRetryDelay: 20, reopenDelay: 2, localResetDelay: 0.25))
        p.reset(now: 100)
        XCTAssertEqual(p.evaluate(now: 100, inputs: inputs()), .none)
        XCTAssertEqual(p.wakeUpTime, 100.5)
        XCTAssertEqual(p.evaluate(now: 100.5, inputs: inputs()), .connect(.configured(Fixed.phone)))
        var t = 100.5
        var delays: [Double] = []
        for _ in 0..<5 {
            p.attemptFailed(now: t)
            delays.append(p.notBefore - t)
            XCTAssertEqual(p.evaluate(now: t, inputs: inputs()), .none)
            t = p.notBefore
            XCTAssertEqual(p.evaluate(now: t, inputs: inputs()), .connect(.configured(Fixed.phone)))
        }
        XCTAssertEqual(delays, [3, 6, 12, 20, 20])
        // A session shorter than minStableSessionDuration (5 s) is a failed attempt: back-off continues.
        p.sessionOpened(now: t)
        t += 1
        p.sessionClosed(now: t, byLocalRequest: false)
        XCTAssertEqual(p.consecutiveFailures, 6)
        XCTAssertEqual(p.notBefore - t, 20)
        // A stable one resets the failures and reopens after reopenDelay.
        p.sessionOpened(now: t)
        t += 5
        p.sessionClosed(now: t, byLocalRequest: false)
        XCTAssertEqual(p.consecutiveFailures, 0)
        XCTAssertEqual(p.notBefore - t, 2)
        // Our own close of a short session: localResetDelay, not a failure.
        p.sessionOpened(now: t)
        p.sessionClosed(now: t, byLocalRequest: true)
        XCTAssertEqual(p.notBefore - t, 0.25)
        XCTAssertEqual(p.consecutiveFailures, 0)
        p.attemptFailed(now: t)
        XCTAssertEqual(p.notBefore - t, 3, "failures were reset by the stable session")
    }
}

final class AutoConnectEngineTests: XCTestCase {
    private func autoConfig(_ edit: (inout RfcommAutoConnectConfiguration) -> Void = { _ in }) -> BridgeClientConfiguration {
        var c = Harness.defaultConfig(autoConnect: true)
        edit(&c.autoConnect)
        return c
    }

    private var autoStatuses: (Harness) -> [RfcommAutoConnectStatus] {
        { h in h.events.compactMap { if case .autoConnectStatusChanged(let s) = $0 { return s } else { return nil } } }
    }

    func testSingleBondIsListedThenConnectedWithIAP2UUID() {
        let h = Harness(config: autoConfig())
        h.connect()
        XCTAssertTrue(h.sentFrames(ofType: .listBonds).isEmpty, "waits initialDelay after READY")
        XCTAssertEqual(h.engine.autoConnectStatus, .waitingToRetry(until: h.now + 0.5, failures: 0))
        h.advance(by: 0.5)
        XCTAssertEqual(h.sentFrames(ofType: .listBonds).count, 1)
        let connect = h.sentFrames(ofType: .rfcommConnect)
        XCTAssertEqual(connect.count, 1)
        XCTAssertEqual(connect[0].payload.hex, "aabbccddeeff010000000000decafadedecadeafdecacafe")
        XCTAssertEqual(h.engine.currentSession?.direction, .outgoing)
        XCTAssertEqual(h.engine.autoConnectStatus, .sessionOpen)
        XCTAssertEqual(autoStatuses(h).last, .sessionOpen)
    }

    func testConfiguredAddressNeedsNoBondList() {
        let h = Harness(config: autoConfig { $0.phoneAddress = Fixed.phone; $0.initialDelay = 0 })
        h.connect()
        XCTAssertTrue(h.sentFrames(ofType: .listBonds).isEmpty)
        XCTAssertEqual(h.sentFrames(ofType: .rfcommConnect).count, 1)
        XCTAssertNotNil(h.engine.currentSession)
    }

    func testRetriesAfterConnectFailedWithBackoff() {
        var b = FakeBridge.Config()
        b.connectFailure = .btError
        let h = Harness(config: autoConfig { $0.phoneAddress = Fixed.phone; $0.initialDelay = 0 }, bridge: b)
        h.connect()
        let start = h.now
        h.advance(by: 30)
        let times = h.timedFrames.filter { $0.1.type == .rfcommConnect }.map { $0.0 - start }
        XCTAssertEqual(times, [0, 3, 9, 21])
        XCTAssertEqual(h.engine.rfcommState, .idle)
        XCTAssertEqual(h.engine.counters.rfcommConnectAttempts, 4)
        // Now the phone becomes reachable: next attempt (21 + 24 → capped at 30 s) succeeds.
        h.bridge.config.connectFailure = nil
        h.advance(by: 30)
        XCTAssertNotNil(h.engine.currentSession)
    }

    func testRejectedOrTimedOutConnectAlsoBacksOff() {
        var b = FakeBridge.Config()
        b.silent = true
        let h = Harness(config: autoConfig { $0.phoneAddress = Fixed.phone; $0.initialDelay = 0 }, bridge: b)
        h.connect()
        let start = h.now
        h.advance(by: 20)
        // 0: sent, 5: timeout → +3 → 8: sent, 13: timeout → +6 → 19: sent.
        XCTAssertEqual(h.timedFrames.filter { $0.1.type == .rfcommConnect }.map { $0.0 - start }, [0, 8, 19])
    }

    func testNoBondsMeansNeedsPairingUntilThePhonePairsIn() {
        var b = FakeBridge.Config()
        b.bonds = []
        let h = Harness(config: autoConfig { $0.initialDelay = 0 }, bridge: b)
        h.connect()
        h.advance(by: 10)
        XCTAssertEqual(h.engine.autoConnectStatus, .needsPairing)
        XCTAssertTrue(h.sentFrames(ofType: .rfcommConnect).isEmpty)
        XCTAssertTrue(h.sentFrames(ofType: .listBonds).isEmpty, "bond_count 0 in the snapshot: no need to ask")
        // The user enables pairing mode; the phone connects in and pairs (ACL_CONNECTED + PAIRING_COMPLETE).
        // Protocol-level only: a real iPhone does not do this (it drops the ACL after ~1.3 s), so in practice
        // the user configures the phone's address instead (FailureHintEngineTests.testNoTargetAsksForThePhoneAddress).
        h.engine.setPairingMode(enabled: true, hostConfirms: false, timeoutSeconds: 120, now: h.now)
        h.pump()
        XCTAssertTrue(h.engine.state.pairingMode)
        h.bridge.config.bonds = [BondEntry(address: Fixed.phone, linkKeyType: 7)]
        h.bridge.aclConnect(Fixed.phone)
        h.bridge.send(.pairingComplete(PairingCompleteEvent(address: Fixed.phone, status: 0, bonded: true)))
        h.pump()
        XCTAssertEqual(h.sentFrames(ofType: .rfcommConnect).last?.payload.prefix(6), Data(Fixed.phone.bytes))
        XCTAssertNotNil(h.engine.currentSession)
    }

    func testMultipleBondsAreAmbiguous() {
        var b = FakeBridge.Config()
        b.bonds = [BondEntry(address: Fixed.phone, linkKeyType: 7), BondEntry(address: addr("11:22:33:44:55:66"), linkKeyType: 8)]
        let h = Harness(config: autoConfig { $0.initialDelay = 0 }, bridge: b)
        h.connect()
        h.advance(by: 5)
        XCTAssertEqual(h.engine.autoConnectStatus, .ambiguousBonds(count: 2))
        XCTAssertTrue(h.sentFrames(ofType: .rfcommConnect).isEmpty)
        // Choosing the phone resolves it.
        h.engine.setAutoConnect(RfcommAutoConnectConfiguration(phoneAddress: Fixed.phone), now: h.now)
        h.pump()
        XCTAssertNotNil(h.engine.currentSession)
    }

    func testWaitsForBluetoothWorking() {
        var b = FakeBridge.Config()
        b.btState = .initializing
        let h = Harness(config: autoConfig { $0.phoneAddress = Fixed.phone; $0.initialDelay = 0 }, bridge: b)
        h.connect()
        h.advance(by: 5)
        XCTAssertEqual(h.engine.autoConnectStatus, .waitingForBluetooth)
        XCTAssertTrue(h.sentFrames(ofType: .rfcommConnect).isEmpty)
        h.bridge.config.btState = .working
        h.bridge.send(.btState(BTStateEvent(btState: .working, flags: [.connectable], localAddress: Fixed.bridgeAddr,
                                            pairingRemainingSeconds: 0)))
        h.pump()
        XCTAssertNotNil(h.engine.currentSession)
        XCTAssertEqual(h.engine.currentSession?.localAddress, Fixed.bridgeAddr)
    }

    func testInboundSessionPreemptsAutoConnect() {
        let h = Harness(config: autoConfig { $0.phoneAddress = Fixed.phone; $0.initialDelay = 2 })
        h.connect()
        h.advance(by: 1)
        h.bridge.phoneConnectIn()
        h.pump()
        h.advance(by: 10)
        XCTAssertTrue(h.sentFrames(ofType: .rfcommConnect).isEmpty)
        XCTAssertEqual(h.engine.currentSession?.direction, .incoming)
    }

    func testResetSessionReconnectsAfterLocalResetDelay() {
        let h = Harness(config: autoConfig { $0.phoneAddress = Fixed.phone; $0.initialDelay = 0; $0.localResetDelay = 0.5 })
        h.connect()
        XCTAssertEqual(h.engine.currentSession?.sessionID, 1)
        h.engine.rfcommDisconnect(now: h.now)
        h.pump()
        XCTAssertEqual(h.closedSessions.last?.1, .bridge(.hostRequest, hciReason: 0))
        XCTAssertEqual(h.engine.rfcommState, .idle)
        h.advance(by: 0.49)
        XCTAssertEqual(h.engine.rfcommState, .idle)
        h.advance(by: 0.01)
        XCTAssertEqual(h.engine.currentSession?.sessionID, 2)
    }

    func testRemoteCloseReopensAfterDelay() {
        let h = Harness(config: autoConfig { $0.phoneAddress = Fixed.phone; $0.initialDelay = 0; $0.reopenDelay = 3 })
        h.connect()
        h.advance(by: 10)   // a stable session (≥ minStableSessionDuration)
        h.bridge.phoneClose()
        h.pump()
        h.advance(by: 2.9)
        XCTAssertNil(h.engine.currentSession)
        h.advance(by: 0.1)
        XCTAssertEqual(h.engine.currentSession?.sessionID, 2)
    }

    /// A phone that accepts RFCOMM and drops it at once is retried with back-off, not every reopenDelay.
    func testShortLivedSessionsBackOff() {
        let h = Harness(config: autoConfig { $0.phoneAddress = Fixed.phone; $0.initialDelay = 0; $0.reopenDelay = 3 })
        h.connect()
        var reopenedAfter: [Double] = []
        for _ in 0..<3 {
            h.bridge.phoneClose()
            h.pump()
            let closedAt = h.now
            let previous = h.engine.counters.rfcommSessionsOpened
            while h.engine.counters.rfcommSessionsOpened == previous, h.now - closedAt < 60 { h.advance(by: 0.5) }
            reopenedAfter.append(h.now - closedAt)
        }
        XCTAssertEqual(reopenedAfter, [3, 6, 12])
        // A session that stays up resets the back-off.
        h.advance(by: 10)
        h.bridge.phoneClose()
        h.pump()
        h.advance(by: 3)
        XCTAssertNotNil(h.engine.currentSession)
    }

    func testBusyConnectIsRetriedAfterOneSecond() {
        var c = Harness.defaultConfig(autoConnect: true)
        c.autoConnect.phoneAddress = Fixed.phone
        c.autoConnect.initialDelay = 0
        let m = ManualLink(config: c)
        m.handshake()
        XCTAssertEqual(m.written(.rfcommConnect).count, 1)
        for n in 2...5 {
            m.receive(.response(id: m.lastID(.rfcommConnect)!, BridgeResponse(status: .busy)))
            m.advance(by: 0.99)
            XCTAssertEqual(m.written(.rfcommConnect).count, n - 1)
            m.advance(by: 0.01)
            XCTAssertEqual(m.written(.rfcommConnect).count, n, "BUSY → retry after 1 s, no back-off")
        }
        XCTAssertEqual(m.engine.autoConnectStatus, .connecting(Fixed.phone))
    }

    func testUnbondedACLPeerIsNeverAutoConnected() {
        let stranger = addr("11:22:33:44:55:66")
        for bonded in [false, true] {
            var c = Harness.defaultConfig(autoConnect: true)
            c.autoConnect.initialDelay = 0
            let m = ManualLink(config: c)
            m.handshake(ready: ManualLink.status(bonds: 1, acl: stranger, flags: [.connectable, .aclConnected]))
            XCTAssertTrue(m.written(.rfcommConnect).isEmpty, "bond list unknown: LIST_BONDS first")
            XCTAssertEqual(m.written(.listBonds).count, 1)
            var bonds = [BondEntry(address: Fixed.phone, linkKeyType: 7)]
            if bonded { bonds.append(BondEntry(address: stranger, linkKeyType: 7)) }
            m.receive(.response(id: m.lastID(.listBonds)!, BridgeResponse(status: .ok, body: BondEntry.encodeList(bonds))))
            let connects = m.written(.rfcommConnect)
            XCTAssertEqual(connects.count, 1)
            let expected = bonded ? stranger : Fixed.phone
            XCTAssertEqual(connects.first.map { Data($0.payload.prefix(6)) }, Data(expected.bytes), "bonded: \(bonded)")
        }
    }
}

final class EndToEndTests: XCTestCase {
    /// handshake → auto-connect → RFCOMM_OPENED → bidirectional binary data (all 256 byte values, random
    /// TCP splits) → phone closes → auto reopen → TCP loss → reconnect with back-off → data again.
    func testFullLifecycleAgainstFakeBridge() {
        var c = Harness.defaultConfig(autoConnect: true)
        c.autoConnect.initialDelay = 0.5
        c.autoConnect.reopenDelay = 1
        let h = Harness(config: c)
        var rng = SplitMix64(seed: 7)
        h.splitReads = { data in
            var parts: [Data] = []
            var i = data.startIndex
            while i < data.endIndex {
                let n = min(Int(rng.next() % 700) + 1, data.endIndex - i)
                parts.append(data[i..<i + n])
                i += n
            }
            return parts
        }
        h.reconnectPolicy = ReconnectPolicy()
        h.connect()
        h.advance(by: 1)
        guard let s1 = h.engine.currentSession else { return XCTFail("no session") }
        XCTAssertEqual(s1.remoteAddress, Fixed.phone)

        // Host → phone: every byte value, 70 000 bytes (crosses many 4096-byte DATA frames).
        let up = (0..<70_000).map { UInt8(truncatingIfNeeded: $0 &* 131 &+ ($0 >> 8)) }
        var offset = 0
        while offset < up.count {
            let n = min(9000, up.count - offset)
            XCTAssertTrue(h.engine.send(Data(up[offset..<offset + n]), now: h.now).wasQueued)
            offset += n
            h.pump()
        }
        XCTAssertEqual(h.bridge.phoneReceived, up)
        XCTAssertEqual(Set(up).count, 256)
        XCTAssertTrue(h.sentFrames(ofType: .data).allSatisfy { $0.payload.count <= 4096 && $0.id == s1.sessionID })

        // Phone → host: every byte value, ≤ 1024-byte DATA frames.
        let down = (0..<50_000).map { UInt8(truncatingIfNeeded: 255 &- $0 &* 7) }
        h.bridge.phoneSend(down)
        h.pump()
        XCTAssertEqual(h.received[s1.sessionID], down)
        XCTAssertEqual(Set(down).count, 256)

        // The phone closes the channel after a stable session; auto-connect reopens it after reopenDelay.
        h.advance(by: 5)
        h.bridge.phoneClose(reason: .remote)
        h.pump()
        XCTAssertEqual(h.closedSessions.last?.1, .bridge(.remote, hciReason: 0))
        XCTAssertEqual(h.engine.send(Data([1]), now: h.now), .rejected(.noSession))
        h.advance(by: 1)
        guard let s2 = h.engine.currentSession else { return XCTFail("not reopened") }
        XCTAssertEqual(s2.sessionID, s1.sessionID + 1)

        // TCP is lost: the session ends with the link, the engine reconnects with back-off.
        h.dropTCP()
        XCTAssertEqual(h.closedSessions.last?.1, .linkClosed(.transportLost("connection reset")))
        XCTAssertEqual(h.reconnectDelays, [0.5])
        h.advance(by: 0.5)
        XCTAssertEqual(h.engine.phase, .ready)
        XCTAssertNil(h.engine.currentSession, "BRIDGE_READY after reconnect has no session")
        h.advance(by: 0.5)
        guard let s3 = h.engine.currentSession else { return XCTFail("no session after reconnect") }
        XCTAssertEqual(s3.sessionID, s2.sessionID + 1)

        h.engine.send(Data([0x00, 0xFF, 0x55]), now: h.now)
        h.bridge.phoneSend([0xEE])
        h.pump()
        XCTAssertEqual(Array(h.bridge.phoneReceived.suffix(3)), [0x00, 0xFF, 0x55])
        XCTAssertEqual(h.received[s3.sessionID], [0xEE])
        XCTAssertEqual(h.engine.counters.connections, 2)
        XCTAssertEqual(h.engine.counters.rfcommSessionsOpened, 3)
        XCTAssertEqual(h.bridge.droppedBytes, 0)

        // Long idle period with heartbeats: still alive.
        h.advance(by: 120)
        XCTAssertEqual(h.engine.phase, .ready)
        XCTAssertEqual(h.engine.currentSession?.sessionID, s3.sessionID)
    }

    /// §4.4 / §9.4: another Host with the same PSK took over; reconnecting would make them fight forever.
    func testSessionReplacedIsNotRetried() {
        let h = Harness()
        h.reconnectPolicy = ReconnectPolicy()
        h.connect()
        h.bridge.fatal(.sessionReplaced, "replaced")
        h.pump()
        guard case .bridgeError(let e)? = h.linkCloseReasons.last else { return XCTFail() }
        XCTAssertEqual(e.code, .sessionReplaced)
        XCTAssertFalse(h.linkCloseReasons.last!.isRetryable)
        XCTAssertEqual(h.reconnectDelays, [])
        h.advance(by: 30)
        XCTAssertEqual(h.engine.phase, .disconnected)
        XCTAssertEqual(h.engine.counters.connections, 1)
    }
}
