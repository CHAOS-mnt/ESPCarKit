// SPDX-License-Identifier: GPL-3.0-or-later
//
// Big-endian byte writer / reader used by the message codecs (§3 "公共字段编码").
import Foundation

/// Why a message body could not be decoded.
public enum BridgeDecodeError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The body is shorter than the minimum the message (or a length-prefixed field in it) needs.
    case tooShort(BridgeMessageType, needed: Int, got: Int)
    /// A field has a value the protocol does not allow (e.g. HELLO magic).
    case invalidField(BridgeMessageType, String)

    public var description: String {
        switch self {
        case let .tooShort(type, needed, got): return "\(type.name) body too short (\(got) < \(needed) bytes)"
        case let .invalidField(type, why): return "\(type.name): \(why)"
        }
    }
}

/// Appends big-endian fields.
public struct ByteWriter {
    public private(set) var bytes: [UInt8] = []

    public init(capacity: Int = 0) { bytes.reserveCapacity(capacity) }

    public mutating func u8(_ v: UInt8) { bytes.append(v) }
    public mutating func u16(_ v: UInt16) { bytes.append(UInt8(v >> 8)); bytes.append(UInt8(v & 0xFF)) }
    public mutating func u32(_ v: UInt32) {
        bytes.append(UInt8(v >> 24)); bytes.append(UInt8((v >> 16) & 0xFF))
        bytes.append(UInt8((v >> 8) & 0xFF)); bytes.append(UInt8(v & 0xFF))
    }
    public mutating func i8(_ v: Int8) { bytes.append(UInt8(bitPattern: v)) }
    public mutating func raw<C: Sequence>(_ v: C) where C.Element == UInt8 { bytes.append(contentsOf: v) }
    /// Exactly `count` bytes: `v` truncated or zero-padded.
    public mutating func fixed<C: Collection>(_ v: C, count: Int) where C.Element == UInt8 {
        let head = Array(v.prefix(count))
        bytes.append(contentsOf: head)
        if head.count < count { bytes.append(contentsOf: repeatElement(0, count: count - head.count)) }
    }
    public mutating func zeros(_ count: Int) { bytes.append(contentsOf: repeatElement(0, count: count)) }
    public mutating func addr(_ a: BDAddr) { bytes.append(contentsOf: a.bytes) }
    public mutating func uuid(_ u: UUID) { bytes.append(contentsOf: u.bridgeBytes) }
    /// "字符串：1 字节长度 + UTF-8 字节，无终止符". Truncated to `maxBytes` (≤ 255) on a UTF-8 boundary.
    public mutating func string(_ s: String, maxBytes: Int = 255) {
        let utf8 = ByteWriter.truncatedUTF8(s, maxBytes: min(maxBytes, 255))
        bytes.append(UInt8(utf8.count))
        bytes.append(contentsOf: utf8)
    }

    /// UTF-8 bytes of `s`, cut at the last complete scalar that fits into `maxBytes`.
    public static func truncatedUTF8(_ s: String, maxBytes: Int) -> [UInt8] {
        var out: [UInt8] = []
        for scalar in s.unicodeScalars {
            let encoded = Array(String(scalar).utf8)
            if out.count + encoded.count > maxBytes { break }
            out.append(contentsOf: encoded)
        }
        return out
    }
}

/// Reads big-endian fields from a message body. Every read checks the remaining length and throws
/// `BridgeDecodeError.tooShort` with the message type; trailing bytes are simply never read (§2).
public struct ByteReader {
    public let type: BridgeMessageType
    private let bytes: [UInt8]
    public private(set) var offset: Int = 0

    public init<C: Collection>(_ bytes: C, type: BridgeMessageType) where C.Element == UInt8 {
        self.bytes = Array(bytes)
        self.type = type
    }

    public var remaining: Int { bytes.count - offset }
    public var count: Int { bytes.count }

    /// Throws unless at least `n` bytes are left.
    public func require(_ n: Int) throws {
        if remaining < n { throw BridgeDecodeError.tooShort(type, needed: offset + n, got: bytes.count) }
    }

    /// Throws unless the whole body has at least `n` bytes (the documented minimum length).
    public func requireMinimum(_ n: Int) throws {
        if bytes.count < n { throw BridgeDecodeError.tooShort(type, needed: n, got: bytes.count) }
    }

    public mutating func u8() throws -> UInt8 {
        try require(1)
        defer { offset += 1 }
        return bytes[offset]
    }

    public mutating func i8() throws -> Int8 { Int8(bitPattern: try u8()) }

    public mutating func u16() throws -> UInt16 {
        try require(2)
        defer { offset += 2 }
        return UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    public mutating func u32() throws -> UInt32 {
        try require(4)
        defer { offset += 4 }
        return UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
    }

    public mutating func raw(_ n: Int) throws -> [UInt8] {
        try require(n)
        defer { offset += n }
        return Array(bytes[offset..<offset + n])
    }

    public mutating func skip(_ n: Int) throws {
        try require(n)
        offset += n
    }

    public mutating func addr() throws -> BDAddr { BDAddr(bytes: try raw(6))! }

    public mutating func uuid() throws -> UUID { UUID(bridgeBytes: try raw(16))! }

    /// 1-byte length + UTF-8. A declared length beyond the body is "too short" (vectors
    /// `hello_name_truncated`, `error_msg_truncated`). Invalid UTF-8 is decoded leniently (U+FFFD).
    public mutating func string() throws -> String {
        let n = Int(try u8())
        return String(decoding: try raw(n), as: UTF8.self)
    }

    /// All bytes that have not been read.
    public mutating func rest() -> [UInt8] {
        defer { offset = bytes.count }
        return Array(bytes[offset...])
    }
}

extension Data {
    /// Lower-case hex without separators.
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
