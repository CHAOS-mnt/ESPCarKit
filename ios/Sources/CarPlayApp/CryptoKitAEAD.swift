// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// `BridgeAEAD` (BRIDGE_PROTOCOL.md §4.6 session encryption) backed by CryptoKit's `ChaChaPoly` (ChaCha20-Poly1305,
// RFC 8439). The app injects it into `ESP32Transport` on device (like `CryptoKitKeyAgreement` for pairing); the
// ESPBridge package's pure-Swift `ChaCha20Poly1305` is the Linux-tested default with identical results.
//
// Wire format per §12 of the spec: the frame carries `.ciphertext + .tag`, never `.combined` (which prepends the
// nonce); the nonce is not transmitted (4 zero bytes || the 64-bit frame counter, built by the engine). Opening uses
// `SealedBox(nonce:ciphertext:tag:)`; CryptoKit verifies the tag (constant time) before returning plaintext.
//
// Keys arrive as byte arrays from the engine and are wrapped in a `SymmetricKey` per call (CryptoKit zeroes its
// storage when released); nothing is logged.
import CryptoKit
import Foundation
import ESPBridge

struct CryptoKitAEAD: BridgeAEAD {
    func seal(key: [UInt8], nonce: [UInt8], aad: [UInt8], plaintext: [UInt8]) -> (ciphertext: [UInt8], tag: [UInt8])? {
        guard key.count == 32, let nonce = try? ChaChaPoly.Nonce(data: nonce) else { return nil }
        guard let box = try? ChaChaPoly.seal(plaintext, using: SymmetricKey(data: key), nonce: nonce,
                                             authenticating: aad) else { return nil }
        return (Array(box.ciphertext), Array(box.tag))
    }

    func open(key: [UInt8], nonce: [UInt8], aad: [UInt8], ciphertext: [UInt8], tag: [UInt8]) -> [UInt8]? {
        guard key.count == 32, tag.count == 16, let nonce = try? ChaChaPoly.Nonce(data: nonce),
              let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag),
              let plaintext = try? ChaChaPoly.open(box, using: SymmetricKey(data: key), authenticating: aad)
        else { return nil }
        return Array(plaintext)
    }
}
