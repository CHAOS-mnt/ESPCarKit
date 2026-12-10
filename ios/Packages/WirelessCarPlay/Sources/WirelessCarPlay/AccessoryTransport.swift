// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Identity of one byte-stream session (one RFCOMM connection) and what is known about its endpoints.
public struct AccessoryTransportPeer: Equatable, Sendable {
    public var sessionID: UInt16
    /// Remote (iPhone) Bluetooth address "AA:BB:CC:DD:EE:FF", if known.
    public var remoteAddress: String?
    /// Local Bluetooth adapter address (the ESP32's BD_ADDR), if known.
    public var localAddress: String?
    /// Negotiated RFCOMM MTU; informational only.
    public var mtu: Int?

    public init(sessionID: UInt16, remoteAddress: String? = nil, localAddress: String? = nil, mtu: Int? = nil) {
        self.sessionID = sessionID
        self.remoteAddress = remoteAddress
        self.localAddress = localAddress
        self.mtu = mtu
    }
}

public enum AccessoryTransportCloseReason: Equatable, Sendable {
    /// Peer closed the channel.
    case remote
    /// We asked for it (disconnect / resetSession).
    case localRequest
    /// Underlying Bluetooth link dropped.
    case linkLost
    /// The carrier under the byte stream failed (e.g. TCP to the bridge).
    case transportLost
    case error(String)
}

public enum AccessoryTransportState: Equatable, Sendable {
    /// Not started.
    case idle
    /// Reaching the adapter.
    case connecting
    /// Adapter reachable, no byte-stream session.
    case ready
    /// Byte-stream session open.
    case open(AccessoryTransportPeer)
    /// Gave up; needs connect() again.
    case failed(String)
}

public enum AccessoryTransportEvent: Equatable, Sendable {
    case stateChanged(AccessoryTransportState)
    /// Always precedes `.data` of that session.
    case sessionOpened(AccessoryTransportPeer)
    /// Raw bytes, arbitrary chunking.
    case data(Data)
    case sessionClosed(AccessoryTransportPeer, AccessoryTransportCloseReason)
    /// Non-fatal diagnostic.
    case error(String)
}

/// A reliable, ordered byte stream to the phone's iAP2 endpoint plus its lifecycle.
/// Implementations: ESP32Transport (TCP bridge), MockTransport (tests), legacy private-API transport.
/// All methods are called on, and all events delivered on, `callbackQueue`.
public protocol AccessoryTransport: AnyObject {
    var callbackQueue: DispatchQueue { get }
    var onEvent: ((AccessoryTransportEvent) -> Void)? { get set }
    var state: AccessoryTransportState { get }
    /// Start (and keep trying to maintain) the connection to the adapter and a byte-stream session.
    func connect()
    /// Tear everything down; no further events except the resulting close/state changes.
    func disconnect()
    /// Send bytes on the current session. Returns false (and sends nothing) if no session is open.
    @discardableResult func send(_ data: Data) -> Bool
    /// Close the current byte-stream session and let the transport establish a fresh one, keeping the adapter connection.
    func resetSession()
}
