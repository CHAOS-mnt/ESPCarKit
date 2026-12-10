// SPDX-License-Identifier: GPL-3.0-or-later
//
// Bluetooth inquiry (scan), BRIDGE_PROTOCOL.md §5.11, §6.9, §6.10: codec incl. name / RSSI /
// Class of Device edge cases, and the engine: start → results → complete, cancel and its races, BUSY retry,
// UNSUPPORTED detection, mutual exclusion with RFCOMM (auto-connect paused, refusal, explicit disconnect incl. probe
// failures, cancellation per stage, BUSY after RFCOMM_CLOSED, the phone reconnecting meanwhile), reset on
// BRIDGE_READY / link loss, name re-reports (§6.9) and repeats, the results cap.
import Foundation
import XCTest
@testable import ESPBridge

private let iphone = InquiryResultEvent(address: addr("5C:F7:E6:12:34:56"), classOfDevice: 0x5A020C, rssi: -60,
                                        name: "小明的iPhone")
private let headset = InquiryResultEvent(address: addr("00:11:22:33:44:55"), classOfDevice: 0x240404, rssi: 0x7F, name: "")

/// The error of a `startInquiry` result (`Result<Void, _>` is not Equatable).
private func failure(_ r: Result<Void, BridgeInquiryError>?) -> BridgeInquiryError? {
    if case .failure(let e)? = r { return e }
    return nil
}

private func resultMessage(_ e: InquiryResultEvent) -> BridgeMessage { .event(.inquiryResult(e)) }

private func completeMessage(_ reason: InquiryCompleteEvent.Reason, reported: UInt8 = 0, bt: UInt8 = 0) -> BridgeMessage {
    .event(.inquiryComplete(InquiryCompleteEvent(reason: reason, btStatus: bt, reported: reported)))
}

private func response(_ id: UInt16?, _ status: BridgeErrorCode = .ok, detail: UInt16 = 0) -> BridgeMessage {
    .response(id: id!, BridgeResponse(status: status, detail: detail))
}

/// Body bytes of INQUIRY_RESULT with a raw name field.
private func resultBody(cod: [UInt8] = [0x5A, 0x02, 0x0C], rssi: UInt8 = 0xC4, nameLength: UInt8? = nil,
                        name: [UInt8]) -> [UInt8] {
    hexBytes("5cf7e6123456") + cod + [rssi, nameLength ?? UInt8(name.count)] + name
}

private extension ManualLink {
    var inquiryEnds: [BridgeInquiryEnd] {
        events.compactMap { if case .inquiryEnded(let e) = $0 { return e } else { return nil } }
    }
    var inquiryResultEvents: [InquiryResultEvent] {
        events.compactMap { if case .inquiryResult(let e) = $0 { return e } else { return nil } }
    }
    var inquiryStarts: Int {
        events.filter { if case .inquiryStarted = $0 { return true } else { return false } }.count
    }
}

private func autoConfig(initialDelay: Double = 0.5) -> BridgeClientConfiguration {
    var c = Harness.defaultConfig(autoConnect: true)
    c.autoConnect.phoneAddress = Fixed.phone
    c.autoConnect.initialDelay = initialDelay
    return c
}

// MARK: - Codec

final class InquiryCodecTests: XCTestCase {
    func testCommandsEncodeAndDecode() throws {
        XCTAssertEqual(BridgeCommand.inquiryStart(duration: 48, flags: 0).encodeBody().hex, "3000")
        XCTAssertEqual(BridgeCommand.inquiryCancel.encodeBody(), [])
        XCTAssertEqual(BridgeCommand.minimumLength(of: .inquiryStart), 2)
        XCTAssertEqual(BridgeCommand.minimumLength(of: .inquiryCancel), 0)
        XCTAssertEqual(try BridgeCommand(type: .inquiryStart, body: [8, 0, 0xEE]), .inquiryStart(duration: 8, flags: 0))
        // Out-of-range values decode (the Bridge, not the codec, answers INVALID_PARAM).
        XCTAssertEqual(try BridgeCommand(type: .inquiryStart, body: [0, 1]), .inquiryStart(duration: 0, flags: 1))
        XCTAssertThrowsError(try BridgeCommand(type: .inquiryStart, body: [8]))
        XCTAssertEqual(try BridgeCommand(type: .inquiryCancel, body: [1, 2]), .inquiryCancel)
    }

    func testEmptyName() throws {
        let e = try InquiryResultEvent(body: resultBody(name: []))
        XCTAssertEqual(e.name, "")
        XCTAssertEqual(InquiryResultEvent(address: e.address, classOfDevice: 0x5A020C, rssi: -60, name: "").encodeBody(),
                       resultBody(name: []))
    }

    func testNameOf32BytesAndTruncation() throws {
        let ascii32 = String(repeating: "a", count: 32)
        let e = try InquiryResultEvent(body: resultBody(name: Array(ascii32.utf8)))
        XCTAssertEqual(e.name, ascii32)
        XCTAssertEqual(e.encodeBody(), resultBody(name: Array(ascii32.utf8)))
        // Encoding truncates to 32 bytes, never inside a UTF-8 character (§6.9).
        var longer = e
        longer.name = ascii32 + "b"
        XCTAssertEqual(try InquiryResultEvent(body: longer.encodeBody()).name, ascii32)
        longer.name = String(repeating: "小", count: 11)   // 33 bytes
        let encoded = longer.encodeBody()
        XCTAssertEqual(encoded[10], 30)
        XCTAssertEqual(try InquiryResultEvent(body: encoded).name, String(repeating: "小", count: 10))
        // A Bridge sending more than 32 bytes is accepted as sent.
        let ascii40 = String(repeating: "z", count: 40)
        XCTAssertEqual(try InquiryResultEvent(body: resultBody(name: Array(ascii40.utf8))).name, ascii40)
    }

    func testInvalidUTF8IsDecodedLossilyAndNeverRejected() throws {
        let e = try InquiryResultEvent(body: resultBody(name: [0x41, 0xFF, 0xC3, 0x28, 0x42]))
        XCTAssertTrue(e.name.hasPrefix("A"))
        XCTAssertTrue(e.name.hasSuffix("(B"))
        XCTAssertTrue(e.name.contains("\u{FFFD}"))
        // A multi-byte character cut off at the end of the field.
        let cut = try InquiryResultEvent(body: resultBody(name: [0x69, 0xE5, 0xB0]))
        XCTAssertTrue(cut.name.hasPrefix("i"))
        XCTAssertTrue(cut.name.contains("\u{FFFD}"))
        // Every byte value at every position: decoding never traps.
        for b in 0...255 {
            XCTAssertNoThrow(try InquiryResultEvent(body: resultBody(name: [UInt8(b), 0x80, UInt8(255 - b)])))
        }
        // §6.9: a NUL byte ends the name.
        XCTAssertEqual(try InquiryResultEvent(body: resultBody(name: [0x41, 0x00, 0x42])).name, "A")
    }

    func testNameOverrunAndShortBodiesThrow() {
        XCTAssertThrowsError(try InquiryResultEvent(body: resultBody(nameLength: 5, name: [0x41]))) { error in
            XCTAssertEqual(error as? BridgeDecodeError, .tooShort(.inquiryResult, needed: 16, got: 12))
        }
        XCTAssertThrowsError(try InquiryResultEvent(body: Array(resultBody(name: []).prefix(10))))
        XCTAssertThrowsError(try InquiryCompleteEvent(body: [0, 0, 3]))
    }

    func testRSSI() throws {
        XCTAssertNil(try InquiryResultEvent(body: resultBody(rssi: 0x7F, name: [])).rssiDBm, "0x7F = unknown")
        XCTAssertEqual(try InquiryResultEvent(body: resultBody(rssi: 0xC4, name: [])).rssiDBm, -60)
        XCTAssertEqual(try InquiryResultEvent(body: resultBody(rssi: 0x80, name: [])).rssiDBm, -128)
        XCTAssertEqual(try InquiryResultEvent(body: resultBody(rssi: 0x00, name: [])).rssiDBm, 0)
        XCTAssertEqual(headset.encodeBody()[9], 0x7F)
        XCTAssertTrue(headset.description.contains("rssi unknown"))
    }

    func testClassOfDeviceIsBigEndian() throws {
        let e = try InquiryResultEvent(body: resultBody(cod: [0x5A, 0x02, 0x0C], name: []))
        XCTAssertEqual(e.classOfDevice, 0x5A020C)
        XCTAssertEqual(e.majorDeviceClass, 0x02)
        XCTAssertTrue(e.isPhone)
        let other = try InquiryResultEvent(body: resultBody(cod: [0x24, 0x04, 0x04], name: []))
        XCTAssertEqual(other.classOfDevice, 0x240404)
        XCTAssertEqual(other.majorDeviceClass, 0x04)   // audio / video
        XCTAssertFalse(other.isPhone)
        // Reversed byte order would read 0x0C025A: major class 0x02 by accident, so check the bytes too.
        let encoded = InquiryResultEvent(address: Fixed.phone, classOfDevice: 0x123456, rssi: 0, name: "").encodeBody()
        XCTAssertEqual(Array(encoded[6..<9]), [0x12, 0x34, 0x56])
        XCTAssertEqual(InquiryResultEvent(address: Fixed.phone, classOfDevice: 0xFF12_3456, rssi: 0, name: "").classOfDevice,
                       0x123456, "24 bits")
    }

    func testCompleteReasons() throws {
        for (raw, reason) in [(0, InquiryCompleteEvent.Reason.timeElapsed), (1, .cancelled), (2, .error), (9, .unknown(9))] {
            let e = try InquiryCompleteEvent(body: [UInt8(raw), 0x0C, 255, 255, 0xAA])   // trailing byte ignored
            XCTAssertEqual(e.reason, reason)
            XCTAssertEqual(e.reason.rawValue, UInt8(raw))
            XCTAssertEqual(e.btStatus, 0x0C)
            XCTAssertEqual(e.reported, 255)
            XCTAssertEqual(e.dropped, 255)
            XCTAssertEqual(e.encodeBody(), [UInt8(raw), 0x0C, 255, 255])
        }
    }
}

// MARK: - Engine

final class InquiryEngineTests: XCTestCase {
    func testStartResultsCompleteThroughFakeBridge() {
        var bridge = FakeBridge.Config()
        bridge.scanDevices = [iphone, headset]
        let h = Harness(bridge: bridge)
        h.connect()
        XCTAssertNil(h.engine.inquirySupported)
        var started: Result<Void, BridgeInquiryError>?
        h.engine.startInquiry(now: h.now) { started = $0 }
        h.pump()
        guard case .success? = started else { return XCTFail("\(String(describing: started))") }
        XCTAssertEqual(h.sentFrames(ofType: .inquiryStart).map(\.payload.hex), ["0800"], "default 8 units, flags 0")
        XCTAssertTrue(h.engine.inquiryRunning)
        XCTAssertTrue(h.engine.inquiryActive)
        XCTAssertEqual(h.engine.inquirySupported, true)
        XCTAssertEqual(h.engine.inquiryResults, [iphone, headset])
        XCTAssertTrue(h.events.contains(.inquiryStarted(durationUnits: 8)))
        XCTAssertTrue(h.events.contains(.inquiryResult(iphone)))
        XCTAssertTrue(h.events.contains(.inquiryResult(headset)))
        // RFCOMM_CONNECT during the scan is BUSY at the Bridge (§5.11).
        var connect: Result<Void, BridgeCommandError>?
        h.engine.rfcommConnect(address: Fixed.phone, now: h.now) { connect = $0 }
        h.pump()
        XCTAssertEqual(connect.map { r -> String in if case .failure(let e) = r { return "\(e)" } else { return "ok" } }, "BUSY")

        h.bridge.completeInquiry()
        h.pump()
        XCTAssertTrue(h.events.contains(.inquiryEnded(.completed(InquiryCompleteEvent(reason: .timeElapsed, reported: 2)))))
        XCTAssertFalse(h.engine.inquiryActive)
        XCTAssertEqual(h.engine.inquiryResults, [iphone, headset], "kept until the next scan starts")
        XCTAssertNil(h.engine.lastCloseReason)
    }

    /// §6.9: a device whose first report had no name may be reported once more with the name; the Host updates the
    /// existing entry by address (same position, newer RSSI / CoD) and the result is reported again.
    func testNameReReportUpdatesTheEntryInPlace() {
        let m = ManualLink()
        m.handshake(idle: 0)
        m.engine.startInquiry(durationUnits: 4, now: m.now)
        XCTAssertEqual(m.written(.inquiryStart).last?.payload.hex, "0400")
        m.receive(response(m.lastID(.inquiryStart)))
        var named = headset
        named.name = "Kopfhörer"
        named.rssi = -50
        named.classOfDevice = 0x240418
        m.receive(resultMessage(headset), resultMessage(iphone), resultMessage(named))
        XCTAssertEqual(m.engine.inquiryResults, [named, iphone], "updated in place, position kept")
        XCTAssertEqual(m.inquiryResultEvents, [headset, iphone, named], "reported again: consumers replace by address")
        // A different non-empty name replaces it as well.
        var renamed = named
        renamed.name = "Headset"
        m.receive(resultMessage(renamed))
        XCTAssertEqual(m.engine.inquiryResults, [renamed, iphone])
        XCTAssertEqual(m.inquiryResultEvents.last, renamed)
        XCTAssertEqual(m.engine.counters.toleratedEvents, 0)
        XCTAssertTrue(m.warnings.isEmpty)
    }

    func testRepeatWithNothingNewIsIgnored() {
        let m = ManualLink()
        m.handshake(idle: 0)
        m.engine.startInquiry(now: m.now)
        m.receive(response(m.lastID(.inquiryStart)))
        var louder = iphone
        louder.rssi = -30   // same name: nothing new
        var unnamed = iphone
        unnamed.name = ""   // an empty name never replaces a known one
        m.receive(resultMessage(iphone), resultMessage(louder), resultMessage(unnamed), resultMessage(headset),
                  resultMessage(headset))
        XCTAssertEqual(m.inquiryResultEvents, [iphone, headset])
        XCTAssertEqual(m.engine.inquiryResults, [iphone, headset])
        XCTAssertEqual(m.engine.counters.toleratedEvents, 3)
        XCTAssertTrue(m.warnings.isEmpty)
    }

    /// At most `inquiryMaxResults` devices are kept; further new addresses are only counted (once each).
    func testResultsAreCappedAndTheRestCounted() {
        XCTAssertEqual(BridgeClientConfiguration().inquiryMaxResults, 64)
        var config = Harness.defaultConfig()
        config.inquiryMaxResults = 2
        let m = ManualLink(config: config)
        m.handshake(idle: 0)
        m.engine.startInquiry(now: m.now)
        m.receive(response(m.lastID(.inquiryStart)))
        let third = InquiryResultEvent(address: addr("10:00:00:00:00:03"), classOfDevice: 0x5A020C, rssi: -70, name: "")
        var thirdNamed = third
        thirdNamed.name = "third"
        let fourth = InquiryResultEvent(address: addr("10:00:00:00:00:04"), classOfDevice: 0x000100, rssi: -80, name: "pc")
        m.receive(resultMessage(iphone), resultMessage(headset), resultMessage(third), resultMessage(thirdNamed),
                  resultMessage(fourth))
        XCTAssertEqual(m.engine.inquiryResults, [iphone, headset])
        XCTAssertEqual(m.inquiryResultEvents, [iphone, headset])
        XCTAssertEqual(m.engine.inquiryResultsNotShown, 2, "per address")
        // A listed device still gets its name.
        var headsetNamed = headset
        headsetNamed.name = "H"
        m.receive(resultMessage(headsetNamed))
        XCTAssertEqual(m.engine.inquiryResults, [iphone, headsetNamed])
        // Reset when the next scan starts.
        m.receive(completeMessage(.timeElapsed, reported: 5))
        XCTAssertEqual(m.engine.inquiryResultsNotShown, 2, "kept until the next scan starts")
        m.engine.startInquiry(now: m.now)
        m.receive(response(m.lastID(.inquiryStart)))
        XCTAssertEqual(m.engine.inquiryResultsNotShown, 0)
        XCTAssertTrue(m.engine.inquiryResults.isEmpty)
    }

    func testCancelStopsTheScan() {
        let m = ManualLink()
        m.handshake(idle: 0)
        m.engine.startInquiry(now: m.now)
        m.receive(response(m.lastID(.inquiryStart)), resultMessage(iphone))
        var cancel: Result<BridgeInquiryCancelResult, BridgeInquiryError>?
        m.engine.cancelInquiry(now: m.now) { cancel = $0 }
        XCTAssertEqual(m.written(.inquiryCancel).count, 1)
        XCTAssertTrue(m.engine.inquiryRunning, "until INQUIRY_COMPLETE")
        m.receive(response(m.lastID(.inquiryCancel)), completeMessage(.cancelled, reported: 1))
        XCTAssertEqual(cancel, .success(.stopping))
        XCTAssertEqual(m.inquiryEnds, [.completed(InquiryCompleteEvent(reason: .cancelled, reported: 1))])
        XCTAssertFalse(m.engine.inquiryActive)
    }

    /// §5.11: cancel and the natural end can race: INQUIRY_COMPLETE(0) first, then NOT_CONNECTED for the cancel.
    func testCancelRacingTheNaturalEnd() {
        let m = ManualLink()
        m.handshake(idle: 0)
        m.engine.startInquiry(now: m.now)
        m.receive(response(m.lastID(.inquiryStart)))
        var cancel: Result<BridgeInquiryCancelResult, BridgeInquiryError>?
        m.engine.cancelInquiry(now: m.now) { cancel = $0 }
        m.receive(completeMessage(.timeElapsed), response(m.lastID(.inquiryCancel), .notConnected))
        XCTAssertEqual(cancel, .success(.notRunning))
        XCTAssertEqual(m.inquiryEnds, [.completed(InquiryCompleteEvent(reason: .timeElapsed, reported: 0))])
        XCTAssertTrue(m.warnings.isEmpty)
        XCTAssertNil(m.linkClosed)
    }

    /// §6.10: when the controller does not confirm the cancel in time the reason is 2, not 1.
    func testCancelNotConfirmedByTheControllerEndsWithReason2() {
        let m = ManualLink()
        m.handshake(idle: 0)
        m.engine.startInquiry(now: m.now)
        m.receive(response(m.lastID(.inquiryStart)))
        var cancel: Result<BridgeInquiryCancelResult, BridgeInquiryError>?
        m.engine.cancelInquiry(now: m.now) { cancel = $0 }
        // §5.11: a second cancel while stopping is OK as well; still one INQUIRY_COMPLETE.
        var second: Result<BridgeInquiryCancelResult, BridgeInquiryError>?
        m.engine.cancelInquiry(now: m.now) { second = $0 }
        let ids = m.written(.inquiryCancel).map(\.id)
        XCTAssertEqual(ids.count, 2)
        m.receive(response(ids[0]), response(ids[1]), completeMessage(.error, bt: 0x03))
        XCTAssertEqual(cancel, .success(.stopping))
        XCTAssertEqual(second, .success(.stopping))
        XCTAssertEqual(m.inquiryEnds, [.completed(InquiryCompleteEvent(reason: .error, btStatus: 0x03, reported: 0))])
        XCTAssertFalse(m.engine.inquiryActive)
    }

    func testCancelWhileStartIsInFlight() {
        // The start is BUSY: not retried, it fails as cancelled; the cancel finds nothing to stop.
        let m = ManualLink()
        m.handshake(idle: 0)
        m.clear()
        var start: Result<Void, BridgeInquiryError>?
        var cancel: Result<BridgeInquiryCancelResult, BridgeInquiryError>?
        m.engine.startInquiry(now: m.now) { start = $0 }
        m.engine.cancelInquiry(now: m.now) { cancel = $0 }
        XCTAssertEqual(m.written.map(\.type), [.inquiryStart, .inquiryCancel], "the cancel follows the start")
        m.receive(response(m.lastID(.inquiryStart), .busy), response(m.lastID(.inquiryCancel), .notConnected))
        XCTAssertEqual(failure(start), .cancelled)
        XCTAssertEqual(cancel, .success(.notRunning))
        m.advance(by: 3)
        XCTAssertEqual(m.written(.inquiryStart).count, 1)
        XCTAssertFalse(m.engine.inquiryActive)

        // The start is accepted: it succeeds, the cancel stops it.
        m.clear()
        start = nil
        cancel = nil
        m.engine.startInquiry(now: m.now) { start = $0 }
        m.engine.cancelInquiry(now: m.now) { cancel = $0 }
        m.receive(response(m.lastID(.inquiryStart)), response(m.lastID(.inquiryCancel)), completeMessage(.cancelled))
        guard case .success? = start else { return XCTFail("\(String(describing: start))") }
        XCTAssertEqual(cancel, .success(.stopping))
        XCTAssertEqual(m.inquiryStarts, 1)
        XCTAssertEqual(m.inquiryEnds.count, 1)
    }

    func testCancelBeforeTheStartIsSentAgainIsLocal() {
        let m = ManualLink()
        m.handshake(idle: 0)
        var start: Result<Void, BridgeInquiryError>?
        m.engine.startInquiry(now: m.now) { start = $0 }
        m.receive(response(m.lastID(.inquiryStart), .busy))
        XCTAssertTrue(m.engine.inquiryActive, "waiting to retry")
        var cancel: Result<BridgeInquiryCancelResult, BridgeInquiryError>?
        m.engine.cancelInquiry(now: m.now) { cancel = $0 }
        XCTAssertEqual(failure(start), .cancelled)
        XCTAssertEqual(cancel, .success(.notRunning))
        XCTAssertTrue(m.written(.inquiryCancel).isEmpty)
        m.advance(by: 5)
        XCTAssertEqual(m.written(.inquiryStart).count, 1, "no retry after the cancel")

        // Nothing running at all: answered locally.
        cancel = nil
        m.engine.cancelInquiry(now: m.now) { cancel = $0 }
        XCTAssertEqual(cancel, .success(.notRunning))
        XCTAssertTrue(m.written(.inquiryCancel).isEmpty)
    }

    /// §5.11: BUSY is temporary, retry after 1 s.
    func testBusyIsRetriedEverySecond() {
        let m = ManualLink()
        m.handshake(idle: 0)
        var start: Result<Void, BridgeInquiryError>?
        m.engine.startInquiry(now: m.now) { start = $0 }
        m.receive(response(m.lastID(.inquiryStart), .busy))
        XCTAssertNil(start)
        m.advance(by: 0.9)
        XCTAssertEqual(m.written(.inquiryStart).count, 1)
        m.advance(by: 0.1)
        XCTAssertEqual(m.written(.inquiryStart).count, 2)
        m.receive(response(m.lastID(.inquiryStart), .busy))
        m.advance(by: 1)
        XCTAssertEqual(m.written(.inquiryStart).count, 3)
        m.receive(response(m.lastID(.inquiryStart)))
        guard case .success? = start else { return XCTFail("\(String(describing: start))") }
        XCTAssertTrue(m.engine.inquiryRunning)
        XCTAssertEqual(m.inquiryStarts, 1)
    }

    func testBusyGivesUpAfterTheRetryWindow() {
        var config = Harness.defaultConfig()
        config.inquiryBusyRetryWindow = 3
        let m = ManualLink(config: config)
        m.handshake(idle: 0)
        var start: Result<Void, BridgeInquiryError>?
        m.engine.startInquiry(now: m.now) { start = $0 }
        for _ in 0..<10 where start == nil {
            m.receive(response(m.lastID(.inquiryStart), .busy))
            m.advance(by: 1)
        }
        XCTAssertEqual(failure(start), .busy)
        XCTAssertEqual(m.written(.inquiryStart).count, 4, "t = 0, 1, 2, 3")
        XCTAssertFalse(m.engine.inquiryActive)
        XCTAssertEqual(m.engine.inquirySupported, true, "BUSY comes from firmware that knows the command")
    }

    func testUnsupportedIsRememberedForTheConnection() {
        let m = ManualLink()
        m.handshake(idle: 0)
        var start: Result<Void, BridgeInquiryError>?
        m.engine.startInquiry(now: m.now) { start = $0 }
        m.receive(response(m.lastID(.inquiryStart), .unsupported))
        XCTAssertEqual(failure(start), .unsupported)
        XCTAssertEqual(m.engine.inquirySupported, false)
        XCTAssertFalse(m.engine.inquiryActive)
        m.clear()
        start = nil
        m.engine.startInquiry(now: m.now) { start = $0 }
        XCTAssertEqual(failure(start), .unsupported)
        XCTAssertTrue(m.written.isEmpty, "refused locally")
        XCTAssertEqual(BridgeInquiryError.unsupported.description, "the bridge firmware does not support scanning")

        // A new connection may be other firmware: asked again.
        m.handshake(idle: 0)
        XCTAssertNil(m.engine.inquirySupported)
        m.clear()
        m.engine.startInquiry(now: m.now)
        XCTAssertEqual(m.written(.inquiryStart).count, 1)
    }

    func testUnsupportedThroughFakeBridge() {
        var bridge = FakeBridge.Config()
        bridge.inquiryUnsupported = true
        let h = Harness(bridge: bridge)
        h.connect()
        var start: Result<Void, BridgeInquiryError>?
        h.engine.startInquiry(now: h.now) { start = $0 }
        h.pump()
        XCTAssertEqual(failure(start), .unsupported)
        XCTAssertEqual(h.engine.inquirySupported, false)
        XCTAssertEqual(h.engine.phase, .ready, "UNSUPPORTED is not fatal")
    }

    func testOtherRefusals() {
        let m = ManualLink()
        var results: [Result<Void, BridgeInquiryError>] = []
        m.engine.startInquiry(now: m.now) { results.append($0) }   // not connected
        m.handshake(idle: 0)
        m.clear()
        m.engine.startInquiry(durationUnits: 0, now: m.now) { results.append($0) }
        m.engine.startInquiry(durationUnits: 49, now: m.now) { results.append($0) }
        XCTAssertTrue(m.written.isEmpty)
        for (status, detail) in [(BridgeErrorCode.btNotReady, UInt16(0)), (.btError, 0x0C), (.invalidParam, 0)] {
            m.engine.startInquiry(durationUnits: 48, now: m.now) { results.append($0) }
            XCTAssertEqual(m.written(.inquiryStart).last?.payload.hex, "3000")
            m.receive(response(m.lastID(.inquiryStart), status, detail: detail))
        }
        m.engine.startInquiry(now: m.now) { results.append($0) }
        m.receive(response(m.lastID(.inquiryStart)))
        m.engine.startInquiry(now: m.now) { results.append($0) }   // already running
        XCTAssertEqual(results.map { r -> String in
            switch r {
            case .success: return "ok"
            case .failure(let e): return "\(e)"
            }
        }, [
            "bridge not ready", "scan duration 0 outside 1...48", "scan duration 49 outside 1...48",
            "Bluetooth controller not ready", "Bluetooth controller refused the scan (0x000C)", "INVALID_PARAM",
            "ok", "a scan is already running",
        ])
        XCTAssertEqual(failure(results[4]), .bluetoothError(detail: 0x0C))
        XCTAssertEqual(failure(results[5]), .command(.failed(status: .invalidParam, detail: 0)))
    }

    /// While a scan is being started or running, auto-connect issues no RFCOMM_CONNECT; afterwards it resumes
    /// at once without a counted failure.
    func testAutoConnectIsPausedDuringTheScanAndResumesAfterwards() {
        let m = ManualLink(config: autoConfig())
        m.handshake(idle: 0)
        m.engine.startInquiry(now: m.now)   // before auto-connect's initial delay (0.5 s) elapsed
        XCTAssertEqual(m.engine.autoConnectStatus, .pausedForInquiry)
        m.receive(response(m.lastID(.inquiryStart), .busy))
        m.advance(by: 1)
        XCTAssertEqual(m.engine.autoConnectStatus, .pausedForInquiry, "also while retrying after BUSY")
        m.receive(response(m.lastID(.inquiryStart)), resultMessage(iphone))
        m.advance(by: 10)
        XCTAssertTrue(m.written(.rfcommConnect).isEmpty)
        XCTAssertEqual(m.engine.autoConnectStatus, .pausedForInquiry)
        XCTAssertNil(m.engine.failureHint)
        m.receive(completeMessage(.timeElapsed, reported: 1))
        XCTAssertEqual(m.written(.rfcommConnect).count, 1, "resumed immediately")
        XCTAssertEqual(m.engine.autoConnectStatus, .connecting(Fixed.phone))
        // No failure was counted: a failed attempt now backs off by the first retry delay (3 s), not 6 s.
        m.receive(response(m.lastID(.rfcommConnect)),
                  .event(.rfcommConnectFailed(RfcommConnectFailedEvent(address: Fixed.phone, error: .btError, btStatus: 0x04,
                                                                       stage: .rfcommSetup))))
        XCTAssertEqual(m.engine.autoConnectStatus, .waitingToRetry(until: m.now + 3, failures: 1))
    }

    func testRefusedWhileAnRfcommSessionIsOpen() {
        let m = ManualLink()
        m.handshake(idle: 0, ready: ManualLink.status(sessionID: 3))
        let session = try! XCTUnwrap(m.engine.currentSession)
        m.clear()
        var start: Result<Void, BridgeInquiryError>?
        m.engine.startInquiry(now: m.now) { start = $0 }
        XCTAssertEqual(failure(start), .rfcommActive(.open(session)))
        XCTAssertTrue(m.written.isEmpty, "the session is not dropped")
        XCTAssertEqual(m.engine.currentSession, session)
        XCTAssertFalse(m.engine.inquiryActive)
    }

    func testRefusedWhileConnecting() {
        let m = ManualLink(config: autoConfig(initialDelay: 0))
        m.handshake(idle: 0)
        XCTAssertEqual(m.written(.rfcommConnect).count, 1)
        var results: [Result<Void, BridgeInquiryError>] = []
        // RFCOMM_CONNECT not answered yet: the engine's refusal rule, also exposed for the UI.
        XCTAssertEqual(m.engine.rfcommState, .idle)
        XCTAssertEqual(m.engine.inquiryBlockedByRFCOMM, .connecting(Fixed.phone))
        m.engine.startInquiry(now: m.now) { results.append($0) }
        m.receive(response(m.lastID(.rfcommConnect)))
        XCTAssertEqual(m.engine.inquiryBlockedByRFCOMM, .connecting(Fixed.phone))
        XCTAssertEqual(m.engine.rfcommState, .connecting(Fixed.phone))
        m.engine.startInquiry(now: m.now) { results.append($0) }
        XCTAssertEqual(results.map(failure), [.rfcommActive(.connecting(Fixed.phone)), .rfcommActive(.connecting(Fixed.phone))])
        XCTAssertTrue(m.written(.inquiryStart).isEmpty)
        XCTAssertTrue(m.written(.rfcommDisconnect).isEmpty)
    }

    /// An explicit "disconnect phone & scan": probe support, close the session, then scan; auto-connect reopens
    /// the session after the scan.
    func testDisconnectingRFCOMMForAScan() {
        let m = ManualLink(config: autoConfig())
        m.handshake(idle: 0, ready: ManualLink.status(sessionID: 3))
        m.clear()
        var start: Result<Void, BridgeInquiryError>?
        m.engine.startInquiry(disconnectingRFCOMM: true, now: m.now) { start = $0 }
        XCTAssertEqual(m.written.map(\.type), [.inquiryCancel], "support unknown: probe first")
        m.receive(response(m.lastID(.inquiryCancel), .notConnected))
        XCTAssertEqual(m.engine.inquirySupported, true)
        XCTAssertEqual(m.written.map(\.type), [.inquiryCancel, .rfcommDisconnect])
        XCTAssertEqual(m.written(.rfcommDisconnect).last?.payload.hex, "0000")
        m.receive(response(m.lastID(.rfcommDisconnect)))
        XCTAssertTrue(m.written(.inquiryStart).isEmpty, "waits for RFCOMM_CLOSED")
        m.receive(.event(.rfcommClosed(RfcommClosedEvent(sessionID: 3, reason: .hostRequest))))
        XCTAssertEqual(m.written(.inquiryStart).count, 1)
        XCTAssertEqual(m.closedSessionReasons, [.bridge(.hostRequest, hciReason: 0)])
        m.receive(response(m.lastID(.inquiryStart)))
        guard case .success? = start else { return XCTFail("\(String(describing: start))") }
        m.advance(by: 5)
        XCTAssertTrue(m.written(.rfcommConnect).isEmpty)
        m.receive(completeMessage(.timeElapsed))
        XCTAssertEqual(m.written(.rfcommConnect).count, 1, "auto-connect reopens the session")

        // Support already known: no probe the next time.
        m.receive(response(m.lastID(.rfcommConnect)),
                  .event(.rfcommOpened(RfcommOpenedEvent(sessionID: 4, address: Fixed.phone, channel: 1,
                                                         direction: .outgoing, mtu: 990))))
        m.clear()
        m.engine.startInquiry(disconnectingRFCOMM: true, now: m.now)
        XCTAssertEqual(m.written.map(\.type), [.rfcommDisconnect])
    }

    func testDisconnectingRFCOMMDoesNothingOnFirmwareWithoutScanSupport() {
        let m = ManualLink()
        m.handshake(idle: 0, ready: ManualLink.status(sessionID: 3))
        m.clear()
        var start: Result<Void, BridgeInquiryError>?
        m.engine.startInquiry(disconnectingRFCOMM: true, now: m.now) { start = $0 }
        m.receive(response(m.lastID(.inquiryCancel), .unsupported))
        XCTAssertEqual(failure(start), .unsupported)
        XCTAssertEqual(m.written.map(\.type), [.inquiryCancel])
        XCTAssertEqual(m.engine.currentSession?.sessionID, 3, "the phone's session is untouched")
        XCTAssertEqual(m.engine.inquirySupported, false)
    }

    /// The outgoing connect cancelled for the scan (RFCOMM_CONNECT_FAILED(CANCELLED)) is not a failed attempt.
    func testOutgoingConnectCancelledForAScanIsNotAFailure() {
        let m = ManualLink(config: autoConfig(initialDelay: 0))
        m.handshake(idle: 0)
        let connectID = m.lastID(.rfcommConnect)
        var start: Result<Void, BridgeInquiryError>?
        m.engine.startInquiry(disconnectingRFCOMM: true, now: m.now) { start = $0 }
        m.receive(response(connectID), response(m.lastID(.inquiryCancel), .notConnected))
        XCTAssertEqual(m.engine.rfcommState, .connecting(Fixed.phone))
        m.receive(response(m.lastID(.rfcommDisconnect)),
                  .event(.rfcommConnectFailed(RfcommConnectFailedEvent(address: Fixed.phone, error: .cancelled, btStatus: 0,
                                                                       stage: .sdpQuery))))
        XCTAssertEqual(m.written(.inquiryStart).count, 1)
        m.receive(response(m.lastID(.inquiryStart)), completeMessage(.timeElapsed))
        guard case .success? = start else { return XCTFail("\(String(describing: start))") }
        XCTAssertEqual(m.written(.rfcommConnect).count, 2, "retried at once after the scan")
        XCTAssertEqual(m.engine.autoConnectStatus, .connecting(Fixed.phone))
    }

    func testReleasingRFCOMMGivesUpAfterTheTimeout() {
        var config = Harness.defaultConfig()
        config.inquiryRFCOMMReleaseTimeout = 2
        let m = ManualLink(config: config)
        m.handshake(idle: 0, ready: ManualLink.status(sessionID: 3))
        var start: Result<Void, BridgeInquiryError>?
        m.engine.startInquiry(disconnectingRFCOMM: true, now: m.now) { start = $0 }
        m.receive(response(m.lastID(.inquiryCancel), .notConnected))
        m.receive(response(m.lastID(.rfcommDisconnect)))   // but no RFCOMM_CLOSED
        m.advance(by: 2)
        guard case .failure(.rfcommActive(.open))? = start else { return XCTFail("\(String(describing: start))") }
        XCTAssertFalse(m.engine.inquiryActive)
        XCTAssertTrue(m.written(.inquiryStart).isEmpty)
    }

    /// The support probe got no valid status (timeout / malformed RESPONSE): support is still unknown, so the start
    /// fails with the command error and the phone's session is not closed.
    func testProbeWithoutAValidAnswerLeavesRFCOMMAlone() {
        let m = ManualLink()
        m.handshake(idle: 0, ready: ManualLink.status(sessionID: 3))
        m.clear()
        var start: Result<Void, BridgeInquiryError>?
        m.engine.startInquiry(disconnectingRFCOMM: true, now: m.now) { start = $0 }
        XCTAssertEqual(m.written.map(\.type), [.inquiryCancel])
        m.advance(by: m.engine.configuration.commandTimeout)
        XCTAssertEqual(failure(start), .command(.timeout))
        XCTAssertEqual(m.written.map(\.type), [.inquiryCancel], "no RFCOMM_DISCONNECT")
        XCTAssertEqual(m.engine.currentSession?.sessionID, 3)
        XCTAssertNil(m.engine.inquirySupported)
        XCTAssertFalse(m.engine.inquiryActive)

        // Malformed RESPONSE (too short).
        m.clear()
        start = nil
        m.engine.startInquiry(disconnectingRFCOMM: true, now: m.now) { start = $0 }
        XCTAssertEqual(m.written.map(\.type), [.inquiryCancel], "support still unknown: probed again")
        var raw = Data()
        BridgeFrame(type: .response, id: m.lastID(.inquiryCancel)!, payload: Data([0x00])).append(to: &raw)
        m.receiveRaw([UInt8](raw))
        guard case .failure(.command(.malformedResponse))? = start else { return XCTFail("\(String(describing: start))") }
        XCTAssertEqual(m.written.map(\.type), [.inquiryCancel])
        XCTAssertEqual(m.engine.currentSession?.sessionID, 3)
        XCTAssertNil(m.engine.inquirySupported)
        XCTAssertNil(m.linkClosed)
    }

    /// The BUSY window counts from the first INQUIRY_START sent, not from `startInquiry`: probe and release time
    /// do not eat into it.
    func testBusyWindowStartsAtTheFirstInquiryStartSent() {
        var config = Harness.defaultConfig()
        config.inquiryBusyRetryWindow = 3
        let m = ManualLink(config: config)
        m.handshake(idle: 0, ready: ManualLink.status(sessionID: 3))
        var start: Result<Void, BridgeInquiryError>?
        m.engine.startInquiry(disconnectingRFCOMM: true, now: m.now) { start = $0 }
        m.advance(by: 2)
        m.receive(response(m.lastID(.inquiryCancel), .notConnected))
        m.advance(by: 2)
        m.receive(response(m.lastID(.rfcommDisconnect)))
        m.advance(by: 2)   // 6 s (> the 3 s window) before the first INQUIRY_START
        m.receive(.event(.rfcommClosed(RfcommClosedEvent(sessionID: 3, reason: .hostRequest))))
        XCTAssertEqual(m.written(.inquiryStart).count, 1)
        for _ in 0..<10 where start == nil {
            m.receive(response(m.lastID(.inquiryStart), .busy))
            m.advance(by: 1)
        }
        XCTAssertEqual(failure(start), .busy)
        XCTAssertEqual(m.written(.inquiryStart).count, 4, "t0 … t0 + 3, as without the release")
    }

    /// BUSY after RFCOMM_CLOSED on the disconnect path (the Bridge still cleaning up): retried, no further
    /// RFCOMM_DISCONNECT.
    func testBusyAfterRFCOMMClosedOnTheDisconnectPathIsRetried() {
        var bridge = FakeBridge.Config()
        bridge.inquiryBusyCount = 2
        bridge.scanDevices = [iphone]
        let h = Harness(bridge: bridge)
        h.connect()
        h.bridge.phoneConnectIn()
        h.pump()
        XCTAssertEqual(h.engine.currentSession?.sessionID, 1)
        var start: Result<Void, BridgeInquiryError>?
        h.engine.startInquiry(disconnectingRFCOMM: true, now: h.now) { start = $0 }
        h.pump()
        XCTAssertNil(start)
        XCTAssertNil(h.engine.currentSession)
        XCTAssertEqual(h.sentFrames(ofType: .inquiryStart).count, 1)
        h.advance(by: 2)
        guard case .success? = start else { return XCTFail("\(String(describing: start))") }
        XCTAssertEqual(h.sentFrames(ofType: .inquiryStart).count, 3)
        XCTAssertEqual(h.sentFrames(ofType: .rfcommDisconnect).count, 1)
        XCTAssertEqual(h.engine.inquiryResults, [iphone])
    }

    /// The phone reconnects inbound after RFCOMM_CLOSED, before INQUIRY_START is processed (→ BUSY): the new
    /// session is closed as well.
    func testPhoneReconnectingWhileReleasingIsDisconnectedAgain() {
        var bridge = FakeBridge.Config()
        bridge.phoneReconnectsBeforeInquiryStart = 2
        let h = Harness(bridge: bridge)
        h.connect()
        h.bridge.phoneConnectIn()
        h.pump()
        var start: Result<Void, BridgeInquiryError>?
        h.engine.startInquiry(disconnectingRFCOMM: true, now: h.now) { start = $0 }
        h.pump()
        XCTAssertNil(start)
        XCTAssertEqual(h.engine.currentSession?.sessionID, 2, "the phone is back")
        h.advance(by: 2)
        guard case .success? = start else { return XCTFail("\(String(describing: start))") }
        XCTAssertEqual(h.sentFrames(ofType: .rfcommDisconnect).map(\.payload.hex), ["0000", "0002", "0003"])
        XCTAssertNil(h.engine.currentSession)
        XCTAssertTrue(h.engine.inquiryRunning)
    }

    func testPhoneKeepsReconnectingGivesUpAfterThreeMoreDisconnects() {
        var bridge = FakeBridge.Config()
        bridge.phoneReconnectsBeforeInquiryStart = 10
        let h = Harness(bridge: bridge)
        h.connect()
        h.bridge.phoneConnectIn()
        h.pump()
        var start: Result<Void, BridgeInquiryError>?
        h.engine.startInquiry(disconnectingRFCOMM: true, now: h.now) { start = $0 }
        h.pump()
        h.advance(by: 6)
        XCTAssertEqual(failure(start), .rfcommKeptReopening(reopened: 4))
        XCTAssertEqual(h.sentFrames(ofType: .rfcommDisconnect).map(\.payload.hex), ["0000", "0002", "0003", "0004"])
        XCTAssertEqual(h.engine.currentSession?.sessionID, 5, "the last one is left alone")
        XCTAssertFalse(h.engine.inquiryActive)
        XCTAssertTrue(failure(start)!.description.contains("reconnected over RFCOMM 4 times"))
    }

    func testCancelDuringTheProbeLeavesRFCOMMAlone() {
        let m = ManualLink()
        m.handshake(idle: 0, ready: ManualLink.status(sessionID: 3))
        m.clear()
        var start: Result<Void, BridgeInquiryError>?
        m.engine.startInquiry(disconnectingRFCOMM: true, now: m.now) { start = $0 }
        XCTAssertEqual(m.written.map(\.type), [.inquiryCancel])
        var cancel: Result<BridgeInquiryCancelResult, BridgeInquiryError>?
        m.engine.cancelInquiry(now: m.now) { cancel = $0 }
        XCTAssertEqual(failure(start), .cancelled)
        XCTAssertEqual(cancel, .success(.notRunning))
        m.receive(response(m.lastID(.inquiryCancel), .notConnected))
        m.advance(by: 5)
        XCTAssertEqual(m.written.map(\.type), [.inquiryCancel], "no RFCOMM_DISCONNECT, no INQUIRY_START")
        XCTAssertEqual(m.engine.currentSession?.sessionID, 3)
        XCTAssertEqual(m.engine.inquirySupported, true)
        XCTAssertFalse(m.engine.inquiryActive)
    }

    func testCancelWhileReleasingRFCOMM() {
        let m = ManualLink(config: autoConfig())
        m.handshake(idle: 0, ready: ManualLink.status(sessionID: 3))
        m.clear()
        var start: Result<Void, BridgeInquiryError>?
        m.engine.startInquiry(disconnectingRFCOMM: true, now: m.now) { start = $0 }
        m.receive(response(m.lastID(.inquiryCancel), .notConnected))
        XCTAssertEqual(m.written.map(\.type), [.inquiryCancel, .rfcommDisconnect])
        var cancel: Result<BridgeInquiryCancelResult, BridgeInquiryError>?
        m.engine.cancelInquiry(now: m.now) { cancel = $0 }
        XCTAssertEqual(failure(start), .cancelled)
        XCTAssertEqual(cancel, .success(.notRunning))
        XCTAssertEqual(m.written.map(\.type), [.inquiryCancel, .rfcommDisconnect], "nothing to cancel at the Bridge")
        m.receive(response(m.lastID(.rfcommDisconnect)),
                  .event(.rfcommClosed(RfcommClosedEvent(sessionID: 3, reason: .hostRequest))))
        XCTAssertFalse(m.engine.inquiryActive)
        m.advance(by: 20)
        XCTAssertTrue(m.written(.inquiryStart).isEmpty)
        XCTAssertFalse(m.written(.rfcommConnect).isEmpty, "auto-connect is no longer paused and reopens the session")
    }

    /// The scan start is cancelled while the engine is still cancelling the outgoing connect for it: the
    /// RFCOMM_CONNECT_FAILED(CANCELLED) that follows is still not a failed attempt.
    func testConnectCancelledForAScanIsNotAFailureAfterTheStartWasCancelled() {
        let m = ManualLink(config: autoConfig(initialDelay: 0))
        m.handshake(idle: 0)
        m.receive(response(m.lastID(.rfcommConnect)))
        XCTAssertEqual(m.engine.rfcommState, .connecting(Fixed.phone))
        var start: Result<Void, BridgeInquiryError>?
        m.engine.startInquiry(disconnectingRFCOMM: true, now: m.now) { start = $0 }
        m.receive(response(m.lastID(.inquiryCancel), .notConnected))
        XCTAssertEqual(m.written(.rfcommDisconnect).count, 1)
        m.engine.cancelInquiry(now: m.now)
        XCTAssertEqual(failure(start), .cancelled)
        m.receive(response(m.lastID(.rfcommDisconnect)),
                  .event(.rfcommConnectFailed(RfcommConnectFailedEvent(address: Fixed.phone, error: .cancelled, btStatus: 0,
                                                                       stage: .sdpQuery))))
        // A counted failure would wait 3 s before the next attempt.
        XCTAssertEqual(m.written(.rfcommConnect).count, 2, "retried at once")
        XCTAssertEqual(m.engine.autoConnectStatus, .connecting(Fixed.phone))
        // The flag is spent: a later CANCELLED (not ours) counts again.
        m.receive(response(m.lastID(.rfcommConnect)),
                  .event(.rfcommConnectFailed(RfcommConnectFailedEvent(address: Fixed.phone, error: .cancelled, btStatus: 0,
                                                                       stage: .sdpQuery))))
        XCTAssertEqual(m.engine.autoConnectStatus, .waitingToRetry(until: m.now + 3, failures: 1))
    }

    /// FakeBridge answers BUSY to INQUIRY_START while an outgoing connect is in progress (§5.11), e.g. after the
    /// engine's own connect guard gave up on a connect the Bridge still runs.
    func testBusyWhileTheBridgeStillHasAnOutgoingConnect() {
        var bridge = FakeBridge.Config()
        bridge.connectStaysPending = true
        var config = autoConfig(initialDelay: 0)
        config.connectingGuardTimeout = 5
        let h = Harness(config: config, bridge: bridge)
        h.connect()
        XCTAssertEqual(h.sentFrames(ofType: .rfcommConnect).count, 1)
        XCTAssertEqual(h.engine.rfcommState, .connecting(Fixed.phone))
        XCTAssertEqual(h.engine.inquiryBlockedByRFCOMM, .connecting(Fixed.phone))
        h.advance(by: 5)
        XCTAssertEqual(h.engine.rfcommState, .idle, "engine guard expired")
        XCTAssertNotNil(h.bridge.outgoingConnect)
        var start: Result<Void, BridgeInquiryError>?
        h.engine.startInquiry(now: h.now) { start = $0 }
        h.pump()
        XCTAssertNil(start, "BUSY: retried")
        h.advance(by: 1)
        XCTAssertEqual(h.sentFrames(ofType: .inquiryStart).count, 2)
        XCTAssertNil(start)
        h.bridge.finishPendingConnect(error: .btError)
        h.pump()
        h.advance(by: 1)
        guard case .success? = start else { return XCTFail("\(String(describing: start))") }
        XCTAssertEqual(h.sentFrames(ofType: .inquiryStart).count, 3)
    }

    /// Disconnect & scan against the fake bridge with an outgoing connect in progress: RFCOMM_DISCONNECT(0) cancels
    /// it (not counted as a failure), then the scan starts.
    func testDisconnectingAnOutgoingConnectThroughFakeBridge() {
        var bridge = FakeBridge.Config()
        bridge.connectStaysPending = true
        let h = Harness(config: autoConfig(initialDelay: 0), bridge: bridge)
        h.connect()
        XCTAssertEqual(h.engine.rfcommState, .connecting(Fixed.phone))
        var plain: Result<Void, BridgeInquiryError>?
        h.engine.startInquiry(now: h.now) { plain = $0 }
        XCTAssertEqual(failure(plain), .rfcommActive(.connecting(Fixed.phone)))
        var start: Result<Void, BridgeInquiryError>?
        h.engine.startInquiry(disconnectingRFCOMM: true, now: h.now) { start = $0 }
        h.pump()
        guard case .success? = start else { return XCTFail("\(String(describing: start))") }
        XCTAssertTrue(h.events.contains { if case .rfcommConnectFailed(let e) = $0 { return e.error == .cancelled }; return false })
        h.bridge.completeInquiry()
        h.pump()
        XCTAssertEqual(h.sentFrames(ofType: .rfcommConnect).count, 2, "retried at once after the scan: no failure counted")
    }

    func testResetOnBridgeReady() {
        let m = ManualLink()
        m.handshake(idle: 0)
        m.engine.startInquiry(now: m.now)
        m.receive(response(m.lastID(.inquiryStart)), resultMessage(iphone))
        m.receive(.event(.bridgeReady(ManualLink.status())))
        XCTAssertEqual(m.inquiryEnds, [.aborted(.resynchronized)])
        XCTAssertFalse(m.engine.inquiryActive)
        // A start waiting to retry after BUSY fails.
        var start: Result<Void, BridgeInquiryError>?
        m.engine.startInquiry(now: m.now) { start = $0 }
        m.receive(response(m.lastID(.inquiryStart), .busy))
        m.receive(.event(.bridgeReady(ManualLink.status())))
        XCTAssertEqual(failure(start), .resynchronized)
        XCTAssertFalse(m.engine.inquiryActive)
        m.advance(by: 3)
        XCTAssertEqual(m.written(.inquiryStart).count, 2, "no retry")
        XCTAssertEqual(m.engine.inquirySupported, true, "same connection: still known")
    }

    func testResetOnLinkLoss() {
        let m = ManualLink()
        m.handshake(idle: 0)
        m.engine.startInquiry(now: m.now)
        m.receive(response(m.lastID(.inquiryStart)))
        var cancel: Result<BridgeInquiryCancelResult, BridgeInquiryError>?
        m.engine.cancelInquiry(now: m.now) { cancel = $0 }
        m.engine.transportClosed(now: m.now, error: "reset")
        XCTAssertEqual(m.inquiryEnds, [.aborted(.linkClosed)])
        XCTAssertEqual(cancel, .failure(.command(.linkClosed)))
        XCTAssertFalse(m.engine.inquiryActive)

        // A start in flight fails with .linkClosed.
        m.handshake(idle: 0)
        var start: Result<Void, BridgeInquiryError>?
        m.engine.startInquiry(now: m.now) { start = $0 }
        m.engine.close(now: m.now)
        XCTAssertEqual(failure(start), .command(.linkClosed))
        XCTAssertFalse(m.engine.inquiryActive)
    }

    func testStrayCompleteIsToleratedAndAResultWithoutAKnownScanIsAdopted() {
        let m = ManualLink(config: autoConfig())
        m.handshake(idle: 0)
        m.receive(completeMessage(.timeElapsed))
        XCTAssertEqual(m.engine.counters.toleratedEvents, 1)
        XCTAssertTrue(m.inquiryEnds.isEmpty)
        // e.g. our INQUIRY_START timed out locally but the Bridge started the scan.
        m.receive(resultMessage(iphone))
        XCTAssertTrue(m.engine.inquiryRunning)
        XCTAssertEqual(m.inquiryResultEvents, [iphone])
        XCTAssertEqual(m.warnings.count, 1)
        m.advance(by: 1)
        XCTAssertTrue(m.written(.rfcommConnect).isEmpty, "the Bridge would answer BUSY")
        m.receive(completeMessage(.timeElapsed, reported: 1))
        XCTAssertEqual(m.inquiryEnds.count, 1)
        XCTAssertEqual(m.written(.rfcommConnect).count, 1)
    }

    func testMissingCompletionEndsTheScanLocally() {
        var config = autoConfig()
        config.inquiryCompletionGrace = 5
        let m = ManualLink(config: config)
        m.handshake(idle: 0)
        m.engine.startInquiry(durationUnits: 1, now: m.now)
        m.receive(response(m.lastID(.inquiryStart)))
        m.advance(by: 6.2)
        XCTAssertTrue(m.engine.inquiryRunning)
        m.advance(by: 0.1)
        XCTAssertEqual(m.inquiryEnds, [.aborted(.noCompletion)])
        XCTAssertEqual(m.written(.rfcommConnect).count, 1, "auto-connect no longer paused")
        // A late INQUIRY_COMPLETE is tolerated.
        m.receive(completeMessage(.timeElapsed))
        XCTAssertEqual(m.inquiryEnds.count, 1)
    }

    /// INQUIRY_CANCEL answered NOT_CONNECTED while no INQUIRY_COMPLETE arrived: the scan is over.
    func testNotConnectedCancelEndsAScanThatLostItsCompletion() {
        let m = ManualLink()
        m.handshake(idle: 0)
        m.engine.startInquiry(now: m.now)
        m.receive(response(m.lastID(.inquiryStart)))
        var cancel: Result<BridgeInquiryCancelResult, BridgeInquiryError>?
        m.engine.cancelInquiry(now: m.now) { cancel = $0 }
        m.receive(response(m.lastID(.inquiryCancel), .notConnected))
        XCTAssertEqual(cancel, .success(.notRunning))
        XCTAssertEqual(m.inquiryEnds, [.aborted(.notRunningOnBridge)])
        XCTAssertFalse(m.engine.inquiryActive)
    }

    func testResultsAreClearedWhenTheNextScanStarts() {
        var bridge = FakeBridge.Config()
        bridge.scanDevices = [iphone]
        let h = Harness(bridge: bridge)
        h.connect()
        h.engine.startInquiry(now: h.now)
        h.pump()
        h.bridge.completeInquiry()
        h.pump()
        XCTAssertEqual(h.engine.inquiryResults, [iphone])
        h.bridge.config.scanDevices = [headset]
        h.engine.startInquiry(now: h.now)
        h.pump()
        XCTAssertEqual(h.engine.inquiryResults, [headset])
    }
}

private extension ManualLink {
    var closedSessionReasons: [RfcommSessionEndReason] {
        events.compactMap { if case .sessionClosed(_, let r) = $0 { return r } else { return nil } }
    }
}
