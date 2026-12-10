// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// Glue between the ESP32 bridge transport (ESP32Transport), the wireless CarPlay bootstrap
// (WirelessCarPlaySession) and the existing AirPlay receiver (NativeReceiver, driven by ReceiverViewController).
//
// Lifecycle:
// - `start(...)` is called once the receiver is listening in "Receive" mode.
//   It creates a WirelessCarPlaySession on the (shared, long-lived) ESP32Transport.
// - Bluetooth / RFCOMM drops and iAP2 link failures never stop the receiver (the coordinator holds no reference
//   to it). Automatic recovery (`BootstrapRecoveryPolicy`, always on) resets the RFCOMM session when the iAP2 link died, the bootstrap stalled, or an AirPlay session ended
//   without a new one; never while an AirPlay control connection is active, never without an open RFCOMM session
//   (re-opening a closed one is the bridge's own auto-connect, which is always on), with a growing gap between
//   consecutive automatic resets (cleared only by an established AirPlay session: first video frame, or a
//   control connection open ≥ 30 s), giving up after a maximum number of resets, and not at all after the
//   phone rejected identification / authentication (until the next Connect, which restarts the bootstrap).
// - `receiverStopped()` (receiver stop) stops the session if `start` was used: RFCOMM auto-connect off, the RFCOMM
//   session (or a page in progress) closed, iAP2 torn down. The bridge link stays up (see below).
// - The bridge link (Bluetooth LE to the ESP32) is kept while the app is in the foreground and a bridge is paired,
//   decided in one place, `applyLinkPolicy`, from `linkPolicy` (`BridgeLinkPolicy`,
//   DeviceModel) and the transport's own facts: connected when the app becomes active (launch, return from the
//   background), released when it enters the background, never while not paired, left to a bridge pairing while one
//   runs, and not retried automatically after a failure that retrying cannot fix until Connect / Try Again / Pair or the
//   return to the app. The transport reconnects by itself after any other loss (slower once the bridge has not been
//   found for a minute, `BridgeSearchPacing`). Sessions and screens do not connect or release it. While CarPlay runs (the bootstrap is
//   started and an AirPlay control connection is open, `airPlayActive`) the bridge is not searched for again (to save power):
//   `ESP32Transport.setLinkSearchPaused`, set at every decision; a link that is up is kept,
//   and a lost one is searched for again as soon as the last control connection closes or the bootstrap stops. A link
//   that came back during CarPlay would be of no use: RFCOMM auto-connect stays held off until AirPlay has ended.
// - While an AirPlay control connection is active (and for a short debounce after the last one closed), the
//   session holds StartSession (`holdsStartSession`): a newly opened RFCOMM session still identifies and
//   authenticates (healthy link, updates flow) but the phone is not invited a second time. When the hold is
//   released, a 0x4300 held on the current link is answered (`answerHeldStartSession`).
// - Bluetooth is not touched while AirPlay is active (PlayPort's rule): an RFCOMM session that closes while a
//   control connection is open is not reopened by the bridge's auto-connect until AirPlay has ended (+ the
//   hold debounce). An RFCOMM session that is open during AirPlay is left alone. "Scan for iPhone" (plain or
//   "Disconnect phone & scan") is refused while AirPlay is active (`scanBlockedByAirPlay`).
// - The iPhone's `disableBluetooth` request (after RECORD, `POST /command`) is logged and NOT honoured: Bluetooth stays up
//   during CarPlay. (Honouring it, as Showcase does, would close RFCOMM, keep Bluetooth off until AirPlay ended + the
//   hold debounce, then reconnect and re-invite.)
//   The kept link lets Fit to Window invite the phone again without paging it (`beginFastRefit` / `fastRefitInvite`).
// - The app's phone list (`phoneStore`) is owned here, with its queue of bond deletions for removed phones: they run
//   whenever the bridge link becomes ready (whatever screen is shown), never for the phone of the running session;
//   an entry is dropped when its phone was added again meanwhile.
// - The bridge's RFCOMM auto-connect (what reaches the phone) is switched in one place, `applyAutoConnectPolicy`, from
//   the facts in `autoConnectPolicy` (`BridgeAutoConnectPolicy`, DeviceModel): on while a session runs (and for Pair
//   Again), off otherwise, off while Add iPhone is open (`holdAutoConnectForAddPhone` / `releaseAutoConnectHold`; the
//   sheet opens the RFCOMM session to the chosen phone itself) and while Bluetooth is held off during AirPlay (only
//   after the phone or the bridge dropped RFCOMM mid-AirPlay; `disableBluetooth` changes nothing). It is
//   applied after every change of those facts, so `start` always switches it on for the selected phone, whatever a
//   screen did before (see `BridgeAutoConnectPolicy`).
// - Outside a session the bridge link is up but auto-connect is off: the bridge never pages the iPhone unless the user
//   tapped Connect (or Pair Again, Add iPhone's connect to the chosen phone). The RFCOMM session that a session, Add
//   iPhone or Pair Again opened is closed when it ends (`stop`, `closePhoneConnectionAfterScreen`, `endPhoneRepair`).
//
// Threading: main queue only (ESP32Transport and the session use `.main` as callback queue).
// Secrets: the Wi-Fi passphrase (from the Setup tab) and the Bridge PSK are never logged.
import Foundation
import ESPBridge
import WirelessCarPlay
import TDSCarKitCore
import DeviceModel
import AppLocalization

/// `AccessoryAuthenticator` backed by the app's MFi `AccessoryIdentity` (TDSCarKitCore).
struct AccessoryIdentityAuthenticator: AccessoryAuthenticator {
    let identity: AccessoryIdentity
    var certificate: Data { identity.certificateChain }
    func sign(challenge: Data) throws -> Data { try identity.sign(challenge: challenge) }
}

/// What the AirPlay receiver side looks like, for the ESP32 screen's Diagnostics. Fed by ReceiverViewController hooks.
struct ReceiverDiagnostics {
    var running = false
    var listeningPort: UInt16?
    var bonjourState = "—"
    var controlConnections = 0
    var mediaState = "—"
    var videoFrames = 0
}

struct BridgePairingRequest: Equatable {
    var address: String
    var numericValue: UInt32
    var showNumeric: Bool
    /// The 6-digit number to compare with the phone.
    var displayNumber: String { String(format: "%06u", numericValue) }
}

/// Combined snapshot for the UI (poll it; do not observe every change).
struct WirelessBridgeStatus {
    var transport: ESP32TransportStatus
    var configuration: ESP32TransportConfiguration
    /// nil when no bootstrap session has been created yet.
    var session: WirelessCarPlayStatus?
    var started: Bool
    /// StartSession (0x4301) is held because an AirPlay session is active.
    var startSessionHeld: Bool
    /// The automatic recovery's state in words ("idle", "paused: AirPlay active", "backoff 40 s (…)", …).
    var recoveryState: String
    var automaticResets: Int
    var receiver: ReceiverDiagnostics
    /// StartSession vs. RTSP control connection correlation.
    var invitationNote: String?
    var pendingPairing: BridgePairingRequest?
    /// Devices found by the current / last "Scan for iPhone" (cleared at each scan start).
    var scanResults: [InquiryResultEvent]
    /// Outcome of the last scan request ("3 devices found", "not started: …"); nil while none / scanning.
    var scanNote: String?
    /// Scanning is refused because AirPlay (CarPlay) is active (`WirelessBridgeCoordinator.scanBlockedByAirPlay`).
    var scanBlockedByAirPlay: Bool
    /// Fit to Window waits between its Disconnect and its Connect (`WirelessBridgeCoordinator.connectPending`).
    var connectPending: Bool = false
    /// Fit to Window's fast path runs (`WirelessBridgeCoordinator.fastRefitActive`).
    var fastRefitActive: Bool = false
    /// StartSession was sent but the phone has not made an RTSP control connection within `controlConnectionGraceSeconds`.
    var invitationUnanswered: Bool = false
}

final class WirelessBridgeCoordinator {
    /// 0x1D01 model / manufacturer for this app (instead of PlayPort's placeholders).
    static let accessoryModel = "ESPCarKit"
    static let accessoryManufacturer = "ESPCarKit"
    /// 0x1D01 group 10 External Accessory protocol (nil omits the group). This is PlayPort's own protocol name,
    /// kept as the package default.
    static let externalAccessoryProtocol: String? = "com.shilapi.xcertplay"
    /// After a StartSession, how long to wait for the phone's RTSP control connection before flagging it.
    static let controlConnectionGraceSeconds: TimeInterval = 15
    /// Raw-mode (no session) RFCOMM data lines logged per transport session.
    private static let rawDataLogLimit = 200

    private(set) lazy var transport: ESP32Transport = makeTransport()
    /// The iPhones added on the Display tab, and the queue of their bridge bonds still to delete.
    let phoneStore = PhoneStore(storage: UserDefaults.standard)
    /// The bridge's name from its last handshake, shown on the ESP32 card while it is not connected. Cleared by Forget.
    static let lastBridgeNameDefaultsKey = "Devices.bridgeName.v1"
    /// Bond deletions sent and not answered yet (each address at most once at a time).
    private var bondDeletionsInFlight = Set<BDAddr>()
    /// The facts that decide whether the bridge's RFCOMM auto-connect runs, and the only record of them: `started`,
    /// `autoConnectHeldForAddPhone` and `bluetoothSuppressedForAirPlay` read it. Changed
    /// only through its event methods, each followed by `applyAutoConnectPolicy`.
    private var autoConnectPolicy = BridgeAutoConnectPolicy()
    /// The facts of its own that decide whether the bridge link is kept up (app active, Forget running, stopped after a
    /// failure); the rest (paired, pairing running, the transport's state) is read from the transport at each decision.
    /// Changed only through its event methods, each followed by `applyLinkPolicy`.
    private var linkPolicy = BridgeLinkPolicy()
    /// Add iPhone is open: RFCOMM auto-connect is off until it closes.
    var autoConnectHeldForAddPhone: Bool { autoConnectPolicy.heldForAddPhone }
    private(set) var session: WirelessCarPlaySession?
    /// The wireless bootstrap runs (`start` until `stop`).
    var started: Bool { autoConnectPolicy.sessionRunning }
    /// Some control connection of the current AirPlay session reached RECORD (reset when the last one closes).
    private var anyControlReachedRecord = false
    /// The session holds StartSession because AirPlay is (or was just) active.
    private(set) var startSessionHeld = false
    private(set) var receiverDiagnostics = ReceiverDiagnostics()
    /// Automatic RFCOMM session resets since launch.
    private(set) var automaticResetCount = 0
    private(set) var pendingPairing: BridgePairingRequest?
    /// "Scan for iPhone" (BRIDGE_PROTOCOL.md §5.11): results of the current / last scan, cleared at each scan start.
    private(set) var scanResults: [InquiryResultEvent] = []
    /// Shown as `WirelessBridgeStatus.scanNote` (in the language of the moment it is read).
    private(set) var scanNote: LocalizedText?
    /// INQUIRY_START duration: 8 × 1.28 s ≈ 10 s.
    static let scanDurationUnits: UInt8 = 8

    var onPairingRequest: ((BridgePairingRequest) -> Void)?
    var onPairingComplete: ((_ address: String, _ success: Bool) -> Void)?

    private var lastStartSessionAt: Date?
    /// Id of the session-start capture of the current bootstrap (`DiagnosticLog.markBootstrapStart`).
    private var currentCaptureID: Int?
    private var controlSinceStartSession = false
    /// The last invitation got no RTSP control connection within the grace time (cleared by a control connection, a new
    /// StartSession, a session start / stop). Only drives the card hint; no behaviour depends on it.
    private var invitationUnanswered = false
    private var controlWatchdog: DispatchWorkItem?
    private var rawDataLines = 0
    private var releaseHoldWork: DispatchWorkItem?
    /// A video frame arrived since the first of the current control connections opened.
    private var videoSinceControlConnected = false
    /// RFCOMM auto-connect is off until AirPlay has ended (`suppressBluetoothForAirPlay`): the RFCOMM session closed
    /// during AirPlay without our asking (the phone or the bridge dropped it). Never because of the iPhone's
    /// `disableBluetooth`, which is not honoured.
    var bluetoothSuppressedForAirPlay: Bool { autoConnectPolicy.heldOffDuringAirPlay }
    /// Fit to Window's fast path runs (`beginFastRefit` … `endFastRefit`): the AirPlay session was ended on purpose
    /// and the phone is invited again over the kept link, so the end of the control connections neither starts the
    /// hold debounce nor counts as "AirPlay ended" for the recovery policy.
    private(set) var fastRefitActive = false
    /// The "gave up" line was written for the current give-up.
    private var loggedGaveUp = false
    /// Wait this long with zero AirPlay control connections before StartSession is no longer held.
    private static let releaseHoldDebounceSeconds: TimeInterval = 4

    // Automatic recovery: the pure policy decides, this class executes on the main queue with one timer. Always on.
    private var recovery = BootstrapRecoveryPolicy()
    private var recoveryTimer: DispatchWorkItem?
    private var recoveryTimerDeadline: Double?
    private var recoveryEvaluationQueued = false
    private var bootstrapCount = 0
    /// Monotonic seconds for the recovery policy.
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    /// Wi-Fi channel sent in 0x5703. 0 = "unknown", PlayPort's default. The app cannot read the real channel of
    /// the Wi-Fi network, and the app has no channel setting, so it always sends 0.
    private static let wifiChannel: UInt8 = 0

    private let log = DiagnosticLog.shared

    private func makeTransport() -> ESP32Transport {
        let transport = ESP32Transport(callbackQueue: .main)
        transport.onPairingRequest = { [weak self] address, value, showNumeric in
            guard let self else { return }
            let request = BridgePairingRequest(address: address, numericValue: value, showNumeric: showNumeric)
            self.pendingPairing = request
            self.log.append(.bridge, "pairing request from \(address)" + (showNumeric ? " (number \(request.displayNumber))" : ""))
            self.onPairingRequest?(request)
        }
        transport.onPairingComplete = { [weak self] address, success, bonded in
            guard let self else { return }
            if self.pendingPairing?.address == address { self.pendingPairing = nil }
            self.log.append(.bridge, "pairing with \(address) \(success ? "succeeded" : "failed")\(bonded ? ", bonded" : "")")
            self.onPairingComplete?(address, success)
        }
        // Scan results / end are logged by ESP32Transport (module BRIDGE, redacted); only kept here for the debug
        // screen. A second report for an address (§6.9: the name the first one lacked) replaces the entry in place.
        // The engine caps the list (64 devices), so this one inherits the cap.
        transport.onInquiryResult = { [weak self] result in
            guard let self else { return }
            if let index = self.scanResults.firstIndex(where: { $0.address == result.address }) {
                self.scanResults[index] = result
            } else {
                self.scanResults.append(result)
            }
        }
        transport.onInquiryComplete = { [weak self] end in
            guard let self else { return }
            let notShown = self.transport.inquiryResultsNotShown
            let count = self.scanResults.count
            let notShownNote = notShown > 0
                ? LocalizedText("; \(notShown) more device(s) not listed (list limited to \(count))",
                                "；另有 \(notShown) 台设备未列出（列表最多 \(count) 台）")
                : LocalizedText(verbatim: "")
            let found = LocalizedText("\(count) device(s) found", "找到 \(count) 台设备")
            switch end {
            case .completed(let e):
                var note = found
                // The completion reason is the protocol's name for it (technical).
                if e.reason != .timeElapsed { note = note + LocalizedText(" (scan \(e.reason))", "（搜索 \(e.reason)）") }
                note = note + notShownNote
                if e.dropped > 0 {
                    note = note + LocalizedText("; \(e.dropped) result(s) dropped by the bridge", "；桥接器丢弃了 \(e.dropped) 个结果")
                }
                self.scanNote = note
            case .aborted(let reason):
                self.scanNote = found + notShownNote + LocalizedText("; scan ended: ", "；搜索已结束：") + reason.userText
            }
        }
        transport.onEvent = { [weak self] event in self?.handleRawTransportEvent(event) }
        transport.onBridgeReady = { [weak self] in
            // Not from inside the engine's event delivery.
            DispatchQueue.main.async { self?.runPendingBondDeletions() }
        }
        // Bridge pairing (§4.5): X25519 from CryptoKit on device (the package's pure-Swift one is the tested default).
        transport.makeKeyAgreement = { CryptoKitKeyAgreement() }
        // Session encryption (§4.6): ChaCha20-Poly1305 from CryptoKit on device (the package's pure-Swift one is the
        // tested default with identical bytes).
        transport.aead = CryptoKitAEAD()
        transport.onPairingFinished = { [weak self] outcome in
            switch outcome {
            case .paired: self?.log.append(.app, "bridge pairing succeeded; the new key is stored")
            case .interruptedPairingCompleted:
                self?.log.append(.app, "the interrupted bridge pairing completed; the new key is stored")
            case .failed(let why): self?.log.append(.app, "bridge pairing failed: \(why.english)")
            case .cancelled: self?.log.append(.app, "bridge pairing cancelled")
            default: break
            }
            // The pairing owned the connection; the steady state is decided again (normally nothing to do: the link
            // continues with the new key, or the transport resumed the old one). Not from inside the transport.
            DispatchQueue.main.async { self?.applyLinkPolicy("bridge pairing ended") }
        }
        transport.onGaveUp = { [weak self] why in
            // Only recorded here (called from inside the transport): nothing to do to the transport, which holds no
            // connection and makes no further attempt; the ESP32 card shows why.
            guard let self else { return }
            self.linkPolicy.transportGaveUp()
            self.log.append(.app, "bridge link stopped (\(why)); no automatic attempt until Try Again, Connect, Pair or "
                            + "the return to the app")
        }
        return transport
    }

    // MARK: - Status

    var status: WirelessBridgeStatus {
        WirelessBridgeStatus(transport: transport.status, configuration: transport.configuration,
                             session: session?.status, started: started,
                             startSessionHeld: startSessionHeld, recoveryState: recoveryStateDescription,
                             automaticResets: automaticResetCount,
                             receiver: receiverDiagnostics, invitationNote: invitationNote, pendingPairing: pendingPairing,
                             scanResults: scanResults, scanNote: scanNote?.current, scanBlockedByAirPlay: scanBlockedByAirPlay,
                             connectPending: connectPending, fastRefitActive: fastRefitActive,
                             invitationUnanswered: invitationUnanswered)
    }

    /// The policy's state in words (Diagnostics; not logged). The two states that wait for the user name what to do in
    /// this app (the package's texts name the Reset Session button of the old debug screen, which is gone: a new Connect
    /// restarts the bootstrap and clears both). The other states are the package's own state readout (technical: stage
    /// names, seconds), shown as it is; so is the failure inside "stopped: …".
    private var recoveryStateDescription: String {
        if recovery.isActive, fastRefitActive {
            return L("paused: Fit to Window is inviting the iPhone again", "已暂停：“适应窗口”正在重新向 iPhone 发送请求")
        }
        switch recovery.state(now: now) {
        case .gaveUp(let resets):
            return L("gave up after \(resets) resets — disconnect, then connect again", "重置 \(resets) 次后已放弃，请断开连接后再连接")
        case .needsUserAction(let failure):
            return L("stopped: \(failure) — fix the cause, then connect again", "已停止：\(failure)。请排除原因后再连接")
        case let state: return state.description
        }
    }

    /// Diagnostics only (not logged).
    private var invitationNote: String? {
        guard let sentAt = lastStartSessionAt else { return nil }
        let seconds = Int(Date().timeIntervalSince(sentAt))
        if controlSinceStartSession {
            return L("StartSession sent \(seconds) s ago; RTSP control connection arrived",
                     "StartSession 已于 \(seconds) 秒前发送；RTSP 控制连接已到达")
        }
        if Double(seconds) >= Self.controlConnectionGraceSeconds {
            return L("StartSession sent \(seconds) s ago; NO RTSP control connection from the phone",
                     "StartSession 已于 \(seconds) 秒前发送；iPhone 没有建立 RTSP 控制连接")
        }
        return L("StartSession sent \(seconds) s ago; waiting for RTSP control connection",
                 "StartSession 已于 \(seconds) 秒前发送；正在等待 RTSP 控制连接")
    }

    // MARK: - Bootstrap lifecycle

    /// Starts (or restarts) the wireless bootstrap for a listening receiver.
    /// - Parameters:
    ///   - receiver: the configuration the receiver was started with (name, address, Wi-Fi, device ID).
    ///   - listeningPort: the RTSP port from `NativeReceiver.onListening`.
    ///   - publicKeyHex: the receiver's TXT `pk` (`NativeReceiver.advertisedPublicKeyHex`).
    func start(receiver: ReceiverConfiguration, listeningPort: UInt16, publicKeyHex: String?, sourceVersion: String,
               identity: AccessoryIdentity) {
        if let old = session {
            old.stop()
            session = nil
        }
        let openNetwork = receiver.password.isEmpty
        let wifi = WiFiNetworkConfiguration(ssid: receiver.ssid, passphrase: receiver.password,
                                            security: openNetwork ? .none : .wpaWpa2, channel: Self.wifiChannel)
        let endpoint = ReceiverEndpointConfiguration(ipAddresses: [receiver.address], airPlayPort: listeningPort,
                                                     deviceIdentifier: receiver.deviceID,
                                                     publicKeyHex: publicKeyHex ?? "", sourceVersion: sourceVersion)
        var configuration = WirelessCarPlayConfiguration(wifi: wifi, receiver: endpoint)
        configuration.allowOpenNetwork = openNetwork
        configuration.identification.name = receiver.name
        configuration.identification.modelIdentifier = Self.accessoryModel
        configuration.identification.manufacturer = Self.accessoryManufacturer
        configuration.identification.externalAccessoryProtocol =
            Self.externalAccessoryProtocol.map { ExternalAccessoryProtocolDeclaration(name: $0) }

        let session = WirelessCarPlaySession(transport: transport, configuration: configuration,
                                             authenticator: AccessoryIdentityAuthenticator(identity: identity))
        session.onLogEntry = { [weak self] entry in self?.log.append(Self.module(for: entry.category), "\(entry.category.rawValue): \(entry.message)") }
        session.onEvent = { [weak self] event in self?.handleSessionEvent(event) }
        session.onTransportEvent = { [weak self] event in self?.handleSessionTransportEvent(event) }
        session.onStatusChange = { [weak self] status in self?.handleSessionStatus(status) }
        self.session = session
        if bluetoothSuppressedForAirPlay {
            log.append(.app, "Bluetooth no longer held off for AirPlay (wireless bootstrap restarting)")
        }
        // Running from here (a hold for AirPlay and a Pair Again left from before end). Auto-connect is switched on
        // below, once the session has the transport's events.
        autoConnectPolicy.sessionStarted()
        lastStartSessionAt = nil
        controlSinceStartSession = false
        invitationUnanswered = false
        controlWatchdog?.cancel(); controlWatchdog = nil
        releaseHoldWork?.cancel(); releaseHoldWork = nil
        fastRefitActive = false
        loggedGaveUp = false
        recovery.activate(now: now)

        log.append(.app, "wireless bootstrap starting: receiver \(receiver.address):\(listeningPort) id \(receiver.deviceID) "
                   + "srcvers \(sourceVersion) pk \(publicKeyHex == nil ? "MISSING" : "set") ssid \"\(receiver.ssid)\" "
                   + "security \(openNetwork ? "open" : "WPA/WPA2") name \"\(receiver.name)\"")
        if receiverDiagnostics.controlConnections > 0 {
            // Should not happen (start follows onListening), but never invite while AirPlay is active.
            setStartSessionHeld(true)
            recovery.airPlayControlConnected(now: now)
            if videoSinceControlConnected { recovery.airPlaySessionEstablished(now: now) }
            log.append(.app, "AirPlay control connection already active; StartSession held until it ends")
        } else {
            setStartSessionHeld(false)
        }
        // The bridge link is not the session's (`BridgeLinkPolicy`): normally it is READY already, and auto-connect
        // (switched on below) pages the phone at once; while it is still coming up the session waits for READY. Connect
        // is a user action, so a stop after a failure that retrying cannot fix ends, bridges that rejected a handshake
        // may be tried again, and a link waiting for its back-off is attempted now (also resetting the back-off, the
        // decrypt-failure count and the "not supported" state, `ESP32Transport.connect()`).
        linkPolicy.userRetried()
        transport.clearBLEBridgeExclusions(reason: "Connect tapped")
        applyLinkPolicy("Connect", retryNow: true)
        session.start()
        // The session reaches the phone through the bridge's RFCOMM auto-connect: switched on here, explicitly, for the
        // selected phone, whatever a screen, Add iPhone, Pair Again or an earlier session left behind, and always
        // logged. (No coordinator flag mirroring the transport's suspension is relied on: a disconnect would clear such a
        // flag while the bridge engine keeps auto-connect off.)
        applyAutoConnectPolicy("session started", retryNow: true, alwaysLog: true)
        // Normally start() resets an already open session (a new one then opens); if it kept it, watch it.
        if case .open = transport.state, !recovery.transportSessionOpen { recovery.transportSessionOpened(now: now) }
        scheduleRecoveryEvaluation()
    }

    /// Stops the bootstrap (only if `start` was used): RFCOMM auto-connect off, the RFCOMM session or a page in progress
    /// ended, iAP2 torn down. The bridge link stays up (`BridgeLinkPolicy`).
    func stop() {
        guard started else {
            // The receiver stopped before the bootstrap started (Cancel while Connect was pending — before the receiver
            // listened, or during Fit to Window's wait — or a receiver that failed before it listened). A Pair Again
            // made meanwhile (on the session's phone, whose card shows Connect's progress) switched auto-connect on
            // outside a session, and its watch did not end it because the session counted as active: it ends here, so
            // auto-connect is off outside a session. The bridge link is left as it is.
            if autoConnectPolicy.phoneRepairPending {
                autoConnectPolicy.sessionStopped()
                applyAutoConnectPolicy("receiver stopped before the bootstrap started")
                resetPhoneConnection(to: nil, reason: "Pair Again ended with the receiver stop")
            }
            return
        }
        let wasSuppressed = bluetoothSuppressedForAirPlay
        // No session: auto-connect off (a hold for AirPlay and a Pair Again of this session end with it). Switched off
        // before the teardown, so nothing reopens RFCOMM meanwhile; the next `start` switches it on again.
        autoConnectPolicy.sessionStopped()
        applyAutoConnectPolicy("wireless bootstrap stopped")
        lastStartSessionAt = nil
        invitationUnanswered = false
        controlWatchdog?.cancel(); controlWatchdog = nil
        releaseHoldWork?.cancel(); releaseHoldWork = nil
        fastRefitActive = false
        startSessionHeld = false
        recovery.deactivate()
        cancelRecoveryTimer()
        session?.stop()
        transport.onEvent = { [weak self] event in self?.handleRawTransportEvent(event) }
        // Bluetooth to the phone ends with the session (the bridge link does not): the RFCOMM session is closed, or an
        // outgoing connect still paging the phone is cancelled. Auto-connect, off since above, reopens nothing.
        let closedRFCOMM = resetPhoneConnection(to: nil, reason: "wireless bootstrap stopped")
        if wasSuppressed { log.append(.app, "Bluetooth no longer held off for AirPlay (wireless bootstrap stopped)") }
        log.append(.app, "wireless bootstrap stopped; bridge link kept"
                   + (closedRFCOMM ? ", Bluetooth to the iPhone closed" : ""))
        // Not running any more, so no CarPlay either (`airPlayActive`): a search paused for CarPlay resumes (normally
        // the control connections' close did that already; `receiverStopped` zeroes their count without one).
        applyLinkPolicy("wireless bootstrap stopped")
    }

    /// A reset wants a fresh invitation: a StartSession hold (and a Bluetooth suppression) left over from an
    /// AirPlay session that has already ended (debounce still running) is released now, not 4 s later. While a
    /// control connection is still open both stay (never invite twice / touch Bluetooth while AirPlay is active).
    private func releaseHoldForReset() {
        guard started, receiverDiagnostics.controlConnections == 0 else { return }
        releaseHoldWork?.cancel(); releaseHoldWork = nil
        if startSessionHeld {
            setStartSessionHeld(false)
            log.append(.app, "StartSession hold released for the reset")
        }
        endBluetoothSuppression(reason: "reset requested after AirPlay ended")
    }

    // MARK: - The bridge link (kept while the app is in the foreground)
    //
    // The bridge link is kept while the app is active and a bridge is paired (`BridgeLinkPolicy`), so the ESP32
    // card shows the live link and Connect saves the 1–2 s of connecting the bridge. Bluetooth to a phone is
    // connected only while a session runs (Connect on a card), Add iPhone connects the chosen phone, or Pair Again
    // repairs one: outside those the bridge's RFCOMM auto-connect is off (`BridgeAutoConnectPolicy`), so the link up
    // never pages the iPhone, and each of them closes the RFCOMM session it opened when it ends.

    /// The only place the bridge link is connected or released (bridge pairing aside, which runs on the transport's own
    /// connection): what `linkPolicy` says now about the transport's current facts, applied to the transport. Called after
    /// every change of the policy's facts, including the start and end of CarPlay (`airPlayActive`: the first control
    /// connection opened, the last one closed, the bootstrap stopped). `retryNow`: a user action (Connect, Try Again)
    /// wants an attempt now.
    private func applyLinkPolicy(_ reason: String, retryNow: Bool = false) {
        let configuration = transport.configuration
        let facts = BridgeLinkPolicy.Facts(paired: configuration.hasPSK || configuration.pskUnavailable,
                                           pairingInProgress: transport.pairingInProgress,
                                           transportWantsLink: transport.wantsLink, transportGaveUp: transport.gaveUp,
                                           airPlayActive: airPlayActive)
        // CarPlay: no new search for the bridge while it runs; the transport keeps a link
        // that is up, and searches at once when the pause ends. Set at every decision (logged by the transport only
        // when it changes).
        transport.setLinkSearchPaused(linkPolicy.searchPaused(facts))
        let action = linkPolicy.action(facts, retryNow: retryNow)
        switch action {
        case .none:
            return
        case .connect:
            if !facts.transportPursuesLink { log.append(.app, "\(reason): connecting the bridge link (\(linkPolicy))") }
            transport.connect()
        case .disconnect:
            let why = linkPolicy.offReason(facts).map { "\($0)" } ?? "\(linkPolicy)"
            log.append(.app, "\(reason): releasing the bridge link (\(why))")
            transport.disconnect()   // leaves the auto-connect switch as it is
        }
    }

    /// CarPlay runs, for `BridgeLinkPolicy.Facts.airPlayActive`: the bootstrap is started and an AirPlay control
    /// connection is open. Read at each decision, never copied. (Fit to Window's fast path counts as not running between
    /// the end of the old control connection and the new one: harmless, a search started then is not interrupted.)
    private var airPlayActive: Bool { started && receiverDiagnostics.controlConnections > 0 }

    /// The app became active (launch, return from the background; `UIApplication.didBecomeActiveNotification`): the link
    /// is connected if a bridge is paired. Returning from the background also ends a stop after a failure and lets
    /// bridges that rejected a handshake be tried again. Nothing when it was active already (Control Center, an alert).
    func appBecameActive() {
        guard linkPolicy.appBecameActive() else { return }
        transport.clearBLEBridgeExclusions(reason: "app became active")
        applyLinkPolicy("app active")
    }

    /// The app entered the background (after the receiver controller stopped a session, `backgrounded()`): the link is
    /// released. There are no background modes (Info.plist), so iOS suspends the app shortly anyway; the bridge frees its
    /// host slot as soon as the channel closes, and the link comes back when the app is active again.
    func appEnteredBackground() {
        linkPolicy.appEnteredBackground()
        applyLinkPolicy("app in the background")
    }

    /// Try Again (ESP32 screen): an attempt now — after a stop on a failure that retrying cannot fix, or while the bridge
    /// is being searched for at the back-off's pace.
    func retryBridgeLink() {
        log.append(.app, "bridge link: Try Again")
        linkPolicy.userRetried()
        transport.clearBLEBridgeExclusions(reason: "Try Again tapped")
        applyLinkPolicy("Try Again", retryNow: true)
    }

    /// Add iPhone is done (every exit path): Bluetooth to the phone it connected is closed unless a
    /// session runs (Bluetooth to a phone only once the user taps Connect). The bridge link stays.
    func closePhoneConnectionAfterScreen(_ screen: String) {
        guard !receiverSessionActive else { return }
        resetPhoneConnection(to: nil, reason: "\(screen) closed; Bluetooth to an iPhone only with Connect")
    }

    /// Pair Again outside a session is over (the phone reconnected and paired anew, or its wait ended): auto-connect is
    /// off again and the RFCOMM session the repair opened with `address` is closed. Unless a session runs (it then owns
    /// the phone's Bluetooth; its start already ended the repair).
    func endPhoneRepair(_ address: BDAddr) {
        autoConnectPolicy.phoneRepairEnded()
        applyAutoConnectPolicy("Pair Again over")
        guard !receiverSessionActive else { return }
        resetPhoneConnection(to: address, reason: "Pair Again over; Bluetooth to an iPhone only with Connect")
    }

    /// The only place RFCOMM auto-connect is switched: what `autoConnectPolicy` says now, applied to the transport (which
    /// keeps the switch in the bridge engine's configuration across connect / disconnect / link drops / settings
    /// changes). Called after every change of the policy's facts. `retryNow`: when on, try right away (session start,
    /// Add iPhone closed, AirPlay ended, Pair Again) instead of after a back-off. Logged when the switch changes
    /// (`alwaysLog`: also when it does not), with the transport's resulting state.
    private func applyAutoConnectPolicy(_ reason: String, retryNow: Bool = false, alwaysLog: Bool = false) {
        let wanted = autoConnectPolicy.isEnabled
        let before = transport.autoConnectEnabled
        transport.setAutoConnect(enabled: wanted, retryNow: retryNow)
        let after = transport.autoConnectEnabled
        guard alwaysLog || after != before || after != wanted else { return }
        let target = transport.configuration.phoneAddress.map { "\($0)" } ?? "none"
        log.append(.app, "\(reason): bridge RFCOMM auto-connect \(autoConnectPolicy)"
                   + (wanted ? ", target phone \(target)" : "")
                   + (after == wanted ? "" : " — NOT APPLIED: the transport reports it \(after ? "on" : "off")"))
    }

    // MARK: - Add iPhone (auto-connect hold, RFCOMM to the chosen phone)

    /// Add iPhone opened: the bridge's RFCOMM auto-connect stops opening sessions (an open session and a connect in
    /// progress are left alone; the sheet resets them before it connects to the chosen phone). Idempotent.
    func holdAutoConnectForAddPhone() {
        guard !autoConnectHeldForAddPhone else { return }
        autoConnectPolicy.addPhoneOpened()
        applyAutoConnectPolicy("Add iPhone opened", alwaysLog: true)
    }

    /// Add iPhone closed (every exit path): auto-connect is what the rest says — outside a session off (Bluetooth to the
    /// new phone only once the user taps Connect), in a session on and trying at once, unless Bluetooth is held off for
    /// AirPlay (then on when AirPlay has ended). Idempotent.
    func releaseAutoConnectHold() {
        guard autoConnectHeldForAddPhone else { return }
        autoConnectPolicy.addPhoneClosed()
        applyAutoConnectPolicy("Add iPhone closed", retryNow: true, alwaysLog: true)
    }

    /// The address the bridge's RFCOMM activity is about: the open session's peer or the outgoing connect's target
    /// (`.some(nil)`: connecting, target unknown). nil: idle.
    var rfcommActivityAddress: BDAddr?? {
        switch transport.rfcommActivity {
        case nil: return nil
        case .idle?: return nil
        case .connecting(let address)?: return .some(address)
        case .open(let session)?: return .some(session.remoteAddress)
        }
    }

    /// Ends the bridge's RFCOMM activity (open session: closed; outgoing connect: cancelled with RFCOMM_DISCONNECT(0),
    /// §5.4) if it is about `address` (or its target is unknown); `address` nil: whatever it is about.
    /// Add iPhone uses it before connecting to the chosen phone (nil: anything still going on is ended first) and when it
    /// is cancelled or fails (with the chosen phone's address), so no pairing can complete after the user gave up.
    @discardableResult
    func resetPhoneConnection(to address: BDAddr?, reason: String) -> Bool {
        guard let target = rfcommActivityAddress else { return false }
        if let address, let target, target != address { return false }
        log.append(.app, "RFCOMM activity with \(target?.description ?? "an unknown device") reset: \(reason)")
        transport.cancelRFCOMMActivity()
        return true
    }

    /// RFCOMM_CONNECT to `address` (SDP lookup of the iAP2 service). For a phone the bridge has no bond with, this is
    /// what pairs it (§5.3: a host-initiated connect authorises pairing with that address, pairing mode not needed).
    func connectPhone(_ address: BDAddr, completion: @escaping (Result<Void, BridgeCommandError>) -> Void) {
        log.append(.app, "RFCOMM connect to \(address) requested (Add iPhone)")
        transport.connectRFCOMM(to: address.description, completion: completion)
    }

    // MARK: - Queued bond deletions (phones removed from the app)

    /// Runs the queued bond deletions on a ready bridge link (called on every BRIDGE_READY and after a phone was
    /// removed). Never for the phone of the running session (its target or its open RFCOMM session); those wait for a
    /// later run. A failed deletion stays queued.
    func runPendingBondDeletions() {
        guard transport.status.linkReady else { return }
        var excluded = Set<BDAddr>()
        if started {
            if let target = transport.configuration.phoneAddress { excluded.insert(target) }
            if case .open(let session)? = transport.rfcommActivity { excluded.insert(session.remoteAddress) }
        }
        for address in phoneStore.bondDeletionsDue(excluding: excluded) where !bondDeletionsInFlight.contains(address) {
            bondDeletionsInFlight.insert(address)
            deleteBond(address: address, reason: "iPhone removed from the app") { [weak self] done in
                guard let self else { return }
                self.bondDeletionsInFlight.remove(address)
                if done { self.phoneStore.bondDeleted(address: address) }
            }
        }
    }

    /// Saves the settings (PSK to the Keychain) and applies them to the transport.
    func apply(configuration: ESP32TransportConfiguration) throws {
        try ESP32BridgeSettings.save(configuration)
        transport.updateConfiguration(configuration)
        // The transport keeps the auto-connect switch across a configuration update; belt and braces.
        applyAutoConnectPolicy("bridge settings applied")
        // Other settings (a key removed by Forget, or another one): a stop after a failure ends, the link follows.
        linkPolicy.userRetried()
        applyLinkPolicy("bridge settings applied")
        recovery.resetBackoff()
        loggedGaveUp = false
        scheduleRecoveryEvaluation()
    }

    // MARK: - Bridge pairing (BRIDGE_PROTOCOL.md §4.5, ESP32 screen and Pair ESP32 sheet)

    static let pairingUnavailableDuringCarPlay = LocalizedText(
        "Pairing is unavailable while CarPlay is running: it disconnects the bridge. Try again when CarPlay has ended.",
        "CarPlay 运行时无法配对：配对会断开桥接器。请在 CarPlay 结束后重试。")
    static var pairingUnavailableDuringCarPlayNote: String { pairingUnavailableDuringCarPlay.current }
    static let pairingUnavailableDuringSession = LocalizedText(
        "Pairing is unavailable while an iPhone is connecting or CarPlay is running: it disconnects the bridge. "
            + "Disconnect the iPhone first.",
        "iPhone 正在连接或 CarPlay 正在运行时无法配对：配对会断开桥接器。请先断开 iPhone 的连接。")

    /// Only ever called for the user's tap on Pair (§4.5: never started automatically, neither because a bridge
    /// advertises an open window nor because the stored key was rejected). Refused while CarPlay runs (the same
    /// condition as the scan) and while a session is connecting or running (`receiverSessionActive`): pairing replaces
    /// the bridge connection the session uses. Returns why it did not start (shown with `.current`), or nil.
    @discardableResult
    func startPairing() -> LocalizedText? {
        guard !scanBlockedByAirPlay else {
            log.append(.app, "bridge pairing refused: AirPlay active")
            return Self.pairingUnavailableDuringCarPlay
        }
        guard !receiverSessionActive else {
            log.append(.app, "bridge pairing refused: an iPhone is connecting or CarPlay is running")
            return Self.pairingUnavailableDuringSession
        }
        log.append(.app, "bridge pairing requested by the user")
        // Pairing replaces the bridge link (a Pair Again that used it is over); outside a session auto-connect is off,
        // so the connection that follows a successful pairing opens no RFCOMM either (the transport keeps the switch).
        autoConnectPolicy.phoneRepairEnded()
        applyAutoConnectPolicy("bridge pairing")
        // A user action: a stop after a failure ends. The pairing owns the transport's connection until its outcome
        // (`BridgeLinkPolicy` leaves it alone); then `onPairingFinished` decides the link again — normally the pairing
        // connection simply continues with the new key, which is the steady state.
        linkPolicy.userRetried()
        let refusal = transport.startPairing()
        if let refusal { log.append(.app, "bridge pairing not started: \(refusal.english)") }
        return refusal
    }

    func cancelPairing() {
        log.append(.app, "bridge pairing cancel requested")
        transport.cancelPairing()
    }

    /// The user confirmed / picked one of the bridges the pairing search found (`.choosingBridge`).
    @discardableResult
    func choosePairingBridge(_ candidate: BridgeBLEPairingCandidate) -> LocalizedText? {
        log.append(.app, "bridge pairing: the user chose bridge \(candidate.address)")
        let refusal = transport.choosePairingBridge(candidate.peripheralID)
        if let refusal { log.append(.app, "bridge pairing choice not applied: \(refusal.english)") }
        return refusal
    }

    // The bridge's Bluetooth pairing mode (SET_PAIRING_MODE, §5.6) is not used by the app: Add iPhone pairs a
    // new phone by connecting to its address (§5.3: a host-initiated RFCOMM_CONNECT authorises pairing with exactly that
    // address, whatever the pairing mode), and there is deliberately no manual pairing-mode switch (an open pairing mode
    // lets any device in range bond with the bridge). The transport has no passthrough for it (the engine still
    // implements the command).

    /// "Delete bond & retry" (debug screen, after the user confirmed): DELETE_BOND for `address`, then a
    /// fresh RFCOMM attempt, which pairs again (the iPhone must be unlocked with Settings > Bluetooth open).
    /// Never done automatically. NOT_FOUND (no such bond) is logged and the retry happens anyway.
    /// The retry is the bridge's RFCOMM auto-connect to the (selected) phone, also outside a session: on for the repair
    /// (`BridgeAutoConnectPolicy.phoneRepairRequested`) until it is over (`endPhoneRepair`, which the Display tab calls
    /// when the phone reconnected or the wait ended) or a session starts / stops.
    func deleteBondAndRetry(address: String) {
        log.append(.app, "delete bond for \(address) and retry requested")
        autoConnectPolicy.phoneRepairRequested()   // applied once DELETE_BOND has been answered
        transport.deleteBond(address: address) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success: self.log.append(.bridge, "bond for \(address) deleted")
            case .failure(let error): self.log.append(.bridge, "DELETE_BOND \(address) failed (\(error))")
            }
            if self.bluetoothSuppressedForAirPlay {
                self.log.append(.app, "Bluetooth is suppressed during AirPlay; the RFCOMM retry will happen when CarPlay ends")
                return
            }
            if self.autoConnectHeldForAddPhone {
                self.log.append(.app, "auto-connect is held for Add iPhone; the RFCOMM retry happens when it closes")
                return
            }
            self.log.append(.bridge, "retrying RFCOMM")
            // Not from inside the transport's completion delivery.
            DispatchQueue.main.async { [weak self] in
                self?.applyAutoConnectPolicy("Pair Again", retryNow: true, alwaysLog: true)
            }
        }
    }

    // MARK: - Scan for iPhone (debug screen)

    static let scanUnavailableDuringAirPlay = LocalizedText("Scanning is unavailable while CarPlay is running.",
                                                            "CarPlay 运行时无法搜索。")
    static var scanUnavailableDuringAirPlayNote: String { scanUnavailableDuringAirPlay.current }

    /// Bluetooth is not touched for a scan while AirPlay is active: an AirPlay control connection is open, the
    /// StartSession hold is active (incl. its debounce after AirPlay ended), or RFCOMM auto-connect is held off for
    /// AirPlay. (A scan pauses auto-connect, and "Disconnect phone & scan" closes RFCOMM as `.localRequest`, which
    /// would bypass the AirPlay suppression: auto-connect would reopen RFCOMM mid-AirPlay after the scan.)
    var scanBlockedByAirPlay: Bool {
        receiverDiagnostics.controlConnections > 0 || startSessionHeld || bluetoothSuppressedForAirPlay || fastRefitActive
    }

    /// Starts a scan (≈ 10 s). Refused here while AirPlay is active (`scanBlockedByAirPlay`, both kinds of scan).
    /// Refused by the bridge layer while an RFCOMM session is open / connecting (also while the wireless bootstrap
    /// runs on one) unless `disconnectingPhone`, which the debug screen only passes after the user confirmed: the
    /// session is then closed first and the bridge's auto-connect reopens it after the scan.
    func startScan(disconnectingPhone: Bool = false) {
        guard !scanBlockedByAirPlay else {
            scanNote = Self.scanUnavailableDuringAirPlay
            log.append(.app, "scan for iPhone refused: AirPlay active" + (disconnectingPhone ? " (disconnect & scan)" : ""))
            return
        }
        scanResults = []
        scanNote = nil
        log.append(.app, "scan for iPhone requested" + (disconnectingPhone ? " (closing the phone's RFCOMM session first, confirmed by the user)" : "")
                   + (started && disconnectingPhone ? "; the wireless bootstrap restarts when the session reopens" : ""))
        transport.startInquiry(durationUnits: Self.scanDurationUnits, disconnectingPhone: disconnectingPhone) { [weak self] result in
            guard let self, case .failure(let error) = result else { return }
            self.scanNote = LocalizedText("Scan not started: ", "未能开始搜索：") + error.userText
        }
    }

    func cancelScan() {
        log.append(.app, "scan stop requested")
        transport.cancelInquiry { [weak self] result in
            if case .failure(let error) = result { self?.scanNote = LocalizedText("Stop failed: ", "停止失败：") + error.userText }
        }
    }

    /// The phone the bridge's auto-connect targets: the card the user tapped Connect on (or, at launch, the phone used
    /// last; after Add iPhone, the phone just added). Only the transport's in-memory configuration changes (nothing is
    /// saved, the bridge connection is kept; `ESP32TransportConfiguration.needsReconnect` ignores the phone address); a
    /// different target only affects the next RFCOMM_CONNECT. nil: no phone selected — auto-connect has no target (the
    /// ACL-peer / single-bond fallbacks are off in the app, `ESP32TransportConfiguration.autoConnectConfiguration`).
    /// The only place a picked scan result is logged with its full address and name (other results are logged
    /// redacted by ESP32Transport).
    func selectPhone(_ address: BDAddr?, name: String = "") {
        guard transport.configuration.phoneAddress != address else { return }
        var configuration = transport.configuration
        configuration.phoneAddress = address
        transport.updateConfiguration(configuration)
        log.append(.app, "target phone set to " + (address.map { "\($0)" + (name.isEmpty ? "" : " (\"\(name)\")") } ?? "none"))
    }

    /// LIST_BONDS (Add iPhone: a phone the bridge is already bonded with skips the pairing step; the ESP32 screen's
    /// Paired Bluetooth Devices list).
    func listBonds(completion: @escaping (Result<[BondEntry], BridgeCommandError>) -> Void) {
        transport.listBonds(completion: completion)
    }

    /// DELETE_BOND without a retry (a phone removed from the app — queued, see `runPendingBondDeletions` — or a bond the
    /// user deleted from the ESP32 screen's list, after confirming). NOT_FOUND (no bond) is reported as success. The
    /// current Bluetooth link is not closed by it (§5.10).
    func deleteBond(address: BDAddr, reason: String, completion: @escaping (Bool) -> Void) {
        log.append(.app, "delete bond for \(address) requested (\(reason))")
        transport.deleteBond(address: address.description) { [weak self] result in
            switch result {
            case .success:
                self?.log.append(.bridge, "bond for \(address) deleted")
                completion(true)
            case .failure(.failed(let status, _)) where status == .notFound:
                self?.log.append(.bridge, "no bond for \(address) on the bridge")
                completion(true)
            case .failure(let error):
                self?.log.append(.bridge, "DELETE_BOND \(address) failed (\(error))")
                completion(false)
            }
        }
    }

    /// "Forget This Bridge" (ESP32 detail, after the user confirmed): disconnects and removes everything that ties the
    /// app to this bridge — the key (Keychain) and the remembered Bluetooth LE bridge — so that pairing again starts like
    /// the first time. The remembered bridge name shown on the
    /// ESP32 card is cleared too. Throws when the Keychain refuses, and refuses (`ForgetBridgeError.sessionRunning`)
    /// while the receiver runs: stop the session first.
    ///
    /// All of it happens synchronously in this call (one confirmed tap: no key, the ESP32 card is the placeholder on the
    /// next refresh, the iPhone side is disabled, no bridge connection). The Keychain item is deleted first and checked
    /// to be gone (`verifyKeyRemovedFromKeychain`) before anything else changes, so a Keychain refusal changes nothing
    /// at all (no disconnect, no settings reset: the ESP32 screen stays open to report it); `logBridgeLeftovers` then
    /// checks that no other place still holds a key.
    func forgetBridge() throws {
        guard !receiverSessionActive else {
            log.append(.app, "forget bridge refused: the receiver is running")
            throw ForgetBridgeError.sessionRunning
        }
        log.append(.app, "forget bridge requested")
        do {
            try ESP32BridgeCredentials.forget()
            try verifyKeyRemovedFromKeychain()
        } catch {
            log.append(.app, "forget bridge failed: the key could not be removed from the Keychain "
                       + "(\(Self.logText(of: error))); nothing was changed")
            throw error
        }
        // The link goes down first (so the key change below does not reconnect it) and stays down: no key, no attempts.
        linkPolicy.forgetStarted()
        defer {
            linkPolicy.forgetFinished()
            applyLinkPolicy("bridge forgotten")   // nothing to do without a key
        }
        applyLinkPolicy("forget bridge")
        autoConnectPolicy.phoneRepairEnded()   // a Pair Again that used the link is over
        applyAutoConnectPolicy("bridge forgotten")
        // An unconfirmed key of an interrupted pairing must not be tried (and stored) by a later connection, and a
        // "the bridge rejected the key" report no longer applies (the transport does this itself only when the PSK
        // value changes, which it does not when the key was unreadable).
        transport.discardPairingLeftovers()
        UserDefaults.standard.removeObject(forKey: Self.lastBridgeNameDefaultsKey)
        var configuration = transport.configuration
        configuration.psk = nil
        configuration.pskPairedAt = nil
        configuration.pskPairedBridgeAddress = nil
        configuration.pskUnavailable = false   // really remove it (or throw)
        configuration.bleBridgeAddress = nil
        do {
            try apply(configuration: configuration)
        } catch {
            // The key is gone from the Keychain already: the transport must not keep it either, or a later connection
            // would use a key that no longer exists anywhere else. Saving the other settings failed; the in-memory
            // configuration is updated anyway (the rest of `apply` did not run).
            transport.updateConfiguration(configuration)
            log.append(.app, "forget bridge: saving the cleared settings failed (\(Self.logText(of: error))); "
                       + "the key was removed from the Keychain and from the transport")
            throw error
        }
        logBridgeLeftovers()
        log.append(.app, "bridge forgotten: key removed, remembered bridge cleared")
    }

    /// Right after the Keychain item was deleted, before anything else changes: a key the Keychain still returns is
    /// deleted once more; if it is still there after that (or the Keychain cannot be read), Forget fails and changes
    /// nothing else. Logs never include the key itself.
    private func verifyKeyRemovedFromKeychain() throws {
        guard try ESP32BridgeCredentials.psk() != nil else { return }
        log.append(.app, "forget bridge: the Keychain still returned a key after it was deleted; deleting it again")
        try ESP32BridgeCredentials.forget()
        if try ESP32BridgeCredentials.psk() != nil { throw ForgetBridgeError.keyStillStored }
    }

    /// After Forget nothing may still say "paired". Logs (never the key itself) which place still holds one: the
    /// Keychain, the "set by pairing" record, the transport's configuration or status, the remembered bridge name.
    private func logBridgeLeftovers() {
        var leftovers: [String] = []
        do {
            if try ESP32BridgeCredentials.psk() != nil { leftovers.append("the Keychain") }
        } catch {
            leftovers.append("the Keychain (could not be checked: \(Self.logText(of: error)))")
        }
        if ESP32BridgeSettings.pairingRecordStored() { leftovers.append("the \"set by pairing\" record") }
        let configuration = transport.configuration
        if configuration.hasPSK || configuration.pskUnavailable { leftovers.append("the transport's configuration") }
        if transport.status.pskStored { leftovers.append("the transport's status") }
        if UserDefaults.standard.object(forKey: Self.lastBridgeNameDefaultsKey) != nil {
            leftovers.append("the remembered bridge name")
        }
        guard !leftovers.isEmpty else { return }
        log.append(.app, "forget bridge check FAILED: a key (or its record) is still present after Forget in "
                   + leftovers.joined(separator: ", "))
    }

    enum ForgetBridgeError: LocalizedError {
        case sessionRunning
        /// The Keychain still returned a key after it was deleted twice.
        case keyStillStored

        /// The log takes `.english`; `errorDescription` (shown) is `.current`.
        var text: LocalizedText {
            switch self {
            case .sessionRunning: return WirelessBridgeCoordinator.forgetUnavailableDuringSession
            case .keyStillStored:
                return LocalizedText("the bridge key is still in the Keychain after it was deleted",
                                     "删除后桥接器密钥仍在钥匙串中")
            }
        }

        var errorDescription: String? { text.current }
    }

    /// An error of Forget for the log: always English (never `localizedDescription`, which follows the interface language).
    private static func logText(of error: Error) -> String {
        (error as? ForgetBridgeError)?.text.english ?? ESP32BridgeCredentialsError.text(for: error).english
    }

    static let forgetUnavailableDuringSession = LocalizedText(
        "Unavailable while an iPhone is connecting or CarPlay is running. Disconnect the iPhone first.",
        "iPhone 正在连接或 CarPlay 正在运行时不可用。请先断开 iPhone 的连接。")
    static var forgetUnavailableDuringSessionNote: String { forgetUnavailableDuringSession.current }

    /// The receiver runs (Connect was tapped, or the bootstrap is started), Fit to Window's fast path runs
    /// (`fastRefitActive`: the AirPlay side is down on purpose, the bootstrap and the bridge link stay up), or its full
    /// reconnect waits to Connect again (`connectPending`): Forget This Bridge, bridge pairing and the bond list's
    /// deletions are unavailable, and closing Add iPhone / the end of a Pair Again do not close Bluetooth to the phone.
    /// (The fast path keeps `started` and `receiverDiagnostics.running` set as well; it is named here so that no stage of
    /// it can count as idle.)
    var receiverSessionActive: Bool { started || receiverDiagnostics.running || connectPending || fastRefitActive }

    /// Fit to Window waits between its Disconnect and its Connect (`ReceiverViewController.fitToWindow`, a few seconds):
    /// no receiver runs (the bridge link stays up), but a Connect is pending and its phone's card shows Connect's first
    /// step with Cancel. Counts as a session (`receiverSessionActive`), as every other connecting state does. Kept by the
    /// receiver controller in step with its pending Connect: set when the wait starts, cleared when that Connect runs
    /// and on every path that drops it (Cancel, backgrounding, any other stop).
    var connectPending = false

    func replyToPairing(_ request: BridgePairingRequest, accept: Bool) {
        if pendingPairing == request { pendingPairing = nil }
        log.append(.app, "pairing with \(request.address) \(accept ? "accepted" : "rejected") by user")
        transport.replyToPairing(address: request.address, accept: accept)
    }

    // MARK: - Receiver hooks (from ReceiverViewController / NativeReceiver, main thread)

    func receiverStarting() {
        receiverDiagnostics = ReceiverDiagnostics()
        receiverDiagnostics.running = true
        receiverDiagnostics.bonjourState = "starting"
    }

    func receiverListening(port: UInt16) {
        receiverDiagnostics.listeningPort = port
        log.append(.rtsp, "listening on port \(port)")
    }

    func receiverBonjourChanged(_ description: String) {
        receiverDiagnostics.bonjourState = description
    }

    func receiverControlConnected() {
        releaseHoldWork?.cancel(); releaseHoldWork = nil
        if receiverDiagnostics.controlConnections == 0 { videoSinceControlConnected = false }
        receiverDiagnostics.controlConnections += 1
        if lastStartSessionAt != nil, !controlSinceStartSession {
            controlSinceStartSession = true
            invitationUnanswered = false
            log.append(.app, "RTSP control connection arrived after StartSession")
            // Keep this bootstrap's session-start capture even if later automatic resets start new ones.
            log.promotePinCandidate()
        }
        log.append(.rtsp, "control connection active (\(receiverDiagnostics.controlConnections) open); no re-invitation while active")
        if started { setStartSessionHeld(true) }
        // CarPlay runs: the bridge is not searched for again until it ends (`BridgeLinkPolicy.searchPaused`).
        applyLinkPolicy("AirPlay control connection opened")
        // Only pauses recovery: the backoff is cleared once the session proves itself (first video frame, or the
        // control connection staying open long enough), not by a bare TCP connection.
        recovery.airPlayControlConnected(now: now)
        scheduleRecoveryEvaluation()
        // A log that can be pulled over USB file sharing, with the handshake that led here.
        log.writeLatestExport(reason: "AirPlay control connection established")
    }

    /// `reachedRecord`: the closed connection's media session reached RECORD. Only such a connection that stayed open
    /// long enough counts as an established session for the recovery policy (any of the open connections suffices).
    func receiverControlClosed(reachedRecord: Bool = true) {
        guard receiverDiagnostics.controlConnections > 0 else { return }
        receiverDiagnostics.controlConnections -= 1
        if reachedRecord { anyControlReachedRecord = true }
        log.append(.rtsp, "control connection closed (\(receiverDiagnostics.controlConnections) open)")
        guard receiverDiagnostics.controlConnections == 0 else { return }
        // CarPlay is over (for the bridge link): a lost link is searched for again at once. Also during Fit to Window's
        // fast path (its new control connection pauses the search again; a search started meanwhile is not interrupted).
        applyLinkPolicy("AirPlay control connections closed")
        if fastRefitActive {
            // Fit to Window ended this AirPlay session on purpose and invites the phone again itself: no hold release
            // (it would answer a held 0x4300 with a second invitation) and no "AirPlay ended" for the recovery policy
            // (it would reset the kept RFCOMM session 5 s later). A failed refit stops everything (or calls
            // `endFastRefit(succeeded: false)`, which runs this handling then).
            log.append(.app, "AirPlay session ended for Fit to Window; the Bluetooth link is kept for the new invitation")
            return
        }
        airPlayConnectionsEnded()
    }

    /// The last AirPlay control connection closed (outside a fast refit): the recovery policy learns that AirPlay
    /// ended, and the StartSession hold / Bluetooth suppression are released after the debounce.
    private func airPlayConnectionsEnded() {
        let resetsBefore = recovery.consecutiveAutomaticResets
        recovery.airPlayControlConnectionsClosed(now: now, reachedRecord: anyControlReachedRecord)
        anyControlReachedRecord = false
        if resetsBefore > 0, recovery.consecutiveAutomaticResets == 0 {
            log.append(.app, "AirPlay control connection stayed open long enough to count as an established session; "
                       + "automatic-recovery backoff cleared")
        }
        scheduleRecoveryEvaluation()
        if started, startSessionHeld || bluetoothSuppressedForAirPlay {
            releaseHoldWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.releaseHoldWork = nil
                guard self.started, self.receiverDiagnostics.controlConnections == 0 else { return }
                if self.startSessionHeld {
                    self.setStartSessionHeld(false)
                    self.log.append(.app, "AirPlay session ended; StartSession no longer held "
                                    + "(automatic re-invitation if no new AirPlay session)")
                    // A 0x4300 the phone sent during the hold is answered now (independent of auto-recovery).
                    self.session?.answerHeldStartSession()
                }
                self.endBluetoothSuppression(reason: "AirPlay ended")
            }
            releaseHoldWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.releaseHoldDebounceSeconds, execute: work)
        }
    }

    func receiverMediaStateChanged(_ description: String) {
        receiverDiagnostics.mediaState = description
        log.append(.media, "media session \(description)")
    }

    func receiverVideoFrame() {
        receiverDiagnostics.videoFrames += 1
        if receiverDiagnostics.videoFrames == 1 { log.append(.media, "first video frame delivered") }
        // The first video frame of a control session: the AirPlay session works, clear the recovery backoff.
        guard receiverDiagnostics.controlConnections > 0, !videoSinceControlConnected else { return }
        videoSinceControlConnected = true
        let backedOff = recovery.consecutiveAutomaticResets > 0 || recovery.hasGivenUp
        recovery.airPlaySessionEstablished(now: now)
        if backedOff {
            loggedGaveUp = false
            log.append(.app, "AirPlay session established (video received); automatic-recovery backoff cleared")
        }
        scheduleRecoveryEvaluation()
    }

    /// The iPhone sent `disableBluetooth` (`NativeReceiver.onDisableBluetooth`: once per control connection, while it is
    /// open). Logged only: the RFCOMM session and the iAP2 link stay up during CarPlay (see the
    /// note at the top). If the phone drops Bluetooth itself anyway, `suppressBluetoothForAirPlay(after:)` applies.
    func receiverPhoneRequestedBluetoothOff() {
        log.append(.app, "phone asked to drop Bluetooth; keeping the link")
        autoConnectPolicy.phoneAskedToDropBluetooth()   // changes nothing: not honoured (BridgeAutoConnectPolicy)
        applyAutoConnectPolicy("iPhone asked to drop Bluetooth")   // unchanged, so not logged; nothing is closed
    }

    // MARK: - Fit to Window's fast path
    //
    // ReceiverViewController drives it (`FastRefitMachine`): `fastRefitUnavailableReason` before anything is torn
    // down; `beginFastRefit()` when it stops the receiver (the AirPlay side only); `receiverRestartingForRefit()` when it
    // starts the receiver again with the new display; `fastRefitInvite(...)` once it listens; `endFastRefit(...)` at the
    // first video frame or before the full-reconnect fallback / a stop. The bootstrap, the bridge link, the RFCOMM
    // session and the recovery policy are never stopped by it.

    /// Why Fit to Window cannot invite the phone again over the kept link (nil: it can).
    /// The link must be the one auto-connect keeps for this session: open, and auto-connect on (`autoConnectPolicy`).
    /// After the phone dropped RFCOMM mid-AirPlay the hold keeps auto-connect off until AirPlay ends (a session the
    /// phone opened again meanwhile is not used either): the fast path is unavailable then and the full reconnect runs.
    var fastRefitUnavailableReason: String? {
        guard started, let session else { return "the wireless bootstrap is not running" }
        if let problem = autoConnectProblemForFastRefit { return problem }
        guard case .open = transport.state else { return "no RFCOMM session with the iPhone" }
        if receiverDiagnostics.controlConnections == 0 { return "no AirPlay session" }
        // (StartSession is held while AirPlay runs; `fastRefitInvite` releases the hold before it invites.)
        return session.invitationUnavailableReason
    }

    /// nil when the bridge's auto-connect is on as the session wants it; else why the fast path cannot use the link.
    private var autoConnectProblemForFastRefit: String? {
        if bluetoothSuppressedForAirPlay {
            return "the RFCOMM session closed during CarPlay (bridge auto-connect held off until CarPlay ends)"
        }
        guard autoConnectPolicy.isEnabled else { return "bridge RFCOMM auto-connect \(autoConnectPolicy)" }
        return nil
    }

    /// The receiver is about to stop its AirPlay session for Fit to Window. The video count restarts (the phone card
    /// shows "connecting" until the new session's first frame), the pending hold release is cancelled.
    func beginFastRefit() {
        fastRefitActive = true
        releaseHoldWork?.cancel(); releaseHoldWork = nil
        receiverDiagnostics.videoFrames = 0
        videoSinceControlConnected = false
        let rfcomm = transport.status.sessionRemoteAddress.map { " with \($0)" } ?? ""
        log.append(.app, "fast refit: ending the AirPlay session; the RFCOMM session\(rfcomm) and the iAP2 link stay up")
    }

    /// The receiver starts again (new display) during the fast refit.
    func receiverRestartingForRefit() {
        receiverDiagnostics.listeningPort = nil
        receiverDiagnostics.mediaState = "—"
        receiverDiagnostics.bonjourState = "restarting"
    }

    /// The receiver listens again: sends the new StartSession (0x4301) over the kept iAP2 link with the listener's port
    /// (normally unchanged) — the message the bootstrap sends, built by the session from the same configuration.
    /// Returns nil when it was sent, else why not (the caller falls back to a full reconnect).
    func fastRefitInvite(receiver: ReceiverConfiguration, listeningPort: UInt16, publicKeyHex: String?,
                         sourceVersion: String) -> String? {
        guard fastRefitActive, started, let session else { return "the wireless bootstrap is not running" }
        if let problem = autoConnectProblemForFastRefit { return problem }
        guard case .open = transport.state else { return "no RFCOMM session with the iPhone" }
        session.updateReceiverEndpoint(ReceiverEndpointConfiguration(
            ipAddresses: [receiver.address], airPlayPort: listeningPort, deviceIdentifier: receiver.deviceID,
            publicKeyHex: publicKeyHex ?? "", sourceVersion: sourceVersion))
        if startSessionHeld {
            // Deliberately inviting: the hold exists to stop a second invitation during an AirPlay session, and the
            // old session was ended for this one. The new control connection holds it again (`receiverControlConnected`).
            setStartSessionHeld(false)
            log.append(.app, "fast refit: StartSession hold released for the new invitation"
                       + (receiverDiagnostics.controlConnections > 0
                          ? " (\(receiverDiagnostics.controlConnections) control connection(s) still counted)" : ""))
        }
        if let why = session.invitationUnavailableReason { return why }
        // `.startSessionSent` is handled synchronously (log "StartSession (0x4301) sent (#n)", watchdog, recovery).
        guard session.inviteAgain(reason: "Fit to Window") else {
            return session.status.lastError ?? "the session did not queue it"
        }
        return nil
    }

    /// The fast refit is over. `succeeded`: the new session delivered video (its control connection is counted as
    /// usual). Otherwise, if no control connection is open, the end of AirPlay that was skipped during the refit is
    /// handled now (the caller normally stops everything right after, which makes this moot).
    func endFastRefit(succeeded: Bool) {
        guard fastRefitActive else { return }
        fastRefitActive = false
        if !succeeded, started, receiverDiagnostics.controlConnections == 0 { airPlayConnectionsEnded() }
    }

    /// The receiver stopped: reset its diagnostics and stop the bootstrap if it was started (the bridge link stays).
    func receiverStopped() {
        receiverDiagnostics.running = false
        receiverDiagnostics.listeningPort = nil
        receiverDiagnostics.controlConnections = 0
        receiverDiagnostics.bonjourState = "stopped"
        stop()
        log.writeLatestExport(reason: "receiver stopped")
    }

    // MARK: - Events

    private func handleSessionEvent(_ event: WirelessCarPlaySessionEvent) {
        switch event {
        case .startSessionSent(let count):
            if receiverDiagnostics.controlConnections == 0 {
                lastStartSessionAt = Date()
                controlSinceStartSession = false
                invitationUnanswered = false
                armControlWatchdog()
                // The bootstrap that sent StartSession is the one a control connection will be attributed to.
                if let id = currentCaptureID { log.rememberPinCandidate(id) }
            }
            log.append(.session, "StartSession (0x4301) sent (#\(count)); waiting for the phone's RTSP connection")
            recovery.startSessionSent(now: now)
            scheduleRecoveryEvaluation()
        case .startSessionHeld:
            if fastRefitActive {
                log.append(.session, "phone announced CarPlay availability (0x4300) during Fit to Window; answered by the "
                           + "new invitation when the receiver listens again")
            } else {
                log.append(.session, "phone announced CarPlay availability (0x4300) during an active AirPlay session; not re-invited")
            }
        case .linkUp:
            recovery.linkUp(now: now)
            scheduleRecoveryEvaluation()
        case .linkDown(let reason):
            switch reason {
            case .endOfStream, .closedLocally:
                break   // the transport session ended / was closed: reported by the transport events
            default:
                log.append(.session, "iAP2 link down (\(reason)); AirPlay receiver keeps running. "
                           + "Automatic recovery will reset the RFCOMM session.")
                recovery.linkDead(now: now)
                scheduleRecoveryEvaluation()
            }
        case .identificationRejected:
            noteUserActionFailure(.identificationRejected)
        case .authenticationFailed:
            noteUserActionFailure(.authenticationFailed)   // only emitted for the phone's 0xAA04
        default:
            break
        }
    }

    /// A new RFCOMM session would fail the same way: no automatic reset until the next Connect (or a settings change).
    private func noteUserActionFailure(_ failure: BootstrapUserActionFailure) {
        recovery.userActionRequired(failure, now: now)
        log.append(.app, "auto-recovery: \(failure); no automatic reset until the cause is fixed and the iPhone is "
                   + "connected again")
        scheduleRecoveryEvaluation()
    }

    private func handleSessionStatus(_ status: WirelessCarPlayStatus) {
        let before = recovery
        recovery.stageChanged(status.stage, now: now)
        if recovery != before { scheduleRecoveryEvaluation() }
    }

    private func setStartSessionHeld(_ held: Bool) {
        startSessionHeld = held
        session?.holdsStartSession = held
    }

    // MARK: - Automatic recovery

    /// Evaluates the policy soon (coalesced; never from inside a session / transport callback).
    private func scheduleRecoveryEvaluation() {
        guard !recoveryEvaluationQueued else { return }
        recoveryEvaluationQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.recoveryEvaluationQueued = false
            self.evaluateRecovery()
        }
    }

    private func evaluateRecovery() {
        guard started, session != nil else {
            cancelRecoveryTimer()
            return
        }
        let decision = recovery.evaluate(now: now)
        if recovery.hasGivenUp {
            if !loggedGaveUp {
                loggedGaveUp = true
                log.append(.app, "auto-recovery: gave up after \(recovery.consecutiveAutomaticResets) resets without an "
                           + "established AirPlay session — disconnect, then connect again")
            }
        } else {
            loggedGaveUp = false
        }
        switch decision {
        case .noAction(let deadline):
            armRecoveryTimer(at: deadline)
        case .resetTransportSession(let reason):
            cancelRecoveryTimer()
            automaticResetCount += 1
            let gap = recovery.currentResetGap.map { " next automatic reset not before \(Int($0)) s from now" } ?? ""
            log.append(.app, "auto-recovery: resetting the RFCOMM session (automatic reset #\(automaticResetCount), "
                       + "\(recovery.consecutiveAutomaticResets) in a row): \(reason);\(gap)")
            transport.resetSession()
            releaseHoldForReset()
            scheduleRecoveryEvaluation()
        }
    }

    // MARK: - Bluetooth suppression during AirPlay (PlayPort: never touch Bluetooth while AirPlay is active)

    /// The RFCOMM session closed while an AirPlay control connection is open: keep the bridge's auto-connect from
    /// reopening it until AirPlay has ended and the hold debounce elapsed (then `endBluetoothSuppression`). Not a session
    /// failure (AirPlay does not need Bluetooth once established). Without the hold, the bridge's auto-connect (on for
    /// the whole session) would page the phone again `reopenDelay` (3 s) after a stable session closed, and keep
    /// retrying with its back-off, all during AirPlay. Since Bluetooth is kept during CarPlay this is also
    /// what happens if the iPhone drops RFCOMM / the ACL by itself mid-session; a Fit to Window then falls back to the
    /// full reconnect (`fastRefitUnavailableReason`). What a real iPhone does with its RFCOMM channel mid-AirPlay, and
    /// whether reopening it would disturb the AirPlay session, is UNOBSERVED; this follows PlayPort's rule.
    private func suppressBluetoothForAirPlay(after reason: AccessoryTransportCloseReason) {
        guard started, receiverDiagnostics.controlConnections > 0, reason != .localRequest,
              !bluetoothSuppressedForAirPlay else { return }
        autoConnectPolicy.holdOffDuringAirPlay()
        log.append(.app, "RFCOMM session closed during AirPlay; bridge auto-connect held off until AirPlay ends")
        // Applied on the next main-queue turn, not from inside the transport's event delivery. The bridge's reopen
        // delay (3 s) is far longer than this hop.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.bluetoothSuppressedForAirPlay else { return }
            if case .open = self.transport.state {
                // Reopened already (the phone connected in): an RFCOMM session that is open during AirPlay is left alone.
                self.autoConnectPolicy.endHoldDuringAirPlay()
                self.log.append(.app, "RFCOMM session already reopened; left alone during AirPlay")
                self.applyAutoConnectPolicy("RFCOMM session reopened during AirPlay")   // still on: nothing changes
                return
            }
            // Off before the bridge's reopen delay ends. Nothing to close: no session is open (the switch alone never
            // closes one), and an RFCOMM session that opens later during AirPlay is left alone.
            self.applyAutoConnectPolicy("RFCOMM session closed during AirPlay")
        }
    }

    /// Undoes `suppressBluetoothForAirPlay`: auto-connect is on again (if nothing else holds it off) and tries now.
    /// (`start` / `stop` end a suppression through the policy themselves.)
    private func endBluetoothSuppression(reason: String) {
        guard bluetoothSuppressedForAirPlay else { return }
        autoConnectPolicy.endHoldDuringAirPlay()
        log.append(.app, "Bluetooth no longer held off for AirPlay (\(reason))")
        applyAutoConnectPolicy("AirPlay suppression ended", retryNow: true, alwaysLog: true)
    }

    /// One timer: re-armed only when the deadline changes.
    private func armRecoveryTimer(at deadline: Double?) {
        guard deadline != recoveryTimerDeadline || recoveryTimer == nil else { return }
        cancelRecoveryTimer()
        guard let deadline else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.recoveryTimer = nil
            self.recoveryTimerDeadline = nil
            self.evaluateRecovery()
        }
        recoveryTimer = work
        recoveryTimerDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - now) + 0.01, execute: work)
    }

    private func cancelRecoveryTimer() {
        recoveryTimer?.cancel()
        recoveryTimer = nil
        recoveryTimerDeadline = nil
    }

    private func armControlWatchdog() {
        controlWatchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.controlWatchdog = nil
            if self.lastStartSessionAt != nil, !self.controlSinceStartSession {
                self.invitationUnanswered = true
                self.log.append(.app, "no RTSP control connection \(Int(Self.controlConnectionGraceSeconds)) s after StartSession "
                                + "(receiver keeps listening; nothing torn down)")
            }
        }
        controlWatchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.controlConnectionGraceSeconds, execute: work)
    }

    /// Transport events seen by the running session (it has already handled them).
    /// RFCOMM session open / close go to the recovery policy; a new session starts a session-start log capture.
    private func handleSessionTransportEvent(_ event: AccessoryTransportEvent) {
        switch event {
        case .sessionOpened(let peer):
            bootstrapCount += 1
            currentCaptureID = log.markBootstrapStart("bootstrap #\(bootstrapCount) on RFCOMM session \(peer.sessionID)")
            log.append(.app, "bootstrap #\(bootstrapCount) starting on RFCOMM session \(peer.sessionID)"
                       + (startSessionHeld ? " (AirPlay active: identification / authentication only, StartSession held)" : ""))
            recovery.transportSessionOpened(now: now)
        case .sessionClosed(_, let reason):
            recovery.transportSessionClosed(now: now, local: reason == .localRequest)
            suppressBluetoothForAirPlay(after: reason)
        case .stateChanged(let state):
            if case .open = state { return }
            if recovery.transportSessionOpen { recovery.transportSessionClosed(now: now, local: true) }
        case .data, .error:
            return
        }
        scheduleRecoveryEvaluation()
    }

    /// Transport events while no session is attached (the bridge link kept up outside a session).
    /// State changes and session open / close are logged by ESP32Transport itself; data is logged here
    /// (length + first bytes; nothing is sent by us in this mode, so no secrets can appear).
    private func handleRawTransportEvent(_ event: AccessoryTransportEvent) {
        switch event {
        case .sessionOpened(let peer):
            rawDataLines = 0
            // With the link kept up outside sessions, an iPhone that opens RFCOMM to the bridge by itself is accepted by
            // the bridge (it refuses only while no host is READY, §9.3); a page still under way when its owner gave up
            // (Cancel before the phone answered) can complete too. Whether an iPhone opens one by itself is UNOBSERVED.
            // Bluetooth to an iPhone only with Connect: such a session is closed on the next main-queue
            // turn. Not while something of the app owns the phone's Bluetooth: a receiver session in any stage
            // (`receiverSessionActive`, which includes Fit to Window and the wait of its full reconnect), Add iPhone (its
            // hold lasts from the sheet's load until its teardown, which itself closes what the sheet opened), or a
            // Pair Again outside a session (pending from its DELETE_BOND until `endPhoneRepair`, which closes it).
            guard !receiverSessionActive, !autoConnectHeldForAddPhone, !autoConnectPolicy.phoneRepairPending else { break }
            log.append(.app, "RFCOMM session \(peer.sessionID) with \(peer.remoteAddress ?? "an unknown device") opened "
                       + "outside a session (not by the app); closing it (Bluetooth to an iPhone only with Connect)")
            DispatchQueue.main.async { [weak self] in
                // Checked again: a session, Add iPhone or a Pair Again may have started meanwhile, or the session be gone.
                guard let self, !self.receiverSessionActive, !self.autoConnectHeldForAddPhone,
                      !self.autoConnectPolicy.phoneRepairPending,
                      case .open(let open) = self.transport.state, open.sessionID == peer.sessionID else { return }
                self.resetPhoneConnection(to: nil, reason: "opened outside a session")
            }
        case .data(let data):
            rawDataLines += 1
            if rawDataLines <= Self.rawDataLogLimit {
                let preview = data.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " ")
                log.append(.bridge, "RFCOMM rx \(data.count) bytes (no session attached): \(preview)\(data.count > 16 ? " …" : "")")
            } else if rawDataLines == Self.rawDataLogLimit + 1 {
                log.append(.bridge, "RFCOMM rx: further data lines suppressed for this session")
            }
        case .error(let message):
            log.append(.bridge, "transport diagnostic: \(message)")
        case .stateChanged, .sessionClosed:
            break
        }
    }

    private static func module(for category: WirelessCarPlayLogEntry.Category) -> DiagnosticLog.Module {
        switch category {
        case .link, .identification, .authentication, .message: return .iap2
        case .session, .transport, .bootstrap, .timeout, .error: return .session
        }
    }
}
