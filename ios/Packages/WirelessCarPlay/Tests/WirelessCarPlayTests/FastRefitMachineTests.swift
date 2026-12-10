// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import WirelessCarPlay

/// Fit to Window's fast path (`FastRefitMachine`): stages, timeouts, exactly one fallback, cancel.
final class FastRefitMachineTests: XCTestCase {
    /// begin at t=100 and run up to the invitation.
    private func invited(_ configuration: FastRefitConfiguration = FastRefitConfiguration()) -> FastRefitMachine {
        var machine = FastRefitMachine(configuration: configuration)
        XCTAssertEqual(machine.begin(now: 100, linkProblem: nil), [.endAirPlaySession])
        XCTAssertEqual(machine.tick(now: 100 + configuration.pauseSeconds), [.restartReceiver])
        XCTAssertEqual(machine.receiverListening(now: 101.05), [.sendInvitation])
        XCTAssertEqual(machine.invitationSent(now: 101.06), [])
        XCTAssertEqual(machine.stage, .waitingForControlConnection)
        return machine
    }

    func testDefaults() {
        let configuration = FastRefitConfiguration()
        XCTAssertEqual(FastRefitConfiguration.defaultPauseSeconds, 0.3, "300 ms")
        XCTAssertEqual(configuration.pauseSeconds, FastRefitConfiguration.defaultPauseSeconds)
        XCTAssertEqual(configuration.controlConnectionTimeout, 8)
        XCTAssertEqual(configuration.firstFrameTimeout, 15)
    }

    func testHappyPath() {
        var machine = FastRefitMachine()
        let pauseEnd = 100 + FastRefitConfiguration.defaultPauseSeconds   // 100.3
        XCTAssertEqual(machine.stage, .idle)
        XCTAssertNil(machine.nextDeadline)
        XCTAssertEqual(machine.begin(now: 100, linkProblem: nil), [.endAirPlaySession])
        XCTAssertEqual(machine.stage, .endingAirPlay)
        XCTAssertTrue(machine.isActive)
        XCTAssertTrue(machine.dropsVideo, "frames queued by the old session are dropped")
        XCTAssertEqual(machine.nextDeadline!, 100.3, accuracy: 1e-9)

        XCTAssertEqual(machine.tick(now: 100.2), [], "the pause is not over")
        XCTAssertEqual(machine.controlClosed(remaining: 0, now: 100.05), [], "the old session's close is expected")
        XCTAssertEqual(machine.controlConnected(now: 100.1), [], "no connection can be the new one yet")
        XCTAssertEqual(machine.stage, .endingAirPlay)

        XCTAssertEqual(machine.tick(now: pauseEnd), [.restartReceiver])
        XCTAssertEqual(machine.stage, .restartingReceiver)
        XCTAssertTrue(machine.dropsVideo)
        XCTAssertEqual(machine.nextDeadline!, 108.3, accuracy: 1e-9, "the receiver must listen within the connection timeout")

        XCTAssertEqual(machine.receiverListening(now: 100.32), [.sendInvitation])
        XCTAssertEqual(machine.invitationSent(now: 100.33), [])
        XCTAssertEqual(machine.stage, .waitingForControlConnection)
        XCTAssertFalse(machine.dropsVideo)
        XCTAssertEqual(machine.nextDeadline!, 108.33, accuracy: 1e-9)

        XCTAssertEqual(machine.controlConnected(now: 102), [])
        XCTAssertEqual(machine.stage, .waitingForFirstFrame)
        XCTAssertEqual(machine.nextDeadline, 117)

        let actions = machine.videoFrame(now: 102.5)
        XCTAssertEqual(actions, [.finish(seconds: 2.5)])
        XCTAssertEqual(machine.stage, .finished)
        XCTAssertFalse(machine.isActive)
        XCTAssertNil(machine.nextDeadline)
        XCTAssertEqual(machine.elapsed(now: 103), 3)
    }

    func testUnusableLinkFallsBackBeforeAnythingIsTornDown() {
        var machine = FastRefitMachine()
        let actions = machine.begin(now: 5, linkProblem: "no RFCOMM session with the iPhone")
        XCTAssertEqual(actions, [.fallBack(.linkNotUsable("no RFCOMM session with the iPhone"))])
        XCTAssertFalse(actions.contains(.endAirPlaySession))
        XCTAssertFalse(machine.isActive)
        XCTAssertNil(machine.nextDeadline)
    }

    /// Also where a phone that ignores an invitation sent too soon after the (default, 0.3 s) pause ends up.
    func testNoControlConnectionFallsBackOnceWithTheLoggedText() {
        var machine = invited()
        XCTAssertEqual(machine.tick(now: 109.0), [], "8 s not over yet")
        let actions = machine.tick(now: 109.1)
        XCTAssertEqual(actions, [.fallBack(.noControlConnection(seconds: 8))])
        XCTAssertEqual(FastRefitFallbackReason.noControlConnection(seconds: 8).description, "no connection after 8 s")
        // Exactly once: every later input is ignored.
        XCTAssertNil(machine.nextDeadline)
        XCTAssertEqual(machine.tick(now: 500), [])
        XCTAssertEqual(machine.controlConnected(now: 500), [])
        XCTAssertEqual(machine.videoFrame(now: 500), [])
        XCTAssertEqual(machine.receiverFailed(now: 500), [])
        XCTAssertEqual(machine.controlClosed(remaining: 0, now: 500), [])
        XCTAssertFalse(machine.cancel(), "nothing to cancel after the fallback")
        XCTAssertEqual(machine.begin(now: 500, linkProblem: nil), [], "never restarts itself")
    }

    func testReceiverNotListeningFallsBack() {
        var machine = FastRefitMachine()
        _ = machine.begin(now: 0, linkProblem: nil)
        XCTAssertEqual(machine.tick(now: 1), [.restartReceiver])
        XCTAssertEqual(machine.tick(now: 9), [.fallBack(.receiverNotListening(seconds: 8))])
    }

    func testInvitationFailureFallsBack() {
        var machine = FastRefitMachine()
        _ = machine.begin(now: 0, linkProblem: nil)
        _ = machine.tick(now: 1)
        XCTAssertEqual(machine.receiverListening(now: 1.1), [.sendInvitation])
        XCTAssertEqual(machine.invitationFailed("iAP2 link dead(endOfStream)", now: 1.1),
                       [.fallBack(.invitationNotSent("iAP2 link dead(endOfStream)"))])
        XCTAssertEqual(machine.invitationSent(now: 1.2), [])
    }

    func testReceiverFailureFallsBackInEveryActiveStage() {
        var ending = FastRefitMachine()
        _ = ending.begin(now: 0, linkProblem: nil)
        XCTAssertEqual(ending.receiverFailed(now: 0.5), [.fallBack(.receiverFailed)])

        var waiting = invited()
        XCTAssertEqual(waiting.receiverFailed(now: 102), [.fallBack(.receiverFailed)])

        var idle = FastRefitMachine()
        XCTAssertEqual(idle.receiverFailed(now: 0), [], "not active")
    }

    func testControlConnectionClosingBeforeVideoFallsBackOnlyWhenNoneIsLeft() {
        var machine = invited()
        _ = machine.controlConnected(now: 102)
        XCTAssertEqual(machine.controlClosed(remaining: 1, now: 102.5), [], "another connection is still open")
        XCTAssertEqual(machine.controlClosed(remaining: 0, now: 103), [.fallBack(.controlConnectionClosed)])
    }

    func testNoFirstFrameFallsBack() {
        var machine = invited()
        _ = machine.controlConnected(now: 102)
        XCTAssertEqual(machine.tick(now: 116.9), [])
        XCTAssertEqual(machine.tick(now: 117), [.fallBack(.noFirstFrame(seconds: 15))])
    }

    func testVideoWithoutAReportedConnectionStillFinishes() {
        var machine = invited()
        XCTAssertEqual(machine.videoFrame(now: 102), [.finish(seconds: 2)])
    }

    func testConnectionBeforeTheInvitationIsAccepted() {
        // The phone could reconnect to the new listener by itself (Bonjour) before the 0x4301 goes out.
        var machine = FastRefitMachine()
        _ = machine.begin(now: 0, linkProblem: nil)
        _ = machine.tick(now: 1)
        XCTAssertEqual(machine.controlConnected(now: 1.1), [])
        XCTAssertEqual(machine.stage, .waitingForFirstFrame)
        XCTAssertEqual(machine.receiverListening(now: 1.2), [], "no invitation once connected")
        XCTAssertEqual(machine.videoFrame(now: 1.5), [.finish(seconds: 1.5)])
    }

    func testCancelAtEveryStageLeavesNothingToDo() {
        var stages: [FastRefitMachine] = []
        var m = FastRefitMachine()
        _ = m.begin(now: 0, linkProblem: nil); stages.append(m)          // ending
        _ = m.tick(now: 1); stages.append(m)                              // restarting
        _ = m.receiverListening(now: 1.1); _ = m.invitationSent(now: 1.1); stages.append(m)   // waiting for connection
        _ = m.controlConnected(now: 2); stages.append(m)                  // waiting for frame
        XCTAssertEqual(stages.map(\.stage), [.endingAirPlay, .restartingReceiver, .waitingForControlConnection,
                                             .waitingForFirstFrame])
        for var machine in stages {
            XCTAssertTrue(machine.cancel())
            XCTAssertEqual(machine.stage, .cancelled)
            XCTAssertFalse(machine.isActive)
            XCTAssertFalse(machine.dropsVideo)
            XCTAssertNil(machine.nextDeadline)
            XCTAssertEqual(machine.tick(now: 1000), [])
            XCTAssertEqual(machine.videoFrame(now: 1000), [])
            XCTAssertEqual(machine.receiverFailed(now: 1000), [])
            XCTAssertEqual(machine.controlClosed(remaining: 0, now: 1000), [])
            XCTAssertFalse(machine.cancel())
        }
        var idle = FastRefitMachine()
        XCTAssertFalse(idle.cancel())
    }

    func testCustomTimingIsClampedAndUsed() {
        let configuration = FastRefitConfiguration(pauseSeconds: -1, controlConnectionTimeout: 3, firstFrameTimeout: 4)
        XCTAssertEqual(configuration.pauseSeconds, 0)
        var machine = FastRefitMachine(configuration: configuration)
        _ = machine.begin(now: 10, linkProblem: nil)
        XCTAssertEqual(machine.tick(now: 10), [.restartReceiver], "no pause")
        _ = machine.receiverListening(now: 10); _ = machine.invitationSent(now: 10)
        XCTAssertEqual(machine.tick(now: 13), [.fallBack(.noControlConnection(seconds: 3))])
    }
}
