// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition.
//
// Whether the app keeps its Bluetooth LE link to the ESP32 bridge (the encrypted Bridge Protocol connection) up, and what
// to do to the transport for that. The sibling of `BridgeAutoConnectPolicy`, which decides something else: whether the
// bridge pages the iPhone over Bluetooth Classic (RFCOMM auto-connect, only while a session runs).
//
// After the app opens it automatically starts connecting to the ESP32 and keeps that connection. So the link's lifetime is the app's foreground lifetime while a bridge is paired: connected at launch and
// whenever the app returns from the background, kept, and re-established after any loss by the transport's own reconnect
// policy (back-off, Bluetooth availability). Sessions (Connect / Disconnect on an iPhone card) do not open or close it.
//
// `WirelessBridgeCoordinator` keeps one value of this type, reports each change of the facts it owns through the event
// methods below, and after every change asks `action(_:)` and applies the answer to `ESP32Transport` (`connect()` /
// `disconnect()`), from one function (`applyLinkPolicy`), the same pattern as `applyAutoConnectPolicy`. The facts owned
// elsewhere (is a key stored, does a bridge pairing run, is the transport connecting / connected / given up) are not
// copied here: they are read from the transport at each decision (`Facts`), so they cannot go stale.
//
// Rule: the link is wanted when a bridge is paired, the app is in the foreground, Forget This Bridge is not removing it,
// and the transport has not given up after a failure that retrying cannot fix (key rejected, bridge unsupported, the
// decrypt-failure cap, Bluetooth not allowed, …) since the last user action. A bridge pairing runs on the transport's own
// connection, so the policy leaves the transport alone meanwhile and decides again when it has ended.
//
// CarPlay (to save the power of continuous Bluetooth LE scanning): while an AirPlay session
// runs (`Facts.airPlayActive`) a wanted link is not searched for again: the coordinator pauses the transport's own search
// (`searchPaused`, applied as `ESP32Transport.setLinkSearchPaused`) and `action` connects nothing, not even for
// `retryNow`. A link that is up is kept (AirPlay never disconnects a healthy link) and an attempt already running may
// finish. Finding the bridge again would gain nothing during CarPlay: the iPhone's RFCOMM session closes with the link,
// and the bridge's RFCOMM auto-connect is held off until AirPlay has ended (`suppressBluetoothForAirPlay` in the
// coordinator), so a link that came back would neither page the iPhone nor serve Fit to Window's fast path. When AirPlay
// ends the pause ends and the transport searches at once. A link that is not wanted (background, not paired, Forget) is
// released as always, AirPlay or not.
import Foundation

public struct BridgeLinkPolicy: Equatable, Sendable, CustomStringConvertible {
    /// The facts read from the transport at each decision (never stored here).
    public struct Facts: Equatable, Sendable {
        /// A bridge key is stored, or may be (the Keychain could not be read: connecting reloads it).
        public var paired: Bool
        /// A bridge pairing (BRIDGE_PROTOCOL.md §4.5) runs on the transport's own connection.
        public var pairingInProgress: Bool
        /// The transport wants a link: connecting, connected, waiting to reconnect or for Bluetooth — or given up after a
        /// failure (it keeps wanting it then, without retrying).
        public var transportWantsLink: Bool
        /// The transport gave up after a failure that retrying cannot fix (its state is `.failed`).
        public var transportGaveUp: Bool
        /// An AirPlay (CarPlay) session runs: the wireless bootstrap is started and at least one AirPlay control
        /// connection is open (the coordinator's own facts, read at each decision as well).
        public var airPlayActive: Bool

        public init(paired: Bool, pairingInProgress: Bool = false, transportWantsLink: Bool, transportGaveUp: Bool = false,
                    airPlayActive: Bool = false) {
            self.paired = paired
            self.pairingInProgress = pairingInProgress
            self.transportWantsLink = transportWantsLink
            self.transportGaveUp = transportGaveUp
            self.airPlayActive = airPlayActive
        }

        /// Connecting or connected (or waiting to retry): something is being done about the link.
        public var transportPursuesLink: Bool { transportWantsLink && !transportGaveUp }
    }

    /// Why the link is not wanted.
    public enum OffReason: Equatable, Sendable {
        /// No bridge key: nothing to connect to (the pairing flow starts its own connection).
        case notPaired
        /// The app is not in the foreground (or not active yet at launch).
        case appInBackground
        /// Forget This Bridge is removing the key.
        case forgetting
        /// The transport gave up after a failure that retrying cannot fix; a user action (Connect, Try Again, Pair) or
        /// the app returning from the background tries again.
        case stoppedAfterFailure
    }

    /// What to do to the transport.
    public enum Action: Equatable, Sendable {
        /// `ESP32Transport.connect()`: start connecting (also: a fresh attempt now, with the back-off, the decrypt-failure
        /// count and the "not supported" state reset).
        case connect
        /// `ESP32Transport.disconnect()`: close the link and stop reconnecting.
        case disconnect
        /// Leave the transport as it is.
        case none
    }

    /// The app is active (`didBecomeActive` … `didEnterBackground`). False at launch until the app first becomes active.
    public private(set) var appActive = false
    /// Forget This Bridge is removing the key (only during its synchronous run).
    public private(set) var forgetting = false
    /// The transport gave up after a failure that retrying cannot fix, and no user action has happened since.
    public private(set) var stoppedAfterFailure = false

    public init() {}

    /// nil: the link is wanted.
    public func offReason(_ facts: Facts) -> OffReason? {
        if !appActive { return .appInBackground }
        if forgetting { return .forgetting }
        if !facts.paired { return .notPaired }
        if stoppedAfterFailure { return .stoppedAfterFailure }
        return nil
    }

    public func wantsLink(_ facts: Facts) -> Bool { offReason(facts) == nil }

    /// The transport starts no new search for the bridge (`ESP32Transport.setLinkSearchPaused`): the link is wanted and
    /// CarPlay runs. A link that is up stays up, an attempt that runs may finish. False whenever the link is not wanted
    /// (it is released then, which is not a pause).
    public func searchPaused(_ facts: Facts) -> Bool { wantsLink(facts) && facts.airPlayActive }

    /// What the coordinator does to the transport now. `retryNow`: a user action asked for an attempt now (Connect, Try
    /// Again): a wanted link is (re)started even while the transport is already pursuing it — `connect()` then only
    /// starts an attempt if none is running, and resets the back-off and the failure counters. While CarPlay runs a
    /// wanted link is left as it is, `retryNow` or not (`searchPaused`).
    public func action(_ facts: Facts, retryNow: Bool = false) -> Action {
        // The pairing owns the transport's connection (it drops the current link, searches, pairs, and then either
        // continues with the new key or resumes the old link); decided again when it has ended.
        if facts.pairingInProgress { return .none }
        switch offReason(facts) {
        case nil:
            // CarPlay: no new search (the transport's own is paused too), and never a disconnect of a healthy link.
            if facts.airPlayActive { return .none }
            return retryNow || !facts.transportPursuesLink ? .connect : .none
        case .stoppedAfterFailure:
            // The given-up transport stays as it is: it holds no connection and does not retry, and its failure is what
            // the ESP32 card and screen show.
            return .none
        case .notPaired, .appInBackground, .forgetting:
            return facts.transportWantsLink ? .disconnect : .none
        }
    }

    // MARK: - Events

    /// The app became active. Returning from the background (or the first activation at launch) is a fresh start: a stop
    /// after a failure ends with it (the user came back to the app; Bluetooth permission may have been granted
    /// meanwhile, the board may have been updated). Becoming active again without having been in the background (Control
    /// Center, Notification Center, an alert) changes nothing. Returns whether anything changed.
    @discardableResult
    public mutating func appBecameActive() -> Bool {
        guard !appActive else { return false }
        appActive = true
        stoppedAfterFailure = false
        return true
    }

    /// The app entered the background: the link is released (iOS suspends the app shortly anyway; the bridge frees its
    /// host slot as soon as the channel closes).
    public mutating func appEnteredBackground() { appActive = false }

    /// The transport gave up after a failure that retrying cannot fix (`ESP32Transport.onGaveUp`).
    public mutating func transportGaveUp() { stoppedAfterFailure = true }

    /// A user action that may fix such a failure: Connect on an iPhone card, Try Again, Pair / Pair Again, a new key.
    public mutating func userRetried() { stoppedAfterFailure = false }

    /// Forget This Bridge removes the key: the link goes down first (so the key change does not reconnect it) …
    public mutating func forgetStarted() { forgetting = true }

    /// … and stays down afterwards (no key). A stop after a failure ends with the key it was about.
    public mutating func forgetFinished() {
        forgetting = false
        stoppedAfterFailure = false
    }

    // MARK: - Log text

    /// The policy's own facts ("on", "off: app in the background", …); `offReason(_:)` adds the transport's. The CarPlay
    /// pause is not one of them (`Facts.airPlayActive`; the transport logs when its search pauses and resumes).
    public var description: String {
        var parts: [String] = []
        if !appActive { parts.append("app in the background") }
        if forgetting { parts.append("forgetting the bridge") }
        if stoppedAfterFailure { parts.append("stopped after a failure (Try Again or Connect retries)") }
        return parts.isEmpty ? "on while paired" : "off: " + parts.joined(separator: ", ")
    }
}
