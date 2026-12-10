// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import TDSCarKitCore
@testable import WirelessCarPlay

/// Log rate limiting in `WirelessCarPlaySession` and the app's StartSession hold.
final class SessionLogNoiseTests: XCTestCase {
    private func lines(_ harness: Harness, containing text: String) -> [String] {
        harness.session.log.map(\.message).filter { $0.contains(text) }
    }

    private func summarisedCount(_ lines: [String]) -> Int {
        lines.compactMap { line -> Int? in
            guard let range = line.range(of: "×") else { return nil }
            return Int(line[range.upperBound...].prefix { $0.isNumber })
        }.reduce(0, +)
    }

    private func bootstrapped() -> Harness {
        let harness = Harness()
        harness.phone.scriptPlayPortOrder()
        harness.connect()
        harness.run(for: 2000)
        XCTAssertEqual(harness.session.status.stage, .postTransportWiFiConfigurationSent)
        return harness
    }

    func testUnhandledUpdatesAreOneLineEachRateLimitedAndStillCounted() {
        let harness = bootstrapped()
        let receivedBefore = harness.session.status.counters.messagesReceived
        for _ in 0..<60 {
            harness.phone.send(IAP2MessageID.nowPlayingUpdate, [IAP2Param.u8(0, 1)])
            harness.run(for: 1000)
        }
        harness.run(for: 40_000)   // let the last window end

        let status = harness.session.status
        XCTAssertEqual(status.counters.unknownMessages, 60)
        XCTAssertEqual(status.counters.messagesReceived - receivedBefore, 60)
        let full = lines(harness, containing: "byte body); unhandled, not answered")
        XCTAssertEqual(full.count, 3, "burst of 3, one line per message")
        XCTAssertTrue(full[0].hasPrefix("RX 0x5001 NowPlayingUpdate (5 byte body); unhandled, not answered; first on this link"),
                      full[0])
        XCTAssertFalse(full[1].contains("first on this link"))
        XCTAssertTrue(lines(harness, containing: "unhandled 0x5001").isEmpty, "no separate \"unhandled\" line any more")
        let summaries = lines(harness, containing: "×")
        XCTAssertEqual(summaries.first, "RX 0x5001 NowPlayingUpdate (unhandled) ×30 in last 30 s")
        XCTAssertEqual(summarisedCount(summaries), 57, "every suppressed message is in a summary")
        XCTAssertEqual(status.linkState, .normal)
    }

    func testFirstReceiptOfEachIDOnALinkIsAlwaysLogged() {
        var configuration = Harness.playPortVectorConfiguration()
        configuration.logRateLimit = LogRateLimiter.Rule(burst: 0, interval: 30)
        let harness = Harness(configuration: configuration)
        harness.phone.scriptPlayPortOrder()
        harness.connect()
        harness.run(for: 2000)
        harness.phone.send(0x5001)
        harness.phone.send(0x5001)
        harness.phone.send(0x5201)
        harness.run(for: 1000)
        XCTAssertEqual(lines(harness, containing: "; unhandled, not answered").count, 2)
        XCTAssertEqual(lines(harness, containing: "RX 0x5201 RouteGuidanceUpdate (0 byte body); unhandled").count, 1)

        // A new link logs its first receipt again; the old link's pending summary is flushed when it ends.
        harness.transport.closeSession(reason: .remote)
        XCTAssertEqual(lines(harness, containing: "RX 0x5001 NowPlayingUpdate (unhandled) ×1 in last").count, 1)
        harness.newPhone().scriptPlayPortOrder()
        harness.connect()
        harness.run(for: 2000)
        harness.phone.send(0x5001)
        harness.run(for: 1000)
        XCTAssertEqual(lines(harness, containing: "RX 0x5001 NowPlayingUpdate (0 byte body); unhandled, not answered; first on this link").count, 2)
    }

    func testBootstrapMessagesAreNeverRateLimited() {
        let harness = bootstrapped()
        for _ in 0..<10 { harness.phone.send(IAP2MessageID.carPlayAvailability) }
        harness.run(for: 1000)
        XCTAssertEqual(lines(harness, containing: "RX 0x4300 CarPlayAvailability").count, 11)
        XCTAssertEqual(lines(harness, containing: "TX 0x4301 CarPlayStartSession").count, 11)
        XCTAssertEqual(lines(harness, containing: "RX 0x1D00 StartIdentification").count, 1)
        XCTAssertTrue(lines(harness, containing: "×").isEmpty)
    }

    /// The phone's USB transport identifier (0x4E0E usb, 0x4300 wired identifier) is a device identifier: only its
    /// length is logged. The Bluetooth address stays (the UI shows it anyway); the status keeps the full value.
    func testUSBTransportIdentifierIsNotLogged() {
        let harness = bootstrapped()   // the scripted 0x4E0E carries usb="usb-0001"
        let wiredIdentifier = "00008110-000A1B2C3D4E801E"
        harness.phone.send(IAP2MessageID.carPlayAvailability, [
            try! IAP2Param.group(0, [IAP2Param.u8(0, 1), IAP2Param.string(1, wiredIdentifier)]),
            try! IAP2Param.group(1, [IAP2Param.u8(0, 1), IAP2Param.string(1, "F0:99:B6:00:00:01")]),
        ])
        harness.run(for: 1000)
        XCTAssertEqual(lines(harness, containing: "device transport identifiers bluetooth=F0:99:B6:00:00:01 usb=<8 chars>").count, 1)
        XCTAssertEqual(lines(harness, containing: "CarPlay availability wired=1(<25 chars>) wireless=1(F0:99:B6:00:00:01)").count, 1)
        XCTAssertTrue(lines(harness, containing: "usb-0001").isEmpty, "USB transport identifier must not be logged")
        XCTAssertTrue(lines(harness, containing: wiredIdentifier).isEmpty, "wired identifier must not be logged")
        XCTAssertEqual(harness.session.status.phoneUSBTransportIdentifier, "usb-0001")
        XCTAssertEqual(harness.session.status.carPlayAvailability?.wired?.identifier, wiredIdentifier)
    }

    func testOtherSessionDataLinesAreRateLimited() {
        let harness = bootstrapped()
        for _ in 0..<10 {
            try? harness.phone.channel.link.send(Data([1, 2, 3]), session: 11, now: harness.scheduler.now)
            harness.run(for: 100)
        }
        harness.run(for: 31_000)
        XCTAssertEqual(lines(harness, containing: "session 11 data, 3 byte(s)").count, 3)
        XCTAssertTrue(lines(harness, containing: "session 11 data, 3 byte(s) (acknowledged, not interpreted); first on this link")
            .count == 1)
        XCTAssertEqual(summarisedCount(lines(harness, containing: "session 11 data (acknowledged, not interpreted) ×")), 7)
        let summaryEntries = harness.session.log.filter { $0.message.contains("session 11 data (acknowledged, not interpreted) ×") }
        XCTAssertFalse(summaryEntries.isEmpty)
        XCTAssertTrue(summaryEntries.allSatisfy { $0.category == .link }, "summaries use the link category")
        XCTAssertEqual(harness.events.filter { $0 == .otherSessionData(session: 11, length: 3) }.count, 10)
    }

    func testHeldStartSessionStillIdentifiesAndAuthenticates() {
        let harness = Harness()
        harness.session.holdsStartSession = true
        harness.phone.scriptPlayPortOrder()
        harness.connect()
        harness.run(for: 2000)
        var status = harness.session.status
        XCTAssertEqual(status.identification, .accepted)
        XCTAssertEqual(status.authentication, .succeeded)
        XCTAssertEqual(status.stage, .wifiConfigurationSent)
        XCTAssertTrue(harness.phone.received(IAP2MessageID.carPlayStartSession).isEmpty, "no second invitation")
        XCTAssertEqual(status.counters.startSessionsHeld, 1)
        XCTAssertEqual(status.counters.startSessionsSent, 0)
        XCTAssertTrue(harness.events.contains(.startSessionHeld))
        XCTAssertFalse(harness.events.contains { if case .startSessionSent = $0 { return true } else { return false } })
        XCTAssertEqual(lines(harness, containing: "StartSession held by the app").count, 1)
        harness.run(for: 60_000)
        status = harness.session.status
        XCTAssertEqual(status.linkState, .normal, "the link stays up")
        // The StartSession timeout (20 s) does not run while StartSession is held.
        XCTAssertFalse(status.timeouts.contains(.startSession))
        XCTAssertNil(status.lastError)
        XCTAssertFalse(harness.events.contains(.timeout(.startSession)))

        // Released: the next 0x4300 is answered.
        harness.session.holdsStartSession = false
        harness.phone.send(IAP2MessageID.carPlayAvailability)
        harness.run(for: 1000)
        status = harness.session.status
        XCTAssertEqual(harness.phone.received(IAP2MessageID.carPlayStartSession).count, 1)
        XCTAssertEqual(status.counters.startSessionsSent, 1)
        XCTAssertEqual(status.stage, .postTransportWiFiConfigurationSent)
        XCTAssertNil(status.lastError)
    }

    /// The app releases the hold after AirPlay ended (with or without automatic recovery: the session has no
    /// notion of it) and calls `answerHeldStartSession()`: the 0x4300 held during AirPlay gets exactly one 0x4301.
    func testHeldStartSessionIsAnsweredOnceWhenReleased() {
        let harness = Harness()
        harness.session.holdsStartSession = true
        harness.phone.scriptPlayPortOrder()
        harness.connect()
        harness.run(for: 30_000)
        XCTAssertEqual(harness.session.status.counters.startSessionsHeld, 1)

        harness.session.answerHeldStartSession()   // still held: nothing
        harness.run(for: 1000)
        XCTAssertTrue(harness.phone.received(IAP2MessageID.carPlayStartSession).isEmpty)

        harness.session.holdsStartSession = false
        harness.session.answerHeldStartSession()
        harness.run(for: 1000)
        XCTAssertEqual(harness.phone.received(IAP2MessageID.carPlayStartSession).count, 1)
        XCTAssertEqual(harness.session.status.counters.startSessionsSent, 1)
        XCTAssertTrue(harness.events.contains(.startSessionSent(count: 1)))
        XCTAssertEqual(lines(harness, containing: "answering the CarPlay availability (0x4300) held").count, 1)

        harness.session.answerHeldStartSession()   // already answered on this link
        harness.run(for: 30_000)
        XCTAssertEqual(harness.phone.received(IAP2MessageID.carPlayStartSession).count, 1)
        XCTAssertNil(harness.session.status.lastError)
    }

    func testAnswerHeldStartSessionWithNothingHeldSendsNothing() {
        // Never held: the 0x4300 was answered normally.
        let harness = Harness()
        harness.phone.scriptPlayPortOrder()
        harness.connect()
        harness.run(for: 2000)
        XCTAssertEqual(harness.phone.received(IAP2MessageID.carPlayStartSession).count, 1)
        harness.session.answerHeldStartSession()
        harness.run(for: 1000)
        XCTAssertEqual(harness.phone.received(IAP2MessageID.carPlayStartSession).count, 1)

        // Held and released without any 0x4300 arriving in between.
        harness.session.holdsStartSession = true
        harness.run(for: 5000)
        harness.session.holdsStartSession = false
        harness.session.answerHeldStartSession()
        harness.run(for: 1000)
        XCTAssertEqual(harness.phone.received(IAP2MessageID.carPlayStartSession).count, 1)
    }

    func testReleasingTheHoldRestartsTheStartSessionTimeoutWindow() {
        let harness = Harness()
        harness.session.holdsStartSession = true
        harness.phone.scriptPlayPortOrder()
        harness.connect()
        harness.run(for: 60_000)
        XCTAssertTrue(harness.session.status.timeouts.isEmpty)

        harness.session.holdsStartSession = false   // released, but not answered
        harness.run(for: 19_000)
        XCTAssertFalse(harness.session.status.timeouts.contains(.startSession), "a fresh 20 s window")
        harness.run(for: 2000)
        XCTAssertTrue(harness.session.status.timeouts.contains(.startSession))
        XCTAssertNotNil(harness.session.status.lastError)
    }
}
