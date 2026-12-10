// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import ESPBridge
import AppLocalization
@testable import DeviceModel

final class DeviceCardLogicTests: XCTestCase {
    private let phone = BDAddr(string: "AA:BB:CC:DD:EE:01")!
    private let other = BDAddr(string: "AA:BB:CC:DD:EE:02")!

    private func paired(_ change: (inout DeviceStatusInput) -> Void = { _ in }) -> DeviceStatusInput {
        var s = DeviceStatusInput()
        s.bridgeKeyStored = true
        change(&s)
        return s
    }

    private func session(_ change: (inout DeviceStatusInput) -> Void = { _ in }) -> DeviceStatusInput {
        paired {
            $0.receiverRunning = true
            $0.sessionPhone = phone
            change(&$0)
        }
    }

    // MARK: ESP32 card

    func testNoKeyShowsThePlaceholder() {
        XCTAssertNil(DeviceCardLogic.bridgeCard(DeviceStatusInput()))
        XCTAssertEqual(DeviceCardLogic.phoneCard(address: phone, DeviceStatusInput()).connection, .unavailable)
        XCTAssertEqual(DeviceCardLogic.phoneCard(address: phone, DeviceStatusInput()).action, .connect(enabled: false))
    }

    /// After Forget This Bridge the input has no key, but may still carry what the last link left behind (a rejected key,
    /// a failure, a phone hint, an idle link that has not refreshed yet): one Forget must still give the placeholder and
    /// a disabled iPhone side, without Pair Again or a bond repair.
    func testForgottenBridgeIsAPlaceholderWhateverTheLinkLeftBehind() {
        var s = DeviceStatusInput()
        s.bridgeKeyRejected = true
        s.bridgeLink = .failed("closed by the app")
        s.phoneHint = "Link key mismatch"; s.phoneHintAddress = phone; s.phoneHintSuggestsDeletingBond = true
        XCTAssertFalse(s.bridgePaired)
        XCTAssertNil(DeviceCardLogic.bridgeCard(s))
        let card = DeviceCardLogic.phoneCard(address: phone, s)
        XCTAssertEqual(card.connection, .unavailable)
        XCTAssertEqual(card.action, .connect(enabled: false))
        XCTAssertEqual(card.detail, DeviceCardLogic.pairBridgeFirstText)
        XCTAssertFalse(card.canRepair)
        XCTAssertFalse(card.offersBondRepair)
        XCTAssertTrue(card.canDelete)
    }

    func testUnreadableKeychainCountsAsPairedWithAHint() {
        var s = DeviceStatusInput()
        s.keychainUnreadable = true
        let card = DeviceCardLogic.bridgeCard(s)
        XCTAssertEqual(card?.indicator, .attention)
        XCTAssertEqual(card?.hint, DeviceCardLogic.keychainUnreadableText)
    }

    func testBridgeLinkStates() {
        // Idle is normal: no state line, no hint (nothing that looks like a problem).
        XCTAssertNil(DeviceCardLogic.bridgeCard(paired())?.stateText)
        XCTAssertNil(DeviceCardLogic.bridgeCard(paired())?.hint)
        XCTAssertEqual(DeviceCardLogic.bridgeCard(paired())?.indicator, .idle)
        XCTAssertEqual(DeviceCardLogic.bridgeCard(paired { $0.bridgeLink = .connecting(reconnecting: false) })?.stateText,
                       "Connecting…")
        XCTAssertEqual(DeviceCardLogic.bridgeCard(paired { $0.bridgeLink = .connecting(reconnecting: true) })?.stateText,
                       "Reconnecting…")
        XCTAssertEqual(DeviceCardLogic.bridgeCard(paired { $0.bridgeLink = .ready })?.indicator, .good)
        let failed = DeviceCardLogic.bridgeCard(paired { $0.bridgeLink = .failed("PSK required") })
        XCTAssertEqual(failed?.indicator, .attention)
        XCTAssertEqual(failed?.hint, "PSK required")
        XCTAssertEqual(DeviceCardLogic.bridgeCard(paired { $0.bridgePairing = true })?.stateText, "Pairing…")
    }

    /// The bridge is not found (switched off, out of range) while the app keeps looking: a calm line, no dot, no
    /// spinner, no hint — not an alarm. A Connect meanwhile waits on the first step.
    func testSearchingForTheBridgeIsCalm() {
        let card = DeviceCardLogic.bridgeCard(paired { $0.bridgeLink = .searching })
        XCTAssertEqual(card, BridgeCardState(indicator: .idle, stateText: "Searching for the ESP32…", hint: nil))
        XCTAssertEqual(DeviceCardLogic.phoneCard(address: phone, paired { $0.bridgeLink = .searching }).action,
                       .connect(enabled: true))
        let connecting = DeviceCardLogic.phoneCard(address: phone, session { $0.bridgeLink = .searching })
        XCTAssertEqual(connecting.connection, .connecting(.connectingToBridge))
        XCTAssertNil(connecting.problem)
        // Problems that need the user still win.
        XCTAssertEqual(DeviceCardLogic.bridgeCard(paired {
            $0.bridgeLink = .searching; $0.bridgeBluetoothProblem = "Bluetooth is off."
        })?.indicator, .attention)
    }

    func testBluetoothProblemNeedsAttentionUnlessTheLinkIsUp() {
        let off = "Bluetooth is off on this iPad. Turn it on in Control Center."
        let card = DeviceCardLogic.bridgeCard(paired { $0.bridgeBluetoothProblem = off })
        XCTAssertEqual(card?.indicator, .attention)
        XCTAssertEqual(card?.stateText, DeviceCardLogic.bluetoothUnavailableText)
        XCTAssertEqual(card?.hint, off)
        XCTAssertEqual(DeviceCardLogic.bridgeCard(paired { $0.bridgeBluetoothProblem = off; $0.bridgeLink = .ready })?.indicator,
                       .good)
        // The connecting phone's card says why it does not get past the bridge.
        let session = DeviceCardLogic.phoneCard(address: phone, session {
            $0.bridgeLink = .connecting(reconnecting: false); $0.bridgeBluetoothProblem = off
        })
        XCTAssertEqual(session.problem, off)
        // An idle phone card does not repeat it (the ESP32 card shows it).
        XCTAssertNil(DeviceCardLogic.phoneCard(address: phone, paired { $0.bridgeBluetoothProblem = off }).problem)
    }

    func testRejectedKeyAsksToPairAgain() {
        let s = paired { $0.bridgeKeyRejected = true }
        XCTAssertEqual(DeviceCardLogic.bridgeCard(s)?.hint, DeviceCardLogic.pairAgainText)
        let card = DeviceCardLogic.phoneCard(address: phone, s)
        XCTAssertEqual(card.connection, .unavailable)
        XCTAssertEqual(card.action, .connect(enabled: false))
    }

    /// §4.6 (mandatory): a bridge that does not support encrypted sessions is an attention state with the refusal's
    /// text (no automatic retry), until a link is ready again.
    func testUnsupportedBridgeIsAnAttentionState() {
        let text = "This bridge does not support encrypted sessions. Update the ESP32 firmware."
        let s = paired { $0.bridgeUnsupportedText = text; $0.bridgeLink = .failed(text) }
        let card = DeviceCardLogic.bridgeCard(s)
        XCTAssertEqual(card?.indicator, .attention)
        XCTAssertEqual(card?.stateText, DeviceCardLogic.bridgeUnsupportedStateText)
        XCTAssertEqual(card?.hint, text)
        XCTAssertEqual(DeviceCardLogic.bridgeCard(paired { $0.bridgeUnsupportedText = text; $0.bridgeLink = .ready })?.indicator,
                       .good)
        XCTAssertEqual(DeviceCardLogic.bridgeCard(paired { $0.bridgeUnsupportedText = text; $0.bridgePairing = true })?.indicator,
                       .busy, "pairing again shows the pairing")
    }

    /// Fit to Window's wait between its Disconnect and its Connect: the bridge link is down on purpose while the
    /// session's phone card shows Connect's first step with Cancel; the ESP32 card shows it as connecting, not idle, and
    /// the other phones stay locked as in any connecting state. Attention states still win.
    func testFitToWindowWaitShowsTheBridgeAsConnecting() {
        let wait = session { $0.connectPending = true }
        let bridge = DeviceCardLogic.bridgeCard(wait)
        XCTAssertEqual(bridge?.indicator, .busy)
        XCTAssertEqual(bridge?.stateText, "Connecting…")
        XCTAssertNil(bridge?.hint)
        let card = DeviceCardLogic.phoneCard(address: phone, wait)
        XCTAssertEqual(card.connection, .connecting(.connectingToBridge))
        XCTAssertEqual(card.action, .cancel)
        let otherCard = DeviceCardLogic.phoneCard(address: other, wait)
        XCTAssertEqual(otherCard.action, .connect(enabled: false))
        XCTAssertFalse(otherCard.canDelete)
        XCTAssertFalse(otherCard.canRepair)
        // Without the wait an idle link is the normal, quiet state; a problem during the wait is still shown.
        XCTAssertEqual(DeviceCardLogic.bridgeCard(session())?.indicator, .idle)
        let off = "Bluetooth is off on this iPad. Turn it on in Control Center."
        XCTAssertEqual(DeviceCardLogic.bridgeCard(session { $0.connectPending = true; $0.bridgeBluetoothProblem = off })?
            .indicator, .attention)
        XCTAssertEqual(DeviceCardLogic.bridgeCard(session { $0.connectPending = true; $0.bridgeLink = .ready })?.indicator,
                       .good)
    }

    // MARK: Connect progress

    func testConnectStepsInOrder() {
        func step(_ s: DeviceStatusInput) -> PhoneConnection { DeviceCardLogic.phoneCard(address: phone, s).connection }
        XCTAssertEqual(step(session { $0.bridgeLink = .connecting(reconnecting: false) }), .connecting(.connectingToBridge))
        XCTAssertEqual(step(session { $0.bridgeLink = .ready; $0.bootstrap = .waiting }), .connecting(.reachingPhone))
        XCTAssertEqual(step(session { $0.bridgeLink = .ready; $0.phoneLink = .open(phone); $0.bootstrap = .linking }),
                       .connecting(.inviting))
        XCTAssertEqual(step(session { $0.bridgeLink = .ready; $0.phoneLink = .open(phone); $0.bootstrap = .invited }),
                       .connecting(.startingCarPlay))
        // The phone switched Bluetooth off for CarPlay: the control connection still says "starting".
        XCTAssertEqual(step(session { $0.bridgeLink = .ready; $0.controlConnections = 1 }), .connecting(.startingCarPlay))
        XCTAssertEqual(step(session { $0.controlConnections = 1; $0.videoFrames = 3 }), .connected)
    }

    func testSessionCardOffersCancelAndShowsTheStep() {
        let card = DeviceCardLogic.phoneCard(address: phone, session { $0.bridgeLink = .ready })
        XCTAssertEqual(card.action, .cancel)
        XCTAssertEqual(card.detail, "Step 2 of 4 · Reaching iPhone")
        XCTAssertFalse(card.canDelete)
    }

    func testFailuresUseTheExistingTexts() {
        let hint = "iPhone rejected pairing. Unlock the iPhone and keep Settings > Bluetooth open, then retry."
        var card = DeviceCardLogic.phoneCard(address: phone, session {
            $0.bridgeLink = .ready; $0.phoneHint = hint; $0.phoneHintAddress = phone
        })
        XCTAssertEqual(card.problem, hint)
        card = DeviceCardLogic.phoneCard(address: phone, session { $0.bridgeLink = .failed("The bridge key is missing") })
        XCTAssertEqual(card.problem, "The bridge key is missing")
        card = DeviceCardLogic.phoneCard(address: phone, session { $0.bridgeLink = .ready; $0.bootstrap = .failed("auth 0xAA04") })
        XCTAssertEqual(card.problem, "auth 0xAA04")
    }

    func testAHintForAnotherPhoneIsNotShown() {
        let card = DeviceCardLogic.phoneCard(address: phone, paired {
            $0.phoneHint = "x"; $0.phoneHintAddress = other
        })
        XCTAssertNil(card.problem)
    }

    func testUnansweredInvitationShowsAHintOnTheSessionPhone() {
        let card = DeviceCardLogic.phoneCard(address: phone, session {
            $0.bridgeLink = .ready; $0.bootstrap = .invited; $0.invitationUnanswered = true
        })
        XCTAssertEqual(card.problem, DeviceCardLogic.invitationUnansweredText)
        XCTAssertTrue(card.problem?.hasPrefix("The iPhone got the invitation but has not connected over Wi-Fi.") == true)
        XCTAssertEqual(card.connection, .connecting(.startingCarPlay))   // the state line is unchanged
        XCTAssertEqual(card.action, .cancel)
        let quiet = DeviceCardLogic.phoneCard(address: phone, session { $0.bridgeLink = .ready; $0.bootstrap = .invited })
        XCTAssertNil(quiet.problem)
        let connected = DeviceCardLogic.phoneCard(address: phone, session {
            $0.bridgeLink = .ready; $0.bootstrap = .invited; $0.invitationUnanswered = true; $0.controlConnections = 1
        })
        XCTAssertNil(connected.problem)
        let linking = DeviceCardLogic.phoneCard(address: phone, session {
            $0.bridgeLink = .ready; $0.bootstrap = .linking; $0.invitationUnanswered = true
        })
        XCTAssertNil(linking.problem)
        let failed = DeviceCardLogic.phoneCard(address: phone, session {
            $0.bridgeLink = .ready; $0.bootstrap = .failed("Authentication failed"); $0.invitationUnanswered = true
        })
        XCTAssertEqual(failed.problem, "Authentication failed")
        let linkDown = DeviceCardLogic.phoneCard(address: phone, session {
            $0.bridgeLink = .failed("Bridge link lost"); $0.bootstrap = .invited; $0.invitationUnanswered = true
        })
        XCTAssertEqual(linkDown.problem, "Bridge link lost")
    }

    func testUnansweredInvitationHintInChinese() {
        AppLocalization.language = .simplifiedChinese
        defer { AppLocalization.language = .english }
        let card = DeviceCardLogic.phoneCard(address: phone, session {
            $0.bridgeLink = .ready; $0.bootstrap = .invited; $0.invitationUnanswered = true
        })
        XCTAssertTrue(card.problem?.hasPrefix("iPhone 已收到 CarPlay 请求，但还没有通过 Wi-Fi 连过来。") == true)
    }

    func testUnansweredInvitationHintIsNotShownOnOtherPhones() {
        let card = DeviceCardLogic.phoneCard(address: other, session { $0.bridgeLink = .ready; $0.bootstrap = .invited; $0.invitationUnanswered = true })
        XCTAssertNil(card.problem)
        let idle = DeviceCardLogic.phoneCard(address: phone, paired { $0.invitationUnanswered = true })
        XCTAssertNil(idle.problem)
    }

    func testPhoneHintOutranksTheUnansweredInvitationHint() {
        let card = DeviceCardLogic.phoneCard(address: phone, session {
            $0.bridgeLink = .ready; $0.bootstrap = .invited; $0.invitationUnanswered = true
            $0.phoneHint = "Link key mismatch"; $0.phoneHintAddress = phone
        })
        XCTAssertEqual(card.problem, "Link key mismatch")
    }

    func testLinkKeyMismatchOffersBondRepairForThatPhoneOnly() {
        let s = paired {
            $0.phoneHint = "Link key mismatch"; $0.phoneHintAddress = phone; $0.phoneHintSuggestsDeletingBond = true
        }
        XCTAssertTrue(DeviceCardLogic.phoneCard(address: phone, s).offersBondRepair)
        XCTAssertFalse(DeviceCardLogic.phoneCard(address: other, s).offersBondRepair)
        XCTAssertEqual(DeviceCardLogic.phoneCard(address: phone, s).problem, "Link key mismatch")
    }

    func testOtherPhonesWaitWhileOneIsConnecting() {
        let card = DeviceCardLogic.phoneCard(address: other, session())
        XCTAssertEqual(card.connection, .idle)
        XCTAssertEqual(card.action, .connect(enabled: false))
        XCTAssertEqual(card.detail, DeviceCardLogic.otherPhoneInUseText)
    }

    func testDeleteAndPairAgainAreUnavailableOnOtherCardsDuringASession() {
        // Connecting (no control connection yet) and running CarPlay alike.
        for s in [session { $0.bridgeLink = .ready }, session { $0.controlConnections = 1; $0.videoFrames = 3 }] {
            let card = DeviceCardLogic.phoneCard(address: other, s)
            XCTAssertFalse(card.canDelete)
            XCTAssertFalse(card.canRepair)
            XCTAssertFalse(card.offersBondRepair)
        }
        // Even when a link key mismatch is reported for that other phone.
        let mismatch = session {
            $0.bridgeLink = .ready
            $0.phoneHint = "Link key mismatch"; $0.phoneHintAddress = other; $0.phoneHintSuggestsDeletingBond = true
        }
        XCTAssertFalse(DeviceCardLogic.phoneCard(address: other, mismatch).offersBondRepair)
        XCTAssertFalse(DeviceCardLogic.phoneCard(address: other, mismatch).canRepair)
    }

    func testOtherCardsStayLockedDuringASessionWhateverTheBridgeKeyState() {
        let unpaired = session { $0.bridgeKeyStored = false }
        let rejected = session { $0.bridgeKeyRejected = true; $0.bridgeLink = .failed("closed") }
        for s in [unpaired, rejected] {
            let card = DeviceCardLogic.phoneCard(address: other, s)
            XCTAssertEqual(card.action, .connect(enabled: false))
            XCTAssertFalse(card.canDelete)
            XCTAssertFalse(card.canRepair)
            XCTAssertFalse(card.offersBondRepair)
        }
    }

    func testTheSessionPhoneCanRepairItsBondOnlyBeforeCarPlayStarts() {
        let mismatch: (inout DeviceStatusInput) -> Void = {
            $0.bridgeLink = .ready
            $0.phoneHint = "Link key mismatch"; $0.phoneHintAddress = self.phone; $0.phoneHintSuggestsDeletingBond = true
        }
        let connecting = DeviceCardLogic.phoneCard(address: phone, session(mismatch))
        XCTAssertTrue(connecting.canRepair)
        XCTAssertTrue(connecting.offersBondRepair)
        XCTAssertFalse(connecting.canDelete)
        let carPlay = DeviceCardLogic.phoneCard(address: phone, session { mismatch(&$0); $0.controlConnections = 1 })
        XCTAssertFalse(carPlay.canRepair)
        XCTAssertFalse(carPlay.offersBondRepair)
        XCTAssertFalse(carPlay.canDelete)
    }

    /// Fit to Window's fast path: the old AirPlay session has ended (no control connection, no video) and the phone is
    /// invited again over the kept link. The card shows Connect's progress, but Pair Again stays unavailable.
    func testPairAgainStaysUnavailableDuringAFastRefit() {
        let mismatch: (inout DeviceStatusInput) -> Void = {
            $0.bridgeLink = .ready
            $0.phoneLink = .open(self.phone)
            $0.phoneHint = "Link key mismatch"; $0.phoneHintAddress = self.phone; $0.phoneHintSuggestsDeletingBond = true
        }
        let refit = DeviceCardLogic.phoneCard(address: phone, session { mismatch(&$0); $0.fastRefitActive = true })
        XCTAssertEqual(refit.action, .cancel)
        XCTAssertFalse(refit.canRepair)
        XCTAssertFalse(refit.offersBondRepair)
        XCTAssertFalse(refit.canDelete)
        XCTAssertFalse(DeviceCardLogic.phoneCard(address: other, session { $0.fastRefitActive = true }).canRepair)
    }

    func testDeleteAndPairAgainWithoutASession() {
        let card = DeviceCardLogic.phoneCard(address: phone, paired())
        XCTAssertTrue(card.canDelete)
        XCTAssertTrue(card.canRepair)
        // No usable bridge: deleting the phone stays possible (its bond deletion is queued), Pair Again is not.
        let unpaired = DeviceCardLogic.phoneCard(address: phone, DeviceStatusInput())
        XCTAssertTrue(unpaired.canDelete)
        XCTAssertFalse(unpaired.canRepair)
        let rejected = DeviceCardLogic.phoneCard(address: phone, paired { $0.bridgeKeyRejected = true })
        XCTAssertTrue(rejected.canDelete)
        XCTAssertFalse(rejected.canRepair)
    }

    func testIdleBluetoothLinkIsMentioned() {
        XCTAssertEqual(DeviceCardLogic.phoneCard(address: phone, paired { $0.phoneLink = .open(phone) }).detail,
                       "Bluetooth connected")
        XCTAssertNil(DeviceCardLogic.phoneCard(address: other, paired { $0.phoneLink = .open(phone) }).detail)
        XCTAssertEqual(DeviceCardLogic.phoneCard(address: phone, paired()).action, .connect(enabled: true))
    }

    func testIdlePhoneCardHasNoStateLine() {
        let card = DeviceCardLogic.phoneCard(address: phone, paired())
        XCTAssertEqual(card.connection, .idle)
        XCTAssertNil(card.connection.title)
        XCTAssertNil(card.detail)
        XCTAssertNil(card.problem)
        XCTAssertEqual(PhoneConnection.unavailable.title, "Unavailable")
        XCTAssertEqual(PhoneConnection.connected.title, "Connected")
    }

    func testChineseTexts() {
        AppLocalization.language = .simplifiedChinese
        defer { AppLocalization.language = .english }
        let ready = DeviceCardLogic.bridgeCard(paired { $0.bridgeLink = .ready })
        XCTAssertEqual(ready?.stateText, "已连接")
        XCTAssertEqual(DeviceCardLogic.bridgeCard(paired { $0.bridgeLink = .searching })?.stateText, "正在搜索 ESP32…")
        XCTAssertEqual(DeviceCardLogic.bridgeCard(paired { $0.bridgeLink = .connecting(reconnecting: true) })?.stateText,
                       "正在重新连接…")
        XCTAssertEqual(DeviceCardLogic.bridgeCard(paired { $0.bridgeKeyRejected = true })?.hint, DeviceCardLogic.pairAgainText)
        XCTAssertEqual(DeviceCardLogic.pairAgainText, "桥接器不再接受此密钥，请重新配对。")
        let connecting = DeviceCardLogic.phoneCard(address: phone, session { $0.bridgeLink = .ready })
        XCTAssertEqual(connecting.connection.title, "正在连接…")
        XCTAssertEqual(connecting.detail, "第 2 步（共 4 步）· 正在通过蓝牙连接 iPhone")
        XCTAssertEqual(ConnectStep.inviting.title, "正在请求 CarPlay")
        XCTAssertEqual(DeviceCardLogic.phoneCard(address: other, session()).detail, "另一部 iPhone 正在使用 CarPlay。")
        let running = DeviceCardLogic.phoneCard(address: phone, session {
            $0.bridgeLink = .ready
            $0.controlConnections = 1
            $0.videoFrames = 10
        })
        XCTAssertEqual(running.detail, "CarPlay 正在运行")
        XCTAssertEqual(PhoneConnection.unavailable.title, "不可用")
    }
}

final class SessionStatisticsTests: XCTestCase {
    func testParsesTheAudioHealthLine() {
        let line = "Audio health (main): packets=1200, queued=180ms, underruns=2, late=1, overflow=0, rejected=3"
        XCTAssertEqual(AudioHealth.parse(line), AudioHealth(stream: "main", packets: 1200, queuedMilliseconds: 180,
                                                            underruns: 2, late: 1, overflow: 0, rejected: 3))
        let untagged = AudioHealth.parse("Audio health: packets=5, queued=40ms, underruns=0, late=0, overflow=0, rejected=0")
        XCTAssertNil(untagged?.stream)
        XCTAssertEqual(untagged?.queuedMilliseconds, 40)
        XCTAssertNil(AudioHealth.parse("Native AAC playback started: 48000 Hz"))
        XCTAssertNil(AudioHealth.parse("Audio health (main): nothing"))
    }

    func testFrameRateMeter() {
        var meter = FrameRateMeter(window: 3)
        XCTAssertNil(meter.add(count: 0, at: 0))
        XCTAssertEqual(meter.add(count: 30, at: 1)!, 30, accuracy: 0.001)
        XCTAssertEqual(meter.add(count: 90, at: 2)!, 45, accuracy: 0.001)
        _ = meter.add(count: 150, at: 3)
        XCTAssertEqual(meter.add(count: 210, at: 4.5)!, 48, accuracy: 0.001)   // (210 − 90) / 2.5: older samples left the window
        XCTAssertNil(meter.add(count: 5, at: 5))   // counter went back: restarted
    }

    func testBitRateFormat() {
        XCTAssertEqual(StatisticsFormat.bitRate(999_999), "999 kbit/s")
        XCTAssertEqual(StatisticsFormat.bitRate(1_000_000), "1.0 Mbit/s")
        XCTAssertEqual(StatisticsFormat.bitRate(8_450_000), "8.5 Mbit/s")
        XCTAssertEqual(StatisticsFormat.bitRate(0), "0 kbit/s")
        XCTAssertEqual(StatisticsFormat.bitRate(123_456), "123 kbit/s")
        XCTAssertEqual(StatisticsFormat.wholeMegabits(1_000_000), "1 Mbit/s")
        XCTAssertEqual(StatisticsFormat.wholeMegabits(10_000_000), "10 Mbit/s")
        XCTAssertEqual(StatisticsFormat.wholeMegabits(100_000_000), "100 Mbit/s")
        XCTAssertEqual(StatisticsFormat.wholeMegabits(140_000_000), "140 Mbit/s")
        XCTAssertEqual(StatisticsFormat.wholeMegabits(.nan), "—")
        XCTAssertEqual(StatisticsFormat.bitRate(9_950_000), "10.0 Mbit/s")
        XCTAssertEqual(StatisticsFormat.bitRate(1_049_999), "1.0 Mbit/s")
        XCTAssertEqual(StatisticsFormat.bitRate(-5), "0 kbit/s")
        XCTAssertEqual(StatisticsFormat.bitRate(.nan), "—")
        XCTAssertEqual(StatisticsFormat.bitRate(.infinity), "—")
    }

    func testFrameRateMeterGapLongerThanWindowRestarts() {
        var meter = FrameRateMeter(window: 3)
        XCTAssertNil(meter.add(count: 0, at: 0))
        XCTAssertEqual(meter.add(count: 30, at: 1)!, 30, accuracy: 0.001)
        XCTAssertNil(meter.add(count: 3000, at: 60))   // hidden for a minute: old samples dropped
        XCTAssertEqual(meter.add(count: 3030, at: 61)!, 30, accuracy: 0.001)   // from new data only
    }

    func testFrameRateMeterGapExactlyWindowKeepsSamples() {
        var meter = FrameRateMeter(window: 3)
        XCTAssertNil(meter.add(count: 0, at: 1))
        XCTAssertEqual(meter.add(count: 30, at: 4)!, 10, accuracy: 0.001)   // gap == window: not cleared
    }

    func testFrameRateMeterGapJustOverWindowClears() {
        var meter = FrameRateMeter(window: 3)
        XCTAssertNil(meter.add(count: 0, at: 1))
        XCTAssertNil(meter.add(count: 30, at: 4.01))   // gap > window: cleared, one sample only
    }

    func testFrameRateMeterOverBytes() {
        var meter = FrameRateMeter(window: 3)
        XCTAssertNil(meter.add(count: 0, at: 0))
        XCTAssertEqual(meter.add(count: 1_000_000, at: 1)! * 8, 8_000_000, accuracy: 0.001)   // 1 MB/s = 8 Mbit/s
        XCTAssertEqual(meter.add(count: 1_500_000, at: 2)! * 8, 6_000_000, accuracy: 0.001)   // 1.5 MB in 2 s
    }

    func testDurationFormat() {
        XCTAssertEqual(StatisticsFormat.duration(42.9), "0:42")
        XCTAssertEqual(StatisticsFormat.duration(723), "12:03")
        XCTAssertEqual(StatisticsFormat.duration(3723), "1:02:03")
        XCTAssertEqual(StatisticsFormat.duration(-1), "0:00")
    }
}
