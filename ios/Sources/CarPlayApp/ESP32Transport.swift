// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// `AccessoryTransport` over the ESP32 Bridge (BRIDGE_PROTOCOL.md): drives the sans-IO `BridgeClientEngine`
// from the ESPBridge package over the Bluetooth LE carrier (`BLEBridgeCarrier`, an L2CAP channel, §14; the bridge's
// only product bearer). The engine owns all protocol logic (handshake, heartbeat, DATA framing, RFCOMM auto-connect,
// commands); this class only moves bytes between engine and carrier, runs timers, decides about reconnects and maps
// engine events onto `AccessoryTransportEvent`.
//
// Reconnects (paced to limit the power cost of continuous Bluetooth LE scanning): after §9.4's back-off,
// slower once the bridge has not been found for a minute (`BridgeSearchPacing`: one search a minute); none at all while
// CarPlay runs (`setLinkSearchPaused`, from `BridgeLinkPolicy` via the coordinator), until it ends.
//
// Threading: everything runs on `callbackQueue` (default `.main`): the public API must be called there,
// the carrier (CBCentralManager / channel streams) runs on it, the timers fire
// on it and all events and completions are delivered on it. Because of that there are no locks. Every
// carrier / timer callback carries the connection generation it was created for and is ignored when stale.
//
// Security: the PSK, AUTH MACs and payload bytes are never logged (lengths only).
//
// Language (docs/IOS_ARCHITECTURE.md §9c): every text kept for the screens (`lastError`, the pairing failure, the
// refusals of `startPairing` / `choosePairingBridge`, the Keychain problem) is a `LocalizedText`; the log always takes
// its `.english`, which is the text this file logged before. `AccessoryTransportState.failed` and `onGaveUp` carry the
// English text (they are logged; the screens read `status.lastError`).
import Foundation
import ESPBridge
import WirelessCarPlay
import AppLocalization

/// Snapshot of the transport / Bridge state for the UI (cards, Add iPhone, the ESP32 screen and its Diagnostics).
/// Read on `callbackQueue`.
struct ESP32TransportStatus: Equatable {
    /// `AccessoryTransportState` in words.
    var transportState: String = "idle"
    var bridgeName: String?
    var firmwareVersion: String?
    var rfcommState: String = "IDLE"
    var sessionRemoteAddress: String?
    var bondCount: Int?
    /// In words for a screen: `ESP32Transport.screenDescription(_:)`.
    var autoConnectStatus: RfcommAutoConnectStatus = .disabled
    /// The Bridge link is READY (commands possible).
    var linkReady: Bool = false
    /// Scanning is refused because of RFCOMM (§5.11): a session is open or being connected, or an RFCOMM_CONNECT is
    /// still waiting for its RESPONSE (`BridgeClientEngine.inquiryBlockedByRFCOMM`, the engine's own refusal rule).
    var rfcommActive: Bool = false
    /// A scan (INQUIRY_START) is being started or running; RFCOMM auto-connect is paused meanwhile.
    var inquiryActive: Bool = false
    /// Whether the bridge firmware supports scanning: nil = not known yet (or no READY link), false = it answered
    /// UNSUPPORTED on this connection (old firmware).
    var inquirySupported: Bool?
    /// Bytes received from / sent to the Bridge (all frames) since the transport was created.
    var rxBytes: Int = 0
    var txBytes: Int = 0
    /// Consecutive reconnect attempts since the last BRIDGE_READY.
    var reconnectAttempts: Int = 0
    /// A connection is wanted and the last Bluetooth LE search since the last channel did not find the bridge (switched
    /// off, out of range): the transport keeps looking at its back-off. The ESP32 card says "Searching for the ESP32…".
    var bridgeNotFound: Bool = false
    /// Why the connection was given up / last closed (screens: `.current`).
    var lastError: LocalizedText?
    /// The last ERROR frame received from the Bridge that closed the link (technical: code and the bridge's own text).
    var lastFatalBridgeError: String?
    /// Why the Bridge PSK could not be read from the Keychain (nil = no problem).
    var credentialsError: LocalizedText?
    /// Bluetooth state, scan / connect / channel phase, the bridge found (address, RSSI, protocol versions).
    var ble = BLEBridgeCarrierStatus()
    /// The preferred bridge from the settings (nil = take the first one found).
    var bleBridgeAddress: String?
    /// Bridges skipped because they rejected a handshake earlier (cleared by Connect / settings changes).
    var bleRejectedBridges: [String] = []
    /// Pairing (BRIDGE_PROTOCOL.md §4.5): the running attempt's step, or the outcome of the last one.
    var pairing: ESP32PairingState = .idle
    /// Increments with every `startPairing` and when a later connection completes an interrupted pairing
    /// (`.interruptedPairingCompleted`), so the UI can report each outcome once.
    var pairingAttemptID = 0
    /// A PSK is stored and the bridge rejected it (AUTH_FAILED, or its AUTH_OK MAC did not verify): "pair again".
    var needsPairing = false
    /// A PSK is stored (never the PSK itself).
    var pskStored = false
    /// When the stored PSK was set by pairing (nil: entered manually, or none).
    var pskPairedAt: Date?
    /// The Bluetooth (BR/EDR) address of the bridge the stored key was paired with (from its characteristic, else from
    /// its BRIDGE_READY once known), so the user can compare it with the board. nil: not paired / unknown.
    var pskPairedBridgeAddress: String?
    /// The bridge answered in a way that rules it out (§4.6: session encryption is mandatory — firmware without it, or a
    /// bridge built without authentication) and the connection was given up without an automatic retry: the attention
    /// state, `description` is the text. Cleared by Connect, Pair, a READY link, a different key and Forget.
    var unsupportedBridge: BridgeUnsupportedReason?
}

/// Where a pairing attempt is (`ESP32Transport.startPairing`), or how the last one ended.
enum ESP32PairingState: Equatable {
    case idle
    /// The search cannot look for bridges yet because Bluetooth is not available (off, not allowed, or its state not
    /// known yet): the status card gives the Bluetooth guidance, not "press BOOT". The search starts once Bluetooth is on.
    case waitingForBluetooth
    /// The search runs and no bridge with an open pairing window has been seen yet: the user is asked to press BOOT now
    /// (the bridges are read again every few seconds). It goes on until a window is seen or the attempt's deadline ends
    /// it.
    case waitingForPairingWindow
    /// A bridge with an open window was seen: the search collects for a few more seconds before asking the user.
    case lookingForBridge
    /// The search found these bridges with an open window (strongest signal first); nothing is connected. The user
    /// confirms the one / picks one (`ESP32Transport.choosePairingBridge`) or cancels. The attempt's deadline still runs
    /// (at least `ESP32Transport.pairingStageTimeout` from when the choice was offered).
    case choosingBridge([BridgeBLEPairingCandidate])
    /// The chosen bridge's channel opening / HELLO sent.
    case connecting
    /// PAIR_REQUEST sent, waiting for the bridge's key.
    case exchangingKeys
    /// AUTH sent with the new key, waiting for the bridge to confirm it.
    case verifying
    case paired(Date)
    /// Not an attempt of its own: a later connection confirmed the key of an earlier, interrupted pairing (its AUTH_OK
    /// was lost) and stored it. Reported like a finished attempt (`pairingAttemptID` increments).
    case interruptedPairingCompleted(Date)
    /// The user-readable reason (what happened and what to do; the log takes `.english`). Nothing was stored.
    case failed(LocalizedText)
    case cancelled

    var isActive: Bool {
        switch self {
        case .waitingForBluetooth, .waitingForPairingWindow, .lookingForBridge, .choosingBridge,
             .connecting, .exchangingKeys, .verifying:
            return true
        case .idle, .paired, .interruptedPairingCompleted, .failed, .cancelled: return false
        }
    }

    /// The search is still looking for a bridge with an open window (no choice offered yet).
    var isSearching: Bool {
        switch self {
        case .waitingForBluetooth, .waitingForPairingWindow, .lookingForBridge: return true
        default: return false
        }
    }

    // The words the screens show for each step: `BridgeDetailLogic.pairingStatus` (DeviceModel), via
    // `BridgeStatusPresentation.pairingStep`.

    static var interruptedPairingCompletedText: String {
        L("The interrupted pairing completed; the new key is stored.", "之前中断的配对已完成，新密钥已存储。")
    }
}

final class ESP32Transport: AccessoryTransport {
    typealias CommandCompletion = (Result<Void, BridgeCommandError>) -> Void

    // MARK: AccessoryTransport

    let callbackQueue: DispatchQueue
    var onEvent: ((AccessoryTransportEvent) -> Void)?
    private(set) var state: AccessoryTransportState = .idle

    // MARK: Extra surface

    private(set) var configuration: ESP32TransportConfiguration
    private(set) var status = ESP32TransportStatus()
    /// Actionable advice for the last Bluetooth failure (`BridgeFailureHint`: pairing rejected, link key mismatch, page
    /// timeout, no iAP2 service, phone address missing; with its phone address for the iPhone card's Pair Again).
    /// Only while the engine is READY: a stale hint must not outlive Disconnect or a link loss.
    var failureHint: BridgeFailureHint? { engine.phase == .ready ? engine.failureHint : nil }
    /// Set when the stored settings could not be loaded completely (Keychain unreadable); cleared on recovery.
    private(set) var credentialsError: LocalizedText?
    /// PAIRING_CONFIRM_REQUEST (only when pairing mode was enabled with `hostConfirms`); answer with
    /// `replyToPairing(address:accept:)`.
    var onPairingRequest: ((_ address: String, _ numericValue: UInt32, _ showNumeric: Bool) -> Void)?
    var onPairingComplete: ((_ address: String, _ success: Bool, _ bonded: Bool) -> Void)?
    /// A device found by the running scan; again for the same address when a later report brings its name (§6.9):
    /// replace by address. At most `BridgeClientConfiguration.inquiryMaxResults` (64) devices per scan.
    var onInquiryResult: ((InquiryResultEvent) -> Void)?
    /// New addresses of the running / last scan left out because the results list was full.
    var inquiryResultsNotShown: Int { engine.inquiryResultsNotShown }
    /// The running scan ended: INQUIRY_COMPLETE, or ended locally (link loss, resync, no completion in time).
    var onInquiryComplete: ((BridgeInquiryEnd) -> Void)?
    /// The X25519 implementation for pairing; one new instance per attempt. The app injects CryptoKit
    /// (`CryptoKitKeyAgreement`); the default is the package's pure-Swift one.
    var makeKeyAgreement: () -> BridgeKeyAgreement = { X25519KeyAgreement() }
    /// ChaCha20-Poly1305 for session encryption (§4.6). The app injects CryptoKit (`CryptoKitAEAD`); the default is the
    /// package's pure-Swift one. Applies from the next connection.
    var aead: BridgeAEAD {
        get { engine.aead }
        set { engine.aead = newValue }
    }
    /// A pairing attempt ended (`status.pairing` holds the outcome: `.paired`, `.failed`, `.cancelled`), or a later
    /// connection confirmed the key of an interrupted one (`.interruptedPairingCompleted`, or `.failed` if it could not
    /// be saved).
    var onPairingFinished: ((ESP32PairingState) -> Void)?
    /// The bridge link became READY (BRIDGE_READY). Called from inside the engine's event delivery: do the work later.
    var onBridgeReady: (() -> Void)?
    /// The transport gave up after a failure that retrying cannot fix (state `.failed`: key rejected, bridge unsupported,
    /// the decrypt-failure cap, Bluetooth not allowed, the key missing, …): it keeps `wantsLink` but makes no further
    /// attempt until `connect()`. Not for a pairing attempt's end (`onPairingFinished`). May be called from inside the
    /// engine's or the carrier's event delivery: only record it, do not call back into the transport from here.
    var onGaveUp: ((String) -> Void)?

    // MARK: Link facts for `BridgeLinkPolicy` (read at each decision, never copied)

    /// A link is wanted (`connect()` was called and `disconnect()` was not): connecting, connected, waiting to reconnect or
    /// for Bluetooth, or given up (`gaveUp`).
    var wantsLink: Bool { wantsConnection }
    /// Given up after a failure that retrying cannot fix (`onGaveUp`).
    var gaveUp: Bool {
        if case .failed = state { return true }
        return false
    }
    /// A bridge pairing runs (from the user's tap until its outcome): it owns the connection meanwhile.
    var pairingInProgress: Bool { pairingAttempt != nil }

    // MARK: Private state

    private let engine: BridgeClientEngine
    private var reconnectPolicy = ReconnectPolicy()
    /// A slower pace once the bridge has not been found for a minute: applied on top of
    /// `reconnectPolicy`'s back-off in `scheduleReconnect`, reset with the back-off by every fresh start.
    private var searchPacing = BridgeSearchPacing()
    /// No new search for the bridge is started by the transport itself while CarPlay runs (`setLinkSearchPaused`).
    private var linkSearchPaused = false
    /// User intent: connect() was called and disconnect() was not.
    private var wantsConnection = false
    private var generation: UInt64 = 0
    /// The Bluetooth LE byte-stream carrier (one for the transport's lifetime).
    private let carrier: BLEBridgeCarrier
    /// A carrier connection attempt / connection exists.
    private var connectionActive = false
    /// The engine was told `transportConnected` for the current connection.
    private var engineConnected = false
    private var sendInFlight = false
    /// The engine asked for the link to be closed; waiting for the final bytes to be written.
    private var closing = false
    private var engineTimer: DispatchSourceTimer?
    private var flushDeadline: DispatchWorkItem?
    private var reconnectWork: DispatchWorkItem?
    // RFCOMM auto-connect: no flag here. Whether it is on lives only in the engine's configuration (`autoConnectEnabled`,
    // `setAutoConnect(enabled:retryNow:)`); a copy kept here went stale once (see `disconnect()`).
    /// The carrier's availability (the iPad's Bluetooth state). Retries pause while false.
    private var bluetoothAvailable = true
    private var currentPeer: AccessoryTransportPeer?
    /// Session closed locally by resetSession(); its late DATA / close from the Bridge is ignored.
    private var suppressedSessionID: UInt16?
    private var reconnectAttempts = 0
    /// See `ESP32TransportStatus.bridgeNotFound`: set when a search ends without finding the bridge, cleared when a
    /// channel opens and by `disconnect()`.
    private var bridgeNotFound = false
    private var lastError: LocalizedText?
    /// The carrier's text for the connection `dropConnection` ended last (both languages): the engine's
    /// `.transportLost` close reason carries only its English, this gives the screens the rest.
    private var lastCarrierCloseText: LocalizedText?
    private var lastFatalBridgeError: String?
    /// Bridges (`local_addr`) that rejected a handshake while no bridge was preferred (AUTH_FAILED, MAC mismatch, no
    /// encryption / authentication, PSK required, unsupported version). Skipped by later searches for the lifetime of
    /// the transport; cleared when the PSK or the preferred bridge changes and when the user taps Connect.
    /// The value is the rejection (so the final report can tell "every bridge found is unsupported" apart).
    private var excludedBLEBridges: [BDAddr: BridgeLinkCloseReason] = [:]
    /// The bridge whose channel carried the current / last handshake (set at `.ready`).
    private var bleAttemptBridge: BridgeBLEAdvertisedInfo?
    /// The current attempt is the immediate rescan after a non-preferred bridge rejected us; this is that rejection. If
    /// the rescan finds no other bridge it is reported (not retried).
    private var bleRescanAfterRejection: BridgeLinkCloseReason?

    // Pairing (§4.5): the bridges whose characteristic reports the pairing window open are collected first; the user
    // then confirms / picks one (`ESP32PairingState.choosingBridge`) and only that one is paired.
    private struct PairingAttempt {
        /// A normal connection with a stored key was wanted before: it is resumed if the pairing fails / is cancelled.
        let resumeAfterward: Bool
        /// The search's open-window bridges, waiting for the user's choice (no connection meanwhile).
        var candidates: [BridgeBLEPairingCandidate]?
        /// The bridge the user chose; the following connection pairs with exactly that one.
        var chosen: BridgeBLEPairingCandidate?
        /// The search has read a bridge with an open window (its collection runs); the deadline was extended for it.
        var bleWindowSeen = false
        /// When the user tapped Pair (`now()`), for the log.
        let startedAt: Double

        init(resumeAfterward: Bool, startedAt: Double) {
            self.resumeAfterward = resumeAfterward
            self.startedAt = startedAt
        }

        /// The user's choice of bridge is pending; nothing connects meanwhile.
        var choicePending: Bool { candidates != nil }

        /// Still looking for a bridge with an open window (no choice offered or made yet).
        var isSearching: Bool { !choicePending && chosen == nil }
    }
    /// The paired bridge's characteristic did not name its BR/EDR address: it is taken from the BRIDGE_READY that follows
    /// `.paired` and stored then.
    private var recordPairedBridgeAtReady = false
    /// The one-shot pairing request: the next connection attempt pairs. Cleared by every outcome (never retried), always
    /// through `clearPairingAttempt()`.
    private var pairingAttempt: PairingAttempt?
    /// Ends the running attempt as failed when its current stage takes too long (`pairingDeadlineReached`). Armed only
    /// through `armPairingDeadline` (always for the running attempt's id), cancelled whenever the attempt ends
    /// (`clearPairingAttempt`). It is never unarmed while an attempt runs: `pairingOverallTimeout` from the user's tap
    /// (the search, e.g. waiting for the BOOT press or Bluetooth); from the first open window a search
    /// sees, at least the collection time plus `pairingStageTimeout`; from the moment a choice is offered, at least
    /// `pairingStageTimeout` for the user; from the user's choice, `pairingStageTimeout` for connecting, the handshake
    /// and the key exchange (so a late BOOT press cannot leave the user's choice or the key exchange without time).
    private var pairingDeadline: DispatchWorkItem?
    /// When `pairingDeadline` fires (nil: none armed).
    private var pairingDeadlineAt: DispatchTime?
    private static let pairingOverallTimeout: TimeInterval = 60
    /// See `pairingDeadline`: the least time left for the user's choice, and the time from the choice to a verified key.
    static let pairingStageTimeout: TimeInterval = 30
    /// The outcome of the last attempt (shown until the next one starts).
    private var pairingOutcome: ESP32PairingState = .idle
    private var pairingAttemptID = 0
    /// The next connection authenticates with the engine's pending key (a lost AUTH_OK, §4.5), once.
    private var connectWithPendingKey = false
    /// The bridge rejected the stored key (see `ESP32TransportStatus.needsPairing`).
    private var needsPairing = false
    /// See `ESP32TransportStatus.unsupportedBridge`.
    private var unsupportedBridge: BridgeUnsupportedReason?

    private static let finalFlushTimeout: TimeInterval = 1

    init(configuration: ESP32TransportConfiguration, callbackQueue: DispatchQueue = .main) {
        self.configuration = configuration
        self.callbackQueue = callbackQueue
        // RFCOMM auto-connect starts off: `WirelessBridgeCoordinator` switches it on for a session.
        engine = BridgeClientEngine(configuration: configuration.engineConfiguration(autoConnectEnabled: false))
        carrier = BLEBridgeCarrier(callbackQueue: callbackQueue)
        engine.onEvent = { [weak self] event in self?.handleEngineEvent(event) }
        wireCarrier()
        refreshStatus()
    }

    /// Uses the stored settings (`ESP32BridgeSettings`); a Keychain error is logged, the PSK is then nil.
    convenience init(callbackQueue: DispatchQueue = .main) {
        let loaded = ESP32BridgeSettings.load()
        if let error = loaded.keychainError {
            DeviceLog.note("ESP32: could not read the Bridge PSK from the Keychain: "
                           + ESP32BridgeCredentialsError.text(for: error).english)
        }
        self.init(configuration: loaded.configuration, callbackQueue: callbackQueue)
        credentialsError = loaded.keychainError.map(ESP32BridgeCredentialsError.text(for:))
        refreshStatus()
    }

    deinit {
        engine.onEvent = nil
        pairingDeadline?.cancel()
        reconnectWork?.cancel()
        flushDeadline?.cancel()
        engineTimer?.cancel()
        carrier.onEvent = nil
        carrier.onReceive = nil
        carrier.onAvailabilityChanged = nil
        carrier.onStatusChanged = nil
        if connectionActive {
            Self.tearDown(carrier, abandoningOutput: sendInFlight || (engineConnected && engine.hasPendingOutput))
        }
        carrier.stopMonitoring()
    }

    // MARK: - AccessoryTransport

    /// Only `WirelessBridgeCoordinator.applyLinkPolicy` calls it (`BridgeLinkPolicy`: at launch and on returning to the
    /// app, after Connect / Try Again, after a pairing that left no link), and `WirelessCarPlaySession.start()` when it
    /// finds the transport idle or failed (Connect). Called while connecting or connected it starts no second attempt; it
    /// only resets the back-off, the decrypt-failure count and the "not supported" state, and starts an attempt now when
    /// one was waiting for its back-off (also the slow pace's wait, `BridgeSearchPacing`, which it ends). While the search
    /// is paused for CarPlay (`setLinkSearchPaused`) it resets all that as well but starts no attempt.
    func connect() {
        if configuration.pskUnavailable {
            // The Keychain could not be read earlier (e.g. device locked); try again.
            let loaded = ESP32BridgeSettings.load()
            if loaded.keychainError == nil {
                credentialsError = nil
                var reloaded = loaded.configuration
                reloaded.phoneAddress = configuration.phoneAddress   // not persisted: keep the selected phone
                updateConfiguration(reloaded)
            } else {
                credentialsError = loaded.keychainError.map(ESP32BridgeCredentialsError.text(for:))
            }
        }
        wantsConnection = true
        carrier.startMonitoring()
        if case .failed = state { setState(.idle) }
        cancelReconnect()
        reconnectPolicy.reset()   // back-off and the decrypt-failure bound start over (a user action / return to the app)
        searchPacing.reset()      // and the normal pace (the slow one's wait ends here)
        reconnectAttempts = 0
        unsupportedBridge = nil   // reported again if the bridge still cannot be used
        guard !connectionActive else { refreshStatus(); return }   // already connecting / connected
        openConnection()
    }

    /// While CarPlay runs (`BridgeLinkPolicy.searchPaused`, applied by `WirelessBridgeCoordinator.applyLinkPolicy`, to save the power of
    /// continuous scanning) the transport starts no new search for the bridge by
    /// itself: no reconnect after a loss (`scheduleReconnect`), none when Bluetooth comes back, no rescan after a
    /// rejection, no try with an unconfirmed pairing's key — all of them reach `openConnection`, which holds every
    /// attempt that is not a pairing. A link that is up is kept, an attempt that is running may finish (and its link
    /// is kept); a failure that retrying cannot fix still gives up. The state stays `.connecting` meanwhile
    /// (`wantsLink` stays true). When the pause ends, a wanted link that is down is searched for at once, at the normal
    /// pace. The search is queued as an immediate `reconnectWork`, not started inline: if the app goes to the background
    /// in the same main-queue turn (`stop()` ends the pause, then `disconnect()` follows), `cancelReconnect()` removes it
    /// and no scan starts for nothing. A rescan kept for after a rejection (`bleRescanAfterRejection`, held by the pause
    /// guard in `openConnection`) is dropped here: CarPlay may have run for a long time, so the search that follows is an
    /// ordinary one, not "the immediate rescan after a rejection" (which gives up when no other bridge is found). The
    /// rejected bridges stay in `excludedBLEBridges` and are skipped as before. Logged only when it changes.
    func setLinkSearchPaused(_ paused: Bool) {
        guard paused != linkSearchPaused else { return }
        linkSearchPaused = paused
        if paused {
            DeviceLog.note("ESP32: bridge search paused during CarPlay (a link that is up is kept)")
            cancelReconnect()   // a wait for the next attempt (or for the rescan after a rejection) ends here
            refreshStatus()
            return
        }
        DeviceLog.note("ESP32: bridge search no longer paused")
        guard wantsConnection, !connectionActive, pairingAttempt == nil, bluetoothAvailable else { refreshStatus(); return }
        if case .failed = state { refreshStatus(); return }
        reconnectPolicy.backoff.reset()
        searchPacing.reset()
        bleRescanAfterRejection = nil
        cancelReconnect()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reconnectWork = nil
            guard self.wantsConnection, !self.connectionActive, !self.linkSearchPaused else { return }
            DeviceLog.note("ESP32: searching for the bridge now (search no longer paused)")
            self.openConnection()
        }
        reconnectWork = work
        callbackQueue.asyncAfter(deadline: .now(), execute: work)
        refreshStatus()
    }

    /// Leaves RFCOMM auto-connect as it is (on or off, kept in the engine for the next link).
    func disconnect() {
        DeviceLog.note("ESP32: disconnect requested")
        wantsConnection = false
        bridgeNotFound = false
        searchPacing.reset()
        bleRescanAfterRejection = nil
        connectWithPendingKey = false
        if pairingAttempt != nil {
            clearPairingAttempt()
            pairingOutcome = .cancelled
            onPairingFinished?(.cancelled)
        }
        cancelReconnect()
        carrier.stopMonitoring()
        if engineConnected {
            engine.close(now: now())   // session close (.localRequest) is emitted from the engine events
        }
        dropConnection(error: nil)
        endSession(reason: .localRequest, newState: .idle)
        refreshStatus()
    }

    @discardableResult
    func send(_ data: Data) -> Bool {
        guard currentPeer != nil else {
            DeviceLog.note("ESP32: send rejected (\(data.count) bytes): no session open")
            return false
        }
        let result = engine.send(data, now: now())
        pumpWrites()
        armTimer()
        if case .rejected(let why) = result {
            DeviceLog.note("ESP32: send rejected (\(data.count) bytes): \(why)")
            return false
        }
        return true
    }

    func resetSession() {
        closeCurrentSessionLocally()
    }

    // MARK: - Session control beyond AccessoryTransport

    /// RFCOMM auto-connect (RFCOMM_CONNECT to `configuration.phoneAddress`) is on. Read from the engine's own
    /// configuration, the only place the switch is kept: connect, disconnect, a link drop and reconnect, a configuration
    /// update and a bridge pairing all leave it as it is. Off from launch until switched on.
    var autoConnectEnabled: Bool { engine.configuration.autoConnect.enabled }

    /// Switches RFCOMM auto-connect on or off. Only `WirelessBridgeCoordinator.applyAutoConnectPolicy` calls it (on while
    /// a session runs; `BridgeAutoConnectPolicy`). Off leaves an open session and an outgoing connect alone (close the
    /// session with `resetSession()` afterwards). `retryNow`: when on, try right away instead of after a back-off.
    /// Nothing happens when the switch is already as asked and no retry is wanted (the back-off is kept).
    func setAutoConnect(enabled: Bool, retryNow: Bool = false) {
        let wanted = configuration.autoConnectConfiguration(enabled: enabled)
        if wanted != engine.configuration.autoConnect {
            DeviceLog.note("ESP32: auto-connect switched \(enabled ? "on" : "off")")
            engine.setAutoConnect(wanted, now: now())   // evaluated at once (a back-off is cleared)
        } else if enabled, retryNow {
            engine.retryAutoConnectNow(now: now())
        } else {
            return
        }
        afterEngineInput()
    }

    /// The RFCOMM activity on the bridge: the open session, an outgoing connect in progress, or an RFCOMM_CONNECT
    /// whose RESPONSE has not arrived yet (`.connecting`, address nil when only known from a snapshot). nil = idle.
    var rfcommActivity: RfcommSessionState? { engine.inquiryBlockedByRFCOMM }

    /// Ends the RFCOMM activity: an open session is closed locally (as `resetSession()`); otherwise an outgoing connect
    /// (in progress or just requested) is cancelled with RFCOMM_DISCONNECT(0) (§5.4: 0 = the current session or the
    /// outgoing connect in progress; it then ends in RFCOMM_CONNECT_FAILED(CANCELLED)). Nothing when idle.
    func cancelRFCOMMActivity() {
        switch engine.inquiryBlockedByRFCOMM {
        case nil, .idle?:
            return
        case .open?:
            if currentPeer != nil {
                closeCurrentSessionLocally()
                return
            }
            fallthrough   // the engine's session is not delivered yet: cancel it on the bridge
        case .connecting?:
            DeviceLog.note("ESP32: cancelling the outgoing RFCOMM connect (RFCOMM_DISCONNECT 0)")
            engine.rfcommDisconnect(sessionID: 0, now: now()) { result in
                if case .failure(let e) = result { DeviceLog.note("ESP32: RFCOMM_DISCONNECT(0) failed: \(e)") }
            }
            afterEngineInput()
        }
    }

    /// Applies new settings; reconnects when the PSK or handshake parameters changed.
    func updateConfiguration(_ newConfiguration: ESP32TransportConfiguration) {
        let old = configuration
        if pairingAttempt != nil, newConfiguration.needsReconnect(comparedTo: old) {
            // A settings change that reconnects ends the pairing attempt.
            DeviceLog.note("ESP32: pairing cancelled: settings changed")
            clearPairingAttempt()
            pairingOutcome = .cancelled
            onPairingFinished?(.cancelled)
        }
        configuration = newConfiguration
        // Another key: whether the bridge can be used is found out at its next connection.
        if newConfiguration.needsReconnect(comparedTo: old) { unsupportedBridge = nil }
        if newConfiguration.psk != old.psk {
            needsPairing = false
            recordPairedBridgeAtReady = false
            engine.discardPendingPairingKey()   // the key was forgotten or replaced: an unconfirmed pairing no longer applies
        }
        if !newConfiguration.pskUnavailable { credentialsError = nil }
        // The auto-connect switch is kept as it is (on or off); only its target can change here. Read before the
        // engine's configuration is replaced (not inside the closure, which holds it inout).
        let autoConnectBefore = engine.configuration.autoConnect
        let engineConfiguration = newConfiguration.engineConfiguration(autoConnectEnabled: autoConnectBefore.enabled)
        engine.updateConfiguration({ $0 = engineConfiguration }, now: now())
        if engineConfiguration.autoConnect != autoConnectBefore {
            engine.setAutoConnect(engineConfiguration.autoConnect, now: now())   // another phone: evaluated at once
        }
        DeviceLog.note("ESP32: configuration updated (\(newConfiguration))")
        if newConfiguration.bleBridgeAddress != old.bleBridgeAddress || newConfiguration.psk != old.psk
            || newConfiguration.pskUnavailable != old.pskUnavailable {
            clearBLEBridgeExclusions(reason: "settings changed")
        }
        if newConfiguration.needsReconnect(comparedTo: old), wantsConnection {
            if engineConnected { engine.close(now: now()) }
            dropConnection(error: nil)
            connect()
        } else {
            afterEngineInput()
        }
    }

    /// Forget This Bridge (after `disconnect()`): the unconfirmed key of an interrupted pairing is dropped (so no later
    /// connection tries it once and stores it), and "the bridge rejected the key" no longer applies.
    /// `updateConfiguration` does the same, but only when the PSK value changes.
    func discardPairingLeftovers() {
        engine.discardPendingPairingKey()
        connectWithPendingKey = false
        needsPairing = false
        recordPairedBridgeAtReady = false
        unsupportedBridge = nil
        refreshStatus()
    }

    // MARK: - Pairing / bonds / Bluetooth passthroughs
    // (Only the commands the app sends. SET_PAIRING_MODE, CLEAR_BONDS and BT_DISCONNECT are not used: their
    // passthroughs were removed; the engine still implements them.)

    func replyToPairing(address: String, accept: Bool, completion: CommandCompletion? = nil) {
        guard let addr = parse(address, completion) else { return }
        engine.replyToPairing(address: addr, accept: accept, now: now(), completion: logged("PAIRING_REPLY", completion))
        afterEngineInput()
    }

    func listBonds(completion: @escaping (Result<[BondEntry], BridgeCommandError>) -> Void) {
        engine.listBonds(now: now()) { result in
            if case .failure(let e) = result { DeviceLog.note("ESP32: LIST_BONDS failed: \(e)") }
            completion(result)
        }
        afterEngineInput()
    }

    func deleteBond(address: String, completion: CommandCompletion? = nil) {
        guard let addr = parse(address, completion) else { return }
        engine.deleteBond(address: addr, now: now(), completion: logged("DELETE_BOND", completion))
        afterEngineInput()
    }

    /// RFCOMM_CONNECT (SDP lookup of the iAP2 service). Success only means "started".
    func connectRFCOMM(to address: String, completion: CommandCompletion? = nil) {
        guard let addr = parse(address, completion) else { return }
        engine.rfcommConnect(address: addr, now: now(), completion: logged("RFCOMM_CONNECT", completion))
        afterEngineInput()
    }

    // MARK: - Scan (INQUIRY_START / INQUIRY_CANCEL, BRIDGE_PROTOCOL.md §5.11)

    /// Scans for discoverable devices for `durationUnits` × 1.28 s; results arrive via `onInquiryResult`, the end via
    /// `onInquiryComplete`. The completion only says whether the bridge accepted the scan. With an RFCOMM session
    /// open / connecting it fails with `.rfcommActive` and the session is left alone, unless `disconnectingPhone`
    /// (only after the user confirmed): then the session is closed first and auto-connect reopens it after the scan.
    /// `.unsupported`: the bridge firmware cannot scan (remembered for the connection, `status.inquirySupported`).
    func startInquiry(durationUnits: UInt8 = BridgeProtocol.inquiryDefaultDuration, disconnectingPhone: Bool = false,
                      completion: ((Result<Void, BridgeInquiryError>) -> Void)? = nil) {
        DeviceLog.note(String(format: "ESP32: scan requested (%d × 1.28 s)", Int(durationUnits))
                       + (disconnectingPhone ? ", closing the phone's RFCOMM session first" : ""))
        engine.startInquiry(durationUnits: durationUnits, disconnectingRFCOMM: disconnectingPhone, now: now()) { result in
            if case .failure(let e) = result { DeviceLog.note("ESP32: scan not started: \(e)") }
            completion?(result)
        }
        afterEngineInput()
    }

    /// INQUIRY_CANCEL. `.stopping`: `onInquiryComplete` follows; `.notRunning`: nothing was running (also when the
    /// scan ended by itself just before).
    func cancelInquiry(completion: ((Result<BridgeInquiryCancelResult, BridgeInquiryError>) -> Void)? = nil) {
        DeviceLog.note("ESP32: scan stop requested")
        engine.cancelInquiry(now: now()) { result in
            if case .failure(let e) = result { DeviceLog.note("ESP32: INQUIRY_CANCEL failed: \(e)") }
            completion?(result)
        }
        afterEngineInput()
    }

    // MARK: - Pairing (BRIDGE_PROTOCOL.md §4.5)

    /// One-shot pairing, only ever started by the user (the Pair button): the current connection (if any) is closed and
    /// the next connection attempt sends PAIR_REQUEST with a fresh key pair from `makeKeyAgreement` (only if the bridge
    /// requires authentication and reports pairing supported and open). No automatic retry. On success the new PSK is
    /// stored in the Keychain (marked "set by pairing" with the date) and the connection continues as a normal session;
    /// on failure / cancel nothing is stored and a stored key is kept — the normal connection with it is resumed if one
    /// was wanted before. The search collects the bridges whose characteristic reports the pairing window open; the user
    /// then confirms / picks one (`choosePairingBridge`) and only that one is paired. Returns why pairing cannot start,
    /// or nil.
    @discardableResult
    func startPairing() -> LocalizedText? {
        guard pairingAttempt == nil else { return LocalizedText("Pairing is already in progress.", "配对已在进行中。") }
        let resume = wantsConnection && configuration.hasPSK
        DeviceLog.note("ESP32: pairing requested (Bluetooth LE); a stored key "
                       + (configuration.hasPSK ? "is kept until the new one is verified" : "does not exist"))
        // End whatever runs now (the bridge serves one host at a time; the pairing connection replaces it).
        cancelReconnect()
        bleRescanAfterRejection = nil
        connectWithPendingKey = false
        recordPairedBridgeAtReady = false
        if engineConnected { engine.close(now: now()) }
        if connectionActive { dropConnection(error: nil) }
        pairingAttemptID += 1
        pairingAttempt = PairingAttempt(resumeAfterward: resume, startedAt: now())
        armPairingDeadline(in: Self.pairingOverallTimeout)
        pairingOutcome = .idle
        needsPairing = false
        unsupportedBridge = nil
        wantsConnection = true
        carrier.startMonitoring()
        if case .failed = state { setState(.idle) }
        reconnectPolicy.reset()
        reconnectAttempts = 0
        openConnection()
        refreshStatus()
        return nil
    }

    /// The user confirmed / picked one of the candidates of `.choosingBridge` (by its peripheral identifier): the
    /// next connection reconnects to exactly that bridge and pairs; the attempt's deadline is now `pairingStageTimeout`
    /// from the choice. Returns why not (no choice pending, unknown one).
    @discardableResult
    func choosePairingBridge(_ peripheralID: UUID) -> LocalizedText? {
        guard var attempt = pairingAttempt, let list = attempt.candidates else {
            return LocalizedText("No pairing is waiting for a choice.", "没有等待选择的配对。")
        }
        guard let chosen = list.first(where: { $0.peripheralID == peripheralID }) else {
            return LocalizedText("That bridge is not one of the pairing candidates.", "该桥接器不在可配对的候选项中。")
        }
        attempt.candidates = nil
        attempt.chosen = chosen
        pairingAttempt = attempt
        DeviceLog.note("ESP32: pairing: the user chose \(chosen)")
        // From the choice on: time for the LE connection, the channel, the handshake and the key exchange.
        armPairingDeadline(in: Self.pairingStageTimeout)
        cancelReconnect()
        if connectionActive { dropConnection(error: nil) }   // none expected: the search ended its own attempt
        openConnection()
        refreshStatus()
        return nil
    }

    /// Cancels a running pairing attempt (nothing stored); resumes the earlier normal connection if there was one.
    func cancelPairing() {
        guard let attempt = pairingAttempt else { return }
        DeviceLog.note("ESP32: pairing cancelled by the user")
        clearPairingAttempt()
        if engineConnected { engine.close(now: now()) }
        if connectionActive { dropConnection(error: nil) }
        finishPairing(.cancelled, resume: attempt.resumeAfterward)
    }

    /// Every end of a pairing attempt goes through here, so its deadline can never fire later.
    private func clearPairingAttempt() {
        pairingAttempt = nil
        pairingDeadline?.cancel()
        pairingDeadline = nil
        pairingDeadlineAt = nil
    }

    /// The only place `pairingDeadline` is armed: cancels the armed one and arms it again for the running attempt (same
    /// `pairingAttemptID`), `seconds` from now — with `extendOnly`, at least `seconds` from now (a later deadline already
    /// armed is kept). Nothing without a running attempt.
    private func armPairingDeadline(in seconds: TimeInterval, extendOnly: Bool = false) {
        guard pairingAttempt != nil else { return }
        var at = DispatchTime.now() + seconds
        if extendOnly, let armed = pairingDeadlineAt, pairingDeadline != nil, armed > at { at = armed }
        pairingDeadline?.cancel()
        let attemptID = pairingAttemptID
        let work = DispatchWorkItem { [weak self] in self?.pairingDeadlineReached(attemptID) }
        pairingDeadline = work
        pairingDeadlineAt = at
        callbackQueue.asyncAfter(deadline: at, execute: work)
    }

    /// The pairing search cannot look for bridges because Bluetooth is not available (off / not allowed / its state not
    /// known yet).
    private var bleSearchWaitsForBluetooth: Bool {
        !bluetoothAvailable || carrier.status.phase == "waiting for Bluetooth"
    }

    /// The running attempt's current stage took too long (see `pairingDeadline`: no window seen, no choice made, or the
    /// chosen bridge not paired in time): end it as failed, like a cancel (a key sent with AUTH stays pending in the
    /// engine). The message says which stage it was.
    private func pairingDeadlineReached(_ attemptID: Int) {
        guard let attempt = pairingAttempt, attemptID == pairingAttemptID else { return }
        // Decided before the connection is dropped (that resets the BLE carrier's phase).
        let message: LocalizedText
        if attempt.choicePending {
            message = LocalizedText("No bridge was chosen in time. Nothing was stored — tap Pair to search again.",
                                    "没有及时选择桥接器。未存储任何内容，请轻点“配对”重新搜索。")
        } else if let chosen = attempt.chosen {
            message = LocalizedText("Could not reach bridge \(chosen.address). Check that it is powered and nearby, then try "
                                        + "again.",
                                    "无法连接桥接器 \(chosen.address)。请确认它已通电且就在附近，然后重试。")
        } else if attempt.isSearching, bleSearchWaitsForBluetooth {
            message = LocalizedText("Bluetooth was not available, so no bridge could be looked for. Turn Bluetooth on (and "
                                        + "allow it for this app), then tap Pair again.",
                                    "蓝牙不可用，因此无法查找桥接器。请打开蓝牙（并允许此 App 使用蓝牙），然后再次轻点“配对”。")
        } else if attempt.isSearching {
            message = Self.noOpenWindowFoundText
        } else {
            message = LocalizedText("Could not reach the bridge. Check that it is powered and nearby, then try again.",
                                    "无法连接桥接器。请确认它已通电且就在附近，然后重试。")
        }
        DeviceLog.note(String(format: "ESP32: pairing gave up after %.0f s without completing", now() - attempt.startedAt))
        clearPairingAttempt()
        if engineConnected { engine.close(now: now()) }
        if connectionActive { dropConnection(error: nil) }
        finishPairing(.failed(message), resume: attempt.resumeAfterward)
    }

    /// The attempt ended without a verified key (`pairingAttempt` already cleared by the caller).
    private func finishPairing(_ outcome: ESP32PairingState, resume: Bool) {
        pairingOutcome = outcome
        if case .failed(let why) = outcome { DeviceLog.note("ESP32: pairing failed: \(why.english)") }
        cancelReconnect()
        if resume, configuration.hasPSK {
            DeviceLog.note("ESP32: reconnecting with the stored key")
            reconnectPolicy.backoff.reset()
            searchPacing.reset()
            setState(.connecting)
            openConnection()
        } else {
            wantsConnection = false
            carrier.stopMonitoring()
            endSession(reason: .localRequest, newState: .idle)
        }
        refreshStatus()
        onPairingFinished?(outcome)
    }

    /// `.paired` from the engine: AUTH_OK's MAC verified with the new key, so the bridge holds it as well. Stores it
    /// (Keychain + "set by pairing" date, plus the paired bridge as the one to use) without reconnecting.
    private func pairingSucceeded(_ key: BridgePairedKey) {
        let attempt = pairingAttempt   // nil: the pending key of an interrupted pairing was confirmed
        clearPairingAttempt()
        let date = Date()
        var c = configuration
        c.psk = key.psk
        c.pskUnavailable = false
        c.pskPairedAt = date
        unsupportedBridge = nil
        // The paired bridge's Bluetooth address (shown so the user can compare it with the board): from the
        // characteristic of the channel's bridge; if that named none, from the BRIDGE_READY right after (`.ready`).
        c.pskPairedBridgeAddress = nil
        recordPairedBridgeAtReady = false
        if let address = carrier.connectedBridge?.localAddress.nonZero {
            c.bleBridgeAddress = address
            c.pskPairedBridgeAddress = address
        } else {
            recordPairedBridgeAtReady = true
        }
        configuration = c
        // The auto-connect switch is kept: pairing the bridge (from a screen, outside a session) must not switch on
        // RFCOMM to the phone.
        let engineConfiguration = c.engineConfiguration(autoConnectEnabled: autoConnectEnabled)
        engine.updateConfiguration({ $0 = engineConfiguration }, now: now())
        excludedBLEBridges.removeAll()
        needsPairing = false
        // A promoted pending key is surfaced like a finished attempt of its own, so the UI reports it once.
        if attempt == nil { pairingAttemptID += 1 }
        do {
            try ESP32BridgeSettings.save(c)
            credentialsError = nil
            if attempt == nil {
                pairingOutcome = .interruptedPairingCompleted(date)
                DeviceLog.note("ESP32: the interrupted pairing completed on a later connection; the new key is stored")
            } else {
                pairingOutcome = .paired(date)
                DeviceLog.note("ESP32: paired; new key stored (\(key.psk.utf8.count) characters)")
            }
        } catch {
            let why = ESP32BridgeCredentialsError.text(for: error)
            pairingOutcome = .failed(LocalizedText("Paired, but the new key could not be saved (\(why.english)). It is "
                                                       + "used until the app quits; pair again later.",
                                                   "已配对，但无法存储新密钥（\(why.chinese)）。App 退出前会继续使用它，"
                                                       + "请稍后重新配对。"))
            DeviceLog.note("ESP32: paired" + (attempt == nil ? " (interrupted pairing completed)" : "")
                           + ", but the key could not be stored: \(why.english)")
        }
        refreshStatus()
        onPairingFinished?(pairingOutcome)
    }

    /// The pairing attempt's connection ended before a verified key (any reason; never retried).
    private func pairingAttemptEnded(_ reason: BridgeLinkCloseReason?, carrierProblem: LocalizedText?) -> Bool {
        guard let attempt = pairingAttempt else { return false }
        clearPairingAttempt()
        let message: LocalizedText
        switch reason {
        case .pairingFailed(let failure)?:
            message = failure.userText
        case .bridgeUnsupported(let why)?:
            // The same refusal as on any connection (§4.6: encryption is mandatory). It becomes the ESP32 card's
            // attention state only if the refusing bridge is the configured one the card stands for; a bridge picked
            // from a search says nothing about that one (the pairing failure below still reports the refusal).
            if pairingTargetsConfiguredBridge(attempt) {
                unsupportedBridge = why
            } else {
                DeviceLog.note("ESP32: the bridge chosen for pairing is not the configured one; its refusal does not "
                               + "mark the configured bridge as not supported")
            }
            message = why.userText + LocalizedText(" Nothing was stored.", "未存储任何内容。")
        case .localRequest?:
            message = LocalizedText("Pairing was stopped.", "配对已停止。")
        case .some(let other):
            let text = other.userText(transportName: bearerText, transportDetail: carrierText(for: other))
            message = LocalizedText("Pairing failed: \(text.english). Nothing was stored — try again.",
                                    "配对失败：\(text.chinese)。未存储任何内容，请重试。")
        case nil:
            let why = carrierProblem ?? lastError
                ?? LocalizedText("the bridge could not be reached", "无法连接桥接器")
            // The carrier's English texts decide (the log's wording); each language is composed on its own.
            if why.english.hasPrefix("no bridge with an open pairing window") {
                message = LocalizedText("No bridge with an open pairing window was found over Bluetooth LE. ",
                                        "未通过低功耗蓝牙找到打开配对窗口的桥接器。")
                    + Self.pairingButtonHint + LocalizedText(" (\(why.english))", "（\(why.chinese)）")
            } else if why.english.hasPrefix("the chosen bridge") {
                message = LocalizedText("Could not pair with the bridge you chose: \(why.english). Nothing was stored. ",
                                        "无法与你选择的桥接器配对：\(why.chinese)。未存储任何内容。")
                    + Self.pairingButtonHint
            } else {
                message = LocalizedText("Could not reach the bridge (\(why.english)). Nothing was stored — try again.",
                                        "无法连接桥接器（\(why.chinese)）。未存储任何内容，请重试。")
            }
        }
        finishPairing(.failed(message), resume: attempt.resumeAfterward)
        return true
    }

    /// The attempt's connection went to the bridge the settings already point at (the one the ESP32 card stands for):
    /// the preferred bridge (or, without one, the bridge the stored key was paired with). Anything else — another
    /// bridge picked from the search, or nothing configured yet — is another bridge.
    private func pairingTargetsConfiguredBridge(_ attempt: PairingAttempt) -> Bool {
        guard let configured = configuration.bleBridgeAddress ?? configuration.pskPairedBridgeAddress,
              let address = bleAttemptBridge?.localAddress.nonZero ?? attempt.chosen?.address.nonZero else { return false }
        return address == configured
    }

    /// How to open the pairing window (reference firmware, BRIDGE_PROTOCOL.md §4.5).
    /// Firmware facts (from the ESP32 firmware, ESPCarKit-bridge repository): a short press of BOOT (acts on release) opens the pairing window for 60 s;
    /// holding BOOT for about 5 s, then releasing, clears the bridge's binding (holding longer than 15 s is ignored); a
    /// new or reset bridge accepts pairing for 5 minutes after power-on, but only until a host has authenticated once.
    static let pairingButtonHint = LocalizedText(
        "Briefly press the BOOT button on the ESP32 (it opens pairing for 60 seconds), then tap Pair. ",
        "短按 ESP32 上的 BOOT 按钮（会打开配对 60 秒），然后轻点“配对”。") + newBridgeHint
    /// Part of `pairingButtonHint` (the failure texts of a pairing attempt).
    static let newBridgeHint = LocalizedText(
        "A new or reset bridge also accepts pairing for 5 minutes after power-on, until a host has connected to it.",
        "新的或已重置的桥接器在通电后 5 分钟内也接受配对，直到有主机连接过它。")
    /// The overall deadline ended a search that never saw a bridge with an open window.
    static let noOpenWindowFoundText = LocalizedText(
        "No bridge with an open pairing window was found. Press the BOOT button on the ESP32, then tap Pair again.",
        "未找到打开配对窗口的桥接器。请按 ESP32 上的 BOOT 按钮，然后再次轻点“配对”。")
    /// How to reset the bridge's binding (shown with Forget This Bridge).
    static var resetBindingHint: String {
        L("To clear the pairing on the ESP32 itself, hold its BOOT button for about 5 seconds, then release it (holding it "
            + "longer than 15 seconds is ignored).",
          "如需清除 ESP32 自身保存的配对，请按住它的 BOOT 按钮约 5 秒后松开（按住超过 15 秒将被忽略）。")
    }

    private var currentPairingState: ESP32PairingState {
        guard let attempt = pairingAttempt else { return pairingOutcome }
        if let list = attempt.candidates { return .choosingBridge(list) }
        if engineConnected {
            switch engine.pairingStage {
            case .exchangingKeys?: return .exchangingKeys
            case .verifying?: return .verifying
            case .paired?: return pairingOutcome
            case .awaitingHelloAck?, nil: return .connecting
            }
        }
        if attempt.chosen == nil {
            // Bluetooth off / not allowed / not known yet: the search cannot look, so no "press BOOT" (the card gives
            // the Bluetooth guidance instead).
            if bleSearchWaitsForBluetooth { return .waitingForBluetooth }
            if carrier.status.phase == "scanning" || connectionActive {
                // The search, including reading each bridge's characteristic: "press BOOT" until a window was seen.
                return carrier.status.pairingWindowSeen ? .lookingForBridge : .waitingForPairingWindow
            }
        }
        return .connecting
    }

    // MARK: - Carrier connection

    /// Callbacks that live as long as the carrier (the per-connection ones are set in `openConnection`).
    private func wireCarrier() {
        carrier.onAvailabilityChanged = { [weak self] availability in self?.carrierAvailabilityChanged(availability) }
        carrier.onStatusChanged = { [weak self] in self?.carrierStatusChanged() }
    }

    /// The carrier's status changed. Pairing search: once it has read a bridge with an open window (its collection
    /// starts), the attempt's deadline leaves at least the collection time plus `pairingStageTimeout` (once per attempt).
    private func carrierStatusChanged() {
        if var attempt = pairingAttempt, !attempt.bleWindowSeen, attempt.isSearching, connectionActive,
           carrier.status.pairingWindowSeen {
            attempt.bleWindowSeen = true
            pairingAttempt = attempt
            DeviceLog.note("ESP32: pairing: a bridge with an open pairing window was found; collecting for "
                           + "\(Int(BridgeBLEPairingCollector.collectionWindow)) s")
            armPairingDeadline(in: BridgeBLEPairingCollector.collectionWindow + Self.pairingStageTimeout, extendOnly: true)
        }
        refreshStatus()
    }

    private func openConnection() {
        generation &+= 1
        let gen = generation
        // Pairing waiting for the user's choice of bridge: nothing connects meanwhile (e.g. Bluetooth back on).
        if pairingAttempt?.choicePending == true {
            setState(.connecting)   // no change (the search attempt left it there)
            refreshStatus()
            return
        }
        if case .unusable(let why) = carrier.availability {
            fail(why)
            return
        }
        // CarPlay runs (`setLinkSearchPaused`): no new search; the one held here starts when the pause ends (a rescan
        // after a rejection, a try with a pending key and the "not found" report keep their state until then). A
        // pairing attempt is not held (none can start during a session).
        if linkSearchPaused, pairingAttempt == nil {
            DeviceLog.note("ESP32: bridge search paused during CarPlay; looking for the bridge when CarPlay ends")
            setState(.connecting)
            refreshStatus()
            return
        }
        // §4.5 lost AUTH_OK on a first pairing: with no key stored there is never an AUTH_FAILED to trigger the retry
        // in `scheduleReconnect`, so an unexpired key of the interrupted pairing is tried once right away (a normal
        // handshake with that key, no PAIR_REQUEST; promoted if mac_bridge verifies, discarded by the engine otherwise).
        if pairingAttempt == nil, !connectWithPendingKey, !configuration.hasPSK, !configuration.pskUnavailable,
           engine.hasUsablePendingPairingKey(now: now()) {
            DeviceLog.note("ESP32: no key stored; trying the key of the interrupted pairing once")
            connectWithPendingKey = true
        }
        if connectWithPendingKey, !engine.hasUsablePendingPairingKey(now: now()) {
            connectWithPendingKey = false   // expired / discarded meanwhile
        }
        if configuration.pskMissing, pairingAttempt == nil, !connectWithPendingKey {
            // Every session is authenticated and encrypted with the PSK (§4.3 / §4.6): without one the handshake could
            // only end in a refusal. (A pairing attempt is the exception: it establishes the PSK. So is the one try with
            // an interrupted pairing's key: the bridge must prove that key.)
            fail(configuration.pskUnavailable
                ? LocalizedText("The bridge key is missing (the stored key could not be read from the Keychain)",
                                "缺少桥接器密钥（无法从钥匙串读取已存储的密钥）")
                : LocalizedText("The bridge key is missing: pair with the bridge again", "缺少桥接器密钥：请重新与桥接器配对"))
            return
        }
        bleAttemptBridge = nil
        carrier.excludedBridges = Set(excludedBLEBridges.keys)
        if let attempt = pairingAttempt {
            carrier.pairingSearch = attempt.chosen.map { .connect($0) } ?? .collect
        } else {
            carrier.pairingSearch = .off
        }
        guard bluetoothAvailable else {
            DeviceLog.note("ESP32: " + unavailableNote(retrying: false))
            setState(.connecting)
            refreshStatus()
            return
        }
        carrier.onEvent = { [weak self] event in
            guard let self, gen == self.generation else { return }
            self.carrierEvent(event)
        }
        // §8.3: the carrier keeps reading even while a send is blocked; every chunk goes straight to the engine.
        carrier.onReceive = { [weak self] data in
            guard let self, gen == self.generation else { return }
            self.engine.transportReceived(data, now: self.now())
            self.afterEngineInput()
        }
        if let problem = carrier.start(configuration) {
            fail(problem)
            return
        }
        // The pacing counts a run of fruitless searches from the start of its first attempt (pairing searches aside).
        if pairingAttempt == nil { searchPacing.attemptStarted(now: now()) }
        connectionActive = true
        engineConnected = false
        sendInFlight = false
        closing = false
        setState(.connecting)
        refreshStatus()
    }

    private func carrierEvent(_ event: BridgeCarrierEvent) {
        switch event {
        case .ready:
            guard !engineConnected else { return }
            bleAttemptBridge = carrier.connectedBridge
            bridgeNotFound = false
            engineConnected = true
            startEngineTimer()
            // Pairing only on the connection the user asked for (one-shot: the attempt ends with this connection).
            let pairing = pairingAttempt != nil ? makeKeyAgreement() : nil
            let pending = connectWithPendingKey && pairing == nil
            connectWithPendingKey = false
            engine.transportConnected(now: now(), pairing: pairing, usingPendingPairingKey: pending)
            afterEngineInput()
        case .closed(let why):
            linkDown(error: why)
        case .failed(let why):
            // Needs the user (e.g. only incompatible bridges found): no automatic retry.
            lastError = why
            dropConnection(error: why)
            if pairingAttemptEnded(nil, carrierProblem: why) { return }
            fail(why)
        case .pairingCandidates(let list):
            // The BLE pairing search is over (its attempt ended; nothing is connected): wait for the user's choice.
            dropConnection(error: nil)
            guard var attempt = pairingAttempt, attempt.chosen == nil, attempt.candidates == nil, !list.isEmpty else {
                linkDown(error: LocalizedText(verbatim: "BLE: unexpected pairing candidates"))   // cannot happen
                return
            }
            attempt.candidates = list
            pairingAttempt = attempt
            DeviceLog.note("ESP32: pairing: \(list.count) bridge(s) with an open pairing window; waiting for the user")
            armPairingDeadline(in: Self.pairingStageTimeout, extendOnly: true)
            refreshStatus()
        }
    }

    /// Exactly one send in flight (L2CAP-credit backpressure, §8.4 / §14.3).
    private func pumpWrites() {
        guard engineConnected, !sendInFlight, connectionActive, let bytes = engine.nextWrite(now: now()) else { return }
        sendInFlight = true
        let gen = generation
        carrier.send(bytes) { [weak self] error in
            guard let self, gen == self.generation else { return }
            self.sendInFlight = false
            if let error {
                // The carrier's complete text.
                self.linkDown(error: (error as? BridgeCarrierError)?.text ?? LocalizedText(verbatim: "\(error)"))
                return
            }
            self.engine.writeCompleted(now: self.now())
            self.afterEngineInput()
        }
    }

    /// Call after every engine input from an I/O callback, timer or public API call.
    private func afterEngineInput() {
        pumpWrites()
        if engineConnected, engine.closeRequested {
            if !closing {
                closing = true
                DeviceLog.note("ESP32: bridge link closing (\(engine.lastCloseReason?.description ?? "?"))")
                let gen = generation
                let work = DispatchWorkItem { [weak self] in
                    guard let self, gen == self.generation else { return }
                    DeviceLog.note("ESP32: final bytes not flushed within 1 s, closing anyway")
                    self.finishEngineClose()
                }
                flushDeadline = work
                callbackQueue.asyncAfter(deadline: .now() + Self.finalFlushTimeout, execute: work)
            }
            if !engine.hasPendingOutput {
                finishEngineClose()
                return
            }
        }
        armTimer()
        refreshStatus()
    }

    /// The engine closed the link and its final bytes are out (or the grace period expired).
    private func finishEngineClose() {
        let reason = engine.lastCloseReason
        dropConnection(error: nil)
        scheduleReconnect(after: reason)
    }

    /// The carrier failed / closed / could not be established (LE disconnect, channel closed, bridge not found).
    private func linkDown(error: LocalizedText) {
        let wasHandshaking = engineConnected
        let alreadyClosing = closing
        lastError = error
        DeviceLog.note("ESP32: \(error.english)")
        // Read before the connection is dropped. Only a normal search counts (a pairing search reports its own way).
        // `searchFoundNoBridge` is about this attempt only (`bridgeNotFound` stays set across attempts until a channel
        // opens): the search pacing needs exactly that.
        let searchFoundNoBridge = !wasHandshaking && pairingAttempt == nil && carrier.lastSearchFoundNoBridge
        if searchFoundNoBridge { bridgeNotFound = true }
        dropConnection(error: error)
        // nil reason = the connection could not be established at all.
        let reason: BridgeLinkCloseReason? = (wasHandshaking || alreadyClosing) ? engine.lastCloseReason : nil
        scheduleReconnect(after: reason, searchFoundNoBridge: searchFoundNoBridge)
    }

    /// Cancels connection + timers and tells the engine (which emits the session / link closes; the engine gets the
    /// English text, `lastCarrierCloseText` keeps both languages for the screens).
    private func dropConnection(error: LocalizedText?) {
        generation &+= 1
        lastCarrierCloseText = error
        let wasEngineConnected = engineConnected
        // Output we are abandoning: a send in flight, or bytes the engine still has queued (e.g. a final ERROR
        // whose 1 s flush window expired). Evaluated before `transportClosed` resets the engine's queue.
        let abandoningOutput = sendInFlight || (wasEngineConnected && engine.hasPendingOutput)
        engineConnected = false
        sendInFlight = false
        closing = false
        flushDeadline?.cancel()
        flushDeadline = nil
        engineTimer?.cancel()
        engineTimer = nil
        if connectionActive {
            connectionActive = false
            if abandoningOutput {
                DeviceLog.note("ESP32: closing the L2CAP channel at once: unsent output abandoned")
            }
            Self.tearDown(carrier, abandoningOutput: abandoningOutput)
        }
        if wasEngineConnected {
            engine.transportClosed(now: now(), error: error?.english)
        }
    }

    /// The carrier's text in both languages for a `.transportLost` close reason that carries it (nil otherwise).
    private func carrierText(for reason: BridgeLinkCloseReason) -> LocalizedText? {
        guard case .transportLost(let why?) = reason, let text = lastCarrierCloseText, text.english == why else { return nil }
        return text
    }

    /// §8.4 / §14.3: while our send is blocked the Bridge may have stopped reading (the phone grants no RFCOMM
    /// credit). With output pending the connection is abandoned at once (`forceCancel`); with nothing pending
    /// `cancel()` is the graceful form. On the LE carrier both close the channel and drop the LE connection, which
    /// the Bridge sees at once (the L2CAP disconnect request goes on the signalling channel, not behind the data).
    /// Callers have already bumped `generation`, so callbacks of the cancelled connection are ignored either way.
    private static func tearDown(_ carrier: BLEBridgeCarrier, abandoningOutput: Bool) {
        if abandoningOutput {
            carrier.forceCancel()
        } else {
            carrier.cancel()
        }
    }

    /// `searchFoundNoBridge`: this attempt ended because its search found no bridge to use (`linkDown`; false from every
    /// other path) — what `BridgeSearchPacing` counts.
    private func scheduleReconnect(after reason: BridgeLinkCloseReason?, searchFoundNoBridge: Bool = false) {
        guard wantsConnection else {
            endSession(reason: .localRequest, newState: .idle)
            refreshStatus()
            return
        }
        // A pairing attempt is one-shot: whatever ended it, report and never retry (§4.5).
        if pairingAttemptEnded(reason, carrierProblem: reason == nil ? lastError : nil) { return }
        // A bridge answered (a handshake ran): a run of fruitless searches is over, whichever way this goes on.
        if reason != nil { searchPacing.reset() }
        // §4.5 lost AUTH_OK: the bridge rejected the stored key and an unconfirmed paired key exists: try it once (a
        // normal handshake with that key; no PAIR_REQUEST). The engine consumes the key with this one connection.
        if let reason, reason.suggestsPairingAgain, engine.hasPendingPairingKey {
            DeviceLog.note("ESP32: the bridge rejected the stored key; trying the key of the unconfirmed pairing once")
            connectWithPendingKey = true
            setState(.connecting)
            cancelReconnect()
            openConnection()
            refreshStatus()
            return
        }
        if handledBLERejection(after: reason) { return }
        switch reconnectPolicy.decide(after: reason) {
        case .stop(let why):
            if case .bridgeUnsupported(let unsupported) = why {
                // §4.6: no session encryption (or no authentication): the attention state; no automatic retry.
                unsupportedBridge = unsupported
                DeviceLog.note("ESP32: \(unsupported.description) Not retrying.")
                fail(unsupported.userText)
            } else if why.isDecryptFailure {
                let text = why.userText(transportName: bearerText, transportDetail: carrierText(for: why))
                let count = reconnectPolicy.consecutiveDecryptFailures
                fail(LocalizedText("\(text.english); stopped after \(count) in a row — something may be altering the "
                                       + "connection. Tap Try Again on the ESP32 screen, or Connect on an iPhone card, to "
                                       + "try again.",
                                   "\(text.chinese)；连续 \(count) 次后已停止，连接可能被篡改或干扰。请在 ESP32 页面轻点“重试”，"
                                       + "或在 iPhone 卡片上轻点“连接”，再试一次。"))
            } else {
                // `description` names the bearer "Bridge" (`describe(transportName:)`); kept for the log's wording.
                fail(why.userText(transportName: LocalizedText("Bridge", "桥接器"), transportDetail: carrierText(for: why)))
            }
        case .retry(let backoffDelay):
            setState(.connecting)
            guard bluetoothAvailable else {
                DeviceLog.note("ESP32: " + unavailableNote(retrying: true))
                refreshStatus()
                return
            }
            guard !linkSearchPaused else {
                // CarPlay runs: no search until it ends (`setLinkSearchPaused(false)` then searches at once, at the
                // normal pace). Still `.connecting`: the link is wanted.
                DeviceLog.note("ESP32: bridge link lost during CarPlay; searching again when CarPlay ends")
                refreshStatus()
                return
            }
            // §9.4's back-off, or the slow pace once the bridge has not been found for a minute. Entering the slow pace is logged once per run.
            let wait = searchPacing.attemptEnded(bridgeNotFound: searchFoundNoBridge, backoffDelay: backoffDelay, now: now())
            if wait.enteredSlowPace {
                DeviceLog.note(String(format: "ESP32: bridge not found for %.0f s; searching every %.0f s (Connect, Try "
                                      + "Again or returning to the app searches now)", wait.notFoundFor ?? 0,
                                      BLEBridgeCarrier.scanTimeout + searchPacing.slowInterval))
            }
            let delay = wait.delay
            reconnectAttempts += 1
            DeviceLog.note(String(format: "ESP32: reconnecting in %.1f s (attempt %d)", delay, reconnectAttempts))
            cancelReconnect()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.reconnectWork = nil
                guard self.wantsConnection, !self.connectionActive else { return }
                self.openConnection()
            }
            reconnectWork = work
            callbackQueue.asyncAfter(deadline: .now() + delay, execute: work)
            refreshStatus()
        }
    }

    private func cancelReconnect() {
        reconnectWork?.cancel()
        reconnectWork = nil
    }

    /// The screens show `message` (`lastError`); the log, the transport state and `onGaveUp` get its English.
    private func fail(_ message: LocalizedText) {
        if pairingAttemptEnded(nil, carrierProblem: message) { return }
        DeviceLog.note("ESP32: giving up: \(message.english)")
        bleRescanAfterRejection = nil
        bridgeNotFound = false
        lastError = message
        cancelReconnect()
        endSession(reason: .error(message.english), newState: .failed(message.english))
        setState(.failed(message.english))
        refreshStatus()
        onGaveUp?(message.english)
    }

    // MARK: - Timers

    private func startEngineTimer() {
        engineTimer?.cancel()
        let gen = generation
        let timer = DispatchSource.makeTimerSource(queue: callbackQueue)
        timer.setEventHandler { [weak self] in
            guard let self, gen == self.generation else { return }
            self.engine.tick(now: self.now())
            self.afterEngineInput()
        }
        timer.schedule(deadline: .distantFuture)
        timer.resume()
        engineTimer = timer
    }

    private func armTimer() {
        guard engineConnected, let timer = engineTimer else { return }
        if let deadline = engine.nextDeadline {
            let delay = max(0, deadline - now())
            timer.schedule(deadline: .now() + delay, leeway: .milliseconds(10))
        } else {
            timer.schedule(deadline: .distantFuture)
        }
    }

    private func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }

    // MARK: - Bluetooth state

    /// The CBCentralManager state: Bluetooth switched off pauses retries until it is back on; permission denied / LE
    /// unsupported gives up.
    private func carrierAvailabilityChanged(_ availability: BridgeCarrierAvailability) {
        switch availability {
        case .available:
            bluetoothChanged(available: true)
        case .unavailable:
            bluetoothChanged(available: false)
        case .unusable(let why):
            bluetoothChanged(available: false)
            guard wantsConnection else { return }
            if case .failed = state { return }
            if connectionActive {
                lastError = why
                dropConnection(error: why)
            }
            fail(why)
        }
    }

    /// Log text only.
    private func unavailableNote(retrying: Bool) -> String {
        retrying ? "Bluetooth unavailable, not retrying until it is back on" : "Bluetooth unavailable, waiting for it"
    }

    private func bluetoothChanged(available: Bool) {
        guard available != bluetoothAvailable else { return }
        bluetoothAvailable = available
        DeviceLog.note("ESP32: Bluetooth " + (available ? "available" : "unavailable"))
        if !available {
            cancelReconnect()   // stop retrying; an established connection reports its own failure
        } else if wantsConnection, !connectionActive {
            if case .failed = state { refreshStatus(); return }
            reconnectPolicy.backoff.reset()
            searchPacing.reset()
            cancelReconnect()
            openConnection()   // held there while CarPlay runs (`setLinkSearchPaused`)
        }
        refreshStatus()
    }

    // MARK: - Engine events

    private func handleEngineEvent(_ event: BridgeEngineEvent) {
        switch event {
        case .phaseChanged(let phase):
            DeviceLog.note("ESP32: bridge link \(phase)")
        case .helloAccepted(let ack):
            DeviceLog.note("ESP32: HELLO_ACK from \(ack.name) fw \(ack.firmwareVersion) v\(ack.version) "
                           + "pairing=\(ack.pairingSupported ? (ack.pairingOpen ? "open" : "closed") : "unsupported")")
        case .paired(let key):
            pairingSucceeded(key)
        case .ready(let snapshot):
            // §4.6: every READY link is encrypted (the engine refuses anything else). Never the keys.
            DeviceLog.note("ESP32: session encrypted (\(BridgeSessionEncryption.algorithmName))")
            reconnectPolicy.linkReady()
            searchPacing.reset()
            reconnectAttempts = 0
            lastError = nil
            needsPairing = false
            unsupportedBridge = nil
            DeviceLog.note("ESP32: BRIDGE_READY name=\(snapshot.name) bt=\(snapshot.btState) local=\(snapshot.localAddress)")
            rememberBLEBridge(snapshot)
            rememberPairedBridgeAddress(snapshot)
            if currentPeer == nil { setState(.ready) }
            onBridgeReady?()
        case .sessionOpened(let session):
            openSession(session)
        case .sessionClosed(let session, let why):
            closeSessionFromEngine(session, why)
        case .data(let sessionID, let data):
            guard let peer = currentPeer, peer.sessionID == sessionID, sessionID != suppressedSessionID else { return }
            emit(.data(data))
        case .rfcommConnectFailed(let e):
            // §6.8: `stage` only says when it failed; the cause is error / bt_status.
            DeviceLog.note("ESP32: RFCOMM connect to \(e.address) failed \(e.stage): \(e.error.name) "
                           + String(format: "bt_status=0x%02X", e.btStatus))
        case .failureHintChanged(let hint):
            if let hint {
                DeviceLog.note("ESP32: hint: \(hint.message)")
            } else {
                DeviceLog.note("ESP32: hint cleared")
            }
        case .pairingConfirmRequest(let e):
            DeviceLog.note("ESP32: pairing confirmation requested by \(e.address)")
            onPairingRequest?(e.address.description, e.numericValue, e.showNumeric)
        case .pairingComplete(let e):
            DeviceLog.note("ESP32: pairing with \(e.address) " + (e.status == 0 ? "succeeded" : "failed (0x\(String(e.status, radix: 16)))")
                           + (e.bonded ? ", bonded" : ""))
            onPairingComplete?(e.address.description, e.status == 0, e.bonded)
        case .aclConnected(let e):
            DeviceLog.note("ESP32: ACL connected \(e.address) (\(e.direction))")
        case .aclDisconnected(let e):
            DeviceLog.note("ESP32: ACL disconnected \(e.address) hci=0x\(String(e.hciReason, radix: 16))")
        case .autoConnectStatusChanged(let s):
            DeviceLog.note("ESP32: auto-connect \(Self.describe(s))")
        case .inquiryStarted(let units):
            DeviceLog.note(String(format: "ESP32: scan started (%d × 1.28 s ≈ %.0f s)", Int(units),
                                  Double(units) * BridgeProtocol.inquiryDurationUnit))
        case .inquiryResult(let result):
            // Third-party devices: the log is mirrored to the device syslog and exported, so only the major device
            // class, RSSI and the OUI (first three address bytes); never the name or the full address. Those are
            // logged only for the device the user picks ("use this address").
            DeviceLog.note("ESP32: scan result \(Self.redactedScanResult(result))")
            onInquiryResult?(result)
        case .inquiryEnded(let end):
            let notShown = engine.inquiryResultsNotShown
            let suffix = notShown > 0 ? "; \(notShown) more device(s) not listed (list full)" : ""
            switch end {
            case .completed(let e): DeviceLog.note("ESP32: scan complete: \(e)\(suffix)")
            case .aborted(let reason): DeviceLog.note("ESP32: scan ended without INQUIRY_COMPLETE: \(reason)\(suffix)")
            }
            onInquiryComplete?(end)
        case .linkClosed(let reason):
            let text = reason.userText(transportName: bearerText, transportDetail: carrierText(for: reason))
            DeviceLog.note("ESP32: bridge link closed: \(reason.describe(transportName: bearerName))")
            lastError = text
            if case .bridgeError(let e) = reason { lastFatalBridgeError = e.description }
            // A stored key the bridge rejects (also mid-session, after a long press cleared its binding): "pair again".
            // Only reported; pairing itself is never started from here (§4.5: only on an explicit user action).
            if reason.suggestsPairingAgain, configuration.hasPSK, pairingAttempt == nil { needsPairing = true }
        case .warning(let message):
            DeviceLog.note("ESP32: warning: \(message)")
            emit(.error(message))
        case .btStateChanged, .rfcommStateChanged, .sendWindowOpened, .bondsUpdated, .statusUpdated:
            break
        @unknown default:
            break
        }
    }

    private func openSession(_ session: RfcommSession) {
        suppressedSessionID = nil
        // Both are nil, never all-zero, while the controller has no address yet (local_addr is zero until
        // WORKING); the peer then gets `localAddress = nil` rather than 00:00:00:00:00:00.
        let local = session.localAddress ?? engine.state.localAddress
        let peer = AccessoryTransportPeer(sessionID: session.sessionID, remoteAddress: session.remoteAddress.description,
                                          localAddress: local?.description, mtu: Int(session.mtu))
        endSession(reason: .error("superseded by session \(session.sessionID)"), newState: .ready)
        DeviceLog.note("ESP32: RFCOMM session \(session.sessionID) open with \(session.remoteAddress) "
                       + "ch=\(session.channel) \(session.direction) mtu=\(session.mtu)")
        currentPeer = peer
        setState(.open(peer))
        emit(.sessionOpened(peer))
    }

    /// Name of the byte-stream bearer for log text (`BridgeLinkCloseReason.describe(transportName:)`, §14), and in both
    /// languages for the screens' texts (`userText(transportName:)`).
    private let bearerText = LocalizedText("Bluetooth LE", "低功耗蓝牙")
    private var bearerName: String { bearerText.english }

    private func closeSessionFromEngine(_ session: RfcommSession, _ why: RfcommSessionEndReason) {
        if session.sessionID == suppressedSessionID {
            suppressedSessionID = nil
            DeviceLog.note("ESP32: RFCOMM session \(session.sessionID) closed (locally reset earlier): \(why)")
            return
        }
        guard let peer = currentPeer, peer.sessionID == session.sessionID else { return }
        let whyText: String
        if case .linkClosed(let r) = why {
            whyText = "bridge link closed (\(r.describe(transportName: bearerName)))"
        } else {
            whyText = "\(why)"
        }
        DeviceLog.note("ESP32: RFCOMM session \(session.sessionID) closed: \(whyText)")
        let reason: AccessoryTransportCloseReason
        var newState: AccessoryTransportState = .ready
        switch why {
        case .bridge(let r, _):
            switch r {
            case .remote: reason = .remote
            case .hostRequest: reason = .localRequest
            case .aclLost: reason = .linkLost
            default: reason = .error(why.description)
            }
        case .linkClosed(let linkReason):
            reason = linkReason == .localRequest ? .localRequest : .transportLost
            if !wantsConnection {
                newState = .idle
            } else if !linkReason.isRetryable {
                newState = .failed(linkReason.description)
            } else {
                newState = .connecting
            }
        default:
            reason = .error(why.description)
        }
        endSession(reason: reason, newState: newState)
    }

    /// resetSession / cancelRFCOMMActivity: close locally now, ignore the Bridge's late DATA / close for it.
    private func closeCurrentSessionLocally() {
        guard let peer = currentPeer else { return }
        suppressedSessionID = peer.sessionID
        DeviceLog.note("ESP32: closing RFCOMM session \(peer.sessionID) locally")
        endSession(reason: .localRequest, newState: .ready)
        engine.rfcommDisconnect(sessionID: peer.sessionID, now: now()) { result in
            if case .failure(let e) = result { DeviceLog.note("ESP32: RFCOMM_DISCONNECT failed: \(e)") }
        }
        afterEngineInput()
    }

    /// MockTransport order: state updated, then `.sessionClosed`, then `.stateChanged`.
    private func endSession(reason: AccessoryTransportCloseReason, newState: AccessoryTransportState) {
        guard let peer = currentPeer else {
            setState(newState)
            return
        }
        currentPeer = nil
        state = newState
        logState(newState)
        emit(.sessionClosed(peer, reason))
        emit(.stateChanged(newState))
    }

    private func setState(_ newState: AccessoryTransportState) {
        guard newState != state else { return }
        state = newState
        logState(newState)
        emit(.stateChanged(newState))
    }

    private func emit(_ event: AccessoryTransportEvent) { onEvent?(event) }

    private func logState(_ s: AccessoryTransportState) { DeviceLog.note("ESP32: state \(Self.describe(s))") }

    // MARK: - BLE bridge selection

    /// Without a preferred bridge: the first one that completed an authenticated handshake (every READY link is
    /// one: AUTH_REQUIRED = 1 and its AUTH_OK MAC verified, so it holds our PSK, not merely the first advertiser in
    /// range; the engine refuses any other bridge) becomes the preferred one. Only that UserDefaults key is written.
    private func rememberBLEBridge(_ snapshot: BridgeStatusBody) {
        guard configuration.bleBridgeAddress == nil else { return }
        guard let address = carrier.connectedBridge?.localAddress.nonZero ?? snapshot.localAddress.nonZero else { return }
        configuration.bleBridgeAddress = address
        ESP32BridgeSettings.saveBLEBridgeAddress(address)
        DeviceLog.note("ESP32: BLE: bridge \(address) remembered as the preferred bridge")
    }

    /// Pairing just succeeded on this connection without the characteristic naming the bridge: its BRIDGE_READY names the
    /// bridge's Bluetooth address. That address is authenticated: BRIDGE_READY comes only after AUTH_OK's MAC verified
    /// with the new key and arrives encrypted with it, so it is from the bridge that was just paired (the readable
    /// characteristic, by contrast, proves nothing). It is stored with the key (shown after pairing and on the ESP32
    /// screen) and becomes the preferred bridge, replacing an older one: `rememberBLEBridge` keeps an existing preference,
    /// so without this a replaced board would leave the old address as the only bridge the app tries. Only those two
    /// UserDefaults keys are written.
    private func rememberPairedBridgeAddress(_ snapshot: BridgeStatusBody) {
        guard recordPairedBridgeAtReady else { return }
        recordPairedBridgeAtReady = false
        guard configuration.hasPSK, configuration.pskPairedAt != nil, let address = snapshot.localAddress.nonZero else { return }
        configuration.pskPairedBridgeAddress = address
        ESP32BridgeSettings.savePairedBridgeAddress(address)
        DeviceLog.note("ESP32: paired bridge's Bluetooth address: \(address)")
        if configuration.bleBridgeAddress != address {
            configuration.bleBridgeAddress = address
            ESP32BridgeSettings.saveBLEBridgeAddress(address)
            DeviceLog.note("ESP32: BLE: paired bridge \(address) remembered as the preferred bridge")
        }
        refreshStatus()
    }

    /// The user tapped Connect (or the PSK / preferred bridge changed): bridges that rejected us may be usable now.
    func clearBLEBridgeExclusions(reason: String) {
        bleRescanAfterRejection = nil
        guard !excludedBLEBridges.isEmpty else { return }
        DeviceLog.note("ESP32: BLE: \(excludedBLEBridges.count) rejected bridge(s) may be tried again (\(reason))")
        excludedBLEBridges.removeAll()
        refreshStatus()
    }

    /// Without a preferred bridge, after an attempt ended (`scheduleReconnect`):
    ///   * the handshake was rejected by the bridge in an authentication-type way (`BridgeBLESelector.excludes`):
    ///     most likely someone else's bridge. Exclude it and search again at once for another one instead of giving
    ///     up (the failure itself is not retryable with that bridge);
    ///   * that immediate search found no other bridge within the scan window: report the rejection now, naming how
    ///     many bridges were rejected, without retrying.
    /// Returns false (the normal reconnect policy applies) in every other case, including a rejection by an
    /// all-zero-address bridge, which cannot be told apart from others and therefore cannot be excluded.
    private func handledBLERejection(after reason: BridgeLinkCloseReason?) -> Bool {
        let rescanOf = bleRescanAfterRejection
        bleRescanAfterRejection = nil
        if let reason {
            guard configuration.bleBridgeAddress == nil, BridgeBLESelector.excludes(after: reason),
                  let address = bleAttemptBridge?.localAddress.nonZero else { return false }
            excludedBLEBridges[address] = reason
            bleRescanAfterRejection = reason
            DeviceLog.note("ESP32: BLE: bridge \(address) rejected the handshake (\(reason)); looking for another bridge")
            setState(.connecting)
            cancelReconnect()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.reconnectWork = nil
                guard self.wantsConnection, !self.connectionActive else { return }
                self.openConnection()
            }
            reconnectWork = work
            callbackQueue.async(execute: work)
            refreshStatus()
            return true
        }
        guard let rescanOf, carrier.lastSearchFoundNoBridge else { return false }
        let n = excludedBLEBridges.count
        let rejected = "\(n) bridge\(n == 1 ? "" : "s") rejected"
        let rejectedChinese = "\(n) 个桥接器拒绝了连接"
        // Every bridge found is one this app cannot use (§4.6: encryption is mandatory): the same attention state and
        // text as when the preferred bridge refuses; a key or address would not help. With different reasons, the
        // latest rejection's (the one this search followed) is shown.
        if case .bridgeUnsupported(let unsupported) = rescanOf,
           excludedBLEBridges.values.allSatisfy({ if case .bridgeUnsupported = $0 { return true } else { return false } }) {
            unsupportedBridge = unsupported
            DeviceLog.note("ESP32: BLE: every bridge found is not supported (\(rejected)). Not retrying.")
            fail(LocalizedText("\(unsupported.description) (No other bridge found over BLE; \(rejected).)",
                               "\(unsupported.userText.chinese)（未通过低功耗蓝牙找到其他桥接器；\(rejectedChinese)）。"))
            return true
        }
        // `"\(rescanOf)"` is its `description` (bearer named "Bridge").
        // No `transportDetail`: `BridgeBLESelector.excludes` is never true for `.transportLost`, so a rescan reason has no
        // carrier text (and `lastCarrierCloseText` may meanwhile belong to a later close).
        let why = rescanOf.userText(transportName: LocalizedText("Bridge", "桥接器"))
        fail(LocalizedText("\(why.english); no other bridge found over BLE (\(rejected)). If the ESP32 was reset, pair it again",
                           "\(why.chinese)；未通过低功耗蓝牙找到其他桥接器（\(rejectedChinese)）。如果 ESP32 已被重置，请重新配对"))
        return true
    }

    // MARK: - Helpers

    private func parse(_ address: String, _ completion: CommandCompletion?) -> BDAddr? {
        if let addr = BDAddr(string: address) { return addr }
        completion?(.failure(.invalidArgument("not a Bluetooth address: \(address)")))
        return nil
    }

    private func logged(_ name: String, _ completion: CommandCompletion?) -> CommandCompletion {
        { result in
            if case .failure(let e) = result { DeviceLog.note("ESP32: \(name) failed: \(e)") }
            completion?(result)
        }
    }

    private func refreshStatus() {
        var s = ESP32TransportStatus()
        s.credentialsError = credentialsError
        s.transportState = Self.describe(state)
        let model = engine.state
        s.bridgeName = model.name ?? engine.helloAck?.name
        s.firmwareVersion = engine.helloAck?.firmwareVersion.description
        switch engine.rfcommState {
        case .idle: s.rfcommState = "IDLE"
        case .connecting(let a): s.rfcommState = "CONNECTING" + (a.map { " \($0)" } ?? "")
        case .open: s.rfcommState = "OPEN"
        }
        s.sessionRemoteAddress = engine.currentSession?.remoteAddress.description
        s.bondCount = model.bondCount
        s.autoConnectStatus = engine.autoConnectStatus
        s.linkReady = engine.phase == .ready
        s.rfcommActive = engine.inquiryBlockedByRFCOMM != nil
        s.inquiryActive = engine.inquiryActive
        s.inquirySupported = engine.phase == .ready ? engine.inquirySupported : nil
        s.rxBytes = engine.counters.bytesReceived
        s.txBytes = engine.counters.bytesSent
        s.reconnectAttempts = reconnectAttempts
        s.bridgeNotFound = bridgeNotFound && wantsConnection && engine.phase != .ready
        s.lastError = lastError
        s.lastFatalBridgeError = lastFatalBridgeError
        s.ble = carrier.status
        s.bleBridgeAddress = configuration.bleBridgeAddress?.description
        s.bleRejectedBridges = excludedBLEBridges.keys.sorted().map(\.description)
        s.pairing = currentPairingState
        s.pairingAttemptID = pairingAttemptID
        s.needsPairing = needsPairing
        s.pskStored = configuration.hasPSK
        s.pskPairedAt = configuration.hasPSK ? configuration.pskPairedAt : nil
        s.pskPairedBridgeAddress = s.pskPairedAt != nil ? configuration.pskPairedBridgeAddress?.description : nil
        s.unsupportedBridge = unsupportedBridge
        if s != status { status = s }
    }

    /// A scan result for the log: major device class, RSSI and the OUI only ("Phone, -60 dBm, 5C:F7:E6:…").
    static func redactedScanResult(_ r: InquiryResultEvent) -> String {
        let deviceClass: String
        switch r.majorDeviceClass {
        case 0x01: deviceClass = "Computer"
        case 0x02: deviceClass = "Phone"
        case 0x04: deviceClass = "Audio"
        default: deviceClass = String(format: "other 0x%02X", r.majorDeviceClass)
        }
        let oui = r.address.bytes.prefix(3).map { String(format: "%02X", $0) }.joined(separator: ":")
        return "\(deviceClass), " + (r.rssiDBm.map { "\($0) dBm" } ?? "RSSI unknown") + ", \(oui):…"
    }

    private static func describe(_ s: AccessoryTransportState) -> String {
        switch s {
        case .idle: return "idle"
        case .connecting: return "connecting"
        case .ready: return "ready"
        case .open(let p): return "open (session \(p.sessionID))"
        case .failed(let why): return "failed: \(why)"
        }
    }

    private static func describe(_ s: RfcommAutoConnectStatus) -> String {
        switch s {
        case .disabled: return "disabled"
        case .waitingForBridge: return "waiting for bridge"
        case .waitingForBluetooth: return "waiting for Bluetooth"
        case .sessionOpen: return "session open"
        case .connecting(let a): return "connecting" + (a.map { " to \($0)" } ?? "")
        case .waitingToRetry(_, let failures): return "waiting to retry (\(failures) failures)"
        case .queryingBonds: return "querying bonds"
        case .needsPairing: return "no phone address and no bond"
        case .ambiguousBonds(let count): return "\(count) bonds, configure the phone address"
        case .noTarget: return "no target"
        case .pausedForInquiry: return "paused while scanning"
        @unknown default: return "unknown"
        }
    }

    /// `describe(_ s: RfcommAutoConnectStatus)` (the log's words) in the interface language, for the ESP32 screen's
    /// Diagnostics. Addresses stay as they are.
    static func screenDescription(_ s: RfcommAutoConnectStatus) -> String {
        switch s {
        case .disabled: return L("disabled", "已关闭")
        case .waitingForBridge: return L("waiting for bridge", "正在等待桥接器")
        case .waitingForBluetooth: return L("waiting for Bluetooth", "正在等待蓝牙")
        case .sessionOpen: return L("session open", "会话已打开")
        case .connecting(let a): return L("connecting" + (a.map { " to \($0)" } ?? ""), "正在连接" + (a.map { " \($0)" } ?? ""))
        case .waitingToRetry(_, let failures):
            return L("waiting to retry (\(failures) failures)", "等待重试（已失败 \(failures) 次）")
        case .queryingBonds: return L("querying bonds", "正在查询配对")
        case .needsPairing: return L("no phone address and no bond", "没有 iPhone 地址，也没有配对")
        case .ambiguousBonds(let count): return L("\(count) bonds, configure the phone address", "\(count) 个配对，请设置 iPhone 地址")
        case .noTarget: return L("no target", "没有目标")
        case .pausedForInquiry: return L("paused while scanning", "搜索期间暂停")
        @unknown default: return L("unknown", "未知")
        }
    }
}
