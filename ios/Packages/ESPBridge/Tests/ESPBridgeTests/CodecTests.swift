// SPDX-License-Identifier: GPL-3.0-or-later
//
// Frame decoder (splits, coalescing, partial header / payload, oversize, bad magic, unknown types,
// bounded buffering) and message codec details (BD_ADDR, strings, UUID128, events, forward compatibility).
import Foundation
import XCTest
@testable import ESPBridge

final class FrameDecoderTests: XCTestCase {
    private func sampleStream() -> (bytes: [UInt8], frames: [BridgeFrame]) {
        let frames = [
            BridgeFrame(type: .pong, id: 1, payload: Data("abcd".utf8)),
            BridgeFrame(type: .data, id: 3, payload: Data((0..<4096).map { UInt8(truncatingIfNeeded: $0) })),
            BridgeFrame(type: .response, id: 0xFFFF, payload: hexData("00000000")),
            BridgeFrame(type: .data, id: 3, payload: Data()),
            BridgeFrame(type: BridgeMessageType(0x7E), id: 9, payload: Data([1, 2, 3])),   // unknown type
            BridgeFrame(type: .rfcommClosed, payload: hexData("00030000")),
        ]
        var bytes: [UInt8] = []
        for f in frames { bytes += f.encoded() }
        return (bytes, frames)
    }

    func testWholeStreamAtOnce() {
        let s = sampleStream()
        var d = BridgeFrameDecoder()
        let out = d.feed(Data(s.bytes))
        XCTAssertNil(out.error)
        XCTAssertEqual(out.frames, s.frames)
        XCTAssertEqual(d.bufferedByteCount, 0)
    }

    func testOneByteAtATime() {
        let s = sampleStream()
        var d = BridgeFrameDecoder()
        var got: [BridgeFrame] = []
        for b in s.bytes {
            let out = d.feed(Data([b]))
            XCTAssertNil(out.error)
            got += out.frames
            XCTAssertLessThanOrEqual(d.bufferedByteCount, BridgeProtocol.headerSize + BridgeProtocol.maxPayload)
        }
        XCTAssertEqual(got, s.frames)
    }

    func testEverySplitPointAndRandomChunks() {
        let s = sampleStream()
        for split in stride(from: 0, through: s.bytes.count, by: 97) {
            var d = BridgeFrameDecoder()
            let a = d.feed(Data(s.bytes[..<split])).frames
            let b = d.feed(Data(s.bytes[split...])).frames
            XCTAssertEqual(a + b, s.frames, "split at \(split)")
        }
        var rng = SplitMix64(seed: 42)
        for _ in 0..<50 {
            var d = BridgeFrameDecoder()
            var got: [BridgeFrame] = []
            var i = 0
            while i < s.bytes.count {
                let n = min(Int(rng.next() % 3000) + 1, s.bytes.count - i)
                got += d.feed(Data(s.bytes[i..<i + n])).frames
                i += n
            }
            XCTAssertEqual(got, s.frames)
        }
    }

    func testPartialHeaderAndPayloadWait() {
        var d = BridgeFrameDecoder()
        XCTAssertEqual(d.feed(hexData("4542 05")).frames, [])
        XCTAssertEqual(d.bufferedByteCount, 3)
        XCTAssertEqual(d.feed(hexData("00 0001 0004 6162")).frames, [])   // header complete, half payload
        XCTAssertEqual(d.bufferedByteCount, 10)
        let out = d.feed(hexData("6364 4542"))
        XCTAssertEqual(out.frames, [BridgeFrame(type: .ping, id: 1, payload: Data("abcd".utf8))])
        XCTAssertEqual(d.bufferedByteCount, 2)
        XCTAssertNil(out.error)
    }

    func testBadMagicIsDetectedOnTheFirstByteAndIsSticky() {
        var d = BridgeFrameDecoder()
        let out = d.feed(Data([0x41]))
        XCTAssertEqual(out.error, .badMagic(0x41, nil))
        XCTAssertEqual(out.error?.code, .badMagic)
        XCTAssertEqual(d.feed(hexData("4542050000010000")).error?.code, .badMagic)
        XCTAssertEqual(d.feed(hexData("4542050000010000")).frames, [])
        // No resynchronisation even when a valid header follows garbage.
        var d2 = BridgeFrameDecoder()
        let out2 = d2.feed(hexData("4542050000010000 00 4542050000010000"))
        XCTAssertEqual(out2.frames.count, 1)
        XCTAssertEqual(out2.error?.code, .badMagic)
        // Reset allows a new connection.
        d2.reset()
        XCTAssertEqual(d2.feed(hexData("4542050000010000")).frames.count, 1)
    }

    func testFrameTooLargeBeforeAnyPayload() {
        var d = BridgeFrameDecoder()
        XCTAssertEqual(d.feed(hexData("4542 50 00 0003 10")).error, nil)   // 7 bytes: length incomplete
        let out = d.feed(hexData("01"))
        XCTAssertEqual(out.error, .frameTooLarge(length: 4097))
        XCTAssertEqual(d.bufferedByteCount, 0)
        // Exactly MAX_PAYLOAD is fine.
        var ok = BridgeFrameDecoder()
        let big = BridgeFrame(type: .data, id: 1, payload: Data(count: 4096)).encoded()
        XCTAssertEqual(ok.feed(big).frames.count, 1)
    }

    func testFlagsAreIgnoredButPreserved() {
        var d = BridgeFrameDecoder()
        let out = d.feed(hexData("4542 05 7f 0001 0000"))
        XCTAssertEqual(out.frames.first?.flags, 0x7f)
        XCTAssertEqual(out.frames.first?.type, .ping)
        XCTAssertEqual(BridgeFrame(type: .ping, id: 1).encoded(), hexData("4542050000010000"))
    }

    func testDescriptionNeverContainsPayload() {
        let f = BridgeFrame(type: .auth, payload: Data(repeating: 0xAB, count: 32))
        XCTAssertEqual(f.description, "AUTH id=0 len=32")
        XCTAssertFalse(AuthMACBody(mac: [UInt8](repeating: 0xAB, count: 32)).description.contains("ab"))
    }
}

final class MessageCodecTests: XCTestCase {
    func testBDAddrEncoding() {
        let a = BDAddr(string: "aa:bb:cc:dd:ee:ff")!
        XCTAssertEqual(a.bytes, [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF])
        XCTAssertEqual(a.description, "AA:BB:CC:DD:EE:FF")
        XCTAssertEqual(BDAddr(string: "AA-BB-CC-DD-EE-FF"), a)
        XCTAssertEqual(BDAddr(string: "AABBCCDDEEFF"), a)
        XCTAssertNil(BDAddr(string: "AA:BB:CC:DD:EE"))
        XCTAssertNil(BDAddr(string: "AA:BB:CC:DD:EE:GG"))
        XCTAssertNil(BDAddr(bytes: [1, 2, 3]))
        XCTAssertTrue(BDAddr.zero.isZero)
        XCTAssertNil(BDAddr.zero.nonZero)
        XCTAssertEqual(a.nonZero, a)
    }

    func testUUID128Encoding() {
        XCTAssertEqual(BridgeProtocol.iAP2ServiceUUID.bridgeBytes.hex, "00000000decafadedecadeafdecacafe")
        XCTAssertEqual(UUID(bridgeBytes: hexBytes("00000000decafadedecadeafdecacafe")), BridgeProtocol.iAP2ServiceUUID)
        XCTAssertEqual(UUID.bluetoothBase(0x1101).bridgeBytes.hex, "0000110100001000800000805f9b34fb")
        var w = ByteWriter()
        w.uuid(UUID.bluetoothBase(0x1101))
        XCTAssertEqual(w.bytes.count, 16)
    }

    func testStringEncodingTruncatesOnUTF8Boundary() {
        var w = ByteWriter()
        w.string("py")
        XCTAssertEqual(w.bytes, [2, 0x70, 0x79])
        // HELLO.name ≤ 32 bytes; "é" is 2 bytes, so 17 of them must be cut to 16 (32 bytes), not 32.5.
        let hello = HelloMessage(minVersion: 1, maxVersion: 1, clientNonce: Fixed.clientNonce,
                                 name: String(repeating: "é", count: 17)).encodeBody()
        XCTAssertEqual(hello[24], 32)
        XCTAssertEqual(try HelloMessage(body: hello).name, String(repeating: "é", count: 16))
        // Invalid UTF-8 decodes leniently.
        var r = ByteReader([2, 0xFF, 0x41], type: .helloAck)
        XCTAssertEqual(try r.string(), "\u{FFFD}A")
        // ERROR messages are ASCII ≤ 64.
        let e = BridgeErrorMessage(code: .internal, message: String(repeating: "x", count: 100) + "ü").encodeBody()
        XCTAssertEqual(e[4], 64)
    }

    func testHelloRejectsBadMagic() {
        var body = HelloMessage(minVersion: 1, maxVersion: 1, clientNonce: Fixed.clientNonce, name: "").encodeBody()
        body[0] = 0x58
        XCTAssertThrowsError(try HelloMessage(body: body)) { error in
            XCTAssertEqual(error as? BridgeDecodeError, .invalidField(.hello, "bad HELLO magic"))
        }
    }

    func testEveryEventRoundTrips() throws {
        let events: [BridgeEvent] = [
            .bridgeReady(BridgeStatusBody(btState: .working, flags: [.connectable, .aclConnected],
                                          localAddress: Fixed.bridgeAddr, bondCount: 1, aclPeer: Fixed.phone,
                                          wifiRSSI: -61, name: "Bridge")),
            .btState(BTStateEvent(btState: .initializing, flags: [.discoverable, .hostConfirms], localAddress: .zero,
                                  pairingRemainingSeconds: 9)),
            .aclConnected(ACLConnectedEvent(address: Fixed.phone, direction: .outgoing)),
            .aclDisconnected(ACLDisconnectedEvent(address: Fixed.phone, hciReason: 0x13)),
            .pairingConfirmRequest(PairingConfirmRequestEvent(address: Fixed.phone, numericValue: 999_999, flags: 0)),
            .pairingComplete(PairingCompleteEvent(address: Fixed.phone, status: 0x05, bonded: false)),
            .rfcommOpened(RfcommOpenedEvent(sessionID: 0xFFFF, address: Fixed.phone, channel: 30, direction: .incoming, mtu: 127)),
            .rfcommClosed(RfcommClosedEvent(sessionID: 1, reason: .txStall)),
            .rfcommConnectFailed(RfcommConnectFailedEvent(address: Fixed.phone, error: .cancelled, btStatus: 0, stage: .sdpQuery)),
            .inquiryResult(InquiryResultEvent(address: Fixed.phone, classOfDevice: 0x7A020C, rssi: -71, name: "iPhone")),
            .inquiryResult(InquiryResultEvent(address: Fixed.phone, classOfDevice: 0, rssi: 0x7F, name: "")),
            .inquiryComplete(InquiryCompleteEvent(reason: .error, btStatus: 0x0C, reported: 4, dropped: 1)),
        ]
        for e in events {
            let frame = BridgeMessage.event(e).frame()
            XCTAssertEqual(frame.id, 0)
            XCTAssertEqual(try BridgeMessage(frame: frame), .event(e), "\(e.type.name)")
            // Forward compatibility: appended bytes are ignored.
            var longer = frame
            longer.payload.append(contentsOf: [0xAA, 0xBB])
            XCTAssertEqual(try BridgeMessage(frame: longer), .event(e), "\(e.type.name) + trailing")
            // One byte short of the minimum fails (strings excluded: BRIDGE_READY's name is length-prefixed).
            var shorter = frame
            shorter.payload = frame.payload.prefix(e.type == .bridgeReady ? 63 : frame.payload.count - 1)
            XCTAssertThrowsError(try BridgeMessage(frame: shorter), "\(e.type.name) short")
        }
    }

    func testUnknownEnumValuesSurvive() throws {
        let closed = try RfcommClosedEvent(body: [0, 1, 9, 0])
        XCTAssertEqual(closed.reason, .unknown(9))
        XCTAssertEqual(closed.encodeBody(), [0, 1, 9, 0])
        XCTAssertEqual(BTControllerState(rawValue: 7), .unknown(7))
        XCTAssertEqual(BridgeLinkDirection(rawValue: 5).rawValue, 5)
        XCTAssertEqual(BridgeErrorCode(0x0200).name, "ERROR_0x0200")
        XCTAssertEqual(BridgeMessageType(0x7E).name, "TYPE_0x7E")
        XCTAssertEqual(try BridgeMessage(frame: BridgeFrame(type: BridgeMessageType(0x7E))), .unknown(BridgeFrame(type: BridgeMessageType(0x7E))))
    }

    func testErrorCodesClassification() {
        for code in BridgeErrorCode.allKnown {
            XCTAssertEqual(code.isFatal, code.rawValue >= 0x0100, code.name)
        }
        XCTAssertFalse(BridgeErrorCode.authFailed.isRetryable)
        XCTAssertFalse(BridgeErrorCode.unsupportedVersion.isRetryable)
        XCTAssertFalse(BridgeErrorCode.sessionReplaced.isRetryable, "§4.4: never reconnect automatically")
        for code in [BridgeErrorCode.badMagic, .frameTooLarge, .handshakeTimeout, .unexpectedMessage,
                     .idleTimeout, .slowConsumer, .shuttingDown] {
            XCTAssertTrue(code.isRetryable, code.name)
        }
        XCTAssertEqual(BridgeErrorMessage(code: .unsupportedVersion, detail: 0x0102).versionRange, 1...2)
        XCTAssertNil(BridgeErrorMessage(code: .authFailed, detail: 0x0102).versionRange)
    }

    func testLenientErrorDecoding() {
        XCTAssertEqual(BridgeErrorMessage.lenient(body: [0x01, 0x03]).code, .authFailed)
        XCTAssertEqual(BridgeErrorMessage.lenient(body: []).code, BridgeErrorCode(0))
        XCTAssertEqual(BridgeErrorMessage.lenient(body: hexBytes("0103000003626164")).message, "bad")
    }

    func testCommandValidationOnDecode() {
        // mode other than 0/1 is not decodable (the Bridge would answer INVALID_PARAM).
        var body = BridgeCommand.rfcommConnect(address: Fixed.phone, mode: .channel(3)).encodeBody()
        body[6] = 2
        XCTAssertThrowsError(try BridgeCommand(type: .rfcommConnect, body: body))
        XCTAssertThrowsError(try BridgeCommand(type: .response, body: []))
        XCTAssertEqual(BridgeCommand.rfcommConnect(address: Fixed.phone, mode: .channel(5)).encodeBody().hex,
                       "aabbccddeeff000500000000000000000000000000000000")
    }

    func testTypeRanges() {
        XCTAssertTrue(BridgeMessageType.getStatus.isCommand)
        XCTAssertTrue(BridgeMessageType.clearBonds.isCommand)
        XCTAssertFalse(BridgeMessageType.response.isCommand)
        XCTAssertTrue(BridgeMessageType.bridgeReady.isEvent)
        XCTAssertTrue(BridgeMessageType.rfcommConnectFailed.isEvent)
        XCTAssertFalse(BridgeMessageType.data.isEvent)
        XCTAssertTrue(BridgeMessageType.inquiryStart.isCommand)
        XCTAssertTrue(BridgeMessageType.inquiryCancel.isCommand)
        XCTAssertFalse(BridgeMessageType(0x2C).isCommand)
        XCTAssertTrue(BridgeMessageType.inquiryResult.isEvent)
        XCTAssertTrue(BridgeMessageType.inquiryComplete.isEvent)
        XCTAssertFalse(BridgeMessageType(0x4B).isEvent)
        XCTAssertEqual([BridgeMessageType.inquiryStart, .inquiryCancel, .inquiryResult, .inquiryComplete].map(\.name),
                       ["INQUIRY_START", "INQUIRY_CANCEL", "INQUIRY_RESULT", "INQUIRY_COMPLETE"])
        // 32 + PAIR_REQUEST / PAIR_RESPONSE (§4.5 addition).
        XCTAssertEqual(BridgeMessageType.allKnown.count, 34)
    }
}

/// Small deterministic PRNG for the split tests (no dependency on the system generator).
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
