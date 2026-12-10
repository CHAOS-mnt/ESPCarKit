// SPDX-License-Identifier: GPL-3.0-or-later
//
// Interface language (docs/IOS_ARCHITECTURE.md §9c): the texts a screen shows come from `userText` in both languages;
// the English `description` / `message` / `describe(transportName:)` the log uses never change with the language.
import Foundation
import XCTest
import AppLocalization
@testable import ESPBridge

final class LocalizationTests: XCTestCase {
    private let phone = BDAddr(string: "AA:BB:CC:DD:EE:01")!
    private let bridge = BDAddr(string: "24:6F:28:AA:BB:CC")!
    private let bearer = LocalizedText("Bluetooth LE", "低功耗蓝牙")

    override func tearDown() {
        AppLocalization.language = .english
        super.tearDown()
    }

    private var hints: [BridgeFailureHint] {
        [.pairingRejected(phone), .linkKeyMismatch(phone), .phoneUnreachable(phone), .serviceNotFound(phone),
         .phoneAddressNeeded]
    }

    private var closeReasons: [BridgeLinkCloseReason] {
        [.localRequest, .transportLost(nil), .transportLost("L2CAP channel closed by the bridge"),
         .bridgeError(BridgeErrorMessage(code: .encryptionRequired, message: "")),
         .bridgeError(BridgeErrorMessage(code: .decryptFailed, message: "")),
         .bridgeError(BridgeErrorMessage(code: .authFailed, message: "bad mac")), .handshakeTimeout,
         .deadLink(silentFor: 12.5), .versionMismatch(bridgeVersion: 3), .bridgeUnsupported(.noEncryption),
         .bridgeUnsupported(.authenticationDisabled), .pskRequired, .bridgeAuthenticationFailed,
         .protocolViolation("BAD_MAGIC"), .pairingFailed(.windowClosed), .pairingFailed(.interrupted("connection lost")),
         .decryptFailed(.authenticationFailed)]
    }

    private var pairingFailures: [BridgePairingFailure] {
        [.notSupported, .windowClosed, .notAllowed, .invalidBridgeKey, .malformedResponse, .notCompleted,
         .keyGenerationFailed("random source"), .interrupted("handshake timed out")]
    }

    private var inquiryErrors: [BridgeInquiryError] {
        [.unsupported, .rfcommActive(.idle), .rfcommKeptReopening(reopened: 3), .alreadyScanning, .busy,
         .invalidDuration(0), .bluetoothNotReady, .bluetoothError(detail: 0x12), .cancelled, .resynchronized,
         .command(.timeout)]
    }

    // MARK: English stays as it was

    func testEnglishUserTextIsTheLogText() {
        for hint in hints { XCTAssertEqual(hint.userText.english, hint.message) }
        for reason in closeReasons {
            XCTAssertEqual(reason.userText(transportName: bearer).english, reason.describe(transportName: "Bluetooth LE"))
        }
        for failure in pairingFailures { XCTAssertEqual(failure.userText.english, failure.description) }
        for reason in [BridgeUnsupportedReason.noEncryption, .authenticationDisabled] {
            XCTAssertEqual(reason.userText.english, reason.description)
        }
        for error in inquiryErrors { XCTAssertEqual(error.userText.english, error.description) }
        for reason in [BridgeInquiryAbortReason.linkClosed, .resynchronized, .noCompletion, .notRunningOnBridge] {
            XCTAssertEqual(reason.userText.english, reason.description)
        }
    }

    func testEnglishTextsUnchanged() {
        XCTAssertEqual(BridgeFailureHint.phoneAddressNeeded.message, "Add an iPhone to start.")
        XCTAssertEqual(BridgeUnsupportedReason.noEncryption.description,
                       "This bridge does not support encrypted sessions. Update the ESP32 firmware.")
        XCTAssertEqual(BridgePairingFailure.notCompleted.description, "Pairing did not complete, try again. Nothing was stored.")
        XCTAssertEqual(BridgeLinkCloseReason.transportLost("x").describe(transportName: "Bluetooth LE"),
                       "Bluetooth LE connection lost: x")
    }

    // MARK: Chinese on screen, English in the log

    func testChineseUserTextsAndEnglishLogTexts() {
        AppLocalization.language = .simplifiedChinese
        defer { AppLocalization.language = .english }
        XCTAssertEqual(BridgeFailureHint.pairingRejected(phone).userText.current,
                       "iPhone 拒绝了配对。请解锁 iPhone 并保持“设置”>“蓝牙”打开，然后重试。")
        XCTAssertEqual(BridgeFailureHint.phoneUnreachable(phone).userText.current,
                       "无法通过蓝牙连接 iPhone（不在范围内或蓝牙已关闭）。")
        XCTAssertEqual(BridgeFailureHint.phoneAddressNeeded.userText.current, "请先添加 iPhone。")
        XCTAssertEqual(BridgeUnsupportedReason.noEncryption.userText.current, "此桥接器不支持加密会话。请更新 ESP32 固件。")
        XCTAssertEqual(BridgePairingFailure.windowClosed.userText.current,
                       "桥接器的配对窗口已关闭。请按一下桥接器上的按钮，然后重试。")
        XCTAssertEqual(BridgePairingFailure.interrupted("handshake timed out").userText.current,
                       "配对中断（handshake timed out）。未存储任何内容，请重试。")
        XCTAssertEqual(BridgeLinkCloseReason.handshakeTimeout.userText(transportName: bearer).current, "握手超时")
        XCTAssertEqual(BridgeLinkCloseReason.pairingFailed(.notCompleted).userText(transportName: bearer).current,
                       "配对失败：配对未完成，请重试。未存储任何内容。")
        XCTAssertEqual(BridgeInquiryError.unsupported.userText.current, "桥接器固件不支持搜索")
        XCTAssertEqual(BridgeInquiryAbortReason.linkClosed.userText.current, "桥接器连接已关闭")
        // Every user text has a Chinese version of its own (only technical detail is shared).
        for hint in hints { XCTAssertNotEqual(hint.userText.chinese, hint.userText.english) }
        for failure in pairingFailures { XCTAssertNotEqual(failure.userText.chinese, failure.userText.english) }
        // The log texts stay English whatever the interface language.
        XCTAssertEqual(BridgeFailureHint.phoneAddressNeeded.message, "Add an iPhone to start.")
        XCTAssertEqual(BridgeUnsupportedReason.noEncryption.description,
                       "This bridge does not support encrypted sessions. Update the ESP32 firmware.")
        XCTAssertEqual(BridgePairingFailure.windowClosed.description,
                       "The bridge's pairing window is closed — press the button on the bridge, then try again.")
        XCTAssertEqual(BridgeLinkCloseReason.handshakeTimeout.describe(transportName: "Bluetooth LE"), "handshake timed out")
        XCTAssertEqual(BridgeInquiryError.unsupported.description, "the bridge firmware does not support scanning")
    }

    func testTransportLostUsesTheBearersOwnText() {
        let reason = BridgeLinkCloseReason.transportLost("L2CAP channel closed by the bridge")
        let detail = LocalizedText("L2CAP channel closed by the bridge", "L2CAP 通道已被桥接器关闭")
        let text = reason.userText(transportName: bearer, transportDetail: detail)
        XCTAssertEqual(text.english, "Bluetooth LE connection lost: L2CAP channel closed by the bridge")
        XCTAssertEqual(text.chinese, "低功耗蓝牙连接中断：L2CAP 通道已被桥接器关闭")
        // Without the bearer's text the reason's own string is shown as it is.
        XCTAssertEqual(reason.userText(transportName: bearer).chinese, "低功耗蓝牙连接中断：L2CAP channel closed by the bridge")
        XCTAssertEqual(BridgeLinkCloseReason.transportLost(nil).userText(transportName: bearer).chinese, "低功耗蓝牙连接中断")
    }

    func testSelectorNotFoundText() {
        var selector = BridgeBLESelector(preferredAddress: bridge, hostVersions: 1...1)
        let other: [UInt8] = [0x00, 0x81, 1, 1] + BDAddr(string: "24:6F:28:11:22:33")!.bytes
        _ = selector.consider(other)
        let text = selector.notFoundText()
        XCTAssertEqual(text.english, selector.notFound().reason)
        XCTAssertTrue(text.chinese.hasPrefix("未通过低功耗蓝牙找到桥接器 \(bridge)（已发现："), text.chinese)
        let pairing = BridgeBLESelector(preferredAddress: nil, hostVersions: 1...1, pairing: true)
        XCTAssertEqual(pairing.notFoundText().english, pairing.notFound().reason)
        XCTAssertEqual(pairing.notFoundText().chinese, "未通过低功耗蓝牙找到打开配对窗口的桥接器")
        let collector = BridgeBLEPairingCollector(hostVersions: 1...1)
        guard case .none(let reason) = collector.outcome else { return XCTFail("no candidate expected") }
        XCTAssertEqual(collector.notFoundText.english, reason)
    }
}
