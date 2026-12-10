// SPDX-License-Identifier: GPL-3.0-or-later
//
// SHA-256 against FIPS 180-2 / NIST examples and HMAC-SHA256 against RFC 4231 §4.2–4.8.
import Foundation
import XCTest
@testable import ESPBridge

final class HMACTests: XCTestCase {
    func testSHA256FIPSExamples() {
        XCTAssertEqual(SHA256Digest.hash(Array("abc".utf8)).hex,
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(SHA256Digest.hash([UInt8]()).hex,
                       "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256Digest.hash(Array("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)).hex,
                       "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        XCTAssertEqual(SHA256Digest.hash(Array(("abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmno"
                                                + "ijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu").utf8)).hex,
                       "cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1")
    }

    func testSHA256MillionA() {
        var d = SHA256Digest()
        let chunk = [UInt8](repeating: 0x61, count: 1000)
        for _ in 0..<1000 { d.update(chunk) }
        XCTAssertEqual(d.finalize().hex, "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }

    func testSHA256PaddingBoundaries() {
        // Lengths around the 55/56/64-byte padding boundaries must hash the same incrementally and at once.
        for n in [0, 1, 54, 55, 56, 57, 63, 64, 65, 119, 120, 127, 128, 129] {
            let msg = (0..<n).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }
            var inc = SHA256Digest()
            for b in msg { inc.update([b]) }
            XCTAssertEqual(inc.finalize(), SHA256Digest.hash(msg), "length \(n)")
        }
    }

    private func hmac(_ key: [UInt8], _ data: [UInt8]) -> String {
        HMACSHA256.authenticationCode(key: key, message: data).hex
    }

    func testRFC4231() {
        // Test case 1
        XCTAssertEqual(hmac([UInt8](repeating: 0x0b, count: 20), Array("Hi There".utf8)),
                       "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7")
        // Test case 2
        XCTAssertEqual(hmac(Array("Jefe".utf8), Array("what do ya want for nothing?".utf8)),
                       "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")
        // Test case 3
        XCTAssertEqual(hmac([UInt8](repeating: 0xaa, count: 20), [UInt8](repeating: 0xdd, count: 50)),
                       "773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe")
        // Test case 4
        XCTAssertEqual(hmac(Array(1...25), [UInt8](repeating: 0xcd, count: 50)),
                       "82558a389a443c0ea4cc819899f2083a85f0faa3e578f8077a2e3ff46729665b")
        // Test case 5 (output truncated to 128 bits)
        XCTAssertEqual(String(hmac([UInt8](repeating: 0x0c, count: 20), Array("Test With Truncation".utf8)).prefix(32)),
                       "a3b6167473100ee06e0c796c2955552b")
        // Test case 6 (key larger than the block size)
        XCTAssertEqual(hmac([UInt8](repeating: 0xaa, count: 131),
                            Array("Test Using Larger Than Block-Size Key - Hash Key First".utf8)),
                       "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54")
        // Test case 7 (key and data larger than the block size)
        XCTAssertEqual(hmac([UInt8](repeating: 0xaa, count: 131),
                            Array(("This is a test using a larger than block-size key and a larger than block-size data. "
                                   + "The key needs to be hashed before being used by the HMAC algorithm.").utf8)),
                       "9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2")
    }

    func testConstantTimeEqual() {
        XCTAssertTrue(constantTimeEqual([1, 2, 3] as [UInt8], [1, 2, 3] as [UInt8]))
        XCTAssertFalse(constantTimeEqual([1, 2, 3] as [UInt8], [1, 2, 4] as [UInt8]))
        XCTAssertFalse(constantTimeEqual([0, 2, 3] as [UInt8], [1, 2, 3] as [UInt8]))
        XCTAssertFalse(constantTimeEqual([1, 2] as [UInt8], [1, 2, 3] as [UInt8]))
        XCTAssertTrue(constantTimeEqual([UInt8](), [UInt8]()))
    }

    func testMACsDependOnEveryInput() {
        let psk = BridgeAuth.pskBytes(Fixed.psk)
        let base = BridgeAuth.macHost(psk: psk, clientNonce: Fixed.clientNonce, serverNonce: Fixed.serverNonce)
        var cn = Fixed.clientNonce; cn[15] ^= 1
        var sn = Fixed.serverNonce; sn[0] ^= 1
        XCTAssertNotEqual(base, BridgeAuth.macHost(psk: psk, clientNonce: cn, serverNonce: Fixed.serverNonce))
        XCTAssertNotEqual(base, BridgeAuth.macHost(psk: psk, clientNonce: Fixed.clientNonce, serverNonce: sn))
        XCTAssertNotEqual(base, BridgeAuth.macHost(psk: BridgeAuth.pskBytes("test-psk2"), clientNonce: Fixed.clientNonce,
                                                   serverNonce: Fixed.serverNonce))
        XCTAssertNotEqual(base, BridgeAuth.macBridge(psk: psk, clientNonce: Fixed.clientNonce, serverNonce: Fixed.serverNonce))
        // Non-ASCII PSKs are their UTF-8 bytes.
        XCTAssertEqual(BridgeAuth.pskBytes("ü"), [0xC3, 0xBC])
    }
}
