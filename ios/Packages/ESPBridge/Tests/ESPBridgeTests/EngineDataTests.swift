// SPDX-License-Identifier: GPL-3.0-or-later
//
// DATA (§8.1, §8.2), heartbeat and dead-link detection (§9.2), send-side backpressure (§8.4).
import Foundation
import XCTest
@testable import ESPBridge

private func quietConfig(_ edit: (inout BridgeClientConfiguration) -> Void = { _ in }) -> BridgeClientConfiguration {
    var c = Harness.defaultConfig()
    c.heartbeatFallbackIdleTimeout = nil
    edit(&c)
    return c
}

private func openedFrame(_ sid: UInt16) -> BridgeMessage {
    .event(.rfcommOpened(RfcommOpenedEvent(sessionID: sid, address: Fixed.phone, channel: 1, direction: .incoming, mtu: 990)))
}

final class EngineDataTests: XCTestCase {
    func testSendSplitsAtMaxPayloadAndTagsSession() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0)
        m.receive(openedFrame(3))
        m.clear()
        let payload = Data((0..<10_000).map { UInt8(truncatingIfNeeded: $0 * 7) })
        XCTAssertEqual(m.engine.send(payload, now: 0), .accepted)
        let frames = m.written(.data)
        XCTAssertEqual(frames.map(\.payload.count), [4080, 4080, 1840], "§4.6: 4096 on the wire less the tag")
        XCTAssertTrue(frames.allSatisfy { $0.id == 3 })
        XCTAssertEqual(Data(frames.flatMap(\.payload)), payload)
        XCTAssertEqual(m.engine.counters.dataBytesSent, 10_000)
    }

    func testSendHonoursSmallerMaxPayload() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0, maxPayload: 1000)
        XCTAssertEqual(m.engine.maxPayload, 984, "the bridge's limit less the 16-byte tag")
        m.receive(openedFrame(1))
        m.engine.send(Data(count: 2500), now: 0)
        XCTAssertEqual(m.written(.data).map(\.payload.count), [984, 984, 532])
        // A bogus max_payload of 0 is treated as 1 (never an empty DATA frame); > 4096 is clamped (to 4080).
        let m2 = ManualLink(config: quietConfig())
        m2.handshake(idle: 0, maxPayload: 0xFFFF)
        XCTAssertEqual(m2.engine.maxPayload, 4080)
        let m3 = ManualLink(config: quietConfig())
        m3.handshake(idle: 0, maxPayload: 0)
        XCTAssertEqual(m3.engine.maxPayload, 1)
    }

    func testSendRefusedWithoutSessionOrLink() {
        let m = ManualLink(config: quietConfig())
        XCTAssertEqual(m.engine.send(Data([1]), now: 0), .rejected(.notReady))
        m.handshake(idle: 0)
        XCTAssertEqual(m.engine.send(Data([1]), now: 0), .rejected(.noSession))
        m.receive(openedFrame(2))
        XCTAssertEqual(m.engine.send(Data(), now: 0), .rejected(.empty))
        XCTAssertEqual(m.engine.counters.sendsRejected, 3)
        XCTAssertTrue(m.written(.data).isEmpty)
    }

    func testReceiveDeliversOnlyCurrentSession() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0)
        m.receive(.data(sessionID: 1, payload: Data([1, 2])))            // before any session
        m.receive(openedFrame(4))
        m.receive(.data(sessionID: 4, payload: Data([0xFF, 0x55])),
                  .data(sessionID: 3, payload: Data([9, 9, 9])),          // stale session
                  .data(sessionID: 4, payload: Data()),                   // empty: ignored
                  .data(sessionID: 4, payload: Data([0x02])))
        let delivered = m.events.compactMap { if case let .data(sid, d) = $0 { return (sid, d) } else { return nil } }
        XCTAssertEqual(delivered.map(\.0), [4, 4])
        XCTAssertEqual(delivered.flatMap(\.1), [0xFF, 0x55, 0x02])
        XCTAssertEqual(m.engine.counters.droppedDataFrames, 2)
        XCTAssertEqual(m.engine.counters.droppedDataBytes, 5)
        XCTAssertEqual(m.engine.counters.dataBytesReceived, 3)
        // sessionOpened precedes the session's data.
        let firstOpen = m.events.firstIndex { if case .sessionOpened = $0 { return true } else { return false } }!
        let firstData = m.events.firstIndex { if case .data = $0 { return true } else { return false } }!
        XCTAssertLessThan(firstOpen, firstData)
    }

    func testQueuedDataOfClosedSessionIsDiscarded() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0)
        m.autoComplete = false
        m.receive(openedFrame(1))
        m.engine.send(Data(count: 5 * 4080), now: 0)
        XCTAssertEqual(m.written(.data).count, 3, "one (coalesced, ≤ 16 KiB of sealed frames) write in flight")
        XCTAssertEqual(m.engine.dataBacklogBytes, 2 * 4080)
        m.receive(.event(.rfcommClosed(RfcommClosedEvent(sessionID: 1, reason: .remote))))
        XCTAssertEqual(m.engine.dataBacklogBytes, 0)
        XCTAssertEqual(m.engine.counters.discardedOutboundDataBytes, 2 * 4080)
        m.completeWrite()
        XCTAssertEqual(m.written(.data).count, 3, "nothing of the old session is written after its close")
    }
}

final class HeartbeatTests: XCTestCase {
    func testPingEveryThirdOfIdleTimeoutWhenIdle() {
        let h = Harness()
        h.connect()
        let readyAt = h.now
        h.advance(by: 16)
        let pings = h.timedFrames.filter { $0.1.type == .ping }
        XCTAssertEqual(pings.map { $0.0 - readyAt }, [5, 10, 15])
        XCTAssertEqual(h.engine.counters.pongsReceived, 3)
        XCTAssertEqual(h.engine.counters.lastPingRoundTrip, 0)
        XCTAssertEqual(h.engine.phase, .ready)
        XCTAssertTrue(pings.allSatisfy { $0.1.id != 0 && $0.1.payload.isEmpty })
    }

    func testNoPingWhileTrafficFlowsBothWays() {
        let h = Harness()
        h.connect()
        h.bridge.phoneConnectIn()
        h.pump()
        let start = h.now
        for _ in 0..<20 {
            XCTAssertTrue(h.engine.send(Data([1]), now: h.now).wasQueued)
            h.bridge.phoneSend([2])
            h.pump()
            h.advance(by: 1)
        }
        XCTAssertTrue(h.timedFrames.filter { $0.1.type == .ping && $0.0 >= start }.isEmpty)
        XCTAssertEqual(h.received[1], [UInt8](repeating: 2, count: 20))
    }

    func testBusySenderStillProbesASilentBridge() {
        // We send DATA every second (so no TX-idle PING), the Bridge sends nothing: RX-silence probes keep
        // the link verifiably alive instead of declaring it dead after 15 s.
        let h = Harness()
        h.connect()
        h.bridge.phoneConnectIn()
        h.pump()
        let start = h.now
        for _ in 0..<40 {
            h.engine.send(Data([1]), now: h.now)
            h.pump()
            h.advance(by: 1)
        }
        XCTAssertEqual(h.engine.phase, .ready)
        let pings = h.timedFrames.filter { $0.1.type == .ping && $0.0 >= start }.map { $0.0 - start }
        XCTAssertEqual(pings, [5, 10, 15, 20, 25, 30, 35, 40])
        XCTAssertEqual(h.bridge.phoneReceived.count, 40)
    }

    func testDeadLinkAfterIdleTimeoutWithoutAnyFrame() {
        var b = FakeBridge.Config()
        b.ignorePings = true
        let h = Harness(bridge: b)
        h.connect()
        let readyAt = h.now
        h.advance(by: 14.9)
        XCTAssertEqual(h.engine.phase, .ready)
        h.advance(by: 0.1)
        XCTAssertEqual(h.linkCloseReasons, [.deadLink(silentFor: 15)])
        XCTAssertEqual(h.now - readyAt, 15)
        XCTAssertTrue(h.linkCloseReasons[0].isRetryable)
    }

    func testAnyFrameCountsAsLiveness() {
        var b = FakeBridge.Config()
        b.ignorePings = true
        let h = Harness(bridge: b)
        h.connect()
        for _ in 0..<6 {
            h.advance(by: 10)
            h.bridge.send(.btState(BTStateEvent(btState: .working, flags: [.connectable], localAddress: Fixed.bridgeAddr,
                                                pairingRemainingSeconds: 0)))
            h.pump()
        }
        XCTAssertEqual(h.engine.phase, .ready)
        XCTAssertTrue(h.linkCloseReasons.isEmpty)
    }

    func testIdleTimeoutZeroUsesFallback() {
        var b = FakeBridge.Config()
        b.idleTimeout = 0
        var c = Harness.defaultConfig()
        c.heartbeatFallbackIdleTimeout = 15   // opt-in deviation from §9.2 (default nil)
        let h = Harness(config: c, bridge: b)
        h.connect()
        XCTAssertEqual(h.engine.effectiveIdleTimeout, 15)
        let start = h.now
        h.advance(by: 11)
        XCTAssertEqual(h.timedFrames.filter { $0.1.type == .ping }.map { $0.0 - start }, [5, 10])
    }

    func testIdleTimeoutZeroWithoutFallbackDisablesHeartbeat() {
        var b = FakeBridge.Config()
        b.idleTimeout = 0
        b.ignorePings = true
        var c = Harness.defaultConfig()
        c.heartbeatFallbackIdleTimeout = nil
        let h = Harness(config: c, bridge: b)
        h.connect()
        XCTAssertNil(h.engine.effectiveIdleTimeout)
        XCTAssertNil(h.engine.nextDeadline)
        h.advance(by: 120)
        XCTAssertTrue(h.sentFrames(ofType: .ping).isEmpty)
        XCTAssertEqual(h.engine.phase, .ready)
    }

    func testExplicitPing() {
        let h = Harness()
        h.connect()
        var echoed: Data?
        h.engine.ping(payload: Data("abcd".utf8), now: h.now) { echoed = try? $0.get() }
        h.pump()
        XCTAssertEqual(echoed, Data("abcd".utf8))
        XCTAssertEqual(h.sentFrames(ofType: .ping).last?.payload, Data("abcd".utf8))
    }

    func testUnansweredPingsDoNotPileUp() {
        var b = FakeBridge.Config()
        b.ignorePings = true
        var c = Harness.defaultConfig()
        c.deadLinkTimeout = 1000   // keep the link up despite missing PONGs
        let h = Harness(config: c, bridge: b)
        h.connect()
        for _ in 0..<12 {
            h.advance(by: 10)
            h.bridge.send(.btState(BTStateEvent(btState: .working, flags: [], localAddress: Fixed.bridgeAddr,
                                                pairingRemainingSeconds: 0)))
            h.pump()
        }
        XCTAssertLessThanOrEqual(h.engine.pendingRequestCount, 4, "a heartbeat PING lives at most idle_timeout")
        var r: Result<BridgeStatusBody, BridgeCommandError>?
        h.engine.getStatus(now: h.now) { r = $0 }
        h.pump()
        XCTAssertNotNil(try? r?.get(), "commands still get a request slot")
    }
}

final class BackpressureTests: XCTestCase {
    func testQueueHandsOutOneWriteAtATime() {
        var q = BridgeOutboundQueue()
        q.enqueueControl(BridgeFrame(type: .getStatus, id: 1))
        XCTAssertEqual(q.enqueueData(Data(count: 10), sessionID: 1, maxPayload: 4096), .accepted)
        let first = q.nextWrite()
        XCTAssertNotNil(first)
        XCTAssertEqual(first?.frames.map(\.type), [.getStatus, .data], "small frames coalesce into one write")
        XCTAssertTrue(q.writeInFlight)
        q.enqueueControl(BridgeFrame(type: .ping, id: 2))
        XCTAssertNil(q.nextWrite(), "nothing while a write is in flight")
        q.writeCompleted()
        XCTAssertEqual(q.nextWrite()?.frames.map(\.type), [.ping])
    }

    func testCoalescingIsBoundedButAlwaysMakesProgress() {
        var q = BridgeOutboundQueue(limits: .init(maxWriteBytes: 9000))
        _ = q.enqueueData(Data(count: 4096 * 5), sessionID: 1, maxPayload: 4096)
        var sizes: [Int] = []
        while let w = q.nextWrite() {
            sizes.append(w.bytes.count)
            q.writeCompleted()
        }
        XCTAssertEqual(sizes, [2 * 4104, 2 * 4104, 4104])
    }

    func testBoundedBacklogIsAllOrNothing() {
        let m = ManualLink(config: quietConfig {
            $0.queueLimits = .init(dataBacklogLimit: 10_000, dataHighWater: 6000, dataLowWater: 1000, maxWriteBytes: 4104)
        })
        m.handshake(idle: 0)
        m.autoComplete = false
        m.receive(openedFrame(1))
        XCTAssertEqual(m.engine.send(Data(count: 5000), now: 0), .accepted)
        _ = m.written                                                          // one 4080 frame (4104 sealed) in flight
        XCTAssertEqual(m.engine.dataBacklogBytes, 920)
        XCTAssertEqual(m.engine.send(Data(count: 6000), now: 0), .queuedAboveHighWater(backlogBytes: 6920))
        XCTAssertEqual(m.engine.send(Data(count: 3081), now: 0),
                       .rejected(.backlogFull(backlogBytes: 6920, limit: 10_000)))
        XCTAssertEqual(m.engine.dataBacklogBytes, 6920, "a rejected send queues nothing")
        XCTAssertEqual(m.engine.send(Data(count: 3080), now: 0), .queuedAboveHighWater(backlogBytes: 10_000))
    }

    func testSendWindowOpensOnceBelowLowWater() {
        let m = ManualLink(config: quietConfig {
            $0.queueLimits = .init(dataBacklogLimit: 100_000, dataHighWater: 8000, dataLowWater: 4096,
                                   maxWriteBytes: 4104)
        })
        m.handshake(idle: 0)
        m.autoComplete = false
        m.receive(openedFrame(1))
        guard case .queuedAboveHighWater = m.engine.send(Data(count: 20_000), now: 0) else { return XCTFail() }
        _ = m.written
        var opened = 0
        for _ in 0..<10 {
            m.completeWrite()
            opened = m.events.filter { $0 == .sendWindowOpened }.count
            if opened > 0 { break }
        }
        XCTAssertEqual(opened, 1)
        XCTAssertLessThanOrEqual(m.engine.dataBacklogBytes, 4096)
        while m.engine.writeInFlight { m.completeWrite() }
        XCTAssertEqual(m.events.filter { $0 == .sendWindowOpened }.count, 1)
    }

    func testControlFramesAreNotStarvedBehindData() {
        let m = ManualLink(config: quietConfig())
        m.handshake(idle: 0)
        m.autoComplete = false
        m.receive(openedFrame(1))
        m.engine.send(Data(count: 200 * 1024), now: 0)
        let before = m.written.count
        m.engine.getStatus(now: 0)
        m.engine.rfcommDisconnect(now: 0)
        // The write in flight is DATA; the very next write starts with the two commands.
        m.completeWrite()
        let next = Array(m.written.dropFirst(before))
        XCTAssertEqual(next.prefix(2).map(\.type), [.getStatus, .rfcommDisconnect])
        XCTAssertGreaterThan(m.engine.dataBacklogBytes, 100 * 1024, "most DATA is still queued behind them")
    }

    func testPingIsSentAfterStalledWriteCompletes() {
        // While the one write in flight is stuck (Bridge not reading, §8.4 head-of-line), no PINGs pile up;
        // once it completes the heartbeat resumes.
        let m = ManualLink()
        m.handshake(idle: 15)
        m.autoComplete = false
        m.receive(openedFrame(1))
        m.engine.send(Data(count: 100), now: 0)
        _ = m.written
        m.advance(to: 12)
        XCTAssertTrue(m.written(.ping).isEmpty)
        XCTAssertEqual(m.engine.phase, .ready)
        m.completeWrite()
        m.advance(to: 12.01)
        XCTAssertEqual(m.written(.ping).count, 1)
    }
}

final class LivenessRuleTests: XCTestCase {
    /// §8.4 / §9.2: no dead-link verdict while our own write is blocked; the window restarts when it completes.
    func testDeadLinkSuspendedWhileWriteInFlight() {
        let m = ManualLink()
        m.handshake(ready: ManualLink.status(sessionID: 1))
        m.autoComplete = false
        XCTAssertTrue(m.engine.send(Data(repeating: 0xAB, count: 100), now: m.now).wasQueued)
        m.flush()
        XCTAssertTrue(m.engine.writeInFlight)
        m.advance(by: 60)   // the Bridge stopped reading TCP and sends nothing
        XCTAssertEqual(m.engine.phase, .ready)
        XCTAssertNil(m.linkClosed)
        let completedAt = m.now
        m.autoComplete = true
        m.completeWrite()   // blocked write done: silence window restarts now
        m.advance(by: 14.9)
        XCTAssertEqual(m.engine.phase, .ready)
        m.advance(by: 0.1)
        XCTAssertEqual(m.linkClosed, .deadLink(silentFor: 15))
        XCTAssertEqual(m.now - completedAt, 15)
    }

    /// §9.2: idle_timeout_s = 0 → no heartbeat and no liveness rule (default configuration).
    func testNoHeartbeatOrDeadLinkWhenBridgeHasNoIdleTimeout() {
        let m = ManualLink()
        m.handshake(idle: 0)
        XCTAssertNil(m.engine.effectiveIdleTimeout)
        XCTAssertNil(m.engine.nextDeadline)
        m.advance(by: 300)
        XCTAssertEqual(m.engine.phase, .ready)
        XCTAssertTrue(m.written(.ping).isEmpty)
        // The deliberate deviation is still available.
        var c = Harness.defaultConfig()
        c.heartbeatFallbackIdleTimeout = 15
        let f = ManualLink(config: c)
        f.handshake(idle: 0)
        f.advance(by: 5)
        XCTAssertEqual(f.written(.ping).count, 1)
        f.advance(by: 10)
        XCTAssertEqual(f.linkClosed, .deadLink(silentFor: 15))
    }
}
