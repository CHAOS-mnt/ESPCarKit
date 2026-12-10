// SPDX-License-Identifier: GPL-3.0-or-later
//
// Short, actionable, user-facing hints for the Bluetooth failures a real iPhone produces on the
// host-initiated path (RFCOMM_CONNECT to the phone's address → the Bridge pages, runs SDP, pairs if
// needed, opens RFCOMM). The mapping comes from the ESP32 firmware's tests with real iPhones:
//
//   * PAIRING_COMPLETE(status 0x05, bonded 0) and/or RFCOMM_CONNECT_FAILED(BT_ERROR, bt_status 0x66):
//     iOS rejected the pairing. It auto-rejects within ~45 ms unless the iPhone is unlocked with
//     Settings > Bluetooth open (only needed for the first pairing).
//   * RFCOMM_CONNECT_FAILED(BT_ERROR, bt_status 0x63) without a PAIRING_COMPLETE: the Bridge still has a
//     link key the iPhone has forgotten (link key mismatch). The bond must be deleted (never automatically).
//   * bt_status 0x04: page timeout (phone out of range or Bluetooth off).
//   * error NOT_FOUND: SDP found no wireless iAP2 service on the phone.
//   * No target: no phone address configured and no usable bond. The phone connecting in by itself does
//     not work (it drops the ACL after ~1.3 s), so the user has to enter its address.
//
// Per §6.8 the cause is taken from `error` / `bt_status` only, never from `stage` (pairing happens in the
// RFCOMM-setup stage anyway, a page timeout can come with either stage).
//
// Pure value types; the engine owns a `BridgeFailureHintTracker` and uses `needsUserAction` to stretch
// its auto-connect retry delay.
//
// Language (docs/IOS_ARCHITECTURE.md §9c): `message` is the English text for the log; screens show
// `userText.current`.
import Foundation
import AppLocalization

public enum BridgeFailureHint: Equatable, Sendable, CustomStringConvertible {
    /// The iPhone rejected pairing.
    case pairingRejected(BDAddr)
    /// The iPhone has forgotten the bond the Bridge still holds.
    case linkKeyMismatch(BDAddr)
    /// Page timeout.
    case phoneUnreachable(BDAddr)
    /// SDP found no wireless iAP2 service.
    case serviceNotFound(BDAddr)
    /// Auto-connect has no target: the phone's address must be configured.
    case phoneAddressNeeded

    /// HCI "Authentication Failure" in PAIRING_COMPLETE.status (§6.5).
    public static let pairingStatusAuthenticationFailure: UInt8 = 0x05
    /// HCI "Page Timeout" (§6.8 example).
    public static let btStatusPageTimeout: UInt8 = 0x04
    /// Bluetooth stack status seen in RFCOMM_CONNECT_FAILED when iOS rejected the pairing (observed on hardware).
    public static let btStatusPairingRejected: UInt8 = 0x66
    /// Bluetooth stack status seen in RFCOMM_CONNECT_FAILED when the phone no longer has our link key
    /// (observed on hardware).
    public static let btStatusLinkKeyMismatch: UInt8 = 0x63

    /// The English text (one or two sentences), for the log. Screens show `userText.current`.
    public var message: String { userText.english }

    /// The text for the user, in both languages.
    public var userText: LocalizedText {
        switch self {
        case .pairingRejected:
            return LocalizedText("iPhone rejected pairing. Unlock the iPhone and keep Settings > Bluetooth open, then retry.",
                                 "iPhone 拒绝了配对。请解锁 iPhone 并保持“设置”>“蓝牙”打开，然后重试。")
        case .linkKeyMismatch:
            return LocalizedText("Link key mismatch: the iPhone has forgotten this bridge. Delete the bond for this phone, "
                                    + "then retry with Settings > Bluetooth open on the iPhone.",
                                 "链路密钥不匹配：iPhone 已忽略此桥接器。请删除此 iPhone 的配对，然后在 iPhone 上打开“设置”>“蓝牙”并重试。")
        case .phoneUnreachable:
            return LocalizedText("iPhone not reachable over Bluetooth (out of range or Bluetooth off).",
                                 "无法通过蓝牙连接 iPhone（不在范围内或蓝牙已关闭）。")
        case .serviceNotFound:
            return LocalizedText("The iPhone did not offer the wireless iAP2 service.", "iPhone 没有提供无线 iAP2 服务。")
        case .phoneAddressNeeded:
            return LocalizedText("Add an iPhone to start.", "请先添加 iPhone。")
        }
    }

    /// The phone the failure is about (nil for `.phoneAddressNeeded`).
    public var address: BDAddr? {
        switch self {
        case .pairingRejected(let a), .linkKeyMismatch(let a), .phoneUnreachable(let a), .serviceNotFound(let a): return a
        case .phoneAddressNeeded: return nil
        }
    }

    /// Retrying cannot succeed before the user does something on the phone / the Bridge: auto-connect
    /// waits `RfcommAutoConnectConfiguration.userActionRetryDelay` instead of hammering.
    public var needsUserAction: Bool {
        switch self {
        case .pairingRejected, .linkKeyMismatch: return true
        case .phoneUnreachable, .serviceNotFound, .phoneAddressNeeded: return false
        }
    }

    /// Deleting the bond (DELETE_BOND) is the fix.
    public var suggestsDeletingBond: Bool {
        if case .linkKeyMismatch = self { return true }
        return false
    }

    public var description: String { message }

    // MARK: Classification

    /// PAIRING_COMPLETE → hint (nil: success or a status without advice).
    public static func classify(_ e: PairingCompleteEvent) -> BridgeFailureHint? {
        guard e.status == pairingStatusAuthenticationFailure, !e.bonded, !e.address.isZero else { return nil }
        return .pairingRejected(e.address)
    }

    /// RFCOMM_CONNECT_FAILED → hint. `pairingFailed`: a PAIRING_COMPLETE failure for this address was seen
    /// during the attempt (then a 0x63 is part of the rejected pairing, not a stale key).
    public static func classify(_ e: RfcommConnectFailedEvent, pairingFailed: Bool) -> BridgeFailureHint? {
        let a = e.address
        if e.error == .notFound { return .serviceNotFound(a) }
        if e.btStatus == btStatusPageTimeout { return .phoneUnreachable(a) }
        if e.error == .btError, e.btStatus == btStatusPairingRejected { return .pairingRejected(a) }
        if e.error == .btError, e.btStatus == btStatusLinkKeyMismatch {
            return pairingFailed ? .pairingRejected(a) : .linkKeyMismatch(a)
        }
        if pairingFailed { return .pairingRejected(a) }
        return nil
    }

    /// Auto-connect states in which nothing will happen until the phone's address is configured.
    public static func needsPhoneAddress(_ status: RfcommAutoConnectStatus) -> Bool {
        switch status {
        case .needsPairing, .noTarget, .ambiguousBonds: return true
        case .disabled, .waitingForBridge, .waitingForBluetooth, .sessionOpen, .connecting, .waitingToRetry,
             .queryingBonds, .pausedForInquiry:
            return false
        }
    }
}

/// Keeps the current hint across events: a failure hint stays until the next outcome of an attempt
/// (replaced, or cleared by an outcome without advice) or until an RFCOMM session opens.
public struct BridgeFailureHintTracker: Equatable, Sendable {
    /// From the last pairing / connect outcome.
    public private(set) var failure: BridgeFailureHint?
    /// Auto-connect has no target (see `BridgeFailureHint.needsPhoneAddress`).
    public private(set) var phoneAddressNeeded = false
    /// A failed PAIRING_COMPLETE (0x05) not yet matched with the connect outcome of the same attempt.
    private var pairingFailedWith: BDAddr?

    public init() {}

    /// The hint to show. A missing target wins: no attempt is made then, so a failure hint would be stale.
    public var current: BridgeFailureHint? { phoneAddressNeeded ? .phoneAddressNeeded : failure }

    public mutating func pairingCompleted(_ e: PairingCompleteEvent) {
        if e.status == 0 {
            pairingFailedWith = nil
            if let f = failure, f.needsUserAction, f.address == e.address { failure = nil }
            return
        }
        if let hint = BridgeFailureHint.classify(e) {
            pairingFailedWith = e.address
            failure = hint
        }
    }

    /// Returns the hint for this failure (also stored as `failure`; nil clears an older one).
    @discardableResult
    public mutating func connectFailed(_ e: RfcommConnectFailedEvent) -> BridgeFailureHint? {
        let pairingFailed = pairingFailedWith == e.address
        pairingFailedWith = nil
        failure = BridgeFailureHint.classify(e, pairingFailed: pairingFailed)
        return failure
    }

    /// A new RFCOMM_CONNECT is issued: a PAIRING_COMPLETE failure of an earlier attempt must not colour it.
    public mutating func attemptStarted() {
        pairingFailedWith = nil
    }

    /// A BRIDGE_READY snapshot starts from scratch: no failure of an earlier connection stays.
    public mutating func bridgeReady() {
        failure = nil
        pairingFailedWith = nil
    }

    public mutating func sessionOpened() {
        failure = nil
        pairingFailedWith = nil
    }

    public mutating func autoConnectStatusChanged(_ status: RfcommAutoConnectStatus) {
        phoneAddressNeeded = BridgeFailureHint.needsPhoneAddress(status)
    }
}
