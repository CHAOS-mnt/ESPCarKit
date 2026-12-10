// SPDX-License-Identifier: GPL-3.0-or-later
// Native event/video session adapted from PlayPort's AirPlaySession and media engine.
import Foundation
import CryptoKit
import TDSCarKitCore

final class CarPlayMediaSession {
    private let queue: DispatchQueue
    private let secret: SymmetricKey
    private let peerAddress: String
    private var eventListener: MediaTCPListener?
    private var videoListener: MediaTCPListener?
    private var event: MediaTCPConnection?
    private var video: MediaTCPConnection?
    private var timing: MediaTiming?
    private var audio: [Int: CarPlayAudio] = [:]
    private let audioEnabled: Bool
    private var eventCipher: ControlCipher?
    private var eventParser = RTSPParser(allowResponses: true)
    private var screen: ScreenStream?
    private var cseq = 0
    private var videoPackets = 0
    var onLog: ((String) -> Void)?
    var onVideo: ((Data) -> Void)?
    /// ESPCarKit: offer H.265 in the initial SETUP response (`enabledFeatures` "hevc", as PlayPort
    /// AirPlaySession.kt:475-476 does when its HEVC option is on). Set before the first SETUP.
    var offerHEVC = false
    /// ESPCarKit: the codec of each VideoConfig record of the screen stream, before its parameter sets reach
    /// `onVideo`. On the queue.
    var onVideoCodec: ((VideoStreamCodec) -> Void)?
    // ESPCarKit: `onPCM` (decoded-audio tap for the removed browser display) removed 2026-12-08.
    /// ESPCarKit: the encrypted event TCP connection closed (peer EOF/error; not called by `stop()`). On the queue.
    var onEventClosed: (() -> Void)?
    /// ESPCarKit: an encrypted event connection was accepted (commands can be sent from now on). On the queue.
    var onEventConnected: (() -> Void)?
    /// ESPCarKit: the phone sent a `POST /command` on the encrypted event channel (parsed by `CarPlayCommand`, after
    /// the 200 was sent; a body that does not parse is still answered 200 and not reported). On the queue.
    var onCommand: ((CarPlayCommand) -> Void)?
    /// ESPCarKit: event writes skipped before encryption (output queue full / connection stopped) since the last
    /// log line, and when that line was logged (uptime ns); at most one line per second per kind.
    private var skippedTouches = 0, skippedCommands = 0
    private var lastTouchSkipLog: UInt64 = 0, lastCommandSkipLog: UInt64 = 0
    /// ESPCarKit: inbound activity record shared with the receiver's watchdog (owned by the control session).
    private let activity: PeerActivityClock
    /// ESPCarKit: a timing reply to one of our requests arrived at least once.
    private(set) var timingAnswered = false
    /// ESPCarKit: last inbound activity on the media channels (event/video TCP bytes, timing/audio UDP datagrams
    /// from the peer), uptime ns; 0 = none yet.
    var lastPeerActivity: UInt64 { activity.last(PeerActivityClock.mediaSources) }
    /// ESPCarKit: receiver-wide inbound byte counters (bandwidth statistics); set before SETUP.
    var byteCounters: MediaByteCounters?
    /// ESPCarKit: this media session's own inbound byte counts (bandwidth log at its end), the first RECORD (uptime
    /// ns; nil = none) and whether its bandwidth line was already logged.
    let ownBytes = MediaByteCounters()
    var firstRecordAt: UInt64?
    var bandwidthLogged = false
    private var countersForMedia: [MediaByteCounters] { [ownBytes] + (byteCounters.map { [$0] } ?? []) }
    // ESPCarKit: + `activity`.
    init(queue: DispatchQueue, secret: SymmetricKey, peerAddress: String, audioEnabled: Bool,
         activity: PeerActivityClock = PeerActivityClock()) {
        self.queue = queue; self.secret = secret; self.peerAddress = peerAddress; self.audioEnabled = audioEnabled
        self.activity = activity
    }
    func setup(_ data: Data) throws -> Data {
        guard let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw ProtocolError.malformed("SETUP property list")
        }
        onLog?("SETUP fields: \(values.keys.sorted().joined(separator: ", "))")
        var response: [String: Any] = [:]
        if let streams = values["streams"] as? [[String: Any]] {
            var replies: [[String: Any]] = []
            for stream in streams {
                guard let type = stream["type"] as? NSNumber else { throw ProtocolError.malformed("stream type") }
                onLog?("Requested media stream \(type), audio format \((stream["audioFormat"] as? NSNumber)?.stringValue ?? "none")")
                // ESPCarKit: type 130 is the iAP2-over-AirPlay data stream (PlayPort "iAPChannel"). It is not
                // implemented here. Upstream threw for it, which closed the whole RTSP control session; skip just
                // this stream instead so video/audio can continue, and make it obvious in the log. Whether an
                // iPhone tolerates the missing reply is untested beyond the observed iPhone configurations (docs/PROTOCOL_DIFF.md §10 item 9; PlayPort's tunnel: §5.6).
                if type.intValue == 130 {
                    onLog?("Media stream type 130 (iAP2 over AirPlay) requested but NOT implemented; skipping this stream")
                    continue
                }
                if [100, 101, 102].contains(type.intValue), audioEnabled {
                    guard eventListener != nil, let connectionID = stream["streamConnectionID"] as? NSNumber,
                          let bits = stream["audioFormat"] as? NSNumber else { throw ProtocolError.malformed("audio setup fields") }
                    let format = try ReceiverAudioFormat(bits: bits.uint64Value)
                    let audioType = (stream["audioType"] as? String ?? "").lowercased()
                    let requestsMicrophone = type.intValue == 100 && ["telephony", "speechrecognition", "default"].contains(audioType)
                        && ((stream["input"] as? Bool) == true || (stream["dataPort"] as? NSNumber)?.intValue ?? 0 > 0)
                    let microphonePort = requestsMicrophone ? (stream["dataPort"] as? NSNumber).flatMap { UInt16(exactly: $0.intValue) }.flatMap { $0 > 0 ? $0 : nil } : nil
                    audio.removeValue(forKey: type.intValue)?.stop()
                    let output = try CarPlayAudio(queue: queue, secret: secret, peerAddress: peerAddress,
                        connectionID: connectionID.uint64Value, format: format, microphonePort: microphonePort,
                        activity: activity, byteCounters: countersForMedia) // ESPCarKit: + activity, byte counters
                    // ESPCarKit: tag for the "Audio health" log line (see CarPlayAudio.streamTag).
                    output.streamTag = [100: "main", 101: "alt", 102: "aux"][type.intValue]
                    output.onLog = { [weak self] in self?.onLog?($0) }
                    audio[type.intValue] = output
                    replies.append(["type": type, "dataPort": output.dataPort, "controlPort": output.controlPort,
                                    "streamConnectionID": connectionID])
                    onLog?("Audio stream \(type) ready: \(format.name) \(format.sampleRate) Hz / \(format.channels) channels")
                    continue
                }
                guard type.intValue == 110, let connectionID = stream["streamConnectionID"] as? NSNumber else {
                    throw ProtocolError.malformed("unsupported media stream type \(type)")
                }
                guard eventListener != nil else { throw ProtocolError.malformed("screen before initial SETUP") }
                video?.stop(); video = nil; videoListener?.stop()
                screen = ScreenStream(secret: secret, connectionID: connectionID.uint64Value)
                screen?.onCodec = { [weak self] in self?.onVideoCodec?($0) } // ESPCarKit: H.264 / H.265
                videoPackets = 0
                let listener = try MediaTCPListener(queue: queue, peerAddress: peerAddress); videoListener = listener
                listener.onConnection = { [weak self] connection in
                    guard let self, self.video == nil else { connection.stop(); return }
                    self.video = connection; self.onLog?("Video TCP channel connected")
                    connection.onBytes = { [weak self] bytes in
                        guard let self else { return }
                        self.activity.note(.video) // ESPCarKit: activity watchdog
                        self.countersForMedia.forEach { $0.add(video: bytes.count) } // ESPCarKit: bandwidth statistics (socket bytes)
                        guard let screen = self.screen else { return }
                        do {
                            for unit in try screen.append(bytes) {
                                self.videoPackets += 1
                                if self.videoPackets <= 2 { self.onLog?("Decoded video access unit \(self.videoPackets) (\(unit.count) bytes)") }
                                self.onVideo?(unit)
                            }
                        } catch { self.onLog?("Video rejected: \(error)"); throw error }
                    }
                    connection.onClose = { [weak self] in self?.video = nil; self?.onLog?("Video channel closed") }
                    connection.start()
                }
                replies.append(["type": 110, "dataPort": listener.port])
                onLog?("Video listener ready on port \(listener.port)")
            }
            response["streams"] = replies
        } else {
            guard eventListener == nil else { throw ProtocolError.malformed("duplicate initial SETUP") }
            let timingPort = (values["timingPort"] as? NSNumber)?.intValue ?? 0
            guard (0...65535).contains(timingPort) else { throw ProtocolError.malformed("timing port") }
            timing = try MediaTiming(queue: queue, peerAddress: peerAddress, peerPort: UInt16(timingPort))
            timing?.onPeerDatagram = { [weak self] reply in // ESPCarKit: activity watchdog
                guard let self else { return }
                self.activity.note(.timing)
                if reply { self.timingAnswered = true }
            }
            // ESPCarKit: + lowLatency (TCP_NODELAY + voice service class on the event socket; see MediaTCPListener).
            let listener = try MediaTCPListener(queue: queue, peerAddress: peerAddress, lowLatency: true); eventListener = listener
            listener.onConnection = { [weak self] connection in self?.acceptEvent(connection) }
            // ESPCarKit: diagnostics — the session features the iPhone proposes (whether "hevc" is among them).
            if let proposed = values["features"] as? [String] { onLog?("SETUP features proposed by the iPhone: \(proposed.joined(separator: ", "))") }
            // ESPCarKit: always "viewAreas" (as before); "hevc" in front of it only when H.265 is chosen in Setup —
            // the H.265 request learned from PlayPort (GPL-3.0) protocol/.../AirPlaySession.kt:475-476.
            var features = ["viewAreas"]
            if offerHEVC { features.insert("hevc", at: 0) }
            response = ["eventPort": listener.port, "timingPort": timing!.port, "enabledFeatures": features]
            onLog?("Event/timing listeners ready: \(listener.port)/\(timing!.port)")
        }
        return try PropertyListSerialization.data(fromPropertyList: response, format: .binary, options: 0)
    }
    private func acceptEvent(_ connection: MediaTCPConnection) {
        guard event == nil else { connection.stop(); return }
        event = connection
        eventCipher = ControlCipher(readKey: PairVerify.derive(secret, salt: "Events-Salt", info: "Events-Read-Encryption-Key"),
            writeKey: PairVerify.derive(secret, salt: "Events-Salt", info: "Events-Write-Encryption-Key"))
        onLog?("Encrypted event channel connected")
        onLog?("Event channel socket options: \(connection.socketOptions ?? "none")") // ESPCarKit
        connection.onBytes = { [weak self, weak connection] bytes in
            guard let self, let connection else { return }
            self.activity.note(.event) // ESPCarKit: activity watchdog
            guard let cipher = self.eventCipher else { return }
            for request in try self.eventParser.append(cipher.receive(bytes)) {
                if request.method.hasPrefix("RTSP/") || request.method.hasPrefix("HTTP/") { continue }
                try connection.send(cipher.encrypt(RTSPResponse().encoded(for: request)))
                // ESPCarKit: commands from the phone are parsed (same parser as the control connection) and
                // reported; the answer above is unchanged (always 200, even when the body does not parse).
                if request.method == "POST", request.target.components(separatedBy: "?")[0] == "/command",
                   let command = try? CarPlayCommand(body: request.body) {
                    self.onCommand?(command)
                }
            }
        }
        // ESPCarKit: + identity guard (a stale callback of a replaced connection must not clear the new one) and a
        // fresh parser (no partial request of the old connection is carried into the next one).
        connection.onClose = { [weak self, weak connection] in
            guard let self, let connection, self.event === connection else { return }
            self.event = nil; self.eventCipher = nil; self.eventParser = RTSPParser(allowResponses: true)
            self.onLog?("Event channel closed")
            self.onEventClosed?() // ESPCarKit: early hint for the receiver's activity watchdog
        }
        connection.start()
        onEventConnected?() // ESPCarKit: e.g. the receiver's deferred requestUI
    }
    // ESPCarKit: touch and sendCommand share `writeEvent` (capacity check before encryption; see there).
    func touch(x: UInt16, y: UInt16, down: Bool) {
        guard eventChannelConnected else { return }
        let report = Data([0, down ? 1 : 0, UInt8(truncatingIfNeeded: x), UInt8(truncatingIfNeeded: x >> 8),
            UInt8(truncatingIfNeeded: y), UInt8(truncatingIfNeeded: y >> 8), 1, 0, 0, 0, 0, 0])
        let body: Data
        do {
            body = try PropertyListSerialization.data(fromPropertyList: ["type": "hidSendReport", "uuid": "2a2a2a2a", "hidReport": report], format: .binary, options: 0)
        } catch { onLog?("Touch report encoding failed: \(error)"); return }
        // ESPCarKit: a report that does not fit the output queue is dropped (it never reached the phone before
        // either), but now without consuming a nonce, so the channel stays usable; was: log + stop the channel.
        if writeEvent(body, what: "Touch") == .skipped {
            skippedTouches += 1
            let now = PeerActivityClock.now()
            if now &- lastTouchSkipLog >= 1_000_000_000 {
                lastTouchSkipLog = now
                onLog?("Touch report dropped: event output queue full or channel stopped (\(skippedTouches) dropped)")
                skippedTouches = 0
            }
        }
    }
    /// ESPCarKit: the encrypted event channel is connected (commands can be sent).
    var eventChannelConnected: Bool { event != nil && eventCipher != nil }
    /// ESPCarKit: a receiver→phone command `{type: <type>}` (binary plist) as `POST /command` on the encrypted event
    /// channel — Showcase's send_event_command (source/carplay_services.m:3657-3698) used for `requestUI` / `forceKeyFrame`
    /// (:3700-3710). Same framing and CSeq sequence as `touch` above (Showcase additionally sends a User-Agent header).
    /// The phone's RTSP response is skipped by the event parser. False when not connected, when the output queue is full
    /// (skipped without encrypting; logged at most once per second) or when the write failed (channel then closed).
    @discardableResult
    func sendCommand(_ type: String) -> Bool {
        guard eventChannelConnected else { return false }
        let body: Data
        do { body = try PropertyListSerialization.data(fromPropertyList: ["type": type], format: .binary, options: 0) }
        catch { onLog?("Command \(type) encoding failed: \(error)"); return false }
        switch writeEvent(body, what: "Command \(type)") {
        case .sent: return true
        case .failed: return false
        case .skipped:
            skippedCommands += 1
            let now = PeerActivityClock.now()
            if now &- lastCommandSkipLog >= 1_000_000_000 {
                lastCommandSkipLog = now
                onLog?("Command \(type) not sent: event output queue full or channel stopped (\(skippedCommands) commands skipped)")
                skippedCommands = 0
            }
            return false
        }
    }
    /// ESPCarKit: outcome of `writeEvent`.
    private enum EventWrite { case sent, skipped, failed }
    /// ESPCarKit: writes `body` as one encrypted `POST /command` on the event channel. `encrypt` advances the write
    /// nonce counter, so a frame that is encrypted but not sent desynchronizes the phone's decryption for good. Hence the
    /// capacity check BEFORE encrypting: `.skipped` leaves cipher, CSeq and connection untouched. If encryption or the
    /// send still fails afterwards the channel is unrecoverable: it is closed (`closeEventChannel`), `.failed`.
    private func writeEvent(_ body: Data, what: String) -> EventWrite {
        guard let event, let eventCipher else { return .skipped }
        let header = "POST /command RTSP/1.0\r\nContent-Type: application/x-apple-binary-plist\r\nContent-Length: \(body.count)\r\nCSeq: \(cseq + 1)\r\n\r\n"
        let plaintext = Data(header.utf8) + body
        guard event.canSend(bytes: Self.encryptedSize(plaintext.count)) else { return .skipped }
        cseq += 1
        do {
            try event.send(eventCipher.encrypt(plaintext))
            return .sent
        } catch {
            onLog?("\(what) write failed after encryption: \(error); closing the event channel (nonce sequence lost)")
            closeEventChannel()
            return .failed
        }
    }
    /// ESPCarKit: wire size of `ControlCipher.encrypt` for `count` plaintext bytes: per ≤16 KiB chunk a 2-byte
    /// length and a 16-byte tag (TDSCarKitCore Pairing.swift), at least one chunk.
    private static func encryptedSize(_ count: Int) -> Int { count + max((count + 16383) / 16384, 1) * 18 }
    /// ESPCarKit: our side gave up the event channel (write failed after encryption). `stop()` does not fire the
    /// connection's `onClose`, so do its work here: forget connection and cipher (`eventChannelConnected` false, later
    /// commands are not attempted; a new connection from the phone is accepted with a fresh cipher) and notify the
    /// receiver like a peer close.
    private func closeEventChannel() {
        guard let connection = event else { return }
        connection.onClose = nil; connection.stop()
        event = nil; eventCipher = nil; eventParser = RTSPParser(allowResponses: true)
        onLog?("Event channel closed (write failure)")
        onEventClosed?()
    }
    func stop() {
        audio.values.forEach { $0.stop() }; audio.removeAll()
        eventListener?.stop(); videoListener?.stop(); event?.stop(); video?.stop(); timing?.stop()
        eventListener = nil; videoListener = nil; event = nil; video = nil; timing = nil; screen = nil; eventCipher = nil
    }
    func feedback() throws -> Data? {
        guard !audio.isEmpty, let timing else { return nil }
        let streams = audio.map { $0.value.feedback(type: $0.key, ntp: timing.timestamp()) }
        return try PropertyListSerialization.data(fromPropertyList: ["streams": streams], format: .binary, options: 0)
    }
    /// A stream-specific teardown must not terminate the other live streams.
    func teardown(_ body: Data) throws -> Bool {
        guard !body.isEmpty, let values = try PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Any],
              let streams = values["streams"] as? [[String: Any]] else { stop(); return true }
        for stream in streams {
            guard let type = stream["type"] as? NSNumber else { continue }
            if type.intValue == 110 { video?.stop(); video = nil; videoListener?.stop(); videoListener = nil; screen = nil }
            audio.removeValue(forKey: type.intValue)?.stop()
        }
        return false
    }
    deinit { stop() }
}

/// ESPCarKit: a phone→receiver `POST /command` (binary plist `{type, params, …}`). The one parser for both places
/// such commands arrive: the RTSP control connection (`NativeReceiver.respond`) and the encrypted event channel
/// (`CarPlayMediaSession.onCommand`). Showcase parses both too (docs/SHOWCASE_NOTES.md; source/carplay_services.m
/// :5181-5238).
struct CarPlayCommand {
    /// Sent by the iPhone after RECORD of every AirPlay session (observed on hardware); Showcase tears down its
    /// Bluetooth stack on it (source/carplay_services.m:5192-5196).
    static let disableBluetooth = "disableBluetooth"
    /// "unknown" when the plist has no string `type`.
    let type: String
    let fields: [String: Any]
    /// Throws when the body is not a property list (the control connection keeps its previous behaviour: the request
    /// fails); nil when it is one but not a dictionary.
    init?(body: Data) throws {
        guard let plist = try PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Any] else {
            return nil
        }
        fields = plist
        type = plist["type"] as? String ?? "unknown"
    }
}
