// SPDX-License-Identifier: GPL-3.0-or-later
//
// BridgeClientEngine: the Host side of Bridge Protocol v1 as a sans-IO, deterministic state machine.
//
// The engine never touches sockets, clocks or threads. The I/O layer (ESP32Transport in the app, the
// in-memory test bridge in the tests) drives it:
//
//     TCP connected               → transportConnected(now:)
//     bytes received              → transportReceived(_:now:)
//     TCP failed / closed         → transportClosed(now:error:)
//     timer fired                 → tick(now:)            (schedule it for `nextDeadline`)
//     after every call            → while no write is in flight: if let w = nextWrite(now:) { send w;
//                                     on completion → writeCompleted(now:) }
//     .linkClosed event           → flush remaining `nextWrite` (a final ERROR frame) and close TCP,
//                                    then ask `ReconnectPolicy` whether / when to reconnect
//
// §4: nothing but HELLO / AUTH (and a final ERROR) is written before BRIDGE_READY arrived; commands,
// PINGs and DATA are refused with `.notReady` until then (the Bridge may drop earlier frames).
//
// §4.6 session encryption is mandatory (`SessionEncryption.swift`): every HELLO sets the ENCRYPTION request bit, and a
// HELLO_ACK without AUTH_REQUIRED or without ENCRYPTED ends the connection before anything else is sent — no AUTH, no
// PAIR_REQUEST (`.bridgeUnsupported`, never retried). That is also the downgrade protection: the handshake MACs do not
// cover the flags, so a path that strips the request bit ends here. The keys are derived as AUTH is queued (from the
// PSK AUTH uses: the configured one, the one a pairing just derived, or the pending key of an interrupted pairing).
// Only the handshake frames of the spec are in clear: HELLO, PAIR_REQUEST, AUTH, and an ERROR sent before AUTH.
// Outbound, every frame after the AUTH frame is sealed in `nextWrite`, i.e. when it is handed to the I/O layer, in
// hand-out order: that is when its counter is taken. A frame dropped from the queue before (closing, session end,
// timed-out request) never takes one, and a frame once handed out is never sealed again (the queue does not re-send; a
// transport loss ends the connection and its keys). Inbound, every frame after AUTH_OK is opened before it is
// dispatched; one that does not verify (or is shorter than 16 bytes) closes the link with a sealed ERROR(DECRYPT_FAILED).
//
// `now` is a monotonic time in seconds (any epoch). All callbacks (`onEvent`, command completions) run
// after the input that caused them has been fully processed, in order, on the caller's thread. They may
// call back into the engine. The engine is not thread-safe: use it from one serial queue.
import Foundation

public final class BridgeClientEngine {
    public typealias NonceSource = (_ count: Int) -> [UInt8]

    // MARK: Public state

    public private(set) var configuration: BridgeClientConfiguration
    public private(set) var phase: BridgeLinkPhase = .disconnected
    /// The accepted HELLO_ACK of the current / last connection.
    public private(set) var helloAck: HelloAckMessage?
    public private(set) var state = BridgeStateModel()
    public private(set) var rfcommState: RfcommSessionState = .idle
    public private(set) var counters = BridgeCounters()
    public private(set) var lastCloseReason: BridgeLinkCloseReason?
    /// Set when the engine closed the link; the I/O layer must close the TCP connection.
    public private(set) var closeRequested = false
    public var autoConnectStatus: RfcommAutoConnectStatus { autoConnect.status }
    /// Actionable advice for the last Bluetooth failure (pairing rejected, link key mismatch, page timeout,
    /// no iAP2 service, no phone address). Cleared when an RFCOMM session opens. Changes are reported as
    /// `.failureHintChanged`.
    public var failureHint: BridgeFailureHint? { hints.current }

    /// Delivered in order after each input has been processed.
    public var onEvent: ((BridgeEngineEvent) -> Void)?

    public var currentSession: RfcommSession? { rfcommState.session }
    /// DATA frames are split to at most this many plaintext payload bytes: HELLO_ACK.max_payload (≤ 4096, the wire limit)
    /// less the 16-byte tag, i.e. 4080 (§4.6).
    public private(set) var maxPayload = BridgeSessionEncryption.maxPlaintextPayload
    /// The ChaCha20-Poly1305 implementation for session encryption. Default: the package's pure-Swift one; the app
    /// injects CryptoKit. Set it before connecting (a connection keeps the instance its keys were made with).
    public var aead: BridgeAEAD = ChaCha20Poly1305()
    /// Effective idle timeout used for the heartbeat (nil = heartbeat off).
    public private(set) var effectiveIdleTimeout: Double?
    public var dataBacklogBytes: Int { queue.dataBacklogBytes }
    public var writeInFlight: Bool { queue.writeInFlight }
    /// Something is queued or in flight.
    public var hasPendingOutput: Bool { queue.writeInFlight || !queue.isEmpty }
    public var pendingRequestCount: Int { pending.count }

    /// A scan (§5.11) is being started (INQUIRY_START not accepted yet, including BUSY retries and closing the
    /// RFCOMM session for it) or running. RFCOMM auto-connect is paused meanwhile (`.pausedForInquiry`).
    public var inquiryActive: Bool { inquiryRunning || inquiryStart != nil }
    /// The Bridge accepted INQUIRY_START and its INQUIRY_COMPLETE has not arrived yet.
    public private(set) var inquiryRunning = false
    /// Whether the firmware supports scanning: nil = not known yet; false after RESPONSE(UNSUPPORTED) to
    /// INQUIRY_START / INQUIRY_CANCEL (§5.11: old firmware); true after any other RESPONSE to them. Per TCP
    /// connection (reset by `transportConnected`).
    public private(set) var inquirySupported: Bool?
    /// Results of the running / last scan in arrival order, one entry per address. An entry is replaced in place
    /// (same position) when a later report for its address carries a new non-empty name (§6.9). At most
    /// `configuration.inquiryMaxResults` entries. Cleared when the Bridge accepts the next INQUIRY_START.
    public private(set) var inquiryResults: [InquiryResultEvent] = []
    /// New addresses of the running / last scan that were not added to `inquiryResults` because it was full.
    public private(set) var inquiryResultsNotShown = 0
    /// What makes `startInquiry` (without `disconnectingRFCOMM`) refuse with `.rfcommActive` right now: an RFCOMM
    /// session, an outgoing connect, or an RFCOMM_CONNECT still waiting for its RESPONSE. nil = nothing.
    public var inquiryBlockedByRFCOMM: RfcommSessionState? { rfcommBlockingInquiry() }
    /// The current connection is a pairing connection (`transportConnected(now:pairing:)`, §4.5): where it is. nil for
    /// a normal connection and once the link has closed.
    public private(set) var pairingStage: BridgePairingStage?
    /// A pairing sent AUTH with its new PSK but the connection then ended without any answer from the Bridge (§4.5:
    /// AUTH_OK lost in transit — the Bridge may already use the new PSK while we do not): transport loss, handshake
    /// timeout, dead link or a local close after AUTH. Not after an explicit ERROR / a wrong mac_bridge (then nothing
    /// was committed). When a later normal connection gets AUTH_FAILED / a wrong mac_bridge, or no PSK is configured at
    /// all, the I/O layer may connect ONCE with `usingPendingPairingKey: true` to try it (no PAIR_REQUEST is sent); it
    /// is promoted (`.paired`) only if mac_bridge verifies, and discarded after that one try either way. Also discarded
    /// when a normal connection authenticates with the configured PSK, by a new pairing, and
    /// `pendingPairingKeyLifetime` after it was kept (engine time; checked on every input and by
    /// `hasUsablePendingPairingKey(now:)`). Memory only.
    public var hasPendingPairingKey: Bool { pendingPairingPSK != nil }

    /// How long an unconfirmed pairing key is kept (seconds of engine time).
    public static let pendingPairingKeyLifetime: Double = 300

    /// `hasPendingPairingKey`, after discarding the key if it has expired at `now`.
    public func hasUsablePendingPairingKey(now: Double) -> Bool {
        expirePendingPairingKey(now: now)
        return pendingPairingPSK != nil
    }

    /// Forgets the pending key (e.g. the user entered or forgot the PSK).
    public func discardPendingPairingKey() {
        pendingPairingPSK = nil
        pendingPairingPSKExpiresAt = nil
    }

    // MARK: Private state

    private let nonceSource: NonceSource
    private var decoder = BridgeFrameDecoder()
    private var queue: BridgeOutboundQueue
    private var autoConnect: RfcommAutoConnectPolicy
    private var hints = BridgeFailureHintTracker()
    private var clientNonce: [UInt8] = []
    private var handshakeDeadline: Double?
    /// Pairing connection: the key agreement until the shared secret is computed (or the link closes).
    private var pairingAgreement: BridgeKeyAgreement?
    /// Pairing connection: our ephemeral public key (part of the HKDF info).
    private var pairingHostPublicKey: [UInt8] = []
    /// Pairing connection: the derived PSK, used for AUTH; becomes `configuration.psk` once mac_bridge verified. Also the
    /// pending key on a `usingPendingPairingKey` connection.
    private var pairingCandidatePSK: String?
    /// A pairing whose AUTH was sent but whose AUTH_OK never arrived (connection lost / timed out after AUTH): the Bridge
    /// may have stored this PSK (§4.5: a lost AUTH_OK). Memory only, never replaces `configuration.psk` by itself.
    private var pendingPairingPSK: String?
    /// When `pendingPairingPSK` is discarded (engine time).
    private var pendingPairingPSKExpiresAt: Double?
    // Session encryption (§4.6), per connection.
    /// HELLO.flags as sent (part of the key derivation): always the ENCRYPTION request bit.
    private var helloFlagsSent: UInt8 = HelloMessage.flagEncryption
    /// Tests only (`@testable`): HELLO.flags to send instead (reserved bits of a vector case, or the request bit
    /// missing to check that a HELLO_ACK which then sets ENCRYPTED is refused).
    var helloFlagsOverrideForTesting: UInt8?
    /// Host → Bridge: keys derived (AUTH queued); sealing starts with the first frame handed out after AUTH.
    private var txCipher: BridgeFrameCipher?
    private var txSealing = false
    /// Bridge → Host: keys derived; opening starts with the first frame after AUTH_OK.
    private var rxCipher: BridgeFrameCipher?
    private var rxOpening = false
    private var lastRxTime: Double = 0
    private var lastTxTime: Double = 0
    /// When the write currently in flight was handed out (nil: none).
    private var writeHandedOutAt: Double?
    private var pingQueuedOrUnwritten = false
    /// The heartbeat PING waiting for its PONG (RX-silence probes are not repeated while it is pending).
    private var heartbeatPingID: UInt16?
    private var heartbeatNotBefore: Double = 0
    private var nextRequestID: UInt16 = 1
    private var pending: [UInt16: PendingRequest] = [:]
    private var deliveries: [() -> Void] = []
    private var delivering = false
    /// Increments on every RFCOMM_OPENED / RFCOMM_CONNECT_FAILED / RFCOMM_CLOSED, to tell whether a
    /// RESPONSE(OK) to RFCOMM_CONNECT is older than the outcome it announces.
    private var rfcommEventSequence: UInt64 = 0
    private var connectingSince: Double?
    private var autoConnectRequestID: UInt16?
    /// `startInquiry` not yet accepted by the Bridge.
    private var inquiryStart: InquiryStartOperation?
    /// Host-side guard for the running scan (see `inquiryCompletionGrace`).
    private var inquiryDeadline: Double?
    /// Addresses counted in `inquiryResultsNotShown` (each counted once; tracking bounded by `notShownTrackingLimit`).
    private var inquiryNotShownAddresses: Set<BDAddr> = []
    private static let notShownTrackingLimit = 1024
    /// An RFCOMM_DISCONNECT sent to free RFCOMM for a scan targeted an outgoing connect: its
    /// RFCOMM_CONNECT_FAILED(CANCELLED) is ours, not a failed auto-connect attempt — also when the scan start
    /// was cancelled / failed meanwhile. Cleared by the next RFCOMM_CONNECT_FAILED / RFCOMM_OPENED.
    private var connectCancelledForScan = false
    /// RFCOMM_DISCONNECTs for new sessions the phone opens while RFCOMM is being released for a scan, after the
    /// first one; one more reopened session fails the start with `.rfcommKeptReopening`.
    private static let inquiryMaxExtraReleases = 3

    private struct InquiryStartOperation {
        enum Stage: Equatable {
            /// Issue the next step at the next opportunity.
            case ready
            /// INQUIRY_CANCEL sent to learn whether the firmware supports scanning before closing RFCOMM.
            case probing(UInt16)
            /// RFCOMM_DISCONNECT(0) sent (id while unanswered); waiting until no session / connect is left.
            case releasingRFCOMM(UInt16?)
            /// INQUIRY_START in flight.
            case starting(UInt16)
            /// RESPONSE(BUSY): send INQUIRY_START again at `until`.
            case waitingAfterBusy(until: Double)
        }
        let durationUnits: UInt8
        let disconnectingRFCOMM: Bool
        let completion: ((Result<Void, BridgeInquiryError>) -> Void)?
        var stage: Stage = .ready
        var probed = false
        /// When the first INQUIRY_START was sent: the BUSY retry window starts here.
        var firstStartSentAt: Double?
        /// Deadline for the session / connect targeted by the last RFCOMM_DISCONNECT to be gone.
        var releaseDeadline: Double?
        /// What the last RFCOMM_DISCONNECT for this scan was aimed at (nil: none sent yet).
        var releaseTarget: RfcommSessionState?
        var disconnectsSent = 0
        var cancelRequested = false
    }

    private struct PendingRequest {
        enum Kind { case command(BridgeCommand), ping }
        let id: UInt16
        let kind: Kind
        let issuedAt: Double
        let deadline: Double?
        let rfcommSequenceAtIssue: UInt64
        /// User completion, delivered deferred.
        let completion: ((Result<BridgeResponse, BridgeCommandError>) -> Void)?
        let pingCompletion: ((Result<Data, BridgeCommandError>) -> Void)?
    }

    public init(configuration: BridgeClientConfiguration = BridgeClientConfiguration(),
                nonceSource: @escaping NonceSource = BridgeClientEngine.systemRandomBytes) {
        self.configuration = configuration
        self.nonceSource = nonceSource
        queue = BridgeOutboundQueue(limits: configuration.queueLimits)
        autoConnect = RfcommAutoConnectPolicy(configuration: configuration.autoConnect)
    }

    /// Cryptographically secure random bytes (`SystemRandomNumberGenerator`: getrandom / arc4random).
    public static func systemRandomBytes(_ count: Int) -> [UInt8] {
        var rng = SystemRandomNumberGenerator()
        return (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &rng) }
    }

    // MARK: - Transport inputs

    /// The TCP connection is established: start the handshake (HELLO).
    ///
    /// `pairing` (§4.5): non-nil makes this one connection a pairing connection. After HELLO_ACK the engine sends
    /// PAIR_REQUEST with a fresh ephemeral key from `pairing` instead of AUTH (only when the Bridge requires
    /// authentication and reports PAIRING_SUPPORTED and PAIRING_OPEN; otherwise it closes with `.pairingFailed`
    /// without sending anything), derives the new PSK from PAIR_RESPONSE, authenticates with it and emits `.paired`
    /// once mac_bridge verified; then the connection continues as a normal Host session. The engine never pairs on its
    /// own: a later connection (reconnect) is a normal one unless the I/O layer passes a key agreement again.
    /// nil: exactly the normal handshake.
    ///
    /// `usingPendingPairingKey` (no effect without an unexpired pending key, ignored with `pairing`): a normal handshake
    /// that authenticates with the pending key instead of `configuration.psk` (which may be nil); see
    /// `hasPendingPairingKey`.
    public func transportConnected(now: Double, pairing: BridgeKeyAgreement? = nil, usingPendingPairingKey: Bool = false) {
        perform(now) {
            // Contract: `transportClosed` for the previous connection first. If the I/O layer did not, end the
            // old link silently: a `.linkClosed` delivered now would make it close the *new* TCP connection.
            if phase != .disconnected {
                emit(.warning("transportConnected while the previous link was still up; ending it"))
                closeLink(.transportLost("superseded by a new connection"), now: now, announce: false)
            }
            pairingAgreement = pairing
            pairingStage = pairing == nil ? nil : .awaitingHelloAck
            pairingHostPublicKey = []
            pairingCandidatePSK = nil
            expirePendingPairingKey(now: now)
            if pairing != nil {
                discardPendingPairingKey()   // a new pairing supersedes an unconfirmed one
            } else if usingPendingPairingKey, let pending = pendingPairingPSK {
                discardPendingPairingKey()   // one try only
                pairingCandidatePSK = pending
            }
            decoder.reset()
            queue.reset()
            resetEncryption()
            helloFlagsSent = helloFlagsOverrideForTesting ?? HelloMessage.flagEncryption
            writeHandedOutAt = nil
            closeRequested = false
            lastCloseReason = nil
            helloAck = nil
            maxPayload = BridgeSessionEncryption.maxPlaintextPayload
            effectiveIdleTimeout = nil
            nextRequestID = 1
            pingQueuedOrUnwritten = false
            heartbeatPingID = nil
            heartbeatNotBefore = 0
            inquirySupported = nil   // possibly other firmware behind the same address now
            counters.connections += 1
            clientNonce = Array(nonceSource(BridgeProtocol.nonceLength).prefix(BridgeProtocol.nonceLength))
            if clientNonce.count < BridgeProtocol.nonceLength {
                clientNonce += [UInt8](repeating: 0, count: BridgeProtocol.nonceLength - clientNonce.count)
            }
            let hello = HelloMessage(minVersion: configuration.minVersion, maxVersion: configuration.maxVersion,
                                     clientNonce: clientNonce, name: configuration.clientName, flags: helloFlagsSent)
            queue.enqueueControl(BridgeFrame(type: .hello, payload: Data(hello.encodeBody())))
            handshakeDeadline = now + configuration.handshakeTimeout
            lastRxTime = now
            lastTxTime = now
            setPhase(.awaitingHelloAck)
        }
    }

    /// Bytes from TCP, arbitrarily split / coalesced.
    public func transportReceived(_ data: Data, now: Double) {
        perform(now) {
            guard phase != .disconnected, !data.isEmpty else { return }
            counters.bytesReceived += data.count
            // §2 framing (magic, wire length ≤ 4096) comes first; §4.6 opening second, frame by frame, so the frame
            // right after AUTH_OK in the same read is already the first encrypted one.
            let output = decoder.feed(data)
            for wire in output.frames {
                guard phase != .disconnected else { break }
                var frame = wire
                if rxOpening {
                    switch rxCipher?.open(wire) ?? .failure(.authenticationFailed) {
                    case .success(let plain):
                        frame = plain
                    case .failure(let why):
                        // Fatal, no resync. Our sending direction is intact: the ERROR is sealed as usual.
                        closeLink(.decryptFailed(why), now: now,
                                  finalError: BridgeErrorMessage(code: .decryptFailed, message: "frame does not verify"))
                        continue
                    }
                }
                handleFrame(frame, now: now)
            }
            if let error = output.error, phase != .disconnected {
                closeLink(.protocolViolation(error.description), now: now,
                          finalError: BridgeErrorMessage(code: error.code, message: "framing error"))
            }
        }
    }

    /// The TCP connection is gone (peer closed, network error, or the I/O layer closed it).
    /// Always call this once per connection, also after `.linkClosed`.
    public func transportClosed(now: Double, error: String? = nil) {
        perform(now) {
            if phase != .disconnected { closeLink(.transportLost(error), now: now) }
            queue.reset()
            writeHandedOutAt = nil
            decoder.reset()
            closeRequested = false
            resetEncryption()   // the session's keys end with its connection
        }
    }

    /// Wipes and drops both directions' keys (§4.6: discarded when the session ends).
    private func resetEncryption() {
        txCipher?.wipe()
        rxCipher?.wipe()
        txCipher = nil
        rxCipher = nil
        txSealing = false
        rxOpening = false
    }

    /// Timers: handshake timeout, command timeouts, heartbeat, dead link, auto-connect retries.
    public func tick(now: Double) {
        perform(now) { serviceTimers(now: now) }
    }

    /// The earliest time `tick` should be called, or nil when nothing is scheduled.
    public var nextDeadline: Double? {
        var times: [Double] = []
        if phase.isHandshaking, let d = handshakeDeadline { times.append(d) }
        for p in pending.values { if let d = p.deadline { times.append(d) } }
        if phase == .ready {
            // §8.4 / §9.2: no liveness verdict while our own write is in flight.
            if let dead = deadLinkTimeout, !queue.writeInFlight { times.append(lastRxTime + dead) }
            if let ping = heartbeatDeadline() { times.append(ping) }
            if let since = connectingSince { times.append(since + configuration.connectingGuardTimeout) }
            if let wake = autoConnect.wakeUpTime { times.append(wake) }
            if let op = inquiryStart {
                switch op.stage {
                case .waitingAfterBusy(let until): times.append(until)
                case .releasingRFCOMM: if let d = op.releaseDeadline { times.append(d) }
                case .ready, .probing, .starting: break
                }
            }
            if inquiryRunning, let d = inquiryDeadline { times.append(d) }
        }
        return times.min()
    }

    // MARK: - Writes (one in flight, §8.4)

    /// The next buffer to write, or nil while a write is in flight / nothing is queued.
    ///
    /// §4.6: the frames are sealed here, in hand-out order (HELLO, PAIR_REQUEST, the AUTH frame itself and an ERROR
    /// before AUTH in clear, every frame after AUTH sealed): a frame takes the next counter exactly when it becomes part of
    /// a returned buffer. The I/O layer must write every returned buffer completely or end the connection (it never
    /// re-requests or rewrites a buffer); the counters on the wire are then gap-free and never reused.
    public func nextWrite(now: Double) -> Data? {
        var sealFailed = false
        let handedOut = queue.nextWrite(frameOverhead: BridgeSessionEncryption.tagLength) { [self] frame, out in
            guard txSealing else {
                frame.append(to: &out)
                // Every later frame of this connection is sealed (the keys exist once AUTH is queued).
                if frame.type == .auth { txSealing = true }
                return true
            }
            guard let tx = txCipher, tx.seal(frame, appendingTo: &out) else {
                sealFailed = true
                return false
            }
            return true
        }
        if sealFailed {
            // Cannot happen with valid keys and frames ≤ 4080 bytes; never send such a frame in clear.
            perform(now) {
                emit(.warning("could not encrypt an outgoing frame; closing the link"))
                closeLink(.protocolViolation("could not encrypt an outgoing frame"), now: now)
                queue.clearQueued()
            }
        }
        guard let write = handedOut else { return nil }
        lastTxTime = now
        writeHandedOutAt = now
        counters.bytesSent += write.bytes.count
        counters.framesSent += write.frames.count
        for f in write.frames {
            switch f.type {
            case .data: counters.dataBytesSent += f.payload.count
            case .ping: pingQueuedOrUnwritten = false
            default: break
            }
        }
        return write.bytes
    }

    /// The write handed out by `nextWrite` has been accepted by the transport.
    public func writeCompleted(now: Double) {
        perform(now) {
            guard queue.writeInFlight else { return }
            // A write blocked by backpressure kept our PINGs from reaching the Bridge: restart the silence
            // window now (§8.4 / §9.2), as bridge_client.py does.
            if let start = writeHandedOutAt, now - start >= configuration.blockedWriteThreshold {
                lastRxTime = max(lastRxTime, now)
            }
            writeHandedOutAt = nil
            if queue.writeCompleted() { emit(.sendWindowOpened) }
        }
    }

    /// Tests only (`@testable`): queues `frame` on the control lane as is, so it goes through the normal hand-out path
    /// (`nextWrite`, incl. §4.6 sealing) — e.g. a vector's DATA frame for a session the engine does not know.
    func enqueueFrameForTesting(_ frame: BridgeFrame, now: Double) {
        perform(now) { queue.enqueueControl(frame) }
    }

    // MARK: - DATA

    /// Queue RFCOMM bytes for the current session (split into DATA frames ≤ max_payload).
    @discardableResult
    public func send(_ data: Data, now: Double) -> BridgeSendResult {
        var result = BridgeSendResult.rejected(.notReady)
        perform(now) {
            if phase != .ready {
                result = .rejected(.notReady)
            } else if let session = rfcommState.session {
                result = queue.enqueueData(data, sessionID: session.sessionID, maxPayload: maxPayload)
            } else {
                result = .rejected(.noSession)
            }
            if !result.wasQueued { counters.sendsRejected += 1 }
        }
        return result
    }

    // MARK: - Local control

    /// Close the link at the app's request (no reconnect is suggested for `.localRequest`).
    public func close(now: Double) {
        perform(now) { closeLink(.localRequest, now: now) }
    }

    /// Change the auto-connect configuration; takes effect immediately.
    public func setAutoConnect(_ config: RfcommAutoConnectConfiguration, now: Double) {
        perform(now) {
            configuration.autoConnect = config
            autoConnect.configuration = config
            autoConnect.retryNow(now: now)
        }
    }

    /// Change the PSK / client parameters used by the next handshake (does not affect the current link).
    public func updateConfiguration(_ update: (inout BridgeClientConfiguration) -> Void, now: Double) {
        perform(now) {
            update(&configuration)
            autoConnect.configuration = configuration.autoConnect
        }
    }

    /// Ask the auto-connect policy to try again now (e.g. a "Connect phone" button).
    public func retryAutoConnectNow(now: Double) {
        perform(now) { autoConnect.retryNow(now: now) }
    }

    // MARK: - Commands (§5)

    /// Generic command. Returns the request ID, or nil when refused (the completion then gets the error).
    @discardableResult
    public func sendCommand(_ command: BridgeCommand, now: Double, timeout: Double? = nil,
                            completion: ((Result<BridgeResponse, BridgeCommandError>) -> Void)? = nil) -> UInt16? {
        var id: UInt16?
        perform(now) { id = issueCommand(command, now: now, timeout: timeout, completion: completion) }
        return id
    }

    public func getStatus(now: Double, completion: ((Result<BridgeStatusBody, BridgeCommandError>) -> Void)? = nil) {
        sendCommand(.getStatus, now: now) { result in
            completion?(result.flatMap { r in
                Result { try BridgeStatusBody(body: r.body, type: .response) }
                    .mapError { .malformedResponse(String(describing: $0)) }
            })
        }
    }

    public func listBonds(now: Double, completion: ((Result<[BondEntry], BridgeCommandError>) -> Void)? = nil) {
        sendCommand(.listBonds, now: now) { result in
            completion?(result.flatMap { r in
                Result { try BondEntry.decodeList(r.body) }.mapError { .malformedResponse(String(describing: $0)) }
            })
        }
    }

    /// RFCOMM_CONNECT. Default: SDP lookup of the iAP2 service UUID (mode = 1). Success only means
    /// "started"; the outcome is `.sessionOpened` or `.rfcommConnectFailed`.
    public func rfcommConnect(address: BDAddr, mode: RfcommConnectMode = .sdp(BridgeProtocol.iAP2ServiceUUID),
                              now: Double, completion: ((Result<Void, BridgeCommandError>) -> Void)? = nil) {
        if address.isZero { failLater(completion, .invalidArgument("zero address"), now: now); return }
        if case .channel(let ch) = mode, !(1...30).contains(ch) {
            failLater(completion, .invalidArgument("channel \(ch) outside 1...30"), now: now); return
        }
        sendCommand(.rfcommConnect(address: address, mode: mode), now: now) { completion?($0.map { _ in () }) }
    }

    /// RFCOMM_DISCONNECT; 0 = the current session or the outgoing connect in progress.
    public func rfcommDisconnect(sessionID: UInt16 = 0, now: Double,
                                 completion: ((Result<Void, BridgeCommandError>) -> Void)? = nil) {
        sendCommand(.rfcommDisconnect(sessionID: sessionID), now: now) { completion?($0.map { _ in () }) }
    }

    /// BT_DISCONNECT; zero address = the current ACL peer.
    public func btDisconnect(address: BDAddr = .zero, now: Double,
                             completion: ((Result<Void, BridgeCommandError>) -> Void)? = nil) {
        sendCommand(.btDisconnect(address: address), now: now) { completion?($0.map { _ in () }) }
    }

    /// SET_PAIRING_MODE. `hostConfirms`: forward confirmations as `.pairingConfirmRequest` (else the Bridge
    /// accepts automatically). `timeoutSeconds` 0 = until switched off.
    public func setPairingMode(enabled: Bool, hostConfirms: Bool = false, timeoutSeconds: UInt16 = 120, now: Double,
                               completion: ((Result<Void, BridgeCommandError>) -> Void)? = nil) {
        sendCommand(.setPairingMode(enable: enabled, hostConfirms: hostConfirms, timeoutSeconds: timeoutSeconds),
                    now: now) { completion?($0.map { _ in () }) }
    }

    public func setConnectable(_ enabled: Bool, now: Double,
                               completion: ((Result<Void, BridgeCommandError>) -> Void)? = nil) {
        sendCommand(.setConnectable(enabled), now: now) { completion?($0.map { _ in () }) }
    }

    /// PAIRING_REPLY to a `.pairingConfirmRequest` (the Bridge rejects by itself after 25 s).
    public func replyToPairing(address: BDAddr, accept: Bool, now: Double,
                               completion: ((Result<Void, BridgeCommandError>) -> Void)? = nil) {
        sendCommand(.pairingReply(address: address, accept: accept), now: now) { completion?($0.map { _ in () }) }
    }

    public func deleteBond(address: BDAddr, now: Double,
                           completion: ((Result<Void, BridgeCommandError>) -> Void)? = nil) {
        sendCommand(.deleteBond(address: address), now: now) { completion?($0.map { _ in () }) }
    }

    public func clearBonds(now: Double, completion: ((Result<Void, BridgeCommandError>) -> Void)? = nil) {
        sendCommand(.clearBonds, now: now) { completion?($0.map { _ in () }) }
    }

    /// An explicit PING (the heartbeat sends its own). Result: the echoed payload.
    public func ping(payload: Data = Data(), now: Double, completion: ((Result<Data, BridgeCommandError>) -> Void)? = nil) {
        perform(now) {
            guard payload.count <= BridgeProtocol.pingMaxPayload else {
                deliver { completion?(.failure(.invalidArgument("PING payload > 16 bytes"))) }
                return
            }
            _ = issuePing(payload: payload, now: now, completion: completion)
        }
    }

    // MARK: - Inquiry (§5.11, §6.9, §6.10)

    /// INQUIRY_START: scan for discoverable Bluetooth Classic devices for `durationUnits` × 1.28 s (1...48).
    /// The completion reports whether the Bridge accepted the scan; then come `.inquiryResult` events (one per
    /// address, plus one more when a later report brings the name, §6.9) and exactly one `.inquiryEnded`. RFCOMM
    /// auto-connect is paused from this call until the scan ends, and resumes afterwards without counting a failure.
    ///
    /// - Scan and RFCOMM are mutually exclusive: with an RFCOMM session open / being connected the call fails
    ///   with `.rfcommActive` and the session is left alone, unless `disconnectingRFCOMM` is true: then (after
    ///   checking with a harmless INQUIRY_CANCEL that the firmware can scan at all, if not known yet; a probe
    ///   without a valid answer fails the start and leaves RFCOMM alone) the session / outgoing connect is closed
    ///   with RFCOMM_DISCONNECT(0) first. Only for an explicit user request. A session the phone reopens
    ///   meanwhile is closed again (RFCOMM_DISCONNECT with its ID), at most 3 times, then `.rfcommKeptReopening`.
    /// - RESPONSE(BUSY) is temporary: retried every second for `inquiryBusyRetryWindow` after the first
    ///   INQUIRY_START sent, then `.busy`.
    /// - RESPONSE(UNSUPPORTED) → `.unsupported`, remembered for this connection (`inquirySupported == false`).
    public func startInquiry(durationUnits: UInt8 = BridgeProtocol.inquiryDefaultDuration, disconnectingRFCOMM: Bool = false,
                             now: Double, completion: ((Result<Void, BridgeInquiryError>) -> Void)? = nil) {
        perform(now) {
            let refusal: BridgeInquiryError?
            if phase != .ready {
                refusal = .command(.notReady)
            } else if !BridgeProtocol.inquiryDurationRange.contains(durationUnits) {
                refusal = .invalidDuration(durationUnits)
            } else if inquirySupported == false {
                refusal = .unsupported
            } else if inquiryActive {
                refusal = .alreadyScanning
            } else if !disconnectingRFCOMM, let blocking = rfcommBlockingInquiry() {
                refusal = .rfcommActive(blocking)
            } else {
                refusal = nil
            }
            if let refusal {
                deliver { completion?(.failure(refusal)) }
                return
            }
            inquiryStart = InquiryStartOperation(durationUnits: durationUnits, disconnectingRFCOMM: disconnectingRFCOMM,
                                                 completion: completion)
            driveInquiryStart(now: now)
        }
    }

    /// INQUIRY_CANCEL. `.stopping`: INQUIRY_COMPLETE (reason 1, or 2 if the controller did not confirm) follows.
    /// `.notRunning`: nothing to stop, including the race where the scan ended by itself first
    /// (INQUIRY_COMPLETE(0), then NOT_CONNECTED). A scan that is still being started is abandoned (its
    /// `startInquiry` completion gets `.cancelled`); if its INQUIRY_START is already in flight, INQUIRY_CANCEL
    /// follows it and a BUSY answer to the start is not retried.
    public func cancelInquiry(now: Double,
                              completion: ((Result<BridgeInquiryCancelResult, BridgeInquiryError>) -> Void)? = nil) {
        perform(now) {
            guard phase == .ready else {
                deliver { completion?(.failure(.command(.notReady))) }
                return
            }
            if var op = inquiryStart {
                guard case .starting = op.stage else {
                    finishInquiryStart(.failure(.cancelled))
                    deliver { completion?(.success(.notRunning)) }
                    return
                }
                op.cancelRequested = true
                inquiryStart = op
            } else if !inquiryRunning {
                deliver { completion?(.success(.notRunning)) }
                return
            }
            _ = issueCommand(.inquiryCancel, now: now, timeout: nil) { result in
                completion?(Self.inquiryCancelResult(result))
            }
        }
    }

    private static func inquiryCancelResult(_ result: Result<BridgeResponse, BridgeCommandError>)
        -> Result<BridgeInquiryCancelResult, BridgeInquiryError> {
        switch result {
        case .success: return .success(.stopping)
        case .failure(.failed(status: .notConnected, _)): return .success(.notRunning)
        case .failure(.failed(status: .unsupported, _)): return .failure(.unsupported)
        case .failure(let e): return .failure(.command(e))
        }
    }

    // MARK: - Internals: delivery

    /// Runs `body`, then the policies, then delivers queued events / completions (outermost call only).
    private func perform(_ now: Double, _ body: () -> Void) {
        body()
        afterInput(now: now)
        flushDeliveries()
    }

    private func emit(_ event: BridgeEngineEvent) {
        deliveries.append { [weak self] in self?.onEvent?(event) }
    }

    private func deliver(_ work: @escaping () -> Void) { deliveries.append(work) }

    private func failLater<T>(_ completion: ((Result<T, BridgeCommandError>) -> Void)?, _ error: BridgeCommandError,
                              now: Double) {
        perform(now) { deliver { completion?(.failure(error)) } }
    }

    private func flushDeliveries() {
        guard !delivering else { return }
        delivering = true
        defer { delivering = false }
        while !deliveries.isEmpty {
            let batch = deliveries
            deliveries.removeAll()
            for work in batch { work() }
        }
    }

    private func setPhase(_ p: BridgeLinkPhase) {
        guard p != phase else { return }
        phase = p
        emit(.phaseChanged(p))
    }

    private func setRfcomm(_ s: RfcommSessionState) {
        guard s != rfcommState else { return }
        rfcommState = s
        if case .connecting = s {} else { connectingSince = nil }
        emit(.rfcommStateChanged(s))
    }

    // MARK: - Internals: timers and policies

    private var pingInterval: Double? { effectiveIdleTimeout.map { max(0.05, $0 / 3) } }

    /// Heartbeat (§9.2), two triggers, at most one heartbeat PING queued at a time:
    ///   * TX idle: nothing written for idle/3 and nothing to write — keeps the Bridge's idle timer happy;
    ///   * RX silence: nothing received for idle/3 and no heartbeat PING unanswered — a PONG proves the
    ///     Bridge alive even while we are busy sending (otherwise a quiet Bridge would look dead).
    private func heartbeatDue(now: Double) -> Bool {
        guard let due = heartbeatDeadline() else { return false }
        return now >= due
    }

    private func heartbeatDeadline() -> Double? {
        guard phase == .ready, let interval = pingInterval, !pingQueuedOrUnwritten else { return nil }
        var times: [Double] = []
        if !queue.writeInFlight, queue.isEmpty { times.append(lastTxTime + interval) }
        if heartbeatPingID == nil { times.append(lastRxTime + interval) }
        return times.min().map { max($0, heartbeatNotBefore) }
    }

    private var deadLinkTimeout: Double? {
        guard let idle = effectiveIdleTimeout else { return nil }
        return configuration.deadLinkTimeout ?? idle
    }

    private func serviceTimers(now: Double) {
        if phase.isHandshaking, let d = handshakeDeadline, now >= d {
            closeLink(.handshakeTimeout, now: now)
            return
        }
        // Command / PING timeouts, deterministic order.
        let expired = pending.values.filter { ($0.deadline ?? .infinity) <= now }
            .sorted { ($0.deadline!, $0.id) < ($1.deadline!, $1.id) }
        for p in expired {
            pending[p.id] = nil
            // A request that timed out before its frame was handed to the I/O layer is withdrawn: the caller
            // was told `.timeout`, so it must not execute later (e.g. an RFCOMM_DISCONNECT sent once a
            // head-of-line stall clears), and the control lane stays bounded by `maxPendingRequests`.
            // (Starting the deadline at hand-out instead would leave the caller waiting without bound
            // during a stall.) A frame already written stays written; its late RESPONSE is ignored.
            if queue.removeQueuedRequest(id: p.id), case .ping = p.kind, heartbeatPingID == p.id {
                pingQueuedOrUnwritten = false
            }
            if heartbeatPingID == p.id { heartbeatPingID = nil }
            if case .command = p.kind { counters.commandTimeouts += 1 }
            applyCommandOutcome(p, .failure(.timeout), now: now)
            deliverOutcome(p, .failure(.timeout))
        }
        guard phase == .ready else { return }
        if let dead = deadLinkTimeout, !queue.writeInFlight, now - lastRxTime >= dead {
            closeLink(.deadLink(silentFor: now - lastRxTime), now: now)
            return
        }
        if let since = connectingSince, now - since >= configuration.connectingGuardTimeout {
            emit(.warning("RFCOMM connect without outcome for \(Int(now - since)) s; treating it as failed"))
            setRfcomm(.idle)
            autoConnect.attemptFailed(now: now)
        }
        if inquiryRunning, let d = inquiryDeadline, now >= d {
            emit(.warning("no INQUIRY_COMPLETE in time; treating the scan as ended"))
            endInquiry(.aborted(.noCompletion))
        }
    }

    private func afterInput(now: Double) {
        expirePendingPairingKey(now: now)
        guard phase == .ready else {
            updateAutoConnectStatus(now: now)
            return
        }
        if heartbeatDue(now: now) {
            if let id = issuePing(payload: Data(), now: now, completion: nil) {
                pingQueuedOrUnwritten = true
                heartbeatPingID = id
            } else {
                // No free request slot: try again one interval later (no busy loop).
                heartbeatNotBefore = now + (pingInterval ?? 1)
            }
        }
        driveInquiryStart(now: now)
        runAutoConnect(now: now)
    }

    private func autoConnectInputs() -> RfcommAutoConnectPolicy.Inputs {
        RfcommAutoConnectPolicy.Inputs(
            linkReady: phase == .ready, bluetoothWorking: state.btState == .working, rfcomm: rfcommState,
            aclPeer: state.aclPeer, bondCount: state.bondCount, bonds: state.bonds,
            requestInFlight: autoConnectRequestID.map { pending[$0] != nil } ?? false,
            inquiryActive: inquiryActive)
    }

    // MARK: - Internals: inquiry

    /// What keeps a scan from starting (§5.11): an RFCOMM session / outgoing connect, or an RFCOMM_CONNECT
    /// whose RESPONSE has not arrived yet (it may still start a connect). nil = nothing.
    private func rfcommBlockingInquiry() -> RfcommSessionState? {
        if rfcommState != .idle { return rfcommState }
        for p in pending.values.sorted(by: { $0.id < $1.id }) {
            if case .command(.rfcommConnect(let address, _)) = p.kind { return .connecting(address) }
        }
        return nil
    }

    /// Advances a pending `startInquiry`: probe support, close RFCOMM if asked to, send INQUIRY_START, retry
    /// after BUSY. Called from `startInquiry` and after every input while READY.
    private func driveInquiryStart(now: Double) {
        guard phase == .ready, var op = inquiryStart else { return }
        switch op.stage {
        case .probing, .starting:
            return   // waiting for a RESPONSE
        case .waitingAfterBusy(let until):
            guard now >= until else { return }
        case .releasingRFCOMM(let id):
            if let deadline = op.releaseDeadline, now >= deadline {
                finishInquiryStart(.failure(.rfcommActive(rfcommBlockingInquiry() ?? rfcommState)))
                return
            }
            if let id, pending[id] != nil { return }
        case .ready:
            break
        }
        if let blocking = rfcommBlockingInquiry() {
            guard op.disconnectingRFCOMM else {
                finishInquiryStart(.failure(.rfcommActive(blocking)))
                return
            }
            if !op.probed, inquirySupported == nil {
                // Learn whether the firmware can scan at all before closing the phone's session for nothing:
                // INQUIRY_CANCEL without a scan is answered NOT_CONNECTED, by old firmware UNSUPPORTED (§2, §5.11).
                op.probed = true
                guard let id = issueCommand(.inquiryCancel, now: now, timeout: nil, completion: nil) else {
                    finishInquiryStart(.failure(.command(.tooManyPending)))
                    return
                }
                op.stage = .probing(id)
                inquiryStart = op
                return
            }
            if let target = op.releaseTarget, Self.sameRFCOMMTarget(target, blocking) {
                // Our RFCOMM_DISCONNECT for it has been answered: wait for RFCOMM_CLOSED / CONNECT_FAILED.
                op.stage = .releasingRFCOMM(nil)
                inquiryStart = op
                return
            }
            // Nothing sent yet, or the phone opened a new session meanwhile (e.g. it reconnected inbound after
            // RFCOMM_CLOSED, before INQUIRY_START was processed, which then got BUSY): close that one too, bounded.
            if op.disconnectsSent > Self.inquiryMaxExtraReleases {
                finishInquiryStart(.failure(.rfcommKeptReopening(reopened: op.disconnectsSent)))
                return
            }
            var sessionID: UInt16 = 0   // 0 = the current session or the outgoing connect in progress (§5.4)
            if op.disconnectsSent == 0 {
                emit(.warning("closing the RFCOMM session / connect (\(blocking)) for a scan, as requested"))
            } else {
                if case .open(let s) = blocking { sessionID = s.sessionID }
                emit(.warning("RFCOMM reopened (\(blocking)) while being closed for a scan; closing it again "
                              + "(\(op.disconnectsSent) of \(Self.inquiryMaxExtraReleases))"))
            }
            if case .connecting = blocking { connectCancelledForScan = true }
            op.releaseDeadline = now + configuration.inquiryRFCOMMReleaseTimeout
            op.releaseTarget = blocking
            op.disconnectsSent += 1
            op.stage = .releasingRFCOMM(issueCommand(.rfcommDisconnect(sessionID: sessionID), now: now, timeout: nil,
                                                     completion: nil))
            inquiryStart = op
            return
        }
        guard let id = issueCommand(.inquiryStart(duration: op.durationUnits, flags: 0), now: now, timeout: nil,
                                    completion: nil) else {
            finishInquiryStart(.failure(.command(.tooManyPending)))
            return
        }
        if op.firstStartSentAt == nil { op.firstStartSentAt = now }
        op.stage = .starting(id)
        inquiryStart = op
    }

    /// The same RFCOMM session (by ID) or both an outgoing connect.
    private static func sameRFCOMMTarget(_ a: RfcommSessionState, _ b: RfcommSessionState) -> Bool {
        switch (a, b) {
        case (.open(let x), .open(let y)): return x.sessionID == y.sessionID
        case (.connecting, .connecting): return true
        default: return false
        }
    }

    /// Ends the pending `startInquiry` (accepted or failed) and delivers its completion.
    private func finishInquiryStart(_ result: Result<Void, BridgeInquiryError>) {
        guard let op = inquiryStart else { return }
        inquiryStart = nil
        if let completion = op.completion { deliver { completion(result) } }
    }

    /// The Bridge accepted INQUIRY_START.
    private func beginInquiry(durationUnits: UInt8, now: Double) {
        inquiryDeadline = now + Double(durationUnits) * BridgeProtocol.inquiryDurationUnit
            + configuration.inquiryCompletionGrace
        guard !inquiryRunning else { return }   // already adopted from an early result
        inquiryRunning = true
        clearInquiryResults()
        emit(.inquiryStarted(durationUnits: durationUnits))
    }

    private func clearInquiryResults() {
        inquiryResults = []
        inquiryResultsNotShown = 0
        inquiryNotShownAddresses = []
    }

    private func endInquiry(_ end: BridgeInquiryEnd) {
        guard inquiryRunning else { return }
        inquiryRunning = false
        inquiryDeadline = nil
        emit(.inquiryEnded(end))
    }

    /// BRIDGE_READY / link loss: a pending start fails, a running scan ends (§5.11: the Bridge cancels the scan
    /// when the Host session ends; a new snapshot starts from scratch).
    private func resetInquiry(_ reason: BridgeInquiryAbortReason, startFailure: BridgeInquiryError) {
        finishInquiryStart(.failure(startFailure))
        endInquiry(.aborted(reason))
    }

    private func handleInquiryResult(_ e: InquiryResultEvent, now: Double) {
        if !inquiryRunning {
            // §3 puts a command's events after its RESPONSE, so this is a scan we do not know about (e.g. our
            // INQUIRY_START timed out locally but the Bridge started it). It still excludes RFCOMM: adopt it.
            emit(.warning("INQUIRY_RESULT without a known scan; treating a scan as running"))
            inquirySupported = true
            inquiryRunning = true
            clearInquiryResults()
            inquiryDeadline = now + Double(BridgeProtocol.inquiryDurationRange.upperBound) * BridgeProtocol.inquiryDurationUnit
                + configuration.inquiryCompletionGrace
        }
        // §6.9: an address appears at most twice per scan; the second report carries the name the first one
        // lacked, and the Host updates the existing entry by address (keeping its position).
        if let index = inquiryResults.firstIndex(where: { $0.address == e.address }) {
            guard !e.name.isEmpty, e.name != inquiryResults[index].name else {
                counters.toleratedEvents += 1   // a repeat with nothing new
                return
            }
            inquiryResults[index] = e   // newer RSSI / CoD too
            emit(.inquiryResult(e))
            return
        }
        guard inquiryResults.count < configuration.inquiryMaxResults else {
            if inquiryNotShownAddresses.count >= Self.notShownTrackingLimit
                || inquiryNotShownAddresses.insert(e.address).inserted {
                inquiryResultsNotShown += 1
            }
            return
        }
        inquiryResults.append(e)
        emit(.inquiryResult(e))
    }

    private func handleInquiryComplete(_ e: InquiryCompleteEvent) {
        guard inquiryRunning else {
            counters.toleratedEvents += 1   // no scan known (duplicate, or already ended locally)
            return
        }
        endInquiry(.completed(e))
    }

    private func applyInquiryStartOutcome(_ p: PendingRequest, durationUnits: UInt8,
                                          _ result: Result<BridgeResponse, BridgeCommandError>, now: Double) {
        var matched = false
        if case .starting(p.id)? = inquiryStart?.stage { matched = true }
        let error: BridgeCommandError
        switch result {
        case .success:
            inquirySupported = true
            beginInquiry(durationUnits: durationUnits, now: now)
            if matched { finishInquiryStart(.success(())) }
            return
        case .failure(let e):
            error = e
        }
        if case .failed(let status, _) = error { inquirySupported = status != .unsupported }
        guard matched, var op = inquiryStart else { return }
        switch error {
        case .failed(status: .unsupported, _):
            finishInquiryStart(.failure(.unsupported))
        case .failed(status: .busy, _):
            let retryAt = now + BridgeProtocol.inquiryBusyRetryDelay
            if op.cancelRequested {
                finishInquiryStart(.failure(.cancelled))
            } else if retryAt - (op.firstStartSentAt ?? now) > configuration.inquiryBusyRetryWindow {
                finishInquiryStart(.failure(.busy))
            } else {
                op.stage = .waitingAfterBusy(until: retryAt)
                inquiryStart = op
            }
        case .failed(status: .btNotReady, _):
            finishInquiryStart(.failure(.bluetoothNotReady))
        case .failed(status: .btError, let detail):
            finishInquiryStart(.failure(.bluetoothError(detail: detail)))
        default:
            finishInquiryStart(.failure(.command(error)))
        }
    }

    private func applyInquiryCancelOutcome(_ p: PendingRequest, _ result: Result<BridgeResponse, BridgeCommandError>) {
        switch result {
        case .success:
            inquirySupported = true
        case .failure(.failed(status: .unsupported, _)):
            inquirySupported = false
        case .failure(.failed(status: .notConnected, _)):
            inquirySupported = true
            // A race with the natural end delivers INQUIRY_COMPLETE(0) before this answer (§5.11), so a scan
            // still running here lost its INQUIRY_COMPLETE.
            if inquiryRunning {
                emit(.warning("INQUIRY_CANCEL answered NOT_CONNECTED without INQUIRY_COMPLETE; scan ended"))
                endInquiry(.aborted(.notRunningOnBridge))
            }
        case .failure(.failed):
            inquirySupported = true
        case .failure:
            break
        }
        guard var op = inquiryStart, case .probing(p.id) = op.stage else { return }
        if inquirySupported == false {
            finishInquiryStart(.failure(.unsupported))
        } else if inquirySupported == nil, case .failure(let error) = result {
            // Timeout / malformed RESPONSE (no valid status): support still unknown, so the phone's session is not
            // closed for what may be nothing.
            finishInquiryStart(.failure(.command(error)))
        } else {
            op.stage = .ready
            inquiryStart = op
        }
    }

    private func updateAutoConnectStatus(now: Double) {
        let before = autoConnect.status
        _ = autoConnect.evaluate(now: now, inputs: autoConnectInputs())
        autoConnectStatusMayHaveChanged(from: before)
    }

    private func autoConnectStatusMayHaveChanged(from before: RfcommAutoConnectStatus) {
        guard autoConnect.status != before else { return }
        emit(.autoConnectStatusChanged(autoConnect.status))
        let status = autoConnect.status
        updateHints { $0.autoConnectStatusChanged(status) }
    }

    /// Applies `change` to the hint tracker and reports a changed `failureHint`.
    private func updateHints(_ change: (inout BridgeFailureHintTracker) -> Void) {
        let before = hints.current
        change(&hints)
        if hints.current != before { emit(.failureHintChanged(hints.current)) }
    }

    private func runAutoConnect(now: Double) {
        let before = autoConnect.status
        let action = autoConnect.evaluate(now: now, inputs: autoConnectInputs())
        switch action {
        case .none:
            break
        case .listBonds:
            autoConnectRequestID = issueCommand(.listBonds, now: now, timeout: nil, completion: nil)
            if autoConnectRequestID == nil { autoConnect.attemptFailed(now: now) }
        case .connect(let target):
            counters.rfcommConnectAttempts += 1
            autoConnectRequestID = issueCommand(
                .rfcommConnect(address: target.address, mode: .sdp(configuration.autoConnect.serviceUUID)),
                now: now, timeout: nil, completion: nil)
            if autoConnectRequestID == nil { autoConnect.attemptFailed(now: now) }
        }
        autoConnectStatusMayHaveChanged(from: before)
    }

    // MARK: - Internals: requests

    private func allocateRequestID() -> UInt16? {
        guard pending.count < configuration.maxPendingRequests else { return nil }
        for _ in 0..<0xFFFF {
            let id = nextRequestID
            nextRequestID = id == 0xFFFF ? 1 : id + 1
            if pending[id] == nil { return id }
        }
        return nil
    }

    private func issueCommand(_ command: BridgeCommand, now: Double, timeout: Double?,
                              completion: ((Result<BridgeResponse, BridgeCommandError>) -> Void)?) -> UInt16? {
        guard phase == .ready else {
            deliver { completion?(.failure(.notReady)) }
            return nil
        }
        guard let id = allocateRequestID() else {
            deliver { completion?(.failure(.tooManyPending)) }
            return nil
        }
        if case .rfcommConnect = command { updateHints { $0.attemptStarted() } }
        pending[id] = PendingRequest(id: id, kind: .command(command), issuedAt: now,
                                     deadline: now + (timeout ?? configuration.commandTimeout),
                                     rfcommSequenceAtIssue: rfcommEventSequence, completion: completion,
                                     pingCompletion: nil)
        queue.enqueueControl(BridgeFrame(type: command.type, id: id, payload: Data(command.encodeBody())))
        counters.commandsSent += 1
        return id
    }

    private func issuePing(payload: Data, now: Double, completion: ((Result<Data, BridgeCommandError>) -> Void)?) -> UInt16? {
        guard phase == .ready else {
            deliver { completion?(.failure(.notReady)) }
            return nil
        }
        guard let id = allocateRequestID() else {
            deliver { completion?(.failure(.tooManyPending)) }
            return nil
        }
        // Liveness is the dead-link timer's job; the deadline only keeps unanswered PINGs from piling up in
        // `pending` (at most idle / (idle/3) + 1 heartbeat PINGs) and gives an explicit ping() a `.timeout`.
        let deadline = now + max(configuration.commandTimeout, effectiveIdleTimeout ?? 0)
        pending[id] = PendingRequest(id: id, kind: .ping, issuedAt: now, deadline: deadline,
                                     rfcommSequenceAtIssue: rfcommEventSequence, completion: nil,
                                     pingCompletion: completion)
        queue.enqueueControl(BridgeFrame(type: .ping, id: id, payload: payload))
        counters.pingsSent += 1
        return id
    }

    private func deliverOutcome(_ p: PendingRequest, _ result: Result<BridgeResponse, BridgeCommandError>) {
        switch p.kind {
        case .command:
            if let completion = p.completion { deliver { completion(result) } }
        case .ping:
            if let completion = p.pingCompletion {
                let mapped: Result<Data, BridgeCommandError> = result.map { Data($0.body) }
                deliver { completion(mapped) }
            }
        }
    }

    /// Engine-internal effects of a command's outcome (synchronous, before user completions).
    private func applyCommandOutcome(_ p: PendingRequest, _ result: Result<BridgeResponse, BridgeCommandError>,
                                     now: Double) {
        let isAuto = p.id == autoConnectRequestID
        if isAuto { autoConnectRequestID = nil }
        guard case .command(let command) = p.kind else { return }
        let response: BridgeResponse? = (try? result.get()).flatMap { $0.isOK ? $0 : nil }
        switch command {
        case .rfcommConnect(let address, _):
            if response != nil {
                // RESPONSE(OK) = "started". §3: the events a command causes always follow its RESPONSE, so
                // normally the outcome comes next. Older bridges / mocks could reorder; tolerated: only enter
                // CONNECTING if no outcome event overtook the RESPONSE.
                if case .idle = rfcommState, rfcommEventSequence == p.rfcommSequenceAtIssue {
                    setRfcomm(.connecting(address))
                    connectingSince = now
                }
            } else if phase == .ready {
                // A refused connect never started: no RFCOMM_CONNECT_FAILED(CANCELLED) will follow for it.
                if case .idle = rfcommState { connectCancelledForScan = false }
                if case .failure(.failed(status: .busy, _)) = result {
                    // §5.3 / §9.4: BUSY is transient (e.g. the previous session's teardown); retry in 1 s.
                    autoConnect.attemptBusy(now: now)
                } else {
                    if case .failure(let e) = result {
                        emit(.warning("RFCOMM_CONNECT \(address) refused: \(e)"))
                    }
                    autoConnect.attemptFailed(now: now)
                }
            }
        case .listBonds:
            if let response, let bonds = try? BondEntry.decodeList(response.body) {
                state.bonds = bonds
                state.bondCount = bonds.count
                emit(.bondsUpdated(bonds))
            } else if phase == .ready {
                if isAuto { autoConnect.attemptFailed(now: now) }
                emit(.warning("LIST_BONDS failed"))
            }
        case .getStatus:
            if let response, let status = try? BridgeStatusBody(body: response.body, type: .response) {
                state.lastStatus = status
                state.lastStatusTime = now
                emit(.statusUpdated(status))
            }
        case .deleteBond, .clearBonds:
            if response != nil {
                state.bonds = nil
                state.bondCount = nil
                if case .clearBonds = command { state.bonds = []; state.bondCount = 0 }
            }
        case .pairingReply(let address, _):
            if response != nil, state.pendingPairingConfirm?.address == address { state.pendingPairingConfirm = nil }
        case .inquiryStart(let duration, _):
            applyInquiryStartOutcome(p, durationUnits: duration, result, now: now)
        case .inquiryCancel:
            applyInquiryCancelOutcome(p, result)
        case .rfcommDisconnect, .btDisconnect, .setPairingMode, .setConnectable:
            break
        }
    }

    // MARK: - Internals: frames

    private func handleFrame(_ frame: BridgeFrame, now: Double) {
        lastRxTime = now
        counters.framesReceived += 1
        if phase.isHandshaking {
            handleHandshakeFrame(frame, now: now)
        } else if phase == .ready {
            handleReadyFrame(frame, now: now)
        }
    }

    private func handleHandshakeFrame(_ frame: BridgeFrame, now: Double) {
        if frame.type == .error {
            closeLink(.bridgeError(BridgeErrorMessage.lenient(body: [UInt8](frame.payload))), now: now)
            return
        }
        let expected: BridgeMessageType
        switch phase {
        case .awaitingHelloAck: expected = .helloAck
        case .awaitingPairResponse: expected = .pairResponse
        case .awaitingAuthOk: expected = .authOk
        default: expected = .bridgeReady
        }
        guard frame.type == expected else {
            if !frame.type.isKnown {
                counters.unknownFrames += 1   // §2: ignore unknown types, also during the handshake
                return
            }
            closeLink(.protocolViolation("unexpected \(frame.type.name) while \(phase)"), now: now,
                      finalError: BridgeErrorMessage(code: .unexpectedMessage, message: "unexpected message"))
            return
        }
        let body = [UInt8](frame.payload)
        switch expected {
        case .helloAck:
            let ack: HelloAckMessage
            do { ack = try HelloAckMessage(body: body) } catch {
                closeLink(.protocolViolation("malformed HELLO_ACK: \(error)"), now: now,
                          finalError: BridgeErrorMessage(code: .unexpectedMessage, message: "malformed HELLO_ACK"))
                return
            }
            handleHelloAck(ack, now: now)
        case .pairResponse:
            handlePairResponse(body, now: now)
        case .authOk:
            let ok: AuthMACBody
            do { ok = try AuthMACBody(body: body, type: .authOk) } catch {
                closeLink(.protocolViolation("malformed AUTH_OK: \(error)"), now: now,
                          finalError: BridgeErrorMessage(code: .unexpectedMessage, message: "malformed AUTH_OK"))
                return
            }
            // A pairing connection authenticates with the PSK it just derived (§4.5), otherwise the configured one (a
            // HELLO_ACK without AUTH_REQUIRED never gets this far).
            guard let ack = helloAck, let authPSK = pairingCandidatePSK ?? configuration.psk,
                  BridgeAuth.verifyBridge(mac: ok.mac, psk: BridgeAuth.pskBytes(authPSK), clientNonce: clientNonce,
                                          serverNonce: ack.serverNonce) else {
                closeLink(.bridgeAuthenticationFailed, now: now,
                          finalError: BridgeErrorMessage(code: .authFailed, message: "bridge mac mismatch"))
                return
            }
            // §4.6: AUTH_OK itself is in clear; the Bridge's next frame (BRIDGE_READY) is the first encrypted one.
            rxOpening = true
            setPhase(.awaitingBridgeReady)
            if pairingCandidatePSK == nil {
                // A normal connection authenticated with the configured PSK: the Bridge did not commit an interrupted
                // pairing's key (or it was replaced since), so that key must never be tried later.
                discardPendingPairingKey()
            }
            if let paired = pairingCandidatePSK {
                // §4.5: the Host keeps the new PSK only now, after mac_bridge verified. The Bridge saved it when our
                // AUTH verified, so it stays valid even if BRIDGE_READY does not arrive.
                pairingCandidatePSK = nil
                pairingAgreement = nil
                configuration.psk = paired
                if pairingStage != nil { pairingStage = .paired }   // nil: a pending key was promoted
                emit(.paired(BridgePairedKey(psk: paired)))
            }
        default:
            // §2: a too-short event is ignored, even BRIDGE_READY; the handshake timeout then applies.
            guard let snapshot = try? BridgeStatusBody(body: body, type: .bridgeReady) else {
                counters.ignoredFrames += 1
                emit(.warning("ignored malformed BRIDGE_READY (\(body.count) bytes)"))
                return
            }
            handshakeDeadline = nil
            counters.readyCount += 1
            lastTxTime = now
            setPhase(.ready)
            applySnapshot(snapshot, now: now)
            emit(.ready(snapshot))
        }
    }

    private func handleHelloAck(_ ack: HelloAckMessage, now: Double) {
        let range = configuration.minVersion...max(configuration.minVersion, configuration.maxVersion)
        guard range.contains(ack.version) else {
            closeLink(.versionMismatch(bridgeVersion: ack.version), now: now,
                      finalError: BridgeErrorMessage(code: .unsupportedVersion,
                                                     detail: UInt16(range.lowerBound) << 8 | UInt16(range.upperBound),
                                                     message: "unsupported version"))
            return
        }
        // §4.6: ENCRYPTED only answers a request; otherwise it is a protocol error (only a test override of HELLO.flags
        // gets here; we have sent nothing but HELLO, so the ERROR is in clear).
        if ack.encrypted, helloFlagsSent & HelloMessage.flagEncryption == 0 {
            closeLink(.protocolViolation("HELLO_ACK has ENCRYPTED without the HELLO request"), now: now,
                      finalError: BridgeErrorMessage(code: .unexpectedMessage, message: "ENCRYPTED without the HELLO request"))
            return
        }
        // Encryption is mandatory: a bridge built without authentication (it has no PSK, so it cannot encrypt either)
        // and a bridge that does not select encryption are refused before AUTH / PAIR_REQUEST, with nothing sent but
        // HELLO and never retried. AUTH_REQUIRED = 0 is refused whatever the ENCRYPTED bit says (§4.6 forbids ENCRYPTED
        // without authentication; such a bridge cannot be used either way). The ENCRYPTED check also covers a path that
        // stripped our request bit (§4.6: the only downgrade protection, as the MACs do not cover the flags).
        guard ack.authRequired else { return closeLink(.bridgeUnsupported(.authenticationDisabled), now: now) }
        guard ack.encrypted else { return closeLink(.bridgeUnsupported(.noEncryption), now: now) }
        if let agreement = pairingAgreement {
            startPairing(ack, agreement, now: now)
            return
        }
        // `pairingCandidatePSK` is only set on a `usingPendingPairingKey` connection.
        guard let psk = pairingCandidatePSK ?? configuration.psk else {
            closeLink(.pskRequired, now: now)
            return
        }
        let mac = BridgeAuth.macHost(psk: BridgeAuth.pskBytes(psk), clientNonce: clientNonce, serverNonce: ack.serverNonce)
        acceptHelloAck(ack)
        startEncryption(psk: psk, ack: ack)
        queue.enqueueControl(BridgeFrame(type: .auth, payload: Data(AuthMACBody(mac: mac).encodeBody())))
        setPhase(.awaitingAuthOk)
        emit(.helloAccepted(ack))
    }

    /// §4.6: derives both session keys from `psk` (the one AUTH uses), both nonces and both flags bytes as on the wire,
    /// right before AUTH is queued. Sealing starts after the AUTH frame, opening after AUTH_OK.
    private func startEncryption(psk: String, ack: HelloAckMessage) {
        var pskBytes = BridgeAuth.pskBytes(psk)
        var keys = BridgeSessionEncryption.deriveKeys(psk: pskBytes, clientNonce: clientNonce, serverNonce: ack.serverNonce,
                                                      helloFlags: helloFlagsSent, helloAckFlags: ack.flags)
        txCipher = BridgeFrameCipher(key: keys.hostToBridge, aead: aead)
        rxCipher = BridgeFrameCipher(key: keys.bridgeToHost, aead: aead)
        keys.wipe()   // best effort: the ciphers got their own copies and arrays are copy-on-write, so this zeroes only this copy
        for i in pskBytes.indices { pskBytes[i] = 0 }
        txSealing = false
        rxOpening = false
    }

    /// Takes over the Bridge's parameters from an accepted HELLO_ACK. The DATA limit is its max_payload (the wire limit,
    /// ≤ 4096) less the 16-byte tag: 4080 (§4.6).
    private func acceptHelloAck(_ ack: HelloAckMessage) {
        helloAck = ack
        maxPayload = max(1, min(Int(ack.maxPayload), BridgeProtocol.maxPayload) - BridgeSessionEncryption.tagLength)
        if ack.idleTimeoutSeconds > 0 {
            effectiveIdleTimeout = Double(ack.idleTimeoutSeconds)
        } else {
            effectiveIdleTimeout = configuration.heartbeatFallbackIdleTimeout.flatMap { $0 > 0 ? $0 : nil }
        }
    }

    // MARK: - Internals: pairing (§4.5)

    private func expirePendingPairingKey(now: Double) {
        if let expiry = pendingPairingPSKExpiresAt, now >= expiry { discardPendingPairingKey() }
    }

    /// A close after AUTH that leaves open whether the Bridge stored the new PSK: no answer from it at all.
    private static func mayHaveLostAuthOk(_ reason: BridgeLinkCloseReason) -> Bool {
        switch reason {
        case .transportLost, .handshakeTimeout, .deadLink, .localRequest: return true
        default: return false
        }
    }

    /// HELLO_ACK of a pairing connection (authentication and encryption already checked by `handleHelloAck`):
    /// PAIR_REQUEST only when both pairing flags are set; otherwise close without sending anything (the configured PSK
    /// is not used on a pairing connection).
    private func startPairing(_ ack: HelloAckMessage, _ agreement: BridgeKeyAgreement, now: Double) {
        guard ack.pairingSupported else { return closeLink(.pairingFailed(.notSupported), now: now) }
        guard ack.pairingOpen else { return closeLink(.pairingFailed(.windowClosed), now: now) }
        let publicKey: [UInt8]
        do {
            publicKey = try agreement.makeEphemeralPublicKey()
        } catch {
            return closeLink(.pairingFailed(.keyGenerationFailed("\(error)")), now: now)
        }
        guard publicKey.count == BridgePairing.publicKeyLength else {
            return closeLink(.pairingFailed(.keyGenerationFailed("public key of \(publicKey.count) bytes")), now: now)
        }
        pairingHostPublicKey = publicKey
        acceptHelloAck(ack)
        queue.enqueueControl(BridgeMessage.pairRequest(PairPublicKeyBody(publicKey: publicKey)).frame())
        pairingStage = .exchangingKeys
        setPhase(.awaitingPairResponse)
        emit(.helloAccepted(ack))
    }

    /// PAIR_RESPONSE: shared secret → new PSK → AUTH with it (same nonces). Nothing is kept unless AUTH_OK verifies.
    private func handlePairResponse(_ body: [UInt8], now: Double) {
        let response: PairPublicKeyBody
        do { response = try PairPublicKeyBody(body: body, type: .pairResponse) } catch {
            return closeLink(.pairingFailed(.malformedResponse), now: now,
                             finalError: BridgeErrorMessage(code: .unexpectedMessage, message: "malformed PAIR_RESPONSE"))
        }
        guard let agreement = pairingAgreement, let ack = helloAck else {
            return closeLink(.protocolViolation("PAIR_RESPONSE without a pairing in progress"), now: now,
                             finalError: BridgeErrorMessage(code: .unexpectedMessage, message: "unexpected message"))
        }
        var shared = (try? agreement.sharedSecret(with: response.publicKey)) ?? []
        agreement.discardPrivateKey()
        pairingAgreement = nil
        guard shared.count == X25519.keyLength, !BridgePairing.isAllZero(shared) else {
            Field.wipe(&shared)
            return closeLink(.pairingFailed(.invalidBridgeKey), now: now,
                             finalError: BridgeErrorMessage(code: .unexpectedMessage, message: "all-zero shared secret"))
        }
        let psk = BridgePairing.derivePSK(sharedSecret: shared, clientNonce: clientNonce, serverNonce: ack.serverNonce,
                                          hostPublicKey: pairingHostPublicKey, bridgePublicKey: response.publicKey)
        Field.wipe(&shared)
        pairingCandidatePSK = psk
        let mac = BridgeAuth.macHost(psk: BridgeAuth.pskBytes(psk), clientNonce: clientNonce, serverNonce: ack.serverNonce)
        // §4.6: in a pairing connection the session keys come from the PSK this pairing derived.
        startEncryption(psk: psk, ack: ack)
        queue.enqueueControl(BridgeFrame(type: .auth, payload: Data(AuthMACBody(mac: mac).encodeBody())))
        pairingStage = .verifying
        setPhase(.awaitingAuthOk)
    }

    /// A pairing connection that ends before the new PSK verified ends as `.pairingFailed` (never retried
    /// automatically), with the Bridge's answer mapped per §4.5. `.localRequest` (cancel), `.versionMismatch` and
    /// `.bridgeUnsupported` (the same refusal as on any connection) stay.
    private func pairingCloseReason(_ reason: BridgeLinkCloseReason) -> BridgeLinkCloseReason {
        switch reason {
        case .pairingFailed, .localRequest, .versionMismatch, .bridgeUnsupported:
            return reason
        case .bridgeError(let e) where e.code == .pairingNotAllowed:
            return .pairingFailed(.notAllowed)
        case .bridgeError(let e) where e.code == .unexpectedMessage && phase == .awaitingPairResponse:
            return .pairingFailed(.notSupported)   // §4.5: firmware without pairing rejects PAIR_REQUEST like this
        case .bridgeError(let e) where e.code == .authFailed:
            return .pairingFailed(.notCompleted)
        case .bridgeError(let e):
            return .pairingFailed(.interrupted("the bridge sent ERROR \(e.code.name)"))
        case .bridgeAuthenticationFailed:
            return .pairingFailed(.notCompleted)
        case .transportLost(let why):
            return .pairingFailed(.interrupted("connection lost" + (why.map { ": \($0)" } ?? "")))
        case .handshakeTimeout, .deadLink, .protocolViolation, .pskRequired, .decryptFailed:
            return .pairingFailed(.interrupted(reason.description))
        }
    }

    private func handleReadyFrame(_ frame: BridgeFrame, now: Double) {
        switch frame.type {
        case .data:
            handleData(frame)
        case .response:
            handleResponse(frame, now: now)
        case .pong:
            guard let p = pending[frame.id], case .ping = p.kind else {
                counters.unmatchedResponses += 1
                return
            }
            pending[frame.id] = nil
            if heartbeatPingID == frame.id { heartbeatPingID = nil }
            counters.pongsReceived += 1
            counters.lastPingRoundTrip = now - p.issuedAt
            deliverOutcome(p, .success(BridgeResponse(status: .ok, body: [UInt8](frame.payload))))
        case .error:
            closeLink(.bridgeError(BridgeErrorMessage.lenient(body: [UInt8](frame.payload))), now: now)
        case let t where t.isEvent:
            do {
                handleEvent(try BridgeEvent(type: t, body: [UInt8](frame.payload)), now: now)
            } catch {
                counters.ignoredFrames += 1   // §2: too-short events are ignored
                emit(.warning("ignored malformed \(t.name): \(error)"))
            }
        case let t where t.isKnown:
            // HELLO_ACK / AUTH_OK after READY, or H→B-only types: not meaningful here; tolerate.
            counters.ignoredFrames += 1
            emit(.warning("ignored unexpected \(t.name) after READY"))
        default:
            counters.unknownFrames += 1   // §2: skip unknown types
        }
    }

    private func handleResponse(_ frame: BridgeFrame, now: Double) {
        guard let p = pending[frame.id], case .command = p.kind else {
            counters.unmatchedResponses += 1   // late (after a timeout) or unsolicited
            return
        }
        pending[frame.id] = nil
        let result: Result<BridgeResponse, BridgeCommandError>
        do {
            let response = try BridgeResponse(body: [UInt8](frame.payload))
            result = response.isOK ? .success(response) : .failure(.failed(status: response.status, detail: response.detail))
        } catch {
            result = .failure(.malformedResponse(String(describing: error)))
        }
        applyCommandOutcome(p, result, now: now)
        deliverOutcome(p, result)
    }

    private func handleData(_ frame: BridgeFrame) {
        let n = frame.payload.count
        guard n > 0 else { return }   // §8.1: length 0 DATA is ignored
        guard let session = rfcommState.session, session.sessionID == frame.id else {
            counters.droppedDataFrames += 1   // §8.2: not the current session
            counters.droppedDataBytes += n
            return
        }
        counters.dataBytesReceived += n
        emit(.data(sessionID: frame.id, frame.payload))
    }

    // MARK: - Internals: events (§6)

    private func handleEvent(_ event: BridgeEvent, now: Double) {
        switch event {
        case .bridgeReady(let snapshot):
            // A second BRIDGE_READY on the same connection: resynchronise from it.
            emit(.warning("BRIDGE_READY while READY: rebuilding state from the snapshot"))
            applySnapshot(snapshot, now: now)
            emit(.ready(snapshot))
        case .btState(let e):
            state.btState = e.btState
            let mask = BridgeStatusFlags.btStateMask.rawValue
            state.flags = BridgeStatusFlags(rawValue: (state.flags.rawValue & ~mask) | (e.flags.rawValue & mask))
            // local_addr is zero until the controller is WORKING: zero = unknown, never an address.
            state.localAddress = e.localAddress.nonZero ?? (e.btState == .working ? state.localAddress : nil)
            state.pairingRemainingSeconds = e.pairingRemainingSeconds
            Self.closePairingModeUnlessWorking(&state)
            emit(.btStateChanged(e))
        case .aclConnected(let e):
            if state.aclPeer == e.address { counters.toleratedEvents += 1 }
            state.aclPeer = e.address.nonZero
            state.aclDirection = e.direction
            state.flags.insert(.aclConnected)
            emit(.aclConnected(e))
        case .aclDisconnected(let e):
            if state.aclPeer == nil || state.aclPeer == e.address {
                state.aclPeer = nil
                state.aclDirection = nil
                state.flags.remove(.aclConnected)
            } else {
                counters.toleratedEvents += 1   // not the peer we know about
            }
            if state.pendingPairingConfirm?.address == e.address { state.pendingPairingConfirm = nil }
            emit(.aclDisconnected(e))
        case .pairingConfirmRequest(let e):
            state.pendingPairingConfirm = e
            emit(.pairingConfirmRequest(e))
            if configuration.autoAcceptPairingRequests {
                _ = issueCommand(.pairingReply(address: e.address, accept: true), now: now, timeout: nil) { [weak self] r in
                    if case .failure(let err) = r { self?.onEvent?(.warning("auto-accept PAIRING_REPLY failed: \(err)")) }
                }
            }
        case .pairingComplete(let e):
            if state.pendingPairingConfirm?.address == e.address { state.pendingPairingConfirm = nil }
            state.lastPairingResult = e
            if e.bonded {
                // The bond list changed; re-read it when needed.
                state.bonds = nil
                state.bondCount = nil
            }
            emit(.pairingComplete(e))
            // Only an outgoing connect in progress to this address can explain a failed pairing; a late
            // PAIRING_COMPLETE or one from another device must not replace the hint or latch.
            if case .connecting(let a) = rfcommState, a == nil || a == e.address {
                updateHints { $0.pairingCompleted(e) }
            }
        case .rfcommOpened(let e):
            handleRfcommOpened(e, now: now)
        case .rfcommClosed(let e):
            handleRfcommClosed(e, now: now)
        case .inquiryResult(let e):
            handleInquiryResult(e, now: now)
        case .inquiryComplete(let e):
            handleInquiryComplete(e)
        case .rfcommConnectFailed(let e):
            rfcommEventSequence &+= 1
            emit(.rfcommConnectFailed(e))
            let cancelledForScan = connectCancelledForScan && e.error == .cancelled
            connectCancelledForScan = false
            switch rfcommState {
            case .open:
                counters.toleratedEvents += 1   // a stale failure; the open session is unaffected
            case .connecting, .idle:
                setRfcomm(.idle)
                var hint: BridgeFailureHint?
                updateHints { hint = $0.connectFailed(e) }
                if cancelledForScan {
                    // Our own RFCOMM_DISCONNECT(0) for a requested scan cancelled it (even if that scan start has
                    // been cancelled / failed since): not a failed attempt.
                } else if hint?.needsUserAction == true {
                    // Pairing rejected / key mismatch: retrying before the user acts cannot succeed.
                    autoConnect.attemptNeedsUserAction(now: now)
                } else {
                    autoConnect.attemptFailed(now: now)
                }
            }
        }
    }

    /// §5.6: pairing mode closes automatically when the controller leaves WORKING, and "discoverable" is
    /// "pairing mode on and WORKING". Applied locally too, so no stale pairing state survives a controller
    /// restart even if an event carried it.
    private static func closePairingModeUnlessWorking(_ model: inout BridgeStateModel) {
        guard model.btState != .working else { return }
        model.flags.remove([.pairingMode, .discoverable])
        model.pairingRemainingSeconds = 0
    }

    private func handleRfcommOpened(_ e: RfcommOpenedEvent, now: Double) {
        rfcommEventSequence &+= 1
        connectCancelledForScan = false   // the connect (if any) ended in a session, not in CANCELLED
        guard e.sessionID != 0 else {
            counters.ignoredFrames += 1
            emit(.warning("ignored RFCOMM_OPENED with session ID 0"))
            return
        }
        if let current = rfcommState.session {
            if current.sessionID == e.sessionID {
                counters.toleratedEvents += 1   // duplicate: idempotent
                return
            }
            emit(.warning("RFCOMM_OPENED \(e.sessionID) while session \(current.sessionID) is open"))
            endSession(current, reason: .superseded(byNewSessionID: e.sessionID))
        }
        let session = RfcommSession(sessionID: e.sessionID, remoteAddress: e.address, localAddress: state.localAddress,
                                    channel: e.channel, direction: e.direction, mtu: e.mtu)
        openSession(session, now: now)
    }

    private func handleRfcommClosed(_ e: RfcommClosedEvent, now: Double) {
        rfcommEventSequence &+= 1
        guard let current = rfcommState.session, current.sessionID == e.sessionID else {
            counters.toleratedEvents += 1   // CLOSED for a session that is not current (stale / duplicate)
            return
        }
        endSession(current, reason: .bridge(e.reason, hciReason: e.hciReason))
        autoConnect.sessionClosed(now: now, byLocalRequest: e.reason == .hostRequest)
    }

    private func openSession(_ session: RfcommSession, now: Double) {
        counters.discardedOutboundDataBytes += queue.discardData(keepingSession: session.sessionID)
        counters.rfcommSessionsOpened += 1
        autoConnect.sessionOpened(now: now)
        setRfcomm(.open(session))
        emit(.sessionOpened(session))
        updateHints { $0.sessionOpened() }
    }

    private func endSession(_ session: RfcommSession, reason: RfcommSessionEndReason) {
        counters.discardedOutboundDataBytes += queue.discardData(keepingSession: nil)
        setRfcomm(.idle)
        emit(.sessionClosed(session, reason))
    }

    /// §6.1 / §8.2 / §9.4: BRIDGE_READY is an atomic snapshot; rebuild local state from it.
    private func applySnapshot(_ s: BridgeStatusBody, now: Double) {
        var model = BridgeStateModel()
        model.btState = s.btState
        model.flags = s.flags
        model.localAddress = s.localAddress.nonZero
        model.aclPeer = s.aclPeer.nonZero
        model.bondCount = Int(s.bondCount)
        model.serverChannel = s.serverChannel
        model.pairingRemainingSeconds = s.pairingRemainingSeconds
        model.name = s.name
        model.lastStatus = s
        model.lastStatusTime = now
        model.lastPairingResult = state.lastPairingResult
        Self.closePairingModeUnlessWorking(&model)
        state = model

        let current = rfcommState.session
        if let current, current.sessionID != s.sessionID {
            endSession(current, reason: .resynchronized)
        }
        if s.sessionID != 0 {
            if current?.sessionID != s.sessionID {
                // §9.4 says a new Host session never inherits an RFCOMM session; adopt it anyway if present.
                openSession(RfcommSession(sessionID: s.sessionID, remoteAddress: s.rfcommPeer,
                                          localAddress: model.localAddress, channel: s.rfcommChannel,
                                          direction: s.rfcommDirection, mtu: s.rfcommMTU, fromSnapshot: true),
                            now: now)
            }
        } else if s.flags.contains(.connecting) {
            setRfcomm(.connecting(nil))
            connectingSince = now
        } else {
            setRfcomm(.idle)
        }
        autoConnectRequestID = nil
        connectCancelledForScan = false
        autoConnect.reset(now: now)
        updateHints { $0.bridgeReady() }
        resetInquiry(.resynchronized, startFailure: .resynchronized)
    }

    // MARK: - Internals: closing

    /// `announce: false` only for a link replaced by `transportConnected` (no `.linkClosed` event).
    private func closeLink(_ closeReason: BridgeLinkCloseReason, now: Double, finalError: BridgeErrorMessage? = nil,
                           announce: Bool = true) {
        guard phase != .disconnected else { return }
        var reason = closeReason
        if let stage = pairingStage {
            if stage != .paired { reason = pairingCloseReason(closeReason) }
            // AUTH with the new PSK went out but nothing came back (connection lost, timed out or closed by us): the
            // Bridge may have stored it (§4.5, lost AUTH_OK). Keep it in memory for one later try
            // (`hasPendingPairingKey`). Not after an ERROR or anything else the Bridge sent: it answered, so it did not
            // send AUTH_OK and committed nothing.
            if stage == .verifying, Self.mayHaveLostAuthOk(closeReason), let candidate = pairingCandidatePSK {
                pendingPairingPSK = candidate
                pendingPairingPSKExpiresAt = now + Self.pendingPairingKeyLifetime
            }
            pairingAgreement?.discardPrivateKey()
            pairingAgreement = nil
            pairingHostPublicKey = []
            pairingStage = nil
        }
        pairingCandidatePSK = nil   // also the pending key of a `usingPendingPairingKey` connection: one try only
        lastCloseReason = reason
        closeRequested = true
        queue.clearQueued()
        if let finalError {
            queue.enqueueControl(BridgeFrame(type: .error, payload: Data(finalError.encodeBody())))
            counters.errorFramesSent += 1
        }
        handshakeDeadline = nil
        pingQueuedOrUnwritten = false
        heartbeatPingID = nil
        connectingSince = nil
        autoConnectRequestID = nil
        connectCancelledForScan = false
        state.pendingPairingConfirm = nil
        setPhase(.disconnected)
        switch rfcommState {
        case .open(let s): endSession(s, reason: .linkClosed(reason))
        case .connecting: setRfcomm(.idle)
        case .idle: break
        }
        resetInquiry(.linkClosed, startFailure: .command(.linkClosed))
        let failed = pending.values.sorted { $0.id < $1.id }
        pending.removeAll()
        for p in failed { deliverOutcome(p, .failure(.linkClosed)) }
        if announce { emit(.linkClosed(reason)) }
    }
}
