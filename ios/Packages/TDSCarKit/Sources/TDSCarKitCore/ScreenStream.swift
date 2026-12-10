// SPDX-License-Identifier: GPL-3.0-or-later
// AirPlay screen framing adapted from PlayPort ScreenStream.kt.
// ESPCarKit: CryptoKit is Apple-only; compiled out for Linux unit tests.
#if canImport(CryptoKit)
import Foundation
import CryptoKit

public final class ScreenStream {
    private let key: SymmetricKey
    private var buffer = Data()
    private var counter: UInt64 = 0
    private var failed = false
    /// ESPCarKit: called inside `append` for every VideoConfig record with the codec it describes (PlayPort's
    /// `Listener.onCodec`), before the record's parameter sets are returned. Assumes the codec is fixed for one screen
    /// stream: the callback fires while a batch is parsed, and the units of that batch are delivered only after
    /// `append` returns, so a codec change inside a stream would reach the callback before the earlier units.
    public var onCodec: ((VideoStreamCodec) -> Void)?
    public init(secret: SymmetricKey, connectionID: UInt64) {
        key = PairVerify.derive(secret, salt: "DataStream-Salt\(connectionID)", info: "DataStream-Output-Encryption-Key")
    }
    /// Each returned access unit is Annex-B, including SPS/PPS (H.265: VPS/SPS/PPS) configuration units.
    public func append(_ bytes: Data) throws -> [Data] {
        guard !failed else { throw ProtocolError.malformed("closed video stream") }
        do {
            guard buffer.count + bytes.count <= 8 * 1024 * 1024 + 128 + 65536 else { throw ProtocolError.limitExceeded("video buffer") }
            buffer.append(bytes); var result: [Data] = []
            while buffer.count >= 128 {
                let length = (0..<4).reduce(0) { $0 | (Int(buffer.byte($1)) << ($1 * 8)) }
                guard length <= 8 * 1024 * 1024 else { throw ProtocolError.limitExceeded("video frame") }
                guard buffer.count >= 128 + length else { break }
                let header = Data(buffer.prefix(128)), body = Data(buffer.dropFirst(128).prefix(length))
                buffer = Data(buffer.dropFirst(128 + length))
                switch header.byte(4) {
                case 0:
                    guard body.count >= 16, counter < UInt64.max else { throw ProtocolError.malformed("encrypted video frame") }
                    var nonce = Data(count: 4)
                    for shift in stride(from: 0, through: 56, by: 8) { nonce.append(UInt8(truncatingIfNeeded: counter >> shift)) }
                    let box = try ChaChaPoly.SealedBox(nonce: .init(data: nonce), ciphertext: body.dropLast(16), tag: body.suffix(16))
                    let plain = try ChaChaPoly.open(box, using: key, authenticating: header)
                    counter += 1; result.append(try Self.annexB(plain))
                case 1:
                    // ESPCarKit: H.264 or H.265; the codec is reported before its parameter sets are returned.
                    let record = try VideoConfigRecord(body: body)
                    onCodec?(record.codec)
                    result.append(record.annexB)
                default: break // Timing/extension records have no picture data.
                }
            }
            return result
        } catch { failed = true; buffer = Data(); throw error }
    }
    private static func annexB(_ data: Data) throws -> Data {
        if data.starts(with: [0, 0, 0, 1]) { _ = try AnnexB.units(in: data); return data }
        var offset = 0, output = Data()
        while offset < data.count {
            guard offset + 4 <= data.count else { throw ProtocolError.malformed("video NAL length") }
            let length = Int(data.be32(offset)); offset += 4
            guard length > 0, length <= data.count - offset else { throw ProtocolError.malformed("video NAL body") }
            output.append(contentsOf: [0, 0, 0, 1]); output.append(data.dropFirst(offset).prefix(length)); offset += length
        }
        return output
    }
    /// ESPCarKit: the avcC parsing that was here moved unchanged to `VideoConfigRecord.avcAnnexB` (ScreenCodec.swift,
    /// Linux-tested); `VideoConfigRecord` adds hvcC (H.265) for bodies that are not avcC.
    static func configuration(_ body: Data) throws -> Data {
        try VideoConfigRecord(body: body).annexB
    }
}
#endif
