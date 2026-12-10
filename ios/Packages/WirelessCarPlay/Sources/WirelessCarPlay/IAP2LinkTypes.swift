// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from PlayPort protocol/src/main/java/com/shilapi/xcertplay/transport/Iap2LinkEngine.kt
// (SynchronizationPayload, Iap2LinkConfig, constants) and Iap2LinkChannel.kt (WIRELESS/WIRED link configs).
import Foundation
import TDSCarKitCore

/// iAP2 link-packet constants and helpers (`FF 5A | u16 length | control | seq | ack | session | hdrChecksum | payload | payloadChecksum`).
public enum IAP2Link {
    /// Detect sequence sent by the accessory first (PlayPort `IAP2_MARKER`; TDS `IAP2Packet.presence`).
    public static let detectSequence: [UInt8] = Array(IAP2Packet.presence)
    public static let startOfPacket: [UInt8] = [0xff, 0x5a]
    public static let headerLength = 9
    public static let checksumLength = 1
    public static let maximumFrameLength = 0xffff
    /// Largest payload a single link packet can carry (65535 - 9 - 1).
    public static let maximumPayloadLength = maximumFrameLength - headerLength - checksumLength
    /// Value used by PlayPort to bound how far ahead of the expected sequence a packet may be (`ACK_SLACK`).
    static let acknowledgementSlack = 10

    /// One's-complement style checksum used for both header and payload: the byte that makes the sum 0 mod 256.
    public static func checksum<C: Collection>(_ bytes: C) -> UInt8 where C.Element == UInt8 {
        0 &- bytes.reduce(UInt8(0), &+)
    }

    /// Encodes one link packet. `payload == nil` produces a 9-byte header-only packet.
    public static func encode(control: UInt8, sequence: UInt8, acknowledgement: UInt8, session: UInt8, payload: [UInt8]?) -> [UInt8] {
        let length = payload.map { $0.count + headerLength + checksumLength } ?? headerLength
        precondition(length <= maximumFrameLength, "iAP2 link packet exceeds 65535 bytes")
        var frame: [UInt8] = [0xff, 0x5a, UInt8(truncatingIfNeeded: length >> 8), UInt8(truncatingIfNeeded: length),
                              control, sequence, acknowledgement, session]
        frame.append(checksum(frame))
        if let payload {
            frame.append(contentsOf: payload)
            frame.append(checksum(payload))
        }
        return frame
    }

    /// Sequence distance `(sequence - previous) mod 256`; PlayPort returns 0 when `previous` is unknown.
    @inlinable static func distance(_ sequence: UInt8, _ previous: UInt8?) -> Int {
        guard let previous else { return 0 }
        return Int(sequence &- previous)
    }
}

extension Int64 {
    /// `self + other`, clamped to `Int64.min...Int64.max` instead of trapping (deadlines from configuration values).
    func saturatingAdding(_ other: Int64) -> Int64 {
        let (sum, overflow) = addingReportingOverflow(other)
        guard overflow else { return sum }
        return other > 0 ? .max : .min
    }
}

/// Link control bits (PlayPort `Iap2LinkEngine` constants; note TDS treats 0x20 as reset, which is EAK here).
public struct IAP2LinkControl: OptionSet, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let synchronize = IAP2LinkControl(rawValue: 0x80)
    public static let acknowledge = IAP2LinkControl(rawValue: 0x40)
    public static let extendedAcknowledge = IAP2LinkControl(rawValue: 0x20)
    public static let reset = IAP2LinkControl(rawValue: 0x10)

    public var description: String {
        var names: [String] = []
        if contains(.synchronize) { names.append("SYN") }
        if contains(.acknowledge) { names.append("ACK") }
        if contains(.extendedAcknowledge) { names.append("EAK") }
        if contains(.reset) { names.append("RST") }
        let unknown = rawValue & 0x0f
        if unknown != 0 { names.append(String(format: "0x%02X", unknown)) }
        return names.isEmpty ? "DATA" : names.joined(separator: "|")
    }
}

/// A session descriptor carried in the SYN payload: `{sessionID, sessionType, sessionVersion}`.
public struct IAP2SessionDescriptor: Equatable, Hashable, Sendable {
    /// Session types as used by PlayPort's `localSynchronization`: control 0, file transfer 1, external accessory 2.
    public static let controlType: UInt8 = 0
    public static let fileTransferType: UInt8 = 1
    public static let externalAccessoryType: UInt8 = 2

    public var id: UInt8
    public var type: UInt8
    public var version: UInt8
    public init(id: UInt8, type: UInt8, version: UInt8) {
        self.id = id; self.type = type; self.version = version
    }
}

/// SYN payload: `version(1) maxOutstanding(1) maxPacketLength(2) retransmitTimeout(2) cumulativeAckTimeout(2)
/// maxRetransmissions(1) maxCumulativeAcks(1) {id,type,version}*` (PlayPort `SynchronizationPayload`).
public struct IAP2SynchronizationPayload: Equatable, Sendable {
    public static let version: UInt8 = 1
    static let fixedLength = 10
    static let descriptorLength = 3

    public var maxOutstandingPackets: UInt8
    public var maxPacketLength: UInt16
    public var retransmitTimeoutMillis: UInt16
    public var cumulativeAckTimeoutMillis: UInt16
    public var maxRetransmissions: UInt8
    public var maxCumulativeAcks: UInt8
    public var sessions: [IAP2SessionDescriptor]

    public init(maxOutstandingPackets: UInt8, maxPacketLength: UInt16, retransmitTimeoutMillis: UInt16,
                cumulativeAckTimeoutMillis: UInt16, maxRetransmissions: UInt8, maxCumulativeAcks: UInt8,
                sessions: [IAP2SessionDescriptor]) {
        self.maxOutstandingPackets = maxOutstandingPackets
        self.maxPacketLength = maxPacketLength
        self.retransmitTimeoutMillis = retransmitTimeoutMillis
        self.cumulativeAckTimeoutMillis = cumulativeAckTimeoutMillis
        self.maxRetransmissions = maxRetransmissions
        self.maxCumulativeAcks = maxCumulativeAcks
        self.sessions = sessions
    }

    public func encoded() -> [UInt8] {
        var out: [UInt8] = [Self.version, maxOutstandingPackets,
                            UInt8(truncatingIfNeeded: maxPacketLength >> 8), UInt8(truncatingIfNeeded: maxPacketLength),
                            UInt8(truncatingIfNeeded: retransmitTimeoutMillis >> 8), UInt8(truncatingIfNeeded: retransmitTimeoutMillis),
                            UInt8(truncatingIfNeeded: cumulativeAckTimeoutMillis >> 8), UInt8(truncatingIfNeeded: cumulativeAckTimeoutMillis),
                            maxRetransmissions, maxCumulativeAcks]
        for session in sessions { out.append(contentsOf: [session.id, session.type, session.version]) }
        return out
    }

    /// Decodes a SYN payload. Returns nil (PlayPort: SYN ignored) if it is shorter than 10 bytes or not version 1.
    /// Trailing bytes that do not form a whole descriptor are ignored, as in PlayPort.
    public static func decode<C: Collection>(_ bytes: C) -> IAP2SynchronizationPayload? where C.Element == UInt8 {
        let b = Array(bytes)
        guard b.count >= fixedLength, b[0] == version else { return nil }
        var sessions: [IAP2SessionDescriptor] = []
        var offset = fixedLength
        while offset + descriptorLength <= b.count {
            sessions.append(IAP2SessionDescriptor(id: b[offset], type: b[offset + 1], version: b[offset + 2]))
            offset += descriptorLength
        }
        return IAP2SynchronizationPayload(
            maxOutstandingPackets: b[1],
            maxPacketLength: UInt16(b[2]) << 8 | UInt16(b[3]),
            retransmitTimeoutMillis: UInt16(b[4]) << 8 | UInt16(b[5]),
            cumulativeAckTimeoutMillis: UInt16(b[6]) << 8 | UInt16(b[7]),
            maxRetransmissions: b[8],
            maxCumulativeAcks: b[9],
            sessions: sessions)
    }

    /// PlayPort `peerLimitsAreUsable`: a control packet must be able to carry at least one byte.
    public var isUsableForControl: Bool { Int(maxPacketLength) > IAP2Link.headerLength + IAP2Link.checksumLength }

    /// Largest link payload the sender of this SYN accepts (maxPacketLength - 10), or nil if unusable.
    public var maximumPayloadLength: Int? {
        isUsableForControl ? Int(maxPacketLength) - IAP2Link.headerLength - IAP2Link.checksumLength : nil
    }

    /// Non-fatal observations about a peer's parameters, for diagnostics.
    public func diagnostics(expectingControlSession controlSessionID: UInt8) -> [String] {
        var notes: [String] = []
        if !isUsableForControl { notes.append("maxPacketLength \(maxPacketLength) cannot carry a control payload") }
        if maxOutstandingPackets == 0 { notes.append("maxOutstandingPackets is 0 (treated as 1)") }
        if maxRetransmissions > 0 && retransmitTimeoutMillis == 0 { notes.append("retransmissions enabled with a 0 ms timeout") }
        if !sessions.contains(where: { $0.id == controlSessionID }) {
            notes.append("peer SYN does not list control session \(controlSessionID)")
        }
        return notes
    }
}

/// What to do when, while detecting, the first six bytes received are not the detect sequence.
public enum IAP2DetectMismatchPolicy: Equatable, Sendable {
    /// PlayPort: the link dies ("iAP2 marker was not received").
    case die
    /// Discard bytes one at a time until the detect sequence is found (an alternative to PlayPort).
    case scanForDetectSequence
}

/// What to do when the peer acknowledges our SYN before we have received its own SYN.
public enum IAP2EarlyAcknowledgementPolicy: Equatable, Sendable {
    /// PlayPort `handleAcknowledgement`: the link dies.
    case die
    /// Ignore the acknowledgement and keep negotiating (an alternative to PlayPort).
    case ignore
}

/// Local link configuration. Defaults are PlayPort's `WIRELESS_LINK_CONFIG` + engine constants.
public struct IAP2LinkConfiguration: Equatable, Sendable {
    // Advertised in our SYN (PlayPort `localSynchronization`).
    public var maxOutstandingPackets: UInt8 = 4
    public var maxPacketLength: UInt16 = 0xffff
    public var retransmitTimeoutMillis: UInt16 = 4000
    public var cumulativeAckTimeoutMillis: UInt16 = 500
    public var maxRetransmissions: UInt8 = 4
    public var maxCumulativeAcks: UInt8 = 3
    public var sessions: [IAP2SessionDescriptor] = [
        IAP2SessionDescriptor(id: 10, type: IAP2SessionDescriptor.controlType, version: 2),
        IAP2SessionDescriptor(id: 11, type: IAP2SessionDescriptor.externalAccessoryType, version: 1),
        IAP2SessionDescriptor(id: 12, type: IAP2SessionDescriptor.fileTransferType, version: 2),
    ]
    /// PlayPort `zeroAcknowledgements` (wired / AirPlay tunnel): all SYN timer fields advertised as 0.
    public var zeroAcknowledgements = false
    /// PlayPort `initiateNegotiation` / `wiredInitiator`: send SYN right after the detect sequence
    /// without waiting for the peer's detect sequence (AirPlay tunnel). False for wireless RFCOMM.
    public var initiateNegotiationImmediately = false

    // Engine behaviour (PlayPort constants).
    public var initialSequence: UInt8 = 99
    public var detectResendIntervalMillis: Int64 = 1000
    public var synchronizationResendIntervalMillis: Int64 = 500
    /// PlayPort `maxOutgoingDelta`: forced-ACK threshold is `max(1, peer.maxOutstanding - delta)`.
    public var maxOutgoingDelta: UInt8 = 0
    public var maximumQueuedPackets = 64
    public var maximumOutOfOrderPackets = 64
    public var maximumPendingOutputBytes = 1_048_576
    public var maximumPendingEvents = 256
    /// Floor applied to the peer's advertised retransmit timeout (deviation: PlayPort uses the peer value as is,
    /// so a peer advertising 0 ms with retransmissions enabled kills the link on the first timer tick).
    public var minimumRetransmitTimeoutMillis: Int64 = 100

    // Choices where PlayPort's behaviour has alternatives, see the knob docs.
    public var detectMismatchPolicy: IAP2DetectMismatchPolicy = .die
    public var earlyAcknowledgementPolicy: IAP2EarlyAcknowledgementPolicy = .die
    /// Re-acknowledge a peer SYN that arrives after the link is up (PlayPort silently ignores it).
    /// A repeated SYN means our ACK was lost or late; re-ACKing mirrors PlayPort's duplicate-data rule.
    public var reacknowledgeRepeatedPeerSynchronization = true

    public init() {}

    /// PlayPort `Iap2LinkChannel.WIRELESS_LINK_CONFIG` + `openWireless` (wait for the peer's detect sequence).
    public static var wireless: IAP2LinkConfiguration { IAP2LinkConfiguration() }

    /// PlayPort `WIRED_LINK_CONFIG` + `openTunnel`: zero-acknowledgement SYN, negotiation initiated immediately.
    public static var tunnel: IAP2LinkConfiguration {
        var configuration = IAP2LinkConfiguration()
        configuration.zeroAcknowledgements = true
        configuration.initiateNegotiationImmediately = true
        return configuration
    }

    /// The SYN payload this configuration advertises.
    public var localSynchronization: IAP2SynchronizationPayload {
        IAP2SynchronizationPayload(
            maxOutstandingPackets: maxOutstandingPackets,
            maxPacketLength: maxPacketLength,
            retransmitTimeoutMillis: zeroAcknowledgements ? 0 : retransmitTimeoutMillis,
            cumulativeAckTimeoutMillis: zeroAcknowledgements ? 0 : cumulativeAckTimeoutMillis,
            maxRetransmissions: zeroAcknowledgements ? 0 : maxRetransmissions,
            maxCumulativeAcks: zeroAcknowledgements ? 0 : maxCumulativeAcks,
            sessions: sessions)
    }

    /// Session ID used for control-session data: the first declared session of type control (PlayPort: 10).
    public var controlSessionID: UInt8 {
        sessions.first { $0.type == IAP2SessionDescriptor.controlType }?.id ?? 10
    }
}

/// Why a link died.
public enum IAP2LinkDeathReason: Equatable, Sendable, CustomStringConvertible {
    case endOfStream
    case closedLocally
    case peerReset
    case detectSequenceMismatch
    case acknowledgedBeforePeerSynchronization
    case unusablePeerParameters(String)
    case retransmissionLimit(sequence: UInt8)
    case queueLimitExceeded
    case outOfOrderLimitExceeded
    case outputLimitExceeded
    case eventLimitExceeded

    public var description: String {
        switch self {
        case .endOfStream: return "byte stream ended"
        case .closedLocally: return "closed locally"
        case .peerReset: return "peer sent iAP2 reset"
        case .detectSequenceMismatch: return "iAP2 detect sequence was not received"
        case .acknowledgedBeforePeerSynchronization: return "peer acknowledged before sending its SYN"
        case .unusablePeerParameters(let detail): return "unusable peer link parameters: \(detail)"
        case .retransmissionLimit(let sequence): return "iAP2 packet \(sequence) was not acknowledged"
        case .queueLimitExceeded: return "iAP2 outbound queue limit exceeded"
        case .outOfOrderLimitExceeded: return "iAP2 out-of-order packet limit exceeded"
        case .outputLimitExceeded: return "iAP2 pending output limit exceeded"
        case .eventLimitExceeded: return "iAP2 pending event limit exceeded"
        }
    }
}

/// PlayPort `Iap2LinkEngine.State` with the death reason attached.
public enum IAP2LinkState: Equatable, Sendable, CustomStringConvertible {
    case idle
    case detecting
    case negotiating
    case normal
    case dead(IAP2LinkDeathReason)

    public var isDead: Bool { if case .dead = self { return true } else { return false } }

    public var description: String {
        switch self {
        case .idle: return "idle"
        case .detecting: return "detecting"
        case .negotiating: return "negotiating"
        case .normal: return "normal"
        case .dead(let reason): return "dead(\(reason))"
        }
    }
}

public enum IAP2LinkEvent: Equatable, Sendable {
    case stateChanged(IAP2LinkState)
    case writableChanged(Bool)
    /// In-order payload of the control session.
    case controlPayload(Data)
    /// In-order payload of any other session (EA, file transfer, …); acknowledged but not interpreted.
    case otherSessionPayload(session: UInt8, payload: Data)
}

/// Summary of one link packet for traces. Never contains payload bytes.
public struct IAP2PacketSummary: Equatable, Sendable, CustomStringConvertible {
    public var control: IAP2LinkControl
    public var sequence: UInt8
    public var acknowledgement: UInt8
    public var session: UInt8
    public var payloadLength: Int

    public var description: String {
        "\(control) seq=\(sequence) ack=\(acknowledgement) session=\(session) len=\(payloadLength)"
    }
}

/// Trace entries emitted by the link engine (bounded by the consumer; no payload bytes).
public enum IAP2LinkTraceEvent: Equatable, Sendable, CustomStringConvertible {
    case state(from: IAP2LinkState, to: IAP2LinkState)
    case transmitted(IAP2PacketSummary, retransmission: Bool)
    case received(IAP2PacketSummary)
    case detectSequenceSent
    case detectSequenceReceived
    case peerSynchronization(IAP2SynchronizationPayload, notes: [String])
    case resynchronized(discardedBytes: Int)
    case headerChecksumFailed
    case payloadChecksumFailed(IAP2PacketSummary)
    case duplicate(sequence: UInt8)
    case outOfOrder(sequence: UInt8, expected: UInt8)
    case staleAcknowledgement(UInt8)
    case note(String)

    public var description: String {
        switch self {
        case .state(let from, let to): return "state \(from) -> \(to)"
        case .transmitted(let p, let retransmission): return (retransmission ? "TX(retx) " : "TX ") + p.description
        case .received(let p): return "RX " + p.description
        case .detectSequenceSent: return "TX detect sequence"
        case .detectSequenceReceived: return "RX detect sequence"
        case .peerSynchronization(let s, let notes):
            let sessions = s.sessions.map { "(\($0.id),\($0.type),\($0.version))" }.joined()
            return "peer SYN maxOut=\(s.maxOutstandingPackets) maxLen=\(s.maxPacketLength) retx=\(s.retransmitTimeoutMillis)ms "
                + "cumAck=\(s.cumulativeAckTimeoutMillis)ms maxRetx=\(s.maxRetransmissions) maxCumAck=\(s.maxCumulativeAcks) "
                + "sessions=\(sessions)" + (notes.isEmpty ? "" : " notes=\(notes.joined(separator: "; "))")
        case .resynchronized(let count): return "resync: discarded \(count) byte(s)"
        case .headerChecksumFailed: return "header checksum failed; skipping one byte"
        case .payloadChecksumFailed(let p): return "payload checksum failed; dropped \(p)"
        case .duplicate(let sequence): return "duplicate/out-of-window seq=\(sequence); re-ACK"
        case .outOfOrder(let sequence, let expected): return "out-of-order seq=\(sequence) expected=\(expected)"
        case .staleAcknowledgement(let ack): return "stale ack=\(ack) ignored"
        case .note(let text): return text
        }
    }
}

/// Counters maintained by the engine.
public struct IAP2LinkStatistics: Equatable, Sendable {
    public var packetsSent = 0
    public var packetsReceived = 0
    public var detectSequencesSent = 0
    public var synchronizationsSent = 0
    public var retransmissions = 0
    public var resyncs = 0
    public var discardedBytes = 0
    /// Complete detect sequences received after detection (skipped, not counted as resyncs).
    public var lateDetectSequences = 0
    public var headerChecksumFailures = 0
    public var payloadChecksumFailures = 0
    public var duplicatePackets = 0
    public var outOfOrderPackets = 0
    public var extendedAcksSent = 0
    public var extendedAcksReceived = 0
    public var staleAcknowledgements = 0
    public init() {}
}

/// Errors thrown by `IAP2LinkEngine.sendControl`.
public enum IAP2LinkSendError: Error, Equatable, Sendable {
    case linkDead
    case payloadTooLarge(length: Int, maximum: Int)
}
