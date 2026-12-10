// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import ESPBridge

/// The engine side of the app's RFCOMM auto-connect switch (`ESP32Transport.setAutoConnect(enabled:retryNow:)`, driven by
/// `WirelessBridgeCoordinator.applyAutoConnectPolicy`). Guards against a stale switch in this glue: the
/// switch is kept only in the engine's configuration, across link closes and reconnects, and the engine alone decides
/// when RFCOMM_CONNECT goes out. Configured as the app does (`ESP32TransportConfiguration.autoConnectConfiguration`:
/// the selected phone's address, no ACL-peer / single-bond fallbacks), every other value the engine's default.
final class AutoConnectSwitchEngineTests: XCTestCase {
    private func appAutoConnect(enabled: Bool, initialDelay: Double = 0.5) -> RfcommAutoConnectConfiguration {
        RfcommAutoConnectConfiguration(enabled: enabled, phoneAddress: Fixed.phone, useACLPeer: false,
                                       useSingleBond: false, initialDelay: initialDelay)
    }

    private func appConfig(enabled: Bool, initialDelay: Double = 0.5) -> BridgeClientConfiguration {
        var c = Harness.defaultConfig()
        c.autoConnect = appAutoConnect(enabled: enabled, initialDelay: initialDelay)
        return c
    }

    /// When each RFCOMM_CONNECT went out, relative to `since`.
    private func connectTimes(_ h: Harness, since: Double) -> [Double] {
        h.timedFrames.filter { $0.1.type == .rfcommConnect && $0.0 >= since }.map { $0.0 - since }
    }

    /// (a) Off (a screen used the link outside a session) → the link is closed (the screen is done) → the link comes up
    /// again (Connect) → READY → switched on (the session starts): RFCOMM_CONNECT goes out. The switch is evaluated at
    /// once (`setAutoConnect` retries now), so with READY's initial delay already over it goes out at the switch.
    func testOffThenLinkClosedThenReadyAgainThenSwitchedOnConnects() {
        let h = Harness(config: appConfig(enabled: false))
        h.connect()
        h.advance(by: 10)
        XCTAssertEqual(h.engine.autoConnectStatus, .disabled)
        h.engine.close(now: h.now)
        h.pump()
        XCTAssertFalse(h.connected)
        h.advance(by: 2)
        h.connect()
        XCTAssertEqual(h.engine.phase, .ready)
        h.advance(by: 5)
        XCTAssertTrue(h.sentFrames(ofType: .rfcommConnect).isEmpty, "off is kept across the close and the new link")
        XCTAssertEqual(h.engine.autoConnectStatus, .disabled)
        let switchedAt = h.now
        h.engine.setAutoConnect(appAutoConnect(enabled: true), now: h.now)
        h.pump()
        XCTAssertEqual(connectTimes(h, since: switchedAt), [0])
        XCTAssertEqual(h.sentFrames(ofType: .rfcommConnect).first?.payload.prefix(6), Data(Fixed.phone.bytes))
        XCTAssertEqual(h.engine.currentSession?.remoteAddress, Fixed.phone)
        XCTAssertEqual(h.engine.autoConnectStatus, .sessionOpen)
    }

    /// (a') The same, switched on right as READY arrives: still at most the initial delay after READY.
    func testSwitchedOnRightAfterReadyConnectsWithinTheInitialDelay() {
        let h = Harness(config: appConfig(enabled: false))
        h.connect()
        let readyAt = h.now
        h.engine.setAutoConnect(appAutoConnect(enabled: true), now: h.now)
        h.pump()
        h.advance(by: 1)
        let times = connectTimes(h, since: readyAt)
        XCTAssertEqual(times.count, 1)
        XCTAssertLessThanOrEqual(times.first ?? .infinity, 0.5)
        XCTAssertNotNil(h.engine.currentSession)
    }

    /// (b) Switched on before the link is up (Connect while the bridge is still connecting, at launch and after a link
    /// drop): nothing until READY, then RFCOMM_CONNECT after the initial delay.
    func testSwitchedOnBeforeTheLinkIsUpConnectsAfterReadyAndTheInitialDelay() {
        let h = Harness(config: appConfig(enabled: false))
        h.engine.setAutoConnect(appAutoConnect(enabled: true), now: h.now)
        XCTAssertEqual(h.engine.autoConnectStatus, .waitingForBridge)
        h.advance(by: 3)
        h.connect()   // HELLO … BRIDGE_READY
        let readyAt = h.now
        XCTAssertTrue(h.sentFrames(ofType: .rfcommConnect).isEmpty)
        h.advance(by: 0.49)
        XCTAssertTrue(h.sentFrames(ofType: .rfcommConnect).isEmpty)
        h.advance(by: 0.01)
        XCTAssertEqual(connectTimes(h, since: readyAt), [0.5])
        XCTAssertNotNil(h.engine.currentSession)

        // Again after a link drop: switched off (session stopped), the link drops, switched on while it is down.
        h.engine.setAutoConnect(appAutoConnect(enabled: false), now: h.now)
        h.dropTCP()
        XCTAssertNil(h.engine.currentSession)
        h.advance(by: 2)
        h.engine.setAutoConnect(appAutoConnect(enabled: true), now: h.now)
        XCTAssertEqual(h.engine.autoConnectStatus, .waitingForBridge)
        h.advance(by: 2)
        h.connect()
        let readyAgainAt = h.now
        h.advance(by: 1)
        XCTAssertEqual(connectTimes(h, since: readyAgainAt), [0.5])
        XCTAssertNotNil(h.engine.currentSession)
    }

    /// (c) Switched off while a session is open: the switch alone closes nothing (the coordinator closes a session with
    /// the transport's `resetSession()` after switching off). A session closed afterwards is not reopened.
    func testSwitchedOffWhileASessionIsOpenDoesNotCloseIt() {
        let h = Harness(config: appConfig(enabled: true, initialDelay: 0))
        h.connect()
        guard let session = h.engine.currentSession else { return XCTFail("no session") }
        h.clearEvents()
        h.engine.setAutoConnect(appAutoConnect(enabled: false, initialDelay: 0), now: h.now)
        h.pump()
        h.advance(by: 60)
        XCTAssertEqual(h.engine.currentSession?.sessionID, session.sessionID)
        XCTAssertTrue(h.closedSessions.isEmpty)
        XCTAssertTrue(h.sentFrames(ofType: .rfcommDisconnect).isEmpty)
        XCTAssertEqual(h.engine.autoConnectStatus, .disabled)
        // The explicit close that follows (`resetSession`): closed, and with the switch off nothing reopens it.
        h.engine.rfcommDisconnect(now: h.now)
        h.pump()
        h.advance(by: 60)
        XCTAssertNil(h.engine.currentSession)
        XCTAssertEqual(h.sentFrames(ofType: .rfcommConnect).count, 1)
    }

    /// (d) On, with the RFCOMM session open for a long time (CarPlay with Bluetooth kept): no
    /// further RFCOMM_CONNECT, the session and the link stay (heartbeats keep running).
    func testOnWithASessionOpenForHalfAnHourIssuesNoFurtherConnects() {
        let h = Harness(config: appConfig(enabled: true, initialDelay: 0))
        h.connect()
        guard let session = h.engine.currentSession else { return XCTFail("no session") }
        h.advance(by: 1800)
        XCTAssertEqual(h.sentFrames(ofType: .rfcommConnect).count, 1)
        XCTAssertEqual(h.engine.currentSession?.sessionID, session.sessionID)
        XCTAssertEqual(h.engine.autoConnectStatus, .sessionOpen)
        XCTAssertTrue(h.linkCloseReasons.isEmpty)
        XCTAssertTrue(h.closedSessions.isEmpty)
        XCTAssertGreaterThan(h.sentFrames(ofType: .ping).count, 10)
    }

    /// (e) On, and the phone closes a long-open session (e.g. mid-AirPlay): the bridge pages it again `reopenDelay` (3 s)
    /// later and, while the phone does not answer, keeps retrying with the back-off (3, 6, 12, 24 s …). This is what the
    /// coordinator's hold (`BridgeAutoConnectPolicy.holdOffDuringAirPlay`: switched off until AirPlay has ended)
    /// prevents during AirPlay.
    func testOnAndTheSessionClosedByThePhoneIsReconnectedPerTheBackOff() {
        let h = Harness(config: appConfig(enabled: true, initialDelay: 0))
        h.connect()
        h.advance(by: 600)   // a stable session
        h.bridge.config.connectFailure = .btError   // the phone does not answer pages for a while
        h.bridge.phoneClose()
        h.pump()
        let closedAt = h.now
        XCTAssertNil(h.engine.currentSession)
        h.advance(by: 30)
        XCTAssertEqual(connectTimes(h, since: closedAt), [3, 6, 12, 24])
        XCTAssertNil(h.engine.currentSession)
        // The phone answers again: the next attempt (24 s later, at +48 s) opens a new session.
        h.bridge.config.connectFailure = nil
        h.advance(by: 18)
        XCTAssertEqual(connectTimes(h, since: closedAt), [3, 6, 12, 24, 48])
        XCTAssertEqual(h.engine.currentSession?.sessionID, 2)

        // A stable session closed by the phone, and the phone answering at once: reopened 3 s later.
        h.advance(by: 600)
        h.bridge.phoneClose()
        h.pump()
        let closedAgainAt = h.now
        h.advance(by: 2.9)
        XCTAssertNil(h.engine.currentSession)
        h.advance(by: 0.1)
        XCTAssertEqual(connectTimes(h, since: closedAgainAt), [3])
        XCTAssertEqual(h.engine.currentSession?.sessionID, 3)
    }

    /// (e') The same with the switch off when the session closes (the coordinator's hold during AirPlay): no page at all
    /// until it is switched on again (AirPlay ended + the debounce), then at once.
    func testOffWhenThePhoneClosesTheSessionPagesNothingUntilSwitchedOn() {
        let h = Harness(config: appConfig(enabled: true, initialDelay: 0))
        h.connect()
        h.advance(by: 600)
        h.bridge.phoneClose()
        h.pump()
        h.engine.setAutoConnect(appAutoConnect(enabled: false, initialDelay: 0), now: h.now)   // the hold, next turn
        h.pump()
        h.advance(by: 300)
        XCTAssertEqual(h.sentFrames(ofType: .rfcommConnect).count, 1)
        XCTAssertNil(h.engine.currentSession)
        let onAt = h.now
        h.engine.setAutoConnect(appAutoConnect(enabled: true, initialDelay: 0), now: h.now)
        h.pump()
        XCTAssertEqual(connectTimes(h, since: onAt), [0])
        XCTAssertEqual(h.engine.currentSession?.sessionID, 2)
    }

    // MARK: The bridge link kept while the app is in the foreground (`BridgeLinkPolicy`)

    /// (f) The idle link outside a session (launch, between sessions) for four hours: it stays READY on the heartbeat
    /// alone (the bridge's idle timeout is 15 s: the host writes at least every idle/3 = 5 s, §9.2), and the bridge never
    /// pages the phone.
    func testIdleLinkOutsideASessionStaysUpForHoursAndPagesNothing() {
        let h = Harness(config: appConfig(enabled: false))
        h.connect()
        let readyAt = h.now
        h.advance(by: 4 * 3600)
        XCTAssertEqual(h.engine.phase, .ready)
        XCTAssertTrue(h.linkCloseReasons.isEmpty)
        XCTAssertTrue(h.sentFrames(ofType: .rfcommConnect).isEmpty)
        XCTAssertEqual(h.engine.autoConnectStatus, .disabled)
        let writes = h.timedFrames.filter { $0.0 >= readyAt }.map(\.0)
        let gaps = zip(writes.dropFirst(), writes).map { $0 - $1 }
        XCTAssertLessThanOrEqual(gaps.max() ?? .infinity, 5 + 1e-6, "a frame at least every idle/3")
        let pings = h.sentFrames(ofType: .ping).count
        XCTAssertGreaterThanOrEqual(pings, 4 * 3600 / 5 - 2)
        XCTAssertLessThanOrEqual(pings, 4 * 3600 / 5 + 2, "no more than one heartbeat per idle/3")
    }

    /// (g) Disconnect while the bridge is still paging the phone, with the link kept: switched off, the page cancelled
    /// (RFCOMM_DISCONNECT(0), as `WirelessBridgeCoordinator.stop` does through `resetPhoneConnection`), and from then on
    /// no RFCOMM_CONNECT — for an hour, and after the link dropped and came back (bridge power-cycled). The next Connect
    /// pages at once.
    func testSessionStoppedWithTheLinkKeptPagesNothingAfterwards() {
        var bridge = FakeBridge.Config()
        bridge.connectStaysPending = true   // the phone does not answer the page
        let h = Harness(config: appConfig(enabled: true, initialDelay: 0), bridge: bridge)
        h.connect()
        XCTAssertEqual(h.sentFrames(ofType: .rfcommConnect).count, 1)
        h.advance(by: 3)
        h.engine.setAutoConnect(appAutoConnect(enabled: false, initialDelay: 0), now: h.now)
        h.engine.rfcommDisconnect(sessionID: 0, now: h.now)
        h.pump()
        XCTAssertEqual(h.engine.rfcommState, .idle)
        h.advance(by: 3600)
        XCTAssertEqual(h.sentFrames(ofType: .rfcommConnect).count, 1)
        XCTAssertNil(h.engine.currentSession)
        XCTAssertEqual(h.engine.phase, .ready)
        XCTAssertTrue(h.linkCloseReasons.isEmpty)

        h.dropTCP()
        h.advance(by: 2)
        h.connect()
        h.advance(by: 600)
        XCTAssertEqual(h.sentFrames(ofType: .rfcommConnect).count, 1, "off is kept across the new link")

        h.bridge.config.connectStaysPending = false
        let onAt = h.now
        h.engine.setAutoConnect(appAutoConnect(enabled: true, initialDelay: 0), now: h.now)
        h.pump()
        XCTAssertEqual(connectTimes(h, since: onAt), [0])
        XCTAssertNotNil(h.engine.currentSession)
    }
}
