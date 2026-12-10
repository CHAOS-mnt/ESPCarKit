// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition. The re-invitation rule (its delay now shortened, see `reinviteDelay`) and "never touch
// Bluetooth while AirPlay is active" follow PlayPort's supervisor (CarPlayServer.kt `startSupervisor` L258-288, `restartWireless` L307-324, constants
// L375-376; docs/PROTOCOL_DIFF.md §5.6). Everything else here is our own design.
import Foundation

/// Timing of `BootstrapRecoveryPolicy`. Seconds.
public struct BootstrapRecoveryConfiguration: Equatable, Sendable {
    /// iAP2 link dead while the transport session is still open → reset after this delay.
    /// Our own choice (PlayPort closes the RFCOMM stream as soon as its link dies).
    public var linkDeadResetDelay: Double
    /// No forward progress of the bootstrap stage for this long before StartSession (detect / SYN unanswered,
    /// identification or authentication never completing, no 0x4300) → reset.
    /// Our own choice (PlayPort's identification / authentication timeouts are 10 s / 30 s).
    public var stallTimeout: Double
    /// Like `stallTimeout`, once the stage reached StartSession requested (0x4301 sent): the phone may need a
    /// long time to join the Wi-Fi network and get an address (DHCP) before its RTSP control connection
    /// arrives. 75 s is our own choice (not from PlayPort).
    public var postStartSessionTimeout: Double
    /// After the last AirPlay control connection closed with the link still up, wait this long for a new
    /// control connection before re-inviting. 5 s: PlayPort uses a 20 s cooldown, but on a real iPhone the phone
    /// neither reconnects RTSP nor re-announces availability by itself after its Wi-Fi returns, an immediate
    /// re-invitation (≈ 4 s after the session ended) was accepted, and Showcase restarts its bootstrap as soon as
    /// the control connection ends (docs/SHOWCASE_NOTES.md §1.1). The gap between consecutive resets
    /// (`minimumResetGap` … `maximumResetGap`) still applies.
    public var reinviteDelay: Double
    /// Minimum gap between consecutive automatic resets without an established AirPlay session in between.
    /// PlayPort waits ≥ 20 s since the last bootstrap; the doubling up to `maximumResetGap` is our own choice.
    public var minimumResetGap: Double
    /// Cap of the doubling gap. Our own choice.
    public var maximumResetGap: Double
    /// A control connection that stayed open at least this long counts as an established AirPlay session (when
    /// it closes), like a first video frame does. Our own choice.
    public var establishedControlConnectionDuration: Double
    /// Consecutive automatic resets without an established AirPlay session after which automatic recovery
    /// gives up until the next Connect (a user-requested reset) / a settings change. Our own choice.
    public var maximumConsecutiveAutomaticResets: Int

    public init(linkDeadResetDelay: Double = 2, stallTimeout: Double = 30, postStartSessionTimeout: Double = 75,
                reinviteDelay: Double = 5, minimumResetGap: Double = 20, maximumResetGap: Double = 120,
                establishedControlConnectionDuration: Double = 30, maximumConsecutiveAutomaticResets: Int = 8) {
        self.linkDeadResetDelay = max(0, linkDeadResetDelay)
        self.stallTimeout = max(0, stallTimeout)
        self.postStartSessionTimeout = max(0, postStartSessionTimeout)
        self.reinviteDelay = max(0, reinviteDelay)
        self.minimumResetGap = max(0, minimumResetGap)
        self.maximumResetGap = max(self.minimumResetGap, maximumResetGap)
        self.establishedControlConnectionDuration = max(0, establishedControlConnectionDuration)
        self.maximumConsecutiveAutomaticResets = max(1, maximumConsecutiveAutomaticResets)
    }
}

/// A bootstrap failure that a new transport session cannot fix: it needs the user (or a settings change).
public enum BootstrapUserActionFailure: Equatable, Sendable, CustomStringConvertible {
    /// The phone sent IdentificationRejected (0x1D03).
    case identificationRejected
    /// The phone sent AuthenticationFailed (0xAA04).
    case authenticationFailed

    public var description: String {
        switch self {
        case .identificationRejected: return "identification rejected (0x1D03)"
        case .authenticationFailed: return "authentication failed (0xAA04)"
        }
    }
}

/// Why an automatic reset was decided.
public enum BootstrapRecoveryReason: Equatable, Sendable, CustomStringConvertible {
    /// The iAP2 link died while the transport session stayed open.
    case linkDead(seconds: Int)
    /// No bootstrap progress; `stage` is the furthest stage reached on this transport session.
    case stalled(stage: BootstrapStage, seconds: Int)
    /// The AirPlay session ended and no new control connection arrived.
    case airPlayEnded(seconds: Int)

    public var description: String {
        switch self {
        case .linkDead(let s): return "iAP2 link dead for \(s) s with the RFCOMM session still open"
        case .stalled(let stage, let s): return "bootstrap stalled at \(stage) for \(s) s"
        case .airPlayEnded(let s): return "AirPlay session ended \(s) s ago and no new RTSP control connection arrived"
        }
    }
}

public enum BootstrapRecoveryDecision: Equatable, Sendable {
    /// Nothing to do now; evaluate again at `nextDeadline` (nil: only when an input changes).
    case noAction(nextDeadline: Double?)
    /// Reset the transport session now (`AccessoryTransport.resetSession()`).
    case resetTransportSession(BootstrapRecoveryReason)
}

/// Observable state, for the debug screen.
public enum BootstrapRecoveryState: Equatable, Sendable, CustomStringConvertible {
    case off
    /// No bootstrap running.
    case inactive
    /// No transport session open; the transport's own reconnect logic is in charge.
    case waitingForTransportSession
    case pausedAirPlayActive
    /// A reset was requested; waiting for the transport session to close / reopen.
    case resetRequested
    /// Watching for a stall: `seconds` since the last progress, reset in `resetIn` (backoff included).
    case watching(stage: BootstrapStage, seconds: Int, resetIn: Int)
    case linkDead(seconds: Int, resetIn: Int)
    case airPlayEnded(seconds: Int, resetIn: Int)
    /// The trigger is due but the backoff gap is not over yet.
    case backoff(remaining: Int, reason: BootstrapRecoveryReason)
    /// The phone reported a failure a reset cannot fix; no automatic reset until the next Connect (a user-requested reset) / a settings change.
    case needsUserAction(BootstrapUserActionFailure)
    /// `maximumConsecutiveAutomaticResets` reached without an established AirPlay session.
    case gaveUp(resets: Int)

    public var description: String {
        switch self {
        case .off: return "off"
        case .needsUserAction(let failure): return "off: \(failure) — fix the cause, then press Reset Session"
        case .gaveUp(let resets): return "gave up after \(resets) resets — press Reset Session"
        case .inactive: return "idle (no bootstrap running)"
        case .waitingForTransportSession: return "idle (no RFCOMM session; bridge auto-connect in charge)"
        case .pausedAirPlayActive: return "paused: AirPlay active"
        case .resetRequested: return "reset requested; waiting for a new RFCOMM session"
        case .watching(let stage, let s, let resetIn): return "\(stage) \(s) s / reset in \(resetIn) s if no progress"
        case .linkDead(let s, let resetIn): return "iAP2 link dead \(s) s / reset in \(resetIn) s"
        case .airPlayEnded(let s, let resetIn): return "AirPlay ended \(s) s ago / re-invite in \(resetIn) s"
        case .backoff(let remaining, let reason): return "backoff \(remaining) s (\(reason))"
        }
    }
}

/// Decides when the app should reset the Bluetooth transport session to recover the wireless bootstrap.
/// Pure and deterministic: the caller feeds timestamped facts (seconds on a monotonic clock), calls
/// `evaluate(now:)` whenever an input changed or the returned deadline passed, and executes the decision.
///
/// Rules (delays from `BootstrapRecoveryConfiguration`):
/// 1. An AirPlay control connection is active: never reset; all timers pause.
/// 2. iAP2 link dead, transport session open → reset after `linkDeadResetDelay`.
/// 3. No bootstrap progress for `stallTimeout` while the session is open → reset; once StartSession was sent
///    (stage ≥ StartSession requested) the limit is `postStartSessionTimeout` ("StartSession sent but no RTSP
///    control connection").
/// 4. AirPlay ended with the link alive → reset if no new control connection within `reinviteDelay`
///    (a StartSession sent meanwhile switches back to rule 3, counted from that StartSession).
/// 5. Consecutive automatic resets without an established AirPlay session in between are spaced by
///    `minimumResetGap`, doubling up to `maximumResetGap`. Cleared by an established AirPlay session
///    (`airPlaySessionEstablished`, or a control connection open ≥ `establishedControlConnectionDuration`),
///    `manualReset` or `resetBackoff`; a bare control connection only pauses (rule 1).
///    After `maximumConsecutiveAutomaticResets` such resets the policy gives up (same clearing inputs).
/// 6./7. No transport session open → nothing (the transport's reconnect policy, or the user, is in charge).
///    A newly opened session starts with fresh per-session state.
/// 8. The phone rejected identification / authentication (`userActionRequired`): no automatic reset of a
///    session that has not got past identification + authentication, until `manualReset` / `resetBackoff` /
///    re-enabling (or a session reaches `.ready`).
public struct BootstrapRecoveryPolicy: Equatable, Sendable {
    public var configuration: BootstrapRecoveryConfiguration
    public private(set) var isEnabled: Bool
    /// A bootstrap is running (between `activate` and `deactivate`).
    public private(set) var isActive = false
    public private(set) var transportSessionOpen = false
    public private(set) var airPlayActive = false
    /// Automatic resets since the last established AirPlay session / manual reset / `resetBackoff`.
    public private(set) var consecutiveAutomaticResets = 0
    public private(set) var lastAutomaticResetAt: Double?
    /// `maximumConsecutiveAutomaticResets` reached and another reset was due: no more automatic resets.
    public private(set) var hasGivenUp = false
    /// Set by `userActionRequired` (rule 8).
    public private(set) var userActionFailure: BootstrapUserActionFailure?
    /// When the current run of AirPlay control connections started (first of them connected).
    private var airPlayConnectedAt: Double?

    // Per transport session.
    public private(set) var furthestStage: BootstrapStage = .waitingForTransport
    private var progressRank = 0
    private var lastProgressAt: Double?
    private var linkDeadAt: Double?
    private var airPlayEndedAt: Double?
    private var resetPending = false

    public init(configuration: BootstrapRecoveryConfiguration = BootstrapRecoveryConfiguration(), isEnabled: Bool = true) {
        self.configuration = configuration
        self.isEnabled = isEnabled
    }

    // MARK: - Inputs

    /// Turning it off forgets the timers; turning it on starts watching from `now`.
    public mutating func setEnabled(_ enabled: Bool, now: Double) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        clearBackoff()
        userActionFailure = nil
        restartTimers(now: now)
    }

    /// A bootstrap started. Backoff is cleared; the transport session state is reported separately.
    public mutating func activate(now: Double) {
        isActive = true
        transportSessionOpen = false
        airPlayActive = false
        airPlayConnectedAt = nil
        clearBackoff()
        userActionFailure = nil
        clearSession()
    }

    /// The bootstrap stopped: no decisions until the next `activate`.
    public mutating func deactivate() {
        isActive = false
        transportSessionOpen = false
        clearSession()
    }

    public mutating func transportSessionOpened(now: Double) {
        transportSessionOpen = true
        clearSession()
        lastProgressAt = now
    }

    /// `local`: the close was our own request (an automatic or manual reset). A close we did not ask for (the phone
    /// left, the link dropped) clears the backoff and the give-up state: the cap only bounds our own reset loop.
    public mutating func transportSessionClosed(now: Double, local: Bool) {
        transportSessionOpen = false
        clearSession()
        if !local { clearBackoff() }
    }

    public mutating func linkUp(now: Double) {
        linkDeadAt = nil
        noteProgress(rank: Self.rank(.identifying) ?? 0, now: now)
    }

    /// The iAP2 link failed (not: ended because the transport session closed).
    public mutating func linkDead(now: Double) {
        guard transportSessionOpen, linkDeadAt == nil else { return }
        linkDeadAt = now
    }

    public mutating func stageChanged(_ stage: BootstrapStage, now: Double) {
        guard transportSessionOpen, let rank = Self.rank(stage) else { return }
        if rank > progressRank { furthestStage = stage }
        // Identified and authenticated: whatever needed the user is fixed.
        if let ready = Self.rank(.ready), rank >= ready { userActionFailure = nil }
        noteProgress(rank: rank, now: now)
    }

    /// The phone rejected identification (0x1D03) or authentication (0xAA04): a new transport session would
    /// fail the same way. Rule 8.
    public mutating func userActionRequired(_ failure: BootstrapUserActionFailure, now: Double) {
        userActionFailure = failure
    }

    /// Every StartSession (0x4301) counts as progress: the phone is talking to us.
    public mutating func startSessionSent(now: Double) {
        guard transportSessionOpen else { return }
        airPlayEndedAt = nil
        lastProgressAt = now
        if let rank = Self.rank(.sessionRequested), rank > progressRank {
            progressRank = rank
            furthestStage = .sessionRequested
        }
    }

    /// At least one AirPlay / RTSP control connection is open. Only pauses (rule 1): a TCP connection alone
    /// (a probe, a failed pair-verify) does not prove the AirPlay session works, so the backoff stays.
    public mutating func airPlayControlConnected(now: Double) {
        if !airPlayActive || airPlayConnectedAt == nil { airPlayConnectedAt = now }
        airPlayActive = true
        airPlayEndedAt = nil
    }

    /// The AirPlay session proved itself (the app received its first video frame): clears the backoff and the
    /// give-up state (rule 5).
    public mutating func airPlaySessionEstablished(now: Double) {
        clearBackoff()
    }

    /// The last AirPlay control connection closed. If the connections stayed open for at least
    /// `establishedControlConnectionDuration`, the session counts as established. Only when the
    /// media session reached RECORD (`reachedRecord`): a connection that idled before RECORD proves nothing.
    public mutating func airPlayControlConnectionsClosed(now: Double, reachedRecord: Bool = true) {
        guard airPlayActive else { return }
        airPlayActive = false
        if reachedRecord, let since = airPlayConnectedAt, now - since >= configuration.establishedControlConnectionDuration {
            clearBackoff()
        }
        airPlayConnectedAt = nil
        guard transportSessionOpen, !resetPending else { return }
        if linkDeadAt != nil {
            linkDeadAt = now   // the delay restarts: it was paused
        } else {
            airPlayEndedAt = now
        }
        lastProgressAt = now
    }

    /// The user asked for a reset, e.g. by Connect (the caller resets the transport itself, immediately). Clears the backoff,
    /// the give-up state and a failure that needed the user.
    public mutating func manualReset(now: Double) {
        clearBackoff()
        userActionFailure = nil
        let open = transportSessionOpen
        clearSession()
        resetPending = open
    }

    /// Settings changed: clear the backoff, the give-up state and a failure that needed the user.
    public mutating func resetBackoff() {
        clearBackoff()
        userActionFailure = nil
    }

    // MARK: - Decision

    /// The decision at `now`. A reset decision is recorded (backoff) and must be executed by the caller.
    /// When the reset limit is reached instead, `hasGivenUp` becomes true and no reset is decided.
    public mutating func evaluate(now: Double) -> BootstrapRecoveryDecision {
        guard !hasGivenUp, let trigger = pendingTrigger() else { return .noAction(nextDeadline: nil) }
        let due = max(trigger.dueAt, backoffUntil ?? -Double.infinity)
        guard now >= due else { return .noAction(nextDeadline: due) }
        guard consecutiveAutomaticResets < configuration.maximumConsecutiveAutomaticResets else {
            hasGivenUp = true
            return .noAction(nextDeadline: nil)
        }
        let reason = trigger.reason(now)
        consecutiveAutomaticResets += 1
        lastAutomaticResetAt = now
        clearSession()
        resetPending = true
        return .resetTransportSession(reason)
    }

    /// Gap required after the last automatic reset (nil: none).
    public var currentResetGap: Double? {
        guard consecutiveAutomaticResets > 0 else { return nil }
        let exponent = Double(min(consecutiveAutomaticResets - 1, 16))
        return min(configuration.minimumResetGap * pow(2, exponent), configuration.maximumResetGap)
    }

    /// No automatic reset before this time (nil: no backoff).
    public var backoffUntil: Double? {
        guard let gap = currentResetGap, let last = lastAutomaticResetAt else { return nil }
        return last + gap
    }

    public func state(now: Double) -> BootstrapRecoveryState {
        guard isEnabled else { return .off }
        guard isActive else { return .inactive }
        if hasGivenUp { return .gaveUp(resets: consecutiveAutomaticResets) }
        guard transportSessionOpen else { return .waitingForTransportSession }
        if airPlayActive { return .pausedAirPlayActive }
        if resetPending { return .resetRequested }
        if let failure = userActionFailure, blockedByUserActionFailure { return .needsUserAction(failure) }
        guard let trigger = pendingTrigger() else { return .waitingForTransportSession }
        let due = max(trigger.dueAt, backoffUntil ?? -Double.infinity)
        let resetIn = Self.whole(due - now)
        if now >= trigger.dueAt, let until = backoffUntil, now < until {
            return .backoff(remaining: resetIn, reason: trigger.reason(now))
        }
        switch trigger.kind {
        case .linkDead: return .linkDead(seconds: Self.whole(now - trigger.since), resetIn: resetIn)
        case .airPlayEnded: return .airPlayEnded(seconds: Self.whole(now - trigger.since), resetIn: resetIn)
        case .stalled: return .watching(stage: furthestStage, seconds: Self.whole(now - trigger.since), resetIn: resetIn)
        }
    }

    // MARK: - Private

    private struct Trigger {
        enum Kind { case linkDead, airPlayEnded, stalled }
        var kind: Kind
        var since: Double
        var dueAt: Double
        var stage: BootstrapStage

        func reason(_ now: Double) -> BootstrapRecoveryReason {
            let seconds = BootstrapRecoveryPolicy.whole(now - since)
            switch kind {
            case .linkDead: return .linkDead(seconds: seconds)
            case .airPlayEnded: return .airPlayEnded(seconds: seconds)
            case .stalled: return .stalled(stage: stage, seconds: seconds)
            }
        }
    }

    /// Rule 8: a failure that needs the user blocks resets of a session that has not reached `.ready`.
    private var blockedByUserActionFailure: Bool {
        userActionFailure != nil && progressRank < (Self.rank(.ready) ?? 0)
    }

    private func pendingTrigger() -> Trigger? {
        guard isEnabled, isActive, transportSessionOpen, !airPlayActive, !resetPending, !blockedByUserActionFailure else {
            return nil
        }
        if let since = linkDeadAt {
            return Trigger(kind: .linkDead, since: since, dueAt: since + configuration.linkDeadResetDelay, stage: furthestStage)
        }
        if let since = airPlayEndedAt {
            return Trigger(kind: .airPlayEnded, since: since, dueAt: since + configuration.reinviteDelay, stage: furthestStage)
        }
        if let since = lastProgressAt {
            let afterStartSession = progressRank >= (Self.rank(.sessionRequested) ?? 0)
            let timeout = afterStartSession ? configuration.postStartSessionTimeout : configuration.stallTimeout
            return Trigger(kind: .stalled, since: since, dueAt: since + timeout, stage: furthestStage)
        }
        return nil
    }

    private mutating func noteProgress(rank: Int, now: Double) {
        guard rank > progressRank else { return }
        progressRank = rank
        lastProgressAt = now
    }

    private mutating func clearSession() {
        furthestStage = transportSessionOpen ? .linking : .waitingForTransport
        progressRank = transportSessionOpen ? (Self.rank(.linking) ?? 0) : 0
        lastProgressAt = nil
        linkDeadAt = nil
        airPlayEndedAt = nil
        resetPending = false
    }

    private mutating func restartTimers(now: Double) {
        resetPending = false
        linkDeadAt = linkDeadAt.map { _ in now }
        airPlayEndedAt = airPlayEndedAt.map { _ in now }
        lastProgressAt = transportSessionOpen ? now : nil
    }

    private mutating func clearBackoff() {
        consecutiveAutomaticResets = 0
        lastAutomaticResetAt = nil
        hasGivenUp = false
    }

    /// Forward-progress rank of a stage; failure stages are not progress (nil).
    static func rank(_ stage: BootstrapStage) -> Int? {
        switch stage {
        case .stopped, .waitingForTransport: return 0
        case .linking: return 1
        case .identifying: return 2
        case .authenticating: return 3
        case .ready: return 4
        case .wifiConfigurationSent: return 5
        case .sessionRequested: return 6
        case .transportNotified: return 7
        case .postTransportWiFiConfigurationSent: return 8
        case .identificationRejected, .authenticationFailed, .linkFailed: return nil
        }
    }

    static func whole(_ seconds: Double) -> Int { max(0, Int(seconds.rounded(.up))) }
}
