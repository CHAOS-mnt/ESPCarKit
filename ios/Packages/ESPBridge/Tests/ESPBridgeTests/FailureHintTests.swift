// SPDX-License-Identifier: GPL-3.0-or-later
//
// BridgeFailureHint / BridgeFailureHintTracker (pure) and their use by the engine: the hint shown to the
// user and the longer auto-connect retry delay after failures that need the user.
import Foundation
import XCTest
@testable import ESPBridge

private func failed(_ error: BridgeErrorCode, _ bt: UInt8, stage: UInt8 = 1,
                    address: BDAddr = Fixed.phone) -> RfcommConnectFailedEvent {
    RfcommConnectFailedEvent(address: address, error: error, btStatus: bt, stage: .init(rawValue: stage))
}

final class BridgeFailureHintTests: XCTestCase {
    func testConnectFailureClassification() {
        let p = Fixed.phone
        XCTAssertEqual(BridgeFailureHint.classify(failed(.notFound, 0, stage: 0), pairingFailed: false), .serviceNotFound(p))
        XCTAssertEqual(BridgeFailureHint.classify(failed(.btError, 0x04, stage: 0), pairingFailed: false), .phoneUnreachable(p))
        XCTAssertEqual(BridgeFailureHint.classify(failed(.btError, 0x04, stage: 1), pairingFailed: false), .phoneUnreachable(p))
        XCTAssertEqual(BridgeFailureHint.classify(failed(.btError, 0x66), pairingFailed: false), .pairingRejected(p))
        XCTAssertEqual(BridgeFailureHint.classify(failed(.btError, 0x63), pairingFailed: false), .linkKeyMismatch(p))
        XCTAssertEqual(BridgeFailureHint.classify(failed(.btError, 0x63), pairingFailed: true), .pairingRejected(p),
                       "0x63 right after a rejected pairing is part of that rejection")
        XCTAssertEqual(BridgeFailureHint.classify(failed(.btError, 0x05), pairingFailed: true), .pairingRejected(p))
        // §6.8: the cause comes from error / bt_status, not from stage.
        XCTAssertEqual(BridgeFailureHint.classify(failed(.btError, 0x66, stage: 0), pairingFailed: false), .pairingRejected(p))
        XCTAssertEqual(BridgeFailureHint.classify(failed(.btError, 0x63, stage: 7), pairingFailed: false), .linkKeyMismatch(p))
        // No advice.
        XCTAssertNil(BridgeFailureHint.classify(failed(.cancelled, 0), pairingFailed: false))
        XCTAssertNil(BridgeFailureHint.classify(failed(.timeout, 0), pairingFailed: false))
        XCTAssertNil(BridgeFailureHint.classify(failed(.btError, 0x05), pairingFailed: false))
        XCTAssertNil(BridgeFailureHint.classify(failed(.internal, 0x66), pairingFailed: false), "0x66 only as a BT_ERROR")
    }

    func testPairingCompleteClassification() {
        XCTAssertEqual(BridgeFailureHint.classify(PairingCompleteEvent(address: Fixed.phone, status: 0x05, bonded: false)),
                       .pairingRejected(Fixed.phone))
        XCTAssertNil(BridgeFailureHint.classify(PairingCompleteEvent(address: Fixed.phone, status: 0x05, bonded: true)))
        XCTAssertNil(BridgeFailureHint.classify(PairingCompleteEvent(address: Fixed.phone, status: 0, bonded: true)))
        XCTAssertNil(BridgeFailureHint.classify(PairingCompleteEvent(address: Fixed.phone, status: 0x18, bonded: false)))
        XCTAssertNil(BridgeFailureHint.classify(PairingCompleteEvent(address: .zero, status: 0x05, bonded: false)))
    }

    func testMessagesAndProperties() {
        let p = Fixed.phone
        XCTAssertEqual(BridgeFailureHint.pairingRejected(p).message,
                       "iPhone rejected pairing. Unlock the iPhone and keep Settings > Bluetooth open, then retry.")
        XCTAssertEqual(BridgeFailureHint.linkKeyMismatch(p).message,
                       "Link key mismatch: the iPhone has forgotten this bridge. Delete the bond for this phone, "
                       + "then retry with Settings > Bluetooth open on the iPhone.")
        XCTAssertEqual(BridgeFailureHint.phoneUnreachable(p).message,
                       "iPhone not reachable over Bluetooth (out of range or Bluetooth off).")
        XCTAssertEqual(BridgeFailureHint.phoneAddressNeeded.message,
                       "Add an iPhone to start.")
        XCTAssertEqual(BridgeFailureHint.serviceNotFound(p).message, "The iPhone did not offer the wireless iAP2 service.")
        let all: [BridgeFailureHint] = [.pairingRejected(p), .linkKeyMismatch(p), .phoneUnreachable(p), .serviceNotFound(p),
                                        .phoneAddressNeeded]
        XCTAssertEqual(all.map(\.needsUserAction), [true, true, false, false, false])
        XCTAssertEqual(all.map(\.suggestsDeletingBond), [false, true, false, false, false])
        XCTAssertEqual(all.map(\.address), [p, p, p, p, nil])
        XCTAssertEqual(all.map(\.description), all.map(\.message))
    }

    func testPhoneAddressNeededStatuses() {
        let yes: [RfcommAutoConnectStatus] = [.needsPairing, .noTarget, .ambiguousBonds(count: 2)]
        let no: [RfcommAutoConnectStatus] = [.disabled, .waitingForBridge, .waitingForBluetooth, .sessionOpen,
                                             .connecting(nil), .waitingToRetry(until: 1, failures: 1), .queryingBonds]
        XCTAssertTrue(yes.allSatisfy(BridgeFailureHint.needsPhoneAddress))
        XCTAssertFalse(no.contains(where: BridgeFailureHint.needsPhoneAddress))
    }

    func testTrackerLifecycle() {
        var t = BridgeFailureHintTracker()
        XCTAssertNil(t.current)
        // Rejected first pairing: PAIRING_COMPLETE alone already explains it; the connect failure that
        // follows (0x63 here) belongs to the same attempt.
        t.pairingCompleted(PairingCompleteEvent(address: Fixed.phone, status: 0x05, bonded: false))
        XCTAssertEqual(t.current, .pairingRejected(Fixed.phone))
        XCTAssertEqual(t.connectFailed(failed(.btError, 0x63)), .pairingRejected(Fixed.phone))
        // Next attempt without a PAIRING_COMPLETE: now 0x63 is a stale key.
        XCTAssertEqual(t.connectFailed(failed(.btError, 0x63)), .linkKeyMismatch(Fixed.phone))
        // A pairing failure for another phone does not colour this phone's outcome.
        t.pairingCompleted(PairingCompleteEvent(address: addr("11:22:33:44:55:66"), status: 0x05, bonded: false))
        XCTAssertEqual(t.connectFailed(failed(.btError, 0x63)), .linkKeyMismatch(Fixed.phone))
        // Another cause replaces it; an outcome without advice clears it.
        XCTAssertEqual(t.connectFailed(failed(.btError, 0x04)), .phoneUnreachable(Fixed.phone))
        XCTAssertNil(t.connectFailed(failed(.cancelled, 0)))
        XCTAssertNil(t.current)
        // No target wins while it lasts; the failure hint comes back afterwards.
        t.connectFailed(failed(.notFound, 0, stage: 0))
        t.autoConnectStatusChanged(.needsPairing)
        XCTAssertEqual(t.current, .phoneAddressNeeded)
        t.autoConnectStatusChanged(.waitingToRetry(until: 5, failures: 1))
        XCTAssertEqual(t.current, .serviceNotFound(Fixed.phone))
        // An open session clears the failure.
        t.sessionOpened()
        XCTAssertNil(t.current)
        // A successful pairing clears a user-action hint for that phone.
        t.connectFailed(failed(.btError, 0x66))
        t.pairingCompleted(PairingCompleteEvent(address: Fixed.phone, status: 0, bonded: true))
        XCTAssertNil(t.current)
    }

    func testUserActionRetryDelayPolicy() {
        var p = RfcommAutoConnectPolicy(configuration: .init(phoneAddress: Fixed.phone, initialDelay: 0, retryDelay: 3,
                                                             maxRetryDelay: 30))
        XCTAssertEqual(p.configuration.userActionRetryDelay, 10, "default")
        p.reset(now: 0)
        p.attemptNeedsUserAction(now: 0)
        XCTAssertEqual(p.notBefore, 10)
        XCTAssertEqual(p.consecutiveFailures, 1)
        p.attemptNeedsUserAction(now: 10)
        XCTAssertEqual(p.notBefore, 20, "max(back-off 6, 10)")
        p.attemptNeedsUserAction(now: 20)
        XCTAssertEqual(p.notBefore, 32, "back-off 12 > 10")
        p.attemptFailed(now: 40)
        XCTAssertEqual(p.notBefore, 64, "an ordinary failure keeps the plain back-off")
        p.configuration.userActionRetryDelay = 45
        p.retryNow(now: 100)
        p.attemptNeedsUserAction(now: 100)
        XCTAssertEqual(p.notBefore, 145, "configurable")
    }
}

final class FailureHintEngineTests: XCTestCase {
    private func autoConfig(_ edit: (inout RfcommAutoConnectConfiguration) -> Void = { _ in }) -> BridgeClientConfiguration {
        var c = Harness.defaultConfig(autoConnect: true)
        c.autoConnect.phoneAddress = Fixed.phone
        c.autoConnect.initialDelay = 0
        c.autoConnect.retryDelay = 3
        edit(&c.autoConnect)
        return c
    }

    private func hintEvents(_ events: [BridgeEngineEvent]) -> [BridgeFailureHint?] {
        events.compactMap { if case .failureHintChanged(let h) = $0 { return .some(h) } else { return nil } }
    }

    /// Real iPhone, first pairing without Settings > Bluetooth open: PAIRING_COMPLETE(0x05) then
    /// RFCOMM_CONNECT_FAILED(BT_ERROR, 0x66). Hint + no retry for 10 s.
    func testPairingRejectedHintAndLongerRetry() {
        let m = ManualLink(config: autoConfig())
        m.handshake()
        XCTAssertEqual(m.written(.rfcommConnect).count, 1)
        m.receive(.response(id: m.lastID(.rfcommConnect)!, BridgeResponse(status: .ok)),
                  .event(.pairingComplete(PairingCompleteEvent(address: Fixed.phone, status: 0x05, bonded: false))),
                  .event(.rfcommConnectFailed(failed(.btError, 0x66))))
        XCTAssertEqual(m.engine.failureHint, .pairingRejected(Fixed.phone))
        XCTAssertEqual(hintEvents(m.events), [.pairingRejected(Fixed.phone)], "reported once")
        XCTAssertEqual(m.engine.rfcommState, .idle)
        m.advance(by: 9.99)
        XCTAssertEqual(m.written(.rfcommConnect).count, 1, "no hammering: the user has to act on the iPhone")
        m.advance(by: 0.01)
        XCTAssertEqual(m.written(.rfcommConnect).count, 2)
        // The user opened Settings > Bluetooth: it works; the hint goes away.
        m.receive(.response(id: m.lastID(.rfcommConnect)!, BridgeResponse(status: .ok)),
                  .event(.pairingComplete(PairingCompleteEvent(address: Fixed.phone, status: 0, bonded: true))),
                  .event(.rfcommOpened(RfcommOpenedEvent(sessionID: 1, address: Fixed.phone, channel: 1,
                                                         direction: .outgoing, mtu: 990))))
        XCTAssertNil(m.engine.failureHint)
        XCTAssertEqual(hintEvents(m.events).last, .some(nil))
    }

    /// The iPhone forgot the bridge: RFCOMM_CONNECT_FAILED(BT_ERROR, 0x63) without PAIRING_COMPLETE. The
    /// user deletes the bond (never automatic) and retries: the next attempt pairs and opens.
    func testLinkKeyMismatchThenDeleteBondAndRetry() {
        var b = FakeBridge.Config()
        b.connectFailure = .btError
        b.connectFailureBTStatus = 0x63
        let h = Harness(config: autoConfig(), bridge: b)
        h.connect()
        XCTAssertEqual(h.engine.failureHint, .linkKeyMismatch(Fixed.phone))
        XCTAssertTrue(h.engine.failureHint?.suggestsDeletingBond == true)
        let start = h.now
        h.advance(by: 25)
        XCTAssertEqual(h.timedFrames.filter { $0.1.type == .rfcommConnect }.map { $0.0 - start }, [0, 10, 20],
                       "user-action delay (10 s) instead of 3 / 6 s")
        XCTAssertTrue(h.sentFrames(ofType: .deleteBond).isEmpty, "bonds are never deleted automatically")
        // "Delete bond & retry".
        h.bridge.config.connectFailure = nil
        h.engine.deleteBond(address: h.engine.failureHint!.address!, now: h.now)
        h.engine.retryAutoConnectNow(now: h.now)
        h.pump()
        XCTAssertEqual(h.sentFrames(ofType: .deleteBond).map { $0.payload.hex }, ["aabbccddeeff"])
        XCTAssertNotNil(h.engine.currentSession)
        XCTAssertNil(h.engine.failureHint)
    }

    private func respondOK(_ m: ManualLink) {
        m.receive(.response(id: m.lastID(.rfcommConnect)!, BridgeResponse(status: .ok)))
    }

    /// The spec does not order PAIRING_COMPLETE against RFCOMM_CONNECT_FAILED: a PAIRING_COMPLETE(0x05) after
    /// the failure outcome must not latch into the next attempt, whose genuine 0x63 is a link key mismatch.
    func testLatePairingCompleteDoesNotColourNextAttempt() {
        let m = ManualLink(config: autoConfig())
        m.handshake()
        respondOK(m)
        m.receive(.event(.rfcommConnectFailed(failed(.btError, 0x66))),
                  .event(.pairingComplete(PairingCompleteEvent(address: Fixed.phone, status: 0x05, bonded: false))))
        XCTAssertEqual(m.engine.failureHint, .pairingRejected(Fixed.phone))
        m.advance(by: 10)
        XCTAssertEqual(m.written(.rfcommConnect).count, 2)
        respondOK(m)
        m.receive(.event(.rfcommConnectFailed(failed(.btError, 0x63))))
        XCTAssertEqual(m.engine.failureHint, .linkKeyMismatch(Fixed.phone))
    }

    /// A failed pairing of another device must not replace the mismatch hint for the configured phone.
    func testPairingFailureOfAnotherDeviceKeepsHint() {
        let m = ManualLink(config: autoConfig())
        m.handshake()
        respondOK(m)
        m.receive(.event(.rfcommConnectFailed(failed(.btError, 0x63))))
        XCTAssertEqual(m.engine.failureHint, .linkKeyMismatch(Fixed.phone))
        let other = addr("11:22:33:44:55:66")
        m.receive(.event(.pairingComplete(PairingCompleteEvent(address: other, status: 0x05, bonded: false))))
        XCTAssertEqual(m.engine.failureHint, .linkKeyMismatch(Fixed.phone), "no connect in progress")
        // Also while a connect to the phone is in progress.
        m.advance(by: 10)
        respondOK(m)
        m.receive(.event(.pairingComplete(PairingCompleteEvent(address: other, status: 0x05, bonded: false))))
        XCTAssertEqual(m.engine.failureHint, .linkKeyMismatch(Fixed.phone))
    }

    func testHintClearedByBridgeReady() {
        let m = ManualLink(config: autoConfig())
        m.handshake()
        respondOK(m)
        m.receive(.event(.rfcommConnectFailed(failed(.btError, 0x66))))
        XCTAssertEqual(m.engine.failureHint, .pairingRejected(Fixed.phone))
        m.receive(event: .bridgeReady(ManualLink.status(sessionID: 0)))
        XCTAssertNil(m.engine.failureHint)
    }

    /// A user retry is not subject to the 10 s user-action delay.
    func testUserRetryAfterUserActionFailureConnectsImmediately() {
        let m = ManualLink(config: autoConfig())
        m.handshake()
        respondOK(m)
        m.receive(.event(.rfcommConnectFailed(failed(.btError, 0x66))))
        XCTAssertEqual(m.written(.rfcommConnect).count, 1)
        m.advance(by: 1)
        XCTAssertEqual(m.written(.rfcommConnect).count, 1, "auto-connect waits")
        m.engine.retryAutoConnectNow(now: m.now)
        XCTAssertEqual(m.written(.rfcommConnect).count, 2, "immediately, not after 10 s")
    }

    /// Same with the FakeBridge's PAIRING_COMPLETE(0x05) before RFCOMM_CONNECT_FAILED(0x63): a rejection.
    func testPairingFailureBeforeKeyStatusIsARejection() {
        var b = FakeBridge.Config()
        b.connectFailure = .btError
        b.connectFailureBTStatus = 0x63
        b.pairingFailureStatus = 0x05
        let h = Harness(config: autoConfig(), bridge: b)
        h.connect()
        XCTAssertEqual(h.engine.failureHint, .pairingRejected(Fixed.phone))
    }

    /// Page timeout: hint, ordinary back-off (the phone may come into range any moment).
    func testPageTimeoutKeepsOrdinaryBackoff() {
        var b = FakeBridge.Config()
        b.connectFailure = .btError
        let h = Harness(config: autoConfig(), bridge: b)
        h.connect()
        let start = h.now
        h.advance(by: 10)
        XCTAssertEqual(h.engine.failureHint, .phoneUnreachable(Fixed.phone))
        XCTAssertEqual(h.timedFrames.filter { $0.1.type == .rfcommConnect }.map { $0.0 - start }, [0, 3, 9])
    }

    func testServiceNotFoundHint() {
        var b = FakeBridge.Config()
        b.connectFailure = .notFound
        b.connectFailureBTStatus = 0
        let h = Harness(config: autoConfig(), bridge: b)
        h.connect()
        XCTAssertEqual(h.engine.failureHint, .serviceNotFound(Fixed.phone))
    }

    /// No phone address and no bond: ask for the address; configuring it clears the hint and connects.
    func testNoTargetAsksForThePhoneAddress() {
        var b = FakeBridge.Config()
        b.bonds = []
        let h = Harness(config: autoConfig { $0.phoneAddress = nil }, bridge: b)
        h.connect()
        XCTAssertEqual(h.engine.autoConnectStatus, .needsPairing)
        XCTAssertEqual(h.engine.failureHint, .phoneAddressNeeded)
        XCTAssertEqual(hintEvents(h.events), [.phoneAddressNeeded])
        h.engine.setAutoConnect(RfcommAutoConnectConfiguration(phoneAddress: Fixed.phone, initialDelay: 0), now: h.now)
        h.pump()
        XCTAssertNotNil(h.engine.currentSession)
        XCTAssertNil(h.engine.failureHint)
    }
}
