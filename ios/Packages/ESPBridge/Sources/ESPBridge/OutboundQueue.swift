// SPDX-License-Identifier: GPL-3.0-or-later
//
// Send-side backpressure (§8.4). The protocol has no application-level credit: backpressure is TCP's
// own flow control. The Host must submit the next chunk only after the previous send completed
// (`NWConnection.send(content:completion:)`), instead of piling data into Network.framework.
//
// This queue implements exactly that:
//   * one write in flight: `nextWrite()` hands out at most one buffer until `writeCompleted()`;
//   * two lanes: control frames (handshake, PING, commands, ERROR) and DATA frames. Each write puts all
//     queued control frames first, so a command or PING waits for at most the one write already in flight,
//     never behind the whole DATA backlog;
//   * the DATA lane is bounded in payload bytes (`dataBacklogLimit`); `enqueueData` is all-or-nothing so
//     the byte stream is never cut in the middle of what the caller handed over.
//
// Head-of-line caveat (spec §1 / §8.4): control and DATA share one TCP stream. When the Bridge stops
// reading TCP because the phone grants no RFCOMM credit, the write in flight does not complete and every
// queued frame — including PING and RFCOMM_DISCONNECT — waits behind it. Prioritising the control lane
// cannot fix that. The Bridge ends this state once RFCOMM has not moved a byte for 10 s
// (RFCOMM_CLOSED(TX_STALL), `BridgeProtocol.txStallTimeout`, §8.4). A Host that wants out sooner must
// abort the TCP connection with a reset (`NWConnection.forceCancel()`): a graceful close (FIN) queues
// behind the bytes the Bridge has not read and is only seen when it resumes reading.
import Foundation

/// Result of handing DATA to the engine.
public enum BridgeSendResult: Equatable, Sendable {
    /// Queued; the backlog is below the high-water mark.
    case accepted
    /// Queued, but the backlog is now above the high-water mark: slow down until
    /// `BridgeEngineEvent.sendWindowOpened`.
    case queuedAboveHighWater(backlogBytes: Int)
    /// Nothing was queued.
    case rejected(BridgeSendRejection)

    public var wasQueued: Bool {
        if case .rejected = self { return false }
        return true
    }
}

public enum BridgeSendRejection: Equatable, Sendable {
    /// The Bridge link is not READY.
    case notReady
    /// No RFCOMM session is open (DATA without a valid session ID would be dropped by the Bridge, §8.2).
    case noSession
    /// Accepting the bytes would exceed the DATA backlog limit.
    case backlogFull(backlogBytes: Int, limit: Int)
    /// Empty input.
    case empty
}

/// The two-lane, one-write-in-flight outbound queue. Pure data structure; the engine owns one.
public struct BridgeOutboundQueue {
    public struct Limits: Equatable, Sendable {
        /// Maximum DATA payload bytes waiting to be written (not counting the write in flight).
        public var dataBacklogLimit: Int
        /// Above this many queued DATA bytes `enqueueData` reports `.queuedAboveHighWater`.
        public var dataHighWater: Int
        /// When the backlog drains to this level after having been above the high-water mark,
        /// the queue reports the window as open again.
        public var dataLowWater: Int
        /// Upper bound of one coalesced write (several frames concatenated into one `send`).
        public var maxWriteBytes: Int

        public init(dataBacklogLimit: Int = 256 * 1024, dataHighWater: Int = 64 * 1024,
                    dataLowWater: Int = 16 * 1024, maxWriteBytes: Int = 16 * 1024) {
            self.dataBacklogLimit = max(1, dataBacklogLimit)
            self.dataHighWater = min(max(0, dataHighWater), self.dataBacklogLimit)
            self.dataLowWater = min(max(0, dataLowWater), self.dataHighWater)
            self.maxWriteBytes = max(BridgeProtocol.headerSize + BridgeProtocol.maxPayload, maxWriteBytes)
        }
    }

    public let limits: Limits
    private var control: [BridgeFrame] = []
    private var controlHead = 0
    private var dataFrames: [BridgeFrame] = []
    private var dataHead = 0
    public private(set) var dataBacklogBytes = 0
    public private(set) var writeInFlight = false
    /// Payload bytes in the write currently in flight (for diagnostics).
    public private(set) var inFlightBytes = 0
    private var aboveHighWater = false

    public init(limits: Limits = Limits()) { self.limits = limits }

    public var queuedControlFrames: Int { control.count - controlHead }
    public var queuedDataFrames: Int { dataFrames.count - dataHead }
    public var isEmpty: Bool { queuedControlFrames == 0 && queuedDataFrames == 0 }
    /// True while the caller has been told to slow down and the backlog has not yet drained to low water.
    public var isAboveHighWater: Bool { aboveHighWater }

    /// Control frames are not bounded here: the engine bounds them (one PING at a time, bounded
    /// number of pending commands).
    public mutating func enqueueControl(_ frame: BridgeFrame) { control.append(frame) }

    /// Splits `data` into DATA frames of at most `maxPayload` bytes tagged with `sessionID`.
    /// All-or-nothing against `dataBacklogLimit`.
    public mutating func enqueueData(_ data: Data, sessionID: UInt16, maxPayload: Int) -> BridgeSendResult {
        if data.isEmpty { return .rejected(.empty) }
        if dataBacklogBytes + data.count > limits.dataBacklogLimit {
            return .rejected(.backlogFull(backlogBytes: dataBacklogBytes, limit: limits.dataBacklogLimit))
        }
        let chunk = max(1, min(maxPayload, BridgeProtocol.maxPayload))
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = data.index(offset, offsetBy: chunk, limitedBy: data.endIndex) ?? data.endIndex
            dataFrames.append(BridgeFrame(type: .data, id: sessionID, payload: Data(data[offset..<end])))
            offset = end
        }
        dataBacklogBytes += data.count
        if dataBacklogBytes > limits.dataHighWater {
            aboveHighWater = true
            return .queuedAboveHighWater(backlogBytes: dataBacklogBytes)
        }
        return .accepted
    }

    /// The next buffer to write, or nil while a write is in flight or nothing is queued.
    /// Control frames first, then DATA frames, up to `maxWriteBytes` (at least one frame).
    /// The returned `frames` describe the buffer (for counters / logs).
    public mutating func nextWrite() -> (bytes: Data, frames: [BridgeFrame])? {
        nextWrite(frameOverhead: 0) { frame, out in
            frame.append(to: &out)
            return true
        }
    }

    /// `nextWrite()` with the caller encoding each frame in hand-out order (§4.6: the engine seals here, so a frame's
    /// counter is assigned exactly when it becomes part of a write and frames dropped from the queue earlier never take
    /// one). `frameOverhead`: extra bytes per frame on the wire (the 16-byte tag), for the `maxWriteBytes` bound.
    /// `encode` appends the frame's wire bytes and returns true; false (it appended nothing) ends the write there: that
    /// frame and everything still queued is dropped (the caller closes the link), and the frames encoded before it
    /// form the write (nil if none).
    public mutating func nextWrite(frameOverhead: Int,
                                   encode: (BridgeFrame, inout Data) -> Bool) -> (bytes: Data, frames: [BridgeFrame])? {
        guard !writeInFlight, !isEmpty else { return nil }
        var out = Data()
        var frames: [BridgeFrame] = []
        var dataBytes = 0
        var failed = false
        while controlHead < control.count {
            let f = control[controlHead]
            if !frames.isEmpty && out.count + f.encodedCount + frameOverhead > limits.maxWriteBytes { break }
            controlHead += 1
            guard encode(f, &out) else { failed = true; break }
            frames.append(f)
        }
        while !failed, dataHead < dataFrames.count {
            let f = dataFrames[dataHead]
            if !frames.isEmpty && out.count + f.encodedCount + frameOverhead > limits.maxWriteBytes { break }
            dataHead += 1
            dataBytes += f.payload.count
            guard encode(f, &out) else { failed = true; break }
            frames.append(f)
        }
        dataBacklogBytes -= dataBytes
        if failed { clearQueued() }
        compact()
        guard !frames.isEmpty else { return nil }
        writeInFlight = true
        inFlightBytes = out.count
        return (out, frames)
    }

    /// Marks the write in flight as done. Returns true when the DATA backlog has just drained to the
    /// low-water mark after a `.queuedAboveHighWater` (i.e. the caller may resume sending).
    @discardableResult
    public mutating func writeCompleted() -> Bool {
        guard writeInFlight else { return false }
        writeInFlight = false
        inFlightBytes = 0
        if aboveHighWater && dataBacklogBytes <= limits.dataLowWater {
            aboveHighWater = false
            return true
        }
        return false
    }

    /// Drops queued DATA frames whose session ID is not `keepSessionID` (all of them for nil).
    /// Returns the payload bytes discarded. Used when the RFCOMM session closes (§5.4/§9.3: the Bridge
    /// discards undelivered Host data of a closed session anyway).
    @discardableResult
    public mutating func discardData(keepingSession keepSessionID: UInt16?) -> Int {
        var kept: [BridgeFrame] = []
        var dropped = 0
        for f in dataFrames[dataHead...] {
            if let keep = keepSessionID, f.id == keep { kept.append(f) } else { dropped += f.payload.count }
        }
        dataFrames = kept
        dataHead = 0
        dataBacklogBytes -= dropped
        if aboveHighWater && dataBacklogBytes <= limits.dataLowWater { aboveHighWater = false }
        return dropped
    }

    /// Removes a request frame (command or PING with this request `id`) that is still queued, i.e. not yet
    /// handed out by `nextWrite`. Returns true when one was removed. Frames already handed out are unaffected.
    @discardableResult
    public mutating func removeQueuedRequest(id: UInt16) -> Bool {
        guard let index = control[controlHead...].firstIndex(where: {
            $0.id == id && ($0.type.isCommand || $0.type == .ping)
        }) else { return false }
        control.remove(at: index)
        return true
    }

    /// Forgets everything, including the write in flight (new TCP connection).
    public mutating func reset() {
        control.removeAll()
        controlHead = 0
        dataFrames.removeAll()
        dataHead = 0
        dataBacklogBytes = 0
        writeInFlight = false
        inFlightBytes = 0
        aboveHighWater = false
    }

    /// Removes everything queued but keeps the in-flight flag (closing: only a final frame may follow).
    public mutating func clearQueued() {
        control.removeAll()
        controlHead = 0
        dataFrames.removeAll()
        dataHead = 0
        dataBacklogBytes = 0
        aboveHighWater = false
    }

    private mutating func compact() {
        if controlHead > 64 && controlHead * 2 > control.count {
            control.removeFirst(controlHead)
            controlHead = 0
        } else if controlHead == control.count {
            control.removeAll(keepingCapacity: true)
            controlHead = 0
        }
        if dataHead > 64 && dataHead * 2 > dataFrames.count {
            dataFrames.removeFirst(dataHead)
            dataHead = 0
        } else if dataHead == dataFrames.count {
            dataFrames.removeAll(keepingCapacity: true)
            dataHead = 0
        }
    }
}
