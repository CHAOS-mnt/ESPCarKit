// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// Bluetooth LE carrier of the Bridge byte stream (BRIDGE_PROTOCOL.md §14), the only way the app reaches the bridge.
// `ESP32Transport` keeps the engine, timers, reconnect policy and
// session mapping and only asks the carrier to connect, move bytes and report what happened. The iPad is the LE Central:
//
//   wait for .poweredOn → scan for the Bridge service → connect → discover service + characteristic →
//   read the §14.2 value (PSM, versions, bridge address) → pick the bridge (`BridgeBLESelector`) →
//   openL2CAPChannel(PSM) → the channel's stream pair carries the Bridge Protocol byte stream (§14.3).
//
// Contract with `ESP32Transport` (all on its `callbackQueue`, no locks):
//   * one carrier object lives as long as the transport; `start` begins one connection attempt, `cancel` /
//     `forceCancel` end it (idempotent; afterwards no callback of that attempt is delivered);
//   * events and completions are always delivered asynchronously, never from inside a call into the carrier;
//   * after `.closed` / `.failed` the owner still calls `cancel()` / `forceCancel()`;
//   * at most one `send` at a time; its completion means the bytes were accepted by the stream (the transport's
//     one-write-in-flight backpressure, §8.4 / §14.3);
//   * availability (the Bluetooth state) is reported only between `startMonitoring` and `stopMonitoring`.
//
// No LE pairing or link-layer encryption is requested (the Bridge refuses LE pairing): access control is the §4
// handshake and confidentiality the §4.6 session encryption.
// iOS hides the peer's LE address, so bridges are told apart by the address in the characteristic (§14.1).
//
// Threading: the CBCentralManager is created on `callbackQueue`, so every CoreBluetooth delegate callback
// arrives there. The channel streams are bound to the same queue with CFReadStreamSetDispatchQueue /
// CFWriteStreamSetDispatchQueue rather than scheduled on a run loop: the transport's queue need not be main,
// and on the main run loop a stream scheduled in `.default` mode stalls while the UI tracks a scroll
// (`.tracking` mode) — the Bridge drops a Host that does not read for 10 s (§8.3). Delegate events of a
// CF-bridged NSStream are delivered on that queue.
//
// Timeouts: scan 15 s (→ "bridge not found over BLE", retryable; not for a pairing search, see Pairing), LE connect 10 s, service discovery +
// characteristic read 5 s after the LE connection, channel open 9 s after the LE connection (the Bridge drops
// the LE link after 10 s without a channel, §14.4). The §4 handshake timeout starts at channel open: that is
// when the transport hands the stream to the engine.
//
// Strong references to the peripheral and the CBL2CAPChannel are kept for the life of the connection
// (CoreBluetooth closes the channel when its last reference goes). Nothing is cached across launches except
// the preferred bridge address in the settings. Within one attempt the characteristic value read from each
// peripheral is kept in memory (cleared by every `start`), and only used to skip, without connecting, a peripheral
// that is definitely another bridge than the preferred one (`BridgeBLESelector.skipWithoutConnecting`).
// `excludedBridges` (owned by `ESP32Transport`: bridges that rejected our handshake) are skipped while no bridge
// is preferred.
//
// Pairing (§4.5) takes two attempts, because the "pairing open" flag is unauthenticated (a neighbour's bridge or a
// hostile device can claim it, and the paired bridge later receives the iPhone's Wi-Fi passphrase):
//   * `.collect` (the user tapped Pair): every bridge found is connected, its characteristic read and the connection
//     dropped again right away (only inspected, so the Bridge's "channel within 10 s of the LE connection" rule never
//     bites); open-window ones are recorded (`BridgeBLEPairingCollector`). From the first one on the search goes on for
//     `BridgeBLEPairingCollector.collectionWindow` (3 s; an inspection in progress is finished first, bounded by its own
//     connect / read timeouts), then the attempt ends with `.pairingCandidates` (strongest first).
//     Until then the search does not end by itself (otherwise a bridge read with its window closed would never be read
//     again and the search would end after the 15 s scan, so pressing BOOT after tapping Pair would almost always fail):
//     the 15 s scan limit does not apply, the transport's pairing deadline (60 s from the tap, extended once a window is
//     seen) cancels the attempt. A bridge read with its window closed (or without an address yet) is read again
//     `reinspectionInterval` (2.5 s) after that read, one whose inspection failed (connect / discovery / read error or
//     timeout) `failedInspectionRetryInterval` (5 s) after the failure — except that a peripheral whose LE connection
//     failed `maxConsecutiveConnectFailures` (2) times in a row (no successful read in between) is not tried again in
//     this search (it left or is unreachable; its 4 s connect timeouts must not keep delaying the other bridges);
//     anything else that is not a candidate is not read again in this attempt (the collector
//     decides, see `BridgeBLEPairingCollector`). The peripherals seen are kept (`seenPeripherals`, strong references) so
//     one that is due is connected directly when the re-inspection timer fires, whether or not the running scan reports
//     it again. Still one inspection at a time, each with the 4 s connect timeout and the 5 s read timeout, and no
//     connection is kept between inspections. `status.pairingWindowSeen` tells the transport whether to ask the user
//     to press BOOT (none seen yet) or that candidates are being collected.
//   * `.connect(candidate)` (the user picked or confirmed one): exactly that peripheral (by its CoreBluetooth
//     identifier, `retrievePeripherals`, else by scanning for that identifier) is connected again, its value read again
//     (address must be the chosen one, window still open) and the channel opened as usual.
//
// Stale callbacks: every attempt has an id (`attempt`); disconnect / connect-failure callbacks only count when the
// current attempt has issued its own `connect` for that peripheral, and the first such callback after we cancelled
// a connection to the peripheral is attributed to that cancelled connection (CoreBluetooth reuses CBPeripheral
// objects, so a late callback of a cancelled attempt can name the new attempt's candidate).
//
// Language (docs/IOS_ARCHITECTURE.md §9c): the texts this carrier reports (events, availability, `lastProblem`, send
// errors) are `LocalizedText`: the log takes `.english`, the screens `.current`. System error descriptions, BLE / L2CAP
// terms and the bridge selector's technical reasons stay as they are inside them.
import CoreBluetooth
import Foundation
import ESPBridge
import AppLocalization

enum BridgeCarrierEvent: Equatable {
    /// The byte stream is up: start the handshake. At most once per `start`.
    case ready
    /// The stream ended or could not be set up; the transport treats it like a link loss / connect failure and retries
    /// per `ReconnectPolicy`. The text is for logs (`.english`) and the ESP32 screen's Diagnostics.
    case closed(LocalizedText)
    /// Cannot connect, and retrying will not help until the user acts (e.g. no compatible bridge).
    case failed(LocalizedText)
    /// Pairing search only (`BLEBridgeCarrier.pairingSearch == .collect`): the attempt is over (no connection is left
    /// open) and found these bridges with their pairing window open, strongest signal first (never empty). The user
    /// picks one; the transport then starts a new attempt with `.connect(candidate)`.
    case pairingCandidates([BridgeBLEPairingCandidate])
}

enum BridgeCarrierAvailability: Equatable {
    case available
    /// Retries pause until it is `.available` again (Bluetooth off / resetting).
    case unavailable(LocalizedText)
    /// Needs the user or other hardware (Bluetooth permission denied, LE unsupported): give up.
    case unusable(LocalizedText)
}

/// A send failure; `text` is the complete status text (`description` is its English, for the log).
struct BridgeCarrierError: Error, CustomStringConvertible {
    let text: LocalizedText
    init(_ text: LocalizedText) { self.text = text }
    var description: String { text.english }
}

/// BLE carrier state for the transport and the UI (the cards' Bluetooth guidance, the ESP32 screen's Diagnostics).
struct BLEBridgeCarrierStatus: Equatable {
    /// CBManagerState in words ("on", "off", "unauthorized", …).
    var bluetoothState = "not started"
    /// "idle", "waiting for Bluetooth", "scanning", "connecting", "reading bridge info", "opening channel", "channel open".
    var phase = "idle"
    /// Address from the bridge info characteristic once read.
    var bridgeAddress: String?
    var rssi: Int?
    var versions: String?
    /// Why the last attempt ended.
    var lastProblem: LocalizedText?
    /// Pairing search (`.collect`): a bridge with an open pairing window has been read in this attempt (the collection
    /// window runs); false while none has (the user is asked to press BOOT).
    var pairingWindowSeen = false
}

/// What a BLE attempt does about pairing (§4.5).
enum BLEPairingSearch: Equatable {
    /// A normal connection (no pairing).
    case off
    /// Collect the bridges with an open pairing window for the user to choose from (ends with `.pairingCandidates`).
    case collect
    /// Pair with the bridge the user chose: reconnect to exactly that peripheral and open the channel.
    case connect(BridgeBLEPairingCandidate)
}

final class BLEBridgeCarrier: NSObject {
    private(set) var availability = BridgeCarrierAvailability.available
    var onAvailabilityChanged: ((BridgeCarrierAvailability) -> Void)?
    var onEvent: ((BridgeCarrierEvent) -> Void)?
    var onReceive: ((Data) -> Void)?
    var onStatusChanged: (() -> Void)?
    /// Changes are reported asynchronously and coalesced, never from inside a call into the carrier.
    private(set) var status = BLEBridgeCarrierStatus() {
        didSet {
            guard status != oldValue, !statusNotificationPending else { return }
            statusNotificationPending = true
            queue.async { [weak self] in
                guard let self else { return }
                self.statusNotificationPending = false
                self.onStatusChanged?()
            }
        }
    }
    private var statusNotificationPending = false
    /// The bridge whose channel is open (for "remember the bridge after its first handshake").
    private(set) var connectedBridge: BridgeBLEAdvertisedInfo?
    /// Set by the transport before `start`: bridges (by `local_addr`) to skip while no bridge is preferred.
    var excludedBridges = Set<BDAddr>()
    /// Set by the transport before `start`: whether this attempt is part of a pairing (§4.5), see the file comment. Only
    /// a bridge whose characteristic says its pairing window is open is ever used (`BridgeBLESelector(pairing:)`). The
    /// flags byte is read afresh on every attempt (`knownValues` is cleared by `start`), as §14.2 requires.
    var pairingSearch = BLEPairingSearch.off
    /// The last attempt ended because the scan time ran out without a bridge to use (no candidate, or only
    /// skipped ones); false when it ended for any other reason. Reset by `start`.
    private(set) var lastSearchFoundNoBridge = false

    static let scanTimeout: TimeInterval = 15
    /// A write still not fully handed to the output stream after this long is logged once (diagnostics only).
    static let writeStallSeconds: TimeInterval = 3
    static let connectTimeout: TimeInterval = 10
    /// Per candidate while collecting pairing candidates (`.collect`).
    static let inspectionConnectTimeout: TimeInterval = 4
    static let gattTimeout: TimeInterval = 5
    /// < `BridgeBLE.channelOpenWindow` (10 s), measured from the LE connection like the Bridge does.
    static let channelOpenTimeout: TimeInterval = 9

    private enum Phase: Equatable {
        case idle, waitingForBluetooth, scanning, connecting, readingInfo, openingChannel, open

        var text: String {
            switch self {
            case .idle: return "idle"
            case .waitingForBluetooth: return "waiting for Bluetooth"
            case .scanning: return "scanning"
            case .connecting: return "connecting"
            case .readingInfo: return "reading bridge info"
            case .openingChannel: return "opening channel"
            case .open: return "channel open"
            }
        }
    }

    private let queue: DispatchQueue
    private var central: CBCentralManager?
    private var monitoring = false

    // Current attempt. `attempt` is bumped by every start / end so late callbacks and timers are ignored.
    private var attempt: UInt64 = 0
    private var active = false
    private var phase = Phase.idle { didSet { status.phase = phase.text } }
    private var selector = BridgeBLESelector(preferredAddress: nil, hostVersions: BridgeProtocol.version...BridgeProtocol.version)
    private var scanDeadline = DispatchTime.now()
    private var scanTimer: DispatchWorkItem?
    private var stepTimer: DispatchWorkItem?
    private var candidate: CBPeripheral?
    private var connectedAt = DispatchTime.now()
    private var rejected = Set<UUID>()
    private var channel: CBL2CAPChannel?
    private var input: InputStream?
    private var output: OutputStream?
    private var pendingWrite: (data: Data, offset: Int, completion: (Error?) -> Void)?
    /// Diagnostics only (no behaviour depends on them): when the current write started (uptime seconds), the timer that
    /// logs a write still unfinished after `writeStallSeconds`, and whether that line was logged for this write. All
    /// touched on `queue` only; the timer is cancelled by every write end and by `tearDown`.
    private var writeStartedAt: Double?
    private var writeStallTimer: DispatchWorkItem?
    private var writeStallLogged = false
    /// In memory only, cleared by every `start`: the raw §14.2 value read from a peripheral during this attempt.
    private var knownValues: [UUID: [UInt8]] = [:]
    /// The attempt that issued `connect` for `candidate` (nil = none issued yet).
    private var connectAttempt: UInt64?
    /// Peripherals whose connection we cancelled and whose disconnect / failure callback has not arrived yet.
    private var cancelledConnections = Set<UUID>()
    /// `.collect` only: the open-window bridges read so far, the timer ending the collection window, and whether that
    /// window is over (the report then follows as soon as no inspection is in progress).
    private var collector = BridgeBLEPairingCollector(hostVersions: BridgeProtocol.version...BridgeProtocol.version)
    private var collectionTimer: DispatchWorkItem?
    private var collectionOver = false
    /// `.collect` only: every bridge peripheral the scan reported in this attempt (strong reference, latest advertised
    /// RSSI), so one due to be read again can be connected directly; and the timer for the next re-inspection.
    private var seenPeripherals: [UUID: (peripheral: CBPeripheral, rssi: Int?)] = [:]
    private var reinspectionTimer: DispatchWorkItem?
    /// RSSI of the current candidate from its advertisement (`status.rssi` shows the same).
    private var candidateRSSI: Int?
    /// `.ready` has been delivered for the open channel; bytes read before that are kept in `earlyBytes`
    /// and handed over right after `.ready` (the engine must be told the link is up first).
    private var readyDelivered = false
    private var earlyBytes = Data()

    init(callbackQueue: DispatchQueue) {
        queue = callbackQueue
        super.init()
    }

    /// Releases the connection without touching `status` (whose observer would form a weak reference to self).
    deinit {
        scanTimer?.cancel()
        stepTimer?.cancel()
        collectionTimer?.cancel()
        reinspectionTimer?.cancel()
        closeStreams()
        if let central, central.state == .poweredOn {
            if central.isScanning { central.stopScan() }
            if let candidate { central.cancelPeripheralConnection(candidate) }
        }
        candidate?.delegate = nil
        central?.delegate = nil
    }

    // MARK: - Monitoring (Bluetooth state)

    /// The manager is created at launch when a bridge is paired (the link is kept while the app is in
    /// the foreground): no system "Turn On Bluetooth" alert at each launch with Bluetooth off — the ESP32 card says it
    /// ("Bluetooth unavailable", with what to do) and the link comes up by itself once Bluetooth is on.
    private func makeCentral() -> CBCentralManager {
        CBCentralManager(delegate: self, queue: queue, options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }

    func startMonitoring() {
        monitoring = true
        if central == nil {
            // Creating the manager asks for Bluetooth permission the first time; only done once BLE is selected
            // and a connection is wanted. Its first state arrives via centralManagerDidUpdateState.
            central = makeCentral()
        } else {
            // Like NWPathMonitor: report the current state asynchronously after (re)starting.
            queue.async { [weak self] in
                guard let self, self.monitoring else { return }
                self.onAvailabilityChanged?(self.availability)
            }
        }
    }

    /// The manager is kept (an attempt may still be cancelled through it); only reporting stops.
    func stopMonitoring() {
        monitoring = false
    }

    private static func availability(for state: CBManagerState) -> BridgeCarrierAvailability {
        switch state {
        case .poweredOn, .unknown: return .available   // .unknown: not known yet; start() waits for .poweredOn
        case .resetting: return .unavailable(LocalizedText("Bluetooth is resetting", "蓝牙正在重置"))
        case .poweredOff: return .unavailable(LocalizedText("Bluetooth is off", "蓝牙已关闭"))
        case .unauthorized:
            return .unusable(LocalizedText("Bluetooth permission denied: allow Bluetooth under Settings > ESPCarKit "
                                            + "(or Settings > Privacy & Security > Bluetooth)",
                                           "蓝牙权限被拒绝：请在“设置”>“ESPCarKit”（或“设置”>“隐私与安全性”>“蓝牙”）中允许蓝牙"))
        case .unsupported:
            return .unusable(LocalizedText("this device does not support Bluetooth LE", "此设备不支持低功耗蓝牙"))
        @unknown default: return .unavailable(LocalizedText("Bluetooth state \(state.rawValue)", "蓝牙状态 \(state.rawValue)"))
        }
    }

    /// Log text only: `error domain=… code=… "…"`, or `error=nil`.
    private static func errorDetail(_ error: Error?) -> String {
        guard let error else { return "error=nil" }
        let ns = error as NSError
        return "error domain=\(ns.domain) code=\(ns.code) \"\(ns.localizedDescription)\""
    }

    /// A system error's own description (already in the system language), or "unknown error".
    private static func describeText(_ error: Error?) -> LocalizedText {
        error.map { LocalizedText(verbatim: $0.localizedDescription) } ?? LocalizedText("unknown error", "未知错误")
    }

    private static func describe(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn: return "on"
        case .poweredOff: return "off"
        case .resetting: return "resetting"
        case .unauthorized: return "unauthorized"
        case .unsupported: return "unsupported"
        case .unknown: return "unknown"
        @unknown default: return "state \(state.rawValue)"
        }
    }

    // MARK: - Attempt

    func start(_ configuration: ESP32TransportConfiguration) -> LocalizedText? {
        tearDown()
        attempt &+= 1
        active = true
        let engine = configuration.engineConfiguration(autoConnectEnabled: false)   // only its protocol versions are read
        let hostVersions = engine.minVersion...max(engine.minVersion, engine.maxVersion)
        let chosen: BridgeBLEPairingCandidate?
        if case .connect(let candidate) = pairingSearch { chosen = candidate } else { chosen = nil }
        selector = BridgeBLESelector(preferredAddress: configuration.bleBridgeAddress, hostVersions: hostVersions,
                                     excludedAddresses: excludedBridges, pairing: pairingSearch != .off,
                                     pairingAddress: chosen?.address)
        collector = BridgeBLEPairingCollector(hostVersions: hostVersions)
        collectionOver = false
        candidateRSSI = nil
        rejected = []
        // A value read in an earlier attempt may be stale (address still zero, old firmware, malformed).
        knownValues = [:]
        lastSearchFoundNoBridge = false
        connectedBridge = nil
        status.bridgeAddress = nil
        status.rssi = nil
        status.versions = nil
        status.pairingWindowSeen = false
        if central == nil { central = makeCentral() }
        let target: String
        switch pairingSearch {
        case .off: target = selector.preferredAddress.map { "bridge \($0)" } ?? "any bridge"
        case .collect: target = "bridges with an open pairing window (collecting candidates)"
        case .connect(let candidate): target = "the chosen \(candidate) to pair with"
        }
        DeviceLog.note("ESP32: BLE: looking for " + target
                       + (selector.preferredAddress == nil && !selector.excludedAddresses.isEmpty
                          ? " except \(selector.excludedAddresses.count) rejected earlier" : ""))
        scanDeadline = .now() + Self.scanTimeout
        let gen = attempt
        let work = DispatchWorkItem { [weak self] in
            guard let self, gen == self.attempt, self.active else { return }
            self.scanTimer = nil
            if self.phase == .waitingForBluetooth {
                self.finish(.closed(LocalizedText("Bluetooth not ready within \(Int(Self.scanTimeout)) s",
                                                  "蓝牙在 \(Int(Self.scanTimeout)) 秒内未就绪")))
            } else if self.phase == .scanning, self.collector.firstCandidateAt == nil, self.pairingSearch != .collect {
                self.giveUpSearch()
            }
            // Otherwise a candidate is being tried (its own timeouts apply, and the search ends after it), or a pairing
            // search is running (it keeps looking until the collection window or the transport's pairing deadline ends it).
        }
        scanTimer = work
        queue.asyncAfter(deadline: scanDeadline, execute: work)
        if central?.state == .poweredOn {
            beginSearch()
        } else {
            phase = .waitingForBluetooth
        }
        return nil
    }

    /// Bluetooth is on: scan, or (pairing with a chosen bridge) connect to that peripheral directly if iOS still knows it.
    private func beginSearch() {
        guard active, let central, central.state == .poweredOn else { return }
        if case .connect(let chosen) = pairingSearch,
           let peripheral = central.retrievePeripherals(withIdentifiers: [chosen.peripheralID]).first {
            tryCandidate(peripheral, rssi: chosen.rssi)
            return
        }
        startScan()
    }

    private func startScan() {
        guard active, let central, central.state == .poweredOn else { return }
        phase = .scanning
        central.scanForPeripherals(withServices: [CBUUID(nsuuid: BridgeBLE.serviceUUID)], options: nil)
    }

    /// The scan time is over and no bridge was chosen.
    private func giveUpSearch() {
        var reason = selector.notFoundText()
        var retryable = selector.notFound().retryable
        // A pairing search reads values through its collector (whose reasons say what was seen).
        if pairingSearch == .collect, case .none = collector.outcome {
            reason = collector.notFoundText
            retryable = true
        }
        lastSearchFoundNoBridge = active
        finish(retryable ? .closed(reason) : .failed(reason))
    }

    /// Ends the attempt itself and reports why (the owner's cancel afterwards is a no-op).
    private func finish(_ event: BridgeCarrierEvent) {
        guard active else { return }
        switch event {
        case .closed(let why), .failed(let why): status.lastProblem = why
        case .ready, .pairingCandidates: break
        }
        tearDown()
        let gen = attempt
        queue.async { [weak self] in
            // `attempt` was bumped by tearDown: compare with the value after it, so a new start() in between wins.
            guard let self, gen == self.attempt, !self.active else { return }
            self.onEvent?(event)
        }
    }

    func send(_ data: Data, completion: @escaping (Error?) -> Void) {
        let gen = attempt
        guard active, output != nil, pendingWrite == nil else {
            queue.async { [weak self] in
                guard let self, gen == self.attempt else { return }
                completion(BridgeCarrierError(LocalizedText("BLE send: no open channel", "BLE 发送：没有打开的通道")))
            }
            return
        }
        pendingWrite = (data, 0, completion)
        writeStartedAt = Self.uptime()
        writeStallLogged = false
        writePending()
        if pendingWrite != nil { armWriteStallTimer(gen: gen) }
    }

    /// Diagnostics only: logs once if the write that just started is still unfinished `writeStallSeconds` later.
    private func armWriteStallTimer(gen: UInt64) {
        writeStallTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, gen == self.attempt, self.active, let write = self.pendingWrite else { return }
            self.writeStallTimer = nil
            self.writeStallLogged = true
            let space = self.output?.hasSpaceAvailable.description ?? "n/a"
            let status = self.output.map { Self.streamStatusName($0.streamStatus) } ?? "n/a"
            DeviceLog.note("ESP32: BLE: write stalled: \(write.data.count - write.offset) of \(write.data.count) bytes still unwritten "
                           + "after \(Int(Self.writeStallSeconds)) s (output stream hasSpaceAvailable=\(space), status=\(status))")
        }
        writeStallTimer = work
        queue.asyncAfter(deadline: .now() + Self.writeStallSeconds, execute: work)
    }

    private static func streamStatusName(_ status: Stream.Status) -> String {
        switch status {
        case .notOpen: return "notOpen"
        case .opening: return "opening"
        case .open: return "open"
        case .reading: return "reading"
        case .writing: return "writing"
        case .atEnd: return "atEnd"
        case .closed: return "closed"
        case .error: return "error"
        @unknown default: return "unknown(\(status.rawValue))"
        }
    }

    /// Diagnostics only: the current write ended (completed or failed); cancels its timer.
    private func writeWatchEnded(completed: Bool) {
        writeStallTimer?.cancel()
        writeStallTimer = nil
        if writeStallLogged, let started = writeStartedAt {
            let word = completed ? "completed" : "failed"
            DeviceLog.note(String(format: "ESP32: BLE: stalled write \(word) after %.1f s", Self.uptime() - started))
        }
        writeStartedAt = nil
        writeStallLogged = false
    }

    /// On BLE `cancel` and `forceCancel` are the same: closing the channel (an L2CAP signalling request, not queued
    /// behind credit-blocked data) and dropping the LE connection is what §14.3 / §8.4 call "force close"; there is
    /// no graceful half-close (§14.4). Bytes already handed to the output stream but not yet sent may be lost.
    func cancel() { tearDown() }

    func forceCancel() { tearDown() }

    private func tearDown() {
        let wasActive = active
        attempt &+= 1
        active = false
        scanTimer?.cancel()
        scanTimer = nil
        stepTimer?.cancel()
        stepTimer = nil
        collectionTimer?.cancel()
        collectionTimer = nil
        reinspectionTimer?.cancel()
        reinspectionTimer = nil
        seenPeripherals = [:]
        if writeStallLogged, let started = writeStartedAt {
            DeviceLog.note(String(format: "ESP32: BLE: channel closed with a write stalled for %.1f s", Self.uptime() - started))
        }
        writeStallTimer?.cancel()
        writeStallTimer = nil
        writeStartedAt = nil
        writeStallLogged = false
        pendingWrite = nil
        closeStreams()
        readyDelivered = false
        earlyBytes = Data()
        channel = nil
        connectedBridge = nil
        if let central, central.state == .poweredOn {
            if central.isScanning { central.stopScan() }
            if let candidate, connectAttempt != nil {
                central.cancelPeripheralConnection(candidate)
                cancelledConnections.insert(candidate.identifier)
            }
        }
        connectAttempt = nil
        candidate?.delegate = nil
        candidate = nil
        phase = .idle
        if wasActive { DeviceLog.note("ESP32: BLE: connection closed") }
    }

    private func closeStreams() {
        for stream in [input as Stream?, output as Stream?].compactMap({ $0 }) {
            stream.delegate = nil
            stream.close()
        }
        input = nil
        output = nil
    }

    // MARK: - Candidates

    private func armStep(until deadline: DispatchTime, _ reason: LocalizedText) {
        stepTimer?.cancel()
        let gen = attempt
        let work = DispatchWorkItem { [weak self] in
            guard let self, gen == self.attempt, self.active else { return }
            self.stepTimer = nil
            DeviceLog.note("ESP32: BLE: \(reason.english)")
            self.candidateFailed(reason)
        }
        stepTimer = work
        queue.asyncAfter(deadline: deadline, execute: work)
    }

    /// The current candidate's connection / discovery / read failed. Normally that ends the attempt (as before); while
    /// collecting pairing candidates it only puts that peripheral back for later (another device must not stop the search),
    /// or, when its LE connection failed twice in a row, rules it out for the rest of the search (the collector decides).
    /// `connectionGone`: the failure is the connection's own end (no disconnect callback follows a cancel then).
    private func candidateFailed(_ why: LocalizedText, connectionGone: Bool = false) {
        if pairingSearch == .collect {
            guard let peripheral = candidate else { return }
            let skip = phase == .connecting   // the LE connection itself (failure callback or connect timeout)
                ? collector.connectFailed(peripheralID: peripheral.identifier, reason: why.english, now: Self.uptime())
                : collector.inspectionFailed(peripheralID: peripheral.identifier, reason: why.english, now: Self.uptime())
            endInspection(skip, connectionGone: connectionGone)
        } else {
            finish(.closed(why))
        }
    }

    private func tryCandidate(_ peripheral: CBPeripheral, rssi: Int?) {
        guard let central else { return }
        reinspectionTimer?.cancel()   // `.collect` only; it is armed again when this inspection ends
        reinspectionTimer = nil
        central.stopScan()
        candidate = peripheral
        candidateRSSI = rssi
        peripheral.delegate = self
        status.rssi = rssi
        status.bridgeAddress = nil
        status.versions = nil
        phase = .connecting
        DeviceLog.note("ESP32: BLE: bridge candidate \(peripheral.identifier)" + (rssi.map { " RSSI \($0) dBm" } ?? "") + ", connecting")
        connectAttempt = attempt
        central.connect(peripheral, options: nil)
        let timeout = pairingSearch == .collect ? Self.inspectionConnectTimeout : Self.connectTimeout
        armStep(until: .now() + timeout, LocalizedText("LE connection not established within \(Int(timeout)) s",
                                                       "LE 连接未在 \(Int(timeout)) 秒内建立"))
    }

    /// Not this one: disconnect it, remember to skip it during this attempt, keep scanning while time is left.
    private func rejectCandidate(_ why: String) {
        guard let peripheral = candidate else { return }
        switch pairingSearch {
        case .collect:
            // No bridge service / characteristic: not a bridge, not read again in this search.
            return endInspection(collector.ruleOut(peripheralID: peripheral.identifier, reason: why))
        case .connect(let chosen):
            // Only the chosen peripheral is ever tried: when it is not usable any more, pairing ends here.
            DeviceLog.note("ESP32: BLE: chosen bridge not usable: \(why)")
            return finish(.closed(LocalizedText("the chosen bridge \(chosen.address) cannot be paired now (\(why))",
                                                "所选桥接器 \(chosen.address) 现在无法配对（\(why)）")))
        case .off:
            break
        }
        DeviceLog.note("ESP32: BLE: skipping \(peripheral.identifier): \(why)")
        rejected.insert(peripheral.identifier)
        stepTimer?.cancel()
        stepTimer = nil
        if let central, central.state == .poweredOn {
            central.cancelPeripheralConnection(peripheral)
            cancelledConnections.insert(peripheral.identifier)
        }
        peripheral.delegate = nil
        candidate = nil
        connectAttempt = nil
        status.rssi = nil
        if DispatchTime.now() < scanDeadline {
            startScan()
        } else {
            giveUpSearch()
        }
    }

    private func considerValue(_ bytes: [UInt8], from peripheral: CBPeripheral) {
        knownValues[peripheral.identifier] = bytes
        if let info = try? BridgeBLEAdvertisedInfo(parsing: bytes) {
            status.bridgeAddress = info.localAddress.description
            status.versions = "\(info.versionMin)…\(info.versionMax)"
        }
        if pairingSearch == .collect {
            return inspected(bytes, from: peripheral)
        }
        switch selector.consider(bytes) {
        case .use(let info):
            phase = .openingChannel
            connectedBridge = info
            DeviceLog.note("ESP32: BLE: using bridge \(info), opening the L2CAP channel")
            peripheral.openL2CAPChannel(CBL2CAPPSM(info.psm))
            armStep(until: connectedAt + Self.channelOpenTimeout,
                    LocalizedText("L2CAP channel not open within \(Int(Self.channelOpenTimeout)) s of the LE connection",
                                  "LE 连接后 \(Int(Self.channelOpenTimeout)) 秒内 L2CAP 通道未打开"))
        case .skip(let why):
            rejectCandidate(why)
        case .stop(let why):
            DeviceLog.note("ESP32: BLE: \(why)")
            // The selector's reason (versions, address) is technical detail inside the sentence.
            finish(.failed(LocalizedText(why, "无法使用此桥接器（\(why)）")))
        }
    }

    // MARK: - Pairing candidates (`.collect`)

    private static func uptime() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }

    /// `.collect`: the scan reported a bridge peripheral. It is remembered (for re-inspection) and inspected now if
    /// nothing else is being inspected and the collector allows it (never read, or due to be read again).
    private func discoveredWhileCollecting(_ peripheral: CBPeripheral, rssi: Int?) {
        guard active, !collectionOver else { return }
        seenPeripherals[peripheral.identifier] = (peripheral, rssi)
        guard phase == .scanning, candidate == nil, collector.mayInspect(peripheral.identifier, now: Self.uptime()) else { return }
        tryCandidate(peripheral, rssi: rssi)
    }

    /// The characteristic of an inspected peripheral was read: record it (if its window is open) and disconnect.
    private func inspected(_ bytes: [UInt8], from peripheral: CBPeripheral) {
        switch collector.record(peripheralID: peripheral.identifier, rssi: candidateRSSI, value: bytes, now: Self.uptime()) {
        case .success(let found):
            DeviceLog.note("ESP32: BLE: pairing candidate \(found)")
            status.pairingWindowSeen = true
            armCollectionTimer()
            endInspection(nil)
        case .failure(let skip):
            // A closed window (or an address still zero) is read again later; the collector says when.
            endInspection(skip)
        }
    }

    /// From the first candidate on the search goes on for the collection window, then reports (bounded by the
    /// transport's pairing deadline, which cancels the attempt).
    private func armCollectionTimer() {
        guard collectionTimer == nil, !collectionOver, let deadline = collector.collectionDeadline else { return }
        let now = Self.uptime()
        let gen = attempt
        let work = DispatchWorkItem { [weak self] in
            guard let self, gen == self.attempt, self.active else { return }
            self.collectionTimer = nil
            self.collectionOver = true
            // An inspection in progress is finished first (its own timeouts bound it); `endInspection` reports then.
            if self.phase == .scanning { self.reportCandidates() }
        }
        collectionTimer = work
        queue.asyncAfter(deadline: .now() + max(0, deadline - now), execute: work)
    }

    /// Done with the inspected peripheral (`skip`: why it is not a candidate and whether / when it is read again; nil =
    /// it is one): drop its connection, then go on collecting (the collector decides about later re-inspections) or
    /// report. The search never gives up by itself: the collection window or the transport's pairing deadline ends it.
    private func endInspection(_ skip: BridgeBLEPairingSkip?, connectionGone: Bool = false) {
        guard let peripheral = candidate else { return }
        if let skip {
            let next = skip.retryAt.map { String(format: "; reading it again in %.1f s", max(0, $0 - Self.uptime())) }
                ?? "; not read again in this search"
            DeviceLog.note("ESP32: BLE: not a pairing candidate: \(peripheral.identifier): \(skip.reason)" + next)
        }
        stepTimer?.cancel()
        stepTimer = nil
        if !connectionGone, let central, central.state == .poweredOn, connectAttempt != nil {
            central.cancelPeripheralConnection(peripheral)
            cancelledConnections.insert(peripheral.identifier)
        }
        peripheral.delegate = nil
        candidate = nil
        candidateRSSI = nil
        connectAttempt = nil
        status.rssi = nil
        if collectionOver {
            reportCandidates()
        } else {
            startScan()   // new bridges are inspected as the scan reports them
            scheduleReinspection()
        }
    }

    /// `.collect`: arms the timer for the next peripheral due to be read again (earliest first). Nothing is armed while
    /// an inspection runs (its end arms it again).
    private func scheduleReinspection() {
        reinspectionTimer?.cancel()
        reinspectionTimer = nil
        guard active, pairingSearch == .collect, !collectionOver, candidate == nil,
              let next = collector.nextReinspection(among: Set(seenPeripherals.keys)) else { return }
        let gen = attempt
        let work = DispatchWorkItem { [weak self] in
            guard let self, gen == self.attempt, self.active else { return }
            self.reinspectionTimer = nil
            self.reinspectDue()
        }
        reinspectionTimer = work
        queue.asyncAfter(deadline: .now() + max(0, next.at - Self.uptime()), execute: work)
    }

    /// The re-inspection timer fired: connect to the peripheral that is due (the scan need not report it again).
    private func reinspectDue() {
        guard active, pairingSearch == .collect, !collectionOver, phase == .scanning, candidate == nil else { return }
        guard let next = collector.nextReinspection(among: Set(seenPeripherals.keys)), next.at <= Self.uptime(),
              let seen = seenPeripherals[next.peripheralID] else {
            return scheduleReinspection()
        }
        tryCandidate(seen.peripheral, rssi: seen.rssi)
    }

    /// The collection window is over: hand the candidates to the transport (the attempt ends; nothing stays connected).
    private func reportCandidates() {
        let list = collector.sortedCandidates
        guard !list.isEmpty else { return giveUpSearch() }
        DeviceLog.note("ESP32: BLE: \(list.count) pairing candidate(s) found; waiting for the user's choice")
        finish(.pairingCandidates(list))
    }

    // MARK: - Stream I/O

    private func readAvailable() {
        guard let input else { return }
        let gen = attempt
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var failed = false
        while input.hasBytesAvailable {
            let n = input.read(&buffer, maxLength: buffer.count)
            if n > 0 {
                received.append(buffer, count: n)
            } else {
                failed = n < 0   // 0: end of stream, reported by .endEncountered
                break
            }
        }
        if !received.isEmpty {
            if readyDelivered {
                onReceive?(received)
                guard gen == attempt else { return }
            } else {
                earlyBytes.append(received)   // handed over right after `.ready` (didOpen)
            }
        }
        if failed { finish(.closed(LocalizedText("BLE read failed: ", "BLE 读取失败：") + Self.describeText(input.streamError))) }
    }

    /// Writes as much of the current send as the stream takes; the rest waits for `.hasSpaceAvailable` (L2CAP
    /// credits, §14.3 — the transport's backpressure). Each write is at most the Bridge's MTU, so one write never
    /// asks for more than one SDU; segmentation into K-frames is the stack's.
    private func writePending() {
        guard var write = pendingWrite, let output else { return }
        while write.offset < write.data.count, output.hasSpaceAvailable {
            let chunk = min(write.data.count - write.offset, BridgeBLE.bridgeMTU)
            let offset = write.offset
            let n = write.data.withUnsafeBytes { raw -> Int in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return output.write(base + offset, maxLength: chunk)
            }
            if n < 0 {
                pendingWrite = nil
                writeWatchEnded(completed: false)
                let completion = write.completion
                let error = BridgeCarrierError(LocalizedText("BLE send: ", "BLE 发送失败：") + Self.describeText(output.streamError))
                let gen = attempt
                queue.async { [weak self] in
                    guard let self, gen == self.attempt else { return }
                    completion(error)
                }
                return
            }
            if n == 0 { break }
            write.offset += n
        }
        guard write.offset >= write.data.count else {
            pendingWrite = write
            return
        }
        pendingWrite = nil
        writeWatchEnded(completed: true)
        let completion = write.completion
        let gen = attempt
        queue.async { [weak self] in
            guard let self, gen == self.attempt else { return }
            completion(nil)
        }
    }

}

// MARK: - CBCentralManagerDelegate

extension BLEBridgeCarrier: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        let state = central.state
        // Off / resetting / unauthorized: every connection is gone and no disconnect callback is guaranteed.
        if state != .poweredOn { cancelledConnections.removeAll() }
        status.bluetoothState = Self.describe(state)
        DeviceLog.note("ESP32: BLE: Bluetooth \(Self.describe(state))")
        let a = Self.availability(for: state)
        if a != availability {
            availability = a
            if monitoring { onAvailabilityChanged?(a) }   // may cancel / fail the attempt
        }
        guard active else { return }
        switch state {
        case .poweredOn:
            if phase == .waitingForBluetooth { beginSearch() }
        case .unknown:
            break
        default:
            // Every CoreBluetooth object of the attempt is invalid now; no disconnect callback is guaranteed.
            if case .unusable(let why) = a {
                finish(.failed(why))
            } else {
                finish(.closed(LocalizedText("BLE: Bluetooth \(Self.describe(state))", "BLE：蓝牙状态 \(Self.describe(state))")))
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        // Collecting pairing candidates: bridges are read again while the search runs (the collector decides when).
        if pairingSearch == .collect {
            return discoveredWhileCollecting(peripheral, rssi: RSSI.intValue == 127 ? nil : RSSI.intValue)
        }
        guard active, phase == .scanning, candidate == nil, !rejected.contains(peripheral.identifier) else { return }
        // Pairing with a chosen bridge: exactly that peripheral, nothing else.
        if case .connect(let chosen) = pairingSearch, peripheral.identifier != chosen.peripheralID { return }
        // 127 = RSSI not available.
        let rssi = RSSI.intValue == 127 ? nil : RSSI.intValue
        if let known = knownValues[peripheral.identifier], let why = selector.skipWithoutConnecting(cachedValue: known) {
            DeviceLog.note("ESP32: BLE: skipping \(peripheral.identifier) without connecting: \(why)")
            rejected.insert(peripheral.identifier)
            return
        }
        tryCandidate(peripheral, rssi: rssi)
    }

    /// A didFailToConnect / didDisconnectPeripheral counts only for the connection the current attempt issued itself.
    /// The first such callback after we cancelled a connection to this peripheral belongs to that cancelled one.
    private func isOwnConnectionCallback(_ peripheral: CBPeripheral, _ what: String) -> Bool {
        let own = active && peripheral === candidate && connectAttempt == attempt
        if cancelledConnections.remove(peripheral.identifier) != nil {
            if own { DeviceLog.note("ESP32: BLE: ignoring a late \(what) of \(peripheral.identifier) from a cancelled connection") }
            return false
        }
        return own
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard active, peripheral === candidate, connectAttempt == attempt, phase == .connecting else { return }
        // Connected: a disconnect of the cancelled earlier connection can no longer follow.
        cancelledConnections.remove(peripheral.identifier)
        connectedAt = .now()
        phase = .readingInfo
        DeviceLog.note("ESP32: BLE: LE connected to \(peripheral.identifier), reading bridge info")
        // Discovery + read must leave time to open the channel within the Bridge's 10 s window (§14.4).
        armStep(until: connectedAt + Self.gattTimeout,
                LocalizedText("bridge info not read within \(Int(Self.gattTimeout)) s of the LE connection",
                              "LE 连接后 \(Int(Self.gattTimeout)) 秒内未读取到桥接器信息"))
        peripheral.discoverServices([CBUUID(nsuuid: BridgeBLE.serviceUUID)])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard isOwnConnectionCallback(peripheral, "connect failure") else { return }
        candidateFailed(LocalizedText("BLE connect failed: ", "BLE 连接失败：") + Self.describeText(error), connectionGone: true)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        // The stream can end first (tearDown cancels the connection), so this callback may arrive after the close and be
        // filtered below; log it anyway, or the error code (e.g. supervision timeout) is lost.
        if cancelledConnections.contains(peripheral.identifier) {
            DeviceLog.note("ESP32: BLE: disconnected after close (peripheral \(peripheral.identifier), \(Self.errorDetail(error)))")
        }
        guard isOwnConnectionCallback(peripheral, "disconnect") else { return }
        // Its own line, not "BLE: connection closed" (rate-limited as the reconnect loop): firmware diagnostics need every one.
        DeviceLog.note("ESP32: BLE: disconnected (peripheral \(peripheral.identifier), \(Self.errorDetail(error)))")
        candidateFailed(LocalizedText("BLE disconnected", "BLE 已断开")
                            + (error.map { LocalizedText(": ", "：") + LocalizedText(verbatim: $0.localizedDescription) }
                               ?? LocalizedText(verbatim: "")),
                        connectionGone: true)
    }
}

// MARK: - CBPeripheralDelegate

extension BLEBridgeCarrier: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard active, peripheral === candidate, phase == .readingInfo else { return }
        if let error {
            return candidateFailed(LocalizedText("BLE service discovery failed: ", "BLE 服务发现失败：") + Self.describeText(error))
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == CBUUID(nsuuid: BridgeBLE.serviceUUID) }) else {
            return rejectCandidate("no bridge service")
        }
        peripheral.discoverCharacteristics([CBUUID(nsuuid: BridgeBLE.infoCharacteristicUUID)], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard active, peripheral === candidate, phase == .readingInfo else { return }
        if let error {
            return candidateFailed(LocalizedText("BLE characteristic discovery failed: ", "BLE 特征发现失败：")
                                    + Self.describeText(error))
        }
        guard let characteristic = service.characteristics?.first(where: {
            $0.uuid == CBUUID(nsuuid: BridgeBLE.infoCharacteristicUUID)
        }) else {
            return rejectCandidate("no bridge info characteristic")
        }
        peripheral.readValue(for: characteristic)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard active, peripheral === candidate, phase == .readingInfo,
              characteristic.uuid == CBUUID(nsuuid: BridgeBLE.infoCharacteristicUUID) else { return }
        if let error {
            return candidateFailed(LocalizedText("BLE bridge info read failed: ", "BLE 桥接器信息读取失败：") + Self.describeText(error))
        }
        considerValue([UInt8](characteristic.value ?? Data()), from: peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: Error?) {
        guard active, peripheral === candidate, phase == .openingChannel else { return }
        if let error {
            DeviceLog.note("ESP32: BLE: L2CAP channel open failed (\(Self.errorDetail(error)))")
            return finish(.closed(LocalizedText("L2CAP channel open failed: ", "L2CAP 通道打开失败：") + Self.describeText(error)))
        }
        guard let channel else { return finish(.closed(LocalizedText("L2CAP channel open failed", "L2CAP 通道打开失败"))) }
        stepTimer?.cancel()
        stepTimer = nil
        scanTimer?.cancel()
        scanTimer = nil
        self.channel = channel
        let input: InputStream = channel.inputStream
        let output: OutputStream = channel.outputStream
        self.input = input
        self.output = output
        for stream in [input as Stream, output as Stream] { stream.delegate = self }
        CFReadStreamSetDispatchQueue(input as CFReadStream, queue)
        CFWriteStreamSetDispatchQueue(output as CFWriteStream, queue)
        // Stream events may be queued before the `.ready` below: bytes read until `.ready` has been delivered are
        // kept in `earlyBytes` (readAvailable) and handed over right after it, so none is lost and the engine is
        // told the link is up before it sees any byte.
        readyDelivered = false
        earlyBytes = Data()
        input.open()
        output.open()
        phase = .open
        DeviceLog.note(String(format: "ESP32: BLE: L2CAP channel open (PSM 0x%04X), starting handshake", channel.psm))
        let gen = attempt
        queue.async { [weak self] in
            guard let self, gen == self.attempt, self.active else { return }
            self.readyDelivered = true
            self.onEvent?(.ready)
            guard gen == self.attempt, self.active, !self.earlyBytes.isEmpty else { return }
            let early = self.earlyBytes
            self.earlyBytes = Data()
            self.onReceive?(early)
        }
    }
}

// MARK: - StreamDelegate

extension BLEBridgeCarrier: StreamDelegate {
    func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        guard active, aStream === input || aStream === output else { return }
        switch eventCode {
        case .openCompleted:
            break
        case .hasBytesAvailable:
            readAvailable()
        case .hasSpaceAvailable:
            writePending()
        case .errorOccurred:
            finish(.closed(LocalizedText("BLE stream error: ", "BLE 数据流错误：") + Self.describeText(aStream.streamError)))
        case .endEncountered:
            finish(.closed(LocalizedText("L2CAP channel closed", "L2CAP 通道已关闭")))
        default:
            break
        }
    }
}
