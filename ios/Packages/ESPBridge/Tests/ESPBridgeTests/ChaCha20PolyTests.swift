// SPDX-License-Identifier: GPL-3.0-or-later
//
// The package's pure-Swift ChaCha20-Poly1305 against RFC 8439: §2.3.2, §2.4.2, §2.5.2, §2.6.2, §2.8.2 and appendix A
// (A.1 #1–#5, A.3 #1 and #5–#11 — the Poly1305 carry / reduction edge cases —, A.4 #1, A.5). The RFC values were
// typed in (§2.x and A.5 as in the ESP32 firmware repository's tools/tests/test_encryption.py, also typed from the RFC); A.1 #2–#5 and
// A.3 #5–#11 were checked against OpenSSL (Python `cryptography` 41) before being written down here. A table of
// AEAD results from OpenSSL for many plaintext / AAD lengths (incl. 4080) adds partial-block coverage. Plus tamper
// rejection, argument checks, streaming Poly1305, and the speed of 4 KB frames (printed, debug build).
import Foundation
import XCTest
@testable import ESPBridge

final class ChaCha20PolyTests: XCTestCase {
    static let sunscreen = Array(("Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the "
        + "future, sunscreen would be it.").utf8)

    // MARK: ChaCha20

    func testBlockFunction2_3_2() {
        let out = ChaCha20.block(key: Array(0..<32), counter: 1, nonce: hexBytes("000000090000004a00000000"))
        XCTAssertEqual(out.hex, "10f1e7e4d13b5915500fdd1fa32071c4c7d1f4c733c068030422aa9ac3d46c4e"
                       + "d2826446079faa0914c2d705d98b02a2b5129cd1de164eb9cbd083e8a2503c4e")
    }

    func testBlockFunctionAppendixA1() {
        let zero = [UInt8](repeating: 0, count: 32)
        let cases: [(key: [UInt8], counter: UInt32, nonce: [UInt8], block: String)] = [
            (zero, 0, [UInt8](repeating: 0, count: 12),
             "76b8e0ada0f13d90405d6ae55386bd28bdd219b8a08ded1aa836efcc8b770dc7"
             + "da41597c5157488d7724e03fb8d84a376a43b8f41518a11cc387b669b2ee6586"),
            (zero, 1, [UInt8](repeating: 0, count: 12),
             "9f07e7be5551387a98ba977c732d080dcb0f29a048e3656912c6533e32ee7aed"
             + "29b721769ce64e43d57133b074d839d531ed1f28510afb45ace10a1f4b794d6f"),
            ([UInt8](repeating: 0, count: 31) + [1], 1, [UInt8](repeating: 0, count: 12),
             "3aeb5224ecf849929b9d828db1ced4dd832025e8018b8160b82284f3c949aa5a"
             + "8eca00bbb4a73bdad192b5c42f73f2fd4e273644c8b36125a64addeb006c13a0"),
            ([0x00, 0xff] + [UInt8](repeating: 0, count: 30), 2, [UInt8](repeating: 0, count: 12),
             "72d54dfbf12ec44b362692df94137f328fea8da73990265ec1bbbea1ae9af0ca"
             + "13b25aa26cb4a648cb9b9d1be65b2c0924a66c54d545ec1b7374f4872e99f096"),
            (zero, 0, [UInt8](repeating: 0, count: 11) + [2],
             "c2c64d378cd536374ae204b9ef933fcd1a8b2288b3dfa49672ab765b54ee27c7"
             + "8a970e0e955c14f3a88e741b97c286f75f8fc299e8148362fa198a39531bed6d"),
        ]
        for (i, c) in cases.enumerated() {
            XCTAssertEqual(ChaCha20.block(key: c.key, counter: c.counter, nonce: c.nonce).hex, c.block, "A.1 #\(i + 1)")
        }
    }

    func testEncryption2_4_2() {
        let key = [UInt8](0..<32), nonce = hexBytes("000000000000004a00000000")
        let ct = ChaCha20.xor(key: key, counter: 1, nonce: nonce, Self.sunscreen)
        XCTAssertEqual(ct.hex, "6e2e359a2568f98041ba0728dd0d6981e97e7aec1d4360c20a27afccfd9fae0bf91b65c5524733ab8f593dabcd62b357"
                       + "1639d624e65152ab8f530c359f0861d807ca0dbf500d6a6156a38e088a22b65e52bc514d16ccf806818ce91ab7793736"
                       + "5af90bbf74a35be6b40b8eedf2785e42874d")
        XCTAssertEqual(ChaCha20.xor(key: key, counter: 1, nonce: nonce, ct), Self.sunscreen)
    }

    /// The keystream is continuous across blocks and the partial last block is cut correctly, whatever the length.
    func testKeystreamPrefixConsistency() {
        let key = (0..<32).map { UInt8(truncatingIfNeeded: $0 &* 29 &+ 1) }, nonce = Array(hexBytes("0102030405060708090a0b0c"))
        let full = ChaCha20.xor(key: key, counter: 7, nonce: nonce, [UInt8](repeating: 0, count: 300))
        for n in [0, 1, 7, 8, 9, 63, 64, 65, 127, 128, 129, 255, 299] {
            XCTAssertEqual(ChaCha20.xor(key: key, counter: 7, nonce: nonce, [UInt8](repeating: 0, count: n)),
                           Array(full.prefix(n)), "length \(n)")
        }
        XCTAssertEqual(Array(full[64..<128]), ChaCha20.block(key: key, counter: 8, nonce: nonce))
    }

    // MARK: Poly1305

    func testPoly1305_2_5_2() {
        let tag = Poly1305.authenticate(key: hexBytes("85d6be7857556d337f4452fe42d506a80103808afb0db2fd4abff6af4149f51b"),
                                        message: Array("Cryptographic Forum Research Group".utf8))
        XCTAssertEqual(tag.hex, "a8061dc1305136c6c22b8baf0c0127a9")
    }

    /// A.3: #1 (all zero) and the edge cases #5–#11, which exercise the limb carries and the final reduction mod p.
    func testPoly1305AppendixA3() {
        let z15 = [UInt8](repeating: 0, count: 15)
        let r1: [UInt8] = [1] + z15, r2: [UInt8] = [2] + z15, s0 = [UInt8](repeating: 0, count: 16)
        let ff16 = [UInt8](repeating: 0xff, count: 16)
        let r10 = hexBytes("0100000000000000040000000000000000000000000000000000000000000000")
        let cases: [(String, [UInt8], [UInt8], String)] = [
            ("#1", [UInt8](repeating: 0, count: 32), [UInt8](repeating: 0, count: 64), "00000000000000000000000000000000"),
            ("#5", r2 + s0, ff16, "03000000000000000000000000000000"),
            ("#6", r2 + ff16, [2] + z15, "03000000000000000000000000000000"),
            ("#7", r1 + s0, ff16 + [0xf0] + [UInt8](repeating: 0xff, count: 15) + [0x11] + z15,
             "05000000000000000000000000000000"),
            ("#8", r1 + s0, ff16 + [0xfb] + [UInt8](repeating: 0xfe, count: 15) + [UInt8](repeating: 1, count: 16),
             "00000000000000000000000000000000"),
            ("#9", r2 + s0, [0xfd] + [UInt8](repeating: 0xff, count: 15), "faffffffffffffffffffffffffffffff"),
            ("#10", r10, hexBytes("e33594d7505e43b900000000000000003394d7505e4379cd01000000000000000000000000000000"
                                  + "000000000000000001000000000000000000000000000000"),
             "14000000000000005500000000000000"),
            ("#11", r10, hexBytes("e33594d7505e43b900000000000000003394d7505e4379cd0100000000000000"
                                  + "00000000000000000000000000000000"),
             "13000000000000000000000000000000"),
        ]
        for (name, key, message, tag) in cases {
            XCTAssertEqual(Poly1305.authenticate(key: key, message: message).hex, tag, "A.3 \(name)")
        }
    }

    /// Feeding the message in arbitrary pieces gives the same tag as one update.
    func testPoly1305StreamingMatchesOneShot() {
        let key = hexBytes("85d6be7857556d337f4452fe42d506a80103808afb0db2fd4abff6af4149f51b")
        let message = (0..<200).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) }
        let expected = Poly1305.authenticate(key: key, message: message)
        for pieces in [[1], [15, 1], [16], [17], [3, 5, 7, 11, 13], [33, 1, 31], [200]] {
            var p = Poly1305(key: key)
            var offset = 0, i = 0
            while offset < message.count {
                let n = min(pieces[i % pieces.count], message.count - offset)
                p.update(Array(message[offset..<(offset + n)]))
                offset += n
                i += 1
            }
            XCTAssertEqual(p.finalize(), expected, "pieces \(pieces)")
        }
    }

    // MARK: AEAD

    func testPoly1305KeyGeneration2_6_2AndA4() {
        XCTAssertEqual(ChaCha20Poly1305.poly1305KeyGen(key: Array(0x80...0x9f), nonce: hexBytes("000000000001020304050607")).hex,
                       "8ad5a08b905f81cc815040274ab29471a833b637e3fd0da508dbb8e2fdd1a646")
        XCTAssertEqual(ChaCha20Poly1305.poly1305KeyGen(key: [UInt8](repeating: 0, count: 32),
                                                       nonce: [UInt8](repeating: 0, count: 12)).hex,
                       "76b8e0ada0f13d90405d6ae55386bd28bdd219b8a08ded1aa836efcc8b770dc7", "A.4 #1")
    }

    static let aeadKey = [UInt8](0x80...0x9f)
    static let aeadNonce = hexBytes("070000004041424344454647")
    static let aeadAAD = hexBytes("50515253c0c1c2c3c4c5c6c7")
    static let aeadCiphertext = "d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d63dbea45e8ca9671282fafb69da92728b"
        + "1a71de0a9e060b2905d6a5b67ecd3b3692ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc"
        + "3ff4def08e4b7a9de576d26586cec64b6116"
    static let aeadTag = "1ae10b594f09e26a7e902ecbd0600691"

    func testAEAD2_8_2() throws {
        let aead = ChaCha20Poly1305()
        let sealed = try XCTUnwrap(aead.seal(key: Self.aeadKey, nonce: Self.aeadNonce, aad: Self.aeadAAD, plaintext: Self.sunscreen))
        XCTAssertEqual(sealed.ciphertext.hex, Self.aeadCiphertext)
        XCTAssertEqual(sealed.tag.hex, Self.aeadTag)
        XCTAssertEqual(aead.open(key: Self.aeadKey, nonce: Self.aeadNonce, aad: Self.aeadAAD,
                                 ciphertext: sealed.ciphertext, tag: sealed.tag), Self.sunscreen)
    }

    func testAEADDecryptionAppendixA5() throws {
        let key = hexBytes("1c9240a5eb55d38af333888604f6b5f0473917c1402b80099dca5cbc207075c0")
        let nonce = hexBytes("000000000102030405060708")
        let aad = hexBytes("f33388860000000000004e91")
        let ct = hexBytes("64a0861575861af460f062c79be643bd5e805cfd345cf389f108670ac76c8cb24c6cfc18755d43eea09ee94e382d26b0"
            + "bdb7b73c321b0100d4f03b7f355894cf332f830e710b97ce98c8a84abd0b948114ad176e008d33bd60f982b1ff37c855"
            + "9797a06ef4f0ef61c186324e2b3506383606907b6a7c02b0f9f6157b53c867e4b9166c767b804d46a59b5216cde7a4e9"
            + "9040c5a40433225ee282a1b0a06c523eaf4534d7f83fa1155b0047718cbc546a0d072b04b3564eea1b422273f548271a"
            + "0bb2316053fa76991955ebd63159434ecebb4e466dae5a1073a6727627097a1049e617d91d361094fa68f0ff77987130"
            + "305beaba2eda04df997b714d6c6f2c29a6ad5cb4022b02709b")
        let tag = hexBytes("eead9d67890cbb22392336fea1851f38")
        let expected = Array(("Internet-Drafts are draft documents valid for a maximum of six months and may be updated, "
            + "replaced, or obsoleted by other documents at any time. It is inappropriate to use Internet-Drafts as "
            + "reference material or to cite them other than as /\u{201C}work in progress./\u{201D}").utf8)
        let aead = ChaCha20Poly1305()
        XCTAssertEqual(aead.open(key: key, nonce: nonce, aad: aad, ciphertext: ct, tag: tag), expected)
        let sealed = try XCTUnwrap(aead.seal(key: key, nonce: nonce, aad: aad, plaintext: expected))
        XCTAssertEqual(sealed.ciphertext, ct)
        XCTAssertEqual(sealed.tag, tag)
    }

    /// Every modification of ciphertext, tag, AAD or nonce is rejected; nothing is returned.
    func testAEADRejectsModifications() {
        let aead = ChaCha20Poly1305()
        let ct = hexBytes(Self.aeadCiphertext), tag = hexBytes(Self.aeadTag)
        for i in [0, ct.count / 2, ct.count - 1] {
            var bad = ct
            bad[i] ^= 0x01
            XCTAssertNil(aead.open(key: Self.aeadKey, nonce: Self.aeadNonce, aad: Self.aeadAAD, ciphertext: bad, tag: tag))
        }
        for i in [0, 7, 15] {
            var bad = tag
            bad[i] ^= 0x80
            XCTAssertNil(aead.open(key: Self.aeadKey, nonce: Self.aeadNonce, aad: Self.aeadAAD, ciphertext: ct, tag: bad))
        }
        var aad = Self.aeadAAD
        aad[aad.count - 1] ^= 1
        XCTAssertNil(aead.open(key: Self.aeadKey, nonce: Self.aeadNonce, aad: aad, ciphertext: ct, tag: tag))
        XCTAssertNil(aead.open(key: Self.aeadKey, nonce: Self.aeadNonce, aad: Self.aeadAAD + [0], ciphertext: ct, tag: tag))
        XCTAssertNil(aead.open(key: Self.aeadKey, nonce: hexBytes("070000004041424344454648"), aad: Self.aeadAAD,
                               ciphertext: ct, tag: tag))
        XCTAssertNil(aead.open(key: Self.aeadKey, nonce: Self.aeadNonce, aad: Self.aeadAAD, ciphertext: Array(ct.dropLast()),
                               tag: tag))
        XCTAssertNil(aead.open(key: Self.aeadKey, nonce: Self.aeadNonce, aad: Self.aeadAAD, ciphertext: ct,
                               tag: Array(tag.dropLast())))
    }

    func testEmptyPlaintextAndArgumentChecks() throws {
        let aead = ChaCha20Poly1305()
        let zero32 = [UInt8](repeating: 0, count: 32), zero12 = [UInt8](repeating: 0, count: 12)
        let sealed = try XCTUnwrap(aead.seal(key: zero32, nonce: zero12, aad: [], plaintext: []))
        XCTAssertTrue(sealed.ciphertext.isEmpty)
        XCTAssertEqual(sealed.tag.count, 16)
        XCTAssertEqual(aead.open(key: zero32, nonce: zero12, aad: [], ciphertext: [], tag: sealed.tag), [])
        XCTAssertNil(aead.seal(key: Array(zero32.dropLast()), nonce: zero12, aad: [], plaintext: [1]))
        XCTAssertNil(aead.seal(key: zero32, nonce: Array(zero12.prefix(8)), aad: [], plaintext: [1]))
        XCTAssertNil(aead.open(key: zero32, nonce: zero12, aad: [], ciphertext: [], tag: [UInt8](repeating: 0, count: 15)))
    }

    /// OpenSSL (Python `cryptography` 41, ChaCha20Poly1305) for patterned inputs of many lengths: key byte j =
    /// (7j + 3 + n), nonce byte j = (11j + 5 + a), AAD byte j = (13j + 1), plaintext byte j = (31j + 7), all mod 256;
    /// n = plaintext length, a = AAD length. The ciphertext is compared by its SHA-256.
    func testAEADAgainstOpenSSLForManyLengths() throws {
        func pattern(_ n: Int, _ mul: Int, _ add: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: $0 * mul + add) } }
        let table: [(Int, Int, String, String)] = [
            (0, 0, "8dda000cf4057e4b5850f2226b360ac1", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
            (1, 0, "1af9e1518786ba0f5abd1ee041f4f26e", "f67ab10ad4e4c53121b6a5fe4da9c10ddee905b978d3788d2723d7bfacbe28a9"),
            (15, 3, "10c613d5292a75bcebde173f1b02c9da", "76bf857f79f75b5e16ab3f858bfcd055e4fab826cfae17b95bb442cf24f3909f"),
            (16, 16, "4c1200d47ebc79c8d5b90226480e4d02", "13401d22628b0c755b946011aa9bd803624cce1772657ed0d5f346204e2eacbb"),
            (17, 12, "fd93bf0f21b35b0000ef9258e793ffd2", "88c6e480a220888c44f83a1ead81b3e0db3120db1a6bae921567d1c24e29e566"),
            (63, 0, "4875b06bb0dad5a32510f2c09a7e2e44", "5f7aeaf3aa9425a3437a2771633dc9e027e7e2461f76ff1933ceef59ae252562"),
            (64, 8, "e6afb8cf0b48c96b6d41f538de1f33e3", "3aefa927be5d60839914aa460c7b8c6a6481bec180227aea620f42bbe7c93628"),
            (65, 1, "643dead583dffcea74eb8f9acf957533", "a7d23ccb57fe2ac7f2e7a08d83fea05ff5521e15586a6f6c5aace4bca8f8c0ce"),
            (127, 20, "6517e6467af700fd6c6d323bf3e083e7", "72224dba9f31e00d0bdad130f9954c4740f713b84951ada03c23c920e2887184"),
            (128, 13, "494d370b8c72045638111c009ff7264f", "597ab7388aab1d5e0454ba50b6c04aa24881850201b1b5b317eeed689605d77c"),
            (129, 0, "60fa508402852f7edc10bfc92cbc775d", "466e7359bc82e083e870774cbcc8df699b3ffdeb0c2d701dc16e7cf85039a336"),
            (1000, 8, "17911775d804f8533ed2957ce477276b", "97a3986e37dfd1936e977e58ce020e5efc6da3ef7de1579f1d36b05f3da4bf4d"),
            (4080, 8, "64ab792c0c735be96f5e3fb0ab5fc586", "592a512c6c82b5eb36816b693fd47ad9fb9c1b9cf097e3039aa5d0c54ee368f3"),
        ]
        let aead = ChaCha20Poly1305()
        for (n, a, tag, ctHash) in table {
            let key = pattern(32, 7, 3 + n), nonce = pattern(12, 11, 5 + a), aad = pattern(a, 13, 1), pt = pattern(n, 31, 7)
            let sealed = try XCTUnwrap(aead.seal(key: key, nonce: nonce, aad: aad, plaintext: pt), "n \(n)")
            XCTAssertEqual(sealed.tag.hex, tag, "tag, n \(n) a \(a)")
            XCTAssertEqual(SHA256Digest.hash(sealed.ciphertext).hex, ctHash, "ciphertext, n \(n) a \(a)")
            XCTAssertEqual(aead.open(key: key, nonce: nonce, aad: aad, ciphertext: sealed.ciphertext, tag: sealed.tag), pt)
        }
    }

    // MARK: Speed

    /// Seal + open of 4080-byte frames (the encrypted session's largest DATA). Prints MB/s of this build (the tests run
    /// as a debug build); the bound only catches a pathological regression. On device the app uses CryptoKit.
    func testThroughputOf4KBFrames() throws {
        let aead = ChaCha20Poly1305()
        let key = (0..<32).map { UInt8($0) }
        let payload = [UInt8](repeating: 0x5a, count: BridgeSessionEncryption.maxPlaintextPayload)
        let aad = [UInt8](repeating: 0x45, count: 8)
        let frames = 64
        let start = DispatchTime.now().uptimeNanoseconds
        for i in 0..<frames {
            let nonce = BridgeSessionEncryption.nonce(counter: UInt64(i))
            let sealed = try XCTUnwrap(aead.seal(key: key, nonce: nonce, aad: aad, plaintext: payload))
            XCTAssertNotNil(aead.open(key: key, nonce: nonce, aad: aad, ciphertext: sealed.ciphertext, tag: sealed.tag))
        }
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        let megabytes = Double(frames * payload.count) / 1_000_000
        let rate = megabytes / seconds   // each byte sealed once and opened once
        print(String(format: "ChaCha20-Poly1305 (pure Swift, this build): %.2f MB/s seal+open, %.2f ms per 4080-byte frame",
                     rate, seconds * 1000 / Double(frames)))
        XCTAssertGreaterThan(rate, 0.2, "pathologically slow")
    }
}
