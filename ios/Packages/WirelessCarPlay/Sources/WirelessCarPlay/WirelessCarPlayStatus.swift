// SPDX-License-Identifier: GPL-3.0-or-later
// BootstrapStage ordering adapted from PlayPort protocol/.../transport/Iap2WirelessControlClient.kt
// (Iap2WirelessControlStage).
import Foundation

public enum IdentificationState: Equatable, Sendable {
    case waiting
    /// 0x1D00 received.
    case requested
    /// 0x1D01 sent.
    case informationSent
    case accepted
    /// 0x1D03 with the rejected parameter IDs.
    case rejected([UInt16])
    /// We could not build or send 0x1D01.
    case failed(String)
}

public enum AuthenticationState: Equatable, Sendable {
    case waiting
    /// 0xAA01 sent.
    case certificateSent
    /// 0xAA03 sent.
    case challengeAnswered
    case succeeded
    /// 0xAA04 received, or we could not answer.
    case failed(String)
}

/// Where the bootstrap is. Stages from `.ready` on only move forward within one link (PlayPort `later()`).
public enum BootstrapStage: Int, Comparable, Sendable, CustomStringConvertible {
    case stopped
    case waitingForTransport
    case linking
    case identifying
    case authenticating
    case identificationRejected
    case authenticationFailed
    case linkFailed
    /// Identified and authenticated (and subscriptions sent when enabled). PlayPort SUBSCRIBED.
    case ready
    case wifiConfigurationSent
    case sessionRequested
    case transportNotified
    case postTransportWiFiConfigurationSent

    public static func < (lhs: BootstrapStage, rhs: BootstrapStage) -> Bool { lhs.rawValue < rhs.rawValue }

    public var description: String {
        switch self {
        case .stopped: return "stopped"
        case .waitingForTransport: return "waitingForTransport"
        case .linking: return "linking"
        case .identifying: return "identifying"
        case .authenticating: return "authenticating"
        case .identificationRejected: return "identificationRejected"
        case .authenticationFailed: return "authenticationFailed"
        case .linkFailed: return "linkFailed"
        case .ready: return "ready"
        case .wifiConfigurationSent: return "wifiConfigurationSent"
        case .sessionRequested: return "sessionRequested"
        case .transportNotified: return "transportNotified"
        case .postTransportWiFiConfigurationSent: return "postTransportWiFiConfigurationSent"
        }
    }
}

public enum WirelessCarPlayTimeout: String, Equatable, Sendable {
    case identification
    case authentication
    case startSession
}

public struct WirelessCarPlayCounters: Equatable, Sendable {
    public var transportSessionsOpened = 0
    public var linksEstablished = 0
    public var linkFailures = 0
    public var messagesReceived = 0
    public var messagesSent = 0
    public var unknownMessages = 0
    public var wifiConfigurationsSent = 0
    public var startSessionsSent = 0
    /// 0x4300 not answered because `WirelessCarPlaySession.holdsStartSession` was set.
    public var startSessionsHeld = 0
    public var timeouts = 0
    /// Cumulative over all links of this session object.
    public var retransmissions = 0
    public var resyncs = 0
    public var checksumFailures = 0
    public var duplicatePackets = 0
    public init() {}
}

/// Summary of a finished link (kept after the transport session closes).
public struct WirelessCarPlayLinkOutcome: Equatable, Sendable {
    public var sessionID: UInt16
    public var furthestStage: BootstrapStage
    public var endReason: String
    public var startSessionsSent: Int
    public var wirelessCarPlayAvailableSeen: Bool
}

/// Snapshot published to the debug UI.
public struct WirelessCarPlayStatus: Equatable, Sendable {
    public var isRunning = false
    public var transportState: AccessoryTransportState = .idle
    public var peer: AccessoryTransportPeer?
    public var linkState: IAP2LinkState = .idle
    public var peerLinkParameters: IAP2SynchronizationPayload?
    public var linkStatistics = IAP2LinkStatistics()
    public var identification: IdentificationState = .waiting
    public var authentication: AuthenticationState = .waiting
    public var stage: BootstrapStage = .stopped
    public var counters = WirelessCarPlayCounters()
    /// Timeouts that fired on the current link.
    public var timeouts: [WirelessCarPlayTimeout] = []
    public var lastError: String?
    public var configurationProblems: [String] = []
    /// Bluetooth address put into 0x1D01 and where it came from.
    public var identificationBluetoothAddress: String?
    public var identificationBluetoothAddressSource: String?
    public var wirelessCarPlayAvailable: Bool?
    public var carPlayAvailability: CarPlayAvailability?
    public var phoneBluetoothAddress: String?
    public var phoneUSBTransportIdentifier: String?
    /// Control message IDs received on the current link, in order (bounded), to record real phone ordering.
    public var receivedMessageOrder: [UInt16] = []
    public var previousLink: WirelessCarPlayLinkOutcome?
    public init() {}
}

public struct WirelessCarPlayLogEntry: Equatable, Sendable, CustomStringConvertible {
    public enum Category: String, Sendable {
        case session, transport, link, identification, authentication, bootstrap, message, timeout, error
    }
    public var timestampMillis: Int64
    public var category: Category
    public var message: String

    public var description: String { "[\(timestampMillis)] \(category.rawValue): \(message)" }
}

public struct WirelessCarPlayTraceEntry: Equatable, Sendable {
    public var timestampMillis: Int64
    public var event: IAP2LinkTraceEvent
}

/// Notable happenings, for the app (e.g. to correlate with the AirPlay receiver).
public enum WirelessCarPlaySessionEvent: Equatable, Sendable {
    case linkUp(AccessoryTransportPeer)
    case linkDown(IAP2LinkDeathReason)
    case identificationAccepted
    case identificationRejected([UInt16])
    case authenticationSucceeded
    case authenticationFailed(String)
    case ready
    case wifiConfigurationSent(postTransport: Bool)
    case startSessionSent(count: Int)
    /// 0x4300 arrived while `holdsStartSession` was set; no 0x4301 was sent.
    case startSessionHeld
    case wirelessCarPlayAvailability(Bool)
    case deviceTransportIdentifiers(bluetooth: String?, usb: String?)
    case timeout(WirelessCarPlayTimeout)
    /// A control message the session does not handle; never answered.
    case unhandledMessage(IAP2ControlFrame)
    case otherSessionData(session: UInt8, length: Int)
}
