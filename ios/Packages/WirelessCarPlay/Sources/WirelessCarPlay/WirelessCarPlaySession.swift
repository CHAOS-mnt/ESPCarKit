// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from PlayPort protocol/src/main/java/com/shilapi/xcertplay/transport/Iap2WirelessControlClient.kt,
// Iap2IdentificationClient.kt and mfi/Iap2MfiAuthenticationClient.kt (message handling, resend limits, stages),
// made event-driven and order-tolerant like TDS App/SameDeviceProbe.swift `handle(_:)`.
import Foundation
import TDSCarKitCore

/// Event-driven wireless CarPlay bootstrap over an `AccessoryTransport`.
///
/// Per transport session: fresh iAP2 link → identification (0x1D00–0x1D03) and authentication (0xAA00–0xAA05)
/// in either order → subscriptions → 0x5702/0x5703, 0x4300/0x4301, 0x4E0D, 0x4E0E. A closed session or a dead
/// link is reported and the session returns to waiting; nothing outside this object is torn down.
///
/// All calls must be made on `transport.callbackQueue`; the scheduler must call back on that queue too.
public final class WirelessCarPlaySession {
    public let transport: AccessoryTransport
    /// Fixed for the session's lifetime except the receiver endpoint (`updateReceiverEndpoint`, Fit to Window's fast
    /// path: the receiver listens again, normally on the same port).
    public private(set) var configuration: WirelessCarPlayConfiguration
    public let authenticator: AccessoryAuthenticator
    public let scheduler: SessionScheduler

    public private(set) var status = WirelessCarPlayStatus()
    /// Bounded, timestamped log. Never contains the passphrase, certificate, challenge or signature bytes.
    public private(set) var log: [WirelessCarPlayLogEntry] = []
    /// Bounded link trace (packet summaries only).
    public private(set) var trace: [WirelessCarPlayTraceEntry] = []

    public var onStatusChange: ((WirelessCarPlayStatus) -> Void)?
    public var onLogEntry: ((WirelessCarPlayLogEntry) -> Void)?
    public var onEvent: ((WirelessCarPlaySessionEvent) -> Void)?
    /// Every transport event, forwarded after the session has handled it. `AccessoryTransport.onEvent` has a
    /// single subscriber (this session, while running), so other observers attach here.
    public var onTransportEvent: ((AccessoryTransportEvent) -> Void)?
    /// While true, 0x4300 CarPlayAvailability is logged and counted but not answered with 0x4301: the app sets
    /// it while an AirPlay session is active, so that a new transport session can still identify and
    /// authenticate (healthy link, updates flow) without inviting the phone a second time.
    /// A 0x4300 held this way is remembered on the link; `answerHeldStartSession()` answers it after the hold.
    /// While held, the StartSession timeout does not run; releasing the hold restarts its window.
    public var holdsStartSession = false {
        didSet {
            guard holdsStartSession != oldValue, !holdsStartSession, running else { return }
            perform {
                if let context { context.startSessionWindowStartedAt = now }
            }
        }
    }

    private final class LinkContext {
        let peer: AccessoryTransportPeer
        let channel: IAP2ControlChannel
        let startedAt: Int64
        var normalAt: Int64?
        var identification: IdentificationState = .waiting
        var authentication: AuthenticationState = .waiting
        var ready = false
        var progress: BootstrapStage = .ready
        var furthest: BootstrapStage = .linking
        var deferred: [IAP2ControlFrame] = []
        var transportNotificationSeen = false
        var preTransportWiFiSends = 0
        var postTransportWiFiSends = 0
        var startSessionsSent = 0
        /// A 0x4300 was held (`holdsStartSession`) and no 0x4301 has been sent on this link since.
        var startSessionRequestHeld = false
        /// Start of the StartSession timeout window (link start, or the release of the hold).
        var startSessionWindowStartedAt: Int64
        var wirelessCarPlayAvailableSeen = false
        var firedTimeouts: [WirelessCarPlayTimeout] = []
        var linkFailure: IAP2LinkDeathReason?
        /// Rate limit for unhandled-message / other-session-data log lines on this link.
        var logLimiter = LogRateLimiter()
        var loggedMessageIDs: Set<UInt16> = []
        var loggedOtherSessions: Set<UInt8> = []

        init(peer: AccessoryTransportPeer, channel: IAP2ControlChannel, startedAt: Int64) {
            self.peer = peer; self.channel = channel; self.startedAt = startedAt
            self.startSessionWindowStartedAt = startedAt
        }
    }

    /// Bound on control messages held back by `EarlyControlMessagePolicy.deferUntilReady`.
    private static let maximumDeferredMessages = 16
    private static let maximumRecordedMessageOrder = 64
    /// Identification, authentication and bootstrap messages: their log lines are never rate-limited.
    static let bootstrapMessageIDs: Set<UInt16> = [
        0x1d00, 0x1d01, 0x1d02, 0x1d03, 0xaa00, 0xaa01, 0xaa02, 0xaa03, 0xaa04, 0xaa05,
        0x5702, 0x5703, 0x4300, 0x4301, 0x4e0d, 0x4e0e,
    ]

    private var context: LinkContext?
    private var running = false
    private var processing = false
    private var pendingTransportEvents: [AccessoryTransportEvent] = []
    /// Transport session whose failed link asked for `transport.resetSession()`; only honoured while that
    /// session's link is still the current one.
    private var resetRequestedForSession: UInt16?
    private var wakeup: SessionScheduledWork?
    private var wakeupDeadline: Int64?
    private var finishedLinkStatistics = IAP2LinkStatistics()
    private var lastPublished: WirelessCarPlayStatus?

    /// - Parameter scheduler: defaults to a `DispatchSessionScheduler` on `transport.callbackQueue`.
    public init(transport: AccessoryTransport, configuration: WirelessCarPlayConfiguration,
                authenticator: AccessoryAuthenticator, scheduler: SessionScheduler? = nil) {
        self.transport = transport
        self.configuration = configuration
        self.authenticator = authenticator
        self.scheduler = scheduler ?? DispatchSessionScheduler(queue: transport.callbackQueue)
    }

    deinit { wakeup?.cancel() }

    private var now: Int64 { scheduler.now }

    private var subscriptionsEnabled: Bool {
        configuration.sendUpdateSubscriptions && configuration.identification.profile == .playPortWireless
    }

    // MARK: - Lifecycle

    /// Attaches to the transport (replacing its `onEvent`) and connects it if it is idle or failed.
    public func start() {
        guard !running else { return }
        perform {
            running = true
            status.isRunning = true
            status.configurationProblems = configuration.validationProblems()
            for problem in status.configurationProblems { record(.error, "configuration: \(problem)") }
            transport.onEvent = { [weak self] event in self?.receive(event) }
            status.transportState = transport.state
            record(.session, "started (identification profile \(configuration.identification.profile), "
                   + "subscriptions \(subscriptionsEnabled ? "on" : "off"))")
            switch transport.state {
            case .open(let peer):
                if configuration.resetPreexistingTransportSession {
                    record(.transport, "session \(peer.sessionID) already open; resetting it so the link sees the first bytes")
                    transport.resetSession()
                } else {
                    beginLink(peer)
                }
            case .idle, .failed:
                transport.connect()
            case .connecting, .ready:
                break
            }
        }
    }

    /// Detaches from the transport and abandons the current link. The transport itself is left as is.
    public func stop() {
        guard running else { return }
        perform {
            if let context { endLink(context, reason: "session stopped", closeLocally: true) }
            running = false
            status.isRunning = false
            transport.onEvent = nil
            pendingTransportEvents.removeAll()
            resetRequestedForSession = nil
            record(.session, "stopped")
        }
    }

    /// Answers a 0x4300 that was held (`holdsStartSession`) on the current link with 0x4301, once the hold is
    /// released. Does nothing unless the hold is off, the current link is identified and authenticated, a
    /// request was held on it and no StartSession has been sent on it since.
    public func answerHeldStartSession() {
        guard running else { return }
        perform {
            guard !holdsStartSession, let context, context.ready, context.startSessionRequestHeld,
                  self.context === context else { return }
            record(.bootstrap, "answering the CarPlay availability (0x4300) held during the AirPlay session")
            sendStartSession(context)
        }
    }

    // MARK: - A second invitation on the same link (Fit to Window's fast path)
    //
    // The app ends only the AirPlay side, listens again with a new display size and invites the phone once more over
    // the iAP2 link that is still open, instead of closing Bluetooth and bootstrapping from scratch: a 0x4301 the phone
    // did not ask for (no new 0x4300) on a link that already carried one. Observed: the phone accepts it; the app still
    // falls back to a full reconnect when no RTSP connection follows.

    /// Why the current link cannot carry an invitation; nil when it can: running, a transport session with an iAP2
    /// link in `.normal`, identified and authenticated (stage `ready` or later). (`inviteAgain` also needs the
    /// StartSession hold released.)
    public var invitationUnavailableReason: String? {
        guard running else { return "the bootstrap is not running" }
        guard let context else { return "no Bluetooth (RFCOMM) session with an iAP2 link" }
        guard context.channel.state == .normal else { return "iAP2 link \(context.channel.state)" }
        guard context.ready else { return "the link is not identified and authenticated yet (\(deriveStage(context)))" }
        return nil
    }

    /// The receiver listens again (Fit to Window's fast path): later StartSession messages carry `receiver` (port,
    /// public key). The rest of the configuration is unchanged.
    public func updateReceiverEndpoint(_ receiver: ReceiverEndpointConfiguration) {
        guard receiver != configuration.receiver else { return }
        configuration.receiver = receiver
        record(.session, "receiver endpoint updated: \(receiver.ipAddresses.joined(separator: ",")):\(receiver.airPlayPort)")
    }

    /// Sends StartSession (0x4301) again on the current link — the same message `handleCarPlayAvailability` sends,
    /// built from the current configuration — and returns whether it was queued. Answers a 0x4300 held on this link if
    /// there is one; otherwise the 0x4301 is unsolicited. Nothing is sent while `invitationUnavailableReason` is set or
    /// StartSession is held (`holdsStartSession`).
    @discardableResult
    public func inviteAgain(reason: String) -> Bool {
        guard running else { return false }
        var sent = false
        perform {
            guard !holdsStartSession, invitationUnavailableReason == nil, let context else { return }
            let before = context.startSessionsSent
            record(.bootstrap, "sending StartSession (0x4301) again on the open link (\(reason)); "
                   + (context.startSessionRequestHeld ? "answers the phone's held 0x4300"
                      : "unsolicited: no 0x4300 from the phone since the last one"))
            sendStartSession(context)
            sent = context.startSessionsSent > before
        }
        return sent
    }

    // MARK: - Event plumbing

    private func receive(_ event: AccessoryTransportEvent) {
        if processing {
            pendingTransportEvents.append(event)
            return
        }
        perform { handleTransportEvent(event) }
    }

    /// Runs `body`, then any transport events it caused, flushes output, checks timeouts, reschedules and publishes.
    private func perform(_ body: () -> Void) {
        if processing { body(); return }
        processing = true
        body()
        repeat {
            while !pendingTransportEvents.isEmpty {
                handleTransportEvent(pendingTransportEvents.removeFirst())
            }
            if let context { drainChannel(context) }
            checkTimeouts()
            if let context { recordDueLogSummaries(context) }
            flush()
            if let sessionID = resetRequestedForSession {
                resetRequestedForSession = nil
                if running, let context, context.peer.sessionID == sessionID {
                    record(.transport, "resetting transport session \(sessionID) after link failure")
                    transport.resetSession()
                }
            }
        } while !pendingTransportEvents.isEmpty
        reschedule()
        publish()
        processing = false
    }

    private func handleTransportEvent(_ event: AccessoryTransportEvent) {
        guard running else { return }
        defer { onTransportEvent?(event) }
        switch event {
        case .stateChanged(let state):
            status.transportState = state
            record(.transport, "state \(describe(state))")
            if case .open = state { break }
            if let context {
                record(.transport, "transport left the open state; ending link")
                endLink(context, reason: "transport state \(describe(state))", closeLocally: false)
            }
        case .sessionOpened(let peer):
            record(.transport, "session \(peer.sessionID) opened remote=\(peer.remoteAddress ?? "?") "
                   + "local=\(peer.localAddress ?? "?") mtu=\(peer.mtu.map(String.init) ?? "?")")
            if let context {
                record(.transport, "session \(peer.sessionID) supersedes session \(context.peer.sessionID)")
                endLink(context, reason: "superseded by session \(peer.sessionID)", closeLocally: false)
            }
            beginLink(peer)
        case .data(let data):
            guard let context else {
                record(.error, "\(data.count) byte(s) without an open session dropped")
                return
            }
            context.channel.receive(data, now: now)
            drainChannel(context)
        case .sessionClosed(let peer, let reason):
            record(.transport, "session \(peer.sessionID) closed (\(reason))")
            guard let context else { return }
            guard context.peer.sessionID == peer.sessionID else {
                // A late close for a session that an open already superseded must not end the current link.
                record(.transport, "close for stale session \(peer.sessionID) ignored; link runs on session \(context.peer.sessionID)")
                return
            }
            endLink(context, reason: "transport session closed (\(reason))", closeLocally: false)
        case .error(let message):
            record(.transport, "diagnostic: \(message)")
        }
    }

    private func wake() {
        wakeup = nil
        wakeupDeadline = nil
        guard running else { return }
        perform {
            if let context {
                context.channel.advance(to: now)
                drainChannel(context)
            }
        }
    }

    private func reschedule() {
        guard running else {
            wakeup?.cancel(); wakeup = nil; wakeupDeadline = nil
            return
        }
        var candidates: [Int64] = []
        if let context {
            if let deadline = context.channel.nextDeadline { candidates.append(deadline) }
            candidates += pendingTimeoutDeadlines(context)
            if let deadline = context.logLimiter.nextDeadline { candidates.append(Self.millis(deadline)) }
        }
        let next = candidates.min()
        if next == wakeupDeadline && (wakeup != nil || next == nil) { return }
        wakeup?.cancel()
        wakeup = nil
        wakeupDeadline = next
        if let next {
            wakeup = scheduler.schedule(at: next) { [weak self] in self?.wake() }
        }
    }

    private func flush() {
        guard let context else { return }
        let output = context.channel.takeOutput()
        guard !output.isEmpty else { return }
        if !transport.send(output) {
            record(.error, "transport refused \(output.count) byte(s)")
        }
    }

    // MARK: - Link lifecycle

    private func beginLink(_ peer: AccessoryTransportPeer) {
        let channel = IAP2ControlChannel(configuration: configuration.link)
        let context = LinkContext(peer: peer, channel: channel, startedAt: now)
        channel.link.trace = { [weak self] event in self?.recordTrace(event) }
        self.context = context
        status.peer = peer
        status.linkState = .idle
        status.peerLinkParameters = nil
        status.identification = .waiting
        status.authentication = .waiting
        status.timeouts = []
        status.receivedMessageOrder = []
        status.wirelessCarPlayAvailable = nil
        status.carPlayAvailability = nil
        status.phoneBluetoothAddress = nil
        status.phoneUSBTransportIdentifier = nil
        status.identificationBluetoothAddress = nil
        status.identificationBluetoothAddressSource = nil
        status.counters.transportSessionsOpened += 1
        record(.link, "starting iAP2 link on session \(peer.sessionID)"
               + (configuration.link.initiateNegotiationImmediately ? " (initiating negotiation)" : " (waiting for detect sequence)"))
        channel.start(now: now)
        drainChannel(context)
    }

    private func endLink(_ context: LinkContext, reason: String, closeLocally: Bool) {
        guard self.context === context else { return }
        context.furthest = max(context.furthest, deriveStage(context))
        if closeLocally { context.channel.close() } else { context.channel.receiveEndOfStream() }
        drainChannel(context)
        _ = context.channel.takeOutput()
        accumulate(context.channel.link.statistics)
        for summary in context.logLimiter.flush(now: seconds) { record(Self.category(ofLimiterKey: summary.key), summary.text) }
        let endReason = context.linkFailure.map { "\(reason) (after link failure: \($0))" } ?? reason
        status.previousLink = WirelessCarPlayLinkOutcome(
            sessionID: context.peer.sessionID, furthestStage: context.furthest, endReason: endReason,
            startSessionsSent: context.startSessionsSent, wirelessCarPlayAvailableSeen: context.wirelessCarPlayAvailableSeen)
        record(.link, "link on session \(context.peer.sessionID) ended: \(endReason); furthest stage \(context.furthest)")
        self.context = nil
        resetRequestedForSession = nil
        status.peer = nil
        status.linkState = .idle
        status.identification = .waiting
        status.authentication = .waiting
        status.timeouts = []
    }

    private func drainChannel(_ context: LinkContext) {
        while self.context === context {
            let events = context.channel.takeEvents()
            if events.isEmpty { return }
            for event in events {
                guard self.context === context else { return }
                switch event {
                case .linkStateChanged(let state):
                    handleLinkState(context, state)
                case .writableChanged:
                    break
                case .message(let frame):
                    handleMessage(context, frame)
                case .otherSessionData(let session, let payload):
                    let first = context.loggedOtherSessions.insert(session).inserted
                    recordLimited(context, .link, key: "session \(session)",
                                  label: "session \(session) data (acknowledged, not interpreted)",
                                  line: "session \(session) data, \(payload.count) byte(s) (acknowledged, not interpreted)"
                                    + (first ? "; first on this link" : ""),
                                  always: first)
                    emit(.otherSessionData(session: session, length: payload.count))
                }
            }
        }
    }

    private func handleLinkState(_ context: LinkContext, _ state: IAP2LinkState) {
        status.linkState = state
        record(.link, "link \(state)")
        switch state {
        case .normal:
            context.normalAt = now
            status.peerLinkParameters = context.channel.link.peerSynchronization
            status.counters.linksEstablished += 1
            emit(.linkUp(context.peer))
        case .dead(let reason):
            emit(.linkDown(reason))
            switch reason {
            case .endOfStream, .closedLocally:
                break
            default:
                context.linkFailure = reason
                status.counters.linkFailures += 1
                fail(.link, "iAP2 link failed: \(reason)")
                if configuration.linkFailurePolicy == .resetTransportSession, running, self.context === context {
                    resetRequestedForSession = context.peer.sessionID
                }
            }
        default:
            break
        }
    }

    // MARK: - Messages

    private func handleMessage(_ context: LinkContext, _ frame: IAP2ControlFrame) {
        status.counters.messagesReceived += 1
        if status.receivedMessageOrder.count < Self.maximumRecordedMessageOrder {
            status.receivedMessageOrder.append(frame.messageID)
        }
        if Self.bootstrapMessageIDs.contains(frame.messageID) {
            record(.message, "RX \(IAP2MessageID.label(frame.messageID)) (\(frame.body.count) byte body)")
        }
        switch frame.messageID {
        case IAP2MessageID.startIdentification:
            sendIdentification(context)
        case IAP2MessageID.identificationAccepted:
            context.identification = .accepted
            record(.identification, "identification accepted")
            emit(.identificationAccepted)
            checkReady(context)
        case IAP2MessageID.identificationRejected:
            let ids = (try? WirelessMessages.rejectedParameterIDs(frame)) ?? []
            context.identification = .rejected(ids)
            fail(.identification, "identification rejected; parameters "
                 + ids.map { String(format: "0x%04X", $0) }.joined(separator: ","))
            emit(.identificationRejected(ids))
        case IAP2MessageID.requestAuthenticationCertificate:
            sendCertificate(context)
        case IAP2MessageID.requestAuthenticationChallengeResponse:
            answerChallenge(context, frame)
        case IAP2MessageID.authenticationFailed:
            context.authentication = .failed("phone sent AuthenticationFailed (0xAA04)")
            fail(.authentication, "phone sent AuthenticationFailed (0xAA04)")
            emit(.authenticationFailed("0xAA04"))
        case IAP2MessageID.authenticationSucceeded:
            context.authentication = .succeeded
            record(.authentication, "authentication succeeded")
            emit(.authenticationSucceeded)
            checkReady(context)
        case IAP2MessageID.wirelessCarPlayUpdate:
            handleWirelessCarPlayUpdate(context, frame)
        case IAP2MessageID.requestAccessoryWiFiConfigurationInformation,
             IAP2MessageID.carPlayAvailability,
             IAP2MessageID.deviceTransportIdentifierNotification:
            gateControlMessage(context, frame)
        default:
            status.counters.unknownMessages += 1
            // One line per message (receipt + "unhandled"), rate-limited per message ID on this link; the
            // first receipt of each ID on a link is always logged. Only ID, name and body length.
            let label = IAP2MessageID.label(frame.messageID)
            let first = context.loggedMessageIDs.insert(frame.messageID).inserted
            recordLimited(context, .message, key: "message \(frame.messageID)", label: "RX \(label) (unhandled)",
                          line: "RX \(label) (\(frame.body.count) byte body); unhandled, not answered"
                            + (first ? "; first on this link" : ""),
                          always: first)
            emit(.unhandledMessage(frame))
        }
    }

    @discardableResult
    private func send(_ context: LinkContext, _ message: IAP2Message, detail: String = "") -> Bool {
        do {
            try context.channel.send(message, now: now)
        } catch {
            fail(.error, "could not queue \(IAP2MessageID.label(message.id)): \(error)")
            return false
        }
        status.counters.messagesSent += 1
        record(.message, "TX \(IAP2MessageID.label(message.id))" + (detail.isEmpty ? "" : " \(detail)"))
        return true
    }

    // Identification (PlayPort Iap2IdentificationClient; every 0x1D00 is answered).

    private func sendIdentification(_ context: LinkContext) {
        context.identification = .requested
        let identification = configuration.identification
        guard let resolved = resolveBluetoothAddress(context.peer) else {
            context.identification = .failed("no usable Bluetooth address for identification")
            fail(.identification, "cannot build 0x1D01: no usable Bluetooth address (policy \(identification.bluetoothAddressPolicy))")
            return
        }
        let (address, source) = resolved
        let formatted = WirelessMessages.formatMACAddress(address)
        let message: IAP2Message
        do {
            switch identification.profile {
            case .playPortWireless:
                let serial = identification.serialNumber
                    ?? "CARPLAYWEB-" + configuration.receiver.deviceIdentifier.replacingOccurrences(of: ":", with: "")
                message = try WirelessMessages.identificationInformation(
                    identification, serialNumber: serial, bluetoothAddress: address, ssid: configuration.wifi.ssid,
                    includingSubscriptions: subscriptionsEnabled)
            case .tdsCompatible:
                message = try AccessoryMessages.identification(name: identification.name, deviceID: formatted)
            }
        } catch {
            context.identification = .failed("cannot build 0x1D01: \(error)")
            fail(.identification, "cannot build 0x1D01: \(error)")
            return
        }
        status.identificationBluetoothAddress = formatted
        status.identificationBluetoothAddressSource = source
        if send(context, message, detail: "profile=\(identification.profile) bluetooth=\(formatted) (\(source))") {
            context.identification = .informationSent
        }
    }

    private func resolveBluetoothAddress(_ peer: AccessoryTransportPeer) -> ([UInt8], String)? {
        let deviceIdentifier = configuration.receiver.deviceIdentifier
        switch configuration.identification.bluetoothAddressPolicy {
        case .adapterLocalAddress:
            if let local = peer.localAddress, let bytes = WirelessMessages.parseMACAddress(local) {
                return (bytes, "adapter local address")
            }
            record(.identification, "adapter Bluetooth address unknown; falling back to the receiver device identifier")
            return WirelessMessages.parseMACAddress(deviceIdentifier).map { ($0, "receiver device identifier (fallback)") }
        case .explicit(let text):
            return WirelessMessages.parseMACAddress(text).map { ($0, "explicit") }
        case .receiverDeviceIdentifier:
            return WirelessMessages.parseMACAddress(deviceIdentifier).map { ($0, "receiver device identifier") }
        }
    }

    // Authentication (PlayPort Iap2MfiAuthenticationClient, event-driven).

    private func sendCertificate(_ context: LinkContext) {
        let certificate = authenticator.certificate
        guard !certificate.isEmpty, certificate.count <= IAP2ControlMessageFramer.maximumLinkChunkLength else {
            context.authentication = .failed("certificate length \(certificate.count) unusable")
            fail(.authentication, "certificate length \(certificate.count) is not in 1...65525")
            return
        }
        if send(context, WirelessMessages.authenticationCertificate(certificate), detail: "certificate bytes=\(certificate.count)") {
            context.authentication = .certificateSent
        }
    }

    private func answerChallenge(_ context: LinkContext, _ frame: IAP2ControlFrame) {
        let challenge: Data
        do {
            challenge = try WirelessMessages.challenge(frame)
        } catch {
            context.authentication = .failed("challenge parameter 0 missing")
            fail(.authentication, "0xAA02 without a usable challenge parameter 0")
            return
        }
        // Compared directly: a configured maximum below 1 must reject, not trap on an invalid range.
        guard challenge.count >= 1, challenge.count <= configuration.maximumChallengeLength else {
            context.authentication = .failed("invalid challenge length \(challenge.count)")
            fail(.authentication, "invalid challenge length \(challenge.count)")
            return
        }
        record(.authentication, "challenge bytes=\(challenge.count)")
        let signature: Data
        do {
            signature = try authenticator.sign(challenge: challenge)
        } catch {
            context.authentication = .failed("signing failed")
            fail(.authentication, "signing the challenge failed: \(type(of: error))")
            return
        }
        if send(context, WirelessMessages.authenticationResponse(signature), detail: "signature bytes=\(signature.count)") {
            context.authentication = .challengeAnswered
        }
    }

    private func checkReady(_ context: LinkContext) {
        guard !context.ready, context.identification == .accepted, context.authentication == .succeeded else { return }
        context.ready = true
        // Monotonic: an early 0x5702 (`.processImmediately`) may already have moved progress past `.ready`.
        advance(context, to: .ready)
        if subscriptionsEnabled {
            do {
                for message in try WirelessMessages.subscriptions() { send(context, message) }
            } catch {
                fail(.bootstrap, "could not build subscriptions: \(error)")
            }
        }
        record(.bootstrap, "identified and authenticated" + (subscriptionsEnabled ? "; subscriptions sent" : ""))
        emit(.ready)
        let deferred = context.deferred
        context.deferred.removeAll()
        for frame in deferred where self.context === context {
            record(.bootstrap, "processing deferred \(IAP2MessageID.label(frame.messageID))")
            handleControlMessage(context, frame)
        }
    }

    // Control loop (PlayPort Iap2WirelessControlClient.run).

    private func gateControlMessage(_ context: LinkContext, _ frame: IAP2ControlFrame) {
        if context.ready {
            handleControlMessage(context, frame)
            return
        }
        let label = IAP2MessageID.label(frame.messageID)
        switch configuration.earlyControlMessagePolicy {
        case .processImmediately:
            record(.bootstrap, "\(label) before identification+authentication; processing anyway")
            handleControlMessage(context, frame)
        case .deferUntilReady:
            if context.deferred.count < Self.maximumDeferredMessages {
                context.deferred.append(frame)
                record(.bootstrap, "\(label) deferred until identification+authentication complete")
            } else {
                record(.error, "\(label) dropped: deferred-message limit reached")
            }
        case .ignore:
            record(.bootstrap, "\(label) ignored: arrived before identification+authentication")
        }
    }

    private func handleControlMessage(_ context: LinkContext, _ frame: IAP2ControlFrame) {
        switch frame.messageID {
        case IAP2MessageID.requestAccessoryWiFiConfigurationInformation:
            handleWiFiConfigurationRequest(context)
        case IAP2MessageID.carPlayAvailability:
            handleCarPlayAvailability(context, frame)
        case IAP2MessageID.deviceTransportIdentifierNotification:
            handleDeviceTransportIdentifiers(context, frame)
        default:
            break
        }
    }

    private func handleWiFiConfigurationRequest(_ context: LinkContext) {
        let postTransport = context.transportNotificationSeen
        let sent = postTransport ? context.postTransportWiFiSends : context.preTransportWiFiSends
        let limit = postTransport ? configuration.maximumPostTransportWiFiConfigurationSends
            : configuration.maximumPreTransportWiFiConfigurationSends
        guard sent < limit else {
            record(.bootstrap, "0x5703 not sent: maximum Wi-Fi configuration sends (\(limit)) reached")
            return
        }
        guard sendWiFiConfiguration(context) else { return }
        if postTransport {
            context.postTransportWiFiSends += 1
            advance(context, to: .postTransportWiFiConfigurationSent)
        } else {
            context.preTransportWiFiSends += 1
            advance(context, to: .wifiConfigurationSent)
        }
        emit(.wifiConfigurationSent(postTransport: postTransport))
    }

    private func sendWiFiConfiguration(_ context: LinkContext) -> Bool {
        guard configuration.identification.profile == .playPortWireless else {
            record(.bootstrap, "0x5703 not sent: the TDS-compatible profile does not declare it")
            return false
        }
        guard configuration.wifiIsUsable else {
            fail(.bootstrap, "0x5703 not sent: Wi-Fi configuration is not usable")
            return false
        }
        let wifi = configuration.wifi
        let message = WirelessMessages.accessoryWiFiConfiguration(
            ssid: wifi.ssid, passphrase: wifi.passphrase, securityType: wifi.security.rawValue,
            channel: wifi.channel, bssid: wifi.bssid)
        guard send(context, message, detail: "ssid=\(wifi.ssid) security=\(wifi.security.rawValue) channel=\(wifi.channel) "
                   + "bssid=\(wifi.bssid == nil ? "omitted" : "present") passphrase=<redacted>") else { return false }
        status.counters.wifiConfigurationsSent += 1
        return true
    }

    private func handleCarPlayAvailability(_ context: LinkContext, _ frame: IAP2ControlFrame) {
        do {
            let availability = try WirelessMessages.carPlayAvailability(frame)
            status.carPlayAvailability = availability
            // The wired identifier is the phone's USB transport identifier (a device identifier): only its length
            // is logged. The wireless one is the Bluetooth address, which the UI shows anyway.
            func show(_ entry: CarPlayAvailability.Entry?, redacted: Bool = false) -> String {
                guard let entry else { return "-" }
                return "\(entry.available.map { $0 ? "1" : "0" } ?? "?")"
                    + (entry.identifier.map { "(\(redacted ? Self.redactedIdentifier($0) : $0))" } ?? "")
            }
            record(.bootstrap, "CarPlay availability wired=\(show(availability.wired, redacted: true)) wireless=\(show(availability.wireless)) "
                   + "themeAssets=\(show(availability.themeAssets))")
        } catch {
            record(.bootstrap, "0x4300 body not decodable (\(error)); answering anyway")
        }
        guard !holdsStartSession else {
            status.counters.startSessionsHeld += 1
            context.startSessionRequestHeld = true
            record(.bootstrap, "0x4301 not sent: StartSession held by the app (an AirPlay session is active)")
            emit(.startSessionHeld)
            return
        }
        sendStartSession(context)
    }

    private func sendStartSession(_ context: LinkContext) {
        guard let message = buildStartSession() else { return }
        let receiver = configuration.receiver
        guard send(context, message, detail: "encoding=\(configuration.startSessionEncoding) "
                   + "ip=\(receiver.ipAddresses.joined(separator: ",")) port=\(receiver.airPlayPort) "
                   + "deviceID=\(receiver.deviceIdentifier) passphrase=<redacted>") else { return }
        context.startSessionRequestHeld = false
        context.startSessionsSent += 1
        status.counters.startSessionsSent += 1
        advance(context, to: .sessionRequested)
        emit(.startSessionSent(count: context.startSessionsSent))
    }

    private func buildStartSession() -> IAP2Message? {
        guard configuration.wifiIsUsable else {
            fail(.bootstrap, "0x4301 not sent: Wi-Fi configuration is not usable")
            return nil
        }
        let wifi = configuration.wifi
        let receiver = configuration.receiver
        do {
            switch configuration.startSessionEncoding {
            case .playPort:
                return try WirelessMessages.carPlayStartSession(
                    wireless: .init(ssid: wifi.ssid, passphrase: wifi.passphrase, channel: wifi.channel,
                                    ipAddresses: receiver.ipAddresses, securityType: wifi.security.rawValue),
                    airPlayPort: UInt32(receiver.airPlayPort), deviceIdentifier: receiver.deviceIdentifier,
                    publicKey: receiver.publicKeyHex, sourceVersion: receiver.sourceVersion)
            case .tdsCompatible:
                // TDS has no "unknown channel"; its WiFi default is 36.
                let channel = wifi.channel == 0 ? 36 : wifi.channel
                let tdsWiFi = try AccessoryMessages.WiFi(ssid: wifi.ssid, password: wifi.passphrase, channel: channel)
                guard let address = receiver.ipAddresses.first else { throw ProtocolError.malformed("no receiver IP address") }
                return try AccessoryMessages.startSession(address: address, port: receiver.airPlayPort,
                                                          deviceID: receiver.deviceIdentifier, wifi: tdsWiFi)
            }
        } catch {
            fail(.bootstrap, "0x4301 not sent: \(error)")
            return nil
        }
    }

    private func handleWirelessCarPlayUpdate(_ context: LinkContext, _ frame: IAP2ControlFrame) {
        do {
            let available = try WirelessMessages.wirelessCarPlayAvailability(frame)
            status.wirelessCarPlayAvailable = available
            if available { context.wirelessCarPlayAvailableSeen = true }
            record(.bootstrap, "wireless CarPlay update available=\(available)")
            emit(.wirelessCarPlayAvailability(available))
        } catch {
            record(.bootstrap, "0x4E0D body not decodable: \(error)")
        }
    }

    /// Log form of a device identifier (the phone's USB transport identifier): its length only, e.g. `<24 chars>`.
    static func redactedIdentifier(_ identifier: String) -> String { "<\(identifier.count) chars>" }

    private func handleDeviceTransportIdentifiers(_ context: LinkContext, _ frame: IAP2ControlFrame) {
        context.transportNotificationSeen = true
        do {
            let identifiers = try WirelessMessages.deviceTransportIdentifiers(frame)
            status.phoneBluetoothAddress = identifiers.bluetooth
            status.phoneUSBTransportIdentifier = identifiers.usb
            record(.bootstrap, "device transport identifiers bluetooth=\(identifiers.bluetooth ?? "none") "
                   + "usb=\(identifiers.usb.map(Self.redactedIdentifier) ?? "none")")
            emit(.deviceTransportIdentifiers(bluetooth: identifiers.bluetooth, usb: identifiers.usb))
        } catch {
            record(.bootstrap, "0x4E0E body not decodable: \(error)")
        }
        advance(context, to: .transportNotified)
        guard context.postTransportWiFiSends < configuration.maximumPostTransportWiFiConfigurationSends else {
            record(.bootstrap, "post-transport 0x5703 not sent: maximum Wi-Fi configuration sends reached")
            return
        }
        guard sendWiFiConfiguration(context) else { return }
        context.postTransportWiFiSends += 1
        advance(context, to: .postTransportWiFiConfigurationSent)
        emit(.wifiConfigurationSent(postTransport: true))
    }

    private func advance(_ context: LinkContext, to stage: BootstrapStage) {
        context.progress = max(context.progress, stage)
    }

    // MARK: - Timeouts

    private func timeoutDeadline(_ context: LinkContext, _ kind: WirelessCarPlayTimeout) -> Int64? {
        guard !context.firedTimeouts.contains(kind), !context.channel.state.isDead else { return nil }
        let timeouts = configuration.timeouts
        switch kind {
        case .identification:
            switch context.identification {
            case .accepted, .rejected: return nil
            default: return timeouts.identificationMillis.map { context.startedAt.saturatingAdding($0) }
            }
        case .authentication:
            switch context.authentication {
            case .succeeded, .failed: return nil
            default:
                guard let normalAt = context.normalAt else { return nil }
                return timeouts.authenticationMillis.map { normalAt.saturatingAdding($0) }
            }
        case .startSession:
            // Not while the app holds StartSession: the window restarts when the hold is released.
            guard context.startSessionsSent == 0, !holdsStartSession else { return nil }
            return timeouts.startSessionMillis.map { context.startSessionWindowStartedAt.saturatingAdding($0) }
        }
    }

    private func pendingTimeoutDeadlines(_ context: LinkContext) -> [Int64] {
        [WirelessCarPlayTimeout.identification, .authentication, .startSession].compactMap { timeoutDeadline(context, $0) }
    }

    private func checkTimeouts() {
        guard running, let context else { return }
        for kind in [WirelessCarPlayTimeout.identification, .authentication, .startSession] {
            guard let deadline = timeoutDeadline(context, kind), deadline <= now else { continue }
            context.firedTimeouts.append(kind)
            status.counters.timeouts += 1
            fail(.timeout, "\(kind.rawValue) timed out (stage \(deriveStage(context)), link \(context.channel.state))")
            emit(.timeout(kind))
        }
    }

    // MARK: - Status

    private func deriveStage(_ context: LinkContext?) -> BootstrapStage {
        guard running else { return .stopped }
        guard let context else { return .waitingForTransport }
        switch context.channel.state {
        case .dead: return .linkFailed
        case .normal: break
        default: return .linking
        }
        if case .rejected = context.identification { return .identificationRejected }
        if case .failed = context.authentication { return .authenticationFailed }
        if context.ready { return context.progress }
        if context.identification != .accepted { return .identifying }
        return .authenticating
    }

    private func accumulate(_ statistics: IAP2LinkStatistics) {
        finishedLinkStatistics.retransmissions += statistics.retransmissions
        finishedLinkStatistics.resyncs += statistics.resyncs
        finishedLinkStatistics.headerChecksumFailures += statistics.headerChecksumFailures
        finishedLinkStatistics.payloadChecksumFailures += statistics.payloadChecksumFailures
        finishedLinkStatistics.duplicatePackets += statistics.duplicatePackets
    }

    private func publish() {
        let current = context?.channel.link.statistics ?? IAP2LinkStatistics()
        status.counters.retransmissions = finishedLinkStatistics.retransmissions + current.retransmissions
        status.counters.resyncs = finishedLinkStatistics.resyncs + current.resyncs
        status.counters.checksumFailures = finishedLinkStatistics.headerChecksumFailures + finishedLinkStatistics.payloadChecksumFailures
            + current.headerChecksumFailures + current.payloadChecksumFailures
        status.counters.duplicatePackets = finishedLinkStatistics.duplicatePackets + current.duplicatePackets
        status.stage = deriveStage(context)
        if let context {
            context.furthest = max(context.furthest, status.stage)
            status.linkState = context.channel.state
            status.linkStatistics = current
            status.identification = context.identification
            status.authentication = context.authentication
            status.timeouts = context.firedTimeouts
        }
        guard status != lastPublished else { return }
        lastPublished = status
        onStatusChange?(status)
    }

    // MARK: - Logging

    private func record(_ category: WirelessCarPlayLogEntry.Category, _ message: String) {
        let entry = WirelessCarPlayLogEntry(timestampMillis: now, category: category, message: message)
        log.append(entry)
        if log.count > max(1, configuration.logCapacity) { log.removeFirst(log.count - max(1, configuration.logCapacity)) }
        onLogEntry?(entry)
    }

    /// Limiter time base: the scheduler clock in seconds.
    private var seconds: Double { Double(now) / 1000 }

    private static func millis(_ seconds: Double) -> Int64 {
        let value = (seconds * 1000).rounded(.up)
        return value >= Double(Int64.max) ? Int64.max : Int64(value)
    }

    /// Records `line` unless `key` is rate-limited on this link (`always`: record anyway, still counted).
    private func recordLimited(_ context: LinkContext, _ category: WirelessCarPlayLogEntry.Category, key: String,
                               label: String, line: String, always: Bool) {
        let outcome = context.logLimiter.submit(key: key, label: label, rule: configuration.logRateLimit, now: seconds,
                                                force: always)
        for summary in outcome.summaries { record(category, summary.text) }
        if outcome.emit { record(category, line) }
    }

    private func recordDueLogSummaries(_ context: LinkContext) {
        for summary in context.logLimiter.dueSummaries(now: seconds) {
            record(Self.category(ofLimiterKey: summary.key), summary.text)
        }
    }

    /// Limiter keys on a link: "session N" (other-session data, `.link`) and "message N" (unhandled, `.message`).
    private static func category(ofLimiterKey key: String) -> WirelessCarPlayLogEntry.Category {
        key.hasPrefix("session ") ? .link : .message
    }

    private func fail(_ category: WirelessCarPlayLogEntry.Category, _ message: String) {
        status.lastError = message
        record(category, message)
    }

    private func recordTrace(_ event: IAP2LinkTraceEvent) {
        trace.append(WirelessCarPlayTraceEntry(timestampMillis: now, event: event))
        if trace.count > max(1, configuration.traceCapacity) { trace.removeFirst(trace.count - max(1, configuration.traceCapacity)) }
    }

    private func emit(_ event: WirelessCarPlaySessionEvent) { onEvent?(event) }

    private func describe(_ state: AccessoryTransportState) -> String {
        switch state {
        case .idle: return "idle"
        case .connecting: return "connecting"
        case .ready: return "ready"
        case .open(let peer): return "open(session \(peer.sessionID))"
        case .failed(let message): return "failed(\(message))"
        }
    }
}
