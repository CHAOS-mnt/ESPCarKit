// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition: the Activity tab's log model (ActivityTimeline.swift).
import XCTest
@testable import DeviceModel

final class ActivityTimelineTests: XCTestCase {
    // MARK: Parsing

    func testWellFormedLineSplitsTimeTagAndMessage() {
        let entry = ActivityLogParser.parse("12:34:56.789 [BRIDGE] link ready (encrypted)", id: 7)
        XCTAssertEqual(entry.id, 7)
        XCTAssertEqual(entry.time, "12:34:56.789")
        XCTAssertEqual(entry.tag, "BRIDGE")
        XCTAssertEqual(entry.message, "link ready (encrypted)")
        XCTAssertEqual(entry.severity, .normal)
        XCTAssertEqual(entry.line, "12:34:56.789 [BRIDGE] link ready (encrypted)")
    }

    func testEveryModuleOfTheDiagnosticLogIsATag() {
        for tag in ["BRIDGE", "IAP2", "SESSION", "RTSP", "MEDIA", "APP"] {
            XCTAssertEqual(ActivityLogParser.parse("01:02:03.004 [\(tag)] x", id: 1).tag, tag)
        }
    }

    func testLineWithoutTagKeepsTheRestAsMessage() {
        let entry = ActivityLogParser.parse("09:00:00.000 Receiver stopped", id: 1)
        XCTAssertEqual(entry.time, "09:00:00.000")
        XCTAssertNil(entry.tag)
        XCTAssertEqual(entry.message, "Receiver stopped")
    }

    func testLineWithoutTimeOrTagIsAllMessage() {
        let entry = ActivityLogParser.parse("plain text [not a tag]", id: 1)
        XCTAssertNil(entry.time)
        XCTAssertNil(entry.tag)
        XCTAssertEqual(entry.message, "plain text [not a tag]")
    }

    func testTagWithoutTime() {
        let entry = ActivityLogParser.parse("[RTSP] GET /info", id: 1)
        XCTAssertNil(entry.time)
        XCTAssertEqual(entry.tag, "RTSP")
        XCTAssertEqual(entry.message, "GET /info")
    }

    func testTimeWithoutFraction() {
        let entry = ActivityLogParser.parse("23:59:59 [APP] late", id: 1)
        XCTAssertEqual(entry.time, "23:59:59")
        XCTAssertEqual(entry.tag, "APP")
    }

    func testBracketsThatAreNotATagStayInTheMessage() {
        // Lower case, too long, or not followed by a space.
        for message in ["[bridge] x", "[ABCDEFGHIJKLMNOP] x", "[APP]x", "[] x", "[2X] x"] {
            let entry = ActivityLogParser.parse("10:00:00.000 \(message)", id: 1)
            XCTAssertNil(entry.tag, message)
            XCTAssertEqual(entry.message, message)
        }
    }

    func testNotATimeStaysInTheMessage() {
        for line in ["1:02:03 [APP] x", "12:34 [APP] x", "12:34:56x [APP] x", "ab:cd:ef [APP] x"] {
            let entry = ActivityLogParser.parse(line, id: 1)
            XCTAssertNil(entry.time, line)
        }
    }

    func testMultiLineMessageKeepsItsLines() {
        let entry = ActivityLogParser.parse("10:00:00.000 [SESSION] first line\nsecond line\n  third", id: 1)
        XCTAssertEqual(entry.tag, "SESSION")
        XCTAssertEqual(entry.message, "first line\nsecond line\n  third")
    }

    func testEmptyLine() {
        let entry = ActivityLogParser.parse("", id: 1)
        XCTAssertNil(entry.time)
        XCTAssertNil(entry.tag)
        XCTAssertEqual(entry.message, "")
        XCTAssertEqual(entry.severity, .normal)
    }

    // MARK: Severity

    func testErrorWording() {
        for message in ["Listener failed: address in use", "Video display error: bad data", "error: link died",
                        "BLE connect failed: timeout", "Errors: 2", "authentication FAILURE"] {
            XCTAssertEqual(ActivityLogParser.severity(of: message), .error, message)
        }
    }

    func testWarningWording() {
        for message in ["timeout: identification", "Control connection rejected: busy", "request timed out",
                        "Cannot start: Enter the Wi-Fi network name before starting.",
                        "could not write Documents/Logs/espcarkit-latest.log", "stream 130 not implemented"] {
            XCTAssertEqual(ActivityLogParser.severity(of: message), .warning, message)
        }
    }

    func testErrorOutranksWarning() {
        XCTAssertEqual(ActivityLogParser.severity(of: "timeout: pairing failed"), .error)
    }

    func testNormalWording() {
        for message in ["Receiver stopped", "Connect: starting CarPlay with iPhone (AA:BB:CC:DD:EE:FF)",
                        "NWError POSIXErrorCode 54",   // not a whole word
                        "Audio health (main): packets=10, queued=40ms, underruns=0, late=0, overflow=0, rejected=0",
                        "failsafe engaged", "Errorless"] {
            XCTAssertEqual(ActivityLogParser.severity(of: message), .normal, message)
        }
    }

    func testParsedEntryCarriesTheSeverity() {
        XCTAssertEqual(ActivityLogParser.parse("10:00:00.000 [RTSP] Listener failed: x", id: 1).severity, .error)
        // The tag itself is not searched for problem words.
        XCTAssertEqual(ActivityLogParser.parse("10:00:00.000 [APP] fine", id: 1).severity, .normal)
    }

    // MARK: Timeline

    private func lines(_ range: ClosedRange<Int>) -> [String] {
        range.map { "10:00:00.000 [APP] line \($0)" }
    }

    func testAppendNumbersEntriesFromTheSourceSequence() {
        var timeline = ActivityTimeline(capacity: 10)
        let result = timeline.append(lines(1...3), endingAt: 3)
        XCTAssertEqual(result.added, 3)
        XCTAssertEqual(result.dropped, 0)
        XCTAssertEqual(timeline.entries.map(\.id), [1, 2, 3])
        XCTAssertEqual(timeline.lastSequence, 3)
        timeline.append(lines(4...5), endingAt: 5)
        XCTAssertEqual(timeline.entries.map(\.id), [1, 2, 3, 4, 5])
        XCTAssertEqual(timeline.entries.last?.message, "line 5")
    }

    func testBurstOverTheCapKeepsTheNewestRows() {
        var timeline = ActivityTimeline(capacity: 5)
        timeline.append(lines(1...3), endingAt: 3)
        let result = timeline.append(lines(4...20), endingAt: 20)
        XCTAssertEqual(timeline.entries.count, 5)
        XCTAssertEqual(timeline.entries.map(\.id), [16, 17, 18, 19, 20])
        XCTAssertEqual(timeline.entries.map(\.message), (16...20).map { "line \($0)" })
        XCTAssertEqual(result.added, 5)
        XCTAssertEqual(result.dropped, 3)
    }

    func testDefaultCapacityIsTheFormerBuffer() {
        var timeline = ActivityTimeline()
        XCTAssertEqual(timeline.capacity, 200)
        timeline.append(lines(1...2000), endingAt: 2000)
        XCTAssertEqual(timeline.entries.count, 200)
        XCTAssertEqual(timeline.entries.first?.id, 1801)
        XCTAssertEqual(Set(timeline.entries.map(\.id)).count, 200)
    }

    func testLinesLostFromTheSourceLeaveAGapButNoDuplicateIDs() {
        var timeline = ActivityTimeline(capacity: 50)
        timeline.append(lines(1...2), endingAt: 2)
        // The source dropped lines 3…7 before they were read: only 8…10 come back, numbered as the source numbers them.
        timeline.append(lines(8...10), endingAt: 10)
        XCTAssertEqual(timeline.entries.map(\.id), [1, 2, 8, 9, 10])
    }

    func testSourceReturningMoreLinesThanNumberedNeverReusesIDs() {
        var timeline = ActivityTimeline(capacity: 50)
        timeline.append(lines(1...3), endingAt: 3)
        timeline.append(lines(2...5), endingAt: 5)   // overlaps lines 2 and 3
        XCTAssertEqual(timeline.entries.map(\.id), [1, 2, 3, 4, 5])
        XCTAssertEqual(timeline.entries.map(\.message), ["line 1", "line 2", "line 3", "line 4", "line 5"])
    }

    func testStaleOrRepeatedSequenceIsIgnored() {
        var timeline = ActivityTimeline(capacity: 50)
        timeline.append(lines(1...3), endingAt: 3)
        XCTAssertEqual(timeline.append(lines(1...3), endingAt: 3).added, 0)
        XCTAssertEqual(timeline.append([], endingAt: 2).added, 0)
        XCTAssertEqual(timeline.entries.count, 3)
    }

    func testClearKeepsOnlyLaterLines() {
        var timeline = ActivityTimeline(capacity: 50)
        timeline.append(lines(1...3), endingAt: 3)
        timeline.clear(through: 6)   // lines 4…6 arrived in the source but were never shown
        XCTAssertTrue(timeline.entries.isEmpty)
        XCTAssertEqual(timeline.lastSequence, 6)
        timeline.append(lines(5...8), endingAt: 8)
        XCTAssertEqual(timeline.entries.map(\.id), [7, 8])
        timeline.clear(through: 2)   // never moves back
        XCTAssertEqual(timeline.lastSequence, 8)
    }

    func testTextIsEveryKeptLineAsLogged() {
        var timeline = ActivityTimeline(capacity: 2)
        timeline.append(["a", "10:00:00.000 [APP] b\nc", "d"], endingAt: 3)
        XCTAssertEqual(timeline.text, "10:00:00.000 [APP] b\nc\nd")
    }

    // MARK: Filter

    private func mixedTimeline() -> ActivityTimeline {
        var timeline = ActivityTimeline(capacity: 50)
        timeline.append([
            "10:00:00.000 [APP] Connect: starting CarPlay",
            "10:00:01.000 [BRIDGE] BLE connect failed: timeout",
            "10:00:02.000 [SESSION] timeout: identification",
            "10:00:03.000 [RTSP] GET /info",
            "10:00:04.000 [MEDIA] Audio health (main): packets=1, queued=0ms, underruns=0, late=0, overflow=0, rejected=0",
        ], endingAt: 5)
        return timeline
    }

    func testAllFilterShowsEverything() {
        XCTAssertEqual(mixedTimeline().visibleEntries(filter: .all).map(\.id), [1, 2, 3, 4, 5])
    }

    func testIssuesFilterShowsWarningsAndErrors() {
        let issues = mixedTimeline().visibleEntries(filter: .issues)
        XCTAssertEqual(issues.map(\.id), [2, 3])
        XCTAssertEqual(issues.map(\.severity), [.error, .warning])
    }

    func testSearchMatchesMessageAndTagCaseInsensitively() {
        let timeline = mixedTimeline()
        XCTAssertEqual(timeline.visibleEntries(filter: .all, query: "carplay").map(\.id), [1])
        XCTAssertEqual(timeline.visibleEntries(filter: .all, query: "rtsp").map(\.id), [4])
        XCTAssertEqual(timeline.visibleEntries(filter: .all, query: "  ").map(\.id), [1, 2, 3, 4, 5])
        XCTAssertEqual(timeline.visibleEntries(filter: .issues, query: "BLE").map(\.id), [2])
        XCTAssertEqual(timeline.visibleEntries(filter: .issues, query: "nothing like this").count, 0)
    }
}
