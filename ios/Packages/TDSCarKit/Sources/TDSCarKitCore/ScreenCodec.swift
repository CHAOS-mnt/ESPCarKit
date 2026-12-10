// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition: the two video codecs of the AirPlay screen stream (type 110) and its VideoConfig record.
//
// Written for this project from the standards: NAL unit header layouts of ITU-T H.264 §7.3.1 (nal_unit_type = low 5
// bits) and ITU-T H.265 §7.3.1.2 (nal_unit_type = bits 1…6 of the first header byte), the H.265 IRAP range (types
// 16…21) and ISO/IEC 14496-15 (AVCDecoderConfigurationRecord / HEVCDecoderConfigurationRecord). Protocol facts from
// PlayPort (GPL-3.0): a VideoConfig body is an avcC or an hvcC record, possibly preceded by its four-character code,
// and frames are 4-byte length-prefixed NAL units for both codecs (protocol/.../airplay/ScreenStream.kt:13, :105-111,
// :178-195; server/.../Wire.kt:129-150). The avcC parser is the former `ScreenStream.configuration` (TDS Car Kit),
// moved here unchanged.
//
// Pure Swift (no CryptoKit), so it is tested on Linux; ScreenStream (CryptoKit) calls it.
import Foundation

/// Where `nal_unit_type` sits in the first byte of a NAL unit header.
public struct NALLayout: Equatable, Sendable {
    public let shift: UInt8
    public let mask: UInt8

    public func type(of firstByte: UInt8) -> UInt8 { (firstByte >> shift) & mask }
}

/// The codec of the screen stream, as named by its VideoConfig record. Each case carries its NAL tables.
public enum VideoStreamCodec: Equatable, Sendable {
    /// H.264 (avcC record).
    case avc
    /// H.265 (hvcC record).
    case hevc

    public var label: String {
        switch self {
        case .avc: return "H.264"
        case .hevc: return "H.265 (HEVC)"
        }
    }

    /// H.264: 1-byte header, type in bits 0…4. H.265: 2-byte header, type in bits 1…6 of the first byte.
    public var layout: NALLayout {
        switch self {
        case .avc: return NALLayout(shift: 0, mask: 0x1f)
        case .hevc: return NALLayout(shift: 1, mask: 0x3f)
        }
    }

    /// Pictures a decoder can start from. H.264: IDR (5). H.265: IRAP — BLA 16…18, IDR 19…20, CRA 21.
    public var keyFrameTypes: ClosedRange<UInt8> {
        switch self {
        case .avc: return 5...5
        case .hevc: return 16...21
        }
    }

    /// Parameter-set NAL types in the order CoreMedia takes them (H.264: SPS 7, PPS 8; H.265: VPS 32, SPS 33, PPS 34).
    public var parameterSetTypes: [UInt8] {
        switch self {
        case .avc: return [7, 8]
        case .hevc: return [32, 33, 34]
        }
    }

    public func nalType(firstByte: UInt8) -> UInt8 { layout.type(of: firstByte) }

    public func startsKeyFrame(firstByte: UInt8) -> Bool { keyFrameTypes.contains(nalType(firstByte: firstByte)) }

    public func isParameterSet(type: UInt8) -> Bool { parameterSetTypes.contains(type) }
}

/// One VideoConfig record of the screen stream: its codec and its parameter sets as Annex-B units (start code
/// 00 00 00 01 before each).
public struct VideoConfigRecord: Equatable, Sendable {
    public let codec: VideoStreamCodec
    public let annexB: Data

    /// H.264 first, exactly as before H.265 existed: every body that `avcAnnexB` accepts (the former
    /// `ScreenStream.configuration`) is H.264 with the same bytes. Only a body it rejects is read as hvcC — the bytes
    /// after an `hvcC` code when there is one, else the whole body. Neither: one error naming both codecs.
    public init(body: Data) throws {
        let avcError: Error
        do {
            annexB = try Self.avcAnnexB(body)
            codec = .avc
            return
        } catch { avcError = error }
        // The bytes after an `hvcC` code first; when that fails (or there is no code) the whole body as a bare record —
        // also when the marker bytes happen to occur inside a bare record.
        var candidates: [Data] = []
        if let marker = body.range(of: Data("hvcC".utf8)) { candidates.append(Data(body[marker.upperBound...])) }
        candidates.append(body)
        var hevcError: Error?
        for candidate in candidates {
            do {
                annexB = try Self.hevcAnnexB(candidate)
                codec = .hevc
                return
            } catch { if hevcError == nil { hevcError = error } }
        }
        throw ProtocolError.malformed("video configuration is neither H.264 (avcC) nor H.265 (hvcC): "
                                      + "\(avcError); \(hevcError!)")
    }

    /// avcC (AVCDecoderConfigurationRecord), optionally behind its `avcC` code; 4-byte NAL lengths required. The
    /// former `ScreenStream.configuration` (TDS Car Kit, adapted from PlayPort), unchanged.
    static func avcAnnexB(_ body: Data) throws -> Data {
        let data: Data
        if let marker = body.range(of: Data("avcC".utf8)) { data = Data(body[marker.upperBound...]) }
        else { data = body }
        guard data.count >= 7, data.byte(0) == 1, data.byte(4) & 3 == 3 else { throw ProtocolError.malformed("unsupported AVC configuration") }
        var offset = 6, output = Data()
        func readUnits(_ count: Int) throws {
            guard count > 0 else { throw ProtocolError.malformed("missing H.264 parameters") }
            for _ in 0..<count {
                guard offset + 2 <= data.count else { throw ProtocolError.malformed("AVC parameter length") }
                let length = Int(data.be16(offset)); offset += 2
                guard length > 0, length <= data.count - offset else { throw ProtocolError.malformed("AVC parameter body") }
                output.append(contentsOf: [0, 0, 0, 1]); output.append(data.dropFirst(offset).prefix(length)); offset += length
            }
        }
        try readUnits(Int(data.byte(5) & 31))
        guard offset < data.count else { throw ProtocolError.malformed("missing AVC PPS count") }
        let count = Int(data.byte(offset)); offset += 1; try readUnits(count)
        return output
    }

    /// Size of the fixed part of an HEVCDecoderConfigurationRecord: configurationVersion (1), profile / tier / level
    /// fields (12), min_spatial_segmentation_idc (2), parallelismType (1), chromaFormat (1), bit depths (2),
    /// avgFrameRate (2), and the byte holding constantFrameRate / numTemporalLayers / temporalIdNested /
    /// lengthSizeMinusOne (1). numOfArrays follows.
    static let hevcFixedSize = 22

    /// A bare hvcC record → its VPS / SPS / PPS units as Annex-B, in record order. Every array is walked with bounds
    /// checks; a unit goes out only when its own NAL header says VPS (32), SPS (33) or PPS (34), so SEI arrays (39 /
    /// 40) or anything else are skipped and never reach the decoder as a picture. Each unit needs at least its 2-byte
    /// header. lengthSizeMinusOne must be 3 (the frames use 4-byte lengths). All three parameter-set types must be
    /// present: CoreMedia needs them for a format.
    static func hevcAnnexB(_ record: Data) throws -> Data {
        var reader = RecordReader(bytes: record)
        let fixed = try reader.read(hevcFixedSize, "fixed part")
        guard fixed.byte(0) == 1 else { throw ProtocolError.malformed("HEVC configuration version \(fixed.byte(0))") }
        guard fixed.byte(hevcFixedSize - 1) & 0b11 == 0b11 else {
            throw ProtocolError.malformed("HEVC NAL length size is not 4 bytes")
        }
        let arrayCount = Int(try reader.read(1, "array count").byte(0))
        let wanted = VideoStreamCodec.hevc
        var output = Data()
        var seen = Set<UInt8>()
        for _ in 0..<arrayCount {
            _ = try reader.read(1, "array type")   // array_completeness / NAL_unit_type; each unit's header decides
            let unitCount = Int(try reader.read(2, "unit count").be16(0))
            for _ in 0..<unitCount {
                let length = Int(try reader.read(2, "unit length").be16(0))
                guard length >= 2 else { throw ProtocolError.malformed("HEVC configuration: unit of \(length) bytes") }
                let unit = try reader.read(length, "unit body")
                let type = wanted.nalType(firstByte: unit.byte(0))
                guard wanted.isParameterSet(type: type) else { continue }
                seen.insert(type)
                output.append(contentsOf: [0, 0, 0, 1])
                output.append(unit)
            }
        }
        let missing = wanted.parameterSetTypes.filter { !seen.contains($0) }
        guard missing.isEmpty else {
            throw ProtocolError.malformed("HEVC configuration lacks NAL types \(missing.map(String.init).joined(separator: ", "))")
        }
        return output
    }
}

/// Sequential bounded reads over a record; every read past the end throws, naming the field.
private struct RecordReader {
    let bytes: Data
    var position = 0

    mutating func read(_ count: Int, _ field: String) throws -> Data {
        guard count <= bytes.count - position else {
            throw ProtocolError.malformed("HEVC configuration truncated at \(field)")
        }
        let start = bytes.index(bytes.startIndex, offsetBy: position)
        position += count
        return Data(bytes[start..<bytes.index(start, offsetBy: count)])
    }
}
