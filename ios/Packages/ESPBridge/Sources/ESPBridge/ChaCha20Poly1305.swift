// SPDX-License-Identifier: GPL-3.0-or-later
//
// ChaCha20-Poly1305 (RFC 8439) in pure Swift: the AEAD of the session encryption (BRIDGE_PROTOCOL.md §4.6).
// Usable everywhere (Linux tests, any Apple platform) and the package's default `BridgeAEAD`; the app injects
// CryptoKit's `ChaChaPoly` on device (`CryptoKitAEAD`), which produces identical bytes.
//
// Written from the RFC text (§2.1–§2.8); the Poly1305 arithmetic is the well-known 26-bit-limb ("donna-32") form.
// Validated against RFC 8439 §2.3.2, §2.4.2, §2.5.2, §2.6.2, §2.8.2 and appendix A (ChaCha20PolyTests.swift).
//
// Side channels: no branch and no memory index depends on a key, keystream, plaintext or tag byte. The only branches
// are on lengths (public). The tag check is constant time (`constantTimeEqual`) and nothing is decrypted before it
// passed. Key material lives in local copies that are overwritten when done (best effort: Swift may copy values).
import Foundation

/// An AEAD with RFC 8439 semantics (256-bit key, 96-bit nonce, 128-bit tag): the session encryption's primitive
/// (§4.6). Implementations never log key material and never return unverified plaintext.
public protocol BridgeAEAD {
    /// AEAD_CHACHA20_POLY1305 seal: `ciphertext` has `plaintext.count` bytes, `tag` 16. nil only for invalid key /
    /// nonce sizes (32 / 12 bytes) or an implementation failure.
    func seal(key: [UInt8], nonce: [UInt8], aad: [UInt8], plaintext: [UInt8]) -> (ciphertext: [UInt8], tag: [UInt8])?
    /// Verifies `tag` over `aad` and `ciphertext` (constant time) and only then decrypts. nil = does not verify (or
    /// invalid sizes).
    func open(key: [UInt8], nonce: [UInt8], aad: [UInt8], ciphertext: [UInt8], tag: [UInt8]) -> [UInt8]?
}

// MARK: - ChaCha20 (RFC 8439 §2.1–§2.4)

public enum ChaCha20 {
    public static let keyLength = 32
    public static let nonceLength = 12
    public static let blockLength = 64
    /// "expand 32-byte k" as four little-endian words (§2.3).
    static let constants: (UInt32, UInt32, UInt32, UInt32) = (0x6170_7865, 0x3320_646e, 0x7962_2d32, 0x6b20_6574)

    /// One 64-byte keystream block (§2.3): the serialized state after 20 rounds plus the input state.
    public static func block(key: [UInt8], counter: UInt32, nonce: [UInt8]) -> [UInt8] {
        xor(key: key, counter: counter, nonce: nonce, [UInt8](repeating: 0, count: blockLength))
    }

    /// §2.4 encryption / decryption: `input` XOR the keystream that starts at block `counter`.
    /// Precondition: 32-byte key, 12-byte nonce, and the block counter must not wrap (at most 2^32 − counter blocks).
    public static func xor(key: [UInt8], counter: UInt32, nonce: [UInt8], _ input: [UInt8]) -> [UInt8] {
        precondition(key.count == keyLength && nonce.count == nonceLength, "ChaCha20: 32-byte key, 12-byte nonce")
        precondition(UInt64(input.count) <= (UInt64(UInt32.max) - UInt64(counter) + 1) * UInt64(blockLength),
                     "ChaCha20: the block counter would wrap")
        var k = littleEndianWords(key)
        let n = littleEndianWords(nonce)
        defer { for i in k.indices { k[i] = 0 } }
        var output = [UInt8](repeating: 0, count: input.count)
        input.withUnsafeBytes { inBytes in
            output.withUnsafeMutableBytes { outBytes in
                xorKeystream(key: k, counter: counter, nonce: n, input: inBytes, output: outBytes)
            }
        }
        return output
    }

    static func littleEndianWords(_ bytes: [UInt8]) -> [UInt32] {
        stride(from: 0, to: bytes.count, by: 4).map {
            UInt32(bytes[$0]) | UInt32(bytes[$0 + 1]) << 8 | UInt32(bytes[$0 + 2]) << 16 | UInt32(bytes[$0 + 3]) << 24
        }
    }

    /// The core loop: 16 state words in locals, 10 double rounds (column + diagonal quarter rounds, §2.1 / §2.3),
    /// the input state added back, then XORed into the output 8 bytes at a time (a final partial block byte-wise).
    /// All additions wrap modulo 2^32 (`&+`); rotations are `<<` / `>>` pairs on UInt32. No data-dependent branch.
    static func xorKeystream(key k: [UInt32], counter initial: UInt32, nonce n: [UInt32],
                             input: UnsafeRawBufferPointer, output: UnsafeMutableRawBufferPointer) {
        let (c0, c1, c2, c3) = constants
        let (k0, k1, k2, k3, k4, k5, k6, k7) = (k[0], k[1], k[2], k[3], k[4], k[5], k[6], k[7])
        let (n0, n1, n2) = (n[0], n[1], n[2])
        var counter = initial
        var offset = 0
        let total = input.count
        while offset < total {
            var x0 = c0, x1 = c1, x2 = c2, x3 = c3
            var x4 = k0, x5 = k1, x6 = k2, x7 = k3, x8 = k4, x9 = k5, x10 = k6, x11 = k7
            var x12 = counter, x13 = n0, x14 = n1, x15 = n2
            for _ in 0..<10 {
                // Column rounds: QR(0, 4, 8, 12), QR(1, 5, 9, 13), QR(2, 6, 10, 14), QR(3, 7, 11, 15).
                x0 = x0 &+ x4; x12 ^= x0; x12 = x12 << 16 | x12 >> 16
                x8 = x8 &+ x12; x4 ^= x8; x4 = x4 << 12 | x4 >> 20
                x0 = x0 &+ x4; x12 ^= x0; x12 = x12 << 8 | x12 >> 24
                x8 = x8 &+ x12; x4 ^= x8; x4 = x4 << 7 | x4 >> 25
                x1 = x1 &+ x5; x13 ^= x1; x13 = x13 << 16 | x13 >> 16
                x9 = x9 &+ x13; x5 ^= x9; x5 = x5 << 12 | x5 >> 20
                x1 = x1 &+ x5; x13 ^= x1; x13 = x13 << 8 | x13 >> 24
                x9 = x9 &+ x13; x5 ^= x9; x5 = x5 << 7 | x5 >> 25
                x2 = x2 &+ x6; x14 ^= x2; x14 = x14 << 16 | x14 >> 16
                x10 = x10 &+ x14; x6 ^= x10; x6 = x6 << 12 | x6 >> 20
                x2 = x2 &+ x6; x14 ^= x2; x14 = x14 << 8 | x14 >> 24
                x10 = x10 &+ x14; x6 ^= x10; x6 = x6 << 7 | x6 >> 25
                x3 = x3 &+ x7; x15 ^= x3; x15 = x15 << 16 | x15 >> 16
                x11 = x11 &+ x15; x7 ^= x11; x7 = x7 << 12 | x7 >> 20
                x3 = x3 &+ x7; x15 ^= x3; x15 = x15 << 8 | x15 >> 24
                x11 = x11 &+ x15; x7 ^= x11; x7 = x7 << 7 | x7 >> 25
                // Diagonal rounds: QR(0, 5, 10, 15), QR(1, 6, 11, 12), QR(2, 7, 8, 13), QR(3, 4, 9, 14).
                x0 = x0 &+ x5; x15 ^= x0; x15 = x15 << 16 | x15 >> 16
                x10 = x10 &+ x15; x5 ^= x10; x5 = x5 << 12 | x5 >> 20
                x0 = x0 &+ x5; x15 ^= x0; x15 = x15 << 8 | x15 >> 24
                x10 = x10 &+ x15; x5 ^= x10; x5 = x5 << 7 | x5 >> 25
                x1 = x1 &+ x6; x12 ^= x1; x12 = x12 << 16 | x12 >> 16
                x11 = x11 &+ x12; x6 ^= x11; x6 = x6 << 12 | x6 >> 20
                x1 = x1 &+ x6; x12 ^= x1; x12 = x12 << 8 | x12 >> 24
                x11 = x11 &+ x12; x6 ^= x11; x6 = x6 << 7 | x6 >> 25
                x2 = x2 &+ x7; x13 ^= x2; x13 = x13 << 16 | x13 >> 16
                x8 = x8 &+ x13; x7 ^= x8; x7 = x7 << 12 | x7 >> 20
                x2 = x2 &+ x7; x13 ^= x2; x13 = x13 << 8 | x13 >> 24
                x8 = x8 &+ x13; x7 ^= x8; x7 = x7 << 7 | x7 >> 25
                x3 = x3 &+ x4; x14 ^= x3; x14 = x14 << 16 | x14 >> 16
                x9 = x9 &+ x14; x4 ^= x9; x4 = x4 << 12 | x4 >> 20
                x3 = x3 &+ x4; x14 ^= x3; x14 = x14 << 8 | x14 >> 24
                x9 = x9 &+ x14; x4 ^= x9; x4 = x4 << 7 | x4 >> 25
            }
            // §2.3: add the input state, serialize little-endian.
            var block: (UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32,
                        UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32) = (
                (x0 &+ c0).littleEndian, (x1 &+ c1).littleEndian, (x2 &+ c2).littleEndian, (x3 &+ c3).littleEndian,
                (x4 &+ k0).littleEndian, (x5 &+ k1).littleEndian, (x6 &+ k2).littleEndian, (x7 &+ k3).littleEndian,
                (x8 &+ k4).littleEndian, (x9 &+ k5).littleEndian, (x10 &+ k6).littleEndian, (x11 &+ k7).littleEndian,
                (x12 &+ counter).littleEndian, (x13 &+ n0).littleEndian, (x14 &+ n1).littleEndian,
                (x15 &+ n2).littleEndian)
            let remaining = total - offset
            withUnsafeBytes(of: &block) { keystream in
                if remaining >= blockLength {
                    var j = 0
                    while j < blockLength {
                        let word = input.loadUnaligned(fromByteOffset: offset + j, as: UInt64.self)
                            ^ keystream.loadUnaligned(fromByteOffset: j, as: UInt64.self)
                        output.storeBytes(of: word, toByteOffset: offset + j, as: UInt64.self)
                        j += 8
                    }
                } else {
                    for j in 0..<remaining { output[offset + j] = input[offset + j] ^ keystream[j] }
                }
            }
            withUnsafeMutableBytes(of: &block) { _ = $0.initializeMemory(as: UInt8.self, repeating: 0) }
            x0 = 0; x1 = 0; x2 = 0; x3 = 0; x4 = 0; x5 = 0; x6 = 0; x7 = 0
            x8 = 0; x9 = 0; x10 = 0; x11 = 0; x12 = 0; x13 = 0; x14 = 0; x15 = 0
            counter &+= 1   // the caller's precondition keeps it from wrapping within one message
            offset += blockLength
        }
    }
}

// MARK: - Poly1305 (RFC 8439 §2.5)

/// Poly1305 one-time authenticator, streaming. Arithmetic modulo p = 2^130 − 5 in five 26-bit limbs
/// (h = h0 + h1·2^26 + h2·2^52 + h3·2^78 + h4·2^104), products in UInt64:
///
/// * r is clamped (§2.5) and split into limbs r0…r4 < 2^26; s_i = 5·r_i < 2^28.33 (because 2^130 ≡ 5 mod p, a product
///   term that lands at 2^130 or above folds back multiplied by 5).
/// * Entering a block, every h_i < 2^26 + 2^6 (after the previous carry chain); adding the message limbs (< 2^26, the
///   top one < 2^25 with the 2^24 "hibit") keeps h_i < 2^27.01.
/// * Each product h_i·r_j or h_i·s_j < 2^27.01 · 2^28.33 = 2^55.34; a column d_k sums five of them plus a carry
///   (< 2^32): d_k < 2^57.7 < 2^64, so no UInt64 overflow.
/// * Carries: d_k >> 26 < 2^32 fits a UInt32; the top carry c = d4 >> 26 < 2^29.4 (d4 has no ×5 terms), so c·5 <
///   2^31.8 and h0 + c·5 < 2^32: no UInt32 overflow in the wrap-around step.
/// * Final reduction (`finalize`): a full carry leaves h < 2^130 + small; g = h + 5 − 2^130 is computed limb-wise and
///   selected with a mask derived from g's sign bit (no branch), giving h mod p; then h + s mod 2^128.
public struct Poly1305 {
    public static let keyLength = 32
    public static let tagLength = 16
    private static let mask26: UInt32 = 0x3ff_ffff
    private static let fullBlockHibit: UInt32 = 1 << 24

    private var r0: UInt32, r1: UInt32, r2: UInt32, r3: UInt32, r4: UInt32
    private var s1: UInt32, s2: UInt32, s3: UInt32, s4: UInt32
    private var h0: UInt32 = 0, h1: UInt32 = 0, h2: UInt32 = 0, h3: UInt32 = 0, h4: UInt32 = 0
    private var pad0: UInt32, pad1: UInt32, pad2: UInt32, pad3: UInt32
    private var buffer = [UInt8](repeating: 0, count: 16)
    private var buffered = 0

    /// `key` = r (16 bytes, clamped here) || s (16 bytes). Precondition: 32 bytes.
    public init(key: [UInt8]) {
        precondition(key.count == Self.keyLength, "Poly1305: 32-byte key")
        func le32(_ i: Int) -> UInt32 {
            UInt32(key[i]) | UInt32(key[i + 1]) << 8 | UInt32(key[i + 2]) << 16 | UInt32(key[i + 3]) << 24
        }
        // Clamping r &= 0x0ffffffc0ffffffc0ffffffc0fffffff, folded into the limb masks.
        r0 = le32(0) & 0x3ff_ffff
        r1 = (le32(3) >> 2) & 0x3ff_ff03
        r2 = (le32(6) >> 4) & 0x3ff_c0ff
        r3 = (le32(9) >> 6) & 0x3f0_3fff
        r4 = (le32(12) >> 8) & 0x00f_ffff
        s1 = r1 &* 5; s2 = r2 &* 5; s3 = r3 &* 5; s4 = r4 &* 5   // < 2^28.33, no overflow
        pad0 = le32(16); pad1 = le32(20); pad2 = le32(24); pad3 = le32(28)
    }

    /// One-shot MAC (§2.5).
    public static func authenticate(key: [UInt8], message: [UInt8]) -> [UInt8] {
        var p = Poly1305(key: key)
        p.update(message)
        return p.finalize()
    }

    public mutating func update(_ bytes: [UInt8]) {
        bytes.withUnsafeBytes { update($0) }
    }

    public mutating func update(_ input: UnsafeRawBufferPointer) {
        var start = 0
        if buffered > 0 {
            let take = min(16 - buffered, input.count)
            for i in 0..<take { buffer[buffered + i] = input[i] }
            buffered += take
            start = take
            guard buffered == 16 else { return }
            let block = buffer
            block.withUnsafeBytes { processBlocks($0, hibit: Self.fullBlockHibit) }
            buffered = 0
        }
        let rest = input.count - start
        let full = rest & ~15
        if full > 0 {
            processBlocks(UnsafeRawBufferPointer(rebasing: input[start..<(start + full)]), hibit: Self.fullBlockHibit)
        }
        for i in 0..<(rest - full) { buffer[i] = input[start + full + i] }
        buffered = rest - full
    }

    /// RFC 8439 §2.8 pad16: completes a partial block with zero bytes and processes it as a full block (the AEAD's
    /// mac_data is a whole number of 16-byte blocks). Nothing when no partial block is buffered.
    public mutating func padToBlock() {
        guard buffered > 0 else { return }
        for i in buffered..<16 { buffer[i] = 0 }
        let block = buffer
        block.withUnsafeBytes { processBlocks($0, hibit: Self.fullBlockHibit) }
        buffered = 0
    }

    /// The 16-byte tag. The state (including r and s) is overwritten afterwards; do not use the value again.
    public mutating func finalize() -> [UInt8] {
        if buffered > 0 {
            // §2.5: a final partial block gets a 0x01 byte appended and no 2^128 bit.
            buffer[buffered] = 1
            for i in (buffered + 1)..<16 { buffer[i] = 0 }
            let block = buffer
            block.withUnsafeBytes { processBlocks($0, hibit: 0) }
            buffered = 0
        }
        let m = Self.mask26
        var h0 = self.h0, h1 = self.h1, h2 = self.h2, h3 = self.h3, h4 = self.h4
        // Full carry.
        var c = h1 >> 26; h1 &= m
        h2 &+= c; c = h2 >> 26; h2 &= m
        h3 &+= c; c = h3 >> 26; h3 &= m
        h4 &+= c; c = h4 >> 26; h4 &= m
        h0 &+= c &* 5; c = h0 >> 26; h0 &= m
        h1 &+= c
        // g = h + 5 − 2^130; if it did not borrow (top bit of g4 clear), h ≥ p and the result is g.
        var g0 = h0 &+ 5; c = g0 >> 26; g0 &= m
        var g1 = h1 &+ c; c = g1 >> 26; g1 &= m
        var g2 = h2 &+ c; c = g2 >> 26; g2 &= m
        var g3 = h3 &+ c; c = g3 >> 26; g3 &= m
        var g4 = h4 &+ c &- (1 << 26)
        var select = (g4 >> 31) &- 1   // all ones: take g; zero: keep h
        g0 &= select; g1 &= select; g2 &= select; g3 &= select; g4 &= select
        select = ~select
        h0 = (h0 & select) | g0
        h1 = (h1 & select) | g1
        h2 = (h2 & select) | g2
        h3 = (h3 & select) | g3
        h4 = (h4 & select) | g4
        // h mod 2^128 as four 32-bit words, then + s mod 2^128.
        let w0 = h0 | h1 << 26
        let w1 = h1 >> 6 | h2 << 20
        let w2 = h2 >> 12 | h3 << 14
        let w3 = h3 >> 18 | h4 << 8
        var f = UInt64(w0) &+ UInt64(pad0)
        let t0 = UInt32(truncatingIfNeeded: f)
        f = UInt64(w1) &+ UInt64(pad1) &+ (f >> 32)
        let t1 = UInt32(truncatingIfNeeded: f)
        f = UInt64(w2) &+ UInt64(pad2) &+ (f >> 32)
        let t2 = UInt32(truncatingIfNeeded: f)
        f = UInt64(w3) &+ UInt64(pad3) &+ (f >> 32)
        let t3 = UInt32(truncatingIfNeeded: f)
        var tag = [UInt8](repeating: 0, count: 16)
        for (i, word) in [t0, t1, t2, t3].enumerated() {
            tag[4 * i] = UInt8(truncatingIfNeeded: word)
            tag[4 * i + 1] = UInt8(truncatingIfNeeded: word >> 8)
            tag[4 * i + 2] = UInt8(truncatingIfNeeded: word >> 16)
            tag[4 * i + 3] = UInt8(truncatingIfNeeded: word >> 24)
        }
        wipe()
        return tag
    }

    private mutating func wipe() {
        r0 = 0; r1 = 0; r2 = 0; r3 = 0; r4 = 0; s1 = 0; s2 = 0; s3 = 0; s4 = 0
        h0 = 0; h1 = 0; h2 = 0; h3 = 0; h4 = 0; pad0 = 0; pad1 = 0; pad2 = 0; pad3 = 0
        for i in buffer.indices { buffer[i] = 0 }
        buffered = 0
    }

    /// Processes `input.count / 16` whole blocks: h = (h + block + hibit·2^128) · r mod p (see the type's comment for
    /// the bounds).
    private mutating func processBlocks(_ input: UnsafeRawBufferPointer, hibit: UInt32) {
        let m = Self.mask26
        let r0 = UInt64(self.r0), r1 = UInt64(self.r1), r2 = UInt64(self.r2), r3 = UInt64(self.r3), r4 = UInt64(self.r4)
        let s1 = UInt64(self.s1), s2 = UInt64(self.s2), s3 = UInt64(self.s3), s4 = UInt64(self.s4)
        var h0 = self.h0, h1 = self.h1, h2 = self.h2, h3 = self.h3, h4 = self.h4
        var i = 0
        while i + 16 <= input.count {
            let t0 = UInt32(littleEndian: input.loadUnaligned(fromByteOffset: i, as: UInt32.self))
            let t1 = UInt32(littleEndian: input.loadUnaligned(fromByteOffset: i + 4, as: UInt32.self))
            let t2 = UInt32(littleEndian: input.loadUnaligned(fromByteOffset: i + 8, as: UInt32.self))
            let t3 = UInt32(littleEndian: input.loadUnaligned(fromByteOffset: i + 12, as: UInt32.self))
            // The 128-bit block split into 26-bit limbs (bits 0–25, 26–51, 52–77, 78–103, 104–127 + hibit).
            h0 &+= t0 & m
            h1 &+= (t0 >> 26 | t1 << 6) & m
            h2 &+= (t1 >> 20 | t2 << 12) & m
            h3 &+= (t2 >> 14 | t3 << 18) & m
            h4 &+= t3 >> 8 | hibit
            let a0 = UInt64(h0), a1 = UInt64(h1), a2 = UInt64(h2), a3 = UInt64(h3), a4 = UInt64(h4)
            var d0 = a0 &* r0 &+ a1 &* s4 &+ a2 &* s3 &+ a3 &* s2 &+ a4 &* s1
            var d1 = a0 &* r1 &+ a1 &* r0 &+ a2 &* s4 &+ a3 &* s3 &+ a4 &* s2
            var d2 = a0 &* r2 &+ a1 &* r1 &+ a2 &* r0 &+ a3 &* s4 &+ a4 &* s3
            var d3 = a0 &* r3 &+ a1 &* r2 &+ a2 &* r1 &+ a3 &* r0 &+ a4 &* s4
            var d4 = a0 &* r4 &+ a1 &* r3 &+ a2 &* r2 &+ a3 &* r1 &+ a4 &* r0
            // Carry chain (the bounds above make every `&+` exact; `&` only avoids overflow checks in debug builds).
            d1 &+= d0 >> 26; h0 = UInt32(truncatingIfNeeded: d0) & m
            d2 &+= d1 >> 26; h1 = UInt32(truncatingIfNeeded: d1) & m
            d3 &+= d2 >> 26; h2 = UInt32(truncatingIfNeeded: d2) & m
            d4 &+= d3 >> 26; h3 = UInt32(truncatingIfNeeded: d3) & m
            let c = UInt32(truncatingIfNeeded: d4 >> 26); h4 = UInt32(truncatingIfNeeded: d4) & m
            h0 &+= c &* 5
            h1 &+= h0 >> 26; h0 &= m
            d0 = 0; d1 = 0; d2 = 0; d3 = 0; d4 = 0
            i += 16
        }
        self.h0 = h0; self.h1 = h1; self.h2 = h2; self.h3 = h3; self.h4 = h4
    }
}

// MARK: - AEAD (RFC 8439 §2.6, §2.8)

/// AEAD_CHACHA20_POLY1305 in pure Swift: the package's default `BridgeAEAD`.
public struct ChaCha20Poly1305: BridgeAEAD, Sendable {
    public static let keyLength = 32
    public static let nonceLength = 12
    public static let tagLength = 16

    public init() {}

    /// §2.6: the one-time Poly1305 key = the first 32 bytes of ChaCha20 block 0.
    public static func poly1305KeyGen(key: [UInt8], nonce: [UInt8]) -> [UInt8] {
        var block = ChaCha20.block(key: key, counter: 0, nonce: nonce)
        let otk = Array(block[0..<32])
        for i in block.indices { block[i] = 0 }
        return otk
    }

    public func seal(key: [UInt8], nonce: [UInt8], aad: [UInt8], plaintext: [UInt8]) -> (ciphertext: [UInt8], tag: [UInt8])? {
        guard key.count == Self.keyLength, nonce.count == Self.nonceLength,
              UInt64(plaintext.count) <= UInt64(UInt32.max) * UInt64(ChaCha20.blockLength) else { return nil }
        let ciphertext = ChaCha20.xor(key: key, counter: 1, nonce: nonce, plaintext)
        let tag = Self.tag(key: key, nonce: nonce, aad: aad, ciphertext: ciphertext)
        return (ciphertext, tag)
    }

    public func open(key: [UInt8], nonce: [UInt8], aad: [UInt8], ciphertext: [UInt8], tag: [UInt8]) -> [UInt8]? {
        guard key.count == Self.keyLength, nonce.count == Self.nonceLength, tag.count == Self.tagLength,
              UInt64(ciphertext.count) <= UInt64(UInt32.max) * UInt64(ChaCha20.blockLength) else { return nil }
        let expected = Self.tag(key: key, nonce: nonce, aad: aad, ciphertext: ciphertext)
        guard constantTimeEqual(expected, tag) else { return nil }   // verify first, decrypt only then
        return ChaCha20.xor(key: key, counter: 1, nonce: nonce, ciphertext)
    }

    /// §2.8: Poly1305 over aad || pad16 || ciphertext || pad16 || le64(aad length) || le64(ciphertext length).
    static func tag(key: [UInt8], nonce: [UInt8], aad: [UInt8], ciphertext: [UInt8]) -> [UInt8] {
        var otk = poly1305KeyGen(key: key, nonce: nonce)
        var mac = Poly1305(key: otk)
        for i in otk.indices { otk[i] = 0 }
        mac.update(aad)
        mac.padToBlock()
        mac.update(ciphertext)
        mac.padToBlock()
        var lengths = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            lengths[i] = UInt8(truncatingIfNeeded: UInt64(aad.count) >> (8 * UInt64(i)))
            lengths[8 + i] = UInt8(truncatingIfNeeded: UInt64(ciphertext.count) >> (8 * UInt64(i)))
        }
        mac.update(lengths)
        return mac.finalize()
    }
}
