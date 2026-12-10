// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Dispatch

/// Scriptable, deterministic `AccessoryTransport` for tests and an in-app self-test.
///
/// Events are delivered synchronously from the scripting call that causes them, so scripting methods must be
/// called on `callbackQueue` (a test that only uses one thread may treat that thread as the queue). There are
/// no timers. Event order: open = `.stateChanged(.open)` then `.sessionOpened`; close = `.sessionClosed` then
/// `.stateChanged(.ready)` (or `.failed` / `.connecting` for transport loss).
public final class MockTransport: AccessoryTransport {
    public enum Chunking: Equatable, Sendable {
        /// Deliver as one `.data` event.
        case whole
        /// Deliver in fixed-size pieces.
        case fixed(Int)
        /// Deliver in the given sizes, cycling.
        case sizes([Int])
    }

    public let callbackQueue: DispatchQueue
    public var onEvent: ((AccessoryTransportEvent) -> Void)?
    public private(set) var state: AccessoryTransportState = .idle

    /// `connect()` moves straight to `.ready` when true.
    public var becomesReadyOnConnect = true
    /// Peer used by `resetSession()` / `openSession()` when reopening automatically. Session IDs increment.
    public var reopensSessionOnReset = true
    public var nextPeerTemplate = AccessoryTransportPeer(sessionID: 1, remoteAddress: "11:22:33:44:55:66",
                                                         localAddress: "AA:BB:CC:DD:EE:01", mtu: 990)
    /// When set, `send` fails (returns false) even with an open session.
    public var failSends = false

    public private(set) var connectCount = 0
    public private(set) var disconnectCount = 0
    public private(set) var resetSessionCount = 0
    /// Every chunk passed to `send` while open, in order.
    public private(set) var sentChunks: [Data] = []
    private var unread = Data()
    private var sessionCounter: UInt16 = 0

    public init(callbackQueue: DispatchQueue = DispatchQueue(label: "WirelessCarPlay.MockTransport")) {
        self.callbackQueue = callbackQueue
    }

    public var currentPeer: AccessoryTransportPeer? {
        if case .open(let peer) = state { return peer }
        return nil
    }

    // MARK: AccessoryTransport

    public func connect() {
        connectCount += 1
        switch state {
        case .idle, .failed:
            setState(.connecting)
            if becomesReadyOnConnect { setState(.ready) }
        default:
            break
        }
    }

    public func disconnect() {
        disconnectCount += 1
        endSession(reason: .localRequest, newState: .idle)
    }

    @discardableResult
    public func send(_ data: Data) -> Bool {
        guard currentPeer != nil, !failSends else { return false }
        sentChunks.append(data)
        unread.append(data)
        return true
    }

    public func resetSession() {
        resetSessionCount += 1
        guard currentPeer != nil else { return }
        endSession(reason: .localRequest, newState: .ready)
        if reopensSessionOnReset { openSession() }
    }

    // MARK: Scripting

    /// Make the adapter reachable without opening a session.
    public func makeReady() { setState(.ready) }

    /// Opens a byte-stream session; with no argument a fresh peer with the next session ID is used.
    @discardableResult
    public func openSession(_ peer: AccessoryTransportPeer? = nil) -> AccessoryTransportPeer {
        endSession(reason: .remote, newState: .ready)
        sessionCounter += 1
        var opened = peer ?? nextPeerTemplate
        if peer == nil { opened.sessionID = nextPeerTemplate.sessionID &+ sessionCounter &- 1 }
        unread.removeAll()
        setState(.open(opened))
        emit(.sessionOpened(opened))
        return opened
    }

    /// Delivers inbound bytes from the phone with the requested chunking. Ignored when no session is open.
    public func inject(_ data: Data, chunking: Chunking = .whole) {
        guard currentPeer != nil, !data.isEmpty else { return }
        switch chunking {
        case .whole:
            emit(.data(data))
        case .fixed(let size):
            precondition(size > 0)
            var offset = 0
            let bytes = [UInt8](data)
            while offset < bytes.count, currentPeer != nil {
                let end = min(offset + size, bytes.count)
                emit(.data(Data(bytes[offset..<end])))
                offset = end
            }
        case .sizes(let sizes):
            precondition(!sizes.isEmpty && sizes.allSatisfy { $0 > 0 })
            var offset = 0
            var index = 0
            let bytes = [UInt8](data)
            while offset < bytes.count, currentPeer != nil {
                let end = min(offset + sizes[index % sizes.count], bytes.count)
                emit(.data(Data(bytes[offset..<end])))
                offset = end
                index += 1
            }
        }
    }

    /// Closes the current session as if the phone (or the link) ended it.
    public func closeSession(reason: AccessoryTransportCloseReason = .remote) {
        endSession(reason: reason, newState: .ready)
    }

    /// The carrier under the byte stream failed (e.g. TCP to the bridge dropped).
    public func simulateTransportLoss(_ message: String = "transport lost", giveUp: Bool = false) {
        endSession(reason: .transportLost, newState: giveUp ? .failed(message) : .connecting)
    }

    public func emitDiagnostic(_ message: String) { emit(.error(message)) }

    /// Returns and clears everything sent since the last call.
    public func takeOutbound() -> Data {
        defer { unread.removeAll() }
        return unread
    }

    // MARK: Private

    /// Closes the open session (if any): the state is updated first, then `.sessionClosed`, then `.stateChanged`.
    private func endSession(reason: AccessoryTransportCloseReason, newState: AccessoryTransportState) {
        guard let peer = currentPeer else {
            setState(newState)
            return
        }
        unread.removeAll()
        state = newState
        emit(.sessionClosed(peer, reason))
        emit(.stateChanged(newState))
    }

    private func setState(_ newState: AccessoryTransportState) {
        guard newState != state else { return }
        state = newState
        emit(.stateChanged(newState))
    }

    private func emit(_ event: AccessoryTransportEvent) { onEvent?(event) }
}
