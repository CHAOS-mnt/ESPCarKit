// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Dispatch

/// Cancellation handle for scheduled work.
public final class SessionScheduledWork {
    private var cancelHandler: (() -> Void)?
    public private(set) var isCancelled = false
    public init(cancel: @escaping () -> Void) { cancelHandler = cancel }
    public func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        cancelHandler?()
        cancelHandler = nil
    }
}

/// Clock + one-shot timers for the session, so that tests are deterministic.
public protocol SessionScheduler: AnyObject {
    /// Monotonic milliseconds.
    var now: Int64 { get }
    /// Calls `handler` once at or after `deadline` (monotonic ms), on the session's queue.
    func schedule(at deadline: Int64, _ handler: @escaping () -> Void) -> SessionScheduledWork
}

/// Production scheduler on a dispatch queue (use the transport's `callbackQueue`).
public final class DispatchSessionScheduler: SessionScheduler {
    public let queue: DispatchQueue

    public init(queue: DispatchQueue) { self.queue = queue }

    public var now: Int64 { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) }

    public func schedule(at deadline: Int64, _ handler: @escaping () -> Void) -> SessionScheduledWork {
        let item = DispatchWorkItem(block: handler)
        let current = now
        let delay = deadline > current ? deadline.saturatingAdding(-current) : 0
        queue.asyncAfter(deadline: .now() + .milliseconds(Int(min(delay, Int64(Int32.max)))), execute: item)
        return SessionScheduledWork { item.cancel() }
    }
}

/// Deterministic scheduler for tests: time only moves when `advance` is called; due work runs synchronously
/// in deadline order (ties in scheduling order).
public final class ManualSessionScheduler: SessionScheduler {
    private struct Item {
        var id: Int
        var deadline: Int64
        var handler: () -> Void
        var work: SessionScheduledWork
    }

    public private(set) var now: Int64
    private var items: [Item] = []
    private var nextID = 0

    public init(now: Int64 = 0) { self.now = now }

    public func schedule(at deadline: Int64, _ handler: @escaping () -> Void) -> SessionScheduledWork {
        nextID += 1
        let id = nextID
        let work = SessionScheduledWork { [weak self] in self?.items.removeAll { $0.id == id } }
        items.append(Item(id: id, deadline: deadline, handler: handler, work: work))
        return work
    }

    /// Earliest pending deadline.
    public var nextDeadline: Int64? { items.map(\.deadline).min() }
    public var pendingCount: Int { items.count }

    /// Runs everything due up to `time`, then sets `now = time`.
    public func advance(to time: Int64) {
        while let index = items.indices.min(by: { (items[$0].deadline, items[$0].id) < (items[$1].deadline, items[$1].id) }),
              items[index].deadline <= time {
            let item = items.remove(at: index)
            now = max(now, item.deadline)
            item.handler()
        }
        now = max(now, time)
    }

    public func advance(by milliseconds: Int64) { advance(to: now + milliseconds) }
}
