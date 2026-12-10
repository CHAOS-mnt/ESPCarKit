// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import DeviceModel

/// The sequences are written as `WirelessBridgeCoordinator` reports them; the facts are what the transport reports at that
/// moment (`ESP32Transport`: key stored, pairing running, wants a link, gave up).
final class BridgeLinkPolicyTests: XCTestCase {
    private typealias Facts = BridgeLinkPolicy.Facts

    private static let idle = Facts(paired: true, transportWantsLink: false)
    private static let pursuing = Facts(paired: true, transportWantsLink: true)
    private static let gaveUp = Facts(paired: true, transportWantsLink: true, transportGaveUp: true)
    private static let unpairedIdle = Facts(paired: false, transportWantsLink: false)

    private func active() -> BridgeLinkPolicy {
        var p = BridgeLinkPolicy()
        p.appBecameActive()
        return p
    }

    // MARK: Launch

    func testNothingBeforeTheAppIsActive() {
        let p = BridgeLinkPolicy()
        XCTAssertEqual(p.offReason(Self.idle), .appInBackground)
        XCTAssertEqual(p.action(Self.idle), .none)
    }

    func testLaunchWithAPairedBridgeConnectsOnceAndThenKeepsIt() {
        var p = BridgeLinkPolicy()
        XCTAssertTrue(p.appBecameActive())
        XCTAssertTrue(p.wantsLink(Self.idle))
        XCTAssertEqual(p.action(Self.idle), .connect)
        // The transport connects / reconnects by itself from here: nothing more to do, whatever happens to the link.
        XCTAssertEqual(p.action(Self.pursuing), .none)
    }

    func testLaunchWithoutAPairedBridgeMakesNoAttempt() {
        let p = active()
        XCTAssertEqual(p.offReason(Self.unpairedIdle), .notPaired)
        XCTAssertEqual(p.action(Self.unpairedIdle), .none)
        XCTAssertEqual(p.action(Self.unpairedIdle, retryNow: true), .none, "not even for Connect")
        // A transport that wants a link without a key (it fails at once) is released.
        XCTAssertEqual(p.action(Facts(paired: false, transportWantsLink: true, transportGaveUp: true)), .disconnect)
    }

    // MARK: Background / foreground

    func testBackgroundReleasesTheLinkAndForegroundConnectsAgain() {
        var p = active()
        p.appEnteredBackground()
        XCTAssertEqual(p.offReason(Self.pursuing), .appInBackground)
        XCTAssertEqual(p.action(Self.pursuing), .disconnect)
        XCTAssertEqual(p.action(Self.idle), .none)
        XCTAssertEqual(p.action(Self.idle, retryNow: true), .none)
        XCTAssertTrue(p.appBecameActive())
        XCTAssertEqual(p.action(Self.idle), .connect)
    }

    func testBecomingActiveWithoutBackgroundChangesNothing() {
        var p = active()
        p.transportGaveUp()
        XCTAssertFalse(p.appBecameActive(), "Control Center / an alert: still active")
        XCTAssertTrue(p.stoppedAfterFailure)
        XCTAssertEqual(p.action(Self.gaveUp), .none)
    }

    // MARK: Failures

    func testAFailureThatRetryingCannotFixStaysStoppedUntilTheUser() {
        var p = active()
        p.transportGaveUp()
        XCTAssertEqual(p.offReason(Self.gaveUp), .stoppedAfterFailure)
        XCTAssertEqual(p.action(Self.gaveUp), .none, "the failed transport is left showing its failure")
        // Even if the transport went idle meanwhile, nothing connects automatically.
        XCTAssertEqual(p.action(Self.idle), .none)
        XCTAssertEqual(p.action(Self.idle, retryNow: true), .none, "retryNow alone is not the user's reset")
        // Try Again / Connect.
        p.userRetried()
        XCTAssertEqual(p.action(Self.gaveUp), .connect)
        XCTAssertEqual(p.action(Self.gaveUp, retryNow: true), .connect)
    }

    func testReturningFromTheBackgroundRetriesOnceAfterAFailure() {
        var p = active()
        p.transportGaveUp()
        p.appEnteredBackground()
        XCTAssertEqual(p.action(Self.gaveUp), .disconnect)
        XCTAssertEqual(p.action(Self.idle), .none)
        p.appBecameActive()
        XCTAssertEqual(p.action(Self.idle), .connect)
        // The same failure again: stopped again, until the next user action or return to the app.
        p.transportGaveUp()
        XCTAssertEqual(p.action(Self.gaveUp), .none)
    }

    // MARK: Session start / stop

    func testConnectWhileTheLinkIsComingUpRetriesNowWithoutDisturbingIt() {
        let p = active()
        // Connect on a card: `connect()` resets the back-off and starts an attempt only if none runs.
        XCTAssertEqual(p.action(Self.pursuing, retryNow: true), .connect)
        // Every other decision leaves a connecting / connected transport alone (session start / stop are not facts).
        XCTAssertEqual(p.action(Self.pursuing), .none)
    }

    // MARK: Pairing

    func testPairingOwnsTheTransportUntilItEnds() {
        var p = active()
        p.userRetried()   // Pair is a user action
        for wants in [false, true] {
            let pairing = Facts(paired: false, pairingInProgress: true, transportWantsLink: wants)
            XCTAssertEqual(p.action(pairing), .none)
            XCTAssertEqual(p.action(pairing, retryNow: true), .none)
        }
        p.appEnteredBackground()
        XCTAssertEqual(p.action(Facts(paired: true, pairingInProgress: true, transportWantsLink: true)), .none)
        p.appBecameActive()
        // Paired: the transport continues on the pairing connection with the new key — nothing to do.
        XCTAssertEqual(p.action(Self.pursuing), .none)
        // Failed or cancelled without a link to resume: the stored key (if any) is connected again.
        XCTAssertEqual(p.action(Self.idle), .connect)
        XCTAssertEqual(p.action(Self.unpairedIdle), .none)
    }

    func testPairingFinishedInTheBackgroundReleasesTheLink() {
        var p = active()
        p.appEnteredBackground()
        XCTAssertEqual(p.action(Self.pursuing), .disconnect)
    }

    // MARK: Forget

    func testForgetTakesTheLinkDownAndMakesNoFurtherAttempt() {
        var p = active()
        p.transportGaveUp()
        p.forgetStarted()
        XCTAssertEqual(p.offReason(Self.pursuing), .forgetting)
        XCTAssertEqual(p.action(Self.pursuing), .disconnect)
        XCTAssertEqual(p.action(Self.gaveUp), .disconnect, "also a given-up transport is released")
        p.forgetFinished()
        XCTAssertFalse(p.stoppedAfterFailure)
        XCTAssertEqual(p.action(Self.unpairedIdle), .none)
        XCTAssertEqual(p.action(Self.unpairedIdle, retryNow: true), .none)
        // Paired again later (the pairing connection continues with the new key).
        XCTAssertEqual(p.action(Self.pursuing), .none)
    }

    // MARK: CarPlay (no bridge search during an AirPlay session)

    private static func carPlay(_ f: Facts) -> Facts {
        var f = f
        f.airPlayActive = true
        return f
    }

    func testAirPlayDefaultsToFalse() {
        XCTAssertFalse(Self.idle.airPlayActive)
        XCTAssertFalse(active().searchPaused(Self.pursuing))
    }

    func testCarPlayKeepsALinkThatIsUpOrBeingPursuedAndStartsNoNewAttempt() {
        let p = active()
        let pursuing = Self.carPlay(Self.pursuing)
        XCTAssertTrue(p.wantsLink(pursuing))
        XCTAssertTrue(p.searchPaused(pursuing))
        XCTAssertEqual(p.action(pursuing), .none, "never a disconnect of a healthy link because of AirPlay")
        XCTAssertEqual(p.action(pursuing, retryNow: true), .none, "Connect / Try Again search nothing during CarPlay")
        // A transport that is not pursuing the link (not expected during a session) is not connected either.
        let idle = Self.carPlay(Self.idle)
        XCTAssertTrue(p.searchPaused(idle))
        XCTAssertEqual(p.action(idle), .none)
        XCTAssertEqual(p.action(idle, retryNow: true), .none)
    }

    func testCarPlayEndingLeavesTheResumeToTheTransport() {
        let p = active()
        XCTAssertTrue(p.searchPaused(Self.carPlay(Self.pursuing)))
        // Decided again with AirPlay over: the pause ends and the transport (still wanting the link) searches again by
        // itself — nothing to do here.
        XCTAssertFalse(p.searchPaused(Self.pursuing))
        XCTAssertEqual(p.action(Self.pursuing), .none)
        // An idle transport is connected as at any other time; a session restart's Connect connects (Fit to Window's
        // full reconnect: stop, then start with no control connection counted).
        XCTAssertEqual(p.action(Self.idle), .connect)
        XCTAssertEqual(p.action(Self.pursuing, retryNow: true), .connect)
    }

    func testBackgroundDuringCarPlayReleasesTheLinkWithoutAPause() {
        var p = active()
        p.appEnteredBackground()
        let pursuing = Self.carPlay(Self.pursuing)
        XCTAssertFalse(p.searchPaused(pursuing), "a link that is not wanted is released, not paused")
        XCTAssertEqual(p.action(pursuing), .disconnect)
        XCTAssertEqual(p.action(Self.carPlay(Self.idle)), .none)
    }

    func testNotPairedOrForgettingDuringCarPlayIsNoPause() {
        var p = active()
        let unpaired = Self.carPlay(Facts(paired: false, transportWantsLink: true))
        XCTAssertFalse(p.searchPaused(unpaired))
        XCTAssertEqual(p.action(unpaired), .disconnect)
        p.forgetStarted()
        XCTAssertFalse(p.searchPaused(Self.carPlay(Self.pursuing)))
        XCTAssertEqual(p.action(Self.carPlay(Self.pursuing)), .disconnect)
    }

    func testAFailureDuringCarPlayStaysStoppedAndIsNoPause() {
        var p = active()
        p.transportGaveUp()
        let gaveUp = Self.carPlay(Self.gaveUp)
        XCTAssertFalse(p.searchPaused(gaveUp), "the given-up transport makes no attempt anyway")
        XCTAssertEqual(p.action(gaveUp), .none)
        XCTAssertEqual(p.action(gaveUp, retryNow: true), .none)
        // Try Again during CarPlay ends the stop, but nothing is searched until CarPlay ends.
        p.userRetried()
        XCTAssertTrue(p.searchPaused(gaveUp))
        XCTAssertEqual(p.action(gaveUp, retryNow: true), .none)
        // CarPlay over: connected again.
        XCTAssertFalse(p.searchPaused(Self.gaveUp))
        XCTAssertEqual(p.action(Self.gaveUp), .connect)
    }

    func testPairingDuringCarPlayIsStillLeftAlone() {
        let p = active()
        let pairing = Self.carPlay(Facts(paired: true, pairingInProgress: true, transportWantsLink: true))
        XCTAssertEqual(p.action(pairing), .none)
        XCTAssertEqual(p.action(pairing, retryNow: true), .none)
    }

    // MARK: Log text

    func testDescription() {
        var p = BridgeLinkPolicy()
        XCTAssertEqual(p.description, "off: app in the background")
        p.appBecameActive()
        XCTAssertEqual(p.description, "on while paired")
        p.transportGaveUp()
        XCTAssertEqual(p.description, "off: stopped after a failure (Try Again or Connect retries)")
    }
}
