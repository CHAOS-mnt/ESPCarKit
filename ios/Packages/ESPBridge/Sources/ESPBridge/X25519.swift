// SPDX-License-Identifier: GPL-3.0-or-later
//
// X25519 (RFC 7748) in pure Swift, for the §4.5 pairing key exchange on platforms without CryptoKit (Linux tests)
// and as the package's default `BridgeKeyAgreement`. The app injects a CryptoKit-backed agreement on device.
//
// Field arithmetic modulo p = 2^255 - 19 with 16 signed 64-bit limbs of 16 bits (radix 2^16), following the
// structure of TweetNaCl's public-domain `crypto_scalarmult` (Bernstein et al.): Montgomery ladder over all 255
// bits of the clamped scalar with a constant-time conditional swap, inversion by a fixed exponentiation
// (p - 2) and a constant-time final reduction. There are no branches or memory accesses that depend on secret
// data: the loops and the two `if`s in `invert` depend only on public loop indices, the scalar bit selects
// through a mask. Performance is irrelevant: one key generation and one shared secret per pairing.
//
// Key material in local arrays is overwritten before returning (best effort: Swift may have copied an array
// before; there is no guaranteed secure-zero primitive on every platform).
import Foundation

/// RFC 7748 X25519.
public enum X25519 {
    public static let keyLength = 32
    /// The u-coordinate 9 (RFC 7748 §4.1), little-endian.
    public static let basePoint: [UInt8] = [9] + [UInt8](repeating: 0, count: 31)

    public enum Error: Swift.Error, Equatable, Sendable, CustomStringConvertible {
        case invalidLength(scalar: Int, point: Int)

        public var description: String {
            switch self {
            case let .invalidLength(s, p): return "X25519 needs a 32-byte scalar and u-coordinate (got \(s) and \(p))"
            }
        }
    }

    /// X25519(k, u) (RFC 7748 §5): `scalar` is clamped, the top bit of `point` is ignored; non-canonical
    /// u-coordinates (≥ p) are accepted and reduced. Returns the 32-byte little-endian u-coordinate of the result;
    /// all zero for low-order inputs (the caller must check, §4.5 / RFC 7748 §6.1).
    public static func scalarMultiply(scalar: [UInt8], point: [UInt8]) throws -> [UInt8] {
        guard scalar.count == keyLength, point.count == keyLength else {
            throw Error.invalidLength(scalar: scalar.count, point: point.count)
        }
        return Field.scalarMult(scalar, point)
    }

    /// The public key of `privateKey`: X25519(privateKey, 9).
    public static func publicKey(privateKey: [UInt8]) throws -> [UInt8] {
        try scalarMultiply(scalar: privateKey, point: basePoint)
    }

    /// The clamped form of a scalar (RFC 7748 §5 `decodeScalar25519`), as bytes.
    public static func clamp(_ scalar: [UInt8]) -> [UInt8] {
        var z = scalar
        guard z.count == keyLength else { return z }
        z[0] &= 248
        z[31] = (z[31] & 127) | 64
        return z
    }
}

/// GF(2^255 - 19) with 16 × 16-bit limbs (TweetNaCl layout). Internal.
enum Field {
    typealias Element = [Int64]

    static func zero() -> Element { [Int64](repeating: 0, count: 16) }

    static func one() -> Element {
        var o = zero()
        o[0] = 1
        return o
    }

    /// 121665 = 0xDB41 + 1·2^16.
    static let a24: Element = [0xDB41, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]

    static func scalarMult(_ n: [UInt8], _ p: [UInt8]) -> [UInt8] {
        var z = X25519.clamp(n)
        var x = unpack(p)
        var a = one(), b = x, c = zero(), d = one()
        var e = zero(), f = zero()
        for i in stride(from: 254, through: 0, by: -1) {
            let r = Int64((z[i >> 3] >> UInt8(i & 7)) & 1)
            conditionalSwap(&a, &b, r)
            conditionalSwap(&c, &d, r)
            e = add(a, c)
            a = sub(a, c)
            c = add(b, d)
            b = sub(b, d)
            d = square(e)
            f = square(a)
            a = mul(c, a)
            c = mul(b, e)
            e = add(a, c)
            a = sub(a, c)
            b = square(a)
            c = sub(d, f)
            a = mul(c, a24)
            a = add(a, d)
            c = mul(c, a)
            a = mul(d, f)
            d = mul(b, x)
            b = square(e)
            conditionalSwap(&a, &b, r)
            conditionalSwap(&c, &d, r)
        }
        var inverse = invert(c)
        var result = mul(a, inverse)
        let out = pack(result)
        wipe(&z)
        for i in 0..<16 { x[i] = 0; a[i] = 0; b[i] = 0; c[i] = 0; d[i] = 0; e[i] = 0; f[i] = 0; inverse[i] = 0; result[i] = 0 }
        return out
    }

    static func wipe(_ bytes: inout [UInt8]) {
        for i in bytes.indices { bytes[i] = 0 }
    }

    /// Little-endian 32 bytes → limbs; the top bit is masked (RFC 7748 §5).
    static func unpack(_ n: [UInt8]) -> Element {
        var o = zero()
        for i in 0..<16 { o[i] = Int64(n[2 * i]) | (Int64(n[2 * i + 1]) << 8) }
        o[15] &= 0x7FFF
        return o
    }

    /// Fully reduced little-endian 32 bytes (constant time).
    static func pack(_ n: Element) -> [UInt8] {
        var t = n
        carry(&t)
        carry(&t)
        carry(&t)
        var m = zero()
        for _ in 0..<2 {
            m[0] = t[0] &- 0xFFED
            for i in 1..<15 {
                m[i] = t[i] &- 0xFFFF &- ((m[i - 1] >> 16) & 1)
                m[i - 1] &= 0xFFFF
            }
            m[15] = t[15] &- 0x7FFF &- ((m[14] >> 16) & 1)
            let borrow = (m[15] >> 16) & 1
            m[14] &= 0xFFFF
            conditionalSwap(&t, &m, 1 &- borrow)
        }
        var o = [UInt8](repeating: 0, count: 32)
        for i in 0..<16 {
            o[2 * i] = UInt8(truncatingIfNeeded: t[i] & 0xFF)
            o[2 * i + 1] = UInt8(truncatingIfNeeded: (t[i] >> 8) & 0xFF)
        }
        for i in 0..<16 { t[i] = 0; m[i] = 0 }
        return o
    }

    static func carry(_ o: inout Element) {
        for i in 0..<16 {
            o[i] &+= 1 << 16
            let c = o[i] >> 16
            if i < 15 {
                o[i + 1] &+= c &- 1
            } else {
                o[0] &+= 38 &* (c &- 1)
            }
            o[i] &-= c &<< 16
        }
    }

    /// Swaps `p` and `q` when `bit` is 1, leaves them when 0, without branching on `bit`.
    static func conditionalSwap(_ p: inout Element, _ q: inout Element, _ bit: Int64) {
        let mask = ~(bit &- 1)
        for i in 0..<16 {
            let t = mask & (p[i] ^ q[i])
            p[i] ^= t
            q[i] ^= t
        }
    }

    static func add(_ a: Element, _ b: Element) -> Element {
        var o = zero()
        for i in 0..<16 { o[i] = a[i] &+ b[i] }
        return o
    }

    static func sub(_ a: Element, _ b: Element) -> Element {
        var o = zero()
        for i in 0..<16 { o[i] = a[i] &- b[i] }
        return o
    }

    static func mul(_ a: Element, _ b: Element) -> Element {
        var t = [Int64](repeating: 0, count: 31)
        for i in 0..<16 {
            for j in 0..<16 { t[i + j] &+= a[i] &* b[j] }
        }
        for i in 0..<15 { t[i] &+= 38 &* t[i + 16] }
        var o = Array(t[0..<16])
        carry(&o)
        carry(&o)
        return o
    }

    static func square(_ a: Element) -> Element { mul(a, a) }

    /// a^(p - 2): the exponent's bits are public, so the two skipped multiplications are not a leak.
    static func invert(_ a: Element) -> Element {
        var c = a
        for bit in stride(from: 253, through: 0, by: -1) {
            c = square(c)
            if bit != 2 && bit != 4 { c = mul(c, a) }
        }
        return c
    }
}
