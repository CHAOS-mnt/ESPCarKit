// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import XCTest
import TDSCarKitCore
@testable import WirelessCarPlay

// MARK: - Hex helpers

func hex(_ text: String) -> Data {
    let digits = text.filter { !$0.isWhitespace && $0 != "|" }
    precondition(digits.count % 2 == 0, "odd hex string")
    var data = Data()
    var index = digits.startIndex
    while index < digits.endIndex {
        let next = digits.index(index, offsetBy: 2)
        data.append(UInt8(digits[index..<next], radix: 16)!)
        index = next
    }
    return data
}

extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

// MARK: - Link frame helpers (independent of the engine: TDS's strict IAP2Parser decodes our output)

enum Wire {
    static let detect = Data(IAP2Link.detectSequence)

    static func packet(_ control: UInt8, seq: UInt8, ack: UInt8, session: UInt8 = 0, payload: [UInt8]? = nil) -> Data {
        Data(IAP2Link.encode(control: control, sequence: seq, acknowledgement: ack, session: session, payload: payload))
    }

    static func data(seq: UInt8, ack: UInt8, session: UInt8 = 10, _ payload: [UInt8]) -> Data {
        packet(0x40, seq: seq, ack: ack, session: session, payload: payload)
    }

    /// Strictly parses accessory output: detect sequences and link packets, nothing else.
    static func parse(_ data: Data, file: StaticString = #filePath, line: UInt = #line) -> [IAP2Event] {
        var parser = IAP2Parser()
        do {
            return try parser.append(data)
        } catch {
            XCTFail("accessory output is not a clean iAP2 byte stream: \(error)", file: file, line: line)
            return []
        }
    }

    static func packets(_ data: Data, file: StaticString = #filePath, line: UInt = #line) -> [IAP2Packet] {
        parse(data, file: file, line: line).compactMap { if case .packet(let p) = $0 { return p } else { return nil } }
    }
}

let phoneSynchronization = IAP2SynchronizationPayload(
    maxOutstandingPackets: 4, maxPacketLength: 4096, retransmitTimeoutMillis: 1500, cumulativeAckTimeoutMillis: 300,
    maxRetransmissions: 3, maxCumulativeAcks: 3,
    sessions: [IAP2SessionDescriptor(id: 10, type: 0, version: 2), IAP2SessionDescriptor(id: 11, type: 2, version: 1),
               IAP2SessionDescriptor(id: 12, type: 1, version: 2)])

/// An accessory engine brought to `.normal` with a hand-written phone handshake.
/// Phone SYN uses sequence `phoneSequence`; our SYN is 99, so the first data packet we send is 100.
func establishedEngine(_ peer: IAP2SynchronizationPayload = phoneSynchronization, phoneSequence: UInt8 = 0x2a,
                       configuration: IAP2LinkConfiguration = .wireless, now: Int64 = 0) -> IAP2LinkEngine {
    let engine = IAP2LinkEngine(configuration: configuration)
    engine.start(now: now)
    engine.receive(Wire.detect, now: now)
    engine.receive(Wire.packet(0xc0, seq: phoneSequence, ack: 99, payload: peer.encoded()), now: now)
    precondition(engine.state == .normal, "handshake failed: \(engine.state)")
    _ = engine.takeOutput()
    _ = engine.takeEvents()
    return engine
}

func controlPayloads(_ events: [IAP2LinkEvent]) -> [Data] {
    events.compactMap { if case .controlPayload(let data) = $0 { return data } else { return nil } }
}

// MARK: - Fake authenticator (deterministic, no keys)

final class FakeAuthenticator: AccessoryAuthenticator {
    let certificate: Data
    private(set) var challenges: [Data] = []
    var failSigning = false
    struct SigningError: Error {}

    init(certificateLength: Int = 1500) {
        certificate = Data((0..<certificateLength).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) })
    }

    static func expectedSignature(for challenge: Data) -> Data { Data(challenge.reversed()) + Data(challenge.map { $0 ^ 0x5a }) }

    func sign(challenge: Data) throws -> Data {
        challenges.append(challenge)
        if failSigning { throw SigningError() }
        return Self.expectedSignature(for: challenge)
    }
}

let testChallenge = Data((0..<32).map { UInt8(truncatingIfNeeded: $0 &* 11 &+ 1) })

// MARK: - Scripted phone

/// Speaks the phone side: its own link engine (negotiation initiated immediately, retransmissions on) plus
/// scripted reactions to accessory messages.
final class ScriptedPhone {
    let channel: IAP2ControlChannel
    private(set) var received: [IAP2ControlFrame] = []
    private(set) var linkUp = false
    var reactions: [UInt16: (ScriptedPhone, IAP2ControlFrame) -> Void] = [:]
    var onLinkUp: ((ScriptedPhone) -> Void)?
    private let clock: () -> Int64

    static var defaultLinkConfiguration: IAP2LinkConfiguration {
        var configuration = IAP2LinkConfiguration()
        configuration.initiateNegotiationImmediately = true
        configuration.initialSequence = 0x30
        configuration.maxPacketLength = 1024
        configuration.retransmitTimeoutMillis = 1500
        configuration.cumulativeAckTimeoutMillis = 300
        configuration.maxRetransmissions = 6
        return configuration
    }

    init(linkConfiguration: IAP2LinkConfiguration = ScriptedPhone.defaultLinkConfiguration, clock: @escaping () -> Int64) {
        channel = IAP2ControlChannel(configuration: linkConfiguration)
        self.clock = clock
    }

    var receivedIDs: [UInt16] { received.map(\.messageID) }
    func received(_ id: UInt16) -> [IAP2ControlFrame] { received.filter { $0.messageID == id } }

    func on(_ id: UInt16, _ reaction: @escaping (ScriptedPhone, IAP2ControlFrame) -> Void) { reactions[id] = reaction }

    func start() { channel.start(now: clock()); process() }

    func receive(_ data: Data) { channel.receive(data, now: clock()); process() }

    func advance(to time: Int64) { channel.advance(to: time); process() }

    var nextDeadline: Int64? { channel.nextDeadline }

    func takeOutput() -> Data { channel.takeOutput() }

    func send(_ id: UInt16, _ parameters: [IAP2Parameter] = []) {
        do {
            try channel.send(IAP2Message(id: id, parameters: parameters), now: clock())
        } catch {
            XCTFail("phone could not send \(String(format: "0x%04X", id)): \(error)")
        }
        process()
    }

    private func process() {
        while true {
            let events = channel.takeEvents()
            if events.isEmpty { return }
            for event in events {
                switch event {
                case .linkStateChanged(.normal):
                    linkUp = true
                    onLinkUp?(self)
                case .message(let frame):
                    received.append(frame)
                    reactions[frame.messageID]?(self, frame)
                default:
                    break
                }
            }
        }
    }

    /// PlayPort wireless order (PROTOCOL_DIFF §7.1 #9-#21): identification, then authentication, then the
    /// accessory's subscriptions, 0x5702 → 0x5703, 0x4300 → 0x4301, 0x4E0D, 0x4E0E → 0x5703.
    func scriptPlayPortOrder(authenticationFirst: Bool = false) {
        if authenticationFirst {
            onLinkUp = { $0.send(IAP2MessageID.requestAuthenticationCertificate) }
            on(IAP2MessageID.authenticationResponse) { phone, frame in
                phone.answerAuthentication(frame)
                phone.send(IAP2MessageID.startIdentification)
            }
            on(IAP2MessageID.identificationInformation) { phone, _ in phone.send(IAP2MessageID.identificationAccepted) }
        } else {
            onLinkUp = { $0.send(IAP2MessageID.startIdentification) }
            on(IAP2MessageID.identificationInformation) { phone, _ in
                phone.send(IAP2MessageID.identificationAccepted)
                phone.send(IAP2MessageID.requestAuthenticationCertificate)
            }
            on(IAP2MessageID.authenticationResponse) { phone, frame in phone.answerAuthentication(frame) }
        }
        on(IAP2MessageID.authenticationCertificate) { phone, _ in
            phone.send(IAP2MessageID.requestAuthenticationChallengeResponse, [IAP2Param.bytes(0, testChallenge)])
        }
        on(IAP2MessageID.startCallStateUpdates) { phone, _ in phone.send(IAP2MessageID.requestAccessoryWiFiConfigurationInformation) }
        on(IAP2MessageID.accessoryWiFiConfigurationInformation) { phone, _ in
            guard phone.received(IAP2MessageID.accessoryWiFiConfigurationInformation).count == 1 else { return }
            phone.send(IAP2MessageID.carPlayAvailability, [
                try! IAP2Param.group(1, [IAP2Param.u8(0, 1), IAP2Param.string(1, "F0:99:B6:00:00:01")]),
            ])
        }
        on(IAP2MessageID.carPlayStartSession) { phone, _ in
            guard phone.received(IAP2MessageID.carPlayStartSession).count == 1 else { return }
            phone.send(IAP2MessageID.wirelessCarPlayUpdate, [IAP2Param.u8(0, 1)])
            phone.send(IAP2MessageID.deviceTransportIdentifierNotification,
                       [IAP2Param.string(0, "F0:99:B6:00:00:01"), IAP2Param.string(1, "usb-0001")])
        }
    }

    /// Verifies 0xAA03 against the fake authenticator and answers 0xAA05 (or 0xAA04 if wrong).
    func answerAuthentication(_ frame: IAP2ControlFrame) {
        let signature = (try? frame.parameters().first { $0.id == 0 }?.value) ?? nil
        if signature == FakeAuthenticator.expectedSignature(for: testChallenge) {
            send(IAP2MessageID.authenticationSucceeded)
        } else {
            send(IAP2MessageID.authenticationFailed)
        }
    }
}

// MARK: - Harness: session + MockTransport + scripted phone on one manual clock

final class Harness {
    enum Direction { case toPhone, toAccessory }

    let scheduler = ManualSessionScheduler()
    let transport = MockTransport()
    let authenticator: FakeAuthenticator
    let session: WirelessCarPlaySession
    var phone: ScriptedPhone
    var chunking: MockTransport.Chunking = .whole
    var events: [WirelessCarPlaySessionEvent] = []
    /// Optional frame-level mangling (drop / duplicate / reorder) applied to complete link frames.
    var lossy: LossyLink?

    init(configuration: WirelessCarPlayConfiguration = Harness.playPortVectorConfiguration(),
         authenticator: FakeAuthenticator = FakeAuthenticator()) {
        self.authenticator = authenticator
        session = WirelessCarPlaySession(transport: transport, configuration: configuration,
                                         authenticator: authenticator, scheduler: scheduler)
        let scheduler = self.scheduler
        phone = ScriptedPhone(clock: { scheduler.now })
        session.onEvent = { [unowned self] in self.events.append($0) }
    }

    /// The endpoint used by PlayPort's `Iap2WirelessControlClientTest.endpoint()` (LIVI vectors).
    static func playPortVectorConfiguration() -> WirelessCarPlayConfiguration {
        var configuration = WirelessCarPlayConfiguration(
            wifi: WiFiNetworkConfiguration(ssid: "LIVI", passphrase: "secret123", security: .wpa3Transition, channel: 36),
            receiver: ReceiverEndpointConfiguration(ipAddresses: ["192.168.2.1"], airPlayPort: 49152,
                                                    deviceIdentifier: "dev-1", publicKeyHex: "aabbcc", sourceVersion: "1.0"))
        configuration.identification.serialNumber = "0123456"
        return configuration
    }

    func newPhone() -> ScriptedPhone {
        let scheduler = self.scheduler
        phone = ScriptedPhone(clock: { scheduler.now })
        return phone
    }

    /// Starts the session, opens a transport session and starts the phone.
    @discardableResult
    func connect(peer: AccessoryTransportPeer? = nil) -> AccessoryTransportPeer {
        if !session.status.isRunning { session.start() }
        let opened = transport.openSession(peer)
        phone.start()
        pump()
        return opened
    }

    func pump() {
        for _ in 0..<100_000 {
            let fromAccessory = transport.takeOutbound()
            let fromPhone = phone.takeOutput()
            if fromAccessory.isEmpty && fromPhone.isEmpty {
                if let lossy, lossy.hasHeldFrames {
                    for chunk in lossy.releaseHeld(.toPhone) { phone.receive(chunk) }
                    for chunk in lossy.releaseHeld(.toAccessory) { transport.inject(chunk, chunking: chunking) }
                    continue
                }
                return
            }
            if !fromAccessory.isEmpty {
                for chunk in lossy?.transform(fromAccessory, .toPhone) ?? [fromAccessory] { phone.receive(chunk) }
            }
            if !fromPhone.isEmpty {
                for chunk in lossy?.transform(fromPhone, .toAccessory) ?? [fromPhone] {
                    transport.inject(chunk, chunking: chunking)
                }
            }
        }
        XCTFail("pump did not settle")
    }

    /// Advances the shared clock to `now + milliseconds`, firing session and phone timers in order.
    func run(for milliseconds: Int64) {
        let target = scheduler.now + milliseconds
        pump()
        for _ in 0..<100_000 {
            let next = [scheduler.nextDeadline, phone.nextDeadline].compactMap { $0 }.min()
            guard let next, next <= target else { break }
            let time = max(next, scheduler.now)
            scheduler.advance(to: time)
            phone.advance(to: time)
            pump()
        }
        scheduler.advance(to: target)
        phone.advance(to: target)
        pump()
    }

    /// IDs of messages the phone received from the accessory.
    var accessoryMessageOrder: [UInt16] { phone.receivedIDs }
}

/// Deterministic frame-level loss: splits each direction into whole link frames and drops / duplicates /
/// reorders them according to a seeded generator. Detect sequences are never touched.
final class LossyLink {
    var dropRate: Double
    var duplicateRate: Double
    var reorderRate: Double
    var enabled = true
    private var state: UInt64
    private var buffers: [Harness.Direction: [UInt8]] = [.toPhone: [], .toAccessory: []]
    private var held: [Harness.Direction: [Data]] = [.toPhone: [], .toAccessory: []]
    private(set) var dropped = 0
    private(set) var duplicated = 0
    private(set) var reordered = 0

    init(seed: UInt64, dropRate: Double, duplicateRate: Double, reorderRate: Double) {
        state = seed
        self.dropRate = dropRate; self.duplicateRate = duplicateRate; self.reorderRate = reorderRate
    }

    private func random() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double(state >> 11) / Double(1 << 53)
    }

    var hasHeldFrames: Bool { held.values.contains { !$0.isEmpty } }

    func releaseHeld(_ direction: Harness.Direction) -> [Data] {
        defer { held[direction] = [] }
        return held[direction] ?? []
    }

    func transform(_ data: Data, _ direction: Harness.Direction) -> [Data] {
        buffers[direction, default: []].append(contentsOf: data)
        var output: [Data] = []
        for frame in extractFrames(direction) {
            guard enabled, frame.count >= 2, frame[0] == 0xff, frame[1] == 0x5a else {
                output.append(frame)
                continue
            }
            let roll = random()
            if roll < dropRate {
                dropped += 1
            } else if roll < dropRate + duplicateRate {
                duplicated += 1
                output.append(frame); output.append(frame)
            } else if roll < dropRate + duplicateRate + reorderRate && (held[direction] ?? []).isEmpty {
                reordered += 1
                held[direction] = [frame]
            } else {
                output.append(frame)
                output.append(contentsOf: releaseHeld(direction))
            }
        }
        return output
    }

    private func extractFrames(_ direction: Harness.Direction) -> [Data] {
        var buffer = buffers[direction] ?? []
        var frames: [Data] = []
        while buffer.count >= 2 {
            if buffer[0] == 0xff && buffer[1] == 0x55 {
                guard buffer.count >= 6 else { break }
                frames.append(Data(buffer[0..<6])); buffer.removeFirst(6)
            } else if buffer[0] == 0xff && buffer[1] == 0x5a {
                guard buffer.count >= 4 else { break }
                let length = Int(buffer[2]) << 8 | Int(buffer[3])
                guard buffer.count >= length else { break }
                frames.append(Data(buffer[0..<length])); buffer.removeFirst(length)
            } else {
                frames.append(Data([buffer[0]])); buffer.removeFirst()
            }
        }
        buffers[direction] = buffer
        return frames
    }
}
