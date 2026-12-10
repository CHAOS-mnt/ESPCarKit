// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import WirelessCarPlay

final class BootstrapRecoveryPolicyTests: XCTestCase {
    /// A policy with a running bootstrap and an open transport session at `t`.
    private func openPolicy(at t: Double = 0,
                            _ configuration: BootstrapRecoveryConfiguration = BootstrapRecoveryConfiguration())
        -> BootstrapRecoveryPolicy {
        var policy = BootstrapRecoveryPolicy(configuration: configuration)
        policy.activate(now: t)
        policy.transportSessionOpened(now: t)
        return policy
    }

    /// First time in [from, to] (step 0.5 s) at which the policy decides to reset, and its reason.
    private func firstReset(_ policy: inout BootstrapRecoveryPolicy, from: Double, to: Double)
        -> (time: Double, reason: BootstrapRecoveryReason)? {
        var t = from
        while t <= to {
            if case .resetTransportSession(let reason) = policy.evaluate(now: t) { return (t, reason) }
            t += 0.5
        }
        return nil
    }

    /// Simulates what the transport does after a reset: the session closes and a new one opens.
    private func reopen(_ policy: inout BootstrapRecoveryPolicy, at t: Double, local: Bool = true) {
        policy.transportSessionClosed(now: t, local: local)
        policy.transportSessionOpened(now: t + 0.5)
    }

    func testDefaults() {
        let c = BootstrapRecoveryConfiguration()
        XCTAssertEqual([c.linkDeadResetDelay, c.stallTimeout, c.postStartSessionTimeout, c.reinviteDelay,
                        c.minimumResetGap, c.maximumResetGap, c.establishedControlConnectionDuration],
                       [2, 30, 75, 5, 20, 120, 30])
        XCTAssertEqual(c.maximumConsecutiveAutomaticResets, 8)
    }

    // Rule 3

    func testStallWithoutProgressResetsAfterStallTimeout() {
        var policy = openPolicy()
        XCTAssertEqual(policy.evaluate(now: 1), .noAction(nextDeadline: 30))
        let reset = firstReset(&policy, from: 1, to: 100)
        XCTAssertEqual(reset?.time, 30)
        XCTAssertEqual(reset?.reason, .stalled(stage: .linking, seconds: 30))
        XCTAssertEqual(policy.state(now: 31), .resetRequested)
        XCTAssertEqual(policy.evaluate(now: 200), .noAction(nextDeadline: nil), "nothing more until the session reopens")
    }

    func testStageProgressRestartsTheStallTimer() {
        var policy = openPolicy()
        policy.stageChanged(.identifying, now: 10)
        policy.stageChanged(.authenticating, now: 25)
        XCTAssertEqual(policy.evaluate(now: 40), .noAction(nextDeadline: 55))
        // Repeating a stage or going backwards / failing is not progress.
        policy.stageChanged(.authenticating, now: 50)
        policy.stageChanged(.identifying, now: 51)
        policy.stageChanged(.authenticationFailed, now: 52)
        let reset = firstReset(&policy, from: 40, to: 100)
        XCTAssertEqual(reset?.time, 55)
        XCTAssertEqual(reset?.reason, .stalled(stage: .authenticating, seconds: 30))
    }

    func testStartSessionSentButNoRTSPIsAStall() {
        var policy = openPolicy()
        policy.linkUp(now: 1)
        policy.stageChanged(.ready, now: 2)
        policy.stageChanged(.wifiConfigurationSent, now: 3)
        policy.startSessionSent(now: 4)
        policy.stageChanged(.sessionRequested, now: 4)
        policy.stageChanged(.postTransportWiFiConfigurationSent, now: 5)
        XCTAssertEqual(policy.state(now: 35), .watching(stage: .postTransportWiFiConfigurationSent, seconds: 30, resetIn: 45))
        // After StartSession the longer post-StartSession timeout applies (the phone may be joining Wi-Fi).
        let reset = firstReset(&policy, from: 5, to: 200)
        XCTAssertEqual(reset?.time, 80)
        XCTAssertEqual(reset?.reason, .stalled(stage: .postTransportWiFiConfigurationSent, seconds: 75))
    }

    func testStallTimeoutBeforeStartSessionAndConfigurablePostStartSessionTimeout() {
        // Before StartSession: the 30 s stall rule, even when everything up to Wi-Fi configuration went fine.
        var before = openPolicy()
        before.linkUp(now: 1)
        before.stageChanged(.ready, now: 2)
        before.stageChanged(.wifiConfigurationSent, now: 3)
        XCTAssertEqual(firstReset(&before, from: 3, to: 200)?.time, 33)

        // After StartSession: `postStartSessionTimeout`, configurable.
        var after = openPolicy(BootstrapRecoveryConfiguration(stallTimeout: 30, postStartSessionTimeout: 10))
        after.linkUp(now: 1)
        after.stageChanged(.ready, now: 2)
        after.startSessionSent(now: 4)
        let reset = firstReset(&after, from: 4, to: 200)
        XCTAssertEqual(reset?.time, 14)
        XCTAssertEqual(reset?.reason, .stalled(stage: .sessionRequested, seconds: 10))
    }

    func testRTSPWithinTheWindowCancelsTheStall() {
        var policy = openPolicy()
        policy.startSessionSent(now: 4)
        policy.airPlayControlConnected(now: 20)
        XCTAssertNil(firstReset(&policy, from: 20, to: 1000), "never while AirPlay is active")
        XCTAssertEqual(policy.state(now: 500), .pausedAirPlayActive)
    }

    // Rule 2

    func testDeadLinkResetsAfterShortDelay() {
        var policy = openPolicy()
        policy.linkUp(now: 1)
        policy.stageChanged(.identifying, now: 1)
        policy.linkDead(now: 10)
        policy.stageChanged(.linkFailed, now: 10)
        XCTAssertEqual(policy.state(now: 11), .linkDead(seconds: 1, resetIn: 1))
        let reset = firstReset(&policy, from: 10, to: 100)
        XCTAssertEqual(reset?.time, 12)
        XCTAssertEqual(reset?.reason, .linkDead(seconds: 2))
    }

    // Rule 1

    func testNoResetWhileAirPlayIsActiveAndTimersPause() {
        var policy = openPolicy()
        policy.airPlayControlConnected(now: 1)
        policy.linkDead(now: 2)
        XCTAssertNil(firstReset(&policy, from: 2, to: 600))
        XCTAssertEqual(policy.evaluate(now: 600), .noAction(nextDeadline: nil))
        // AirPlay ends: the paused link-dead delay restarts from now.
        policy.airPlayControlConnectionsClosed(now: 600)
        let reset = firstReset(&policy, from: 600, to: 700)
        XCTAssertEqual(reset?.time, 602)
        XCTAssertEqual(reset?.reason, .linkDead(seconds: 2))
    }

    // Rule 4

    func testAirPlayEndedWithLiveLinkReinvitesAfterCooldown() {
        var policy = openPolicy()
        policy.linkUp(now: 1)
        policy.startSessionSent(now: 3)
        policy.airPlayControlConnected(now: 5)
        policy.airPlayControlConnectionsClosed(now: 300)
        XCTAssertEqual(policy.state(now: 302), .airPlayEnded(seconds: 2, resetIn: 3))
        let reset = firstReset(&policy, from: 300, to: 400)
        XCTAssertEqual(reset?.time, 305)
        XCTAssertEqual(reset?.reason, .airPlayEnded(seconds: 5))
    }

    func testNewControlConnectionWithinCooldownCancelsReinvite() {
        var policy = openPolicy()
        policy.airPlayControlConnected(now: 5)
        policy.airPlayControlConnectionsClosed(now: 100)
        XCTAssertNil(firstReset(&policy, from: 100, to: 103))
        policy.airPlayControlConnected(now: 103)
        XCTAssertNil(firstReset(&policy, from: 103, to: 500))
    }

    func testStartSessionAfterAirPlayEndedSwitchesToStallWatch() {
        var policy = openPolicy()
        policy.airPlayControlConnected(now: 5)
        policy.airPlayControlConnectionsClosed(now: 100)
        policy.startSessionSent(now: 103)   // the phone re-announced availability and was answered
        XCTAssertNil(firstReset(&policy, from: 103, to: 177.5), "no re-invite at t=105")
        XCTAssertEqual(firstReset(&policy, from: 178, to: 300)?.time, 178, "post-StartSession timeout (75 s)")
    }

    // Rule 5

    func testBackoffSpacesConsecutiveAutomaticResets() {
        var policy = openPolicy()
        var times: [Double] = []
        var t = 0.0
        for _ in 0..<6 {
            policy.linkDead(now: t)
            guard let reset = firstReset(&policy, from: t, to: t + 1000) else { return XCTFail("no reset") }
            times.append(reset.time)
            reopen(&policy, at: reset.time)
            t = reset.time + 0.5
        }
        // 2 s link-dead delay; then gaps 20, 40, 80, 120, 120 after the previous reset.
        XCTAssertEqual(times, [2, 22, 62, 142, 262, 382])
        XCTAssertEqual(policy.consecutiveAutomaticResets, 6)
        XCTAssertEqual(policy.currentResetGap, 120)
    }

    func testBackoffStateIsReported() {
        var policy = openPolicy()
        policy.linkDead(now: 0)
        _ = firstReset(&policy, from: 0, to: 10)            // t=2, gap now 20 s
        reopen(&policy, at: 2)
        policy.linkDead(now: 3)
        XCTAssertEqual(policy.evaluate(now: 6), .noAction(nextDeadline: 22))
        XCTAssertEqual(policy.state(now: 6), .backoff(remaining: 16, reason: .linkDead(seconds: 3)))
        XCTAssertEqual(policy.state(now: 6).description, "backoff 16 s (iAP2 link dead for 3 s with the RFCOMM session still open)")
    }

    func testBareControlConnectionDoesNotClearTheBackoffButAnEstablishedSessionDoes() {
        var policy = backedOffPolicy()
        policy.airPlayControlConnected(now: 70)
        XCTAssertEqual(policy.consecutiveAutomaticResets, 3, "a TCP connection alone proves nothing")
        XCTAssertEqual(policy.state(now: 71), .pausedAirPlayActive)
        policy.airPlaySessionEstablished(now: 72)   // first video frame
        XCTAssertEqual(policy.consecutiveAutomaticResets, 0)
        policy.airPlayControlConnectionsClosed(now: 73)
        policy.linkDead(now: 73)
        XCTAssertNil(policy.backoffUntil)
    }

    func testControlConnectionOpenLongEnoughCountsAsEstablished() {
        var short = backedOffPolicy()
        short.airPlayControlConnected(now: 70)
        short.airPlayControlConnectionsClosed(now: 99.5)
        XCTAssertEqual(short.consecutiveAutomaticResets, 3, "29.5 s < 30 s")

        var long = backedOffPolicy()
        long.airPlayControlConnected(now: 70)
        long.airPlayControlConnected(now: 80)   // a second connection does not restart the measurement
        long.airPlayControlConnectionsClosed(now: 100)
        XCTAssertEqual(long.consecutiveAutomaticResets, 0)
        XCTAssertNil(long.backoffUntil)

        var configured = openPolicy(BootstrapRecoveryConfiguration(establishedControlConnectionDuration: 5))
        configured.linkDead(now: 0)
        _ = firstReset(&configured, from: 0, to: 10)
        reopen(&configured, at: 2)
        configured.airPlayControlConnected(now: 3)
        configured.airPlayControlConnectionsClosed(now: 8)
        XCTAssertEqual(configured.consecutiveAutomaticResets, 0)
    }

    func testControlConnectionOpen31sWithoutRecordDoesNotClearTheBackoff() {
        var idle = backedOffPolicy()
        idle.airPlayControlConnected(now: 70)
        idle.airPlayControlConnectionsClosed(now: 101, reachedRecord: false)
        XCTAssertEqual(idle.consecutiveAutomaticResets, 3, "open 31 s but never reached RECORD")
        XCTAssertNotNil(idle.backoffUntil)

        var recorded = backedOffPolicy()
        recorded.airPlayControlConnected(now: 70)
        recorded.airPlayControlConnectionsClosed(now: 101, reachedRecord: true)
        XCTAssertEqual(recorded.consecutiveAutomaticResets, 0)
        XCTAssertNil(recorded.backoffUntil)
    }

    /// The idle-before-RECORD loop: connect, idle 31 s, closed by the receiver, reset, repeat: the gaps keep growing.
    func testIdleControlConnectionsClosedAt31sKeepTheBackoffGrowing() {
        var policy = openPolicy(BootstrapRecoveryConfiguration(reinviteDelay: 5))
        var times: [Double] = []
        var opened = 0.0
        for _ in 0..<5 {
            policy.airPlayControlConnected(now: opened + 0.5)
            policy.airPlayControlConnectionsClosed(now: opened + 31.5, reachedRecord: false)
            guard let reset = firstReset(&policy, from: opened + 31.5, to: opened + 2000) else { return XCTFail("no reset") }
            times.append(reset.time)
            reopen(&policy, at: reset.time)
            opened = reset.time + 0.5
        }
        let gaps = zip(times.dropFirst(), times).map { $0 - $1 }
        XCTAssertEqual(gaps, gaps.sorted())
        XCTAssertGreaterThan(gaps.last!, gaps.first!)
        XCTAssertEqual(policy.consecutiveAutomaticResets, 5)
    }

    /// A phone that connects to the receiver and closes again right away (probe, failed pair-verify) must not
    /// clear the backoff: without that, a reset every ~26 s forever.
    func testConnectThenCloseAfterOneSecondKeepsTheBackoffGrowing() {
        var policy = openPolicy(BootstrapRecoveryConfiguration(reinviteDelay: 5))
        var times: [Double] = []
        var opened = 0.0
        for _ in 0..<5 {
            policy.airPlayControlConnected(now: opened + 0.5)
            policy.airPlayControlConnectionsClosed(now: opened + 1.5)
            guard let reset = firstReset(&policy, from: opened + 1.5, to: opened + 1000) else { return XCTFail("no reset") }
            XCTAssertEqual(reset.reason, .airPlayEnded(seconds: Int((reset.time - opened - 1.5).rounded(.up))))
            times.append(reset.time)
            reopen(&policy, at: reset.time)
            opened = reset.time + 0.5
        }
        let gaps = zip(times.dropFirst(), times).map { $0 - $1 }
        XCTAssertEqual(gaps, [20, 40, 80, 120])
        XCTAssertEqual(policy.consecutiveAutomaticResets, 5)
    }

    func testBackoffClearedByManualResetAndSettingsChange() {
        var policy = backedOffPolicy()
        policy.manualReset(now: 70)
        XCTAssertEqual(policy.consecutiveAutomaticResets, 0)
        XCTAssertNil(policy.backoffUntil)
        XCTAssertEqual(policy.state(now: 70), .resetRequested)

        var other = backedOffPolicy()
        other.resetBackoff()
        XCTAssertNil(other.backoffUntil)
        // With no gap left, a dead link on the current session resets after just the 2 s delay.
        other.linkDead(now: 70)
        XCTAssertEqual(firstReset(&other, from: 70, to: 200)?.time, 72)
    }

    /// Three automatic resets done (at t=2, 22, 62; next gap 80 s); the session reopened at t=62.5.
    private func backedOffPolicy() -> BootstrapRecoveryPolicy {
        var policy = openPolicy()
        var t = 0.0
        for _ in 0..<3 {
            policy.linkDead(now: t)
            guard let reset = firstReset(&policy, from: t, to: t + 1000) else { XCTFail("no reset"); break }
            reopen(&policy, at: reset.time)
            t = reset.time + 0.5
        }
        XCTAssertEqual(policy.currentResetGap, 80)
        return policy
    }

    func testManualResetActsImmediatelyAndStartsFresh() {
        var policy = openPolicy()
        policy.linkDead(now: 1)
        policy.manualReset(now: 1.5)
        XCTAssertEqual(policy.evaluate(now: 1.6), .noAction(nextDeadline: nil), "the caller already reset; no second reset")
        reopen(&policy, at: 2)
        XCTAssertEqual(policy.consecutiveAutomaticResets, 0)
        XCTAssertEqual(firstReset(&policy, from: 2.5, to: 100)?.time, 32.5, "fresh stall watch from the new session")
    }

    // Rules 6 / 7

    func testNoResetWithoutAnOpenTransportSession() {
        var policy = BootstrapRecoveryPolicy()
        policy.activate(now: 0)
        policy.linkDead(now: 1)
        policy.stageChanged(.identifying, now: 1)
        policy.airPlayControlConnected(now: 2)
        policy.airPlayControlConnectionsClosed(now: 3)
        XCTAssertNil(firstReset(&policy, from: 0, to: 1000))
        XCTAssertEqual(policy.state(now: 10), .waitingForTransportSession)

        // Opened then closed (phone out of range, or a failure that needs the user): nothing either.
        policy.transportSessionOpened(now: 1000)
        policy.transportSessionClosed(now: 1005, local: true)
        XCTAssertNil(firstReset(&policy, from: 1005, to: 2000))
    }

    func testStateIsResetWhenTheSessionReopens() {
        var policy = openPolicy()
        policy.stageChanged(.ready, now: 5)
        policy.linkDead(now: 6)
        policy.transportSessionClosed(now: 7, local: true)
        policy.transportSessionOpened(now: 7.5)
        XCTAssertEqual(policy.furthestStage, .linking)
        XCTAssertNil(firstReset(&policy, from: 7.5, to: 37), "the old link-dead timer is gone")
        let reset = firstReset(&policy, from: 37, to: 100)
        XCTAssertEqual(reset?.time, 37.5)
        XCTAssertEqual(reset?.reason, .stalled(stage: .linking, seconds: 30))
    }

    func testOffAndInactiveNeverReset() {
        var off = openPolicy()
        off.setEnabled(false, now: 0)
        off.linkDead(now: 1)
        XCTAssertNil(firstReset(&off, from: 0, to: 500))
        XCTAssertEqual(off.state(now: 10), .off)
        // Turning it on again starts watching from that moment.
        off.setEnabled(true, now: 500)
        XCTAssertEqual(firstReset(&off, from: 500, to: 600)?.time, 502)

        var inactive = openPolicy()
        inactive.deactivate()
        inactive.transportSessionOpened(now: 1)
        XCTAssertNil(firstReset(&inactive, from: 0, to: 500))
        XCTAssertEqual(inactive.state(now: 10), .inactive)
    }

    // Rule 8 / reset cap

    func testIdentificationRejectedBlocksAutomaticResetsUntilManualReset() {
        var policy = openPolicy()
        policy.linkUp(now: 1)
        policy.stageChanged(.identifying, now: 1)
        policy.userActionRequired(.identificationRejected, now: 2)
        policy.stageChanged(.identificationRejected, now: 2)
        XCTAssertNil(firstReset(&policy, from: 2, to: 1000))
        XCTAssertEqual(policy.state(now: 100), .needsUserAction(.identificationRejected))
        XCTAssertEqual(policy.state(now: 100).description,
                       "off: identification rejected (0x1D03) — fix the cause, then press Reset Session")
        policy.linkDead(now: 1000)
        XCTAssertNil(firstReset(&policy, from: 1000, to: 1100), "a dead link on that session either")

        // The phone reconnects by itself: the new session is not reset either (it would be rejected again).
        reopen(&policy, at: 1100)
        XCTAssertNil(firstReset(&policy, from: 1100.5, to: 2000))
        XCTAssertEqual(policy.consecutiveAutomaticResets, 0)

        // Reset Session (after fixing the cause): watching again.
        policy.manualReset(now: 2000)
        reopen(&policy, at: 2000)
        XCTAssertEqual(firstReset(&policy, from: 2000.5, to: 3000)?.time, 2030.5)
    }

    func testAuthenticationFailedBlockClearedBySettingsChangeOrReadyLink() {
        var settings = openPolicy()
        settings.linkUp(now: 1)
        settings.userActionRequired(.authenticationFailed, now: 2)
        XCTAssertNil(firstReset(&settings, from: 2, to: 500))
        XCTAssertEqual(settings.state(now: 100).description,
                       "off: authentication failed (0xAA04) — fix the cause, then press Reset Session")
        settings.resetBackoff()
        XCTAssertNil(settings.userActionFailure)
        XCTAssertNotNil(firstReset(&settings, from: 500, to: 501), "the overdue stall resets now")

        // A later link that gets identified and authenticated shows the cause is gone.
        var ready = openPolicy()
        ready.linkUp(now: 1)
        ready.userActionRequired(.authenticationFailed, now: 2)
        reopen(&ready, at: 10)
        ready.linkUp(now: 11)
        ready.stageChanged(.ready, now: 12)
        XCTAssertNil(ready.userActionFailure)
        XCTAssertEqual(firstReset(&ready, from: 12, to: 200)?.time, 42)
    }

    func testGivesUpAfterTheMaximumNumberOfConsecutiveResets() {
        var policy = openPolicy(BootstrapRecoveryConfiguration(maximumConsecutiveAutomaticResets: 3))
        var t = 0.0
        for _ in 0..<3 {
            policy.linkDead(now: t)
            guard let reset = firstReset(&policy, from: t, to: t + 1000) else { return XCTFail("no reset") }
            reopen(&policy, at: reset.time)
            t = reset.time + 0.5
        }
        XCTAssertFalse(policy.hasGivenUp)
        policy.linkDead(now: t)
        XCTAssertNil(firstReset(&policy, from: t, to: t + 2000))
        XCTAssertTrue(policy.hasGivenUp)
        XCTAssertEqual(policy.state(now: t + 2000), .gaveUp(resets: 3))
        XCTAssertEqual(policy.state(now: t + 2000).description, "gave up after 3 resets — press Reset Session")
        // A new transport session after our own close does not restart it…
        reopen(&policy, at: t + 2000)
        XCTAssertTrue(policy.hasGivenUp)
        XCTAssertNil(firstReset(&policy, from: t + 2000.5, to: t + 3000))
        // …Reset Session does.
        policy.manualReset(now: t + 3000)
        XCTAssertFalse(policy.hasGivenUp)
        reopen(&policy, at: t + 3000)
        XCTAssertEqual(firstReset(&policy, from: t + 3000.5, to: t + 4000)?.time, t + 3030.5)
    }

    func testGaveUpIsClearedWhenThePhoneClosesTheSessionAndComesBack() {
        var policy = openPolicy(BootstrapRecoveryConfiguration(maximumConsecutiveAutomaticResets: 1))
        policy.linkDead(now: 0)
        guard let reset = firstReset(&policy, from: 0, to: 100) else { return XCTFail("no reset") }
        reopen(&policy, at: reset.time)
        policy.linkDead(now: 50)
        XCTAssertNil(firstReset(&policy, from: 50, to: 3000))
        XCTAssertTrue(policy.hasGivenUp)
        // The phone leaves (a close we did not ask for) and comes back: recovery works again, backoff is gone.
        reopen(&policy, at: 3000, local: false)
        XCTAssertFalse(policy.hasGivenUp)
        XCTAssertEqual(policy.consecutiveAutomaticResets, 0)
        XCTAssertNil(policy.backoffUntil)
        XCTAssertNotNil(firstReset(&policy, from: 3000.5, to: 3100))
    }

    func testTogglingAutoRecoverClearsAUserActionBlock() {
        var policy = openPolicy()
        policy.userActionRequired(.authenticationFailed, now: 1)
        XCTAssertNotNil(policy.userActionFailure)
        policy.setEnabled(false, now: 2)
        XCTAssertNil(policy.userActionFailure)
        policy.userActionRequired(.identificationRejected, now: 3)
        policy.setEnabled(true, now: 4)
        XCTAssertNil(policy.userActionFailure)
    }

    func testEstablishedAirPlayClearsGivenUp() {
        var policy = openPolicy(BootstrapRecoveryConfiguration(maximumConsecutiveAutomaticResets: 1))
        func giveUp(_ p: inout BootstrapRecoveryPolicy) {
            p.linkDead(now: 0)
            XCTAssertNotNil(firstReset(&p, from: 0, to: 100))
            reopen(&p, at: 100)
            p.linkDead(now: 150)
            XCTAssertNil(firstReset(&p, from: 150, to: 3000))
            XCTAssertTrue(p.hasGivenUp)
        }
        giveUp(&policy)
        policy.airPlaySessionEstablished(now: 3000)
        XCTAssertFalse(policy.hasGivenUp)
        XCTAssertEqual(policy.consecutiveAutomaticResets, 0)

        var second = openPolicy(BootstrapRecoveryConfiguration(maximumConsecutiveAutomaticResets: 1))
        giveUp(&second)
        second.airPlayControlConnected(now: 3000)
        second.airPlayControlConnectionsClosed(now: 3031)
        XCTAssertFalse(second.hasGivenUp)
    }

    func testDefaultCapIsEightResets() {
        var policy = openPolicy()
        var t = 0.0
        var resets = 0
        while let reset = firstReset(&policy, from: t, to: t + 1000) {
            resets += 1
            reopen(&policy, at: reset.time)
            t = reset.time + 0.5
            policy.linkDead(now: t)
        }
        XCTAssertEqual(resets, 8)
        XCTAssertTrue(policy.hasGivenUp)
    }

    func testStateDescriptions() {
        var policy = openPolicy()
        policy.stageChanged(.identifying, now: 2)
        XCTAssertEqual(policy.state(now: 14).description, "identifying 12 s / reset in 18 s if no progress")
        policy.airPlayControlConnected(now: 15)
        XCTAssertEqual(policy.state(now: 16).description, "paused: AirPlay active")
        XCTAssertEqual(BootstrapRecoveryState.off.description, "off")
    }
}
