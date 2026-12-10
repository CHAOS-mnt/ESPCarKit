// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from PlayPort protocol/src/main/java/com/shilapi/xcertplay/transport/Iap2IdentificationClient.kt
// (identificationInformation, message lists), iap2/message/Iap2Messages.kt (startSession, accessoryWiFiConfiguration,
// subscriptions, wirelessCarPlayAvailability, deviceTransportIdentifier, availability) and iap2/wire/Iap2WireCodec.kt.
import Foundation
import TDSCarKitCore

/// Control-session message IDs used by the wireless bootstrap (PlayPort `Iap2Endpoints` catalog).
public enum IAP2MessageID {
    public static let startIdentification: UInt16 = 0x1d00
    public static let identificationInformation: UInt16 = 0x1d01
    public static let identificationAccepted: UInt16 = 0x1d02
    public static let identificationRejected: UInt16 = 0x1d03

    public static let requestAuthenticationCertificate: UInt16 = 0xaa00
    public static let authenticationCertificate: UInt16 = 0xaa01
    public static let requestAuthenticationChallengeResponse: UInt16 = 0xaa02
    public static let authenticationResponse: UInt16 = 0xaa03
    public static let authenticationFailed: UInt16 = 0xaa04
    public static let authenticationSucceeded: UInt16 = 0xaa05

    public static let startExternalAccessoryProtocolSession: UInt16 = 0xea00
    public static let stopExternalAccessoryProtocolSession: UInt16 = 0xea01

    public static let startNowPlayingUpdates: UInt16 = 0x5000
    public static let nowPlayingUpdate: UInt16 = 0x5001
    public static let stopNowPlayingUpdates: UInt16 = 0x5002
    public static let startRouteGuidanceUpdates: UInt16 = 0x5200
    public static let routeGuidanceUpdate: UInt16 = 0x5201
    public static let routeGuidanceManeuverUpdate: UInt16 = 0x5202
    public static let stopRouteGuidanceUpdates: UInt16 = 0x5203
    public static let startPowerUpdates: UInt16 = 0xae00
    public static let powerUpdate: UInt16 = 0xae01
    public static let stopPowerUpdates: UInt16 = 0xae02
    public static let powerSourceUpdate: UInt16 = 0xae03
    public static let startCallStateUpdates: UInt16 = 0x4154
    public static let callStateUpdate: UInt16 = 0x4155
    public static let stopCallStateUpdates: UInt16 = 0x4156
    public static let startCommunicationsUpdates: UInt16 = 0x4157
    public static let communicationsUpdate: UInt16 = 0x4158
    public static let stopCommunicationsUpdates: UInt16 = 0x4159

    public static let carPlayAvailability: UInt16 = 0x4300
    public static let carPlayStartSession: UInt16 = 0x4301
    public static let requestAccessoryWiFiConfigurationInformation: UInt16 = 0x5702
    public static let accessoryWiFiConfigurationInformation: UInt16 = 0x5703
    public static let wirelessCarPlayUpdate: UInt16 = 0x4e0d
    public static let deviceTransportIdentifierNotification: UInt16 = 0x4e0e

    private static let names: [UInt16: String] = [
        0x1d00: "StartIdentification", 0x1d01: "IdentificationInformation", 0x1d02: "IdentificationAccepted",
        0x1d03: "IdentificationRejected", 0xaa00: "RequestAuthenticationCertificate", 0xaa01: "AuthenticationCertificate",
        0xaa02: "RequestAuthenticationChallengeResponse", 0xaa03: "AuthenticationResponse",
        0xaa04: "AuthenticationFailed", 0xaa05: "AuthenticationSucceeded",
        0xea00: "StartExternalAccessoryProtocolSession", 0xea01: "StopExternalAccessoryProtocolSession",
        0x5000: "StartNowPlayingUpdates", 0x5001: "NowPlayingUpdate", 0x5002: "StopNowPlayingUpdates",
        0x5200: "StartRouteGuidanceUpdates", 0x5201: "RouteGuidanceUpdate", 0x5202: "RouteGuidanceManeuverUpdate",
        0x5203: "StopRouteGuidanceUpdates", 0xae00: "StartPowerUpdates", 0xae01: "PowerUpdate",
        0xae02: "StopPowerUpdates", 0xae03: "PowerSourceUpdate", 0x4154: "StartCallStateUpdates",
        0x4155: "CallStateUpdate", 0x4156: "StopCallStateUpdates", 0x4157: "StartCommunicationsUpdates",
        0x4158: "CommunicationsUpdate", 0x4159: "StopCommunicationsUpdates", 0x4300: "CarPlayAvailability",
        0x4301: "CarPlayStartSession", 0x5702: "RequestAccessoryWiFiConfigurationInformation",
        0x5703: "AccessoryWiFiConfigurationInformation", 0x4e0d: "WirelessCarPlayUpdate",
        0x4e0e: "DeviceTransportIdentifierNotification",
    ]

    /// "0x1D01 IdentificationInformation" style label for logs.
    public static func label(_ id: UInt16) -> String {
        let hex = String(format: "0x%04X", id)
        return names[id].map { "\(hex) \($0)" } ?? hex
    }
}

/// Typed parameter builders (PlayPort `Iap2WireCodec`; strings are NUL-terminated, integers big-endian).
public enum IAP2Param {
    public static func string(_ id: UInt16, _ value: String) -> IAP2Parameter {
        IAP2Parameter(id: id, value: Data(value.utf8) + Data([0]))
    }
    public static func strings(_ id: UInt16, _ values: [String]) -> IAP2Parameter {
        IAP2Parameter(id: id, value: values.reduce(into: Data()) { $0.append(Data($1.utf8)); $0.append(0) })
    }
    public static func u8(_ id: UInt16, _ value: UInt8) -> IAP2Parameter { IAP2Parameter(id: id, value: Data([value])) }
    public static func u16(_ id: UInt16, _ value: UInt16) -> IAP2Parameter {
        IAP2Parameter(id: id, value: Data([UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]))
    }
    public static func u32(_ id: UInt16, _ value: UInt32) -> IAP2Parameter {
        IAP2Parameter(id: id, value: Data((0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) }))
    }
    public static func void(_ id: UInt16) -> IAP2Parameter { IAP2Parameter(id: id, value: Data()) }
    public static func bytes(_ id: UInt16, _ value: Data) -> IAP2Parameter { IAP2Parameter(id: id, value: value) }
    public static func u16List(_ id: UInt16, _ values: [UInt16]) -> IAP2Parameter {
        IAP2Parameter(id: id, value: Data(values.flatMap { [UInt8(truncatingIfNeeded: $0 >> 8), UInt8(truncatingIfNeeded: $0)] }))
    }
    public static func group(_ id: UInt16, _ values: [IAP2Parameter]) throws -> IAP2Parameter {
        IAP2Parameter(id: id, value: try values.reduce(into: Data()) { $0.append(try $1.encoded()) })
    }

    // Readers (PlayPort Iap2WireCodec.read*).
    public static func readString(_ value: Data) throws -> String {
        guard let last = value.last, last == 0 else { throw ProtocolError.malformed("CSM string is not NUL terminated") }
        guard let string = String(data: value.dropLast(), encoding: .utf8) else { throw ProtocolError.malformed("CSM string is not UTF-8") }
        return string
    }
    public static func readU8(_ value: Data) throws -> UInt8 {
        guard value.count == 1, let byte = value.first else { throw ProtocolError.malformed("CSM u8 length \(value.count)") }
        return byte
    }
}

/// Parsed 0x4300 CarPlayAvailability (PlayPort `Iap2CarPlayMessages.availability`).
public struct CarPlayAvailability: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public var available: Bool?
        public var identifier: String?
    }
    public var wired: Entry?
    public var wireless: Entry?
    public var themeAssets: Entry?
}

public enum WirelessMessages {
    // MARK: Identification (0x1D01)

    /// PlayPort `MESSAGES_SENT_BY_ACCESSORY` minus 0xAE03 plus 0x5703 (wireless); the Start/Stop*Updates
    /// entries are only declared when subscriptions are sent, so the declaration matches what is sent.
    public static func messagesSentByAccessory(includingSubscriptions: Bool) -> [UInt16] {
        var list: [UInt16] = [0xaa01, 0xaa03]
        if includingSubscriptions {
            list += [0x5000, 0x5002, 0x5200, 0x5203, 0xae00, 0xae02, 0x4157, 0x4159, 0x4154, 0x4156]
        }
        return list + [0x4301, 0x5703]
    }

    /// PlayPort `MESSAGES_RECEIVED_FROM_PHONE` plus `WIRELESS_PHONE_MESSAGES` (0x4E0D 0x4E0E 0x5702).
    public static func messagesReceivedFromDevice(includingSubscriptions: Bool) -> [UInt16] {
        var list: [UInt16] = [0xaa00, 0xaa02, 0xaa04, 0xaa05, 0xea00, 0xea01]
        if includingSubscriptions { list += [0x5001, 0x5201, 0x5202, 0xae01, 0x4158, 0x4155] }
        return list + [0x4300, 0x4e0d, 0x4e0e, 0x5702]
    }

    /// PlayPort wireless `identificationInformation` (Iap2IdentificationClient.kt): no USB host component,
    /// Bluetooth transport component (17), WirelessCarPlay transport component (24) carrying the SSID.
    public static func identificationInformation(_ c: AccessoryIdentificationConfiguration, serialNumber: String,
                                                 bluetoothAddress: [UInt8], ssid: String,
                                                 includingSubscriptions: Bool) throws -> IAP2Message {
        guard bluetoothAddress.count == 6 else { throw ProtocolError.malformed("Bluetooth address must be 6 bytes") }
        for value in [c.name, c.modelIdentifier, c.manufacturer, serialNumber, c.firmwareVersion, c.hardwareVersion,
                      c.currentLanguage, ssid] + c.supportedLanguages {
            guard !value.trimmingCharacters(in: .whitespaces).isEmpty, !value.contains("\0") else {
                throw ProtocolError.malformed("identification strings must be non-blank and contain no NUL")
            }
        }
        var fields: [IAP2Parameter] = [
            IAP2Param.string(0, c.name),
            IAP2Param.string(1, c.modelIdentifier),
            IAP2Param.string(2, c.manufacturer),
            IAP2Param.string(3, serialNumber),
            IAP2Param.string(4, c.firmwareVersion),
            IAP2Param.string(5, c.hardwareVersion),
            IAP2Param.u16List(6, c.messagesSentOverride ?? messagesSentByAccessory(includingSubscriptions: includingSubscriptions)),
            IAP2Param.u16List(7, c.messagesReceivedOverride ?? messagesReceivedFromDevice(includingSubscriptions: includingSubscriptions)),
            IAP2Param.u8(8, c.powerProvidingCapability),
            IAP2Param.u16(9, c.maximumCurrentDrawnFromDevice),
        ]
        if let ea = c.externalAccessoryProtocol {
            fields.append(try IAP2Param.group(10, [IAP2Param.u8(0, ea.identifier), IAP2Param.string(1, ea.name),
                                                   IAP2Param.u8(2, ea.matchAction)]))
        }
        fields.append(IAP2Param.string(12, c.currentLanguage))
        fields.append(IAP2Param.strings(13, c.supportedLanguages))
        fields.append(try IAP2Param.group(17, [
            IAP2Param.u16(0, c.bluetoothComponentIdentifier),
            IAP2Param.string(1, c.bluetoothComponentName),
            IAP2Param.void(2),
            IAP2Param.bytes(3, Data(bluetoothAddress)),
            IAP2Param.string(4, c.bluetoothTransportName),
            IAP2Param.void(5),
        ]))
        fields.append(try IAP2Param.group(24, [
            IAP2Param.u16(0, c.wirelessCarPlayComponentIdentifier),
            IAP2Param.string(1, ssid),
            IAP2Param.void(2),
            IAP2Param.u16(3, c.wirelessCarPlayTransportIdentifier),
            IAP2Param.void(4),
            IAP2Param.void(5),
        ]))
        if let rg = c.routeGuidanceDisplay {
            fields.append(try IAP2Param.group(30, [
                IAP2Param.u16(0, rg.identifier),
                IAP2Param.string(1, rg.name),
                IAP2Param.u16(2, rg.maxCurrentRoadNameLength),
                IAP2Param.u16(4, rg.maxAfterManeuverRoadNameLength),
                IAP2Param.u16(6, rg.maxGuidanceManeuverStorageCapacity),
            ]))
        }
        return IAP2Message(id: IAP2MessageID.identificationInformation, parameters: fields)
    }

    // MARK: Authentication (0xAA01 / 0xAA03)

    public static func authenticationCertificate(_ certificate: Data) -> IAP2Message {
        IAP2Message(id: IAP2MessageID.authenticationCertificate, parameters: [IAP2Param.bytes(0, certificate)])
    }

    public static func authenticationResponse(_ signature: Data) -> IAP2Message {
        IAP2Message(id: IAP2MessageID.authenticationResponse, parameters: [IAP2Param.bytes(0, signature)])
    }

    // MARK: Subscriptions (PlayPort Iap2ControlMessages.subscriptions)

    public static func subscriptions() throws -> [IAP2Message] {
        [
            IAP2Message(id: IAP2MessageID.startNowPlayingUpdates, parameters: [
                try IAP2Param.group(0, [1, 4, 6, 12, 26].map { IAP2Param.void($0) }),
                try IAP2Param.group(1, [0, 1, 7].map { IAP2Param.void($0) }),
            ]),
            IAP2Message(id: IAP2MessageID.startRouteGuidanceUpdates, parameters: [
                IAP2Param.u16(0, 42), IAP2Param.void(1), IAP2Param.void(2),
            ]),
            IAP2Message(id: IAP2MessageID.startPowerUpdates, parameters: [4, 5, 6].map { IAP2Param.void($0) }),
            IAP2Message(id: IAP2MessageID.startCommunicationsUpdates, parameters: [0, 4, 5].map { IAP2Param.void($0) }),
            IAP2Message(id: IAP2MessageID.startCallStateUpdates, parameters: [0, 1, 2, 3, 4, 11].map { IAP2Param.void($0) }),
        ]
    }

    // MARK: Wi-Fi configuration (0x5703)

    /// PlayPort `Iap2WirelessMessages.accessoryWiFiConfiguration`: `{0 BSSID (optional), 1 SSID, 2 passphrase, 3 u8 security, 4 u8 channel}`.
    public static func accessoryWiFiConfiguration(ssid: String, passphrase: String, securityType: UInt8, channel: UInt8,
                                                  bssid: Data? = nil) -> IAP2Message {
        var fields: [IAP2Parameter] = []
        if let bssid { fields.append(IAP2Param.bytes(0, bssid)) }
        fields += [IAP2Param.string(1, ssid), IAP2Param.string(2, passphrase),
                   IAP2Param.u8(3, securityType), IAP2Param.u8(4, channel)]
        return IAP2Message(id: IAP2MessageID.accessoryWiFiConfigurationInformation, parameters: fields)
    }

    // MARK: CarPlayStartSession (0x4301)

    public struct WirelessSessionParameters: Equatable, Sendable {
        public var ssid: String
        public var passphrase: String
        public var channel: UInt8
        public var ipAddresses: [String]
        public var securityType: UInt8
        public init(ssid: String, passphrase: String, channel: UInt8, ipAddresses: [String], securityType: UInt8) {
            self.ssid = ssid; self.passphrase = passphrase; self.channel = channel
            self.ipAddresses = ipAddresses; self.securityType = securityType
        }
    }

    /// PlayPort `Iap2CarPlayMessages.startSession` (wireless: no wired group 0).
    public static func carPlayStartSession(wireless: WirelessSessionParameters?, airPlayPort: UInt32,
                                           deviceIdentifier: String?, publicKey: String,
                                           sourceVersion: String) throws -> IAP2Message {
        guard airPlayPort >= 1 && airPlayPort <= 0xffff else { throw ProtocolError.malformed("airPlayPort must be in 1...65535") }
        var fields: [IAP2Parameter] = []
        if let wireless {
            fields.append(try IAP2Param.group(1, [IAP2Param.string(0, wireless.ssid), IAP2Param.string(1, wireless.passphrase),
                                                  IAP2Param.u8(2, wireless.channel)]
                                                 + wireless.ipAddresses.map { IAP2Param.string(3, $0) }
                                                 + [IAP2Param.u8(4, wireless.securityType)]))
        }
        fields.append(IAP2Param.u32(2, airPlayPort))
        if let deviceIdentifier { fields.append(IAP2Param.string(3, deviceIdentifier)) }
        fields.append(IAP2Param.string(4, publicKey))
        fields.append(IAP2Param.string(5, sourceVersion))
        return IAP2Message(id: IAP2MessageID.carPlayStartSession, parameters: fields)
    }

    // MARK: Decoders

    /// 0x1D03: the IDs of the rejected parameters (PlayPort reads the body's parameter IDs).
    public static func rejectedParameterIDs(_ frame: IAP2ControlFrame) throws -> [UInt16] {
        try frame.parameters().map(\.id)
    }

    /// 0xAA02 challenge: parameter 0.
    public static func challenge(_ frame: IAP2ControlFrame) throws -> Data {
        guard let value = try frame.parameters().first(where: { $0.id == 0 })?.value else {
            throw ProtocolError.malformed("challenge parameter 0 missing")
        }
        return value
    }

    /// 0x4E0D: `{0 u8 availability}` with 0/1 semantics (PlayPort `wirelessCarPlayAvailability`).
    public static func wirelessCarPlayAvailability(_ frame: IAP2ControlFrame) throws -> Bool {
        guard let value = try frame.parameters().first(where: { $0.id == 0 })?.value else {
            throw ProtocolError.malformed("WirelessCarPlayUpdate parameter 0 missing")
        }
        switch try IAP2Param.readU8(value) {
        case 0: return false
        case 1: return true
        case let other: throw ProtocolError.malformed("WirelessCarPlayUpdate availability must be 0 or 1, got \(other)")
        }
    }

    /// 0x4E0E: `{0 str bluetoothMAC, 1 str usbTransportIdentifier}` (PlayPort `deviceTransportIdentifier`).
    public static func deviceTransportIdentifiers(_ frame: IAP2ControlFrame) throws -> (bluetooth: String?, usb: String?) {
        let parameters = try frame.parameters()
        let bluetooth = try parameters.first(where: { $0.id == 0 }).map { try IAP2Param.readString($0.value) }
        let usb = try parameters.first(where: { $0.id == 1 }).map { try IAP2Param.readString($0.value) }
        return (bluetooth, usb)
    }

    /// 0x4300 groups 0 wired / 1 wireless / 2 themeAssets (PlayPort `availability`).
    public static func carPlayAvailability(_ frame: IAP2ControlFrame) throws -> CarPlayAvailability {
        let parameters = try frame.parameters()
        func entry(_ id: UInt16, label: String, hasIdentifier: Bool) throws -> CarPlayAvailability.Entry? {
            guard let group = parameters.first(where: { $0.id == id }) else { return nil }
            let nested = try IAP2Parameter.parse(group.value)
            var result = CarPlayAvailability.Entry()
            if let raw = nested.first(where: { $0.id == 0 })?.value {
                let value = try IAP2Param.readU8(raw)
                guard value <= 1 else { throw ProtocolError.malformed("\(label) availability must be 0 or 1, got \(value)") }
                result.available = value == 1
            }
            if hasIdentifier, let raw = nested.first(where: { $0.id == 1 })?.value {
                result.identifier = try IAP2Param.readString(raw)
            }
            return result
        }
        return CarPlayAvailability(wired: try entry(0, label: "wired", hasIdentifier: true),
                                   wireless: try entry(1, label: "wireless", hasIdentifier: true),
                                   themeAssets: try entry(2, label: "themeAssets", hasIdentifier: false))
    }

    // MARK: Helpers

    /// Parses "AA:BB:CC:DD:EE:FF" (PlayPort `Iap2WirelessIdentification` MAC_ADDRESS regex).
    public static func parseMACAddress(_ text: String) -> [UInt8]? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 6 else { return nil }
        var bytes: [UInt8] = []
        for part in parts {
            guard part.count == 2, part.allSatisfy(\.isHexDigit), let value = UInt8(part, radix: 16) else { return nil }
            bytes.append(value)
        }
        return bytes
    }

    public static func formatMACAddress(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}

// Secret hygiene: the synthesized description / reflection would print the passphrase.
extension WirelessMessages.WirelessSessionParameters: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var customMirror: Mirror {
        Mirror(self, children: ["ssid": ssid, "passphrase": redactedPassphrase(passphrase), "channel": channel,
                                "ipAddresses": ipAddresses, "securityType": securityType], displayStyle: .struct)
    }
    public var description: String { redactedDescription(customMirror, typeName: "WirelessSessionParameters") }
    public var debugDescription: String { description }
}
