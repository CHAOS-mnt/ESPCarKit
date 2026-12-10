// SPDX-License-Identifier: GPL-3.0-or-later
//
// BLE bearer (BRIDGE_PROTOCOL.md §14): the §14.2 bridge info characteristic and bridge selection.
import Foundation
import XCTest
@testable import ESPBridge

final class BLEBearerTests: XCTestCase {
    private let addrA = BDAddr(string: "24:6F:28:AA:BB:CC")!
    private let addrB = BDAddr(string: "24:6F:28:11:22:33")!

    private func value(psm: UInt16 = 0x0081, min: UInt8 = 1, max: UInt8 = 1, addr: BDAddr? = nil,
                       trailing: [UInt8] = []) -> [UInt8] {
        [UInt8(psm >> 8), UInt8(psm & 0xFF), min, max] + (addr ?? addrA).bytes + trailing
    }

    func testUUIDsMatchSpec() {
        XCTAssertEqual(BridgeBLE.serviceUUID.uuidString, "8D0801BF-89A2-4607-B50C-B31A079D4CA0")
        XCTAssertEqual(BridgeBLE.infoCharacteristicUUID.uuidString, "73BF7217-85BD-4B6E-AA27-17CFC068F17E")
        XCTAssertLessThan(0, BridgeBLE.channelOpenWindow)
    }

    func testParsesFirmwareDefault() throws {
        let info = try BridgeBLEAdvertisedInfo(parsing: [0x00, 0x81, 0x01, 0x01, 0x24, 0x6F, 0x28, 0xAA, 0xBB, 0xCC])
        XCTAssertEqual(info, BridgeBLEAdvertisedInfo(psm: 0x0081, versionMin: 1, versionMax: 1, localAddress: addrA))
        XCTAssertEqual(info.versions, 1...1)
        XCTAssertEqual(info.description, "PSM 0x0081, versions 1…1, address 24:6F:28:AA:BB:CC")
    }

    func testPSMIsBigEndian() throws {
        XCTAssertEqual(try BridgeBLEAdvertisedInfo(parsing: value(psm: 0x00F0)).psm, 0x00F0)
        XCTAssertThrowsError(try BridgeBLEAdvertisedInfo(parsing: [0x81, 0x00, 1, 1] + addrA.bytes)) {
            XCTAssertEqual($0 as? BridgeBLEAdvertisedInfo.ParseError, .psmOutOfRange(0x8100), "little-endian read would be 0x0081")
        }
    }

    func testIgnoresTrailingBytesAndAcceptsSlices() throws {
        // Byte 10 is the optional flags byte since the pairing addition (§14.2, see testFlagsByte); bytes after it are
        // ignored.
        let long = value(trailing: [0xDE, 0xAD, 0xBE, 0xEF])
        var withoutFlags = try BridgeBLEAdvertisedInfo(parsing: long)
        XCTAssertEqual(withoutFlags.pairingOpen, false, "0xDE: bit0 clear")
        withoutFlags.pairingOpen = nil
        XCTAssertEqual(withoutFlags, try BridgeBLEAdvertisedInfo(parsing: value()))
        XCTAssertEqual(try BridgeBLEAdvertisedInfo(parsing: value(trailing: [0x01, 0xBE, 0xEF])),
                       try BridgeBLEAdvertisedInfo(parsing: value(trailing: [0x01])))
        XCTAssertEqual(try BridgeBLEAdvertisedInfo(parsing: Data([0xFF] + value()).dropFirst()).localAddress, addrA)
    }

    /// §14.2 (pairing addition): offset 10, bit0 = PAIRING_OPEN; absent on firmware without pairing → unknown.
    func testFlagsByte() throws {
        XCTAssertNil(try BridgeBLEAdvertisedInfo(parsing: value()).pairingOpen, "10-byte value: old firmware, unknown")
        XCTAssertEqual(try BridgeBLEAdvertisedInfo(parsing: value(trailing: [0x01])).pairingOpen, true)
        XCTAssertEqual(try BridgeBLEAdvertisedInfo(parsing: value(trailing: [0x00])).pairingOpen, false)
        XCTAssertEqual(try BridgeBLEAdvertisedInfo(parsing: value(trailing: [0xFE])).pairingOpen, false, "reserved bits ignored")
        XCTAssertEqual(try BridgeBLEAdvertisedInfo(parsing: value(trailing: [0xFF])).pairingOpen, true)
        XCTAssertEqual(try BridgeBLEAdvertisedInfo(parsing: value(trailing: [0x01])).description,
                       "PSM 0x0081, versions 1…1, address 24:6F:28:AA:BB:CC, pairing open")
        // The other fields are unchanged by the flags byte.
        let info = try BridgeBLEAdvertisedInfo(parsing: value(psm: 0x0090, addr: addrB, trailing: [0x01]))
        XCTAssertEqual(info.psm, 0x0090)
        XCTAssertEqual(info.localAddress, addrB)
    }

    /// A pairing search (§4.5) uses only a bridge reporting its window open; preferred address / exclusions do not apply.
    func testPairingSelectorPrefersOpenWindow() throws {
        var s = BridgeBLESelector(preferredAddress: addrA, hostVersions: 1...1, excludedAddresses: [addrB], pairing: true)
        XCTAssertNil(s.preferredAddress)
        XCTAssertTrue(s.excludedAddresses.isEmpty)
        XCTAssertEqual(s.consider(value(addr: addrA)), .skip("bridge \(addrA): firmware without pairing"))
        XCTAssertEqual(s.consider(value(addr: addrA, trailing: [0x00])), .skip("bridge \(addrA): pairing window closed"))
        XCTAssertTrue(s.sawBridgeWithoutPairing)
        XCTAssertTrue(s.sawClosedPairingWindow)
        XCTAssertEqual(s.notFound().reason, "no bridge with an open pairing window found over BLE (seen: bridge \(addrA): "
                       + "firmware without pairing; bridge \(addrA): pairing window closed)")
        XCTAssertEqual(s.consider(value(addr: addrB, trailing: [0x01])),
                       .use(try BridgeBLEAdvertisedInfo(parsing: value(addr: addrB, trailing: [0x01]))))
        XCTAssertNil(s.skipWithoutConnecting(cachedValue: value(addr: addrB, trailing: [0x00])), "always read again")
        // Not pairing: the flags byte does not matter.
        var normal = BridgeBLESelector(preferredAddress: nil, hostVersions: 1...1)
        XCTAssertEqual(normal.consider(value(addr: addrA, trailing: [0x00])),
                       .use(try BridgeBLEAdvertisedInfo(parsing: value(addr: addrA, trailing: [0x00]))))
    }

    func testRejectsShortValues() {
        for n in [0, 1, 2, 4, 9] {
            XCTAssertThrowsError(try BridgeBLEAdvertisedInfo(parsing: value().prefix(n))) {
                XCTAssertEqual($0 as? BridgeBLEAdvertisedInfo.ParseError, .tooShort(length: n))
            }
        }
    }

    func testPSMMustBeInDynamicLERange() {
        for psm: UInt16 in [0x0080, 0x0081, 0x00FF] {
            XCTAssertNoThrow(try BridgeBLEAdvertisedInfo(parsing: value(psm: psm)), String(psm, radix: 16))
        }
        for psm: UInt16 in [0x0000, 0x0001, 0x0025, 0x007F, 0x0100, 0x1001, 0xFFFF] {
            XCTAssertThrowsError(try BridgeBLEAdvertisedInfo(parsing: value(psm: psm)), String(psm, radix: 16)) {
                XCTAssertEqual($0 as? BridgeBLEAdvertisedInfo.ParseError, .psmOutOfRange(psm))
            }
        }
    }

    func testRejectsInvertedVersionRange() {
        XCTAssertThrowsError(try BridgeBLEAdvertisedInfo(parsing: value(min: 3, max: 2))) {
            XCTAssertEqual($0 as? BridgeBLEAdvertisedInfo.ParseError, .invalidVersionRange(min: 3, max: 2))
        }
    }

    func testNegotiatedVersionIsHighestCommon() {
        func info(_ lo: UInt8, _ hi: UInt8) -> BridgeBLEAdvertisedInfo {
            BridgeBLEAdvertisedInfo(psm: 0x81, versionMin: lo, versionMax: hi, localAddress: addrA)
        }
        XCTAssertEqual(info(1, 1).negotiatedVersion(hostVersions: 1...1), 1)
        XCTAssertEqual(info(1, 3).negotiatedVersion(hostVersions: 1...2), 2)
        XCTAssertEqual(info(2, 3).negotiatedVersion(hostVersions: 1...5), 3)
        XCTAssertEqual(info(2, 2).negotiatedVersion(hostVersions: 1...2), 2, "touching ranges overlap")
        XCTAssertNil(info(2, 3).negotiatedVersion(hostVersions: 1...1))
        XCTAssertNil(info(0, 0).negotiatedVersion(hostVersions: 1...1))
    }

    func testSelectorUsesFirstUsableBridgeWithoutPreference() {
        var s = BridgeBLESelector(preferredAddress: nil, hostVersions: BridgeProtocol.version...BridgeProtocol.version)
        XCTAssertEqual(s.consider(value(psm: 0x0010)), .skip("unusable bridge info (PSM 0x0010 is outside the dynamic LE range 0x0080…0x00FF)"))
        XCTAssertEqual(s.consider(value().prefix(5).map { $0 }), .skip("unusable bridge info (bridge info is 5 bytes, expected at least 10)"))
        guard case .use(let info) = s.consider(value(addr: addrB)) else { return XCTFail("bridge B usable") }
        XCTAssertEqual(info.localAddress, addrB)
        XCTAssertEqual(info.psm, 0x0081)
    }

    func testSelectorOnlyUsesPreferredBridge() {
        var s = BridgeBLESelector(preferredAddress: addrA, hostVersions: 1...1)
        XCTAssertEqual(s.consider(value(addr: addrB)), .skip("other bridge \(addrB)"))
        XCTAssertEqual(s.consider(value(addr: .zero)), .skip("bridge without an address yet"))
        XCTAssertEqual(s.consider(value(addr: addrA)), .use(try BridgeBLEAdvertisedInfo(parsing: value(addr: addrA))))
        let notFound = s.notFound()
        XCTAssertTrue(notFound.retryable)
        XCTAssertEqual(notFound.reason, "bridge \(addrA) not found over BLE (seen: other bridge \(addrB); bridge without an address yet)")
    }

    func testZeroPreferredAddressMeansNoPreference() {
        var s = BridgeBLESelector(preferredAddress: .zero, hostVersions: 1...1)
        XCTAssertNil(s.preferredAddress)
        XCTAssertEqual(s.consider(value(addr: .zero)), .use(try BridgeBLEAdvertisedInfo(parsing: value(addr: .zero))))
    }

    func testIncompatiblePreferredBridgeStops() {
        var s = BridgeBLESelector(preferredAddress: addrA, hostVersions: 1...1)
        XCTAssertEqual(s.consider(value(min: 2, max: 3, addr: addrA)),
                       .stop("bridge \(addrA) supports protocol versions 2…3, this app 1…1"))
    }

    func testIncompatibleBridgesAreSkippedAndTheSearchStaysRetryable() {
        var s = BridgeBLESelector(preferredAddress: nil, hostVersions: 1...1)
        XCTAssertEqual(s.consider(value(min: 2, max: 2, addr: addrB)),
                       .skip("bridge \(addrB) supports protocol versions 2…2, this app 1…1"))
        XCTAssertEqual(s.consider(value(min: 2, max: 2, addr: addrB)),
                       .skip("bridge \(addrB) supports protocol versions 2…2, this app 1…1"))
        XCTAssertEqual(s.skipped.count, 1, "the same reason is listed once")
        let notFound = s.notFound()
        XCTAssertTrue(notFound.retryable, "the user's own bridge may just be powered off")
        XCTAssertEqual(notFound.reason, "no usable bridge found over BLE (seen: bridge \(addrB) supports protocol versions 2…2, this app 1…1)")
        // A compatible bridge found later is still used.
        XCTAssertEqual(s.consider(value(addr: addrA)), .use(try BridgeBLEAdvertisedInfo(parsing: value(addr: addrA))))
    }

    func testNothingFoundIsRetryable() {
        let s = BridgeBLESelector(preferredAddress: nil, hostVersions: 1...1)
        XCTAssertEqual(s.notFound().reason, "bridge not found over BLE")
        XCTAssertTrue(s.notFound().retryable)
    }

    func testExcludedBridgesAreSkippedWithoutPreference() {
        var s = BridgeBLESelector(preferredAddress: nil, hostVersions: 1...1, excludedAddresses: [addrA, .zero])
        XCTAssertEqual(s.excludedAddresses, [addrA], "an all-zero address identifies nothing")
        XCTAssertEqual(s.consider(value(addr: addrA)), .skip("bridge \(addrA) rejected earlier"))
        XCTAssertTrue(s.sawExcludedBridge)
        let notFound = s.notFound()
        XCTAssertTrue(notFound.retryable, "only excluded bridges seen: keep looking")
        XCTAssertEqual(notFound.reason, "no usable bridge found over BLE (seen: bridge \(addrA) rejected earlier)")
        // Another bridge (and one without an address yet) is still used.
        XCTAssertEqual(s.consider(value(addr: addrB)), .use(try BridgeBLEAdvertisedInfo(parsing: value(addr: addrB))))
        XCTAssertEqual(s.consider(value(addr: .zero)), .use(try BridgeBLEAdvertisedInfo(parsing: value(addr: .zero))))
    }

    func testPreferredBridgeIsUsedEvenIfExcluded() {
        var s = BridgeBLESelector(preferredAddress: addrA, hostVersions: 1...1, excludedAddresses: [addrA])
        XCTAssertEqual(s.consider(value(addr: addrA)), .use(try BridgeBLEAdvertisedInfo(parsing: value(addr: addrA))))
        XCTAssertFalse(s.sawExcludedBridge)
    }

    func testCachedValueOnlySkipsADefinitelyOtherBridge() {
        let none = BridgeBLESelector(preferredAddress: nil, hostVersions: 1...1, excludedAddresses: [addrB])
        XCTAssertNil(none.skipWithoutConnecting(cachedValue: value(addr: addrB)), "no preferred bridge: read again")
        let s = BridgeBLESelector(preferredAddress: addrA, hostVersions: 1...1)
        XCTAssertEqual(s.skipWithoutConnecting(cachedValue: value(addr: addrB)), "other bridge \(addrB)")
        XCTAssertEqual(s.skipWithoutConnecting(cachedValue: value(min: 2, max: 2, addr: addrB)), "other bridge \(addrB)")
        XCTAssertNil(s.skipWithoutConnecting(cachedValue: value(addr: addrA)), "the preferred bridge itself")
        XCTAssertNil(s.skipWithoutConnecting(cachedValue: value(addr: .zero)), "address may have appeared since")
        XCTAssertNil(s.skipWithoutConnecting(cachedValue: value(psm: 0x0010, addr: addrB)), "malformed: read again")
        XCTAssertNil(s.skipWithoutConnecting(cachedValue: Array(value(addr: addrB).prefix(9))), "short: read again")
    }

    func testOnlyAuthenticationAndVersionFailuresExcludeABridge() {
        for reason: BridgeLinkCloseReason in [.bridgeAuthenticationFailed, .bridgeUnsupported(.noEncryption),
                                               .bridgeUnsupported(.authenticationDisabled), .pskRequired,
                                               .versionMismatch(bridgeVersion: 2),
                                               .bridgeError(BridgeErrorMessage(code: .authFailed)),
                                               .bridgeError(BridgeErrorMessage(code: .unsupportedVersion, detail: 0x0101))] {
            XCTAssertTrue(BridgeBLESelector.excludes(after: reason), reason.description)
        }
        for reason: BridgeLinkCloseReason in [.localRequest, .transportLost(nil), .handshakeTimeout, .deadLink(silentFor: 10),
                                               .protocolViolation("x"),
                                               .bridgeError(BridgeErrorMessage(code: .sessionReplaced)),
                                               .bridgeError(BridgeErrorMessage(code: .idleTimeout))] {
            XCTAssertFalse(BridgeBLESelector.excludes(after: reason), reason.description)
        }
    }

    // MARK: - Pairing candidates

    private let peripheral1 = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let peripheral2 = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    private let peripheral3 = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
    private let addrC = BDAddr(string: "24:6F:28:44:55:66")!

    func testSignalStrengthWording() {
        XCTAssertEqual(BridgeSignalStrength(rssi: -40), .strong)
        XCTAssertEqual(BridgeSignalStrength(rssi: -60), .strong)
        XCTAssertEqual(BridgeSignalStrength(rssi: -61), .medium)
        XCTAssertEqual(BridgeSignalStrength(rssi: -75), .medium)
        XCTAssertEqual(BridgeSignalStrength(rssi: -76), .weak)
        XCTAssertEqual(BridgeSignalStrength(rssi: nil), .unknown)
        XCTAssertEqual(BridgeSignalStrength(rssi: 127), .unknown, "CoreBluetooth: RSSI not available")
    }

    /// Only open-window, usable bridges become candidates; the rest is reported with the reason.
    func testCollectorRecordsOnlyOpenWindowBridges() {
        var c = BridgeBLEPairingCollector(hostVersions: 1...1)
        XCTAssertNil(c.collectionDeadline)
        XCTAssertEqual(c.record(peripheralID: peripheral1, rssi: -50, value: value(addr: addrA, trailing: [0x00]), now: 1),
                       .failure(BridgeBLEPairingSkip(reason: "bridge \(addrA): pairing window closed", retryAt: 3.5)))
        XCTAssertEqual(c.record(peripheralID: peripheral2, rssi: -50, value: value(addr: addrB), now: 2),
                       .failure(BridgeBLEPairingSkip(reason: "bridge \(addrB): firmware without pairing")))
        guard case .failure(let incompatible) = c.record(peripheralID: peripheral3, rssi: -50,
                                                         value: value(min: 2, max: 2, addr: addrC, trailing: [0x01]), now: 3) else {
            return XCTFail("incompatible version must not be a candidate")
        }
        XCTAssertNil(incompatible.retryAt, "an incompatible bridge is not read again in this search")
        XCTAssertEqual(c.record(peripheralID: peripheral1, rssi: -50,
                                value: value(addr: BDAddr(bytes: [0, 0, 0, 0, 0, 0])!, trailing: [0x01]), now: 4),
                       .failure(BridgeBLEPairingSkip(reason: "bridge without an address yet", retryAt: 6.5)))
        XCTAssertTrue(c.candidates.isEmpty)
        XCTAssertNil(c.firstCandidateAt)
        guard case .none(let reason) = c.outcome else { return XCTFail("no candidate") }
        XCTAssertTrue(reason.hasPrefix("no bridge with an open pairing window found over BLE"), reason)
    }

    /// The collection window starts at the first candidate and is not moved by later ones.
    func testCollectorWindowStartsAtFirstCandidate() throws {
        var c = BridgeBLEPairingCollector(hostVersions: 1...1)
        let first = try c.record(peripheralID: peripheral1, rssi: -70, value: value(addr: addrA, trailing: [0x01]), now: 10).get()
        XCTAssertEqual(first.address, addrA)
        XCTAssertEqual(first.signal, .medium)
        XCTAssertEqual(c.collectionDeadline, 10 + BridgeBLEPairingCollector.collectionWindow)
        _ = c.record(peripheralID: peripheral2, rssi: -40, value: value(addr: addrB, trailing: [0x01]), now: 12)
        XCTAssertEqual(c.collectionDeadline, 13)
        XCTAssertEqual(BridgeBLEPairingCollector.collectionWindow, 3)
    }

    /// One candidate still needs the user's confirmation; several are listed strongest first.
    func testCollectorOutcomeConfirmsOneAndListsSeveralByRSSI() throws {
        var one = BridgeBLEPairingCollector(hostVersions: 1...1)
        let only = try one.record(peripheralID: peripheral1, rssi: -80, value: value(addr: addrA, trailing: [0x01]), now: 0).get()
        XCTAssertEqual(one.outcome, .confirm(only))

        var c = BridgeBLEPairingCollector(hostVersions: 1...1)
        let weak = try c.record(peripheralID: peripheral1, rssi: -85, value: value(addr: addrA, trailing: [0x01]), now: 0).get()
        let unknown = try c.record(peripheralID: peripheral2, rssi: nil, value: value(addr: addrB, trailing: [0x01]), now: 1).get()
        let strong = try c.record(peripheralID: peripheral3, rssi: -45, value: value(addr: addrC, trailing: [0x01]), now: 2).get()
        XCTAssertEqual(c.outcome, .choose([strong, weak, unknown]))
        XCTAssertEqual(strong.description, "bridge \(addrC) (RSSI -45 dBm, strong signal)")
        XCTAssertEqual(unknown.description, "bridge \(addrB) (unknown signal)")
    }

    /// A second read of the same peripheral replaces its entry (no duplicate rows for one device).
    func testCollectorKeepsOneEntryPerPeripheral() throws {
        var c = BridgeBLEPairingCollector(hostVersions: 1...1)
        _ = c.record(peripheralID: peripheral1, rssi: -80, value: value(addr: addrA, trailing: [0x01]), now: 0)
        let again = try c.record(peripheralID: peripheral1, rssi: -50, value: value(addr: addrA, trailing: [0x01]), now: 1).get()
        XCTAssertEqual(c.candidates, [again])
        XCTAssertEqual(c.firstCandidateAt, 0)
    }

    /// Two devices claiming the same address (a copied characteristic) are both listed and flagged.
    func testDuplicateAddressesAreFlagged() throws {
        var c = BridgeBLEPairingCollector(hostVersions: 1...1)
        _ = c.record(peripheralID: peripheral1, rssi: -50, value: value(addr: addrA, trailing: [0x01]), now: 0)
        _ = c.record(peripheralID: peripheral2, rssi: -50, value: value(addr: addrA, trailing: [0x01]), now: 0)
        _ = c.record(peripheralID: peripheral3, rssi: -60, value: value(addr: addrB, trailing: [0x01]), now: 0)
        XCTAssertEqual(BridgeBLEPairingCollector.duplicateAddresses(in: c.candidates), [addrA])
        // Equal RSSI: by address, then peripheral identifier (stable order).
        XCTAssertEqual(c.sortedCandidates.map(\.peripheralID), [peripheral1, peripheral2, peripheral3])
    }

    // MARK: Re-inspection (Pair first, BOOT afterwards)

    /// A bridge read with its window closed is read again `reinspectionInterval` later, not before; once it reports the
    /// window open it becomes a candidate (the case: tap Pair, then press BOOT) and is not read again.
    func testClosedWindowIsReadAgainAfterTheInterval() throws {
        var c = BridgeBLEPairingCollector(hostVersions: 1...1)
        XCTAssertEqual(BridgeBLEPairingCollector.reinspectionInterval, 2.5)
        XCTAssertTrue(c.mayInspect(peripheral1, now: 0), "never read: inspect it")
        let closed = c.record(peripheralID: peripheral1, rssi: -50, value: value(addr: addrA, trailing: [0x00]), now: 10)
        XCTAssertEqual(closed, .failure(BridgeBLEPairingSkip(reason: "bridge \(addrA): pairing window closed", retryAt: 12.5)))
        XCTAssertFalse(c.mayInspect(peripheral1, now: 10))
        XCTAssertFalse(c.mayInspect(peripheral1, now: 12.4))
        XCTAssertTrue(c.mayInspect(peripheral1, now: 12.5))
        XCTAssertNil(c.firstCandidateAt, "a closed window is no candidate")
        // Still closed: the next read moves the time on (from that read).
        _ = c.record(peripheralID: peripheral1, rssi: -50, value: value(addr: addrA, trailing: [0x00]), now: 13)
        XCTAssertFalse(c.mayInspect(peripheral1, now: 15.4))
        XCTAssertEqual(c.nextReinspection(among: [peripheral1])?.at, 15.5)
        // BOOT pressed: the window is open on the next read.
        let found = try c.record(peripheralID: peripheral1, rssi: -50, value: value(addr: addrA, trailing: [0x01]), now: 16).get()
        XCTAssertEqual(found.address, addrA)
        XCTAssertEqual(c.firstCandidateAt, 16)
        XCTAssertEqual(c.collectionDeadline, 19)
        XCTAssertFalse(c.mayInspect(peripheral1, now: 100), "a candidate is not read again in this search")
        XCTAssertNil(c.nextReinspection(among: [peripheral1]))
        XCTAssertEqual(c.outcome, .confirm(found))
    }

    /// Not a usable bridge for reasons that do not change within a search: never read again. A zero address (controller
    /// not up yet) is read again like a closed window.
    func testPermanentSkipsAreNotReadAgain() {
        var c = BridgeBLEPairingCollector(hostVersions: 1...1)
        _ = c.record(peripheralID: peripheral1, rssi: nil, value: value(addr: addrA), now: 0)                       // no flags byte
        _ = c.record(peripheralID: peripheral2, rssi: nil, value: [0x00, 0x81, 1], now: 0)                          // malformed
        _ = c.record(peripheralID: peripheral3, rssi: nil, value: value(min: 2, max: 2, addr: addrC, trailing: [0x01]), now: 0)
        for p in [peripheral1, peripheral2, peripheral3] {
            XCTAssertFalse(c.mayInspect(p, now: 1000), p.uuidString)
        }
        XCTAssertNil(c.nextReinspection(among: [peripheral1, peripheral2, peripheral3]))
        let p4 = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!
        XCTAssertEqual(c.ruleOut(peripheralID: p4, reason: "no bridge service"), BridgeBLEPairingSkip(reason: "no bridge service"))
        XCTAssertFalse(c.mayInspect(p4, now: 1000))
        let p5 = UUID(uuidString: "00000000-0000-0000-0000-000000000005")!
        _ = c.record(peripheralID: p5, rssi: nil, value: value(addr: BDAddr(bytes: [0, 0, 0, 0, 0, 0])!, trailing: [0x01]), now: 0)
        XCTAssertTrue(c.mayInspect(p5, now: BridgeBLEPairingCollector.reinspectionInterval))
    }

    /// A failed inspection (connect / read error or timeout) is retried after its own, longer interval.
    func testFailedInspectionIsRetriedLater() {
        var c = BridgeBLEPairingCollector(hostVersions: 1...1)
        XCTAssertEqual(BridgeBLEPairingCollector.failedInspectionRetryInterval, 5)
        let skip = c.inspectionFailed(peripheralID: peripheral1, reason: "LE connection not established within 4 s", now: 20)
        XCTAssertEqual(skip, BridgeBLEPairingSkip(reason: "LE connection not established within 4 s", retryAt: 25))
        XCTAssertFalse(c.mayInspect(peripheral1, now: 24.9))
        XCTAssertTrue(c.mayInspect(peripheral1, now: 25))
        XCTAssertTrue(c.candidates.isEmpty)
    }

    /// A peripheral whose LE connection fails twice in a row is ruled out for the rest of the search (it left or is
    /// unreachable); a successful read in between starts the count afresh; failures after connecting do not count.
    func testTwoConnectFailuresInARowRuleThePeripheralOut() {
        var c = BridgeBLEPairingCollector(hostVersions: 1...1)
        XCTAssertEqual(BridgeBLEPairingCollector.maxConsecutiveConnectFailures, 2)
        let reason = "LE connection not established within 4 s"
        XCTAssertEqual(c.connectFailed(peripheralID: peripheral1, reason: reason, now: 0),
                       BridgeBLEPairingSkip(reason: reason, retryAt: 5))
        XCTAssertTrue(c.mayInspect(peripheral1, now: 5))
        XCTAssertEqual(c.connectFailed(peripheralID: peripheral1, reason: reason, now: 9),
                       BridgeBLEPairingSkip(reason: reason + " (2 connection attempts in a row failed)"))
        XCTAssertFalse(c.mayInspect(peripheral1, now: 1000))
        XCTAssertNil(c.nextReinspection(among: [peripheral1]))

        // Fail, read (window closed), fail: not in a row, so it is read again later.
        _ = c.connectFailed(peripheralID: peripheral2, reason: reason, now: 0)
        _ = c.record(peripheralID: peripheral2, rssi: nil, value: value(addr: addrB, trailing: [0x00]), now: 6)
        XCTAssertEqual(c.connectFailed(peripheralID: peripheral2, reason: reason, now: 12),
                       BridgeBLEPairingSkip(reason: reason, retryAt: 17))
        XCTAssertTrue(c.mayInspect(peripheral2, now: 17))

        // A read error after connecting does not count as a failed connection.
        _ = c.connectFailed(peripheralID: peripheral3, reason: reason, now: 0)
        _ = c.inspectionFailed(peripheralID: peripheral3, reason: "bridge info not read within 5 s", now: 6)
        XCTAssertTrue(c.mayInspect(peripheral3, now: 11))
    }

    /// Several closed-window bridges take turns: the one due first is next; only peripherals the caller can reach count.
    func testNextReinspectionIsTheEarliestDue() {
        var c = BridgeBLEPairingCollector(hostVersions: 1...1)
        XCTAssertNil(c.nextReinspection(among: [peripheral1]))
        _ = c.record(peripheralID: peripheral2, rssi: nil, value: value(addr: addrB, trailing: [0x00]), now: 1)   // due 3.5
        _ = c.record(peripheralID: peripheral1, rssi: nil, value: value(addr: addrA, trailing: [0x00]), now: 2)   // due 4.5
        _ = c.inspectionFailed(peripheralID: peripheral3, reason: "x", now: 0)                                 // due 5
        XCTAssertEqual(c.nextReinspection(among: [peripheral1, peripheral2, peripheral3])?.peripheralID, peripheral2)
        XCTAssertEqual(c.nextReinspection(among: [peripheral1, peripheral3])?.peripheralID, peripheral1)
        XCTAssertNil(c.nextReinspection(among: []))
        // Equal times: by identifier.
        var tie = BridgeBLEPairingCollector(hostVersions: 1...1)
        _ = tie.record(peripheralID: peripheral3, rssi: nil, value: value(addr: addrC, trailing: [0x00]), now: 0)
        _ = tie.record(peripheralID: peripheral1, rssi: nil, value: value(addr: addrA, trailing: [0x00]), now: 0)
        XCTAssertEqual(tie.nextReinspection(among: [peripheral1, peripheral3])?.peripheralID, peripheral1)
        // Read again (still closed): it goes to the back.
        _ = c.record(peripheralID: peripheral2, rssi: nil, value: value(addr: addrB, trailing: [0x00]), now: 3.6)  // due 6.1
        XCTAssertEqual(c.nextReinspection(among: [peripheral1, peripheral2, peripheral3])?.peripheralID, peripheral1)
    }

    /// A closed-window bridge whose window opens while another one is being collected joins the candidates (the
    /// collection window is not moved by it).
    func testWindowOpeningDuringCollectionAddsACandidate() throws {
        var c = BridgeBLEPairingCollector(hostVersions: 1...1)
        _ = c.record(peripheralID: peripheral2, rssi: -70, value: value(addr: addrB, trailing: [0x00]), now: 0)
        let first = try c.record(peripheralID: peripheral1, rssi: -50, value: value(addr: addrA, trailing: [0x01]), now: 1).get()
        XCTAssertEqual(c.collectionDeadline, 4)
        XCTAssertTrue(c.mayInspect(peripheral2, now: 2.5))
        let second = try c.record(peripheralID: peripheral2, rssi: -70, value: value(addr: addrB, trailing: [0x01]), now: 3).get()
        XCTAssertEqual(c.collectionDeadline, 4, "the window is not moved")
        XCTAssertEqual(c.outcome, .choose([first, second]))
    }

    /// Reconnecting to the chosen candidate: only its address, with the window still open, is used.
    func testSelectorWithChosenPairingAddress() throws {
        var s = BridgeBLESelector(preferredAddress: addrB, hostVersions: 1...1, pairing: true, pairingAddress: addrA)
        XCTAssertNil(s.preferredAddress)
        XCTAssertEqual(s.pairingAddress, addrA)
        XCTAssertEqual(s.consider(value(addr: addrB, trailing: [0x01])),
                       .skip("bridge \(addrB) is not the chosen bridge \(addrA)"))
        XCTAssertEqual(s.consider(value(addr: addrA, trailing: [0x00])), .skip("bridge \(addrA): pairing window closed"))
        XCTAssertEqual(s.consider(value(addr: addrA, trailing: [0x01])),
                       .use(try BridgeBLEAdvertisedInfo(parsing: value(addr: addrA, trailing: [0x01]))))
        XCTAssertTrue(s.notFound().reason.hasPrefix("the chosen bridge \(addrA) was not found again over BLE"))
        XCTAssertNil(BridgeBLESelector(preferredAddress: nil, hostVersions: 1...1, pairingAddress: addrA).pairingAddress,
                     "only meaningful for a pairing search")
    }
}
