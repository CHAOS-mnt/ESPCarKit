// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import TDSCarKitCore
@testable import WirelessCarPlay

final class WirelessCarPlaySessionTests: XCTestCase {
    private let playPortOrder: [UInt16] = [0x1d01, 0xaa01, 0xaa03, 0x5000, 0x5200, 0xae00, 0x4157, 0x4154, 0x5703, 0x4301, 0x5703]

    private func assertNoSecretsLogged(_ harness: Harness, file: StaticString = #filePath, line: UInt = #line) {
        let text = harness.session.log.map(\.message).joined(separator: "\n")
        XCTAssertFalse(text.contains(harness.session.configuration.wifi.passphrase), "passphrase logged", file: file, line: line)
        XCTAssertFalse(text.lowercased().contains(testChallenge.hexString), "challenge logged", file: file, line: line)
        XCTAssertFalse(text.lowercased().contains(harness.authenticator.certificate.prefix(16).hexString), "certificate logged",
                       file: file, line: line)
        XCTAssertFalse(text.lowercased().contains(FakeAuthenticator.expectedSignature(for: testChallenge).prefix(16).hexString),
                       "signature logged", file: file, line: line)
    }

    func testHappyPathPlayPortOrderWithExactBytes() throws {
        let harness = Harness()
        harness.chunking = .sizes([1, 3, 7, 64, 2])
        harness.phone.scriptPlayPortOrder()
        let peer = harness.connect()
        harness.run(for: 2000)

        XCTAssertEqual(harness.accessoryMessageOrder, playPortOrder)
        // 0x5703 and 0x4301 match PlayPort's LIVI vectors byte for byte.
        let wifi = harness.phone.received(0x5703)
        XCTAssertEqual(wifi.count, 2)
        XCTAssertTrue(wifi.allSatisfy { $0.encoded.hexString == PlayPortVectors.accessoryWiFiConfiguration })
        XCTAssertEqual(try XCTUnwrap(harness.phone.received(0x4301).first).encoded.hexString, PlayPortVectors.carPlayStartSession)
        // 0x1D01: wireless components, adapter address from the transport peer.
        let identification = try XCTUnwrap(harness.phone.received(0x1d01).first).parameters()
        XCTAssertNil(identification.first { $0.id == 16 })
        let bluetooth = try IAP2Parameter.parse(XCTUnwrap(identification.first { $0.id == 17 }).value)
        XCTAssertEqual(bluetooth.first { $0.id == 3 }?.value, Data(WirelessMessages.parseMACAddress(peer.localAddress!)!))
        let wireless = try IAP2Parameter.parse(XCTUnwrap(identification.first { $0.id == 24 }).value)
        XCTAssertEqual(wireless.first { $0.id == 1 }?.value, Data("LIVI\0".utf8))
        // Certificate and signature.
        let certificate = try XCTUnwrap(harness.phone.received(0xaa01).first).parameters()
        XCTAssertEqual(certificate, [IAP2Param.bytes(0, harness.authenticator.certificate)])
        XCTAssertEqual(harness.authenticator.challenges, [testChallenge])

        let status = harness.session.status
        XCTAssertEqual(status.stage, .postTransportWiFiConfigurationSent)
        XCTAssertEqual(status.linkState, .normal)
        XCTAssertEqual(status.identification, .accepted)
        XCTAssertEqual(status.authentication, .succeeded)
        XCTAssertEqual(status.wirelessCarPlayAvailable, true)
        XCTAssertEqual(status.phoneBluetoothAddress, "F0:99:B6:00:00:01")
        XCTAssertEqual(status.phoneUSBTransportIdentifier, "usb-0001")
        XCTAssertEqual(status.carPlayAvailability?.wireless?.available, true)
        XCTAssertEqual(status.identificationBluetoothAddress, "AA:BB:CC:DD:EE:01")
        XCTAssertEqual(status.identificationBluetoothAddressSource, "adapter local address")
        XCTAssertEqual(status.receivedMessageOrder, [0x1d00, 0x1d02, 0xaa00, 0xaa02, 0xaa05, 0x5702, 0x4300, 0x4e0d, 0x4e0e])
        XCTAssertEqual(status.counters.startSessionsSent, 1)
        XCTAssertEqual(status.counters.wifiConfigurationsSent, 2)
        XCTAssertEqual(status.counters.unknownMessages, 0)
        XCTAssertEqual(status.timeouts, [])
        XCTAssertNotNil(status.peerLinkParameters)
        XCTAssertEqual(status.peerLinkParameters?.maxPacketLength, 1024)
        XCTAssertTrue(harness.events.contains(.startSessionSent(count: 1)))
        XCTAssertTrue(harness.events.contains(.ready))
        XCTAssertFalse(harness.session.trace.isEmpty)
        assertNoSecretsLogged(harness)

        // The certificate (1500 B) had to be fragmented to the phone's maxPacketLength 1024 - 10.
        XCTAssertGreaterThan(harness.transport.sentChunks.count, 1)
        harness.run(for: 60_000)
        XCTAssertEqual(harness.session.status.timeouts, [], "no timeouts once 0x4301 was sent")
        XCTAssertEqual(harness.session.status.linkState, .normal, "link stays up")
    }

    func testAuthenticationBeforeIdentificationAlsoWorks() {
        let harness = Harness()
        harness.phone.scriptPlayPortOrder(authenticationFirst: true)
        harness.connect()
        harness.run(for: 2000)
        XCTAssertEqual(harness.accessoryMessageOrder,
                       [0xaa01, 0xaa03, 0x1d01, 0x5000, 0x5200, 0xae00, 0x4157, 0x4154, 0x5703, 0x4301, 0x5703])
        XCTAssertEqual(harness.session.status.stage, .postTransportWiFiConfigurationSent)
        XCTAssertEqual(harness.session.status.receivedMessageOrder.prefix(5), [0xaa00, 0xaa02, 0xaa05, 0x1d00, 0x1d02])
    }

    func testEarlyControlMessagesAreDeferredUntilReady() {
        let harness = Harness()
        harness.phone.onLinkUp = { phone in
            phone.send(IAP2MessageID.carPlayAvailability)   // before anything else
            phone.send(IAP2MessageID.startIdentification)
        }
        harness.phone.on(0x1d01) { phone, _ in phone.send(0x1d02); phone.send(0xaa00) }
        harness.phone.on(0xaa01) { phone, _ in phone.send(0xaa02, [IAP2Param.bytes(0, testChallenge)]) }
        harness.phone.on(0xaa03) { phone, frame in phone.answerAuthentication(frame) }
        harness.connect()
        harness.run(for: 1000)
        XCTAssertEqual(harness.accessoryMessageOrder, [0x1d01, 0xaa01, 0xaa03, 0x5000, 0x5200, 0xae00, 0x4157, 0x4154, 0x4301])
        XCTAssertEqual(harness.session.status.stage, .sessionRequested)
    }

    func testIdentificationRejected() {
        let harness = Harness()
        harness.phone.onLinkUp = { $0.send(IAP2MessageID.startIdentification) }
        harness.phone.on(0x1d01) { phone, _ in
            phone.send(0x1d03, [IAP2Param.void(17), IAP2Param.void(24)])
            phone.send(0x4300)
        }
        harness.connect()
        harness.run(for: 1000)
        let status = harness.session.status
        XCTAssertEqual(status.identification, .rejected([17, 24]))
        XCTAssertEqual(status.stage, .identificationRejected)
        XCTAssertTrue(status.lastError?.contains("0x0011,0x0018") ?? false)
        XCTAssertEqual(harness.accessoryMessageOrder, [0x1d01], "no 0x4301 and no subscriptions after a rejection")
        XCTAssertEqual(status.linkState, .normal, "rejection does not tear the link down")
        XCTAssertTrue(harness.events.contains(.identificationRejected([17, 24])))
    }

    func testAuthenticationFailed() {
        let harness = Harness()
        harness.phone.onLinkUp = { $0.send(IAP2MessageID.requestAuthenticationCertificate) }
        harness.phone.on(0xaa01) { phone, _ in phone.send(0xaa02, [IAP2Param.bytes(0, testChallenge)]) }
        harness.phone.on(0xaa03) { phone, _ in phone.send(0xaa04) }
        harness.connect()
        harness.run(for: 1000)
        XCTAssertEqual(harness.session.status.authentication, .failed("phone sent AuthenticationFailed (0xAA04)"))
        XCTAssertEqual(harness.session.status.stage, .authenticationFailed)
        XCTAssertEqual(harness.accessoryMessageOrder, [0xaa01, 0xaa03])
    }

    func testInvalidChallengeAndSigningFailureAreReported() {
        let harness = Harness()
        harness.phone.onLinkUp = { $0.send(0xaa02, [IAP2Param.bytes(0, Data(count: 129))]) }
        harness.connect()
        XCTAssertEqual(harness.session.status.authentication, .failed("invalid challenge length 129"))
        XCTAssertTrue(harness.phone.received.isEmpty, "nothing is answered")

        let signingFails = Harness()
        signingFails.authenticator.failSigning = true
        signingFails.phone.onLinkUp = { $0.send(0xaa02, [IAP2Param.bytes(0, testChallenge)]) }
        signingFails.connect()
        XCTAssertEqual(signingFails.session.status.authentication, .failed("signing failed"))
    }

    func testUnknownMessagesAreSurfacedButNeverAnswered() {
        let harness = Harness()
        harness.phone.onLinkUp = { $0.send(0x4e01, [IAP2Param.u8(0, 1)]) }
        harness.connect()
        harness.run(for: 500)
        XCTAssertTrue(harness.phone.received.isEmpty)
        XCTAssertEqual(harness.session.status.counters.unknownMessages, 1)
        XCTAssertTrue(harness.events.contains { if case .unhandledMessage(let f) = $0 { return f.messageID == 0x4e01 } else { return false } })
        XCTAssertEqual(harness.session.status.linkState, .normal)
    }

    func testSessionCloseMidBootstrapThenReopenRestartsCleanly() {
        let harness = Harness()
        harness.phone.onLinkUp = { $0.send(IAP2MessageID.startIdentification) }
        harness.phone.on(0x1d01) { phone, _ in phone.send(0x1d02); phone.send(0xaa00) }
        harness.connect()
        XCTAssertEqual(harness.accessoryMessageOrder, [0x1d01, 0xaa01])
        harness.transport.closeSession(reason: .linkLost)
        var status = harness.session.status
        XCTAssertEqual(status.stage, .waitingForTransport)
        XCTAssertEqual(status.linkState, .idle)
        XCTAssertEqual(status.identification, .waiting)
        XCTAssertEqual(status.previousLink?.furthestStage, .authenticating)
        XCTAssertTrue(status.previousLink?.endReason.contains("linkLost") ?? false)
        XCTAssertTrue(harness.events.contains(.linkDown(.endOfStream)))
        harness.run(for: 30_000)
        XCTAssertEqual(harness.session.status.timeouts, [], "no timeouts without a link")

        harness.newPhone().scriptPlayPortOrder()
        harness.connect()
        harness.run(for: 2000)
        XCTAssertEqual(harness.accessoryMessageOrder, playPortOrder)
        status = harness.session.status
        XCTAssertEqual(status.stage, .postTransportWiFiConfigurationSent)
        XCTAssertEqual(status.counters.transportSessionsOpened, 2)
        XCTAssertEqual(status.counters.linksEstablished, 2)
        XCTAssertEqual(status.counters.linkFailures, 0)
        XCTAssertEqual(status.peer?.sessionID, 2)
    }

    func testTransportLossIsReportedAndNotFatal() {
        let harness = Harness()
        harness.phone.scriptPlayPortOrder()
        harness.connect()
        harness.run(for: 1000)
        XCTAssertEqual(harness.session.status.stage, .postTransportWiFiConfigurationSent)
        harness.transport.simulateTransportLoss()
        let status = harness.session.status
        XCTAssertTrue(status.isRunning)
        XCTAssertEqual(status.stage, .waitingForTransport)
        XCTAssertEqual(status.transportState, .connecting)
        XCTAssertEqual(status.previousLink?.furthestStage, .postTransportWiFiConfigurationSent)
        XCTAssertEqual(status.previousLink?.startSessionsSent, 1)
        XCTAssertEqual(status.previousLink?.wirelessCarPlayAvailableSeen, true)
        XCTAssertEqual(harness.transport.disconnectCount, 0)
        XCTAssertEqual(harness.transport.resetSessionCount, 0)
    }

    func testTimeoutsAreReportedAsStateWithoutTeardown() {
        let harness = Harness()
        // The phone never answers: no detect sequence, so the link stays in `detecting`.
        harness.session.start()
        harness.transport.openSession()
        harness.scheduler.advance(to: 9_999)
        XCTAssertEqual(harness.session.status.timeouts, [])
        harness.scheduler.advance(to: 10_000)
        XCTAssertEqual(harness.session.status.timeouts, [.identification])
        harness.scheduler.advance(to: 20_000)
        let status = harness.session.status
        XCTAssertEqual(status.timeouts, [.identification, .startSession])
        XCTAssertEqual(status.stage, .linking)
        XCTAssertEqual(status.counters.timeouts, 2)
        XCTAssertNotNil(harness.transport.currentPeer, "transport session left open")
        XCTAssertEqual(harness.transport.resetSessionCount, 0)
        // Detect sequence resent every second meanwhile.
        let detects = Wire.parse(harness.transport.takeOutbound()).filter { $0 == .presence }.count
        XCTAssertEqual(detects, 21)
        XCTAssertTrue(harness.events.contains(.timeout(.startSession)))
    }

    func testAuthenticationTimeoutCountsFromLinkUp() {
        let harness = Harness()
        harness.phone.onLinkUp = { $0.send(IAP2MessageID.startIdentification) }
        harness.phone.on(0x1d01) { phone, _ in phone.send(0x1d02) }
        harness.connect()
        harness.run(for: 29_000)
        XCTAssertEqual(harness.session.status.timeouts, [.startSession])
        harness.run(for: 1_500)
        XCTAssertEqual(harness.session.status.timeouts, [.startSession, .authentication])
        XCTAssertEqual(harness.session.status.stage, .authenticating)
    }

    func testLossyTransportStillConverges() {
        for seed in [UInt64(1), 7, 42] {
            let harness = Harness()
            let lossy = LossyLink(seed: seed, dropRate: 0.12, duplicateRate: 0.08, reorderRate: 0.08)
            // Real RFCOMM never loses bytes; this exercises the link's recovery during the data phase only.
            lossy.enabled = false
            harness.lossy = lossy
            harness.phone.scriptPlayPortOrder()
            let phone = harness.phone
            let original = phone.onLinkUp
            phone.onLinkUp = { phone in
                lossy.enabled = true
                original?(phone)
            }
            harness.connect()
            harness.run(for: 120_000)
            XCTAssertGreaterThanOrEqual(harness.session.status.stage, .sessionRequested, "seed \(seed): \(harness.session.status.stage)")
            XCTAssertEqual(Array(harness.accessoryMessageOrder.prefix(10)), Array(playPortOrder.prefix(10)), "seed \(seed)")
            XCTAssertGreaterThan(lossy.dropped + lossy.duplicated + lossy.reordered, 0)
            XCTAssertGreaterThan(harness.session.status.counters.retransmissions + harness.session.status.counters.duplicatePackets, 0)
            XCTAssertEqual(harness.session.status.linkState, .normal, "seed \(seed)")
        }
    }

    func testCorruptBytesOnTheWireAreSurvived() {
        let harness = Harness()
        harness.phone.scriptPlayPortOrder()
        harness.session.start()
        harness.transport.openSession()
        harness.phone.start()
        // Deliver the phone's opening (detect + SYN), then garbage, then continue normally.
        harness.transport.inject(harness.phone.takeOutput())
        harness.transport.inject(Data([0x00, 0xff, 0x12, 0x40, 0x40]))
        harness.run(for: 5000)
        XCTAssertEqual(harness.session.status.stage, .postTransportWiFiConfigurationSent)
        XCTAssertGreaterThan(harness.session.status.counters.resyncs, 0)
    }

    func testLinkFailureIsReportedAndOptionallyResetsTransport() {
        let harness = Harness()
        harness.phone.onLinkUp = { phone in phone.send(IAP2MessageID.startIdentification) }
        harness.connect()
        harness.transport.inject(Wire.packet(0x10, seq: 0x31, ack: 99))
        XCTAssertEqual(harness.session.status.stage, .linkFailed)
        XCTAssertEqual(harness.session.status.linkState, .dead(.peerReset))
        XCTAssertEqual(harness.session.status.counters.linkFailures, 1)
        XCTAssertEqual(harness.transport.resetSessionCount, 0, "default policy only reports")

        var configuration = Harness.playPortVectorConfiguration()
        configuration.linkFailurePolicy = .resetTransportSession
        let resetting = Harness(configuration: configuration)
        resetting.connect()
        resetting.transport.inject(Wire.detect + Wire.packet(0x10, seq: 1, ack: 0))
        XCTAssertEqual(resetting.transport.resetSessionCount, 1)
        XCTAssertEqual(resetting.session.status.stage, .linking, "fresh link on the reopened session")
        XCTAssertEqual(resetting.session.status.peer?.sessionID, 2)
        XCTAssertTrue(resetting.session.status.previousLink?.endReason.contains("peer sent iAP2 reset") ?? false)
    }

    func testBluetoothAddressPolicies() throws {
        func identificationAddress(_ policy: BluetoothAddressPolicy, deviceIdentifier: String = "02:11:22:33:44:55",
                                   localAddress: String? = "AA:BB:CC:DD:EE:01") throws -> (Data?, String?) {
            var configuration = Harness.playPortVectorConfiguration()
            configuration.receiver.deviceIdentifier = deviceIdentifier
            configuration.identification.bluetoothAddressPolicy = policy
            let harness = Harness(configuration: configuration)
            harness.phone.onLinkUp = { $0.send(IAP2MessageID.startIdentification) }
            harness.connect(peer: AccessoryTransportPeer(sessionID: 9, localAddress: localAddress))
            guard let frame = harness.phone.received(0x1d01).first else {
                return (nil, harness.session.status.lastError)
            }
            let group = try IAP2Parameter.parse(XCTUnwrap(frame.parameters().first { $0.id == 17 }).value)
            return (group.first { $0.id == 3 }?.value, harness.session.status.identificationBluetoothAddressSource)
        }
        XCTAssertEqual(try identificationAddress(.adapterLocalAddress).0, Data([0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0x01]))
        XCTAssertEqual(try identificationAddress(.receiverDeviceIdentifier).0, Data([0x02, 0x11, 0x22, 0x33, 0x44, 0x55]))
        XCTAssertEqual(try identificationAddress(.explicit("10:20:30:40:50:60")).0, Data([0x10, 0x20, 0x30, 0x40, 0x50, 0x60]))
        let fallback = try identificationAddress(.adapterLocalAddress, localAddress: nil)
        XCTAssertEqual(fallback.0, Data([0x02, 0x11, 0x22, 0x33, 0x44, 0x55]))
        XCTAssertEqual(fallback.1, "receiver device identifier (fallback)")
        let impossible = try identificationAddress(.adapterLocalAddress, deviceIdentifier: "dev-1", localAddress: nil)
        XCTAssertNil(impossible.0)
        XCTAssertTrue(impossible.1?.contains("no usable Bluetooth address") ?? false)
    }

    func testTdsCompatibleProfile() throws {
        var configuration = Harness.playPortVectorConfiguration()
        configuration.identification = .tdsCompatible
        configuration.startSessionEncoding = .tdsCompatible
        configuration.receiver.deviceIdentifier = "02:03:04:05:06:07"
        configuration.identification.bluetoothAddressPolicy = .receiverDeviceIdentifier
        let harness = Harness(configuration: configuration)
        harness.phone.scriptPlayPortOrder()
        // TDS does not send subscriptions; the phone asks for Wi-Fi after authentication succeeds instead.
        harness.phone.on(0xaa03) { phone, frame in
            phone.answerAuthentication(frame)
            phone.send(0x5702)
            phone.send(0x4300)
        }
        harness.connect()
        harness.run(for: 1000)
        XCTAssertEqual(harness.accessoryMessageOrder, [0x1d01, 0xaa01, 0xaa03, 0x4301])
        let expectedIdentification = try AccessoryMessages.identification(name: "TDS Car Kit", deviceID: "02:03:04:05:06:07")
        XCTAssertEqual(harness.phone.received(0x1d01).first?.encoded, try expectedIdentification.encoded())
        let expectedStart = try AccessoryMessages.startSession(
            address: "192.168.2.1", port: 49152, deviceID: "02:03:04:05:06:07",
            wifi: AccessoryMessages.WiFi(ssid: "LIVI", password: "secret123", channel: 36))
        XCTAssertEqual(harness.phone.received(0x4301).first?.encoded, try expectedStart.encoded())
    }

    func testOpenNetworkPolicy() throws {
        var configuration = Harness.playPortVectorConfiguration()
        configuration.wifi = WiFiNetworkConfiguration(ssid: "Open", passphrase: "", security: .none, channel: 6)
        let rejecting = Harness(configuration: configuration)
        rejecting.phone.scriptPlayPortOrder()
        rejecting.connect()
        rejecting.run(for: 1000)
        XCTAssertFalse(rejecting.session.status.configurationProblems.isEmpty)
        XCTAssertEqual(rejecting.accessoryMessageOrder, [0x1d01, 0xaa01, 0xaa03, 0x5000, 0x5200, 0xae00, 0x4157, 0x4154],
                       "no 0x5703 for an open network unless allowed")

        configuration.allowOpenNetwork = true
        let allowing = Harness(configuration: configuration)
        allowing.phone.scriptPlayPortOrder()
        allowing.connect()
        allowing.run(for: 1000)
        let wifi = try XCTUnwrap(allowing.phone.received(0x5703).first).parameters()
        XCTAssertEqual(wifi, [IAP2Param.string(1, "Open"), IAP2Param.string(2, ""), IAP2Param.u8(3, 0), IAP2Param.u8(4, 6)])
        XCTAssertEqual(allowing.session.status.stage, .postTransportWiFiConfigurationSent)
    }

    func testWiFiConfigurationResendLimits() {
        let harness = Harness()
        harness.phone.scriptPlayPortOrder()
        harness.phone.on(0x5703) { _, _ in }
        harness.phone.on(0x4154) { phone, _ in for _ in 0..<7 { phone.send(0x5702) } }
        harness.connect()
        harness.run(for: 1000)
        XCTAssertEqual(harness.phone.received(0x5703).count, 5, "pre-transport limit 5")
        for _ in 0..<3 { harness.phone.send(0x4e0e, [IAP2Param.string(0, "F0:99:B6:00:00:01")]) }
        harness.phone.send(0x5702)
        harness.run(for: 1000)
        XCTAssertEqual(harness.phone.received(0x5703).count, 7, "post-transport limit 2")
        XCTAssertEqual(harness.session.status.stage, .postTransportWiFiConfigurationSent)
    }

    func testRepeatedAvailabilityIsAnsweredEveryTime() {
        let harness = Harness()
        harness.phone.scriptPlayPortOrder()
        harness.connect()
        harness.run(for: 1000)
        harness.phone.send(0x4300)
        harness.phone.send(0x4300)
        harness.run(for: 1000)
        XCTAssertEqual(harness.phone.received(0x4301).count, 3)
        XCTAssertEqual(harness.session.status.counters.startSessionsSent, 3)
    }

    func testStartWithAlreadyOpenTransportResetsIt() {
        let harness = Harness()
        harness.transport.openSession()
        harness.session.start()
        XCTAssertEqual(harness.transport.resetSessionCount, 1)
        XCTAssertEqual(harness.session.status.peer?.sessionID, 2)
        XCTAssertEqual(harness.session.status.stage, .linking)
    }

    func testStopDetachesAndCancelsTimers() {
        let harness = Harness()
        var forwarded: [AccessoryTransportEvent] = []
        harness.session.onTransportEvent = { forwarded.append($0) }
        harness.connect()
        XCTAssertTrue(forwarded.contains { if case .sessionOpened = $0 { return true } else { return false } })
        XCTAssertGreaterThan(harness.scheduler.pendingCount, 0)
        harness.session.stop()
        XCTAssertEqual(harness.session.status.stage, .stopped)
        XCTAssertEqual(harness.scheduler.pendingCount, 0)
        XCTAssertNil(harness.transport.onEvent)
        XCTAssertNotNil(harness.transport.currentPeer, "transport is the app's to close")
    }

    func testDataWithoutSessionAndOtherSessionData() {
        let harness = Harness()
        harness.phone.onLinkUp = { phone in try? phone.channel.link.send(Data([1, 2, 3]), session: 11, now: 0) }
        harness.connect()
        harness.run(for: 1000)
        XCTAssertTrue(harness.events.contains(.otherSessionData(session: 11, length: 3)))
    }

    // MARK: Edge cases: superseded sessions, re-entrant callbacks, extreme limits and timeouts

    func testLateCloseOfSupersededSessionKeepsCurrentLink() {
        let harness = Harness()
        let first = harness.connect()
        XCTAssertEqual(harness.session.status.linkState, .normal)
        let second = AccessoryTransportPeer(sessionID: first.sessionID + 1, localAddress: "AA:BB:CC:DD:EE:02")
        harness.transport.onEvent?(.sessionOpened(second))
        XCTAssertEqual(harness.session.status.peer?.sessionID, second.sessionID)
        XCTAssertTrue(harness.session.status.previousLink?.endReason.contains("superseded") ?? false)

        harness.transport.onEvent?(.sessionClosed(first, .remote))
        let status = harness.session.status
        XCTAssertEqual(status.peer?.sessionID, second.sessionID, "the stale close did not end link 2")
        XCTAssertEqual(status.stage, .linking)
        XCTAssertEqual(status.linkState, .detecting)
        XCTAssertEqual(status.previousLink?.sessionID, first.sessionID)
        XCTAssertTrue(harness.session.log.contains { $0.message.contains("stale session \(first.sessionID) ignored") })
    }

    private func resettingHarness() -> Harness {
        var configuration = Harness.playPortVectorConfiguration()
        configuration.linkFailurePolicy = .resetTransportSession
        return Harness(configuration: configuration)
    }

    func testStopFromLinkDownCallbackDoesNotResetTransport() {
        let harness = resettingHarness()
        harness.connect()
        let session = harness.session
        session.onEvent = { [unowned session] event in
            if case .linkDown = event { session.stop() }
        }
        harness.transport.inject(Wire.packet(0x10, seq: 0x31, ack: 99))
        XCTAssertEqual(harness.transport.resetSessionCount, 0, "no reset after stop()")
        XCTAssertFalse(session.status.isRunning)
        XCTAssertEqual(session.status.stage, .stopped)
        XCTAssertNotNil(harness.transport.currentPeer)
    }

    func testTransportReopenedFromLinkDownCallbackIsNotReset() {
        let harness = resettingHarness()
        harness.connect()
        let transport = harness.transport
        var reopened = false
        harness.session.onEvent = { event in
            guard case .linkDown(.peerReset) = event, !reopened else { return }
            reopened = true
            transport.closeSession()
            transport.openSession()
        }
        transport.inject(Wire.packet(0x10, seq: 0x31, ack: 99))
        XCTAssertTrue(reopened)
        XCTAssertEqual(transport.resetSessionCount, 0, "the fresh session is not reset")
        XCTAssertEqual(harness.session.status.peer?.sessionID, 2)
        XCTAssertEqual(harness.session.status.stage, .linking)
        XCTAssertTrue(harness.session.status.previousLink?.endReason.contains("peer sent iAP2 reset") ?? false)
    }

    func testEarlyWiFiRequestUnderProcessImmediatelyKeepsStageMonotonic() {
        var configuration = Harness.playPortVectorConfiguration()
        configuration.earlyControlMessagePolicy = .processImmediately
        let harness = Harness(configuration: configuration)
        harness.phone.onLinkUp = { phone in
            phone.send(IAP2MessageID.requestAccessoryWiFiConfigurationInformation)
            phone.send(IAP2MessageID.startIdentification)
        }
        harness.phone.on(0x1d01) { phone, _ in phone.send(0x1d02); phone.send(0xaa00) }
        harness.phone.on(0xaa01) { phone, _ in phone.send(0xaa02, [IAP2Param.bytes(0, testChallenge)]) }
        harness.phone.on(0xaa03) { phone, frame in phone.answerAuthentication(frame) }
        harness.connect()
        harness.run(for: 1000)
        XCTAssertEqual(harness.accessoryMessageOrder.first, 0x5703)
        XCTAssertTrue(harness.events.contains(.ready))
        XCTAssertEqual(harness.session.status.stage, .wifiConfigurationSent, "readiness does not move the stage back")
    }

    func testNonPositiveMaximumChallengeLengthRejectsWithoutTrapping() {
        for maximum in [0, -5] {
            var configuration = Harness.playPortVectorConfiguration()
            configuration.maximumChallengeLength = maximum
            let harness = Harness(configuration: configuration)
            harness.phone.onLinkUp = { $0.send(0xaa02, [IAP2Param.bytes(0, testChallenge)]) }
            harness.connect()
            XCTAssertEqual(harness.session.status.authentication, .failed("invalid challenge length 32"), "maximum \(maximum)")
            XCTAssertTrue(harness.authenticator.challenges.isEmpty)
        }
    }

    func testExtremeTimeoutsDoNotOverflow() {
        var configuration = Harness.playPortVectorConfiguration()
        configuration.timeouts.identificationMillis = .max
        configuration.timeouts.authenticationMillis = .max
        configuration.timeouts.startSessionMillis = .min
        let harness = Harness(configuration: configuration)
        harness.scheduler.advance(to: 10)
        harness.phone.onLinkUp = { $0.send(IAP2MessageID.startIdentification) }
        harness.connect()
        harness.run(for: 1000)
        XCTAssertEqual(harness.session.status.timeouts, [.startSession])
    }
}

final class DispatchSessionSchedulerTests: XCTestCase {
    func testFiresOnQueueAndCancels() {
        let queue = DispatchQueue(label: "test.scheduler")
        let scheduler = DispatchSessionScheduler(queue: queue)
        let fired = expectation(description: "fired")
        let start = scheduler.now
        let cancelled = scheduler.schedule(at: start + 5) { XCTFail("cancelled work ran") }
        cancelled.cancel()
        _ = scheduler.schedule(at: start + 20) {
            dispatchPrecondition(condition: .onQueue(queue))
            XCTAssertGreaterThanOrEqual(scheduler.now, start + 20)
            fired.fulfill()
        }
        wait(for: [fired], timeout: 5)
    }

    func testManualSchedulerOrdersByDeadline() {
        let scheduler = ManualSessionScheduler()
        var order: [Int] = []
        _ = scheduler.schedule(at: 30) { order.append(3) }
        _ = scheduler.schedule(at: 10) { order.append(1); _ = scheduler.schedule(at: 20) { order.append(2) } }
        let cancelled = scheduler.schedule(at: 15) { order.append(99) }
        cancelled.cancel()
        scheduler.advance(to: 25)
        XCTAssertEqual(order, [1, 2])
        XCTAssertEqual(scheduler.now, 25)
        scheduler.advance(by: 10)
        XCTAssertEqual(order, [1, 2, 3])
    }
}

final class MockTransportTests: XCTestCase {
    func testLifecycleEventOrderAndSend() {
        let transport = MockTransport()
        var events: [AccessoryTransportEvent] = []
        transport.onEvent = { events.append($0) }
        XCTAssertFalse(transport.send(Data([1])), "no session")
        transport.connect()
        let peer = transport.openSession()
        XCTAssertTrue(transport.send(Data([1, 2])))
        transport.inject(Data([9, 8, 7, 6, 5]), chunking: .fixed(2))
        transport.closeSession(reason: .remote)
        XCTAssertEqual(events, [
            .stateChanged(.connecting), .stateChanged(.ready),
            .stateChanged(.open(peer)), .sessionOpened(peer),
            .data(Data([9, 8])), .data(Data([7, 6])), .data(Data([5])),
            .sessionClosed(peer, .remote), .stateChanged(.ready),
        ])
        XCTAssertEqual(transport.sentChunks, [Data([1, 2])])
        XCTAssertFalse(transport.send(Data([3])))
    }

    func testResetSessionReopensWithNewSessionID() {
        let transport = MockTransport()
        var events: [AccessoryTransportEvent] = []
        transport.onEvent = { events.append($0) }
        let first = transport.openSession()
        transport.resetSession()
        XCTAssertEqual(transport.currentPeer?.sessionID, first.sessionID + 1)
        XCTAssertTrue(events.contains(.sessionClosed(first, .localRequest)))
        transport.simulateTransportLoss("tcp reset", giveUp: true)
        XCTAssertEqual(transport.state, .failed("tcp reset"))
        XCTAssertEqual(events.suffix(2).first, .sessionClosed(AccessoryTransportPeer(sessionID: 2, remoteAddress: first.remoteAddress,
                                                                                      localAddress: first.localAddress, mtu: first.mtu),
                                                               .transportLost))
    }

    func testChunkingSizesCycle() {
        let transport = MockTransport()
        var chunks: [Int] = []
        transport.onEvent = { if case .data(let data) = $0 { chunks.append(data.count) } }
        transport.openSession()
        transport.inject(Data(count: 10), chunking: .sizes([1, 3]))
        XCTAssertEqual(chunks, [1, 3, 1, 3, 1, 1])
    }
}
