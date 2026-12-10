// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import TDSCarKitCore
@testable import WirelessCarPlay

/// Vectors ported from PlayPort protocol/src/test/java/com/shilapi/xcertplay/transport/Iap2WirelessControlClientTest.kt
/// and Iap2RouteGuidanceSubscriptionTest.kt.
enum PlayPortVectors {
    /// `accessoryWiFiConfigurationMatchesLiviVector`
    static let accessoryWiFiConfiguration = "404000275703000900014c49564900000e00027365637265743132330000050003030005000424"
    /// `carPlayStartSessionMatchesLiviWirelessVector`
    static let carPlayStartSession =
        "40400060430100350001000900004c49564900000e000173656372657431323300000500022400100003"
        + "3139322e3136382e322e31000005000403000800020000c000000a00036465762d3100000b000461"
        + "61626263630000080005312e3000"
    /// `startRouteGuidanceUpdatesRequestsDeclaredComponent` payload.
    static let startRouteGuidanceUpdatesBody: [UInt8] = [0, 6, 0, 0, 0, 42, 0, 4, 0, 1, 0, 4, 0, 2]
}

final class WirelessMessagesTests: XCTestCase {
    private func u16Values(_ data: Data) -> [UInt16] {
        stride(from: 0, to: data.count - 1, by: 2).map { UInt16(data[data.startIndex + $0]) << 8 | UInt16(data[data.startIndex + $0 + 1]) }
    }

    func testAccessoryWiFiConfigurationMatchesPlayPortVector() throws {
        let message = WirelessMessages.accessoryWiFiConfiguration(ssid: "LIVI", passphrase: "secret123",
                                                                  securityType: WiFiSecurityType.wpa3Transition.rawValue, channel: 36)
        XCTAssertEqual(try message.encoded().hexString, PlayPortVectors.accessoryWiFiConfiguration)
        // Port of `accessoryWifiConfigurationOmitsOrIncludesOptionalBssid`.
        XCTAssertNil(message.parameters.first { $0.id == 0 })
        let withBSSID = WirelessMessages.accessoryWiFiConfiguration(ssid: "LIVI", passphrase: "secret", securityType: 3, channel: 36,
                                                                    bssid: Data([1, 2, 3, 4, 5, 6]))
        XCTAssertEqual(withBSSID.parameters.first?.id, 0)
        XCTAssertEqual(withBSSID.parameters.first?.value, Data([1, 2, 3, 4, 5, 6]))
    }

    func testCarPlayStartSessionMatchesPlayPortWirelessVector() throws {
        let message = try WirelessMessages.carPlayStartSession(
            wireless: .init(ssid: "LIVI", passphrase: "secret123", channel: 36, ipAddresses: ["192.168.2.1"], securityType: 3),
            airPlayPort: 49152, deviceIdentifier: "dev-1", publicKey: "aabbcc", sourceVersion: "1.0")
        XCTAssertEqual(try message.encoded().hexString, PlayPortVectors.carPlayStartSession)
        XCTAssertNil(message.parameters.first { $0.id == 0 }, "wireless 0x4301 has no wired group")
    }

    func testStartSessionRepeatsIPAddresses() throws {
        // Port of `carPlayStartSessionSupportsReferenceOptionalFields` (wireless part).
        let message = try WirelessMessages.carPlayStartSession(
            wireless: .init(ssid: "LIVI", passphrase: "secret", channel: 36, ipAddresses: ["192.168.1.1", "192.168.1.2"], securityType: 3),
            airPlayPort: 7000, deviceIdentifier: "dev-1", publicKey: "pub", sourceVersion: "1.0")
        let wireless = try IAP2Parameter.parse(XCTUnwrap(message.parameters.first { $0.id == 1 }).value)
        XCTAssertEqual(wireless.filter { $0.id == 3 }.map(\.value), [Data("192.168.1.1\0".utf8), Data("192.168.1.2\0".utf8)])
        XCTAssertEqual(message.parameters.first { $0.id == 2 }?.value, Data([0, 0, 0x1b, 0x58]))
    }

    func testSubscriptionsMatchPlayPort() throws {
        let subscriptions = try WirelessMessages.subscriptions()
        XCTAssertEqual(subscriptions.map(\.id), [0x5000, 0x5200, 0xae00, 0x4157, 0x4154])
        let routeGuidance = try XCTUnwrap(subscriptions.first { $0.id == 0x5200 })
        XCTAssertEqual([UInt8](try routeGuidance.encoded().dropFirst(6)), PlayPortVectors.startRouteGuidanceUpdatesBody)
        let nowPlaying = try XCTUnwrap(subscriptions.first)
        XCTAssertEqual(try IAP2Parameter.parse(nowPlaying.parameters[0].value).map(\.id), [1, 4, 6, 12, 26])
        XCTAssertEqual(try IAP2Parameter.parse(nowPlaying.parameters[1].value).map(\.id), [0, 1, 7])
        XCTAssertEqual(subscriptions[2].parameters.map(\.id), [4, 5, 6])
        XCTAssertEqual(subscriptions[3].parameters.map(\.id), [0, 4, 5])
        XCTAssertEqual(subscriptions[4].parameters.map(\.id), [0, 1, 2, 3, 4, 11])
    }

    /// Port of `wirelessIdentificationAdvertisesTransportComponentsWithoutUsbHost` and
    /// `identificationDeclaresRouteGuidanceDisplayComponent`, plus the full field order.
    func testWirelessIdentificationMatchesPlayPort() throws {
        var configuration = AccessoryIdentificationConfiguration()
        configuration.name = "LIVI"; configuration.modelIdentifier = "LIVI"; configuration.manufacturer = "LIVI"
        let message = try WirelessMessages.identificationInformation(
            configuration, serialNumber: "0123456", bluetoothAddress: [0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff], ssid: "LIVI",
            includingSubscriptions: true)
        XCTAssertEqual(message.id, 0x1d01)
        let parameters = message.parameters
        XCTAssertEqual(parameters.map(\.id), [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 13, 17, 24, 30])
        XCTAssertNil(parameters.first { $0.id == 16 })
        XCTAssertEqual(parameters.first { $0.id == 8 }?.value, Data([0]))
        XCTAssertEqual(parameters.first { $0.id == 9 }?.value, Data([0, 20]))
        XCTAssertEqual(parameters.first { $0.id == 3 }?.value, Data("0123456\0".utf8))
        XCTAssertEqual(parameters.first { $0.id == 5 }?.value, Data("1.0\0".utf8))
        XCTAssertEqual(parameters.first { $0.id == 13 }?.value, Data("en\0".utf8))

        let ea = try IAP2Parameter.parse(XCTUnwrap(parameters.first { $0.id == 10 }).value)
        XCTAssertEqual(ea, [IAP2Param.u8(0, 1), IAP2Param.string(1, "com.shilapi.xcertplay"), IAP2Param.u8(2, 0)])

        let bluetooth = try IAP2Parameter.parse(XCTUnwrap(parameters.first { $0.id == 17 }).value)
        XCTAssertEqual(bluetooth.map(\.id), [0, 1, 2, 3, 4, 5])
        XCTAssertEqual(bluetooth.first { $0.id == 0 }?.value, Data([0, 0]))
        XCTAssertEqual(bluetooth.first { $0.id == 1 }?.value, Data("blue\0".utf8))
        XCTAssertEqual(bluetooth.first { $0.id == 3 }?.value, Data([0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff]))
        XCTAssertEqual(bluetooth.first { $0.id == 4 }?.value, Data("blue\0".utf8))

        let wireless = try IAP2Parameter.parse(XCTUnwrap(parameters.first { $0.id == 24 }).value)
        XCTAssertEqual(wireless.map(\.id), [0, 1, 2, 3, 4, 5])
        XCTAssertEqual(wireless.first { $0.id == 0 }?.value, Data([0, 1]))
        XCTAssertEqual(wireless.first { $0.id == 1 }?.value, Data("LIVI\0".utf8))
        XCTAssertEqual(wireless.first { $0.id == 3 }?.value, Data([0, 1]))

        let routeGuidance = try IAP2Parameter.parse(XCTUnwrap(parameters.first { $0.id == 30 }).value)
        XCTAssertEqual(routeGuidance.first { $0.id == 0 }?.value, Data([0, 42]))
        XCTAssertEqual(routeGuidance.first { $0.id == 1 }?.value, Data("RouteGuidance\0".utf8))
        XCTAssertEqual(routeGuidance.first { $0.id == 6 }?.value, Data([0, 8]))

        let sent = u16Values(try XCTUnwrap(parameters.first { $0.id == 6 }).value)
        let received = u16Values(try XCTUnwrap(parameters.first { $0.id == 7 }).value)
        XCTAssertEqual(sent, [0xaa01, 0xaa03, 0x5000, 0x5002, 0x5200, 0x5203, 0xae00, 0xae02,
                              0x4157, 0x4159, 0x4154, 0x4156, 0x4301, 0x5703])
        XCTAssertFalse(sent.contains(0xae03))
        XCTAssertEqual(received, [0xaa00, 0xaa02, 0xaa04, 0xaa05, 0xea00, 0xea01, 0x5001, 0x5201, 0x5202,
                                  0xae01, 0x4158, 0x4155, 0x4300, 0x4e0d, 0x4e0e, 0x5702])
    }

    func testIdentificationWithoutSubscriptionsDeclaresOnlyWhatIsSent() throws {
        let message = try WirelessMessages.identificationInformation(
            AccessoryIdentificationConfiguration(), serialNumber: "1", bluetoothAddress: [1, 2, 3, 4, 5, 6], ssid: "Net",
            includingSubscriptions: false)
        let sent = u16Values(try XCTUnwrap(message.parameters.first { $0.id == 6 }).value)
        XCTAssertEqual(sent, [0xaa01, 0xaa03, 0x4301, 0x5703])
        let received = u16Values(try XCTUnwrap(message.parameters.first { $0.id == 7 }).value)
        XCTAssertEqual(received, [0xaa00, 0xaa02, 0xaa04, 0xaa05, 0xea00, 0xea01, 0x4300, 0x4e0d, 0x4e0e, 0x5702])
    }

    func testIdentificationRejectsBlankOrNulStrings() {
        var configuration = AccessoryIdentificationConfiguration()
        configuration.name = " "
        XCTAssertThrowsError(try WirelessMessages.identificationInformation(
            configuration, serialNumber: "1", bluetoothAddress: [1, 2, 3, 4, 5, 6], ssid: "Net", includingSubscriptions: true))
        XCTAssertThrowsError(try WirelessMessages.identificationInformation(
            AccessoryIdentificationConfiguration(), serialNumber: "1", bluetoothAddress: [1, 2, 3, 4, 5, 6], ssid: "a\0b",
            includingSubscriptions: true))
    }

    func testDecoders() throws {
        // Port of `wirelessCarPlayAvailabilityUsesBooleanReferenceSemantics`.
        func update(_ value: UInt8) throws -> IAP2ControlFrame { try IAP2ControlFrame(IAP2Message(id: 0x4e0d, parameters: [IAP2Param.u8(0, value)])) }
        XCTAssertFalse(try WirelessMessages.wirelessCarPlayAvailability(update(0)))
        XCTAssertTrue(try WirelessMessages.wirelessCarPlayAvailability(update(1)))
        XCTAssertThrowsError(try WirelessMessages.wirelessCarPlayAvailability(update(2)))

        let identifiers = try WirelessMessages.deviceTransportIdentifiers(IAP2ControlFrame(IAP2Message(
            id: 0x4e0e, parameters: [IAP2Param.string(0, "F0:99:B6:00:00:01")])))
        XCTAssertEqual(identifiers.bluetooth, "F0:99:B6:00:00:01")
        XCTAssertNil(identifiers.usb)

        let availability = try WirelessMessages.carPlayAvailability(IAP2ControlFrame(IAP2Message(id: 0x4300, parameters: [
            try IAP2Param.group(1, [IAP2Param.u8(0, 1), IAP2Param.string(1, "bt-id")]),
            try IAP2Param.group(2, [IAP2Param.u8(0, 0)]),
        ])))
        XCTAssertNil(availability.wired)
        XCTAssertEqual(availability.wireless, CarPlayAvailability.Entry(available: true, identifier: "bt-id"))
        XCTAssertEqual(availability.themeAssets, CarPlayAvailability.Entry(available: false, identifier: nil))

        let rejected = try WirelessMessages.rejectedParameterIDs(IAP2ControlFrame(IAP2Message(
            id: 0x1d03, parameters: [IAP2Param.void(17), IAP2Param.void(24)])))
        XCTAssertEqual(rejected, [17, 24])
    }

    func testMACAddressParsing() {
        XCTAssertEqual(WirelessMessages.parseMACAddress("aa:BB:01:02:03:ff"), [0xaa, 0xbb, 1, 2, 3, 0xff])
        XCTAssertNil(WirelessMessages.parseMACAddress("aa:bb:cc:dd:ee"))
        XCTAssertNil(WirelessMessages.parseMACAddress("aa-bb-cc-dd-ee-ff"))
        XCTAssertNil(WirelessMessages.parseMACAddress("dev-1"))
        XCTAssertEqual(WirelessMessages.formatMACAddress([0xaa, 1, 2, 3, 4, 5]), "AA:01:02:03:04:05")
    }

    func testConfigurationValidation() {
        var configuration = Harness.playPortVectorConfiguration()
        XCTAssertEqual(configuration.validationProblems(), [])
        configuration.wifi.passphrase = ""
        XCTAssertEqual(configuration.validationProblems().count, 1, "secured network needs a passphrase")
        configuration.wifi.security = .none
        XCTAssertEqual(configuration.validationProblems().count, 1, "open network needs allowOpenNetwork")
        configuration.allowOpenNetwork = true
        XCTAssertEqual(configuration.validationProblems(), [])
        configuration.receiver.publicKeyHex = ""
        XCTAssertEqual(configuration.validationProblems().count, 1)
        configuration.startSessionEncoding = .tdsCompatible
        XCTAssertEqual(configuration.validationProblems(), [])
    }

    func testPassphraseIsRedactedInDescriptionsMirrorsAndDumps() {
        let secret = "Xq7-very-secret-passphrase"
        let wifi = WiFiNetworkConfiguration(ssid: "LIVI", passphrase: secret, security: .wpaWpa2, channel: 6)
        var configuration = Harness.playPortVectorConfiguration()
        configuration.wifi = wifi
        let parameters = WirelessMessages.WirelessSessionParameters(ssid: "LIVI", passphrase: secret, channel: 6,
                                                                    ipAddresses: ["192.168.2.1"], securityType: 2)

        func assertRedacted<T>(_ value: T, file: StaticString = #filePath, line: UInt = #line) {
            var dumped = ""
            dump(value, to: &dumped)
            let renderings = ["\(value)", String(describing: value), String(reflecting: value), dumped, "\([value])",
                              Mirror(reflecting: value).children.map { "\($0.value)" }.joined()]
            for text in renderings {
                XCTAssertFalse(text.contains(secret), "passphrase leaked: \(text)", file: file, line: line)
                XCTAssertTrue(text.contains("LIVI"), "rendering lost its content: \(text)", file: file, line: line)
            }
            XCTAssertTrue(dumped.contains("redacted"), file: file, line: line)
        }
        assertRedacted(wifi)
        assertRedacted(configuration)
        assertRedacted(parameters)
        XCTAssertEqual(configuration.wifi.passphrase, secret, "the value itself is untouched")
    }
}
