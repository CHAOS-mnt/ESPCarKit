// SPDX-License-Identifier: GPL-3.0-or-later
//
// Pure parts of the Bluetooth LE bearer (BRIDGE_PROTOCOL.md §14; the reference firmware's product bearer and the only
// one the app uses): constants, the bridge info characteristic (§14.2) and which advertised bridge to use. Frames,
// handshake, authentication, commands, DATA, heartbeat and timeouts are bearer-independent (§14: the same as the
// spec's TCP form), so the engine needs nothing else; the CoreBluetooth
// side (scan, connect, read, L2CAP channel) is the app's `BLEBridgeCarrier`.
import Foundation
import AppLocalization

/// §14 constants.
public enum BridgeBLE {
    /// The Bridge service (§14.1), the only service UUID in the advertising data.
    public static let serviceUUID = UUID(uuidString: "8D0801BF-89A2-4607-B50C-B31A079D4CA0")!
    /// The read-only bridge info characteristic (§14.2), value = `BridgeBLEAdvertisedInfo`.
    public static let infoCharacteristicUUID = UUID(uuidString: "73BF7217-85BD-4B6E-AA27-17CFC068F17E")!
    /// psm (2) + version_min (1) + version_max (1) + local_addr (6). Longer values carry fields we ignore.
    public static let infoMinimumLength = 10
    /// Offset of the optional `flags` byte (§14.2, firmware with pairing support): bit0 = PAIRING_OPEN.
    public static let infoFlagsOffset = 10
    public static let infoFlagPairingOpen: UInt8 = 0x01
    /// Dynamic LE_PSM range (Core spec Vol 3 Part A §4.22); the firmware refuses to start with a PSM outside it.
    public static let dynamicPSMRange: ClosedRange<UInt16> = 0x0080...0x00FF
    /// §14.4: the Bridge drops an LE connection that has not opened the channel within this many seconds
    /// (service discovery, characteristic read and channel open all have to fit in).
    public static let channelOpenWindow: Double = 10
    /// §14.3 implementation values of the Bridge (informational): L2CAP MTU / MPS it declares. A Host SDU never
    /// exceeds the MTU (the stack segments), and must use the fewest possible K-frames (ceil((L + 2) / MPS)).
    public static let bridgeMTU = 492
    public static let bridgeMPS = 247
}

/// The §14.2 characteristic value.
public struct BridgeBLEAdvertisedInfo: Equatable, Sendable, CustomStringConvertible {
    /// LE_PSM of the L2CAP channel. Must be read from here, never hard-coded (§14.2).
    public var psm: UInt16
    public var versionMin: UInt8
    public var versionMax: UInt8
    /// The Bridge's BR/EDR address (same as BRIDGE_READY.local_addr). iOS does not reveal the peer's LE address,
    /// so this is what tells bridges apart (§14.1). May be all zero while the controller is not WORKING.
    public var localAddress: BDAddr
    /// The optional 11th byte (§14.2): whether the pairing window is open right now (§4.5). nil = the value has no
    /// flags byte (firmware without pairing): unknown. Changes over time, so it is read on every connection.
    public var pairingOpen: Bool?

    public enum ParseError: Error, Equatable, Sendable, CustomStringConvertible {
        case tooShort(length: Int)
        case psmOutOfRange(UInt16)
        case invalidVersionRange(min: UInt8, max: UInt8)

        public var description: String {
            switch self {
            case .tooShort(let n): return "bridge info is \(n) bytes, expected at least \(BridgeBLE.infoMinimumLength)"
            case .psmOutOfRange(let p): return String(format: "PSM 0x%04X is outside the dynamic LE range 0x0080…0x00FF", p)
            case .invalidVersionRange(let lo, let hi): return "invalid protocol version range \(lo)…\(hi)"
            }
        }
    }

    public init(psm: UInt16, versionMin: UInt8, versionMax: UInt8, localAddress: BDAddr, pairingOpen: Bool? = nil) {
        self.psm = psm
        self.versionMin = versionMin
        self.versionMax = versionMax
        self.localAddress = localAddress
        self.pairingOpen = pairingOpen
    }

    /// Parses the characteristic value: big-endian PSM, version range, address, then the optional flags byte (bit0 =
    /// pairing window open; its other bits are ignored); bytes after it are ignored (§14.2).
    public init<C: Collection>(parsing value: C) throws where C.Element == UInt8 {
        let bytes = Array(value)
        guard bytes.count >= BridgeBLE.infoMinimumLength else { throw ParseError.tooShort(length: bytes.count) }
        let psm = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
        guard BridgeBLE.dynamicPSMRange.contains(psm) else { throw ParseError.psmOutOfRange(psm) }
        guard bytes[2] <= bytes[3] else { throw ParseError.invalidVersionRange(min: bytes[2], max: bytes[3]) }
        let flags = bytes.count > BridgeBLE.infoFlagsOffset ? bytes[BridgeBLE.infoFlagsOffset] : nil
        self.init(psm: psm, versionMin: bytes[2], versionMax: bytes[3], localAddress: BDAddr(bytes: bytes[4..<10])!,
                  pairingOpen: flags.map { $0 & BridgeBLE.infoFlagPairingOpen != 0 })
    }

    public var versions: ClosedRange<UInt8> { versionMin...versionMax }

    /// The version a handshake would select (§4.2: the highest in both ranges); nil = no overlap, the Bridge would
    /// answer HELLO with UNSUPPORTED_VERSION.
    public func negotiatedVersion(hostVersions: ClosedRange<UInt8>) -> UInt8? {
        let high = min(versionMax, hostVersions.upperBound)
        return high >= max(versionMin, hostVersions.lowerBound) ? high : nil
    }

    public var description: String {
        String(format: "PSM 0x%04X, versions %d…%d, address ", psm, Int(versionMin), Int(versionMax)) + localAddress.description
            + (pairingOpen.map { $0 ? ", pairing open" : ", pairing closed" } ?? "")
    }
}

/// Picks the bridge to use among the ones a scan finds, one characteristic value at a time.
/// With a preferred address only that bridge is used; otherwise the first usable one that is not excluded.
public struct BridgeBLESelector: Equatable, Sendable {
    public enum Decision: Equatable, Sendable {
        /// Open the channel to this bridge.
        case use(BridgeBLEAdvertisedInfo)
        /// Not this one (other bridge, malformed value, excluded, incompatible while no bridge is preferred): keep looking.
        case skip(String)
        /// The preferred bridge cannot be used and retrying will not change that (version ranges do not overlap).
        case stop(String)
    }

    /// From the settings; nil = take the first usable bridge.
    public var preferredAddress: BDAddr?
    /// The engine's HELLO range (`BridgeClientConfiguration.minVersion...maxVersion`).
    public var hostVersions: ClosedRange<UInt8>
    /// Bridges that rejected us earlier (authentication / version failure of a handshake, see `excludes(after:)`).
    /// Only applies while no bridge is preferred: a preferred bridge is always used. All-zero addresses are dropped
    /// (they identify nothing).
    public var excludedAddresses: Set<BDAddr>
    /// Bridges seen during this search that were not used, with the reason (for the "not found" message).
    public private(set) var skipped: [String] = []
    /// An otherwise acceptable bridge was skipped only because of its protocol versions.
    public private(set) var sawIncompatibleBridge = false
    /// Excluded bridges seen during this search.
    public private(set) var sawExcludedBridge = false
    /// Pairing search (§4.5): only a bridge whose characteristic says its pairing window is open is used; the preferred
    /// address and the exclusions do not apply (pairing replaces the PSK they are about).
    public let pairing: Bool
    /// Pairing only: the bridge the user chose from the candidates of a pairing search (`BridgeBLEPairingCollector`);
    /// any other address is skipped. nil = no choice made (the search itself collects every open-window bridge).
    public let pairingAddress: BDAddr?
    /// Pairing search: bridges seen with the window closed / without the flags byte (firmware without pairing).
    public private(set) var sawClosedPairingWindow = false
    public private(set) var sawBridgeWithoutPairing = false

    public init(preferredAddress: BDAddr?, hostVersions: ClosedRange<UInt8>, excludedAddresses: Set<BDAddr> = [],
                pairing: Bool = false, pairingAddress: BDAddr? = nil) {
        self.preferredAddress = pairing ? nil : preferredAddress?.nonZero
        self.hostVersions = hostVersions
        self.excludedAddresses = pairing ? [] : excludedAddresses.filter { !$0.isZero }
        self.pairing = pairing
        self.pairingAddress = pairing ? pairingAddress : nil
    }

    /// Decides about one bridge from its raw characteristic value.
    public mutating func consider(_ value: [UInt8]) -> Decision {
        let info: BridgeBLEAdvertisedInfo
        do {
            info = try BridgeBLEAdvertisedInfo(parsing: value)
        } catch {
            return skip("unusable bridge info (\(error))")
        }
        if let chosen = pairingAddress, info.localAddress != chosen {
            return skip("bridge \(info.localAddress) is not the chosen bridge \(chosen)")
        }
        if pairing {
            switch info.pairingOpen {
            case true?:
                break
            case false?:
                sawClosedPairingWindow = true
                return skip("bridge \(info.localAddress): pairing window closed")
            case nil:
                sawBridgeWithoutPairing = true
                return skip("bridge \(info.localAddress): firmware without pairing")
            }
        }
        if let preferred = preferredAddress, info.localAddress != preferred {
            // An all-zero address cannot be matched: that bridge's controller is not up yet.
            return skip(info.localAddress.isZero ? "bridge without an address yet" : "other bridge \(info.localAddress)")
        }
        if preferredAddress == nil, excludedAddresses.contains(info.localAddress) {
            sawExcludedBridge = true
            return skip("bridge \(info.localAddress) rejected earlier")
        }
        guard info.negotiatedVersion(hostVersions: hostVersions) != nil else {
            let why = "bridge \(info.localAddress) supports protocol versions \(info.versionMin)…\(info.versionMax), "
                + "this app \(hostVersions.lowerBound)…\(hostVersions.upperBound)"
            if preferredAddress != nil { return .stop(why) }
            sawIncompatibleBridge = true
            return skip(why)
        }
        return .use(info)
    }

    /// Whether a peripheral can be skipped without connecting, from a value read from it earlier in the same search
    /// (the reason), or nil = connect and read again. Only a valid value with a non-zero address that is definitely
    /// another bridge than the preferred one qualifies: a malformed value, an address that was still zero or an
    /// incompatible version may have changed since (bridge booted, firmware updated), so those are read again.
    public func skipWithoutConnecting(cachedValue: [UInt8]) -> String? {
        // A pairing search has no preferred bridge, and a window may have opened since the value was read.
        guard let preferred = preferredAddress, let info = try? BridgeBLEAdvertisedInfo(parsing: cachedValue),
              !info.localAddress.isZero, info.localAddress != preferred else { return nil }
        return "other bridge \(info.localAddress)"
    }

    /// The scan ended without a bridge to use: the reason and whether retrying makes sense. Always retryable:
    /// the preferred bridge may be off or out of range, and without a preferred bridge the user's own bridge may
    /// just be powered off while only incompatible / excluded ones are in range.
    public func notFound() -> (reason: String, retryable: Bool) {
        let seen = skipped.isEmpty ? "" : " (seen: " + skipped.joined(separator: "; ") + ")"
        if let chosen = pairingAddress {
            return ("the chosen bridge \(chosen) was not found again over BLE with its pairing window open" + seen, true)
        }
        if pairing {
            return ("no bridge with an open pairing window found over BLE" + seen, true)
        }
        if let preferred = preferredAddress {
            return ("bridge \(preferred) not found over BLE" + seen, true)
        }
        if sawIncompatibleBridge || sawExcludedBridge {
            return ("no usable bridge found over BLE" + seen, true)
        }
        return ("bridge not found over BLE" + seen, true)
    }

    /// `notFound().reason` in both languages (its `english` is exactly that text), for a screen. The list of bridges seen
    /// (technical detail) stays as it is.
    public func notFoundText() -> LocalizedText {
        let seen = skipped.isEmpty ? LocalizedText(verbatim: "")
            : LocalizedText(" (seen: ", "（已发现：") + LocalizedText(verbatim: skipped.joined(separator: "; "))
                + LocalizedText(")", "）")
        let text: LocalizedText
        if let chosen = pairingAddress {
            text = LocalizedText("the chosen bridge \(chosen) was not found again over BLE with its pairing window open",
                                 "未能通过低功耗蓝牙再次找到所选桥接器 \(chosen)（需打开配对窗口）")
        } else if pairing {
            text = LocalizedText("no bridge with an open pairing window found over BLE", "未通过低功耗蓝牙找到打开配对窗口的桥接器")
        } else if let preferred = preferredAddress {
            text = LocalizedText("bridge \(preferred) not found over BLE", "未通过低功耗蓝牙找到桥接器 \(preferred)")
        } else if sawIncompatibleBridge || sawExcludedBridge {
            text = LocalizedText("no usable bridge found over BLE", "未通过低功耗蓝牙找到可用的桥接器")
        } else {
            text = LocalizedText("bridge not found over BLE", "未通过低功耗蓝牙找到桥接器")
        }
        return text + seen
    }

    /// A handshake with a bridge that was not the preferred one ended like this: whether that bridge should be
    /// excluded from further searches (it does not hold our PSK, does not authenticate or encrypt, or speaks another
    /// protocol version). Transient failures (timeouts, link loss) do not exclude a bridge.
    public static func excludes(after reason: BridgeLinkCloseReason) -> Bool {
        switch reason {
        case .bridgeAuthenticationFailed, .bridgeUnsupported, .pskRequired, .versionMismatch:
            return true
        case .bridgeError(let e):
            return e.code == .authFailed || e.code == .unsupportedVersion || e.code == .encryptionRequired
        case .localRequest, .transportLost, .handshakeTimeout, .deadLink, .protocolViolation, .pairingFailed,
             .decryptFailed:
            return false
        }
    }

    private mutating func skip(_ why: String) -> Decision {
        if !skipped.contains(why) { skipped.append(why) }
        return .skip(why)
    }
}

// MARK: - Pairing candidates (§4.5 over BLE)

/// Signal strength in words, for showing pairing candidates to the user. Thresholds are rough (a bridge on the desk is
/// usually "strong"); RSSI 127 / nil = not available.
public enum BridgeSignalStrength: String, Equatable, Sendable {
    case strong, medium, weak, unknown

    public static let strongThreshold = -60
    public static let mediumThreshold = -75

    public init(rssi: Int?) {
        guard let rssi, rssi != 127 else { self = .unknown; return }
        if rssi >= Self.strongThreshold {
            self = .strong
        } else if rssi >= Self.mediumThreshold {
            self = .medium
        } else {
            self = .weak
        }
    }
}

/// One bridge a pairing search found with its pairing window open: which peripheral (the iOS-local CoreBluetooth
/// identifier, so exactly that one is reconnected), how strong its signal was and what its characteristic said.
/// The address and the flag are unauthenticated (anyone can advertise them): the user decides.
public struct BridgeBLEPairingCandidate: Equatable, Sendable, CustomStringConvertible {
    public var peripheralID: UUID
    public var rssi: Int?
    public var info: BridgeBLEAdvertisedInfo

    public init(peripheralID: UUID, rssi: Int?, info: BridgeBLEAdvertisedInfo) {
        self.peripheralID = peripheralID
        self.rssi = rssi
        self.info = info
    }

    /// The bridge's BR/EDR address from its characteristic (what the user compares with the board).
    public var address: BDAddr { info.localAddress }
    public var signal: BridgeSignalStrength { BridgeSignalStrength(rssi: rssi) }

    public var description: String {
        "bridge \(address) (" + (rssi.map { "RSSI \($0) dBm, " } ?? "") + "\(signal.rawValue) signal)"
    }
}

/// Collects the open-window bridges of one BLE pairing search (§4.5) instead of pairing with the first one that claims
/// an open window: the flag is unauthenticated, so a neighbour's bridge or a hostile device could claim it too. Every
/// bridge whose characteristic was read is recorded (`record`); from the first open-window candidate on, the search
/// keeps collecting for `collectionWindow` seconds, then the user confirms the single candidate or picks one of several
/// (`outcome`). Pure: the caller (the app's `BLEBridgeCarrier`) owns the clock, the scan and the connections.
///
/// Re-inspection (so that tapping Pair before pressing BOOT works: a bridge read with its window closed must be
/// looked at again): the window opens and closes over time, so
/// a bridge read with the window closed, or without an address yet, may be read again `reinspectionInterval` after that
/// read; one whose inspection failed (connect / discovery / read error or timeout) `failedInspectionRetryInterval` after
/// the failure — but a peripheral whose LE connection failed `maxConsecutiveConnectFailures` times in a row (no
/// successful read in between) is ruled out for the rest of the search (it left or is unreachable; its connect timeouts
/// must not keep delaying the inspection of other bridges). Anything else that is not a candidate (malformed value,
/// incompatible versions, firmware without pairing, no bridge service / characteristic) is not read again in this
/// search, and neither is a candidate (it is recorded).
/// `mayInspect` / `nextReinspection` tell the caller when; the caller still inspects one peripheral at a time and never
/// keeps a connection open between inspections, so the bridge's "channel within 10 s of the LE connection" rule (§14.4)
/// never applies and a bridge is connected at most once per interval (plus the inspection itself).
public struct BridgeBLEPairingCollector: Equatable, Sendable {
    /// How long the search goes on after the first open-window candidate (seconds).
    public static let collectionWindow: Double = 3
    /// A bridge read with its pairing window closed (or without an address yet) may be read again this long after that
    /// read (seconds).
    public static let reinspectionInterval: Double = 2.5
    /// A peripheral whose inspection failed may be tried again this long after the failure (seconds).
    public static let failedInspectionRetryInterval: Double = 5
    /// A peripheral whose LE connection failed this many times in a row is not tried again in this search.
    public static let maxConsecutiveConnectFailures = 2

    public enum Outcome: Equatable, Sendable {
        /// No bridge with an open pairing window: the reason (with what was seen) for the "press BOOT" hint.
        case none(String)
        /// Exactly one candidate: still shown to the user for confirmation before pairing.
        case confirm(BridgeBLEPairingCandidate)
        /// Several: the user picks one (sorted by signal strength, strongest first).
        case choose([BridgeBLEPairingCandidate])
    }

    private var selector: BridgeBLESelector
    /// In the order found; one entry per peripheral (a later read of the same peripheral replaces its entry).
    public private(set) var candidates: [BridgeBLEPairingCandidate] = []
    /// When the first candidate was recorded (the caller's clock), nil = none yet.
    public private(set) var firstCandidateAt: Double?
    /// Peripherals that may be read again, and from when (the caller's clock).
    private var retryAt: [UUID: Double] = [:]
    /// Peripherals not to inspect again in this search (not a usable bridge; candidates are excluded via `candidates`).
    private var ruledOut: Set<UUID> = []
    /// Failed LE connections per peripheral since its last successful read.
    private var connectFailures: [UUID: Int] = [:]

    /// The skip reason for a bridge reporting an all-zero address (worth reading again within the same search).
    public static let noAddressReason = "bridge without an address yet"

    public init(hostVersions: ClosedRange<UInt8>) {
        selector = BridgeBLESelector(preferredAddress: nil, hostVersions: hostVersions, pairing: true)
    }

    /// Records one peripheral's characteristic value. Returns the candidate if it is one (pairing window open, usable
    /// value, compatible versions), else the reason it is not and when it may be read again (`retryAt`, nil = not in
    /// this search).
    @discardableResult
    public mutating func record(peripheralID: UUID, rssi: Int?, value: [UInt8], now: Double)
        -> Result<BridgeBLEPairingCandidate, BridgeBLEPairingSkip> {
        connectFailures.removeValue(forKey: peripheralID)   // it was reachable: failed connects start counting afresh
        switch selector.consider(value) {
        case .use(let info):
            // The bridge's controller is not up yet: nothing to pair with, read it again later.
            if info.localAddress.isZero {
                return .failure(retry(peripheralID, Self.noAddressReason, at: now + Self.reinspectionInterval))
            }
            let candidate = BridgeBLEPairingCandidate(peripheralID: peripheralID, rssi: rssi, info: info)
            if let index = candidates.firstIndex(where: { $0.peripheralID == peripheralID }) {
                candidates[index] = candidate
            } else {
                candidates.append(candidate)
            }
            retryAt.removeValue(forKey: peripheralID)
            if firstCandidateAt == nil { firstCandidateAt = now }
            return .success(candidate)
        case .skip(let why), .stop(let why):
            // The window may open later (the user presses BOOT after tapping Pair): read this bridge again.
            if (try? BridgeBLEAdvertisedInfo(parsing: value))?.pairingOpen == false {
                return .failure(retry(peripheralID, why, at: now + Self.reinspectionInterval))
            }
            return .failure(ruleOut(peripheralID: peripheralID, reason: why))
        }
    }

    /// The inspection of this peripheral failed before its value could be read (connect / discovery / read error or
    /// timeout): it may be tried again `failedInspectionRetryInterval` from `now`.
    @discardableResult
    public mutating func inspectionFailed(peripheralID: UUID, reason: String, now: Double) -> BridgeBLEPairingSkip {
        retry(peripheralID, reason, at: now + Self.failedInspectionRetryInterval)
    }

    /// The LE connection to this peripheral failed (error or timeout) during its inspection: like `inspectionFailed`,
    /// except that the `maxConsecutiveConnectFailures`-th failure in a row (no successful `record` in between) rules it
    /// out for the rest of the search.
    @discardableResult
    public mutating func connectFailed(peripheralID: UUID, reason: String, now: Double) -> BridgeBLEPairingSkip {
        let failures = (connectFailures[peripheralID] ?? 0) + 1
        connectFailures[peripheralID] = failures
        guard failures >= Self.maxConsecutiveConnectFailures else {
            return inspectionFailed(peripheralID: peripheralID, reason: reason, now: now)
        }
        return ruleOut(peripheralID: peripheralID, reason: reason + " (\(failures) connection attempts in a row failed)")
    }

    /// This peripheral is not a usable bridge (e.g. it has no bridge service / characteristic): not inspected again in
    /// this search.
    @discardableResult
    public mutating func ruleOut(peripheralID: UUID, reason: String) -> BridgeBLEPairingSkip {
        retryAt.removeValue(forKey: peripheralID)
        ruledOut.insert(peripheralID)
        return BridgeBLEPairingSkip(reason: reason)
    }

    /// Whether the caller may inspect (connect to and read) this peripheral now: not a candidate already, not ruled out,
    /// and either never read or due again (`retryAt <= now`).
    public func mayInspect(_ peripheralID: UUID, now: Double) -> Bool {
        guard !ruledOut.contains(peripheralID), !candidates.contains(where: { $0.peripheralID == peripheralID }) else {
            return false
        }
        return retryAt[peripheralID].map { now >= $0 } ?? true
    }

    /// The peripheral (among `peripheralIDs`, the ones the caller can still connect to) waiting longest to be read again
    /// and when it is due: the earliest time first, ties by identifier (so several closed-window bridges take turns).
    /// nil = none is waiting.
    public func nextReinspection(among peripheralIDs: Set<UUID>) -> (peripheralID: UUID, at: Double)? {
        retryAt.filter { peripheralIDs.contains($0.key) }
            .min { a, b in a.value != b.value ? a.value < b.value : a.key.uuidString < b.key.uuidString }
            .map { (peripheralID: $0.key, at: $0.value) }
    }

    private mutating func retry(_ peripheralID: UUID, _ reason: String, at time: Double) -> BridgeBLEPairingSkip {
        retryAt[peripheralID] = time
        return BridgeBLEPairingSkip(reason: reason, retryAt: time)
    }

    /// When the collection ends (`firstCandidateAt` + `collectionWindow`), nil while there is no candidate.
    public var collectionDeadline: Double? { firstCandidateAt.map { $0 + Self.collectionWindow } }

    /// Strongest signal first; unknown RSSI last; ties by address, then peripheral (stable for the UI).
    public var sortedCandidates: [BridgeBLEPairingCandidate] { Self.sorted(candidates) }

    public static func sorted(_ list: [BridgeBLEPairingCandidate]) -> [BridgeBLEPairingCandidate] {
        list.sorted { a, b in
            switch (a.rssi, b.rssi) {
            case let (x?, y?) where x != y: return x > y
            case (.some, nil): return true
            case (nil, .some): return false
            default:
                if a.address != b.address { return a.address < b.address }
                return a.peripheralID.uuidString < b.peripheralID.uuidString
            }
        }
    }

    /// Addresses claimed by more than one candidate (a copy of the characteristic: at most one of them is genuine).
    public static func duplicateAddresses(in list: [BridgeBLEPairingCandidate]) -> Set<BDAddr> {
        var seen = Set<BDAddr>()
        var duplicates = Set<BDAddr>()
        for candidate in list where !seen.insert(candidate.address).inserted { duplicates.insert(candidate.address) }
        return duplicates
    }

    /// What to show once the collection is over.
    public var outcome: Outcome {
        let list = sortedCandidates
        switch list.count {
        case 0: return .none(selector.notFound().reason)
        case 1: return .confirm(list[0])
        default: return .choose(list)
        }
    }

    /// The reason of `.none` in both languages (its `english` is that reason), for a screen.
    public var notFoundText: LocalizedText { selector.notFoundText() }
}

/// Why a peripheral read during a pairing search is not a candidate, and when it may be read again (the caller's clock;
/// nil = not again in this search).
public struct BridgeBLEPairingSkip: Error, Equatable, Sendable {
    public var reason: String
    public var retryAt: Double?
    public init(reason: String, retryAt: Double? = nil) {
        self.reason = reason
        self.retryAt = retryAt
    }
}
