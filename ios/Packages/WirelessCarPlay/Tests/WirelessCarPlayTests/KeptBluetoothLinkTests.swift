// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import TDSCarKitCore
@testable import WirelessCarPlay

/// The RFCOMM session / iAP2 link stays up during CarPlay (the phone's `disableBluetooth` is not
/// honoured), and Fit to Window invites the phone again over it (`WirelessCarPlaySession.inviteAgain`). The
/// session side and the recovery policy's view of a link that stays open through an AirPlay session.
final class KeptBluetoothLinkTests: XCTestCase {
    private func bootstrapped() -> Harness {
        let harness = Harness()
        harness.phone.scriptPlayPortOrder()
        harness.connect()
        harness.run(for: 2000)
        XCTAssertEqual(harness.phone.received(IAP2MessageID.carPlayStartSession).count, 1)
        return harness
    }

    private func lines(_ harness: Harness, containing text: String) -> [String] {
        harness.session.log.map(\.message).filter { $0.contains(text) }
    }

    // MARK: Session: a second invitation on the same link

    func testInviteAgainSendsTheSameStartSessionOnTheOpenLink() throws {
        let harness = bootstrapped()
        XCTAssertNil(harness.session.invitationUnavailableReason)
        harness.session.holdsStartSession = true   // AirPlay active
        XCTAssertFalse(harness.session.inviteAgain(reason: "test"), "never while StartSession is held")
        harness.session.holdsStartSession = false

        XCTAssertTrue(harness.session.inviteAgain(reason: "Fit to Window"))
        harness.run(for: 1000)
        let invitations = harness.phone.received(IAP2MessageID.carPlayStartSession)
        XCTAssertEqual(invitations.count, 2)
        XCTAssertEqual(invitations[1].encoded, invitations[0].encoded, "the bootstrap's own message, same contents")
        XCTAssertTrue(harness.events.contains(.startSessionSent(count: 2)))
        XCTAssertEqual(harness.session.status.counters.startSessionsSent, 2)
        XCTAssertEqual(lines(harness, containing: "unsolicited: no 0x4300 from the phone since the last one").count, 1)
        XCTAssertNil(harness.session.status.lastError)
        XCTAssertEqual(harness.session.status.linkState, .normal)
    }

    func testInviteAgainAnswersAHeldAvailabilityAndUsesTheNewEndpoint() throws {
        let harness = bootstrapped()
        harness.session.holdsStartSession = true
        harness.phone.send(IAP2MessageID.carPlayAvailability)   // the phone re-announces during the refit
        harness.run(for: 500)
        XCTAssertEqual(harness.phone.received(IAP2MessageID.carPlayStartSession).count, 1, "held")

        var endpoint = harness.session.configuration.receiver
        endpoint.airPlayPort = 50_123   // the restarted listener had to take another port
        harness.session.updateReceiverEndpoint(endpoint)
        harness.session.holdsStartSession = false
        XCTAssertTrue(harness.session.inviteAgain(reason: "Fit to Window"))
        harness.run(for: 1000)
        let invitation = try XCTUnwrap(harness.phone.received(IAP2MessageID.carPlayStartSession).last)
        XCTAssertEqual(try invitation.parameters().first { $0.id == 2 }?.value, IAP2Param.u32(2, 50_123).value)
        XCTAssertEqual(lines(harness, containing: "answers the phone's held 0x4300").count, 1)
        // The held request was consumed: answering it again sends nothing.
        harness.session.answerHeldStartSession()
        harness.run(for: 1000)
        XCTAssertEqual(harness.phone.received(IAP2MessageID.carPlayStartSession).count, 2)
    }

    func testInviteAgainNeedsAnIdentifiedAndAuthenticatedLink() {
        let harness = Harness()
        XCTAssertEqual(harness.session.invitationUnavailableReason, "the bootstrap is not running")
        harness.session.start()
        XCTAssertNotNil(harness.session.invitationUnavailableReason)
        XCTAssertFalse(harness.session.inviteAgain(reason: "test"), "no transport session")

        // A link that has not identified yet.
        harness.phone.onLinkUp = { _ in }   // the phone never starts identification
        harness.connect()
        harness.run(for: 1000)
        XCTAssertEqual(harness.session.status.linkState, .normal)
        XCTAssertNotNil(harness.session.invitationUnavailableReason)
        XCTAssertFalse(harness.session.inviteAgain(reason: "test"))
        XCTAssertTrue(harness.phone.received(IAP2MessageID.carPlayStartSession).isEmpty)

        // The RFCOMM session closes: nothing to invite over.
        harness.transport.closeSession(reason: .remote)
        XCTAssertEqual(harness.session.invitationUnavailableReason, "no Bluetooth (RFCOMM) session with an iAP2 link")
        XCTAssertFalse(harness.session.inviteAgain(reason: "test"))
    }

    /// Bluetooth kept for a whole CarPlay session: the phone keeps sending the updates the accessory subscribed to
    /// (now playing, call state, …) and we send nothing; for ten minutes the link stays `.normal`, every update is
    /// acknowledged and consumed (counted, rate-limited in the log, never answered), no timeout, no error.
    func testLinkStaysHealthyForTenMinutesOfUpdates() {
        let harness = bootstrapped()
        harness.session.holdsStartSession = true   // AirPlay active
        let sentBefore = harness.session.status.counters.messagesSent
        for second in 0..<600 {
            harness.phone.send(IAP2MessageID.nowPlayingUpdate, [IAP2Param.u8(0, 1)])
            if second % 30 == 0 { harness.phone.send(IAP2MessageID.callStateUpdate, [IAP2Param.string(0, "")]) }
            harness.run(for: 1000)
        }
        let status = harness.session.status
        XCTAssertEqual(status.linkState, .normal)
        XCTAssertEqual(status.counters.unknownMessages, 620)
        XCTAssertEqual(status.counters.messagesSent, sentBefore, "updates are not answered")
        XCTAssertEqual(status.timeouts, [])
        XCTAssertNil(status.lastError)
        XCTAssertEqual(status.counters.linkFailures, 0)
        XCTAssertFalse(harness.events.contains { if case .linkDown = $0 { return true } else { return false } })
        XCTAssertLessThan(harness.session.log.count, harness.session.configuration.logCapacity + 1)
        // Still able to carry an invitation afterwards (Fit to Window).
        harness.session.holdsStartSession = false
        XCTAssertTrue(harness.session.inviteAgain(reason: "Fit to Window"))
    }

    // MARK: Recovery policy with the RFCOMM session open through AirPlay

    private func policyWithOpenSessionInAirPlay(at t: Double = 0) -> BootstrapRecoveryPolicy {
        var policy = BootstrapRecoveryPolicy()
        policy.activate(now: t)
        policy.transportSessionOpened(now: t)
        policy.linkUp(now: t + 1)
        policy.stageChanged(.ready, now: t + 2)
        policy.startSessionSent(now: t + 3)
        policy.airPlayControlConnected(now: t + 4)
        policy.airPlaySessionEstablished(now: t + 5)
        return policy
    }

    func testOpenRFCOMMDuringALongAirPlaySessionNeverResets() {
        var policy = policyWithOpenSessionInAirPlay()
        for minute in 1...30 {
            XCTAssertEqual(policy.evaluate(now: Double(minute) * 60), .noAction(nextDeadline: nil))
        }
        XCTAssertEqual(policy.state(now: 1800), .pausedAirPlayActive)
        // Even a dead iAP2 link during AirPlay waits for AirPlay to end.
        policy.linkDead(now: 1801)
        XCTAssertEqual(policy.evaluate(now: 1900), .noAction(nextDeadline: nil))
        policy.airPlayControlConnectionsClosed(now: 2000)
        XCTAssertEqual(policy.evaluate(now: 2001), .noAction(nextDeadline: 2002))
        XCTAssertEqual(policy.evaluate(now: 2002), .resetTransportSession(.linkDead(seconds: 2)))
    }

    /// The AirPlay session ends by itself (the phone left) with RFCOMM still open: one reset after `reinviteDelay`
    /// (5 s) unless the app re-invites first; repeated endings without a working session in between are spaced by the
    /// backoff (20 s, doubling) and stop after 8 resets — no invitation storm.
    func testSessionEndWithOpenRFCOMMResetsOnceThenBacksOff() {
        var policy = policyWithOpenSessionInAirPlay()
        policy.airPlayControlConnectionsClosed(now: 100)
        XCTAssertEqual(policy.evaluate(now: 104), .noAction(nextDeadline: 105))
        XCTAssertEqual(policy.evaluate(now: 105), .resetTransportSession(.airPlayEnded(seconds: 5)))
        XCTAssertEqual(policy.evaluate(now: 105), .noAction(nextDeadline: nil), "one decision per trigger")

        // The new RFCOMM session invites; the phone connects briefly and leaves again (no video): the next reset waits
        // for the backoff gap.
        policy.transportSessionClosed(now: 105.5, local: true)
        policy.transportSessionOpened(now: 106)
        policy.startSessionSent(now: 110)
        policy.airPlayControlConnected(now: 111)
        policy.airPlayControlConnectionsClosed(now: 112, reachedRecord: false)
        XCTAssertEqual(policy.evaluate(now: 117), .noAction(nextDeadline: 125), "20 s after the first reset")
        XCTAssertEqual(policy.evaluate(now: 125), .resetTransportSession(.airPlayEnded(seconds: 13)))
        XCTAssertEqual(policy.currentResetGap, 40)
    }

    /// The app answers a 0x4300 held during AirPlay 4 s after it ended (the hold debounce): that StartSession is
    /// progress, so no reset 5 s after the end; the 75 s "no RTSP after StartSession" rule takes over.
    func testReinvitationOnTheOpenLinkReplacesTheReset() {
        var policy = policyWithOpenSessionInAirPlay()
        policy.airPlayControlConnectionsClosed(now: 100)
        policy.startSessionSent(now: 104)
        XCTAssertEqual(policy.evaluate(now: 105), .noAction(nextDeadline: 179))
        policy.airPlayControlConnected(now: 106)
        XCTAssertEqual(policy.evaluate(now: 500), .noAction(nextDeadline: nil))
    }
}
