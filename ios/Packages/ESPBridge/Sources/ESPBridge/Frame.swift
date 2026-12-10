// SPDX-License-Identifier: GPL-3.0-or-later
//
// §2 frame format: 8-byte header ('E' 'B', type, flags, id BE, length BE) + `length` bytes payload.
import Foundation

/// One frame on the wire.
public struct BridgeFrame: Equatable, Sendable, CustomStringConvertible {
    public var type: BridgeMessageType
    /// v1: reserved; sent as 0, ignored on receipt.
    public var flags: UInt8
    /// Request ID (commands / RESPONSE / PING / PONG), Session ID (DATA), otherwise 0.
    public var id: UInt16
    public var payload: Data

    public init(type: BridgeMessageType, id: UInt16 = 0, payload: Data = Data(), flags: UInt8 = 0) {
        self.type = type
        self.id = id
        self.payload = payload
        self.flags = flags
    }

    /// Header + payload. Precondition: `payload.count <= MAX_PAYLOAD` (the engine never builds larger frames).
    public func encoded() -> Data {
        precondition(payload.count <= BridgeProtocol.maxPayload, "payload exceeds MAX_PAYLOAD")
        var out = Data(capacity: BridgeProtocol.headerSize + payload.count)
        BridgeFrame.appendHeader(to: &out, type: type, flags: flags, id: id, length: UInt16(payload.count))
        out.append(payload)
        return out
    }

    /// Appends the encoded frame to `buffer` (avoids an intermediate copy when coalescing writes).
    public func append(to buffer: inout Data) {
        precondition(payload.count <= BridgeProtocol.maxPayload, "payload exceeds MAX_PAYLOAD")
        BridgeFrame.appendHeader(to: &buffer, type: type, flags: flags, id: id, length: UInt16(payload.count))
        buffer.append(payload)
    }

    public var encodedCount: Int { BridgeProtocol.headerSize + payload.count }

    static func appendHeader(to out: inout Data, type: BridgeMessageType, flags: UInt8, id: UInt16, length: UInt16) {
        out.append(contentsOf: [BridgeProtocol.frameMagic0, BridgeProtocol.frameMagic1, type.rawValue, flags,
                                UInt8(id >> 8), UInt8(id & 0xFF), UInt8(length >> 8), UInt8(length & 0xFF)])
    }

    /// Log-safe description: type, id, length. Never the payload (it can carry iAP2 or MACs).
    public var description: String { "\(type.name) id=\(id) len=\(payload.count)" }
}

/// Fatal framing errors (§2). The stream has lost sync: no resynchronisation, close the connection.
public enum BridgeFramingError: Error, Equatable, Sendable, CustomStringConvertible {
    /// First two bytes of a header are not 'E' 'B'.
    case badMagic(UInt8, UInt8?)
    /// `length > MAX_PAYLOAD`.
    case frameTooLarge(length: Int)

    public var code: BridgeErrorCode {
        switch self {
        case .badMagic: return .badMagic
        case .frameTooLarge: return .frameTooLarge
        }
    }

    public var description: String {
        switch self {
        case let .badMagic(b0, b1):
            return String(format: "BAD_MAGIC (%02x %@)", b0, b1.map { String(format: "%02x", $0) } ?? "--")
        case let .frameTooLarge(length): return "FRAME_TOO_LARGE (length \(length) > \(BridgeProtocol.maxPayload))"
        }
    }
}

/// Incremental frame decoder for an arbitrarily split / coalesced TCP byte stream.
///
/// - Buffering is bounded: `feed` consumes its input completely, so at most one incomplete frame
///   (≤ 8 + MAX_PAYLOAD bytes) is ever kept between calls.
/// - Errors are detected as early as possible (a wrong first byte is BAD_MAGIC immediately) and are
///   sticky: after an error every later `feed` reports the same error and yields no frames.
/// - The decoder does not interpret types: unknown types are returned like any other frame and are
///   skipped by `length` (§2 forward compatibility) by the caller.
public struct BridgeFrameDecoder {
    public struct Output: Equatable {
        /// Complete frames, in stream order, decoded before `error` (if any).
        public var frames: [BridgeFrame]
        public var error: BridgeFramingError?
    }

    public let maxPayload: Int
    private var buffer: [UInt8] = []
    public private(set) var error: BridgeFramingError?

    /// `maxPayload` defaults to MAX_PAYLOAD (4096); larger values are clamped (the header limit is fixed).
    public init(maxPayload: Int = BridgeProtocol.maxPayload) {
        self.maxPayload = min(max(0, maxPayload), BridgeProtocol.maxPayload)
        buffer.reserveCapacity(BridgeProtocol.headerSize + self.maxPayload)
    }

    /// Bytes of the current incomplete frame (never more than 8 + maxPayload).
    public var bufferedByteCount: Int { buffer.count }

    public mutating func feed(_ data: Data) -> Output { feed(bytes: data) }

    public mutating func feed<C: Collection>(bytes data: C) -> Output where C.Element == UInt8 {
        if let error { return Output(frames: [], error: error) }
        var frames: [BridgeFrame] = []
        var input = data[...]
        while true {
            // Fill the header first, validating the magic byte by byte.
            if buffer.count < BridgeProtocol.headerSize {
                let take = min(BridgeProtocol.headerSize - buffer.count, input.count)
                buffer.append(contentsOf: input.prefix(take))
                input = input.dropFirst(take)
                if let failure = checkPartialHeader() {
                    error = failure
                    buffer.removeAll()
                    return Output(frames: frames, error: failure)
                }
                if buffer.count < BridgeProtocol.headerSize { return Output(frames: frames, error: nil) }
            }
            let length = Int(buffer[6]) << 8 | Int(buffer[7])
            let needed = BridgeProtocol.headerSize + length - buffer.count
            if needed > 0 {
                let take = min(needed, input.count)
                buffer.append(contentsOf: input.prefix(take))
                input = input.dropFirst(take)
                if take < needed { return Output(frames: frames, error: nil) }
            }
            let id = UInt16(buffer[4]) << 8 | UInt16(buffer[5])
            frames.append(BridgeFrame(type: BridgeMessageType(buffer[2]), id: id,
                                      payload: Data(buffer[BridgeProtocol.headerSize...]), flags: buffer[3]))
            buffer.removeAll(keepingCapacity: true)
            if input.isEmpty { return Output(frames: frames, error: nil) }
        }
    }

    private func checkPartialHeader() -> BridgeFramingError? {
        if buffer.count >= 1, buffer[0] != BridgeProtocol.frameMagic0 {
            return .badMagic(buffer[0], buffer.count >= 2 ? buffer[1] : nil)
        }
        if buffer.count >= 2, buffer[1] != BridgeProtocol.frameMagic1 { return .badMagic(buffer[0], buffer[1]) }
        if buffer.count >= BridgeProtocol.headerSize {
            let length = Int(buffer[6]) << 8 | Int(buffer[7])
            if length > maxPayload { return .frameTooLarge(length: length) }
        }
        return nil
    }

    /// Forget buffered bytes and any error (used when a new TCP connection starts).
    public mutating func reset() {
        buffer.removeAll(keepingCapacity: true)
        error = nil
    }
}
