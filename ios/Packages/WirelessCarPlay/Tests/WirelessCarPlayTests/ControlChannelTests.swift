// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import TDSCarKitCore
@testable import WirelessCarPlay

final class ControlMessageFramerTests: XCTestCase {
    /// Port of PlayPort `Iap2ProtocolTest.framerAcceptsFragmentedAndConcatenatedFrames`.
    func testFragmentedAndConcatenatedFrames() {
        let first = IAP2ControlFrame(messageID: 0x4300, body: Data([0, 4, 0, 0]))
        let second = IAP2ControlFrame(messageID: 0x4301, body: Data([0, 5, 0, 0, 1]))
        let bytes = first.encoded + second.encoded
        var framer = IAP2ControlMessageFramer()
        XCTAssertTrue(framer.append(bytes.prefix(3)).isEmpty)
        XCTAssertEqual(framer.append(bytes.dropFirst(3)), [first, second])
    }

    func testResyncOnGarbageAndShortLength() {
        let frame = IAP2ControlFrame(messageID: 0x1d00, body: Data())
        var framer = IAP2ControlMessageFramer()
        // Garbage, then a bogus "40 40" with length 3 (< 6), then a real frame.
        XCTAssertEqual(framer.append(Data([0x01, 0x40, 0x02, 0x40, 0x40, 0x00, 0x03, 0x99, 0x99]) + frame.encoded), [frame])
        XCTAssertGreaterThan(framer.discardedBytes, 0)
    }

    func testByteByByteReassembly() {
        let frame = IAP2ControlFrame(messageID: 0xaa02, body: Data([0, 6, 0, 0, 1, 2]))
        var framer = IAP2ControlMessageFramer()
        var output: [IAP2ControlFrame] = []
        for byte in frame.encoded { output += framer.append(Data([byte])) }
        XCTAssertEqual(output, [frame])
    }

    func testSplitForLink() {
        let frame = IAP2ControlFrame(messageID: 0x1d01, body: Data(repeating: 0xab, count: 19)).encoded
        XCTAssertEqual(frame.count, 25)
        let chunks = IAP2ControlMessageFramer.split(frame, chunkLength: 10)
        XCTAssertEqual(chunks.map(\.count), [10, 10, 5])
        XCTAssertEqual(chunks.reduce(Data(), +), frame)
        XCTAssertEqual(IAP2ControlMessageFramer.split(frame, chunkLength: 65525), [frame])
    }

    func testFrameMatchesTdsMessageEncoding() throws {
        let message = IAP2Message(id: 0x5703, parameters: [IAP2Param.string(1, "LIVI")])
        let frame = try IAP2ControlFrame(message)
        XCTAssertEqual(frame.encoded, try message.encoded())
        XCTAssertEqual(try frame.message(), message)
    }
}

final class IAP2ControlChannelTests: XCTestCase {
    private func establishedChannel(peerMaxLength: UInt16, maxOutstanding: UInt8 = 4) -> IAP2ControlChannel {
        let channel = IAP2ControlChannel()
        channel.start(now: 0)
        var peer = phoneSynchronization
        peer.maxPacketLength = peerMaxLength
        peer.maxOutstandingPackets = maxOutstanding
        channel.receive(Wire.detect + Wire.packet(0xc0, seq: 0x10, ack: 99, payload: peer.encoded()), now: 0)
        XCTAssertEqual(channel.state, .normal)
        _ = channel.takeOutput()
        _ = channel.takeEvents()
        return channel
    }

    func testSendFragmentsToPeerMaxLengthMinusTen() throws {
        let channel = establishedChannel(peerMaxLength: 40)
        let message = IAP2Message(id: 0xaa01, parameters: [IAP2Param.bytes(0, Data(repeating: 0x33, count: 90))])
        try channel.send(message, now: 0)
        let packets = Wire.packets(channel.takeOutput())
        XCTAssertEqual(packets.count, 4, "100-byte CSM in 30-byte fragments (window 4)")
        XCTAssertTrue(packets.allSatisfy { $0.payload.count <= 30 && $0.session == 10 })
        XCTAssertEqual(packets.map(\.payload).reduce(Data(), +), try message.encoded())
    }

    func testFragmentsOfDifferentMessagesNeverInterleave() throws {
        let channel = establishedChannel(peerMaxLength: 20, maxOutstanding: 2)
        let first = IAP2Message(id: 0x1111, parameters: [IAP2Param.bytes(0, Data(repeating: 1, count: 30))])
        let second = IAP2Message(id: 0x2222, parameters: [IAP2Param.bytes(0, Data(repeating: 2, count: 30))])
        try channel.send(first, now: 0)
        try channel.send(second, now: 0)
        var payloads: [Data] = []
        var ack: UInt8 = 99
        for _ in 0..<20 {
            let packets = Wire.packets(channel.takeOutput()).filter { !$0.payload.isEmpty }
            payloads += packets.map(\.payload)
            guard let last = packets.last else { break }
            ack = last.sequence
            channel.receive(Wire.packet(0x40, seq: 0x10, ack: ack), now: 0)
        }
        XCTAssertEqual(payloads.reduce(Data(), +), try first.encoded() + second.encoded())
        XCTAssertTrue(payloads.allSatisfy { $0.count <= 10 })
        XCTAssertEqual(channel.pendingOutboxBytes, 0)
    }

    func testReassemblyAcrossLinkPacketsSurfacesMessages() {
        let channel = establishedChannel(peerMaxLength: 4096)
        let frame = IAP2ControlFrame(messageID: 0x1d00, body: Data()).encoded
            + IAP2ControlFrame(messageID: 0xaa00, body: Data()).encoded
        channel.receive(Wire.data(seq: 0x11, ack: 99, Array(frame.prefix(4)))
                        + Wire.data(seq: 0x12, ack: 99, Array(frame.dropFirst(4))), now: 0)
        let messages = channel.takeEvents().compactMap { event -> UInt16? in
            if case .message(let frame) = event { return frame.messageID } else { return nil }
        }
        XCTAssertEqual(messages, [0x1d00, 0xaa00])
    }

    func testMessagesQueuedBeforeLinkUpAreSentAfterNegotiation() throws {
        let channel = IAP2ControlChannel()
        channel.start(now: 0)
        try channel.send(IAP2Message(id: 0x1d01), now: 0)
        XCTAssertEqual(channel.pendingOutboxBytes, 6)
        channel.receive(Wire.detect + Wire.packet(0xc0, seq: 0x10, ack: 99, payload: phoneSynchronization.encoded()), now: 0)
        let packets = Wire.packets(channel.takeOutput())
        XCTAssertEqual(packets.last?.payload, try IAP2Message(id: 0x1d01).encoded())
        XCTAssertEqual(channel.pendingOutboxBytes, 0)
    }

    func testOutboxIsBounded() throws {
        let channel = IAP2ControlChannel()
        channel.maximumPendingOutboxBytes = 100
        try channel.send(IAP2Message(id: 1, parameters: [IAP2Param.bytes(0, Data(count: 80))]), now: 0)
        XCTAssertThrowsError(try channel.send(IAP2Message(id: 2, parameters: [IAP2Param.bytes(0, Data(count: 20))]), now: 0))
    }

    func testOversizedFrameBodyThrowsInsteadOfTrapping() throws {
        let channel = establishedChannel(peerMaxLength: 4096, maxOutstanding: 32)
        XCTAssertThrowsError(try channel.send(frame: IAP2ControlFrame(messageID: 0x1234, body: Data(count: 65530)), now: 0)) { error in
            if case .limitExceeded? = error as? ProtocolError {} else { XCTFail("unexpected error \(error)") }
        }
        XCTAssertEqual(channel.pendingOutboxBytes, 0)
        XCTAssertEqual(channel.state, .normal)
        // The largest body that fits one CSM frame (65535 - 6) is accepted and fragmented.
        let largest = IAP2ControlFrame(messageID: 0x1234, body: Data(repeating: 0x5c, count: 65529))
        try channel.send(frame: largest, now: 0)
        let payloads = Wire.packets(channel.takeOutput()).map(\.payload)
        XCTAssertEqual(payloads.count, 17)
        XCTAssertEqual(payloads.reduce(Data(), +), largest.encoded)
    }
}
