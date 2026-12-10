// SPDX-License-Identifier: GPL-3.0-or-later
//
// SHA-256 (FIPS 180-4) and HMAC-SHA256 (RFC 2104) in pure Swift, so the §4.3 handshake MACs can be
// computed and tested on Linux without CryptoKit. Performance is irrelevant here: two MACs per
// connection over ~60 bytes.
import Foundation

/// SHA-256 (FIPS 180-4 §6.2), incremental.
public struct SHA256Digest {
    public static let blockSize = 64
    public static let digestSize = 32

    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    private var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                               0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
    private var pending: [UInt8] = []
    private var totalLength: UInt64 = 0
    private var w = [UInt32](repeating: 0, count: 64)

    public init() { pending.reserveCapacity(Self.blockSize) }

    public mutating func update<C: Sequence>(_ bytes: C) where C.Element == UInt8 {
        for byte in bytes {
            pending.append(byte)
            totalLength &+= 1
            if pending.count == Self.blockSize {
                compress(pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
    }

    public mutating func finalize() -> [UInt8] {
        let bitLength = totalLength &* 8
        var tail: [UInt8] = [0x80]
        let padTo = (pending.count + 1) % 64 <= 56 ? 56 - (pending.count + 1) % 64 : 120 - (pending.count + 1) % 64
        tail.append(contentsOf: repeatElement(0, count: padTo))
        for shift in stride(from: 56, through: 0, by: -8) { tail.append(UInt8(truncatingIfNeeded: bitLength >> UInt64(shift))) }
        let savedLength = totalLength
        update(tail)
        totalLength = savedLength
        precondition(pending.isEmpty)
        var out: [UInt8] = []
        out.reserveCapacity(Self.digestSize)
        for word in h {
            out.append(UInt8(word >> 24)); out.append(UInt8((word >> 16) & 0xFF))
            out.append(UInt8((word >> 8) & 0xFF)); out.append(UInt8(word & 0xFF))
        }
        return out
    }

    public static func hash<C: Sequence>(_ bytes: C) -> [UInt8] where C.Element == UInt8 {
        var d = SHA256Digest()
        d.update(bytes)
        return d.finalize()
    }

    @inline(__always) private static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }

    private mutating func compress(_ block: [UInt8]) {
        for t in 0..<16 {
            w[t] = UInt32(block[4 * t]) << 24 | UInt32(block[4 * t + 1]) << 16
                | UInt32(block[4 * t + 2]) << 8 | UInt32(block[4 * t + 3])
        }
        for t in 16..<64 {
            let s0 = Self.rotr(w[t - 15], 7) ^ Self.rotr(w[t - 15], 18) ^ (w[t - 15] >> 3)
            let s1 = Self.rotr(w[t - 2], 17) ^ Self.rotr(w[t - 2], 19) ^ (w[t - 2] >> 10)
            w[t] = w[t - 16] &+ s0 &+ w[t - 7] &+ s1
        }
        var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
        for t in 0..<64 {
            let s1 = Self.rotr(e, 6) ^ Self.rotr(e, 11) ^ Self.rotr(e, 25)
            let ch = (e & f) ^ (~e & g)
            let t1 = hh &+ s1 &+ ch &+ Self.k[t] &+ w[t]
            let s0 = Self.rotr(a, 2) ^ Self.rotr(a, 13) ^ Self.rotr(a, 22)
            let maj = (a & b) ^ (a & c) ^ (b & c)
            let t2 = s0 &+ maj
            hh = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
        }
        h[0] &+= a; h[1] &+= b; h[2] &+= c; h[3] &+= d
        h[4] &+= e; h[5] &+= f; h[6] &+= g; h[7] &+= hh
    }
}

/// HMAC-SHA256 (RFC 2104 / FIPS 198-1).
public enum HMACSHA256 {
    public static func authenticationCode<K: Collection, M: Sequence>(key: K, message: M) -> [UInt8]
    where K.Element == UInt8, M.Element == UInt8 {
        var k = Array(key)
        if k.count > SHA256Digest.blockSize { k = SHA256Digest.hash(k) }
        k.append(contentsOf: repeatElement(0, count: SHA256Digest.blockSize - k.count))
        var inner = SHA256Digest()
        inner.update(k.map { $0 ^ 0x36 })
        inner.update(message)
        let innerHash = inner.finalize()
        var outer = SHA256Digest()
        outer.update(k.map { $0 ^ 0x5c })
        outer.update(innerHash)
        return outer.finalize()
    }
}

/// Compares two byte strings in time that depends only on their lengths (not on where they differ).
public func constantTimeEqual<A: Collection, B: Collection>(_ a: A, _ b: B) -> Bool
where A.Element == UInt8, B.Element == UInt8 {
    guard a.count == b.count else { return false }
    var diff: UInt8 = 0
    for (x, y) in zip(a, b) { diff |= x ^ y }
    return diff == 0
}

/// §4.3 handshake MACs.
///
///     mac_host   = HMAC-SHA256(key = PSK, msg = "EBRG1 host"   || client_nonce || server_nonce)
///     mac_bridge = HMAC-SHA256(key = PSK, msg = "EBRG1 bridge" || client_nonce || server_nonce)
///
/// `PSK` is the UTF-8 bytes of the access token string. Never log the PSK or the MACs.
public enum BridgeAuth {
    public static func pskBytes(_ psk: String) -> [UInt8] { Array(psk.utf8) }

    public static func macHost(psk: [UInt8], clientNonce: [UInt8], serverNonce: [UInt8]) -> [UInt8] {
        HMACSHA256.authenticationCode(key: psk, message: BridgeProtocol.authLabelHost + clientNonce + serverNonce)
    }

    public static func macBridge(psk: [UInt8], clientNonce: [UInt8], serverNonce: [UInt8]) -> [UInt8] {
        HMACSHA256.authenticationCode(key: psk, message: BridgeProtocol.authLabelBridge + clientNonce + serverNonce)
    }

    /// Constant-time check of a received `mac_bridge`.
    public static func verifyBridge(mac: [UInt8], psk: [UInt8], clientNonce: [UInt8], serverNonce: [UInt8]) -> Bool {
        constantTimeEqual(mac, macBridge(psk: psk, clientNonce: clientNonce, serverNonce: serverNonce))
    }

    /// Constant-time check of a received `mac_host` (Bridge side; used by the test bridge).
    public static func verifyHost(mac: [UInt8], psk: [UInt8], clientNonce: [UInt8], serverNonce: [UInt8]) -> Bool {
        constantTimeEqual(mac, macHost(psk: psk, clientNonce: clientNonce, serverNonce: serverNonce))
    }
}
