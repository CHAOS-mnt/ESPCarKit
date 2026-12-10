// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from PlayPort protocol/src/main/java/com/shilapi/xcertplay/transport/Iap2LinkEngine.kt
// (state machine, timers, window, ACK/EAK/retransmission and resynchronisation rules).
import Foundation

/// The iAP2 link layer as a sans-IO, deterministic state machine.
///
/// The caller supplies a monotonic millisecond clock (`now`), writes `takeOutput()` to its byte
/// stream, feeds arbitrary received fragments to `receive(_:now:)`, calls `advance(to:)` when
/// `nextDeadline` is reached and drains `takeEvents()`.
///
/// States: idle → detecting → negotiating → normal → dead(reason).
///
/// Deliberate differences from PlayPort (all marked in code):
/// - the send window never exceeds the peer's `maxOutstandingPackets` (PlayPort's `>` check allows
///   one extra packet and lets a new packet overtake queued ones), with a minimum window of 1;
/// - acknowledgements that would acknowledge packets never sent are ignored as stale;
/// - a repeated peer SYN after the link is up is re-acknowledged (configurable);
/// - pending events are not discarded when the link dies;
/// - the inbound acceptance window is capped at 127 (half the sequence space);
/// - a header with a bad checksum costs one byte, not nine, before resynchronising;
/// - retransmission timeouts are floored at `minimumRetransmitTimeoutMillis`.
public final class IAP2LinkEngine {
    public let configuration: IAP2LinkConfiguration
    public private(set) var state: IAP2LinkState = .idle
    /// The peer's SYN parameters, once received.
    public private(set) var peerSynchronization: IAP2SynchronizationPayload?
    public private(set) var isWritable = false
    public private(set) var statistics = IAP2LinkStatistics()
    /// Optional trace hook; never receives payload bytes.
    public var trace: ((IAP2LinkTraceEvent) -> Void)?

    private struct Header {
        var length: Int
        var control: UInt8
        var sequence: UInt8
        var acknowledgement: UInt8
        var session: UInt8
    }

    private struct OutboundPacket {
        var sequence: UInt8 = 0
        var session: UInt8
        var payload: [UInt8]
        var retransmissions = 0
        var deadline: Int64 = 0
    }

    private struct InboundPacket {
        var sequence: UInt8
        var session: UInt8
        var payload: [UInt8]
    }

    /// PlayPort starts with `peerSynchronization = localSynchronization()` until the peer's SYN arrives.
    private var effectivePeer: IAP2SynchronizationPayload
    private var sentSequence: UInt8
    private var lastSentAcknowledged: UInt8?
    private var lastReceivedInOrder: UInt8 = 0
    private var lastAcknowledgedReceived: UInt8?
    private var accumulatedAcknowledgements = 0

    private var unacknowledged: [OutboundPacket] = []
    private var queued: [OutboundPacket] = []
    private var outOfOrder: [InboundPacket] = []
    private var events: [IAP2LinkEvent] = []
    private var output: [UInt8] = []
    private var buffer: [UInt8] = []
    private var bufferHead = 0
    private var awaitingPayload: Header?

    private var detectDeadline: Int64?
    private var synchronizationDeadline: Int64?
    private var sendAcknowledgementDeadline: Int64?

    public init(configuration: IAP2LinkConfiguration = .wireless) {
        self.configuration = configuration
        self.effectivePeer = configuration.localSynchronization
        self.sentSequence = configuration.initialSequence
    }

    // MARK: - Public API

    /// The control session's maximum link payload as negotiated by the peer (`maxPacketLength - 10`).
    public var peerMaximumControlPayload: Int? {
        guard peerSynchronization != nil || state == .normal else { return nil }
        return effectivePeer.maximumPayloadLength
    }

    /// Number of packets waiting for window space.
    public var queuedPacketCount: Int { queued.count }
    /// Number of transmitted packets not yet acknowledged.
    public var unacknowledgedPacketCount: Int { unacknowledged.count }

    public var nextDeadline: Int64? {
        if state.isDead { return nil }
        return [detectDeadline, synchronizationDeadline, sendAcknowledgementDeadline, retransmissionDeadline]
            .compactMap { $0 }.min()
    }

    public func takeOutput() -> Data {
        defer { output.removeAll(keepingCapacity: true) }
        return Data(output)
    }

    public func takeEvents() -> [IAP2LinkEvent] {
        defer { events.removeAll() }
        return events
    }

    /// Starts a link attempt: writes the detect sequence (and, in `initiateNegotiationImmediately` mode, the SYN).
    public func start(now: Int64) {
        guard state == .idle else { return }
        setState(.detecting)
        guard appendDetectSequence() else { return }
        detectDeadline = now + configuration.detectResendIntervalMillis
        if configuration.initiateNegotiationImmediately && !state.isDead { enterNegotiating(now: now) }
    }

    /// Supplies any received byte fragment; empty fragments are harmless.
    public func receive(_ bytes: Data, now: Int64) {
        guard !state.isDead, !bytes.isEmpty else { return }
        compactBuffer()
        buffer.append(contentsOf: bytes)
        while !state.isDead && parseAvailable(now: now) {}
    }

    /// The byte stream ended (EOF / session closed).
    public func receiveEndOfStream() { die(.endOfStream) }

    /// Abandon the link locally.
    public func close() { die(.closedLocally) }

    /// Advances all due protocol timers.
    public func advance(to now: Int64) {
        while !state.isDead {
            guard let deadline = nextDeadline, deadline <= now else { return }
            if let due = detectDeadline, due <= now {
                detectDeadline = nil
                if state == .detecting, appendDetectSequence() {
                    detectDeadline = now + configuration.detectResendIntervalMillis
                }
            } else if let due = synchronizationDeadline, due <= now {
                synchronizationDeadline = nil
                if state == .negotiating {
                    sendSynchronization()
                    if !state.isDead { synchronizationDeadline = now + configuration.synchronizationResendIntervalMillis }
                }
            } else if let due = sendAcknowledgementDeadline, due <= now {
                sendAcknowledgementDeadline = nil
                if state == .normal {
                    lastAcknowledgedReceived = lastReceivedInOrder
                    sendAcknowledgement()
                }
            } else {
                retransmitDuePacket(now: now)
            }
        }
    }

    /// Queues one complete control-session link payload (a CSM fragment no larger than the peer's limit).
    public func sendControl(_ payload: Data, now: Int64) throws {
        try send(payload, session: configuration.controlSessionID, now: now)
    }

    /// Queues one payload on any declared session.
    public func send(_ payload: Data, session: UInt8, now: Int64) throws {
        if state.isDead { throw IAP2LinkSendError.linkDead }
        guard payload.count <= IAP2Link.maximumPayloadLength else {
            throw IAP2LinkSendError.payloadTooLarge(length: payload.count, maximum: IAP2Link.maximumPayloadLength)
        }
        if peerSynchronization != nil || state == .normal {
            let maximum = effectivePeer.maximumPayloadLength ?? 0
            guard payload.count <= maximum else {
                throw IAP2LinkSendError.payloadTooLarge(length: payload.count, maximum: maximum)
            }
        }
        sendPacket(OutboundPacket(session: session, payload: Array(payload)), now: now)
    }

    // MARK: - Parsing

    private var bufferCount: Int { buffer.count - bufferHead }
    private func byte(_ offset: Int) -> UInt8 { buffer[bufferHead + offset] }
    private func discard(_ count: Int) {
        bufferHead += count
        if bufferHead == buffer.count { buffer.removeAll(keepingCapacity: true); bufferHead = 0 }
    }
    private func take(_ count: Int) -> [UInt8] {
        let bytes = Array(buffer[bufferHead..<(bufferHead + count)])
        discard(count)
        return bytes
    }
    private func compactBuffer() {
        guard bufferHead > 0 else { return }
        buffer.removeFirst(bufferHead)
        bufferHead = 0
    }

    /// Returns true when progress was made and parsing should continue.
    private func parseAvailable(now: Int64) -> Bool {
        if state.isDead { return false }
        if state == .detecting {
            let marker = IAP2Link.detectSequence
            guard bufferCount >= marker.count else { return false }
            if (0..<marker.count).allSatisfy({ byte($0) == marker[$0] }) {
                discard(marker.count)
                emitTrace(.detectSequenceReceived)
                enterNegotiating(now: now)
                return true
            }
            switch configuration.detectMismatchPolicy {
            case .die:
                die(.detectSequenceMismatch)
                return false
            case .scanForDetectSequence:
                discard(1)
                statistics.discardedBytes += 1
                return true
            }
        }

        if let pending = awaitingPayload {
            let needed = pending.length - IAP2Link.headerLength
            guard bufferCount >= needed else { return false }
            let payloadWithChecksum = take(needed)
            awaitingPayload = nil
            let payload = Array(payloadWithChecksum.dropLast())
            if IAP2Link.checksum(payloadWithChecksum) == 0 {
                processFrame(pending, payload: payload, now: now)
            } else {
                // PlayPort: a payload checksum failure drops the packet silently; the peer retransmits.
                statistics.payloadChecksumFailures += 1
                emitTrace(.payloadChecksumFailed(summary(pending, payloadLength: payload.count)))
            }
            return true
        }

        // PlayPort: drop bytes until `FF 5A`. Additionally, a complete detect sequence arriving after
        // detection (the peer answered more than one of our resends) is skipped and counted on its own
        // rather than as garbage; either way the bytes are discarded.
        var discarded = 0
        while bufferCount >= 2 && !(byte(0) == 0xff && (byte(1) == 0x5a || byte(1) == 0x55)) {
            discard(1)
            discarded += 1
        }
        if discarded > 0 {
            statistics.resyncs += 1
            statistics.discardedBytes += discarded
            emitTrace(.resynchronized(discardedBytes: discarded))
        }
        if bufferCount >= 2 && byte(1) == 0x55 {
            let marker = IAP2Link.detectSequence
            guard bufferCount >= marker.count else { return discarded > 0 }
            if (0..<marker.count).allSatisfy({ byte($0) == marker[$0] }) {
                discard(marker.count)
                statistics.lateDetectSequences += 1
                emitTrace(.note("late detect sequence ignored"))
            } else {
                discard(1)
                statistics.resyncs += 1
                statistics.discardedBytes += 1
                emitTrace(.resynchronized(discardedBytes: 1))
            }
            return true
        }
        guard bufferCount >= IAP2Link.headerLength else { return discarded > 0 }
        // Deviation: PlayPort drops all nine bytes of a header with a bad checksum. We peek and drop only the
        // first byte, so a genuine packet starting inside those nine bytes (after a stray `FF 5A`) survives.
        let raw = Array(buffer[bufferHead..<(bufferHead + IAP2Link.headerLength)])
        guard IAP2Link.checksum(raw) == 0 else {
            discard(1)
            statistics.headerChecksumFailures += 1
            statistics.discardedBytes += 1
            emitTrace(.headerChecksumFailed)
            return true
        }
        discard(IAP2Link.headerLength)
        let header = Header(length: Int(raw[2]) << 8 | Int(raw[3]), control: raw[4], sequence: raw[5],
                            acknowledgement: raw[6], session: raw[7])
        if header.length < IAP2Link.headerLength { return true }
        if header.length == IAP2Link.headerLength {
            processFrame(header, payload: nil, now: now)
        } else {
            awaitingPayload = header
        }
        return true
    }

    private func summary(_ header: Header, payloadLength: Int) -> IAP2PacketSummary {
        IAP2PacketSummary(control: IAP2LinkControl(rawValue: header.control), sequence: header.sequence,
                          acknowledgement: header.acknowledgement, session: header.session, payloadLength: payloadLength)
    }

    // MARK: - Frame processing (PlayPort processFrame)

    private func processFrame(_ header: Header, payload: [UInt8]?, now: Int64) {
        statistics.packetsReceived += 1
        emitTrace(.received(summary(header, payloadLength: payload?.count ?? 0)))
        let control = header.control
        if control & IAP2LinkControl.reset.rawValue != 0 {
            die(.peerReset)
            return
        }
        if control & IAP2LinkControl.synchronize.rawValue != 0 {
            if let synchronization = IAP2SynchronizationPayload.decode(payload ?? []) {
                handleSynchronization(synchronization, sequence: header.sequence)
            } else {
                emitTrace(.note("undecodable peer SYN ignored"))
            }
            if state.isDead { return }
        }
        if control & IAP2LinkControl.acknowledge.rawValue != 0 {
            accumulatedAcknowledgements += 1
            handleAcknowledgement(header.acknowledgement, now: now)
            if state.isDead { return }
        }
        if control & IAP2LinkControl.extendedAcknowledge.rawValue != 0, let payload {
            handleExtendedAcknowledgement(payload, now: now)
            if state.isDead { return }
        }
        if control & ~IAP2LinkControl.acknowledge.rawValue == 0, let payload {
            handleData(InboundPacket(sequence: header.sequence, session: header.session, payload: payload), now: now)
            if state.isDead { return }
        }
        if effectivePeer.maxCumulativeAcks > 0 && accumulatedAcknowledgements >= Int(effectivePeer.maxCumulativeAcks) {
            accumulatedAcknowledgements = 0
            lastAcknowledgedReceived = lastReceivedInOrder
            sendAcknowledgement()
        }
    }

    private func enterNegotiating(now: Int64) {
        setState(.negotiating)
        detectDeadline = nil
        sendSynchronization()
        if !state.isDead { synchronizationDeadline = now + configuration.synchronizationResendIntervalMillis }
    }

    private func handleSynchronization(_ synchronization: IAP2SynchronizationPayload, sequence: UInt8) {
        if state == .normal {
            // Deviation (configurable): PlayPort ignores a SYN once normal; we re-ACK it like a duplicate.
            emitTrace(.note("repeated peer SYN seq=\(sequence) while normal"))
            if configuration.reacknowledgeRepeatedPeerSynchronization {
                statistics.duplicatePackets += 1
                sendAcknowledgement()
            }
            return
        }
        guard state == .negotiating else { return }
        peerSynchronization = synchronization
        effectivePeer = synchronization
        emitTrace(.peerSynchronization(synchronization,
                                       notes: synchronization.diagnostics(expectingControlSession: configuration.controlSessionID)))
        lastReceivedInOrder = sequence
        lastAcknowledgedReceived = sequence
        sendAcknowledgement()
    }

    private func handleAcknowledgement(_ acknowledgement: UInt8, now: Int64) {
        if state == .negotiating {
            guard peerSynchronization != nil else {
                switch configuration.earlyAcknowledgementPolicy {
                case .die: die(.acknowledgedBeforePeerSynchronization)
                case .ignore: emitTrace(.note("ACK before peer SYN ignored"))
                }
                return
            }
            guard effectivePeer.isUsableForControl else {
                die(.unusablePeerParameters("maxPacketLength \(effectivePeer.maxPacketLength)"))
                return
            }
            let maximum = effectivePeer.maximumPayloadLength ?? 0
            if queued.contains(where: { $0.payload.count > maximum }) {
                die(.unusablePeerParameters("maxPacketLength cannot carry pending control packets"))
                return
            }
            if acknowledgement != sentSequence {
                emitTrace(.note("link-up ACK acknowledges \(acknowledgement), our SYN was \(sentSequence)"))
            }
            synchronizationDeadline = nil
            setState(.normal)
            lastSentAcknowledged = acknowledgement
            drainQueue(now: now)
            setWritable(queued.isEmpty)
            return
        }
        guard state == .normal else { return }

        // Deviation: ignore an ACK that would acknowledge packets we have not sent.
        if let base = lastSentAcknowledged {
            let outstanding = IAP2Link.distance(sentSequence, base)
            let advanced = IAP2Link.distance(acknowledgement, base)
            if advanced > outstanding {
                statistics.staleAcknowledgements += 1
                emitTrace(.staleAcknowledgement(acknowledgement))
                return
            }
            unacknowledged.removeAll { IAP2Link.distance($0.sequence, base) <= advanced }
        }
        lastSentAcknowledged = acknowledgement
        drainQueue(now: now)
    }

    private func handleExtendedAcknowledgement(_ missing: [UInt8], now: Int64) {
        guard state == .normal else { return }
        statistics.extendedAcksReceived += 1
        for index in unacknowledged.indices where missing.contains(unacknowledged[index].sequence) {
            unacknowledged[index].retransmissions += 1
            if unacknowledged[index].retransmissions >= Int(effectivePeer.maxRetransmissions) {
                die(.retransmissionLimit(sequence: unacknowledged[index].sequence))
                return
            }
            let packet = unacknowledged[index]
            writePacket(control: IAP2LinkControl.acknowledge.rawValue, sequence: packet.sequence,
                        session: packet.session, payload: packet.payload, retransmission: true)
            statistics.retransmissions += 1
            sendAcknowledgementDeadline = nil
        }
    }

    private func handleData(_ packet: InboundPacket, now: Int64) {
        let distance = IAP2Link.distance(packet.sequence, lastReceivedInOrder)
        // Deviation: PlayPort's window is `maxOutstanding + ACK_SLACK`, which for a peer window above 117 spans
        // more than half the sequence space and makes retransmissions of delivered packets look "ahead".
        let acceptanceWindow = min(Int(effectivePeer.maxOutstandingPackets) + IAP2Link.acknowledgementSlack, 127)
        if distance == 0 || distance > acceptanceWindow {
            statistics.duplicatePackets += 1
            emitTrace(.duplicate(sequence: packet.sequence))
            sendAcknowledgement()
            return
        }
        if outOfOrder.contains(where: { $0.sequence == packet.sequence }) {
            statistics.duplicatePackets += 1
            emitTrace(.duplicate(sequence: packet.sequence))
            return
        }
        if outOfOrder.count >= configuration.maximumOutOfOrderPackets {
            die(.outOfOrderLimitExceeded)
            return
        }
        outOfOrder.append(packet)
        if distance > 1 {
            statistics.outOfOrderPackets += 1
            emitTrace(.outOfOrder(sequence: packet.sequence, expected: lastReceivedInOrder &+ 1))
            if distance >= Int(effectivePeer.maxOutstandingPackets) {
                // PlayPort: the EAK payload lists every sequence between the last in-order packet and this one.
                var missing: [UInt8] = []
                var sequence = lastReceivedInOrder
                while IAP2Link.distance(packet.sequence, sequence) > 1 {
                    sequence &+= 1
                    missing.append(sequence)
                }
                sendAcknowledgementDeadline = nil
                sendExtendedAcknowledgement(missing)
            }
            return
        }

        outOfOrder.sort { IAP2Link.distance($0.sequence, lastReceivedInOrder) < IAP2Link.distance($1.sequence, lastReceivedInOrder) }
        while let first = outOfOrder.first, IAP2Link.distance(first.sequence, lastReceivedInOrder) == 1 {
            outOfOrder.removeFirst()
            lastReceivedInOrder = first.sequence
            if first.session == configuration.controlSessionID {
                enqueueEvent(.controlPayload(Data(first.payload)))
            } else {
                enqueueEvent(.otherSessionPayload(session: first.session, payload: Data(first.payload)))
            }
            if state.isDead { return }
        }

        if effectivePeer.maxCumulativeAcks == 0 { return }
        let forcedAckWindow = max(1, Int(effectivePeer.maxOutstandingPackets) - Int(configuration.maxOutgoingDelta))
        if IAP2Link.distance(lastReceivedInOrder, lastAcknowledgedReceived) >= forcedAckWindow {
            sendAcknowledgementDeadline = nil
            lastAcknowledgedReceived = lastReceivedInOrder
            sendAcknowledgement()
        } else {
            sendAcknowledgementDeadline = now + Int64(effectivePeer.cumulativeAckTimeoutMillis)
        }
    }

    // MARK: - Sending

    /// True when retransmission tracking is on (PlayPort: peer maxRetransmissions > 0).
    private var tracksAcknowledgements: Bool { effectivePeer.maxRetransmissions > 0 }

    private var windowHasRoom: Bool {
        guard tracksAcknowledgements else { return true }
        let outstanding = IAP2Link.distance(sentSequence, lastSentAcknowledged)
        return outstanding < max(1, Int(effectivePeer.maxOutstandingPackets))
    }

    /// Deviation: the peer's retransmit timeout, but never below `minimumRetransmitTimeoutMillis` (a peer
    /// advertising 0 ms with retransmissions enabled would otherwise exhaust them all in one `advance`).
    private var retransmitTimeout: Int64 {
        max(Int64(effectivePeer.retransmitTimeoutMillis), configuration.minimumRetransmitTimeoutMillis)
    }

    private var retransmissionDeadline: Int64? {
        guard state == .normal else { return nil }
        return unacknowledged.map(\.deadline).min()
    }

    private func sendPacket(_ packet: OutboundPacket, now: Int64) {
        if state != .normal || !queued.isEmpty || !windowHasRoom {
            if queued.count >= configuration.maximumQueuedPackets {
                die(.queueLimitExceeded)
            } else {
                queued.append(packet)
                setWritable(false)
            }
            return
        }
        transmit(packet, now: now)
    }

    private func drainQueue(now: Int64) {
        while !state.isDead, !queued.isEmpty, windowHasRoom {
            transmit(queued.removeFirst(), now: now)
        }
        if state == .normal && queued.isEmpty { setWritable(true) }
    }

    private func transmit(_ packet: OutboundPacket, now: Int64) {
        var packet = packet
        sentSequence &+= 1
        packet.sequence = sentSequence
        packet.retransmissions = 0
        packet.deadline = now.saturatingAdding(retransmitTimeout)
        sendAcknowledgementDeadline = nil
        writePacket(control: IAP2LinkControl.acknowledge.rawValue, sequence: packet.sequence,
                    session: packet.session, payload: packet.payload, retransmission: false)
        lastAcknowledgedReceived = lastReceivedInOrder
        if tracksAcknowledgements {
            unacknowledged.append(packet)
        } else {
            lastSentAcknowledged = sentSequence
        }
    }

    private func retransmitDuePacket(now: Int64) {
        guard state == .normal,
              let index = unacknowledged.indices.min(by: { unacknowledged[$0].deadline < unacknowledged[$1].deadline })
        else { return }
        unacknowledged[index].deadline = now.saturatingAdding(retransmitTimeout)
        unacknowledged[index].retransmissions += 1
        let packet = unacknowledged[index]
        if packet.retransmissions >= Int(effectivePeer.maxRetransmissions) {
            die(.retransmissionLimit(sequence: packet.sequence))
            return
        }
        writePacket(control: IAP2LinkControl.acknowledge.rawValue, sequence: packet.sequence,
                    session: packet.session, payload: packet.payload, retransmission: true)
        statistics.retransmissions += 1
    }

    private func sendSynchronization() {
        statistics.synchronizationsSent += 1
        writePacket(control: IAP2LinkControl.synchronize.rawValue, sequence: sentSequence, session: 0,
                    payload: configuration.localSynchronization.encoded(), retransmission: false)
    }

    private func sendAcknowledgement() {
        writePacket(control: IAP2LinkControl.acknowledge.rawValue, sequence: sentSequence, session: 0,
                    payload: nil, retransmission: false)
    }

    private func sendExtendedAcknowledgement(_ missing: [UInt8]) {
        guard !missing.isEmpty else { return }
        statistics.extendedAcksSent += 1
        writePacket(control: IAP2LinkControl.extendedAcknowledge.rawValue, sequence: sentSequence, session: 0,
                    payload: missing, retransmission: false)
    }

    private func writePacket(control: UInt8, sequence: UInt8, session: UInt8, payload: [UInt8]?, retransmission: Bool) {
        guard !state.isDead else { return }
        accumulatedAcknowledgements = 0
        let frame = IAP2Link.encode(control: control, sequence: sequence, acknowledgement: lastReceivedInOrder,
                                    session: session, payload: payload)
        guard appendOutput(frame) else { return }
        statistics.packetsSent += 1
        emitTrace(.transmitted(IAP2PacketSummary(control: IAP2LinkControl(rawValue: control), sequence: sequence,
                                                 acknowledgement: lastReceivedInOrder, session: session,
                                                 payloadLength: payload?.count ?? 0),
                               retransmission: retransmission))
    }

    private func appendDetectSequence() -> Bool {
        guard appendOutput(IAP2Link.detectSequence) else { return false }
        statistics.detectSequencesSent += 1
        emitTrace(.detectSequenceSent)
        return true
    }

    private func appendOutput(_ bytes: [UInt8]) -> Bool {
        guard !state.isDead else { return false }
        if bytes.count > configuration.maximumPendingOutputBytes - output.count {
            die(.outputLimitExceeded)
            return false
        }
        output.append(contentsOf: bytes)
        return true
    }

    // MARK: - State

    private func setState(_ newState: IAP2LinkState) {
        guard newState != state else { return }
        let old = state
        state = newState
        emitTrace(.state(from: old, to: newState))
        events.append(.stateChanged(newState))
    }

    private func setWritable(_ value: Bool) {
        guard isWritable != value else { return }
        isWritable = value
        enqueueEvent(.writableChanged(value))
    }

    private func enqueueEvent(_ event: IAP2LinkEvent) {
        guard !state.isDead else { return }
        if events.count >= configuration.maximumPendingEvents {
            die(.eventLimitExceeded)
            return
        }
        events.append(event)
    }

    private func die(_ reason: IAP2LinkDeathReason) {
        guard !state.isDead else { return }
        detectDeadline = nil
        synchronizationDeadline = nil
        sendAcknowledgementDeadline = nil
        // PlayPort discards pending output on death.
        output.removeAll()
        if isWritable {
            isWritable = false
            events.append(.writableChanged(false))
        }
        setState(.dead(reason))
    }

    private func emitTrace(_ event: IAP2LinkTraceEvent) {
        trace?(event)
    }
}
