// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import ESPBridge
import AppLocalization
@testable import DeviceModel

final class BridgeDetailLogicTests: XCTestCase {
    private let phone = BDAddr(string: "AA:BB:CC:DD:EE:01")!
    private let old = BDAddr(string: "AA:BB:CC:DD:EE:02")!
    private let other = BDAddr(string: "11:22:33:44:55:66")!

    private func paired(_ change: (inout DeviceStatusInput) -> Void = { _ in }) -> DeviceStatusInput {
        var s = DeviceStatusInput()
        s.bridgeKeyStored = true
        change(&s)
        return s
    }

    // MARK: Header

    func testIdleHeaderHasNoStatusLineNeverNotConnected() {
        let header = BridgeDetailLogic.header(paired())
        XCTAssertNil(header.status)   // no "Connects over Bluetooth" line
        XCTAssertEqual(header.indicator, .idle)
        XCTAssertNil(header.hint)
        XCTAssertFalse(header.showsActivity)
    }

    func testHeaderFollowsTheCardStates() {
        XCTAssertEqual(BridgeDetailLogic.header(paired { $0.bridgeLink = .ready }).status, "Connected")
        let connecting = BridgeDetailLogic.header(paired { $0.bridgeLink = .connecting(reconnecting: false) })
        XCTAssertEqual(connecting.status, "Connecting…")
        XCTAssertTrue(connecting.showsActivity)
        let failed = BridgeDetailLogic.header(paired { $0.bridgeLink = .failed("The bridge could not be reached.") })
        XCTAssertEqual(failed.status, "Can't connect")
        XCTAssertEqual(failed.hint, "The bridge could not be reached.")
        XCTAssertEqual(failed.indicator, .attention)
    }

    func testProblemStatesTellTheUserWhatToDo() {
        let rejected = BridgeDetailLogic.header(paired { $0.bridgeKeyRejected = true })
        XCTAssertEqual(rejected.status, "Needs pairing again")
        XCTAssertEqual(rejected.hint, DeviceCardLogic.pairAgainText)

        let unsupported = BridgeDetailLogic.header(paired {
            $0.bridgeUnsupportedText = BridgeUnsupportedReason.noEncryption.description
        })
        XCTAssertEqual(unsupported.status, "Not supported")
        XCTAssertTrue(unsupported.hint?.contains("Update the ESP32 firmware") == true)

        let bluetooth = BridgeDetailLogic.header(paired { $0.bridgeBluetoothProblem = "Bluetooth is off on this iPad." })
        XCTAssertEqual(bluetooth.status, "Bluetooth unavailable")
        XCTAssertEqual(bluetooth.hint, "Bluetooth is off on this iPad.")
    }

    func testHeaderWhilePairingAgainShowsTheStep() {
        let header = BridgeDetailLogic.header(paired { $0.bridgePairing = true }, pairingStep: .waitingForPairingWindow)
        XCTAssertEqual(header.status, "Pairing…")
        XCTAssertEqual(header.hint, "Press the BOOT button on the ESP32 now.")
        XCTAssertTrue(header.showsActivity)
        let choosing = BridgeDetailLogic.header(paired { $0.bridgePairing = true }, pairingStep: .choosingBridge(count: 1))
        XCTAssertFalse(choosing.showsActivity, "waiting for the user, not for the bridge")
    }

    // MARK: Pairing sheet

    func testPairingSheetSteps() {
        let idle = BridgeDetailLogic.pairingStatus(.idle, bluetoothProblem: nil)
        XCTAssertEqual(idle.detail, BridgeDetailLogic.pairInstruction)
        XCTAssertEqual(idle.button, .pair)
        XCTAssertEqual(BridgeDetailLogic.pairingStatus(.waitingForPairingWindow, bluetoothProblem: nil).button, .cancel)
        XCTAssertEqual(BridgeDetailLogic.pairingStatus(.choosingBridge(count: 2), bluetoothProblem: nil).title,
                       "Choose the bridge to pair with.")
        let failed = BridgeDetailLogic.pairingStatus(.failed("No bridge with an open pairing window was found."),
                                                     bluetoothProblem: nil)
        XCTAssertEqual(failed.title, "Pairing failed")
        XCTAssertEqual(failed.detail, "No bridge with an open pairing window was found.")
        XCTAssertEqual(failed.button, .tryAgain)
        XCTAssertEqual(failed.button.title, "Try Again")
    }

    func testPairingWaitsForBluetoothWithGuidance() {
        let off = BridgeDetailLogic.pairingStatus(.waitingForBluetooth, bluetoothProblem: "Turn Bluetooth on.")
        XCTAssertEqual(off.title, "Bluetooth unavailable")
        XCTAssertEqual(off.detail, "Turn Bluetooth on.")
        XCTAssertEqual(off.indicator, .attention)
        XCTAssertEqual(BridgeDetailLogic.pairingStatus(.waitingForBluetooth, bluetoothProblem: nil).title,
                       "Waiting for Bluetooth…")
    }

    // MARK: Actions

    func testActions() {
        let idle = BridgeDetailLogic.actions(paired(), pairingActive: false, sessionActive: false)
        XCTAssertEqual(idle, BridgeDetailActions(pair: .pairAgain, pairEnabled: true, tryAgain: false, forgetEnabled: true,
                                                 forgetBlockedBySession: false))
        let failed = BridgeDetailLogic.actions(paired { $0.bridgeLink = .failed("x") }, pairingActive: false,
                                               sessionActive: false)
        XCTAssertTrue(failed.tryAgain)
        let pairing = BridgeDetailLogic.actions(paired { $0.bridgePairing = true }, pairingActive: true, sessionActive: false)
        XCTAssertEqual(pairing.pair, .cancelPairing)
        XCTAssertFalse(pairing.forgetEnabled)
        let session = BridgeDetailLogic.actions(paired { $0.bridgeLink = .failed("x") }, pairingActive: false,
                                                sessionActive: true)
        XCTAssertTrue(session.tryAgain, "the bridge link is not the session's (kept while the app is in the foreground)")
        XCTAssertFalse(session.forgetEnabled)
        XCTAssertTrue(session.forgetBlockedBySession)
        let rejected = BridgeDetailLogic.actions(paired { $0.bridgeKeyRejected = true; $0.bridgeLink = .failed("x") },
                                                 pairingActive: false, sessionActive: false)
        XCTAssertFalse(rejected.tryAgain, "a rejected key needs Pair Again, not another try")
        var keychain = DeviceStatusInput()
        keychain.keychainUnreadable = true
        XCTAssertTrue(BridgeDetailLogic.actions(keychain, pairingActive: false, sessionActive: false).tryAgain)
    }

    func testPairAgainIsUnavailableWhileASessionOwnsTheBridgeButCancelPairingStays() {
        let session = BridgeDetailLogic.actions(paired { $0.bridgeLink = .ready }, pairingActive: false, sessionActive: true)
        XCTAssertEqual(session.pair, .pairAgain)
        XCTAssertFalse(session.pairEnabled, "pairing would replace the bridge link the session uses")
        XCTAssertEqual(BridgeDetailLogic.pairUnavailableDuringSessionText,
                       "Not available while CarPlay is connecting or connected")

        XCTAssertTrue(BridgeDetailLogic.actions(paired(), pairingActive: false, sessionActive: false).pairEnabled)
        // A pairing that is running can always be cancelled, also once a session has started meanwhile.
        for (bridgePairing, pairingActive) in [(true, false), (false, true), (true, true)] {
            let pairing = BridgeDetailLogic.actions(paired { $0.bridgePairing = bridgePairing },
                                                    pairingActive: pairingActive, sessionActive: true)
            XCTAssertEqual(pairing.pair, .cancelPairing)
            XCTAssertTrue(pairing.pairEnabled)
        }
    }

    /// The screen only shows the link's state (it is kept up while the app is in the foreground); Try Again looks for a
    /// bridge that was not found right away instead of after the back-off, and is not offered while it is being reached.
    func testTryAgainWhileSearchingButNotWhileConnectingOrConnected() {
        XCTAssertTrue(BridgeDetailLogic.actions(paired { $0.bridgeLink = .searching }, pairingActive: false,
                                                sessionActive: false).tryAgain)
        XCTAssertTrue(BridgeDetailLogic.actions(paired { $0.bridgeLink = .searching }, pairingActive: false,
                                                sessionActive: true).tryAgain, "Connect may be waiting for the bridge")
        for link in [BridgeLinkState.ready, .connecting(reconnecting: false), .connecting(reconnecting: true)] {
            XCTAssertFalse(BridgeDetailLogic.actions(paired { $0.bridgeLink = link }, pairingActive: false,
                                                     sessionActive: false).tryAgain, "\(link)")
        }
        XCTAssertFalse(BridgeDetailLogic.actions(paired { $0.bridgeLink = .searching }, pairingActive: true,
                                                 sessionActive: false).tryAgain, "a pairing owns the connection")
    }

    func testSearchingHeaderIsCalm() {
        let header = BridgeDetailLogic.header(paired { $0.bridgeLink = .searching })
        XCTAssertEqual(header.status, "Searching for the ESP32…")
        XCTAssertEqual(header.indicator, .idle)
        XCTAssertNil(header.hint)
        XCTAssertFalse(header.showsActivity)
    }

    // MARK: Other paired devices

    func testOtherPairedDevicesLeaveOutTheIPhonesInTheListAndDuplicates() {
        let others = BridgeDetailLogic.otherPairedDevices(bonds: [old, phone, other, old], phones: [phone])
        XCTAssertEqual(others, [other, old].sorted())
        XCTAssertEqual(BridgeDetailLogic.otherPairedDevices(bonds: [phone], phones: [phone]), [])
    }

    func testOtherPairedDevicesLeaveOutPairingsQueuedForDeletion() {
        // `old` was deleted from the app; its bond is still on the bridge until the queued deletion runs.
        let others = BridgeDetailLogic.otherPairedDevices(bonds: [old, phone, other], phones: [phone], pendingDeletions: [old])
        XCTAssertEqual(others, [other])
        XCTAssertEqual(BridgeDetailLogic.otherPairedDevices(bonds: [old], phones: [], pendingDeletions: [old, other]), [])
    }

    // MARK: Diagnostics

    func testDiagnosticsOfAConnectedBridge() {
        var d = BridgeDiagnosticsInput()
        d.name = "ESPCarKit"
        d.bluetoothAddress = "24:0A:C4:00:00:01"
        d.rssi = -55
        d.firmwareVersion = "1.2.0"
        d.protocolVersions = "1…1"
        d.link = .ready
        d.keyStored = true
        d.storedPairings = 3
        d.bytesReceived = 12_345
        d.bytesSent = 512
        let sections = BridgeDetailLogic.diagnostics(d)
        XCTAssertEqual(sections.map(\.id), ["bridge", "counters"])
        let bridge = Dictionary(uniqueKeysWithValues: sections[0].rows.map { ($0.id, $0.value) })
        XCTAssertEqual(bridge["address"], "24:0A:C4:00:00:01")
        XCTAssertEqual(bridge["signal"], "Strong · -55 dBm")
        XCTAssertEqual(bridge["protocol"], "Version 1")
        XCTAssertEqual(bridge["connection"], "Connected")
        XCTAssertEqual(bridge["encryption"], "ChaCha20-Poly1305")
        XCTAssertEqual(bridge["key"], "Stored")
        XCTAssertEqual(bridge["pairings"], "3 of 16")
        let counters = Dictionary(uniqueKeysWithValues: sections[1].rows.map { ($0.id, $0.value) })
        XCTAssertEqual(counters["rx"], "12.3 KB")
        XCTAssertEqual(counters["tx"], "512 bytes")
    }

    func testDiagnosticsLeaveOutWhatIsNotKnownAndShowErrors() {
        var d = BridgeDiagnosticsInput()
        d.link = .failed("The bridge could not be reached.")
        d.unsupported = .noEncryption
        d.lastError = "The bridge could not be reached."
        d.skippedBridges = ["24:0A:C4:00:00:02"]
        let sections = BridgeDetailLogic.diagnostics(d)
        XCTAssertEqual(sections.map(\.id), ["bridge", "counters", "errors"])
        XCTAssertEqual(sections[0].rows.map(\.id), ["connection", "encryption", "key"])
        XCTAssertTrue(sections[0].rows[1].value.hasPrefix("Not supported"))
        XCTAssertEqual(sections[0].rows[2].value, "None")
        XCTAssertEqual(sections[2].rows.map(\.id), ["link", "skipped"])
    }

    func testDiagnosticsSessionSection() {
        var d = BridgeDiagnosticsInput()
        d.sessionRunning = true
        d.phoneLink = .open(phone)
        d.setupStage = "Invitation sent"
        d.recovery = "paused: AirPlay active"
        d.controlConnections = 1
        d.videoFrames = 240
        let session = BridgeDetailLogic.diagnostics(d).first { $0.id == "session" }
        XCTAssertEqual(session?.rows.map(\.value),
                       ["Connected · AA:BB:CC:DD:EE:01", "Invitation sent", "paused: AirPlay active", "1 connection · 240 frames"])
        d.bluetoothOffDuringCarPlay = true
        XCTAssertEqual(BridgeDetailLogic.diagnostics(d).first { $0.id == "session" }?.rows.first?.value,
                       "Off during CarPlay (iPhone's request)")

        d.phoneAutoConnect = "no target"
        d.invitation = "StartSession sent 20 s ago; NO RTSP control connection from the phone"
        d.receiverPort = 7000
        d.bonjour = "published"
        d.media = "streaming"
        let rows = BridgeDetailLogic.diagnostics(d).first { $0.id == "session" }?.rows ?? []
        XCTAssertEqual(rows.map(\.id), ["phone", "auto", "setup", "invitation", "recovery", "receiver", "airplay", "media"])
        XCTAssertEqual(rows.first { $0.id == "receiver" }?.value, "Port 7000 · Bonjour published")
        XCTAssertNil(BridgeDetailLogic.diagnostics(BridgeDiagnosticsInput()).first { $0.id == "session" },
                     "no session section without a session")
    }

    func testKeychainProblemIsNamedWithoutTheKey() {
        var d = BridgeDiagnosticsInput()
        d.keychainUnreadable = true
        d.keychainError = "Keychain error -25308"
        XCTAssertEqual(BridgeDetailLogic.keyDescription(d), "Can't be read from the Keychain right now (Keychain error -25308)")
    }

    func testRowIdentifiersAreUniquePerSection() {
        var d = BridgeDiagnosticsInput()
        d.name = "n"; d.bluetoothAddress = "a"; d.rssi = -80; d.firmwareVersion = "f"; d.protocolVersions = "1…2"
        d.storedPairings = 1; d.sessionRunning = true; d.setupStage = "s"; d.recovery = "r"; d.phoneAutoConnect = "a"
        d.invitation = "i"; d.receiverPort = 7000; d.bonjour = "b"; d.media = "m"
        d.lastError = "e"; d.lastBridgeError = "b"; d.lastAttemptProblem = "p"; d.setupError = "x"; d.skippedBridges = ["k"]
        for section in BridgeDetailLogic.diagnostics(d) {
            XCTAssertEqual(Set(section.rows.map(\.id)).count, section.rows.count, section.id)
        }
    }

    func testFormatting() {
        XCTAssertEqual(BridgeDetailLogic.protocolDescription("1…2"), "Versions 1–2")
        XCTAssertEqual(BridgeDetailLogic.protocolDescription("2"), "2")
        XCTAssertNil(BridgeDetailLogic.protocolDescription(""))
        XCTAssertEqual(BridgeDetailLogic.byteCount(999), "999 bytes")
        XCTAssertEqual(BridgeDetailLogic.byteCount(4_500_000), "4.5 MB")
        var d = BridgeDiagnosticsInput()
        d.keyStored = true
        d.keyPairedAt = Date(timeIntervalSince1970: 0)
        d.keyRejected = true
        let key = BridgeDetailLogic.keyDescription(d)
        XCTAssertTrue(key.hasPrefix("Paired on "))
        XCTAssertTrue(key.hasSuffix(" · rejected by the ESP32"))
        d.link = .connecting(reconnecting: true)
        d.reconnectAttempts = 2
        XCTAssertEqual(BridgeDetailLogic.connectionDescription(d), "Reconnecting (attempt 2)")
    }

    // MARK: Interface language (§9c)

    func testChineseHeaderPairingAndDiagnostics() {
        AppLocalization.language = .simplifiedChinese
        defer { AppLocalization.language = .english }
        XCTAssertNil(BridgeDetailLogic.header(paired()).status)
        XCTAssertEqual(BridgeDetailLogic.header(paired { $0.bridgeLink = .ready }).status, "已连接")
        XCTAssertEqual(BridgeDetailLogic.header(DeviceStatusInput()).status, "未配对")
        let failed = BridgeDetailLogic.pairingStatus(.failed("原因"), bluetoothProblem: nil)
        XCTAssertEqual(failed.title, "配对失败")
        XCTAssertEqual(failed.detail, "原因")
        XCTAssertEqual(failed.button.title, "重试")
        XCTAssertEqual(BridgeDetailLogic.pairingStatus(.idle, bluetoothProblem: nil).detail,
                       "轻点“配对”，然后短按 ESP32 上的 BOOT 按钮。")

        var d = BridgeDiagnosticsInput()
        d.rssi = -50
        d.storedPairings = 2
        d.keyStored = true
        d.keyRejected = true
        d.link = .connecting(reconnecting: true)
        d.reconnectAttempts = 3
        d.lastError = "已停止"
        let sections = BridgeDetailLogic.diagnostics(d)
        XCTAssertEqual(sections.map(\.title), ["ESP32", "计数", "最近的错误"])
        let bridge = sections[0].rows
        XCTAssertEqual(bridge.first { $0.id == "signal" }?.title, "信号")
        XCTAssertEqual(bridge.first { $0.id == "signal" }?.value, "强 · -50 dBm")
        XCTAssertEqual(bridge.first { $0.id == "pairings" }?.value, "2 / \(PhoneStore.maximumPhones)")
        XCTAssertEqual(bridge.first { $0.id == "connection" }?.value, "正在重新连接（第 3 次尝试）")
        XCTAssertEqual(bridge.first { $0.id == "key" }?.value, "已存储 · 已被 ESP32 拒绝")
        XCTAssertEqual(sections[2].rows.first?.title, "连接")
        XCTAssertEqual(sections[2].rows.first?.value, "已停止", "the text passed in is shown as it is")
        XCTAssertEqual(BridgeDetailLogic.protocolDescription("1…1"), "版本 1")
        XCTAssertEqual(BridgeDetailLogic.byteCount(999), "999 字节")
        XCTAssertEqual(BridgeDetailLogic.byteCount(12_300), "12.3 KB")

        var running = BridgeDiagnosticsInput()
        running.sessionRunning = true
        running.invitation = "StartSession sent 20 s ago; waiting for RTSP control connection"
        let sessionRows = BridgeDetailLogic.diagnostics(running).first { $0.id == "session" }?.rows ?? []
        XCTAssertEqual(sessionRows.first { $0.id == "invitation" }?.title, "CarPlay 请求")
    }
}
