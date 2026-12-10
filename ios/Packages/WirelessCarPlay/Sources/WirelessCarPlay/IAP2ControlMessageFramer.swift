// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from PlayPort protocol/src/main/java/com/shilapi/xcertplay/iap2/wire/Iap2CsmFramer.kt
import Foundation
import TDSCarKitCore

/// One complete control-session message (CSM): `40 40 | u16 length | u16 messageID | parameters`.
public struct IAP2ControlFrame: Equatable, Sendable {
    public var messageID: UInt16
    /// Encoded parameter list (everything after the 6-byte header).
    public var body: Data

    public init(messageID: UInt16, body: Data) {
        self.messageID = messageID
        self.body = body
    }

    public init(_ message: IAP2Message) throws {
        let encoded = try message.encoded()
        self.messageID = message.id
        self.body = Data(encoded.dropFirst(IAP2ControlMessageFramer.headerLength))
    }

    /// The complete encoded frame.
    public var encoded: Data {
        var data = Data([0x40, 0x40])
        let length = body.count + IAP2ControlMessageFramer.headerLength
        data.append(UInt8(truncatingIfNeeded: length >> 8)); data.append(UInt8(truncatingIfNeeded: length))
        data.append(UInt8(truncatingIfNeeded: messageID >> 8)); data.append(UInt8(truncatingIfNeeded: messageID))
        data.append(body)
        return data
    }

    /// Decodes the parameter list with TDS's `IAP2Parameter.parse`.
    public func parameters() throws -> [IAP2Parameter] { try IAP2Parameter.parse(Data(body)) }

    public func message() throws -> IAP2Message { IAP2Message(id: messageID, parameters: try parameters()) }
}

/// Stateful CSM reassembly plus the stateless send-side split (PlayPort `Iap2CsmFramer`).
///
/// Receive: tolerates arbitrary chunking, concatenated frames and garbage before `40 40`; a length
/// below 6 advances one byte and searches again. Retained data is bounded to one 65535-byte frame.
public struct IAP2ControlMessageFramer {
    public static let headerLength = 6
    public static let maximumFrameLength = 0xffff
    /// PlayPort `MAX_LINK_CHUNK_BYTES` (65535 - 10).
    public static let maximumLinkChunkLength = 65_525

    private var buffer: [UInt8] = []
    /// Bytes skipped while searching for `40 40`.
    public private(set) var discardedBytes = 0

    public init() {}

    /// Adds control-session bytes and returns every newly complete frame.
    public mutating func append(_ chunk: Data) -> [IAP2ControlFrame] {
        guard !chunk.isEmpty else { return [] }
        var frames: [IAP2ControlFrame] = []
        var remaining = chunk[...]
        while !remaining.isEmpty {
            drain(into: &frames)
            let room = Self.maximumFrameLength - buffer.count
            let count = min(room, remaining.count)
            precondition(count > 0, "CSM receive buffer could not make progress")
            buffer.append(contentsOf: remaining.prefix(count))
            remaining = remaining.dropFirst(count)
        }
        drain(into: &frames)
        return frames
    }

    private mutating func drain(into frames: inout [IAP2ControlFrame]) {
        var head = 0
        defer { if head > 0 { buffer.removeFirst(head) } }
        while true {
            while buffer.count - head >= 2 && !(buffer[head] == 0x40 && buffer[head + 1] == 0x40) {
                head += 1
                discardedBytes += 1
            }
            guard buffer.count - head >= Self.headerLength else { return }
            let length = Int(buffer[head + 2]) << 8 | Int(buffer[head + 3])
            if length < Self.headerLength {
                head += 1
                discardedBytes += 1
                continue
            }
            guard buffer.count - head >= length else { return }
            let messageID = UInt16(buffer[head + 4]) << 8 | UInt16(buffer[head + 5])
            frames.append(IAP2ControlFrame(messageID: messageID,
                                           body: Data(buffer[(head + Self.headerLength)..<(head + length)])))
            head += length
        }
    }

    /// Splits one complete CSM frame into link payloads no larger than `chunkLength`
    /// (PlayPort `splitForLink`; the link layer passes the peer's `maxPacketLength - 10`).
    public static func split(_ frame: Data, chunkLength: Int) -> [Data] {
        precondition((1...maximumLinkChunkLength).contains(chunkLength), "iAP2 link chunk size must be in 1...65525")
        let bytes = [UInt8](frame)
        precondition(bytes.count >= headerLength && bytes.count <= maximumFrameLength, "CSM frame size must be 6...65535")
        precondition(bytes[0] == 0x40 && bytes[1] == 0x40, "CSM frame must start with 0x4040")
        precondition(Int(bytes[2]) << 8 | Int(bytes[3]) == bytes.count, "CSM frame length must equal its size")
        return stride(from: 0, to: bytes.count, by: chunkLength).map { start in
            Data(bytes[start..<min(start + chunkLength, bytes.count)])
        }
    }
}
