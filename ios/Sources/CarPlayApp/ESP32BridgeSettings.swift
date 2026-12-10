// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// Persistent configuration of the ESP32 Bridge transport. The preferred bridge lives in UserDefaults (the phone
// address is not persisted here: see `phoneAddress`); the PSK (Bridge access token,
// BRIDGE_PROTOCOL.md §4.3) lives in the Keychain, following the upstream `WiFiCredentials` pattern in
// AirPlayCredentials.swift. The PSK is never logged.
//
// The bridge is reached over Bluetooth LE only (BRIDGE_PROTOCOL.md §14).
import Foundation
import Security
import ESPBridge
import AppLocalization

/// User-editable settings of `ESP32Transport`. Session encryption (BRIDGE_PROTOCOL.md §4.6) is not a setting: every
/// connection requires it (the engine refuses a bridge without it, `BridgeLinkCloseReason.bridgeUnsupported`).
struct ESP32TransportConfiguration: Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The bridge to use, by its BR/EDR address from the §14.2 characteristic. nil = the first bridge found; the one
    /// that then completes an authenticated handshake (its AUTH_OK MAC verified) is remembered here.
    /// A convenience, not a security boundary: the characteristic is readable by anyone and can be copied.
    var bleBridgeAddress: BDAddr?
    /// Bridge access token, set by pairing (§4.5; it cannot be typed in by hand). nil = none: nothing
    /// connects then except a pairing (which sets it) or the one try with an interrupted pairing's key (`pskMissing`).
    var psk: String?
    /// Not secret: when the stored PSK was set by pairing (BRIDGE_PROTOCOL.md §4.5); nil = none.
    /// Shown on Diagnostics as "Key: Paired on <date>"; cleared when the key is forgotten.
    var pskPairedAt: Date?
    /// Not secret: the Bluetooth (BR/EDR) address of the bridge the stored key was paired with, shown so the user can
    /// compare it with the board. Only meaningful with `pskPairedAt`; stored and cleared with it. nil = unknown.
    var pskPairedBridgeAddress: BDAddr?
    /// The phone's Bluetooth address; nil = no phone selected, auto-connect has no target (see
    /// `autoConnectConfiguration`). Not persisted here: the app's phone list (`PhoneStore`) keeps the phones, and the selected one is set here
    /// when the user connects (`WirelessBridgeCoordinator.selectPhone`).
    var phoneAddress: BDAddr?
    /// Accept PAIRING_CONFIRM_REQUEST without asking (only matters when pairing mode uses HOST_CONFIRMS).
    var autoAcceptPairingRequests: Bool = false
    /// HELLO.name (log only on the Bridge).
    var clientName: String = "ESPCarKit iPad"
    /// Not persisted. Set by `ESP32BridgeSettings.load` when the Keychain could not be read (as opposed to
    /// "no PSK stored", which leaves it false). `psk` is then nil, so nothing connects (`pskMissing`) except a pairing.
    /// Reload the settings (e.g. after the device is unlocked) to recover.
    var pskUnavailable: Bool = false

    /// Never prints the PSK.
    var description: String {
        "bleBridge=\(bleBridgeAddress?.description ?? "any") "
            + "psk=\(psk == nil ? "none" : pskPairedAt != nil ? "set by pairing" : "set") "
            + "phone=\(phoneAddress?.description ?? "none")"
    }

    var debugDescription: String { description }

    /// `dump()` / `Mirror` / `String(reflecting:)` must not reveal the PSK either.
    var customMirror: Mirror {
        Mirror(self, children: [
            "bleBridgeAddress": bleBridgeAddress as Any,
            "psk": psk == nil ? "none" : "<redacted>", "pskPairedAt": pskPairedAt as Any,
            "pskPairedBridgeAddress": pskPairedBridgeAddress as Any, "phoneAddress": phoneAddress as Any,
            "autoAcceptPairingRequests": autoAcceptPairingRequests, "clientName": clientName,
            "pskUnavailable": pskUnavailable,
        ], displayStyle: .struct)
    }

    /// No PSK: nothing connects (`ESP32Transport.openConnection`) — every session is authenticated and encrypted with
    /// it. Pairing (which establishes it) and the one try with an interrupted pairing's key are the
    /// exceptions.
    var pskMissing: Bool { (psk ?? "").isEmpty }

    /// A usable PSK is stored (pairing then replaces it only on success).
    var hasPSK: Bool { !(psk ?? "").isEmpty }

    /// Engine configuration for these settings (authentication and session encryption are always required), with RFCOMM
    /// auto-connect switched as given (`autoConnectConfiguration(enabled:)`).
    func engineConfiguration(autoConnectEnabled: Bool) -> BridgeClientConfiguration {
        var c = BridgeClientConfiguration(clientName: clientName, psk: psk,
                                          autoAcceptPairingRequests: autoAcceptPairingRequests)
        c.autoConnect = autoConnectConfiguration(enabled: autoConnectEnabled)
        return c
    }

    /// RFCOMM auto-connect (RFCOMM_CONNECT mode 1, iAP2 UUID) to the selected phone. Whether it is on is not a setting:
    /// the session reaches the phone through it, so `WirelessBridgeCoordinator.applyAutoConnectPolicy` switches it on
    /// while a session runs and off otherwise (`BridgeAutoConnectPolicy`, through `ESP32Transport.setAutoConnect`, which
    /// keeps the switch as it is whenever the configuration changes). There is no user switch for it.
    /// No selected phone means no automatic RFCOMM target: the package's fallbacks (the bonded ACL peer, the single bond;
    /// `RfcommAutoConnectConfiguration.useACLPeer` / `useSingleBond`, default on there) are switched off for the app, so
    /// with zero phones, before one is selected, or after the selected phone was deleted, auto-connect reports "no target"
    /// instead of connecting to whatever device the bridge happens to know. With a phone selected they are never
    /// consulted (a configured address always wins), so switching them off changes nothing then.
    func autoConnectConfiguration(enabled: Bool) -> RfcommAutoConnectConfiguration {
        RfcommAutoConnectConfiguration(enabled: enabled, phoneAddress: phoneAddress, useACLPeer: false,
                                       useSingleBond: false)
    }

    /// Fields whose change requires a new connection / handshake. The preferred bridge is read at the next connection
    /// attempt (forgetting it keeps the current link).
    func needsReconnect(comparedTo other: ESP32TransportConfiguration) -> Bool {
        psk != other.psk || clientName != other.clientName
            || autoAcceptPairingRequests != other.autoAcceptPairingRequests || pskUnavailable != other.pskUnavailable
    }
}

/// Loads / stores `ESP32TransportConfiguration`.
enum ESP32BridgeSettings {
    private static let autoAcceptPairingKey = "ESP32Bridge.autoAcceptPairing"
    private static let bleBridgeKey = "ESP32Bridge.bleBridgeAddress"
    /// Seconds since 1970 when the stored PSK was set by pairing; absent = none. Not secret.
    private static let pskPairedAtKey = "ESP32Bridge.pskPairedAt"
    /// The paired bridge's Bluetooth address (with `pskPairedAtKey` only). Not secret.
    private static let pskPairedBridgeKey = "ESP32Bridge.pskPairedBridge"

    /// Settings from UserDefaults + the PSK from the Keychain.
    ///
    /// `keychainError == nil`: `configuration.psk` is authoritative (nil = no PSK stored).
    /// `keychainError != nil` (an `ESP32BridgeCredentialsError`): the PSK could not be read; `psk` is nil
    /// and `configuration.pskUnavailable` is true, so nothing connects until it can be read. Callers should report the
    /// error and must not treat this as "no PSK configured".
    static func load(defaults: UserDefaults = .standard) -> (configuration: ESP32TransportConfiguration, keychainError: Error?) {
        var c = ESP32TransportConfiguration()
        c.bleBridgeAddress = defaults.string(forKey: bleBridgeKey).flatMap(BDAddr.init(string:))?.nonZero
        c.autoAcceptPairingRequests = defaults.bool(forKey: autoAcceptPairingKey)
        c.pskPairedAt = (defaults.object(forKey: pskPairedAtKey) as? Double).map(Date.init(timeIntervalSince1970:))
        if c.pskPairedAt != nil {
            c.pskPairedBridgeAddress = defaults.string(forKey: pskPairedBridgeKey).flatMap(BDAddr.init(string:))?.nonZero
        }
        do {
            c.psk = try ESP32BridgeCredentials.psk()
            if c.psk == nil { c.pskPairedAt = nil; c.pskPairedBridgeAddress = nil }
            return (c, nil)
        } catch {
            c.psk = nil
            c.pskUnavailable = true
            return (c, error)
        }
    }

    /// Stores everything; the PSK goes to the Keychain (removed when nil or empty).
    static func save(_ c: ESP32TransportConfiguration, defaults: UserDefaults = .standard) throws {
        // Keychain first: when it fails nothing else is changed.
        if let psk = c.psk, !psk.isEmpty {
            try ESP32BridgeCredentials.save(psk: psk)
            defaults.set(c.pskPairedAt?.timeIntervalSince1970, forKey: pskPairedAtKey)
            defaults.set(c.pskPairedAt != nil ? c.pskPairedBridgeAddress?.description : nil, forKey: pskPairedBridgeKey)
        } else if c.pskUnavailable {
            // The stored PSK could not be read, so nil here does not mean "remove it": leave it alone.
        } else {
            try ESP32BridgeCredentials.forget()
            defaults.removeObject(forKey: pskPairedAtKey)
            defaults.removeObject(forKey: pskPairedBridgeKey)
        }
        defaults.set(c.autoAcceptPairingRequests, forKey: autoAcceptPairingKey)
        defaults.set(c.bleBridgeAddress?.description, forKey: bleBridgeKey)
    }

    /// The "set by pairing" date or the paired bridge's address is stored (Forget This Bridge's check: both must be gone).
    static func pairingRecordStored(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: pskPairedAtKey) != nil || defaults.object(forKey: pskPairedBridgeKey) != nil
    }

    /// Stores only the preferred BLE bridge (remembered after its first handshake); nothing else is touched.
    static func saveBLEBridgeAddress(_ address: BDAddr?, defaults: UserDefaults = .standard) {
        defaults.set(address?.description, forKey: bleBridgeKey)
    }

    /// Stores only the paired bridge's Bluetooth address (when its characteristic did not name it, it is known once
    /// BRIDGE_READY arrived after the key was stored); nothing else is touched.
    static func savePairedBridgeAddress(_ address: BDAddr?, defaults: UserDefaults = .standard) {
        defaults.set(address?.description, forKey: pskPairedBridgeKey)
    }
}

/// The Bridge access token in the Keychain (generic password, this device only, available after the
/// first unlock so a reconnect while the screen is locked still works). Same structure as the upstream
/// `WiFiCredentials`.
/// Why the Bridge PSK could not be read or written. Never contains the PSK.
enum ESP32BridgeCredentialsError: Error, Equatable, LocalizedError {
    /// A Keychain call failed (e.g. errSecInteractionNotAllowed before the first unlock, -34018 entitlement).
    case keychain(OSStatus)
    /// The Keychain item exists but is not valid UTF-8 text.
    case invalidData

    /// Both languages (docs/IOS_ARCHITECTURE.md §9c): the log takes `.english`, `errorDescription` (shown) `.current`.
    /// The system's own message for an OSStatus stays as the system gives it.
    var text: LocalizedText {
        switch self {
        case .keychain(let status):
            let message = SecCopyErrorMessageString(status, nil) as String?
            return LocalizedText("Keychain error \(status): \(message ?? "unknown error")",
                                 "钥匙串错误 \(status)：\(message ?? "未知错误")")
        case .invalidData:
            return LocalizedText("the stored Bridge access token is not valid UTF-8", "存储的桥接器访问令牌不是有效的 UTF-8")
        }
    }

    var errorDescription: String? { text.current }

    /// Any error of the Keychain / settings calls: this type's own text, else the error's description as it is (for the
    /// log, take `.english`: never `localizedDescription`, which follows the interface language).
    static func text(for error: Error) -> LocalizedText {
        (error as? ESP32BridgeCredentialsError)?.text ?? LocalizedText(verbatim: error.localizedDescription)
    }
}

enum ESP32BridgeCredentials {
    private static func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "io.github.chaos-mnt.espcarkit.bridge",
         kSecAttrAccount as String: "psk"]
    }

    /// nil = no PSK stored. Throws `ESP32BridgeCredentialsError` when the Keychain cannot be read.
    static func psk() throws -> String? {
        var lookup = query(); lookup[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw ESP32BridgeCredentialsError.keychain(status) }
        guard let data = result as? Data, let psk = String(data: data, encoding: .utf8) else {
            throw ESP32BridgeCredentialsError.invalidData
        }
        return psk
    }

    static func save(psk: String) throws {
        let attributes: [String: Any] = [kSecValueData as String: Data(psk.utf8),
                                         kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query() as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query().merging(attributes) { _, value in value } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ESP32BridgeCredentialsError.keychain(status) }
    }

    static func forget() throws {
        let status = SecItemDelete(query() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ESP32BridgeCredentialsError.keychain(status)
        }
    }
}
