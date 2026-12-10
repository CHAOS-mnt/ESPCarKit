// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from PlayPort protocol/src/main/java/com/shilapi/xcertplay/transport/Iap2CsmChannel.kt and
// Iap2LinkChannel.kt (bounded command queue fed to the engine only while it is writable; CSM frames
// split to the peer's maxPacketLength - 10 and never interleaved).
import Foundation
import TDSCarKitCore

public enum IAP2ControlChannelEvent: Equatable, Sendable {
    case linkStateChanged(IAP2LinkState)
    case writableChanged(Bool)
    case message(IAP2ControlFrame)
    /// Data for a non-control session; acknowledged by the link but not interpreted.
    case otherSessionData(session: UInt8, payload: Data)
}

public enum IAP2ControlChannelError: Error, Equatable, Sendable {
    case linkDead
    case outboxFull(pendingBytes: Int, limit: Int)
}

/// Sans-IO control-session channel: an `IAP2LinkEngine` plus CSM reassembly and send-side fragmentation.
///
/// Outgoing frames wait in a bounded outbox (PlayPort `Iap2LinkChannel` command queue, 1 MiB) and are
/// split and handed to the engine only while it is writable, so fragments of different messages never
/// interleave and a large message cannot overflow the engine's packet queue.
public final class IAP2ControlChannel {
    public let link: IAP2LinkEngine
    /// PlayPort `MAX_PENDING_COMMAND_BYTES`.
    public var maximumPendingOutboxBytes = 1_048_576

    private var framer = IAP2ControlMessageFramer()
    private var outbox: [Data] = []
    private var outboxBytes = 0
    private var currentChunks: [Data] = []
    private var events: [IAP2ControlChannelEvent] = []

    public init(configuration: IAP2LinkConfiguration = .wireless) {
        link = IAP2LinkEngine(configuration: configuration)
    }

    public var state: IAP2LinkState { link.state }
    public var nextDeadline: Int64? { link.nextDeadline }
    public var discardedControlBytes: Int { framer.discardedBytes }
    public var pendingOutboxBytes: Int { outboxBytes + currentChunks.reduce(0) { $0 + $1.count } }

    public func start(now: Int64) {
        link.start(now: now)
        settle(now: now)
    }

    public func receive(_ data: Data, now: Int64) {
        link.receive(data, now: now)
        settle(now: now)
    }

    public func advance(to now: Int64) {
        link.advance(to: now)
        settle(now: now)
    }

    public func receiveEndOfStream() {
        link.receiveEndOfStream()
        settle(now: 0)
    }

    public func close() {
        link.close()
        settle(now: 0)
    }

    /// Queues one complete control message.
    public func send(_ message: IAP2Message, now: Int64) throws {
        try send(frame: IAP2ControlFrame(message), now: now)
    }

    /// Throws `ProtocolError.limitExceeded` if the body does not fit one CSM frame (65535 - 6 bytes).
    public func send(frame: IAP2ControlFrame, now: Int64) throws {
        if link.state.isDead { throw IAP2ControlChannelError.linkDead }
        let maximumBody = IAP2ControlMessageFramer.maximumFrameLength - IAP2ControlMessageFramer.headerLength
        guard frame.body.count <= maximumBody else {
            throw ProtocolError.limitExceeded("control message body \(frame.body.count) bytes exceeds \(maximumBody)")
        }
        let encoded = frame.encoded
        let pending = pendingOutboxBytes
        guard encoded.count <= maximumPendingOutboxBytes - pending else {
            throw IAP2ControlChannelError.outboxFull(pendingBytes: pending, limit: maximumPendingOutboxBytes)
        }
        outbox.append(encoded)
        outboxBytes += encoded.count
        settle(now: now)
    }

    public func takeOutput() -> Data { link.takeOutput() }

    public func takeEvents() -> [IAP2ControlChannelEvent] {
        defer { events.removeAll() }
        return events
    }

    private func settle(now: Int64) {
        while true {
            pumpOutbox(now: now)
            let linkEvents = link.takeEvents()
            if linkEvents.isEmpty { return }
            for event in linkEvents {
                switch event {
                case .stateChanged(let state):
                    events.append(.linkStateChanged(state))
                    if state.isDead {
                        outbox.removeAll(); outboxBytes = 0; currentChunks.removeAll()
                    }
                case .writableChanged(let writable):
                    events.append(.writableChanged(writable))
                case .controlPayload(let payload):
                    for frame in framer.append(payload) { events.append(.message(frame)) }
                case .otherSessionPayload(let session, let payload):
                    events.append(.otherSessionData(session: session, payload: payload))
                }
            }
        }
    }

    private func pumpOutbox(now: Int64) {
        while link.isWritable {
            if currentChunks.isEmpty {
                guard !outbox.isEmpty, let chunkLength = link.peerMaximumControlPayload else { return }
                let frame = outbox.removeFirst()
                outboxBytes -= frame.count
                currentChunks = IAP2ControlMessageFramer.split(
                    frame, chunkLength: min(chunkLength, IAP2ControlMessageFramer.maximumLinkChunkLength))
            }
            let chunk = currentChunks.removeFirst()
            do {
                try link.sendControl(chunk, now: now)
            } catch {
                currentChunks.removeAll()
                return
            }
        }
    }
}
