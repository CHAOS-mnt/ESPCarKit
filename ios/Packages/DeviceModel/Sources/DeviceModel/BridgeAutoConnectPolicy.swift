// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition.
//
// Whether the bridge's RFCOMM auto-connect (RFCOMM_CONNECT to the selected iPhone, BRIDGE_PROTOCOL.md §5.3) may run.
// `WirelessBridgeCoordinator` keeps one value of this type as the only record of the facts that decide it, reports each
// change through the event methods below, and after every one applies `isEnabled` to the transport
// (`ESP32Transport.setAutoConnect(enabled:)`, which keeps the switch in the bridge engine's own configuration). So the
// transport's switch is always set from here, never inferred from a flag that is supposed to mirror it.
//
// The switch lives only in the bridge engine; a flag that mirrors it can go stale (a disconnect does not switch
// auto-connect back on), so it is always set from here.
//
// The rule: on while a session runs (Connect on an iPhone card, until it stops), or for a phone's Pair Again outside one
// (until it is over); never while Add iPhone is open (the sheet connects to the chosen phone
// itself), and never while Bluetooth is held off during AirPlay (the phone or the bridge closed the RFCOMM session while
// AirPlay was active: with auto-connect on, the bridge would page the phone again 3 s later, mid-AirPlay; ends when
// AirPlay has ended, or with the session). The iPhone's `disableBluetooth` request is not a fact here: it is only
// logged, so auto-connect stays on and the open RFCOMM session is kept during CarPlay. Whether the bridge link itself
// is up is not a fact here either: it is up whenever the app is in the foreground with a paired bridge
// (`BridgeLinkPolicy`), so it is up between sessions too, and then auto-connect is off — the bridge never pages the
// iPhone unless the user tapped Connect (or Pair Again), and the RFCOMM session a session, Add iPhone or Pair Again
// opened is closed by the coordinator when it ends (the switch alone closes nothing).
import Foundation

public struct BridgeAutoConnectPolicy: Equatable, Sendable, CustomStringConvertible {
    /// Why auto-connect is off.
    public enum OffReason: Equatable, Sendable {
        /// No session runs (and no Pair Again outside one): Connect turns it on.
        case noSession
        /// Add iPhone is open.
        case addPhoneOpen
        /// Held off until AirPlay has ended (the RFCOMM session closed during AirPlay).
        case heldOffDuringAirPlay
    }

    /// The wireless bootstrap runs (`WirelessBridgeCoordinator.start` until `stop`).
    public private(set) var sessionRunning = false
    /// Add iPhone is open.
    public private(set) var heldForAddPhone = false
    /// Bluetooth is held off until AirPlay has ended (only while a session runs): the RFCOMM session closed during
    /// AirPlay without the app asking.
    public private(set) var heldOffDuringAirPlay = false
    /// Pair Again: auto-connect reconnects the phone (which pairs it anew), also outside a session, until the repair is
    /// over or a session starts / stops.
    public private(set) var phoneRepairPending = false

    public init() {}

    /// nil: auto-connect is on.
    public var offReason: OffReason? {
        if heldForAddPhone { return .addPhoneOpen }
        if heldOffDuringAirPlay { return .heldOffDuringAirPlay }
        if !sessionRunning, !phoneRepairPending { return .noSession }
        return nil
    }

    public var isEnabled: Bool { offReason == nil }

    // MARK: - Events

    /// Connect: on (unless Add iPhone is open). A hold for AirPlay and a Pair Again left from before end: the session
    /// starts afresh.
    public mutating func sessionStarted() {
        sessionRunning = true
        endHoldDuringAirPlay()
        phoneRepairPending = false
    }

    /// The session stopped (Disconnect, Cancel, Fit to Window's full reconnect, backgrounding, a receiver failure): off.
    /// Also reported when the receiver stopped before the session started and a Pair Again was made meanwhile: it ends.
    public mutating func sessionStopped() {
        sessionRunning = false
        endHoldDuringAirPlay()
        phoneRepairPending = false
    }

    public mutating func addPhoneOpened() { heldForAddPhone = true }

    public mutating func addPhoneClosed() { heldForAddPhone = false }

    /// The RFCOMM session closed during AirPlay (the phone or the bridge dropped it): Bluetooth is held off until AirPlay
    /// has ended. Only while a session runs (returns false and changes nothing otherwise).
    @discardableResult
    public mutating func holdOffDuringAirPlay() -> Bool {
        guard sessionRunning else { return false }
        heldOffDuringAirPlay = true
        return true
    }

    /// The iPhone sent `disableBluetooth` (after RECORD). Not honoured:
    /// changes nothing — auto-connect stays as it is (on during a session) and the open RFCOMM session is kept (the
    /// coordinator closes a session only after this policy switched auto-connect off). Reported anyway so that the
    /// decision is made here; honouring it would make it a fact.
    public mutating func phoneAskedToDropBluetooth() {}

    /// AirPlay has ended (+ the debounce), a reset after AirPlay, or the RFCOMM session turned out to be open already.
    public mutating func endHoldDuringAirPlay() {
        heldOffDuringAirPlay = false
    }

    /// Pair Again: the phone's bond was deleted and auto-connect should reconnect it now.
    public mutating func phoneRepairRequested() { phoneRepairPending = true }

    /// Pair Again is over (the phone reconnected, or its wait ended), or Forget / a bridge pairing replaced the link it
    /// used.
    public mutating func phoneRepairEnded() { phoneRepairPending = false }

    // MARK: - Log text

    public var description: String {
        switch offReason {
        case nil: return sessionRunning ? "on" : "on (Pair Again)"
        case .noSession?: return "off: no session (Connect turns it on)"
        case .addPhoneOpen?: return "off: Add iPhone is open"
        case .heldOffDuringAirPlay?: return "off: held off until CarPlay ends"
        }
    }
}
