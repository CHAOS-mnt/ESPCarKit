// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// `BridgeKeyAgreement` (BRIDGE_PROTOCOL.md §4.5 pairing) backed by CryptoKit's `Curve25519.KeyAgreement` (X25519,
// RFC 7748). The app injects it into `ESP32Transport` on device; the ESPBridge package's pure-Swift `X25519KeyAgreement`
// is the Linux-tested default with identical results (same RFC 7748 encoding of keys and shared secret).
//
// A fresh private key per pairing (`PrivateKey()` draws from the system's secure random generator); it lives only in
// this object until the shared secret is computed and is never logged. The shared secret is copied out of
// CryptoKit's `SharedSecret` once (the engine overwrites its copy after deriving the PSK). Low-order peer keys may make
// CryptoKit throw; the engine treats a throw like an all-zero secret (pairing aborted).
import CryptoKit
import Foundation
import ESPBridge

final class CryptoKitKeyAgreement: BridgeKeyAgreement {
    private var privateKey: Curve25519.KeyAgreement.PrivateKey?

    deinit { privateKey = nil }

    func makeEphemeralPublicKey() throws -> [UInt8] {
        let key = Curve25519.KeyAgreement.PrivateKey()
        privateKey = key
        return Array(key.publicKey.rawRepresentation)
    }

    func sharedSecret(with peerPublicKey: [UInt8]) throws -> [UInt8] {
        guard let key = privateKey else { throw BridgeKeyAgreementError.noKeyPair }
        guard peerPublicKey.count == BridgePairing.publicKeyLength else {
            throw BridgeKeyAgreementError.invalidPeerKeyLength(peerPublicKey.count)
        }
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublicKey)
        let secret = try key.sharedSecretFromKeyAgreement(with: peer)
        return secret.withUnsafeBytes { Array($0) }
    }

    func discardPrivateKey() {
        privateKey = nil
    }
}
