// SPDX-License-Identifier: GPL-3.0-or-later
//
// Pure, deterministic policies used by the engine and the I/O layer:
//   * ReconnectPolicy — TCP reconnect back-off (§9.4);
//   * BridgeSearchPacing — a slower pace once the bridge has not been found for a minute;
//   * RfcommAutoConnectPolicy — when READY without an RFCOMM session, pick the phone and issue
//     RFCOMM_CONNECT(mode = 1, uuid = iAP2) (docs/PROTOCOL_DIFF.md §1.3).
import Foundation

// MARK: - Reconnect (§9.4)

/// Exponential back-off: 0.5 s, doubling, capped at 5 s; reset after a successful handshake.
public struct ReconnectBackoff: Equatable, Sendable {
    public var initial: Double
    public var maximum: Double
    public var factor: Double
    public private(set) var attempts = 0
    private var next: Double

    public init(initial: Double = BridgeProtocol.reconnectBackoffInitial,
                maximum: Double = BridgeProtocol.reconnectBackoffMaximum, factor: Double = 2) {
        self.initial = max(0, initial)
        self.maximum = max(self.initial, maximum)
        self.factor = max(1, factor)
        next = self.initial
    }

    public mutating func nextDelay() -> Double {
        let d = next
        next = min(next * factor, maximum)
        attempts += 1
        return d
    }

    public mutating func reset() {
        next = initial
        attempts = 0
    }
}

public enum ReconnectDecision: Equatable, Sendable {
    case retry(after: Double)
    /// Do not retry automatically: the user closed the link, or the error needs a configuration change
    /// (AUTH_FAILED, UNSUPPORTED_VERSION, PSK problems, a bridge without encryption…).
    case stop(BridgeLinkCloseReason)
}

/// What to do after the Bridge link closed or a TCP connect attempt failed.
///
/// Decrypt failures (§4.6, `BridgeLinkCloseReason.isDecryptFailure`) are retried with the normal back-off — a new
/// connection has new nonces and keys, so a one-off corruption recovers — but not forever: after
/// `maxConsecutiveDecryptFailures` of them with no other kind of link end in between, the policy stops (something on
/// the path keeps altering the traffic, or the two sides derive different keys). A BRIDGE_READY in between does not
/// reset that count (a path that lets the handshake through and then corrupts frames would otherwise loop forever);
/// any other close reason, a failed connect attempt (`nil`) and `reset()` (the user's Connect) do.
public struct ReconnectPolicy: Equatable, Sendable {
    public static let defaultMaxConsecutiveDecryptFailures = 3

    public var backoff: ReconnectBackoff
    public var maxConsecutiveDecryptFailures: Int
    public private(set) var consecutiveDecryptFailures = 0

    public init(backoff: ReconnectBackoff = ReconnectBackoff(),
                maxConsecutiveDecryptFailures: Int = ReconnectPolicy.defaultMaxConsecutiveDecryptFailures) {
        self.backoff = backoff
        self.maxConsecutiveDecryptFailures = max(1, maxConsecutiveDecryptFailures)
    }

    /// `reason == nil`: the TCP connection could not be established at all (refused, unreachable, timeout).
    public mutating func decide(after reason: BridgeLinkCloseReason?) -> ReconnectDecision {
        if let reason {
            if reason.isDecryptFailure {
                consecutiveDecryptFailures += 1
                if consecutiveDecryptFailures >= maxConsecutiveDecryptFailures { return .stop(reason) }
            } else {
                consecutiveDecryptFailures = 0
            }
            if reason == .localRequest || !reason.isRetryable { return .stop(reason) }
        } else {
            consecutiveDecryptFailures = 0
        }
        return .retry(after: backoff.nextDelay())
    }

    /// Call when a handshake completed (BRIDGE_READY): the next failure starts again at 0.5 s.
    public mutating func linkReady() { backoff.reset() }

    /// A fresh start requested by the user (Connect): back-off and the decrypt-failure count start over.
    public mutating func reset() {
        backoff.reset()
        consecutiveDecryptFailures = 0
    }
}

// MARK: - Bridge search pacing

/// How soon the next search for a bridge that is not being found starts. §9.4's back-off (0.5 s doubling to 5 s) is a
/// recommendation, not a requirement; over Bluetooth LE each attempt is a scan of up to `BLEBridgeCarrier.scanTimeout`
/// (15 s), so with the ESP32 switched off or out of range the app would scan about 75 % of the time for as long as it is
/// in the foreground. To limit the power cost of continuous scanning, the search slows down after a minute:
///
/// * a run is a series of consecutive attempts that each ended because the search found no bridge to use. Once
///   `slowAfter` (60 s) have passed since the **start** of the run's first attempt, every further wait of the run is
///   `max(back-off delay, slowInterval)` (45 s: with the 15 s scan one search a minute, scanning about 25 % of the time);
///   before that, the back-off delay as it is;
/// * any other end of an attempt (a bridge was found but the LE connection, the channel or the handshake failed, or a
///   link that was READY closed) ends the run: the normal back-off pace again;
/// * `reset()` ends the run as well. The transport calls it for a user action or a fresh start (Connect, Try Again, the
///   return to the app, launch), at BRIDGE_READY, when Bluetooth comes back, when the CarPlay pause ends, when a pairing
///   resumes the earlier link, and at `disconnect()`.
///
/// Pure: the caller passes the time (seconds, monotonic) and the back-off's delay.
public struct BridgeSearchPacing: Equatable, Sendable {
    public static let defaultSlowAfter: Double = 60
    public static let defaultSlowInterval: Double = 45

    /// The wait before the next attempt (`attemptEnded`).
    public struct Wait: Equatable, Sendable {
        /// Seconds until the next attempt.
        public var delay: Double
        /// This is the run's first wait at the slow pace: the caller logs it (once per run).
        public var enteredSlowPace: Bool
        /// Seconds since the start of the run's first attempt (nil: the attempt did not end with "not found").
        public var notFoundFor: Double?

        public init(delay: Double, enteredSlowPace: Bool = false, notFoundFor: Double? = nil) {
            self.delay = delay
            self.enteredSlowPace = enteredSlowPace
            self.notFoundFor = notFoundFor
        }
    }

    /// The pace slows down once the bridge has not been found for this long (seconds).
    public var slowAfter: Double
    /// The least wait between searches at the slow pace (seconds).
    public var slowInterval: Double
    /// When the first attempt of the current run of not-found searches started (nil: no run).
    public private(set) var notFoundSince: Double?
    /// The current run has reached the slow pace.
    public private(set) var isSlow = false
    /// When the last attempt started (`attemptStarted`); kept across `reset()`, so an attempt that was already running
    /// still counts from its own start.
    public private(set) var attemptStartedAt: Double?

    public init(slowAfter: Double = BridgeSearchPacing.defaultSlowAfter,
                slowInterval: Double = BridgeSearchPacing.defaultSlowInterval) {
        self.slowAfter = max(0, slowAfter)
        self.slowInterval = max(0, slowInterval)
    }

    /// An attempt (a search, then the connection to the bridge found) starts now.
    public mutating func attemptStarted(now: Double) { attemptStartedAt = now }

    /// The attempt ended and the caller retries after `backoffDelay` (`ReconnectPolicy`'s `.retry`).
    /// `bridgeNotFound`: it ended because the search found no bridge to use. Returns the wait to use instead.
    public mutating func attemptEnded(bridgeNotFound: Bool, backoffDelay: Double, now: Double) -> Wait {
        let startedAt = attemptStartedAt ?? now
        attemptStartedAt = nil
        guard bridgeNotFound else {
            notFoundSince = nil
            isSlow = false
            return Wait(delay: backoffDelay)
        }
        let since = notFoundSince ?? startedAt
        notFoundSince = since
        let elapsed = max(0, now - since)
        guard elapsed >= slowAfter else { return Wait(delay: backoffDelay, notFoundFor: elapsed) }
        let entered = !isSlow
        isSlow = true
        return Wait(delay: max(backoffDelay, slowInterval), enteredSlowPace: entered, notFoundFor: elapsed)
    }

    /// Back to the normal pace: the run (if any) ends.
    public mutating func reset() {
        notFoundSince = nil
        isSlow = false
    }
}

// MARK: - RFCOMM auto-connect

public struct RfcommAutoConnectConfiguration: Equatable, Sendable {
    public var enabled: Bool
    /// Explicitly configured phone address; takes precedence over everything else.
    public var phoneAddress: BDAddr?
    /// SDP service looked up on the phone (mode = 1).
    public var serviceUUID: UUID
    /// Use the current ACL peer when no address is configured.
    public var useACLPeer: Bool
    /// Use the only bonded device (LIST_BONDS) when there is neither a configured address nor an ACL peer.
    public var useSingleBond: Bool
    /// Wait this long after BRIDGE_READY before the first attempt (lets a phone that is already
    /// connecting in win, and avoids racing the snapshot).
    public var initialDelay: Double
    /// Delay after RFCOMM_CONNECT_FAILED / a rejected or timed-out command; doubles per consecutive
    /// failure up to `maxRetryDelay`.
    public var retryDelay: Double
    public var maxRetryDelay: Double
    /// Delay after a session closed (any reason other than our own request); the failure count is reset
    /// by every successful open.
    public var reopenDelay: Double
    /// Delay after a session we closed ourselves (resetSession / RFCOMM_DISCONNECT).
    public var localResetDelay: Double
    /// RESPONSE(BUSY) to RFCOMM_CONNECT is transient (§5.3: the previous session's teardown can take up to
    /// ~10 s by the spec; the real Bridge closes RFCOMM ~30–60 ms after a Host session ends) and is retried
    /// after this delay without counting as a failure…
    public var busyRetryDelay: Double
    /// …up to this many consecutive BUSY answers; the next one then counts as a failed attempt (back-off).
    public var maxBusyRetries: Int
    /// A session must stay open at least this long to count as a success (resets the failure count).
    /// A shorter one counts as a failed attempt, so a phone that accepts and immediately drops RFCOMM
    /// is retried with back-off instead of every `reopenDelay`.
    public var minStableSessionDuration: Double
    /// Minimum delay after a failure that needs the user (`BridgeFailureHint.needsUserAction`: the iPhone
    /// rejected pairing, or the link keys no longer match). Retrying sooner cannot succeed and only
    /// repeats the pairing prompt / rejection; the exponential back-off still applies on top.
    public var userActionRetryDelay: Double

    public init(enabled: Bool = true, phoneAddress: BDAddr? = nil,
                serviceUUID: UUID = BridgeProtocol.iAP2ServiceUUID, useACLPeer: Bool = true,
                useSingleBond: Bool = true, initialDelay: Double = 0.5, retryDelay: Double = 3,
                maxRetryDelay: Double = 30, reopenDelay: Double = 3, localResetDelay: Double = 0.5,
                busyRetryDelay: Double = 1, maxBusyRetries: Int = 20, minStableSessionDuration: Double = 5,
                userActionRetryDelay: Double = 10) {
        self.enabled = enabled
        self.phoneAddress = phoneAddress
        self.serviceUUID = serviceUUID
        self.useACLPeer = useACLPeer
        self.useSingleBond = useSingleBond
        self.initialDelay = max(0, initialDelay)
        self.retryDelay = max(0, retryDelay)
        self.maxRetryDelay = max(self.retryDelay, maxRetryDelay)
        self.reopenDelay = max(0, reopenDelay)
        self.localResetDelay = max(0, localResetDelay)
        self.busyRetryDelay = max(0, busyRetryDelay)
        self.maxBusyRetries = max(0, maxBusyRetries)
        self.minStableSessionDuration = max(0, minStableSessionDuration)
        self.userActionRetryDelay = max(0, userActionRetryDelay)
    }
}

/// How the auto-connect target was chosen.
public enum RfcommAutoConnectTarget: Equatable, Sendable {
    case configured(BDAddr)
    case aclPeer(BDAddr)
    case singleBond(BDAddr)

    public var address: BDAddr {
        switch self {
        case .configured(let a), .aclPeer(let a), .singleBond(let a): return a
        }
    }
}

/// Observable auto-connect state (for the UI).
public enum RfcommAutoConnectStatus: Equatable, Sendable {
    case disabled
    /// The Bridge link is not READY.
    case waitingForBridge
    /// The Bluetooth controller is not WORKING.
    case waitingForBluetooth
    /// An RFCOMM session is open (either direction).
    case sessionOpen
    /// RFCOMM_CONNECT issued / in progress (address nil: the Bridge reported "connecting" in a snapshot).
    case connecting(BDAddr?)
    case waitingToRetry(until: Double, failures: Int)
    case queryingBonds
    /// Nothing to connect to: no configured address, no bonded ACL peer, no bonds. A real iPhone does not
    /// connect in by itself (it drops the ACL after ~1.3 s), so the user has to configure the phone's address
    /// (typed in, or picked from an INQUIRY_START scan where the firmware supports it, §5.11); RFCOMM_CONNECT
    /// to it then pairs (§5.3), which needs the iPhone unlocked with Settings > Bluetooth open the first time.
    case needsPairing
    /// A scan (INQUIRY_START) is being started or running: RFCOMM_CONNECT would only get BUSY (§5.11), so no
    /// attempt is made; resumes when the scan ends, without counting a failure.
    case pausedForInquiry
    /// Several bonds and no configured address / ACL peer: the user must pick the phone.
    case ambiguousBonds(count: Int)
    /// Configured not to use ACL peer / bonds and no address configured.
    case noTarget
}

/// Decides when to issue RFCOMM_CONNECT. Pure: the engine feeds it inputs and outcomes.
public struct RfcommAutoConnectPolicy: Equatable, Sendable {
    public struct Inputs: Equatable, Sendable {
        public var linkReady: Bool
        public var bluetoothWorking: Bool
        public var rfcomm: RfcommSessionState
        public var aclPeer: BDAddr?
        /// From the Status Body; nil when unknown (e.g. after PAIRING_COMPLETE).
        public var bondCount: Int?
        /// Last LIST_BONDS result; nil when unknown / stale.
        public var bonds: [BondEntry]?
        /// An RFCOMM_CONNECT or LIST_BONDS issued by the policy has not been answered yet.
        public var requestInFlight: Bool
        /// A scan is being started or running (§5.11: scan and RFCOMM are mutually exclusive).
        public var inquiryActive: Bool

        public init(linkReady: Bool, bluetoothWorking: Bool, rfcomm: RfcommSessionState, aclPeer: BDAddr?,
                    bondCount: Int?, bonds: [BondEntry]?, requestInFlight: Bool, inquiryActive: Bool = false) {
            self.linkReady = linkReady
            self.bluetoothWorking = bluetoothWorking
            self.rfcomm = rfcomm
            self.aclPeer = aclPeer
            self.bondCount = bondCount
            self.bonds = bonds
            self.requestInFlight = requestInFlight
            self.inquiryActive = inquiryActive
        }
    }

    public enum Action: Equatable, Sendable {
        case none
        case listBonds
        case connect(RfcommAutoConnectTarget)
    }

    public var configuration: RfcommAutoConnectConfiguration
    public private(set) var status: RfcommAutoConnectStatus
    /// No attempt before this time.
    public private(set) var notBefore: Double = 0
    public private(set) var consecutiveFailures = 0
    /// Consecutive RESPONSE(BUSY) answers to RFCOMM_CONNECT.
    public private(set) var consecutiveBusy = 0
    /// When the current session opened (nil: no session).
    public private(set) var sessionOpenedAt: Double?

    public init(configuration: RfcommAutoConnectConfiguration = RfcommAutoConnectConfiguration()) {
        self.configuration = configuration
        status = configuration.enabled ? .waitingForBridge : .disabled
    }

    /// New BRIDGE_READY: forget failures, first attempt after `initialDelay`.
    public mutating func reset(now: Double) {
        consecutiveFailures = 0
        consecutiveBusy = 0
        notBefore = now + configuration.initialDelay
    }

    /// Re-evaluate immediately (configuration changed, user asked to retry).
    public mutating func retryNow(now: Double) {
        consecutiveFailures = 0
        consecutiveBusy = 0
        notBefore = now
    }

    public mutating func attemptFailed(now: Double) {
        consecutiveBusy = 0
        consecutiveFailures += 1
        let exponent = Double(min(consecutiveFailures - 1, 16))
        let delay = min(configuration.retryDelay * pow(2, exponent), configuration.maxRetryDelay)
        notBefore = now + delay
    }

    /// A failed attempt whose cause needs the user (`BridgeFailureHint.needsUserAction`): counted like any
    /// failure, but the next attempt waits at least `userActionRetryDelay`.
    public mutating func attemptNeedsUserAction(now: Double) {
        attemptFailed(now: now)
        notBefore = max(notBefore, now + configuration.userActionRetryDelay)
    }

    /// RFCOMM_CONNECT was answered with BUSY (§5.3 / §9.4: retry every second). Not a failure, unless it
    /// keeps coming back more than `maxBusyRetries` times in a row.
    public mutating func attemptBusy(now: Double) {
        guard consecutiveBusy < configuration.maxBusyRetries else {
            attemptFailed(now: now)
            return
        }
        consecutiveBusy += 1
        notBefore = now + configuration.busyRetryDelay
    }

    public mutating func sessionOpened(now: Double) {
        consecutiveBusy = 0
        sessionOpenedAt = now
    }

    /// A session ended. It counts as a success (failure count reset) only if it stayed open for
    /// `minStableSessionDuration`; otherwise as a failed attempt, unless we closed it ourselves.
    public mutating func sessionClosed(now: Double, byLocalRequest: Bool) {
        let openedAt = sessionOpenedAt
        sessionOpenedAt = nil
        let stable = openedAt.map { now - $0 >= configuration.minStableSessionDuration } ?? false
        if stable { consecutiveFailures = 0 }
        if byLocalRequest {
            notBefore = now + configuration.localResetDelay
        } else if stable {
            notBefore = now + configuration.reopenDelay
        } else {
            attemptFailed(now: now)
            notBefore = max(notBefore, now + configuration.reopenDelay)
        }
    }

    /// When the policy wants to be evaluated again: only while it has a target (or must list bonds) and
    /// is waiting for its retry time, as decided by the last `evaluate`. Always later than that
    /// evaluation's `now`, so a driver that sleeps until it never spins.
    public var wakeUpTime: Double? {
        if case .waitingToRetry(let until, _) = status { return until }
        return nil
    }

    /// The target for the current inputs, ignoring timing. nil + status when there is none.
    public func target(inputs: Inputs) -> (target: RfcommAutoConnectTarget?, needsBondList: Bool, status: RfcommAutoConnectStatus?) {
        if let a = configuration.phoneAddress, !a.isZero { return (.configured(a), false, nil) }
        // §5.3: RFCOMM_CONNECT to an address authorises pairing with it, even with pairing mode off. So the
        // ACL peer is only a target when it is bonded already; an unbonded device that merely paged the
        // Bridge must not get paired by us. Unknown bond list → LIST_BONDS first.
        if configuration.useACLPeer, let a = inputs.aclPeer, !a.isZero, inputs.bondCount != 0 {
            guard let bonds = inputs.bonds else { return (nil, true, .queryingBonds) }
            if bonds.contains(where: { $0.address == a }) { return (.aclPeer(a), false, nil) }
        }
        guard configuration.useSingleBond else { return (nil, false, .noTarget) }
        if inputs.bondCount == 0 { return (nil, false, .needsPairing) }
        guard let bonds = inputs.bonds else { return (nil, true, .queryingBonds) }
        switch bonds.count {
        case 0: return (nil, false, .needsPairing)
        case 1: return (.singleBond(bonds[0].address), false, nil)
        default: return (nil, false, .ambiguousBonds(count: bonds.count))
        }
    }

    public mutating func evaluate(now: Double, inputs: Inputs) -> Action {
        guard configuration.enabled else { status = .disabled; return .none }
        guard inputs.linkReady else { status = .waitingForBridge; return .none }
        guard inputs.bluetoothWorking else { status = .waitingForBluetooth; return .none }
        switch inputs.rfcomm {
        case .open:
            status = .sessionOpen
            return .none
        case .connecting(let a):
            status = .connecting(a)
            return .none
        case .idle:
            break
        }
        if inputs.inquiryActive {
            // A gate, not a failure: nothing is counted, `notBefore` is untouched.
            status = .pausedForInquiry
            return .none
        }
        if inputs.requestInFlight { return .none }
        let choice = target(inputs: inputs)
        if choice.target == nil, !choice.needsBondList {
            status = choice.status ?? .noTarget
            return .none
        }
        if now < notBefore {
            status = .waitingToRetry(until: notBefore, failures: consecutiveFailures)
            return .none
        }
        if let t = choice.target {
            status = .connecting(t.address)
            return .connect(t)
        }
        status = .queryingBonds
        return .listBonds
    }
}
