// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import DeviceModel

/// The sequences are written as `WirelessBridgeCoordinator` reports them. The bridge link is up for as
/// long as the app is in the foreground (`BridgeLinkPolicy`), so it is up outside sessions too: screens report nothing
/// here, and outside a session auto-connect is off whatever the link does.
final class BridgeAutoConnectPolicyTests: XCTestCase {
    func testOffAtLaunch() {
        let p = BridgeAutoConnectPolicy()
        XCTAssertFalse(p.isEnabled)
        XCTAssertEqual(p.offReason, .noSession)
    }

    /// Guards against auto-connect staying off across sessions (Connect several times), with
    /// the link kept up between the sessions: on exactly while each session runs.
    func testLinkUpOutsideSessionsThenConnectTurnsItOnEachTime() {
        var p = BridgeAutoConnectPolicy()
        XCTAssertFalse(p.isEnabled, "the idle bridge link opens no RFCOMM session to the phone")
        for _ in 0..<4 {
            p.sessionStarted()
            XCTAssertTrue(p.isEnabled)
            p.sessionStopped()
            XCTAssertEqual(p.offReason, .noSession)
        }
    }

    func testPairAgainEndingDuringASessionChangesNothing() {
        var p = BridgeAutoConnectPolicy()
        p.sessionStarted()
        XCTAssertTrue(p.isEnabled)
        // A Pair Again ending (or reported ended by mistake) while a session runs: still on.
        p.phoneRepairEnded()
        XCTAssertTrue(p.isEnabled)
    }

    func testAddPhoneHoldsItOffUntilItClosesThenConnectTurnsItOn() {
        var p = BridgeAutoConnectPolicy()
        p.addPhoneOpened()
        XCTAssertEqual(p.offReason, .addPhoneOpen)
        p.addPhoneClosed()
        XCTAssertEqual(p.offReason, .noSession, "outside a session closing Add iPhone opens nothing")
        p.sessionStarted()
        XCTAssertTrue(p.isEnabled)
    }

    func testAddPhoneDuringASessionHoldsItOffAndClosingResumes() {
        var p = BridgeAutoConnectPolicy()
        p.sessionStarted()
        p.addPhoneOpened()
        XCTAssertEqual(p.offReason, .addPhoneOpen)
        p.addPhoneClosed()
        XCTAssertTrue(p.isEnabled)
    }

    func testConnectWhileAddPhoneIsOpenStaysOffUntilItCloses() {
        var p = BridgeAutoConnectPolicy()
        p.addPhoneOpened()
        p.sessionStarted()   // e.g. Fit to Window's delayed Connect
        XCTAssertEqual(p.offReason, .addPhoneOpen)
        p.addPhoneClosed()
        XCTAssertTrue(p.isEnabled)
    }

    /// The iPhone's `disableBluetooth` (after RECORD, every session) is not honoured. Auto-connect
    /// stays on and nothing changes, so the coordinator has no reason to close the open RFCOMM session (it closes one
    /// only after this policy switched auto-connect off).
    func testDisableBluetoothDuringASessionKeepsAutoConnectOnAndClosesNothing() {
        var p = BridgeAutoConnectPolicy()
        p.sessionStarted()
        let before = p
        p.phoneAskedToDropBluetooth()
        XCTAssertEqual(p, before)
        XCTAssertTrue(p.isEnabled)
        XCTAssertNil(p.offReason)
        XCTAssertFalse(p.heldOffDuringAirPlay)
        // Several times (once per control connection), and AirPlay ending afterwards: still on.
        p.phoneAskedToDropBluetooth()
        p.endHoldDuringAirPlay()
        XCTAssertTrue(p.isEnabled)
        XCTAssertEqual(p.description, "on")
    }

    func testDisableBluetoothOutsideASessionChangesNothing() {
        var p = BridgeAutoConnectPolicy()
        p.phoneAskedToDropBluetooth()
        XCTAssertEqual(p, BridgeAutoConnectPolicy())
        XCTAssertEqual(p.offReason, .noSession)
    }

    /// The phone dropped RFCOMM by itself during AirPlay: held off (the bridge would page it again 3 s later) until
    /// AirPlay has ended + the debounce, then on again. `disableBluetooth` meanwhile neither ends nor extends the hold.
    func testRFCOMMClosedDuringAirPlayHoldsItOffUntilAirPlayEnds() {
        var p = BridgeAutoConnectPolicy()
        p.sessionStarted()
        XCTAssertTrue(p.holdOffDuringAirPlay())
        XCTAssertEqual(p.offReason, .heldOffDuringAirPlay)
        p.phoneAskedToDropBluetooth()
        XCTAssertEqual(p.offReason, .heldOffDuringAirPlay)
        p.endHoldDuringAirPlay()   // AirPlay ended + the debounce
        XCTAssertTrue(p.isEnabled)
    }

    func testNoHoldForAirPlayWithoutASession() {
        var p = BridgeAutoConnectPolicy()
        XCTAssertFalse(p.holdOffDuringAirPlay())
        XCTAssertEqual(p, BridgeAutoConnectPolicy())
    }

    /// Session stop: off, and nothing of that session (hold for AirPlay, Pair Again) carries over to the next Connect.
    func testSessionStopEndsTheSessionsHoldsAndTheNextConnectIsOn() {
        var p = BridgeAutoConnectPolicy()
        p.sessionStarted()
        p.phoneRepairRequested()
        p.holdOffDuringAirPlay()
        p.sessionStopped()
        XCTAssertEqual(p.offReason, .noSession)
        XCTAssertFalse(p.heldOffDuringAirPlay)
        XCTAssertFalse(p.phoneRepairPending)
        p.sessionStarted()
        XCTAssertTrue(p.isEnabled)
    }

    /// Connect pending (the receiver starting, or Fit to Window's wait), Pair Again on that
    /// phone (on outside a session), then Cancel. The receiver stops before the bootstrap started; the coordinator's
    /// `stop()` reports the stop anyway when a Pair Again is pending, so auto-connect is off outside a session.
    func testReceiverStoppedBeforeTheBootstrapStartedEndsAPairAgain() {
        var p = BridgeAutoConnectPolicy()
        p.phoneRepairRequested()
        XCTAssertTrue(p.isEnabled)
        XCTAssertEqual(p.description, "on (Pair Again)")
        p.sessionStopped()   // `stop()`'s early return, with `phoneRepairPending`
        XCTAssertEqual(p.offReason, .noSession)
        XCTAssertFalse(p.phoneRepairPending)
        XCTAssertEqual(p, BridgeAutoConnectPolicy())
        p.sessionStarted()   // the next Connect
        XCTAssertTrue(p.isEnabled)
    }

    func testRestartEndsAHoldLeftFromTheEarlierBootstrap() {
        var p = BridgeAutoConnectPolicy()
        p.sessionStarted()
        p.holdOffDuringAirPlay()
        p.sessionStarted()
        XCTAssertTrue(p.isEnabled)
    }

    /// Fit to Window's fast path: the session keeps running (no policy event), so auto-connect stays on and the kept
    /// RFCOMM session carries the new invitation.
    func testFitToWindowFastPathKeepsItOn() {
        var p = BridgeAutoConnectPolicy()
        p.sessionStarted()
        p.phoneAskedToDropBluetooth()   // the old AirPlay session's request
        XCTAssertTrue(p.isEnabled)
    }

    /// Fit to Window's full reconnect (also the fast path's fallback): stop, 4 s, Connect on the same phone. A hold
    /// (RFCOMM dropped during AirPlay, which makes the fast path unavailable) ends with the stop.
    func testFitToWindowFullReconnect() {
        var p = BridgeAutoConnectPolicy()
        p.sessionStarted()
        p.holdOffDuringAirPlay()
        p.sessionStopped()
        XCTAssertFalse(p.isEnabled)
        XCTAssertFalse(p.heldOffDuringAirPlay)
        p.sessionStarted()
        XCTAssertTrue(p.isEnabled)
    }

    func testPairAgainOutsideASessionUntilItIsOver() {
        var p = BridgeAutoConnectPolicy()
        p.phoneRepairRequested()
        XCTAssertTrue(p.isEnabled)
        p.phoneRepairEnded()
        XCTAssertEqual(p.offReason, .noSession)
    }

    func testPairAgainNeverOverridesAddPhone() {
        var p = BridgeAutoConnectPolicy()
        p.addPhoneOpened()
        p.phoneRepairRequested()
        XCTAssertEqual(p.offReason, .addPhoneOpen)
    }

    func testLogText() {
        var p = BridgeAutoConnectPolicy()
        XCTAssertEqual(p.description, "off: no session (Connect turns it on)")
        p.phoneRepairRequested()
        XCTAssertEqual(p.description, "on (Pair Again)")
        p.sessionStarted()
        XCTAssertEqual(p.description, "on")
        p.holdOffDuringAirPlay()
        XCTAssertEqual(p.description, "off: held off until CarPlay ends")
        p.addPhoneOpened()
        XCTAssertEqual(p.description, "off: Add iPhone is open")
    }
}
