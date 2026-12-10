// SPDX-License-Identifier: GPL-3.0-or-later
// Defaults adapted from PlayPort server/.../ServerConfig.kt, WirelessBootstrap.kt and
// protocol/.../transport/Iap2WirelessControlClient.kt (Iap2WirelessSecurity, Iap2WirelessCarPlayEndpoint).
import Foundation

/// Provides the accessory's MFi credentials. Implemented by the app; this package holds no key material.
public protocol AccessoryAuthenticator {
    /// Bytes for 0xAA01 parameter 0 (e.g. `certificate.p7b`).
    var certificate: Data { get }
    /// Signs the 0xAA02 challenge; the result is sent as 0xAA03 parameter 0.
    func sign(challenge: Data) throws -> Data
}

/// 0x5703 / 0x4301 security values (PlayPort `Iap2WirelessSecurity`).
public enum WiFiSecurityType: UInt8, Equatable, Sendable {
    case none = 0
    case wep = 1
    case wpaWpa2 = 2
    case wpa3Transition = 3
    case wpa3Only = 4
}

/// The Wi-Fi network the phone should use to reach the receiver.
public struct WiFiNetworkConfiguration: Equatable, Sendable {
    public var ssid: String
    /// Never logged.
    public var passphrase: String
    /// PlayPort `ServerConfig.wifiSecurity` default WPA/WPA2.
    public var security: WiFiSecurityType
    /// PlayPort `ServerConfig.wifiChannel` default 0 (unknown).
    public var channel: UInt8
    /// Optional 0x5703 parameter 0; PlayPort never sends it ("BSSID is omitted when the platform does not expose it").
    public var bssid: Data?

    public init(ssid: String, passphrase: String, security: WiFiSecurityType = .wpaWpa2, channel: UInt8 = 0, bssid: Data? = nil) {
        self.ssid = ssid; self.passphrase = passphrase; self.security = security; self.channel = channel; self.bssid = bssid
    }
}

/// Placeholder printed instead of a Wi-Fi passphrase in descriptions, mirrors and dumps.
func redactedPassphrase(_ passphrase: String) -> String {
    passphrase.isEmpty ? "<empty>" : "<redacted, \(passphrase.count) characters>"
}

/// Renders `Type(label: value, ...)` from a (redacting) mirror.
func redactedDescription(_ mirror: Mirror, typeName: String) -> String {
    let fields = mirror.children.map { child -> String in
        var value = ""
        debugPrint(child.value, terminator: "", to: &value)
        return "\(child.label ?? "_"): \(value)"
    }
    return "\(typeName)(\(fields.joined(separator: ", ")))"
}

// Secret hygiene: the synthesized description / reflection would print the passphrase.
extension WiFiNetworkConfiguration: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var customMirror: Mirror {
        Mirror(self, children: ["ssid": ssid, "passphrase": redactedPassphrase(passphrase), "security": security,
                                "channel": channel, "bssid": bssid as Any], displayStyle: .struct)
    }
    public var description: String { redactedDescription(customMirror, typeName: "WiFiNetworkConfiguration") }
    public var debugDescription: String { description }
}

/// The AirPlay receiver the phone is told to connect to (0x4301).
public struct ReceiverEndpointConfiguration: Equatable, Sendable {
    public var ipAddresses: [String]
    /// PlayPort `ServerConfig.airPlayPort` default 7000.
    public var airPlayPort: UInt16
    /// AirPlay device ID, "02:xx:xx:xx:xx:xx" style (PlayPort `server.deviceId`, TDS `deviceID`).
    public var deviceIdentifier: String
    /// AirPlay Ed25519 public key as hex (same as mDNS TXT `pk`).
    public var publicKeyHex: String
    /// PlayPort `ServerConfig.sourceVersion` default "366.0" (TDS uses "509.11").
    public var sourceVersion: String

    public init(ipAddresses: [String], airPlayPort: UInt16 = 7000, deviceIdentifier: String, publicKeyHex: String,
                sourceVersion: String = "366.0") {
        self.ipAddresses = ipAddresses; self.airPlayPort = airPlayPort; self.deviceIdentifier = deviceIdentifier
        self.publicKeyHex = publicKeyHex; self.sourceVersion = sourceVersion
    }
}

/// Which Bluetooth address goes into 0x1D01 component 17 parameter 3. Which one a phone requires is an open
/// question (PROTOCOL_DIFF §3.2, §11 H1).
public enum BluetoothAddressPolicy: Equatable, Sendable {
    /// The adapter's own BD_ADDR (`AccessoryTransportPeer.localAddress`), as PlayPort uses the real adapter
    /// address; falls back to the receiver device ID when unknown (PlayPort WirelessBootstrap L67).
    case adapterLocalAddress
    case explicit(String)
    /// The receiver's AirPlay device identifier (TDS uses one ID everywhere).
    case receiverDeviceIdentifier
}

public enum IdentificationProfile: Equatable, Sendable {
    /// PlayPort wireless identification (PROTOCOL_DIFF §3.2).
    case playPortWireless
    /// TDS `AccessoryMessages.identification` (USB host + Bluetooth + "WiFiCarPlay" components, only 0x4300/0x4301 declared).
    /// Subscriptions and 0x5703 are not sent in this profile because TDS does not declare them.
    case tdsCompatible
}

/// 0x1D01 group 10 (PlayPort `{0: u8 1, 1: protocol, 2: u8 0}`).
public struct ExternalAccessoryProtocolDeclaration: Equatable, Sendable {
    public var identifier: UInt8
    public var name: String
    public var matchAction: UInt8
    public init(identifier: UInt8 = 1, name: String, matchAction: UInt8 = 0) {
        self.identifier = identifier; self.name = name; self.matchAction = matchAction
    }
}

/// 0x1D01 group 30 RouteGuidanceDisplayComponent (PlayPort values).
public struct RouteGuidanceDisplayComponent: Equatable, Sendable {
    public var identifier: UInt16 = 42
    public var name = "RouteGuidance"
    public var maxCurrentRoadNameLength: UInt16 = 64
    public var maxAfterManeuverRoadNameLength: UInt16 = 64
    public var maxGuidanceManeuverStorageCapacity: UInt16 = 8
    public init() {}
}

/// Every 0x1D01 field, with PlayPort's wireless values as defaults.
public struct AccessoryIdentificationConfiguration: Equatable, Sendable {
    public var profile: IdentificationProfile = .playPortWireless
    /// PlayPort `ServerConfig.deviceName` default.
    public var name = "PlayPort"
    public var modelIdentifier = "playport"
    public var manufacturer = "playport"
    /// nil → "CARPLAYWEB-" + receiver device identifier without colons (PlayPort WirelessBootstrap L78).
    public var serialNumber: String?
    public var firmwareVersion = "1.0.0"
    public var hardwareVersion = "1.0"
    public var currentLanguage = "en"
    public var supportedLanguages = ["en"]
    public var powerProvidingCapability: UInt8 = 0
    public var maximumCurrentDrawnFromDevice: UInt16 = 20
    /// PlayPort declares its own EA protocol "com.shilapi.xcertplay"; nil omits group 10.
    public var externalAccessoryProtocol: ExternalAccessoryProtocolDeclaration? =
        ExternalAccessoryProtocolDeclaration(name: "com.shilapi.xcertplay")
    public var bluetoothAddressPolicy: BluetoothAddressPolicy = .adapterLocalAddress
    public var bluetoothComponentIdentifier: UInt16 = 0
    public var bluetoothComponentName = "blue"
    public var bluetoothTransportName = "blue"
    public var wirelessCarPlayComponentIdentifier: UInt16 = 1
    public var wirelessCarPlayTransportIdentifier: UInt16 = 1
    /// nil omits group 30.
    public var routeGuidanceDisplay: RouteGuidanceDisplayComponent? = RouteGuidanceDisplayComponent()
    /// Experiments only: replace the derived MessagesSentByAccessory / MessagesReceivedFromDevice lists.
    public var messagesSentOverride: [UInt16]?
    public var messagesReceivedOverride: [UInt16]?

    public init() {}

    /// TDS-compatible preset (name "TDS Car Kit" is TDS's `ReceiverConfiguration` default).
    public static var tdsCompatible: AccessoryIdentificationConfiguration {
        var configuration = AccessoryIdentificationConfiguration()
        configuration.profile = .tdsCompatible
        configuration.name = "TDS Car Kit"
        return configuration
    }
}

/// How 0x4301 is encoded.
public enum StartSessionEncoding: Equatable, Sendable {
    /// PlayPort `Iap2CarPlayMessages.startSession`: wireless group 1, port, deviceIdentifier, publicKey, sourceVersion.
    case playPort
    /// TDS `AccessoryMessages.startSession`: wired group 0 + wireless group 1, port, deviceID, "" publicKey, "509.11".
    case tdsCompatible
}

/// What to do with 0x5702 / 0x4300 / 0x4E0E that arrive before identification and authentication have
/// both completed. Both sources treat that as unexpected (PlayPort throws, TDS fails on early 0x4300).
public enum EarlyControlMessagePolicy: Equatable, Sendable {
    /// Hold them (bounded) and process them once ready.
    case deferUntilReady
    /// Process immediately.
    case processImmediately
    /// Log and drop.
    case ignore
}

/// What the session does itself when the iAP2 link dies while the byte stream is still open.
public enum LinkFailurePolicy: Equatable, Sendable {
    /// Only report it (lifecycle decoupling: the app decides whether to reset the transport session).
    case reportOnly
    /// Call `transport.resetSession()` (PlayPort closes the RFCOMM stream when its link dies).
    case resetTransportSession
}

/// Session-level timeouts. They are reported as state; nothing is torn down.
public struct WirelessCarPlayTimeouts: Equatable, Sendable {
    /// From session open until 0x1D02/0x1D03, including link set-up (PlayPort `Iap2IdentificationClient` default 10 s).
    public var identificationMillis: Int64? = 10_000
    /// From link up until 0xAA05/0xAA04 (PlayPort `Iap2MfiAuthenticationClient` default 30 s).
    public var authenticationMillis: Int64? = 30_000
    /// From session open until the first 0x4301 is sent (TDS `SameDeviceProbe` 20 s start-up timeout).
    public var startSessionMillis: Int64? = 20_000
    public init() {}
}

public struct WirelessCarPlayConfiguration: Equatable, Sendable {
    public var identification = AccessoryIdentificationConfiguration()
    public var wifi: WiFiNetworkConfiguration
    public var receiver: ReceiverEndpointConfiguration
    public var link: IAP2LinkConfiguration = .wireless
    /// Send PlayPort's five Start*Updates after identification + authentication (whether a phone needs them is an
    /// open question).
    public var sendUpdateSubscriptions = true
    /// PlayPort `MAX_PRE_TRANSPORT_WIFI_CONFIGURATION_SENDS` / `MAX_POST_TRANSPORT_WIFI_CONFIGURATION_SENDS`.
    public var maximumPreTransportWiFiConfigurationSends = 5
    public var maximumPostTransportWiFiConfigurationSends = 2
    /// PlayPort requires a non-empty passphrase for 0x4301 and secured networks; TDS sends an empty passphrase
    /// with security 0 for an open network. When false (default, PlayPort), an open network is a configuration
    /// error and 0x5703 / 0x4301 are not sent. When true, security must be `.none` and "" is sent (TDS).
    public var allowOpenNetwork = false
    public var startSessionEncoding: StartSessionEncoding = .playPort
    public var earlyControlMessagePolicy: EarlyControlMessagePolicy = .deferUntilReady
    /// PlayPort `MAXIMUM_CHALLENGE_BYTES`.
    public var maximumChallengeLength = 128
    public var timeouts = WirelessCarPlayTimeouts()
    public var linkFailurePolicy: LinkFailurePolicy = .reportOnly
    /// If the transport already has an open session when `start()` is called, reset it so the link sees the
    /// phone's first bytes (the detect handshake requires them).
    public var resetPreexistingTransportSession = true
    public var logCapacity = 300
    public var traceCapacity = 300
    /// Rate limit for log lines of unhandled control messages (per message ID) and other-session data (per
    /// session ID), per link. Handshake / bootstrap messages are never limited; counters always count everything.
    public var logRateLimit = LogRateLimiter.Rule()

    public init(wifi: WiFiNetworkConfiguration, receiver: ReceiverEndpointConfiguration) {
        self.wifi = wifi
        self.receiver = receiver
    }

    /// Problems that prevent 0x1D01 / 0x5703 / 0x4301 from being built (PlayPort endpoint validation).
    public func validationProblems() -> [String] {
        var problems: [String] = []
        let ssidBytes = wifi.ssid.utf8.count
        if wifi.ssid.trimmingCharacters(in: .whitespaces).isEmpty || ssidBytes > 32 || wifi.ssid.contains("\0") {
            problems.append("Wi-Fi SSID must be 1...32 bytes, non-blank, without NUL")
        }
        if wifi.passphrase.contains("\0") { problems.append("Wi-Fi passphrase must not contain NUL") }
        if wifi.passphrase.isEmpty {
            if wifi.security != .none {
                problems.append("Wi-Fi passphrase is required for a secured network")
            } else if !allowOpenNetwork {
                problems.append("open Wi-Fi network (empty passphrase) needs allowOpenNetwork = true")
            }
        }
        if receiver.ipAddresses.isEmpty || receiver.ipAddresses.contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty || $0.contains("\0") }) {
            problems.append("at least one non-blank receiver IP address is required")
        }
        if receiver.airPlayPort == 0 { problems.append("AirPlay port must be in 1...65535") }
        if receiver.deviceIdentifier.trimmingCharacters(in: .whitespaces).isEmpty || receiver.deviceIdentifier.contains("\0") {
            problems.append("receiver device identifier is required")
        }
        if startSessionEncoding == .playPort && (receiver.publicKeyHex.isEmpty || receiver.publicKeyHex.contains("\0")) {
            problems.append("receiver public key is required for PlayPort 0x4301 encoding")
        }
        if receiver.sourceVersion.isEmpty || receiver.sourceVersion.contains("\0") { problems.append("sourceVersion is required") }
        if case .explicit(let address) = identification.bluetoothAddressPolicy, WirelessMessages.parseMACAddress(address) == nil {
            problems.append("explicit Bluetooth address must be AA:BB:CC:DD:EE:FF")
        }
        return problems
    }

    /// True when the Wi-Fi fields are good enough to put into 0x5703 / 0x4301.
    var wifiIsUsable: Bool {
        let ssidOK = !wifi.ssid.trimmingCharacters(in: .whitespaces).isEmpty && wifi.ssid.utf8.count <= 32 && !wifi.ssid.contains("\0")
        let passOK = !wifi.passphrase.contains("\0") && (!wifi.passphrase.isEmpty || (wifi.security == .none && allowOpenNetwork))
        return ssidOK && passOK
    }
}

// Secret hygiene: `wifi` holds the passphrase; its own conformances redact it.
extension WirelessCarPlayConfiguration: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var customMirror: Mirror {
        Mirror(self, children: [
            "identification": identification, "wifi": wifi, "receiver": receiver, "link": link,
            "sendUpdateSubscriptions": sendUpdateSubscriptions,
            "maximumPreTransportWiFiConfigurationSends": maximumPreTransportWiFiConfigurationSends,
            "maximumPostTransportWiFiConfigurationSends": maximumPostTransportWiFiConfigurationSends,
            "allowOpenNetwork": allowOpenNetwork, "startSessionEncoding": startSessionEncoding,
            "earlyControlMessagePolicy": earlyControlMessagePolicy, "maximumChallengeLength": maximumChallengeLength,
            "timeouts": timeouts, "linkFailurePolicy": linkFailurePolicy,
            "resetPreexistingTransportSession": resetPreexistingTransportSession,
            "logCapacity": logCapacity, "traceCapacity": traceCapacity, "logRateLimit": logRateLimit,
        ], displayStyle: .struct)
    }
    public var description: String { redactedDescription(customMirror, typeName: "WirelessCarPlayConfiguration") }
    public var debugDescription: String { description }
}
