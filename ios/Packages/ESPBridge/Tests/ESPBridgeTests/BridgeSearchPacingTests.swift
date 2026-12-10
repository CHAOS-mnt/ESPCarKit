// SPDX-License-Identifier: GPL-3.0-or-later
//
// BridgeSearchPacing: slower searches once the bridge has not been found for a minute.
// The timelines drive it the way ESP32Transport does: `attemptStarted` when a search starts, `attemptEnded` with the
// back-off delay of `ReconnectPolicy.decide(after: nil)` (a search that found nothing ends with no close reason).
import Foundation
import XCTest
@testable import ESPBridge

final class BridgeSearchPacingTests: XCTestCase {
    /// `BLEBridgeCarrier.scanTimeout` (the app target; not reachable from this package).
    private static let scan: Double = 15

    private struct Round: Equatable {
        var start: Double
        var end: Double
        var wait: BridgeSearchPacing.Wait
    }

    /// `count` searches that each find nothing after a full scan, the next one starting when the wait is over.
    private func notFoundRounds(_ count: Int, from start: Double = 0, pacing: inout BridgeSearchPacing,
                                reconnect: inout ReconnectPolicy) -> [Round] {
        var t = start
        var rounds: [Round] = []
        for _ in 0..<count {
            pacing.attemptStarted(now: t)
            let end = t + Self.scan
            guard case .retry(let backoff) = reconnect.decide(after: nil) else {
                XCTFail("a search that found nothing is retried")
                return rounds
            }
            let wait = pacing.attemptEnded(bridgeNotFound: true, backoffDelay: backoff, now: end)
            rounds.append(Round(start: t, end: end, wait: wait))
            t = end + wait.delay
        }
        return rounds
    }

    func testTheESP32SwitchedOffSlowsDownAfterAMinute() {
        var pacing = BridgeSearchPacing()
        var reconnect = ReconnectPolicy()
        let rounds = notFoundRounds(7, pacing: &pacing, reconnect: &reconnect)
        // 15 s scans with the back-off's 0.5 / 1 / 2 s: the first three searches end at 15, 30.5 and 46.5 s.
        XCTAssertEqual(rounds.map(\.start), [0, 15.5, 31.5, 48.5, 108.5, 168.5, 228.5])
        XCTAssertEqual(rounds.prefix(3).map(\.wait.delay), [0.5, 1, 2])
        XCTAssertFalse(rounds.prefix(3).contains { $0.wait.enteredSlowPace })
        // The fourth ends at 63.5 s, ≥ 60 s after the first one started: 45 s instead of the back-off's 4 s, logged once.
        XCTAssertEqual(rounds[3].end, 63.5)
        XCTAssertEqual(rounds[3].wait, .init(delay: 45, enteredSlowPace: true, notFoundFor: 63.5))
        // From then on one search a minute (15 s scan + 45 s wait), never reported as entering again.
        XCTAssertEqual(rounds.dropFirst(3).map(\.wait.delay), [45, 45, 45, 45])
        XCTAssertEqual(rounds.filter(\.wait.enteredSlowPace).count, 1)
        XCTAssertEqual(rounds[6].wait.notFoundFor, 243.5)
        XCTAssertTrue(pacing.isSlow)
        XCTAssertEqual(pacing.notFoundSince, 0)
    }

    func testNoSlowDownBeforeAMinute() {
        var pacing = BridgeSearchPacing()
        pacing.attemptStarted(now: 100)
        XCTAssertEqual(pacing.attemptEnded(bridgeNotFound: true, backoffDelay: 0.5, now: 115),
                       .init(delay: 0.5, notFoundFor: 15))
        pacing.attemptStarted(now: 115.5)
        XCTAssertEqual(pacing.attemptEnded(bridgeNotFound: true, backoffDelay: 1, now: 159.5),
                       .init(delay: 1, notFoundFor: 59.5), "59.5 s since the run's first attempt started")
        pacing.attemptStarted(now: 160.5)
        XCTAssertEqual(pacing.attemptEnded(bridgeNotFound: true, backoffDelay: 2, now: 175.5),
                       .init(delay: 45, enteredSlowPace: true, notFoundFor: 75.5))
    }

    func testABridgeFoundButNotConnectedEndsTheRun() {
        var pacing = BridgeSearchPacing()
        var reconnect = ReconnectPolicy()
        let rounds = notFoundRounds(5, pacing: &pacing, reconnect: &reconnect)
        XCTAssertTrue(pacing.isSlow)
        var t = rounds[4].end + rounds[4].wait.delay
        // The ESP32 is back but the LE connection / handshake fails: the normal back-off, no run any more.
        pacing.attemptStarted(now: t)
        XCTAssertEqual(pacing.attemptEnded(bridgeNotFound: false, backoffDelay: 5, now: t + 3), .init(delay: 5))
        XCTAssertFalse(pacing.isSlow)
        XCTAssertNil(pacing.notFoundSince)
        // Not found again: a new run, counted from that attempt's start; a minute later it slows down (logged again).
        t += 3 + 5
        let again = notFoundRounds(4, from: t, pacing: &pacing, reconnect: &reconnect)
        XCTAssertEqual(again.prefix(3).map(\.wait.delay), [5, 5, 5], "back-off already at its maximum")
        XCTAssertEqual(pacing.notFoundSince, t)
        XCTAssertEqual(again[3].wait.delay, 45)
        XCTAssertTrue(again[3].wait.enteredSlowPace)
        XCTAssertEqual(again[3].wait.notFoundFor, 75)
    }

    func testResetReturnsToTheNormalPace() {
        var pacing = BridgeSearchPacing()
        var reconnect = ReconnectPolicy()
        let rounds = notFoundRounds(5, pacing: &pacing, reconnect: &reconnect)
        XCTAssertTrue(pacing.isSlow)
        // Try Again / Connect / the return to the app / Bluetooth back / the CarPlay pause over: the transport resets
        // the back-off and this.
        pacing.reset()
        reconnect.reset()
        XCTAssertFalse(pacing.isSlow)
        XCTAssertNil(pacing.notFoundSince)
        let start = rounds[4].end + 10
        let after = notFoundRounds(5, from: start, pacing: &pacing, reconnect: &reconnect)
        XCTAssertEqual(after.map(\.wait.delay), [0.5, 1, 2, 45, 45])
        XCTAssertEqual(after.filter(\.wait.enteredSlowPace).count, 1, "a new run reports its slow-down once")
    }

    func testResetDuringARunningSearchCountsThatSearchFromItsStart() {
        var pacing = BridgeSearchPacing()
        var reconnect = ReconnectPolicy()
        _ = notFoundRounds(5, pacing: &pacing, reconnect: &reconnect)
        // Try Again while a search runs: the search goes on; its end starts a new run counted from its own start.
        pacing.attemptStarted(now: 200)
        pacing.reset()
        XCTAssertEqual(pacing.attemptEnded(bridgeNotFound: true, backoffDelay: 0.5, now: 215),
                       .init(delay: 0.5, notFoundFor: 15))
        XCTAssertEqual(pacing.notFoundSince, 200)
    }

    func testTheSlowWaitIsNeverShorterThanTheBackOff() {
        var pacing = BridgeSearchPacing(slowAfter: 10, slowInterval: 3)
        pacing.attemptStarted(now: 0)
        XCTAssertEqual(pacing.attemptEnded(bridgeNotFound: true, backoffDelay: 5, now: 15),
                       .init(delay: 5, enteredSlowPace: true, notFoundFor: 15))
        pacing.attemptStarted(now: 20)
        XCTAssertEqual(pacing.attemptEnded(bridgeNotFound: true, backoffDelay: 2, now: 35).delay, 3)
    }

    func testAnAttemptWithoutARecordedStartCountsFromItsEnd() {
        var pacing = BridgeSearchPacing()
        XCTAssertEqual(pacing.attemptEnded(bridgeNotFound: true, backoffDelay: 0.5, now: 50),
                       .init(delay: 0.5, notFoundFor: 0))
        XCTAssertEqual(pacing.notFoundSince, 50)
    }

    func testDefaults() {
        let pacing = BridgeSearchPacing()
        XCTAssertEqual(pacing.slowAfter, 60)
        XCTAssertEqual(pacing.slowInterval, 45)
        XCTAssertFalse(pacing.isSlow)
        XCTAssertNil(pacing.notFoundSince)
    }
}
