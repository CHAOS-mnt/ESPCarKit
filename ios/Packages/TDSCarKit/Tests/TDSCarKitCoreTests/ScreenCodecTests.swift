// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition: tests of ScreenCodec.swift (`VideoStreamCodec` NAL tables, `VideoConfigRecord`). Every
// fixture is assembled here: hvcC records field by field from the ISO/IEC 14496-15 layout, NAL headers from their
// type numbers, parameter-set payloads from a counter (no captured stream data).
import XCTest
@testable import TDSCarKitCore

/// One NAL unit as stored in a configuration record: the length field written before it and its bytes (the length
/// normally equals the byte count; a test may claim another).
private struct StoredUnit {
    var claimedLength: Int
    var bytes: Data
    init(_ bytes: Data) { self.bytes = bytes; claimedLength = bytes.count }
    init(claiming length: Int, _ bytes: Data) { self.bytes = bytes; claimedLength = length }
}

/// Assembles an HEVCDecoderConfigurationRecord (ISO/IEC 14496-15 §8.3.3.1).
private struct HEVCRecordBuilder {
    var configurationVersion: UInt8 = 1
    var profileIDC: UInt8 = 1          // Main
    var levelIDC: UInt8 = 120          // level 4.0 × 30
    var lengthSizeMinusOne: UInt8 = 3
    /// numOfArrays as written; nil: the real count.
    var declaredArrayCount: Int?
    var arrays: [(type: UInt8, units: [StoredUnit])] = []

    mutating func add(_ type: UInt8, _ units: [Data]) { arrays.append((type, units.map(StoredUnit.init))) }

    var fixedPart: Data {
        var out = Data()
        out.append(configurationVersion)
        out.append(profileIDC & 0x1f)                                   // profile_space 0, tier_flag 0, profile_idc
        out.appendBigEndian(UInt64(1) << (31 - UInt64(profileIDC)), bytes: 4) // compatibility flag of that profile
        out.appendBigEndian(0x9000_0000_0000, bytes: 6)                 // progressive_source, frame_only_constraint
        out.append(levelIDC)
        out.appendBigEndian(0xf000, bytes: 2)                           // reserved 1111 + min_spatial_segmentation 0
        out.append(0xfc)                                                // reserved 111111 + parallelismType 0
        out.append(0xfc | 1)                                            // reserved + chroma_format_idc 1 (4:2:0)
        out.append(0xf8)                                                // reserved + bitDepthLumaMinus8 0
        out.append(0xf8)                                                // reserved + bitDepthChromaMinus8 0
        out.appendBigEndian(0, bytes: 2)                                // avgFrameRate unspecified
        // constantFrameRate 0, numTemporalLayers 1, temporalIdNested 0, lengthSizeMinusOne.
        out.append(0 << 6 | 1 << 3 | 0 << 2 | (lengthSizeMinusOne & 3))
        precondition(out.count == VideoConfigRecord.hevcFixedSize)
        return out
    }

    var bytes: Data {
        var out = fixedPart
        out.append(UInt8(declaredArrayCount ?? arrays.count))
        for array in arrays {
            out.append(0x80 | (array.type & 0x3f))                      // array_completeness 1, reserved 0, type
            out.appendBigEndian(UInt64(array.units.count), bytes: 2)
            for unit in array.units {
                out.appendBigEndian(UInt64(unit.claimedLength), bytes: 2)
                out.append(unit.bytes)
            }
        }
        return out
    }

    /// The record behind a box header (32-bit size + `hvcC`), as a VideoConfig body may carry it.
    var boxed: Data {
        let record = bytes
        var out = Data()
        out.appendBigEndian(UInt64(8 + record.count), bytes: 4)
        out.append(contentsOf: Array("hvcC".utf8))
        out.append(record)
        return out
    }
}

private extension Data {
    mutating func appendBigEndian(_ value: UInt64, bytes: Int) {
        for index in stride(from: bytes - 1, through: 0, by: -1) { append(UInt8(truncatingIfNeeded: value >> (8 * index))) }
    }
}

/// An H.265 NAL unit: the 2-byte header for `type` (forbidden bit 0, layer 0, temporal_id_plus1 1) and `size`
/// payload bytes counting up from `seed`.
private func hevcUnit(_ type: UInt8, size: Int = 6, seed: UInt8) -> Data {
    Data([type << 1, 0x01]) + Data((0..<size).map { seed &+ UInt8(truncatingIfNeeded: $0 &* 29) })
}

/// An H.264 NAL unit: the 1-byte header (nal_ref_idc 3, `type`) and payload bytes counting up from `seed`.
private func avcUnit(_ type: UInt8, size: Int = 5, seed: UInt8) -> Data {
    Data([0x60 | type]) + Data((0..<size).map { seed &+ UInt8(truncatingIfNeeded: $0 &* 13) })
}

private func annexB(_ units: [Data]) -> Data {
    units.reduce(into: Data()) { $0.append(contentsOf: [0, 0, 0, 1]); $0.append($1) }
}

final class ScreenCodecTests: XCTestCase {
    private let vps = hevcUnit(32, size: 9, seed: 0x11)
    private let sps = hevcUnit(33, size: 14, seed: 0x52)
    private let pps = hevcUnit(34, size: 4, seed: 0x93)

    private func standardRecord() -> HEVCRecordBuilder {
        var builder = HEVCRecordBuilder()
        builder.add(32, [vps]); builder.add(33, [sps]); builder.add(34, [pps])
        return builder
    }

    /// `fragment`: part of the message the HEVC parser gives for this input.
    private func assertHEVCRejected(_ record: Data, _ message: String, fragment: String, line: UInt = #line) {
        XCTAssertThrowsError(try VideoConfigRecord.hevcAnnexB(record), message, line: line) { error in
            XCTAssertTrue("\(error)".contains(fragment), "\(message): \(error)", line: line)
        }
        XCTAssertThrowsError(try VideoConfigRecord(body: record), message, line: line) { error in
            let text = "\(error)"
            XCTAssertTrue(text.contains("avcC") && text.contains("hvcC"), "\(message): \(text)", line: line)
            XCTAssertTrue(text.contains(fragment), "\(message): \(text)", line: line)
        }
    }

    // MARK: NAL tables

    func testH264TablesSweepAll32TypesAndAllFirstBytes() {
        let codec = VideoStreamCodec.avc
        for type in UInt8(0)..<32 {
            for refIDC in UInt8(0)..<4 {
                let first = refIDC << 5 | type
                XCTAssertEqual(codec.nalType(firstByte: first), type)
                XCTAssertEqual(codec.startsKeyFrame(firstByte: first), type == 5, "type \(type)")
            }
            XCTAssertEqual(codec.isParameterSet(type: type), type == 7 || type == 8, "type \(type)")
        }
        // The rules in use before H.265 existed, for every possible first byte: `& 0x1f`, IDR 5, SPS 7 / PPS 8.
        for first in UInt8.min...UInt8.max {
            let former = first & 0x1f
            XCTAssertEqual(codec.nalType(firstByte: first), former)
            XCTAssertEqual(codec.startsKeyFrame(firstByte: first), former == 5)
            XCTAssertEqual(codec.isParameterSet(type: codec.nalType(firstByte: first)), former == 7 || former == 8)
        }
        XCTAssertEqual(codec.parameterSetTypes, [7, 8])
        XCTAssertEqual(codec.label, "H.264")
    }

    func testH265TablesSweepAll64Types() {
        let codec = VideoStreamCodec.hevc
        for type in UInt8(0)..<64 {
            // The low bit of the first header byte is nuh_layer_id's top bit; it must not change the type.
            for first in [type << 1, type << 1 | 1] {
                XCTAssertEqual(codec.nalType(firstByte: first), type)
                XCTAssertEqual(codec.startsKeyFrame(firstByte: first), (16...21).contains(type), "type \(type)")
            }
            XCTAssertEqual(codec.isParameterSet(type: type), (32...34).contains(type), "type \(type)")
        }
        XCTAssertEqual(codec.parameterSetTypes, [32, 33, 34])
        XCTAssertEqual(codec.label, "H.265 (HEVC)")
    }

    // MARK: avcC (unchanged H.264 path)

    func testAVCRecordsBareAndBoxedGiveTheirSPSAndPPS() throws {
        let spsUnit = avcUnit(7, size: 11, seed: 0x21), ppsUnit = avcUnit(8, size: 3, seed: 0x77)
        var record = Data([1, 0x4d, 0x40, 0x1f, 0xff, 0xe1])
        record.appendBigEndian(UInt64(spsUnit.count), bytes: 2); record.append(spsUnit)
        record.append(1)
        record.appendBigEndian(UInt64(ppsUnit.count), bytes: 2); record.append(ppsUnit)
        var boxed = Data(); boxed.appendBigEndian(UInt64(8 + record.count), bytes: 4)
        boxed.append(contentsOf: Array("avcC".utf8)); boxed.append(record)
        for body in [record, boxed] {
            let parsed = try VideoConfigRecord(body: body)
            XCTAssertEqual(parsed.codec, .avc)
            XCTAssertEqual(parsed.annexB, annexB([spsUnit, ppsUnit]))
            XCTAssertEqual(parsed.annexB, try VideoConfigRecord.avcAnnexB(body))
        }
    }

    func testAVCRecordsRejectedBeforeAreStillRejected() {
        let truncated = Data([1, 0, 0, 0, 0xff, 0xe1, 0, 10, 0x67])          // SPS shorter than its length
        let twoByteLengths = Data([1, 0x4d, 0x40, 0x1f, 0xfd, 0xe1, 0, 1, 0x67, 1, 0, 1, 0x68])
        let noPPSCount = Data([1, 0x4d, 0x40, 0x1f, 0xff, 0xe1, 0, 1, 0x67])
        for body in [truncated, twoByteLengths, noPPSCount] {
            XCTAssertThrowsError(try VideoConfigRecord.avcAnnexB(body))
            XCTAssertThrowsError(try VideoConfigRecord(body: body))
        }
    }

    // MARK: hvcC

    func testHEVCRecordBareAndBoxedGiveVPSSPSPPSInRecordOrder() throws {
        let builder = standardRecord()
        for body in [builder.bytes, builder.boxed] {
            let parsed = try VideoConfigRecord(body: body)
            XCTAssertEqual(parsed.codec, .hevc)
            XCTAssertEqual(parsed.annexB, annexB([vps, sps, pps]))
        }
        // Several units in one array and arrays in another order: all go out, in record order.
        var reordered = HEVCRecordBuilder()
        let secondPPS = hevcUnit(34, size: 7, seed: 0xc4)
        reordered.add(33, [sps]); reordered.add(34, [pps, secondPPS]); reordered.add(32, [vps])
        XCTAssertEqual(try VideoConfigRecord.hevcAnnexB(reordered.bytes), annexB([sps, pps, secondPPS, vps]))
    }

    func testHEVCSEIArraysAreSkipped() throws {
        var builder = HEVCRecordBuilder()
        builder.add(32, [vps])
        builder.add(39, [hevcUnit(39, size: 12, seed: 0x05), hevcUnit(39, size: 2, seed: 0x3c)]) // prefix SEI
        builder.add(33, [sps])
        builder.add(34, [pps])
        builder.add(40, [hevcUnit(40, size: 8, seed: 0xe0)])                                     // suffix SEI
        let output = try VideoConfigRecord.hevcAnnexB(builder.bytes)
        XCTAssertEqual(output, annexB([vps, sps, pps]))
        // Nothing but parameter sets reaches the decoder: no SEI-only access unit is queued as a picture.
        let types = try AnnexB.units(in: output).map { VideoStreamCodec.hevc.nalType(firstByte: $0.first!) }
        XCTAssertTrue(types.allSatisfy(VideoStreamCodec.hevc.isParameterSet(type:)), "\(types)")
    }

    func testHEVCRecordWithOnlySEIOrMissingAParameterSetIsRejected() {
        var seiOnly = HEVCRecordBuilder()
        seiOnly.add(39, [hevcUnit(39, seed: 1)]); seiOnly.add(40, [hevcUnit(40, seed: 2)])
        assertHEVCRejected(seiOnly.bytes, "SEI only", fragment: "lacks NAL types 32, 33, 34")
        for skipped in UInt8(32)...34 {
            var builder = HEVCRecordBuilder()
            for (type, unit) in [(UInt8(32), vps), (33, sps), (34, pps)] where type != skipped { builder.add(type, [unit]) }
            assertHEVCRejected(builder.bytes, "without type \(skipped)", fragment: "lacks NAL types \(skipped)")
        }
    }

    func testHEVCMalformedRecordsAreRejected() {
        let valid = standardRecord().bytes
        assertHEVCRejected(Data(), "empty input", fragment: "truncated at fixed part")
        assertHEVCRejected(valid.prefix(13), "truncated fixed part", fragment: "truncated at fixed part")
        assertHEVCRejected(valid.prefix(VideoConfigRecord.hevcFixedSize), "no numOfArrays", fragment: "truncated at array count")

        var extraArrays = standardRecord(); extraArrays.declaredArrayCount = 5
        assertHEVCRejected(extraArrays.bytes, "array count beyond the data", fragment: "truncated at array type")

        assertHEVCRejected(valid.dropLast(1), "last unit shorter than its length", fragment: "truncated at unit body")
        assertHEVCRejected(valid.dropLast(pps.count + 1), "length field cut", fragment: "truncated at unit length")

        var zeroLength = standardRecord(); zeroLength.arrays[2].units = [StoredUnit(Data())]
        assertHEVCRejected(zeroLength.bytes, "zero-length unit", fragment: "unit of 0 bytes")
        var oneByte = standardRecord(); oneByte.arrays[0].units = [StoredUnit(Data([32 << 1]))]
        assertHEVCRejected(oneByte.bytes, "unit without its 2-byte header", fragment: "unit of 1 bytes")

        var oversized = standardRecord(); oversized.arrays[1].units = [StoredUnit(claiming: 0xffff, sps)]
        assertHEVCRejected(oversized.bytes, "oversized length", fragment: "truncated at unit body")

        var oversizedSEI = standardRecord()
        oversizedSEI.arrays.insert((39, [StoredUnit(claiming: 0x7fff, hevcUnit(39, seed: 9))]), at: 1)
        assertHEVCRejected(oversizedSEI.bytes, "oversized length in a skipped array", fragment: "truncated at unit body")

        for lengthSizeMinusOne in UInt8(0)...2 {
            var builder = standardRecord(); builder.lengthSizeMinusOne = lengthSizeMinusOne
            assertHEVCRejected(builder.bytes, "lengthSizeMinusOne \(lengthSizeMinusOne)", fragment: "NAL length size is not 4 bytes")
        }

        var version0 = standardRecord(); version0.configurationVersion = 0
        assertHEVCRejected(version0.bytes, "configurationVersion 0", fragment: "configuration version 0")
    }

    func testBareRecordContainingTheMarkerBytesIsParsedWhole() throws {
        // A VPS payload that happens to contain `hvcC`: parsing after the marker fails, the whole body is the record.
        let marked = Data([32 << 1, 0x01]) + Data("xhvcCx".utf8) + Data([1, 2, 3])
        var builder = HEVCRecordBuilder()
        builder.add(32, [marked]); builder.add(33, [sps]); builder.add(34, [pps])
        let body = builder.bytes
        XCTAssertNotNil(body.range(of: Data("hvcC".utf8)))
        XCTAssertThrowsError(try VideoConfigRecord.hevcAnnexB(Data(body[body.range(of: Data("hvcC".utf8))!.upperBound...])))
        let record = try VideoConfigRecord(body: body)
        XCTAssertEqual(record.codec, .hevc)
        XCTAssertEqual(record.annexB, annexB([marked, sps, pps]))
    }

    func testBodyThatIsNeitherNamesBothCodecs() {
        XCTAssertThrowsError(try VideoConfigRecord(body: Data("not a record".utf8))) { error in
            let text = "\(error)"
            XCTAssertTrue(text.contains("H.264 (avcC)") && text.contains("H.265 (hvcC)"), text)
        }
    }
}
