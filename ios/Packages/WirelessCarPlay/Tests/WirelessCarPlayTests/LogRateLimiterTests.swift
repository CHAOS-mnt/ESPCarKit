// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import WirelessCarPlay

final class LogRateLimiterTests: XCTestCase {
    private func emits(_ limiter: inout LogRateLimiter, _ key: String = "k", at times: [Double],
                       rule: LogRateLimiter.Rule = LogRateLimiter.Rule()) -> [Bool] {
        times.map { limiter.submit(key: key, label: "label \(key)", rule: rule, now: $0).emit }
    }

    func testFirstThreePassThenSummaryPerInterval() {
        var limiter = LogRateLimiter()
        // One per second for 10 s.
        XCTAssertEqual(emits(&limiter, at: (0..<10).map(Double.init)), [true, true, true] + Array(repeating: false, count: 7))
        XCTAssertEqual(limiter.nextDeadline, 33, "window opened by the first suppressed occurrence at t=3")
        XCTAssertEqual(limiter.dueSummaries(now: 32.9), [])
        let due = limiter.dueSummaries(now: 33)
        XCTAssertEqual(due.count, 1)
        XCTAssertEqual(due.first?.count, 7)
        XCTAssertEqual(due.first?.text, "label k ×7 in last 30 s")
        XCTAssertNil(limiter.nextDeadline)
    }

    /// The bridge kept up while the app is in the foreground, with the ESP32 off or out of range: one round
    /// of the search loop every ~20 s (search ≤ 15 s + back-off ≤ 5 s) for an hour. Each kind of line passes 3 times,
    /// then one summary per kind every 5 minutes; a real problem line is never limited.
    func testBridgeSearchLoopForAnHourStaysQuiet() {
        let round = ["BLE: looking for bridge 24:6F:28:AB:CD:EF", "bridge 24:6F:28:AB:CD:EF not found over BLE",
                     "BLE: connection closed", "reconnecting in 5.0 s (attempt 17)"]
        for line in round {
            XCTAssertEqual(ChattyLogLines.match(module: "BRIDGE", message: line)?.rule, ChattyLogLines.bridgeReconnectLoop,
                           line)
        }
        // With another bridge or BLE device in range each round also writes these.
        for line in ["BLE: skipping 6B1F0A2C-0000-4000-8000-00000000ABCD: other bridge 24:6F:28:11:22:33",
                     "BLE: skipping 6B1F0A2C-0000-4000-8000-00000000ABCD without connecting: bridge without an address yet",
                     "no usable bridge found over BLE (seen: other bridge 24:6F:28:11:22:33)"] {
            XCTAssertEqual(ChattyLogLines.match(module: "BRIDGE", message: line)?.rule, ChattyLogLines.bridgeReconnectLoop,
                           line)
        }
        XCTAssertNil(ChattyLogLines.match(module: "BRIDGE", message: "BLE: skipping 6B1F0A2C: bridge 24:6F:28:11:22:33 rejected earlier"),
                     "a protected word wins")
        XCTAssertNil(ChattyLogLines.match(module: "BRIDGE", message: "bridge link closed: AUTH_FAILED"))
        XCTAssertNil(ChattyLogLines.match(module: "BRIDGE", message: "BLE: L2CAP channel open (PSM 0x0080), starting handshake"))
        var filter = ChattyLogFilter()
        var written = 0
        var summaries = 0
        var t = 0.0
        while t < 3600 {
            summaries += filter.dueSummaries(now: t).count
            for line in round {
                guard let outcome = filter.submit(module: "BRIDGE", message: line, now: t) else { return XCTFail(line) }
                if outcome.emit { written += 1 }
                summaries += outcome.summaries.count
            }
            t += 20
        }
        XCTAssertEqual(written, 12, "3 of each kind")
        XCTAssertLessThanOrEqual(summaries, 4 * 12, "one per kind per 5 minutes")
        XCTAssertGreaterThanOrEqual(summaries, 4 * 11)
    }

    func testSteadyStreamGivesOneSummaryPerWindowWithoutNewBursts() {
        var limiter = LogRateLimiter()
        var written = 0
        var summaries: [LogRateLimiter.Summary] = []
        for second in 0..<95 {
            let now = Double(second)
            summaries += limiter.dueSummaries(now: now)
            let outcome = limiter.submit(key: "0x5001", label: "RX 0x5001 NowPlayingUpdate", now: now)
            summaries += outcome.summaries
            if outcome.emit { written += 1 }
        }
        XCTAssertEqual(written, 3, "only the initial burst")
        XCTAssertEqual(summaries.map(\.count), [30, 30, 30], "windows [3,33) [33,63) [63,93)")
        XCTAssertEqual(summaries.first?.text, "RX 0x5001 NowPlayingUpdate ×30 in last 30 s")
        XCTAssertEqual(limiter.flush(now: 95).map(\.count), [2], "t=93, 94 pending")
    }

    func testOverdueWindowIsSummarisedBySubmitBeforeTheLine() {
        var limiter = LogRateLimiter()
        _ = emits(&limiter, at: [0, 1, 2, 3, 4, 20])
        // Window [3, 33) is over; the key was last seen at t=20, so it has not been silent for 30 s.
        let outcome = limiter.submit(key: "k", label: "x", now: 40)
        XCTAssertEqual(outcome.summaries.map(\.count), [3])
        XCTAssertEqual(outcome.summaries.first?.text, "label k ×3 in last 30 s", "label from the first occurrence")
        XCTAssertFalse(outcome.emit)
        // Silent from t=40 to t=75: summary of the t=40 window, then a fresh burst.
        let later = limiter.submit(key: "k", label: "x", now: 75)
        XCTAssertEqual(later.summaries.map(\.count), [1])
        XCTAssertTrue(later.emit)
    }

    func testSilenceForAnIntervalStartsANewBurst() {
        var limiter = LogRateLimiter()
        XCTAssertEqual(emits(&limiter, at: [0, 1, 2, 3]), [true, true, true, false])
        XCTAssertEqual(limiter.dueSummaries(now: 33).map(\.count), [1])
        XCTAssertEqual(emits(&limiter, at: [40, 41, 42, 43]), [true, true, true, false], "silent from t=3 to t=40")
    }

    func testKeysAreIndependentAndFlushReportsElapsedTime() {
        var limiter = LogRateLimiter()
        _ = emits(&limiter, "a", at: [0, 1, 2, 3, 4])
        _ = emits(&limiter, "b", at: [5, 6, 7, 8])
        XCTAssertEqual(emits(&limiter, "c", at: [9]), [true])
        let flushed = limiter.flush(now: 13)
        XCTAssertEqual(flushed.map(\.key), ["a", "b"], "ordered by window start")
        XCTAssertEqual(flushed.map(\.count), [2, 1])
        XCTAssertEqual(flushed.map(\.seconds), [10, 5])
        XCTAssertEqual(limiter.flush(now: 14), [])
    }

    func testSampleModePassesOnePerIntervalAndReportsSuppressed() {
        var limiter = LogRateLimiter()
        let rule = LogRateLimiter.Rule(burst: 1, interval: 30, mode: .sample)
        var outcomes: [LogRateLimiter.Outcome] = []
        for second in stride(from: 0, through: 60, by: 5) {
            outcomes.append(limiter.submit(key: "health", label: "Audio health", rule: rule, now: Double(second)))
        }
        XCTAssertEqual(outcomes.map(\.emit), [true, false, false, false, false, false, true, false, false, false, false, false, true])
        XCTAssertEqual(outcomes[6].suppressedBefore, 5)
        XCTAssertEqual(limiter.nextDeadline, nil, "sample mode never needs a timer")
        XCTAssertEqual(limiter.dueSummaries(now: 1000), [])
        _ = limiter.submit(key: "health", label: "Audio health", rule: rule, now: 65)
        XCTAssertEqual(limiter.flush(now: 70).map(\.count), [1])
    }

    func testBoundedKeysNeverLimitAnUntrackedKey() {
        var limiter = LogRateLimiter(maximumKeys: 2)
        _ = emits(&limiter, "a", at: [0, 1, 2, 3])   // a has a pending window: not evictable
        _ = emits(&limiter, "b", at: [4])
        XCTAssertEqual(emits(&limiter, "c", at: [5]), [true], "b (quiet) evicted")
        XCTAssertEqual(limiter.trackedKeyCount, 2)
        _ = emits(&limiter, "c", at: [6, 7, 8])      // c now has a pending window too
        XCTAssertEqual(emits(&limiter, "d", at: [9, 10, 11, 12, 13]), [true, true, true, true, true], "untracked: never limited")
        XCTAssertEqual(limiter.flush(now: 20).map(\.key), ["a", "c"])
    }

    func testForcedOccurrenceIsWrittenAndNeverCountedAsSuppressed() {
        var limiter = LogRateLimiter()
        let rule = LogRateLimiter.Rule(burst: 0, interval: 30)
        XCTAssertTrue(limiter.submit(key: "k", label: "k", rule: rule, now: 0, force: true).emit)
        XCTAssertFalse(limiter.submit(key: "k", label: "k", rule: rule, now: 1).emit)
        XCTAssertTrue(limiter.submit(key: "k", label: "k", rule: rule, now: 2, force: true).emit)
        XCTAssertEqual(limiter.flush(now: 3).map(\.count), [1])
    }

    func testNormalizedCollapsesDigitRuns() {
        XCTAssertEqual(LogRateLimiter.normalized("POST /feedback [0 bytes]"), "POST /feedback [# bytes]")
        XCTAssertEqual(LogRateLimiter.normalized("reconnecting in 3.0 s (attempt 12)"), "reconnecting in #.# s (attempt #)")
        XCTAssertEqual(LogRateLimiter.normalized("listening on 10.0.0.2:7000"), "listening on #.#.#.#:#")
        XCTAssertEqual(LogRateLimiter.normalized("no digits"), "no digits")
    }

    func testChattyLineClassification() {
        let feedback = ChattyLogLines.match(module: "RTSP", message: "POST /feedback [0 bytes]")
        XCTAssertEqual(feedback?.key, "RTSP|POST /feedback [# bytes]")
        XCTAssertEqual(feedback?.rule.mode, .summarize)
        XCTAssertNotNil(ChattyLogLines.match(module: "RTSP", message: "CarPlay command: modesChanged; fields: params, type"))
        XCTAssertNotNil(ChattyLogLines.match(module: "RTSP", message: "CarPlay resource: screen=1, mainAudio=2"))
        let health = ChattyLogLines.match(module: "MEDIA", message: Self.audioHealth(packets: 100))
        XCTAssertEqual(health?.rule.mode, .sample)
        XCTAssertEqual(health?.rule.interval, 30)
        XCTAssertEqual(ChattyLogLines.match(module: "BRIDGE", message: "reconnecting in 3.0 s (attempt 4)")?.rule,
                       ChattyLogLines.bridgeReconnectLoop)
        XCTAssertNil(ChattyLogLines.match(module: "APP", message: "reconnecting in 3.0 s"), "bridge lines only from BRIDGE")
        // Never limited.
        XCTAssertNil(ChattyLogLines.match(module: "RTSP", message: "POST /feedback failed: broken pipe"))
        XCTAssertNil(ChattyLogLines.match(module: "RTSP", message: "CarPlay resource: request REJECTED"))
        XCTAssertNil(ChattyLogLines.match(module: "RTSP", message: "CarPlay command: modesChanged timeout"))
        XCTAssertNil(ChattyLogLines.match(module: "RTSP", message: "Not implemented yet: POST /feedback"))
        // Other lines are not limited at all.
        XCTAssertNil(ChattyLogLines.match(module: "RTSP", message: "SETUP rtsp://x [120 bytes]"))
        XCTAssertNil(ChattyLogLines.match(module: "IAP2", message: "message: RX 0x5001 NowPlayingUpdate"))
    }

    /// The exact line CarPlayAudio.swift writes every 5 s.
    private static func audioHealth(packets: Int, queued: Int = 40, underruns: Int = 0, late: Int = 0,
                                    overflow: Int = 0, rejected: Int = 0, tag: String? = nil) -> String {
        "Audio health\(tag.map { " (\($0))" } ?? ""): packets=\(packets), queued=\(queued)ms, underruns=\(underruns), late=\(late), overflow=\(overflow), rejected=\(rejected)"
    }

    func testAudioHealthLineIsLimitedDespiteTheWordRejected() {
        let line = Self.audioHealth(packets: 1200, queued: 60)
        XCTAssertEqual(line, "Audio health: packets=1200, queued=60ms, underruns=0, late=0, overflow=0, rejected=0")
        XCTAssertTrue(ChattyLogLines.isProtected(line), "it does contain the protected word \"rejected\"")
        let match = ChattyLogLines.match(module: "MEDIA", message: line)
        XCTAssertEqual(match?.key, "MEDIA|Audio health: packets=#, queued=#ms, underruns=#, late=#, overflow=#, rejected=#")
        XCTAssertEqual(match?.audioHealth, ChattyLogLines.AudioHealthCounters(underruns: 0, late: 0, overflow: 0, rejected: 0))
        XCTAssertEqual(ChattyLogLines.AudioHealthCounters(parsing: Self.audioHealth(packets: 1, underruns: 2, late: 3,
                                                                                    overflow: 4, rejected: 5)),
                       ChattyLogLines.AudioHealthCounters(underruns: 2, late: 3, overflow: 4, rejected: 5))
        // Not parseable: written as is.
        XCTAssertNil(ChattyLogLines.match(module: "MEDIA", message: "Audio health: packets=100, queued=40ms, underruns=0"))
        XCTAssertNil(ChattyLogLines.match(module: "MEDIA", message: "Audio health: packets=1, underruns=x, late=0, overflow=0, rejected=0"))
    }

    func testAudioHealthTagKeysEachStreamSeparately() {
        let main = Self.audioHealth(packets: 1200, tag: "main")
        let alt = Self.audioHealth(packets: 3400, tag: "alt")
        XCTAssertEqual(ChattyLogLines.match(module: "MEDIA", message: main)?.key,
                       "MEDIA|Audio health (main): packets=#, queued=#ms, underruns=#, late=#, overflow=#, rejected=#")
        XCTAssertNotEqual(ChattyLogLines.match(module: "MEDIA", message: main)?.key,
                          ChattyLogLines.match(module: "MEDIA", message: alt)?.key)
        XCTAssertNotEqual(ChattyLogLines.match(module: "MEDIA", message: main)?.key,
                          ChattyLogLines.match(module: "MEDIA", message: Self.audioHealth(packets: 1200))?.key,
                          "untagged (original) format keeps its own key")
        XCTAssertNil(ChattyLogLines.match(module: "MEDIA", message: "Audio health (): packets=1, queued=1ms, underruns=0, late=0, overflow=0, rejected=0"))
        XCTAssertNil(ChattyLogLines.match(module: "MEDIA", message: "Audio healthy: packets=1, queued=1ms, underruns=0, late=0, overflow=0, rejected=0"))

        var filter = ChattyLogFilter()
        // Two streams logging every 5 s each: each is sampled on its own (first line of both passes).
        var passed: [String: [Double]] = [:]
        for second in stride(from: 0.0, through: 60, by: 5) {
            for tag in ["main", "alt"] {
                let line = Self.audioHealth(packets: Int(second) * 50, tag: tag)
                if filter.submit(module: "MEDIA", message: line, now: second)?.emit == true { passed[tag, default: []].append(second) }
            }
        }
        XCTAssertEqual(passed["main"], [0, 30, 60])
        XCTAssertEqual(passed["alt"], [0, 30, 60])
        // An untagged line (original format) is still limited, under its own key.
        XCTAssertEqual(filter.submit(module: "MEDIA", message: Self.audioHealth(packets: 5), now: 61)?.emit, true)
        XCTAssertEqual(filter.submit(module: "MEDIA", message: Self.audioHealth(packets: 6), now: 66)?.emit, false)
    }

    func testAudioHealthIsSampledButProblemCounterIncreasesAlwaysPass() {
        var filter = ChattyLogFilter()
        func submit(_ second: Double, _ line: String) -> LogRateLimiter.Outcome? {
            filter.submit(module: "MEDIA", message: line, now: second)
        }
        // Every 5 s like the receiver; quiet counters: one line per 30 s.
        var passed: [Double] = []
        for second in stride(from: 0.0, through: 60, by: 5) {
            if submit(second, Self.audioHealth(packets: Int(second) * 50))?.emit == true { passed.append(second) }
        }
        XCTAssertEqual(passed, [0, 30, 60])

        // Each problem counter that grows passes at once, with the count of lines suppressed before it.
        let underrun = submit(65, Self.audioHealth(packets: 3300, underruns: 1))
        XCTAssertEqual(underrun?.emit, true)
        XCTAssertEqual(underrun?.suppressedBefore, 0)
        XCTAssertEqual(submit(70, Self.audioHealth(packets: 3500, underruns: 1))?.emit, false, "unchanged: sampled")
        XCTAssertEqual(submit(75, Self.audioHealth(packets: 3700, underruns: 1, late: 2))?.emit, true)
        XCTAssertEqual(submit(80, Self.audioHealth(packets: 3900, underruns: 1, late: 2, overflow: 1))?.emit, true)
        XCTAssertEqual(submit(85, Self.audioHealth(packets: 4100, underruns: 1, late: 2, overflow: 1))?.emit, false)
        let rejected = submit(90, Self.audioHealth(packets: 4300, underruns: 1, late: 2, overflow: 1, rejected: 7))
        XCTAssertEqual(rejected?.emit, true)
        XCTAssertEqual(rejected?.suppressedBefore, 1)
        XCTAssertEqual(submit(95, Self.audioHealth(packets: 4500, underruns: 1, late: 2, overflow: 1, rejected: 7))?.emit, false)
        XCTAssertEqual(submit(120, Self.audioHealth(packets: 5500, underruns: 1, late: 2, overflow: 1, rejected: 7))?.emit, true,
                       "30 s after the last line passed")
        // Counters restarted (new audio stream): passes, and becomes the new reference.
        XCTAssertEqual(submit(125, Self.audioHealth(packets: 10))?.emit, true)
        XCTAssertEqual(submit(130, Self.audioHealth(packets: 200))?.emit, false)
        // Unparseable lines are never limited; other lines are not chatty at all.
        XCTAssertNil(submit(131, "Audio health: packets=1"))
        XCTAssertNil(submit(132, "SETUP rtsp://x [120 bytes]"))
    }
}
