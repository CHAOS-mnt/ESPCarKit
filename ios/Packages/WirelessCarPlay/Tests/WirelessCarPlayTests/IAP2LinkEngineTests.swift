// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import TDSCarKitCore
@testable import WirelessCarPlay

final class IAP2LinkPacketTests: XCTestCase {
    /// PROTOCOL_DIFF §2.2: PlayPort wireless SYN frame (initial sequence 99, ack 0).
    static let playPortSYN = "FF5A001D80630000A7 | 0104FFFF0FA001F404030A00020B02010C0102 | 29"
    /// PROTOCOL_DIFF §2.2: TDS SameDeviceProbe SYN frame (sequence 0x10).
    static let tdsSYN = "FF5A001780100000 00 | 0105080007D000FA0303010001 | 19"

    func testPlayPortSynFrameMatchesProtocolDiffVector() {
        let payload = IAP2LinkConfiguration.wireless.localSynchronization.encoded()
        let frame = IAP2Link.encode(control: 0x80, sequence: 99, acknowledgement: 0, session: 0, payload: payload)
        XCTAssertEqual(Data(frame), hex(Self.playPortSYN))
        // Independent encoder (TDS IAP2Packet) agrees.
        XCTAssertEqual(try IAP2Packet(control: 0x80, sequence: 99, acknowledgement: 0, session: 0, payload: Data(payload)).encoded(),
                       hex(Self.playPortSYN))
    }

    func testTdsSynFrameMatchesProtocolDiffVector() {
        var configuration = IAP2LinkConfiguration()
        configuration.maxOutstandingPackets = 5
        configuration.maxPacketLength = 2048
        configuration.retransmitTimeoutMillis = 2000
        configuration.cumulativeAckTimeoutMillis = 250
        configuration.maxRetransmissions = 3
        configuration.maxCumulativeAcks = 3
        configuration.sessions = [IAP2SessionDescriptor(id: 1, type: 0, version: 1)]
        configuration.initialSequence = 0x10
        let engine = IAP2LinkEngine(configuration: configuration)
        engine.start(now: 0)
        engine.receive(Wire.detect, now: 0)
        XCTAssertEqual(engine.takeOutput(), Wire.detect + hex(Self.tdsSYN))
        XCTAssertEqual(configuration.controlSessionID, 1)
    }

    func testSynPayloadDecodeRoundTripAndRejection() {
        let payload = IAP2LinkConfiguration.wireless.localSynchronization
        XCTAssertEqual(IAP2SynchronizationPayload.decode(payload.encoded()), payload)
        XCTAssertEqual(payload.maximumPayloadLength, 65525)
        XCTAssertNil(IAP2SynchronizationPayload.decode([1, 4, 0, 0, 0]))                  // too short
        XCTAssertNil(IAP2SynchronizationPayload.decode([2, 4, 0xff, 0xff, 0, 0, 0, 0, 0, 0])) // wrong version
        // Trailing partial descriptor is ignored.
        XCTAssertEqual(IAP2SynchronizationPayload.decode(payload.encoded() + [0x0d, 0x00])?.sessions.count, 3)
        XCTAssertEqual(IAP2LinkConfiguration.tunnel.localSynchronization.encoded(),
                       [1, 4, 0xff, 0xff, 0, 0, 0, 0, 0, 0, 10, 0, 2, 11, 2, 1, 12, 1, 2])
    }

    func testControlBitDescriptions() {
        XCTAssertEqual(IAP2LinkControl(rawValue: 0xc0).description, "SYN|ACK")
        XCTAssertEqual(IAP2LinkControl(rawValue: 0x20).description, "EAK")
        XCTAssertEqual(IAP2LinkControl(rawValue: 0x10).description, "RST")
    }
}

final class IAP2LinkEngineTests: XCTestCase {
    // MARK: Detect sequence and negotiation

    func testStartSendsDetectSequenceAndWaitsForPeerDetect() {
        let engine = IAP2LinkEngine()
        engine.start(now: 0)
        XCTAssertEqual(engine.state, .detecting)
        XCTAssertEqual(engine.takeOutput(), Wire.detect)
        engine.receive(Data([0xff, 0x55, 0x02]), now: 10)
        XCTAssertEqual(engine.state, .detecting)
        XCTAssertTrue(engine.takeOutput().isEmpty)
        engine.receive(Data([0x00, 0xee, 0x10]), now: 20)
        XCTAssertEqual(engine.state, .negotiating)
        XCTAssertEqual(engine.takeOutput(), hex(IAP2LinkPacketTests.playPortSYN))
        XCTAssertEqual(engine.takeEvents(), [.stateChanged(.detecting), .stateChanged(.negotiating)])
    }

    func testDetectSequenceResentEvery1000ms() {
        let engine = IAP2LinkEngine()
        engine.start(now: 0)
        _ = engine.takeOutput()
        XCTAssertEqual(engine.nextDeadline, 1000)
        engine.advance(to: 999)
        XCTAssertTrue(engine.takeOutput().isEmpty)
        engine.advance(to: 1000)
        XCTAssertEqual(engine.takeOutput(), Wire.detect)
        XCTAssertEqual(engine.nextDeadline, 2000)
        engine.advance(to: 2500)
        XCTAssertEqual(engine.takeOutput(), Wire.detect)
        XCTAssertEqual(engine.nextDeadline, 3500)
        XCTAssertEqual(engine.statistics.detectSequencesSent, 3)
    }

    func testDetectMismatchKillsLinkLikePlayPort() {
        let engine = IAP2LinkEngine()
        engine.start(now: 0)
        engine.receive(Wire.packet(0x80, seq: 1, ack: 0, payload: phoneSynchronization.encoded()), now: 5)
        XCTAssertEqual(engine.state, .dead(.detectSequenceMismatch))
        XCTAssertNil(engine.nextDeadline)
    }

    func testDetectMismatchScanPolicyFindsLateDetectSequence() {
        var configuration = IAP2LinkConfiguration()
        configuration.detectMismatchPolicy = .scanForDetectSequence
        let engine = IAP2LinkEngine(configuration: configuration)
        engine.start(now: 0)
        _ = engine.takeOutput()
        engine.receive(Data([0x00, 0x12, 0xff]) + Wire.detect, now: 5)
        XCTAssertEqual(engine.state, .negotiating)
        XCTAssertEqual(engine.statistics.discardedBytes, 3)
    }

    func testSynResentEvery500msUntilAcknowledged() {
        let engine = IAP2LinkEngine()
        engine.start(now: 0)
        engine.receive(Wire.detect, now: 100)
        XCTAssertEqual(Wire.packets(engine.takeOutput()).map(\.control), [0x80])
        XCTAssertEqual(engine.nextDeadline, 600)
        engine.advance(to: 599)
        XCTAssertTrue(engine.takeOutput().isEmpty)
        engine.advance(to: 600)
        XCTAssertEqual(engine.takeOutput(), hex(IAP2LinkPacketTests.playPortSYN))
        engine.advance(to: 1100)
        XCTAssertEqual(engine.takeOutput(), hex(IAP2LinkPacketTests.playPortSYN))
        XCTAssertEqual(engine.statistics.synchronizationsSent, 3)
        // Peer SYN then ACK as separate packets.
        engine.receive(Wire.packet(0x80, seq: 7, ack: 0, payload: phoneSynchronization.encoded()), now: 1200)
        let ack = Wire.packets(engine.takeOutput())
        XCTAssertEqual(ack.map(\.control), [0x40])
        XCTAssertEqual(ack.first?.acknowledgement, 7)
        XCTAssertEqual(ack.first?.sequence, 99)
        XCTAssertEqual(engine.state, .negotiating)
        engine.receive(Wire.packet(0x40, seq: 7, ack: 99), now: 1300)
        XCTAssertEqual(engine.state, .normal)
        XCTAssertTrue(engine.isWritable)
        engine.advance(to: 5000)
        XCTAssertTrue(engine.takeOutput().isEmpty, "no SYN resend once normal")
    }

    func testAckBeforePeerSynKillsLinkByDefault() {
        let engine = IAP2LinkEngine()
        engine.start(now: 0)
        engine.receive(Wire.detect + Wire.packet(0x40, seq: 1, ack: 99), now: 0)
        XCTAssertEqual(engine.state, .dead(.acknowledgedBeforePeerSynchronization))
    }

    func testAckBeforePeerSynIgnoredWhenConfigured() {
        var configuration = IAP2LinkConfiguration()
        configuration.earlyAcknowledgementPolicy = .ignore
        let engine = IAP2LinkEngine(configuration: configuration)
        engine.start(now: 0)
        engine.receive(Wire.detect + Wire.packet(0x40, seq: 1, ack: 99), now: 0)
        XCTAssertEqual(engine.state, .negotiating)
        engine.receive(Wire.packet(0xc0, seq: 1, ack: 99, payload: phoneSynchronization.encoded()), now: 10)
        XCTAssertEqual(engine.state, .normal)
    }

    func testNegotiationAdoptsPeerParameters() throws {
        let peer = IAP2SynchronizationPayload(maxOutstandingPackets: 2, maxPacketLength: 40, retransmitTimeoutMillis: 1000,
                                              cumulativeAckTimeoutMillis: 200, maxRetransmissions: 5, maxCumulativeAcks: 9,
                                              sessions: [IAP2SessionDescriptor(id: 10, type: 0, version: 2)])
        let engine = establishedEngine(peer)
        XCTAssertEqual(engine.peerSynchronization, peer)
        XCTAssertEqual(engine.peerMaximumControlPayload, 30)
        // Fragment size: peer maxPacketLength - 10.
        XCTAssertThrowsError(try engine.sendControl(Data(repeating: 1, count: 31), now: 0))
        try engine.sendControl(Data(repeating: 1, count: 30), now: 0)
        // Retransmission timer uses the peer's 1000 ms.
        _ = engine.takeOutput()
        XCTAssertEqual(engine.nextDeadline, 1000)
        // Delayed ACK uses the peer's 200 ms.
        engine.receive(Wire.data(seq: 0x2b, ack: 99, [0x40, 0x40, 0, 6, 0x1d, 0]), now: 50)
        XCTAssertEqual(engine.nextDeadline, 250)
    }

    func testUnusablePeerMaxLengthKillsLinkOnAck() {
        var peer = phoneSynchronization
        peer.maxPacketLength = 10
        let engine = IAP2LinkEngine()
        engine.start(now: 0)
        engine.receive(Wire.detect + Wire.packet(0xc0, seq: 5, ack: 99, payload: peer.encoded()), now: 0)
        guard case .dead(.unusablePeerParameters) = engine.state else { return XCTFail("\(engine.state)") }
    }

    func testControlQueuedBeforeNormalIsSentAfterwards() throws {
        let engine = IAP2LinkEngine()
        engine.start(now: 0)
        try engine.sendControl(Data([1, 2, 3]), now: 0)
        XCTAssertFalse(engine.isWritable)
        engine.receive(Wire.detect + Wire.packet(0xc0, seq: 5, ack: 99, payload: phoneSynchronization.encoded()), now: 0)
        let packets = Wire.packets(engine.takeOutput())
        XCTAssertEqual(packets.map(\.control), [0x80, 0x40, 0x40])
        XCTAssertEqual(packets.last?.sequence, 100)
        XCTAssertEqual(packets.last?.session, 10)
        XCTAssertEqual(packets.last?.payload, Data([1, 2, 3]))
    }

    // MARK: Parsing

    func testIncrementalParsingByteByByteEqualsCoalesced() {
        let stream = Wire.detect
            + Wire.packet(0xc0, seq: 0x2a, ack: 99, payload: phoneSynchronization.encoded())
            + Wire.data(seq: 0x2b, ack: 99, [0x40, 0x40, 0x00, 0x06, 0x1d, 0x00])
            + Wire.data(seq: 0x2c, ack: 99, [0x40, 0x40, 0x00, 0x06, 0x1d, 0x02])

        let coalesced = IAP2LinkEngine()
        coalesced.start(now: 0)
        coalesced.receive(stream, now: 0)
        let byteByByte = IAP2LinkEngine()
        byteByByte.start(now: 0)
        for byte in stream { byteByByte.receive(Data([byte]), now: 0) }

        XCTAssertEqual(coalesced.state, .normal)
        XCTAssertEqual(byteByByte.state, .normal)
        let expected = [Data([0x40, 0x40, 0x00, 0x06, 0x1d, 0x00]), Data([0x40, 0x40, 0x00, 0x06, 0x1d, 0x02])]
        XCTAssertEqual(controlPayloads(coalesced.takeEvents()), expected)
        XCTAssertEqual(controlPayloads(byteByByte.takeEvents()), expected)
        XCTAssertEqual(coalesced.takeOutput(), byteByByte.takeOutput())
    }

    func testResyncAfterGarbage() {
        let engine = establishedEngine()
        engine.receive(Data([0x00, 0x13, 0xff, 0x00, 0x5a, 0xff]) + Wire.data(seq: 0x2b, ack: 99, [9, 9]), now: 0)
        XCTAssertEqual(controlPayloads(engine.takeEvents()), [Data([9, 9])])
        XCTAssertEqual(engine.statistics.resyncs, 1)
        XCTAssertEqual(engine.statistics.discardedBytes, 6, "all six garbage bytes, including the trailing 0xFF")
    }

    func testLateDetectSequenceIsSkippedSeparately() {
        let engine = IAP2LinkEngine()
        engine.start(now: 0)
        // The phone answers two of our detect resends: the second marker arrives while negotiating.
        engine.receive(Wire.detect + Wire.detect + Wire.packet(0xc0, seq: 0x2a, ack: 99, payload: phoneSynchronization.encoded())
                       + Data([0xff, 0x55, 0x00]) + Wire.data(seq: 0x2b, ack: 99, [1]), now: 0)
        XCTAssertEqual(engine.state, .normal)
        XCTAssertEqual(engine.statistics.lateDetectSequences, 1)
        XCTAssertEqual(engine.statistics.discardedBytes, 3, "a partial FF 55 that is not a detect sequence is garbage")
        XCTAssertEqual(controlPayloads(engine.takeEvents()), [Data([1])])
    }

    func testHeaderChecksumFailureDropsHeader() {
        let engine = establishedEngine()
        var bad = [UInt8](Wire.data(seq: 0x2b, ack: 99, [7, 7, 7]))
        bad[8] &+= 1
        engine.receive(Data(bad) + Wire.data(seq: 0x2b, ack: 99, [8]), now: 0)
        XCTAssertEqual(engine.statistics.headerChecksumFailures, 1)
        XCTAssertEqual(controlPayloads(engine.takeEvents()), [Data([8])])
        XCTAssertEqual(engine.state, .normal)
    }

    func testPayloadChecksumFailureDropsPacketSilently() {
        let engine = establishedEngine()
        var bad = [UInt8](Wire.data(seq: 0x2b, ack: 99, [7, 7, 7]))
        bad[bad.count - 1] &+= 1
        engine.receive(Data(bad), now: 0)
        XCTAssertEqual(engine.statistics.payloadChecksumFailures, 1)
        XCTAssertTrue(controlPayloads(engine.takeEvents()).isEmpty)
        XCTAssertTrue(engine.takeOutput().isEmpty, "no ACK for a corrupt packet")
        engine.receive(Wire.data(seq: 0x2b, ack: 99, [7, 7, 7]), now: 10)
        XCTAssertEqual(controlPayloads(engine.takeEvents()), [Data([7, 7, 7])])
    }

    // MARK: Window, retransmission, ACKs

    func testSendWindowLimitsOutstandingPackets() throws {
        var peer = phoneSynchronization
        peer.maxOutstandingPackets = 2
        peer.maxCumulativeAcks = 0
        let engine = establishedEngine(peer)
        for index in 0..<5 { try engine.sendControl(Data([UInt8(index)]), now: 0) }
        XCTAssertEqual(Wire.packets(engine.takeOutput()).map(\.sequence), [100, 101])
        XCTAssertEqual(engine.queuedPacketCount, 3)
        XCTAssertFalse(engine.isWritable)
        engine.receive(Wire.packet(0x40, seq: 0x2a, ack: 100), now: 10)
        XCTAssertEqual(Wire.packets(engine.takeOutput()).map(\.sequence), [102])
        engine.receive(Wire.packet(0x40, seq: 0x2a, ack: 102), now: 20)
        let next = Wire.packets(engine.takeOutput())
        XCTAssertEqual(next.map(\.sequence), [103, 104])
        XCTAssertEqual(next.map(\.payload), [Data([3]), Data([4])], "queue order preserved")
        XCTAssertEqual(engine.queuedPacketCount, 0)
        XCTAssertTrue(engine.isWritable)
    }

    func testRetransmissionTimingAndDeathAfterMaxRetransmissions() throws {
        var peer = phoneSynchronization
        peer.retransmitTimeoutMillis = 1000
        peer.maxRetransmissions = 3
        let engine = establishedEngine(peer)
        try engine.sendControl(Data([0xab]), now: 0)
        let original = Wire.packets(engine.takeOutput())
        XCTAssertEqual(original.map(\.sequence), [100])
        engine.advance(to: 999)
        XCTAssertTrue(engine.takeOutput().isEmpty)
        engine.advance(to: 1000)
        XCTAssertEqual(Wire.packets(engine.takeOutput()), original, "same packet retransmitted")
        engine.advance(to: 2000)
        XCTAssertEqual(Wire.packets(engine.takeOutput()), original)
        XCTAssertEqual(engine.statistics.retransmissions, 2)
        engine.advance(to: 3000)
        XCTAssertEqual(engine.state, .dead(.retransmissionLimit(sequence: 100)))
        XCTAssertTrue(engine.takeOutput().isEmpty)
    }

    func testAcknowledgementStopsRetransmission() throws {
        let engine = establishedEngine()
        try engine.sendControl(Data([1]), now: 0)
        _ = engine.takeOutput()
        engine.receive(Wire.packet(0x40, seq: 0x2a, ack: 100), now: 100)
        XCTAssertEqual(engine.unacknowledgedPacketCount, 0)
        engine.advance(to: 10_000)
        XCTAssertTrue(engine.takeOutput().isEmpty)
        // An ACK for something never sent is ignored as stale.
        engine.receive(Wire.packet(0x40, seq: 0x2a, ack: 150), now: 10_001)
        XCTAssertEqual(engine.statistics.staleAcknowledgements, 1)
    }

    func testDelayedCumulativeAcknowledgement() {
        var peer = phoneSynchronization
        peer.maxCumulativeAcks = 10
        peer.cumulativeAckTimeoutMillis = 300
        let engine = establishedEngine(peer)
        engine.receive(Wire.data(seq: 0x2b, ack: 99, [1]), now: 0)
        XCTAssertTrue(engine.takeOutput().isEmpty, "ACK is delayed")
        XCTAssertEqual(engine.nextDeadline, 300)
        engine.receive(Wire.data(seq: 0x2c, ack: 99, [2]), now: 100)
        XCTAssertEqual(engine.nextDeadline, 400)
        engine.advance(to: 400)
        let acks = Wire.packets(engine.takeOutput())
        XCTAssertEqual(acks.map(\.control), [0x40])
        XCTAssertEqual(acks.first?.acknowledgement, 0x2c, "one cumulative ACK for both")
        XCTAssertTrue(acks.first?.payload.isEmpty ?? false)
    }

    func testForcedAcknowledgementAtPeerWindow() {
        var peer = phoneSynchronization
        peer.maxOutstandingPackets = 3
        peer.maxCumulativeAcks = 10
        let engine = establishedEngine(peer)
        engine.receive(Wire.data(seq: 0x2b, ack: 99, [1]) + Wire.data(seq: 0x2c, ack: 99, [2]), now: 0)
        XCTAssertTrue(engine.takeOutput().isEmpty)
        engine.receive(Wire.data(seq: 0x2d, ack: 99, [3]), now: 0)
        XCTAssertEqual(Wire.packets(engine.takeOutput()).map(\.acknowledgement), [0x2d])
    }

    func testMaxCumulativeAcksForcesAcknowledgement() {
        var peer = phoneSynchronization
        peer.maxOutstandingPackets = 10
        peer.maxCumulativeAcks = 2
        let engine = establishedEngine(peer)
        // PlayPort counts every received packet with the ACK bit since our last transmission, including the
        // handshake's SYN+ACK; one more ACK-bearing packet reaches the limit of 2.
        engine.receive(Wire.packet(0x40, seq: 0x2a, ack: 99), now: 0)
        XCTAssertEqual(Wire.packets(engine.takeOutput()).map(\.control), [0x40])
        engine.receive(Wire.data(seq: 0x2b, ack: 99, [1]), now: 0)
        XCTAssertTrue(engine.takeOutput().isEmpty)
        engine.receive(Wire.data(seq: 0x2c, ack: 99, [2]), now: 0)
        XCTAssertEqual(Wire.packets(engine.takeOutput()).map(\.acknowledgement), [0x2c])
    }

    func testDataPiggybacksAcknowledgement() throws {
        var peer = phoneSynchronization
        peer.maxCumulativeAcks = 10
        let engine = establishedEngine(peer)
        engine.receive(Wire.data(seq: 0x2b, ack: 99, [1]), now: 0)
        XCTAssertNotNil(engine.nextDeadline)
        try engine.sendControl(Data([5]), now: 10)
        let packets = Wire.packets(engine.takeOutput())
        XCTAssertEqual(packets.count, 1)
        XCTAssertEqual(packets.first?.acknowledgement, 0x2b)
        XCTAssertEqual(packets.first?.control, 0x40)
        engine.advance(to: 1000)
        XCTAssertTrue(engine.takeOutput().isEmpty, "delayed ACK cancelled by piggyback")
    }

    func testDuplicatePacketIsReacknowledgedAndNotDeliveredTwice() {
        let engine = establishedEngine()
        let packet = Wire.data(seq: 0x2b, ack: 99, [4, 2])
        engine.receive(packet, now: 0)
        XCTAssertEqual(controlPayloads(engine.takeEvents()), [Data([4, 2])])
        _ = engine.takeOutput()
        engine.receive(packet, now: 10)
        XCTAssertTrue(controlPayloads(engine.takeEvents()).isEmpty)
        XCTAssertEqual(Wire.packets(engine.takeOutput()).map(\.acknowledgement), [0x2b], "duplicate re-ACKed immediately")
        XCTAssertEqual(engine.statistics.duplicatePackets, 1)
    }

    func testOutOfOrderBufferingAndExtendedAcknowledgementSend() {
        var peer = phoneSynchronization
        peer.maxOutstandingPackets = 2
        let engine = establishedEngine(peer)
        engine.receive(Wire.data(seq: 0x2c, ack: 99, [2]), now: 0)
        XCTAssertTrue(controlPayloads(engine.takeEvents()).isEmpty)
        let eak = Wire.packets(engine.takeOutput())
        XCTAssertEqual(eak.map(\.control), [0x20])
        XCTAssertEqual(eak.first?.payload, Data([0x2b]), "EAK lists the missing sequence")
        engine.receive(Wire.data(seq: 0x2b, ack: 99, [1]), now: 10)
        XCTAssertEqual(controlPayloads(engine.takeEvents()), [Data([1]), Data([2])])
        XCTAssertEqual(engine.statistics.outOfOrderPackets, 1)
        XCTAssertEqual(engine.statistics.extendedAcksSent, 1)
    }

    func testExtendedAcknowledgementReceiveRetransmitsListedPackets() throws {
        let engine = establishedEngine()
        try engine.sendControl(Data([1]), now: 0)
        try engine.sendControl(Data([2]), now: 0)
        let sent = Wire.packets(engine.takeOutput())
        XCTAssertEqual(sent.map(\.sequence), [100, 101])
        engine.receive(Wire.packet(0x20, seq: 0x2a, ack: 99, payload: [100]), now: 10)
        let retransmitted = Wire.packets(engine.takeOutput())
        XCTAssertEqual(retransmitted.map(\.sequence), [100])
        XCTAssertEqual(retransmitted.first?.payload, Data([1]))
        XCTAssertEqual(engine.statistics.extendedAcksReceived, 1)
    }

    func testResetKillsLink() {
        let engine = establishedEngine()
        engine.receive(Wire.packet(0x10, seq: 0x2a, ack: 99), now: 0)
        XCTAssertEqual(engine.state, .dead(.peerReset))
        XCTAssertEqual(engine.takeEvents().last, .stateChanged(.dead(.peerReset)))
        XCTAssertThrowsError(try engine.sendControl(Data([1]), now: 0)) { error in
            XCTAssertEqual(error as? IAP2LinkSendError, .linkDead)
        }
    }

    func testEndOfStreamKillsLink() {
        let engine = establishedEngine()
        engine.receiveEndOfStream()
        XCTAssertEqual(engine.state, .dead(.endOfStream))
        XCTAssertNil(engine.nextDeadline)
        engine.receive(Wire.data(seq: 0x2b, ack: 99, [1]), now: 0)
        XCTAssertTrue(controlPayloads(engine.takeEvents()).isEmpty)
    }

    func testOtherSessionDataIsAcknowledgedAndSurfaced() {
        let engine = establishedEngine()
        engine.receive(Wire.data(seq: 0x2b, ack: 99, session: 11, [0xee]), now: 0)
        XCTAssertEqual(engine.takeEvents(), [.otherSessionPayload(session: 11, payload: Data([0xee]))])
        engine.advance(to: 10_000)
        XCTAssertEqual(Wire.packets(engine.takeOutput()).map(\.acknowledgement), [0x2b])
    }

    func testRepeatedPeerSynAfterNormalIsReacknowledged() {
        let engine = establishedEngine()
        engine.receive(Wire.packet(0x80, seq: 0x2a, ack: 0, payload: phoneSynchronization.encoded()), now: 0)
        XCTAssertEqual(engine.state, .normal)
        XCTAssertEqual(Wire.packets(engine.takeOutput()).map(\.control), [0x40])
    }

    func testTraceNeverContainsPayloadBytes() throws {
        let engine = establishedEngine()
        var entries: [IAP2LinkTraceEvent] = []
        engine.trace = { entries.append($0) }
        try engine.sendControl(Data([0xde, 0xad]), now: 0)
        engine.receive(Wire.data(seq: 0x2b, ack: 100, [0xbe, 0xef]), now: 0)
        XCTAssertTrue(entries.contains { if case .transmitted(let p, false) = $0 { return p.payloadLength == 2 && p.sequence == 100 } else { return false } })
        XCTAssertTrue(entries.contains { if case .received(let p) = $0 { return p.sequence == 0x2b } else { return false } })
        let text = entries.map(\.description).joined(separator: "\n").lowercased()
        XCTAssertFalse(text.contains("dead") || text.contains("beef") || text.contains("222"))
    }

    // MARK: Tunnel / zero-acknowledgement mode

    func testTunnelModeInitiatesImmediatelyAndHonoursZeroAcknowledgement() throws {
        let engine = IAP2LinkEngine(configuration: .tunnel)
        engine.start(now: 0)
        let events = Wire.parse(engine.takeOutput())
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.first, .presence)
        guard case .packet(let syn) = events.last else { return XCTFail() }
        XCTAssertEqual(syn.control, 0x80)
        XCTAssertEqual([UInt8](syn.payload.prefix(10)), [1, 4, 0xff, 0xff, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(engine.state, .negotiating)

        var peer = phoneSynchronization
        peer.retransmitTimeoutMillis = 0; peer.cumulativeAckTimeoutMillis = 0
        peer.maxRetransmissions = 0; peer.maxCumulativeAcks = 0
        engine.receive(Wire.detect + Wire.packet(0xc0, seq: 3, ack: 99, payload: peer.encoded()), now: 0)
        XCTAssertEqual(engine.state, .normal)
        _ = engine.takeOutput()
        for index in 0..<8 { try engine.sendControl(Data([UInt8(index)]), now: 0) }
        XCTAssertEqual(Wire.packets(engine.takeOutput()).count, 8, "no window without acknowledgements")
        XCTAssertNil(engine.nextDeadline, "no retransmission timer")
        engine.receive(Wire.data(seq: 4, ack: 99, [1]), now: 0)
        XCTAssertNil(engine.nextDeadline, "no delayed ACK")
    }

    // MARK: Edge cases: resynchronisation, duplicates, timeout floor, sequence wrap

    func testStrayStartOfPacketDoesNotSwallowFollowingPacket() {
        let engine = establishedEngine()
        // `FF 5A 01 03` + the first five bytes of the real packet do not form a valid header; only one byte is
        // dropped per checksum failure, so the real packet that starts four bytes later is still found.
        engine.receive(Data([0xff, 0x5a, 0x01, 0x03]) + Wire.data(seq: 0x2b, ack: 99, [1, 2, 3]), now: 0)
        XCTAssertEqual(controlPayloads(engine.takeEvents()), [Data([1, 2, 3])])
        XCTAssertEqual(engine.statistics.headerChecksumFailures, 1)
        XCTAssertEqual(engine.statistics.discardedBytes, 4)
        XCTAssertEqual(engine.state, .normal)
    }

    func testRetransmittedDeliveredPacketIsDuplicateWithMaximalPeerWindow() {
        var peer = phoneSynchronization
        peer.maxOutstandingPackets = 255
        let engine = establishedEngine(peer)
        engine.receive(Wire.data(seq: 0x2b, ack: 99, [1]) + Wire.data(seq: 0x2c, ack: 99, [2]), now: 0)
        XCTAssertEqual(controlPayloads(engine.takeEvents()), [Data([1]), Data([2])])
        _ = engine.takeOutput()
        // 0x2B again is 255 "ahead" of 0x2C; with a 255 + 10 window it would be buffered and EAKed.
        engine.receive(Wire.data(seq: 0x2b, ack: 99, [1]), now: 10)
        let reply = Wire.packets(engine.takeOutput())
        XCTAssertEqual(reply.map(\.control), [0x40], "re-ACK only, no EAK")
        XCTAssertEqual(reply.first?.acknowledgement, 0x2c)
        XCTAssertEqual(reply.first?.payload, Data())
        XCTAssertTrue(engine.takeEvents().isEmpty)
        XCTAssertEqual(engine.statistics.duplicatePackets, 1)
        XCTAssertEqual(engine.statistics.outOfOrderPackets, 0)
        XCTAssertEqual(engine.statistics.extendedAcksSent, 0)
        engine.receive(Wire.data(seq: 0x2d, ack: 99, [3]), now: 20)
        XCTAssertEqual(controlPayloads(engine.takeEvents()), [Data([3])], "the old packet is never delivered again")
    }

    func testZeroPeerRetransmitTimeoutIsFloored() throws {
        var peer = phoneSynchronization
        peer.retransmitTimeoutMillis = 0
        peer.maxRetransmissions = 3
        let engine = establishedEngine(peer)
        XCTAssertEqual(engine.configuration.minimumRetransmitTimeoutMillis, 100)
        try engine.sendControl(Data([0xab]), now: 0)
        let original = Wire.packets(engine.takeOutput())
        XCTAssertEqual(engine.nextDeadline, 100)
        engine.advance(to: 0)
        XCTAssertEqual(engine.state, .normal, "no instant death on the first timer tick")
        XCTAssertTrue(engine.takeOutput().isEmpty)
        engine.advance(to: 99)
        XCTAssertTrue(engine.takeOutput().isEmpty)
        engine.advance(to: 100)
        XCTAssertEqual(Wire.packets(engine.takeOutput()), original)
        XCTAssertEqual(engine.nextDeadline, 200)
        engine.advance(to: 200)
        XCTAssertEqual(Wire.packets(engine.takeOutput()), original)
        XCTAssertEqual(engine.statistics.retransmissions, 2)
        XCTAssertEqual(engine.state, .normal)
        engine.advance(to: 300)
        XCTAssertEqual(engine.state, .dead(.retransmissionLimit(sequence: 100)))
    }

    func testSendWindowAndCumulativeAcknowledgementAcrossSequenceWrap() throws {
        var configuration = IAP2LinkConfiguration()
        configuration.initialSequence = 252
        var peer = phoneSynchronization
        peer.maxOutstandingPackets = 3
        peer.maxCumulativeAcks = 0
        let engine = IAP2LinkEngine(configuration: configuration)
        engine.start(now: 0)
        engine.receive(Wire.detect + Wire.packet(0xc0, seq: 0x2a, ack: 252, payload: peer.encoded()), now: 0)
        XCTAssertEqual(engine.state, .normal)
        _ = engine.takeOutput()
        _ = engine.takeEvents()

        for index in 0..<6 { try engine.sendControl(Data([UInt8(index)]), now: 0) }
        XCTAssertEqual(Wire.packets(engine.takeOutput()).map(\.sequence), [253, 254, 255])
        XCTAssertEqual(engine.queuedPacketCount, 3)
        XCTAssertFalse(engine.isWritable)

        engine.receive(Wire.packet(0x40, seq: 0x2a, ack: 254), now: 10)
        let afterFirstAck = Wire.packets(engine.takeOutput())
        XCTAssertEqual(afterFirstAck.map(\.sequence), [0, 1], "sending continues across 255 -> 0")
        XCTAssertEqual(afterFirstAck.map(\.payload), [Data([3]), Data([4])])
        XCTAssertEqual(engine.unacknowledgedPacketCount, 3, "255, 0, 1 outstanding")
        XCTAssertEqual(engine.queuedPacketCount, 1)

        engine.receive(Wire.packet(0x40, seq: 0x2a, ack: 0), now: 20)
        XCTAssertEqual(Wire.packets(engine.takeOutput()).map(\.sequence), [2])
        XCTAssertEqual(engine.unacknowledgedPacketCount, 2, "cumulative ACK 0 removed 255 and 0")
        XCTAssertTrue(engine.isWritable)

        engine.receive(Wire.packet(0x40, seq: 0x2a, ack: 5), now: 30)
        XCTAssertEqual(engine.statistics.staleAcknowledgements, 1, "ACK beyond the last sent packet is stale")
        XCTAssertEqual(engine.unacknowledgedPacketCount, 2)

        engine.receive(Wire.packet(0x40, seq: 0x2a, ack: 2), now: 40)
        XCTAssertEqual(engine.unacknowledgedPacketCount, 0)
        engine.advance(to: 100_000)
        XCTAssertTrue(engine.takeOutput().isEmpty, "nothing left to retransmit")
        XCTAssertEqual(engine.state, .normal)
    }

    func testInboundOutOfOrderDeliveryAcrossSequenceWrap() {
        let engine = establishedEngine(phoneSequence: 0xfd)
        for sequence: UInt8 in [0xfe, 0x00, 0xff, 0x01] {
            engine.receive(Wire.data(seq: sequence, ack: 99, [sequence]), now: 0)
        }
        XCTAssertEqual(controlPayloads(engine.takeEvents()), [Data([0xfe]), Data([0xff]), Data([0x00]), Data([0x01])])
        XCTAssertEqual(engine.statistics.outOfOrderPackets, 1)
        XCTAssertEqual(engine.statistics.duplicatePackets, 0)
        _ = engine.takeOutput()
        engine.receive(Wire.data(seq: 0xff, ack: 99, [0xff]), now: 10)
        XCTAssertTrue(controlPayloads(engine.takeEvents()).isEmpty, "0xFF before the wrap is a duplicate now")
        XCTAssertEqual(Wire.packets(engine.takeOutput()).map(\.acknowledgement), [0x01])
    }
}
