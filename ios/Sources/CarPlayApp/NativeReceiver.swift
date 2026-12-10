import Foundation
import Network
import TDSCarKitCore
import DeviceModel   // ESPCarKit: PictureSettings (frame-rate dependent backlog bound)

/// All listener/session state is confined to queue. UI callbacks are always main-thread.
final class NativeReceiver {
    private let queue = DispatchQueue(label: "TDSCarKit.receiver")
    private var listener: NWListener?
    private var connections: [UUID: NWConnection] = [:]
    private var sessions: [UUID: SessionState] = [:]
    // ESPCarKit: was `videoSlots = DispatchSemaphore(value: 3)`, which silently dropped any access unit (P-frames
    // included) while 3 were queued for main, corrupting the picture until the next IDR. Now: access units dispatched
    // to main and not yet handled (receiver-queue confined); see deliverVideo / videoBacklogLimit.
    private var videoInFlight = 0
    /// ESPCarKit: video pipeline diagnostics (receiver queue + display surface on main); per-session deltas are
    /// logged in "RTSP session stats".
    let videoCounters = VideoPipelineCounters()
    let byteCounters = MediaByteCounters() // ESPCarKit: inbound media bytes (bandwidth statistics)
    /// ESPCarKit: RTSP request gaps after RECORD for the full-screen statistics panel (read-only diagnostics, written
    /// next to the existing `maxRequestGap` bookkeeping; nothing reads it back on the receiver side).
    let requestGaps = RequestGapMeter()
    /// ESPCarKit: fired on main when the control connection that most recently delivered video ends (any reason)
    /// and no other session delivered video since (`videoSessionID`).
    var onVideoSessionEnded: (() -> Void)?
    /// ESPCarKit: the session that most recently delivered a video access unit (nil: none yet / it ended). After a
    /// Wi-Fi drop the phone can open session B while the dead session A is still open until its watchdog fires; this
    /// keeps A's end from dimming B's live picture and routes touch / keyframe / requestUI to B.
    private var videoSessionID: UUID?
    /// ESPCarKit: keyframe-wait episode (VideoPipelineCounters) whose first forceKeyFrame attempt was logged;
    /// repeats are only counted (in the resync end lines).
    private var loggedKeyFrameEpisode: Int?
    private var generation = UUID()
    private var airPlayIdentity: AirPlayCredentials?
    // ESPCarKit: removed 2026-12-08 with the iPhone-only modes and the browser display: the `_tds-carkit._tcp`
    // NetService publication (`discoveryService`, start's `advertise:` parameter) and the `onPCM` audio tap.
    var onLog: ((String) -> Void)?
    var onListening: ((UInt16) -> Void)?
    var onControlConnected: (() -> Void)?
    var onVideo: ((Data) -> Void)?
    var onFailure: (() -> Void)?
    // ESPCarKit: diagnostics hooks for the ESP32 bridge debug screen (main thread, informational only).
    var onMediaLog: ((String) -> Void)?
    var onBonjourState: ((String) -> Void)?
    /// ESPCarKit: `reachedRecord`: the media session of the closed connection got as far as RECORD.
    var onControlClosed: ((_ reachedRecord: Bool) -> Void)?
    var onMediaState: ((String) -> Void)?
    /// ESPCarKit: the phone sent `disableBluetooth` (`POST /command` on the control connection or the event
    /// channel). Fired on main at most once per control connection, and only while that connection is still open
    /// (dispatched before its `onControlClosed`).
    var onDisableBluetooth: (() -> Void)?
    /// ESPCarKit: the facts of a control session after its latest RECORD, for the picture check (`PictureRefusal`,
    /// docs/IOS_ARCHITECTURE.md §9b.7). Fired on main once per RECORD when the session ends (the phone's session
    /// TEARDOWN, the connection closed / failed, a receiver stop) and, while it is still open, once more
    /// `PictureRefusal.noVideoTimeoutSeconds` after that RECORD if no video access unit arrived.
    var onRecordedSessionReport: ((RecordedSessionReport) -> Void)?
    /// ESPCarKit: TXT `srcvers` this receiver advertises (also sent in the iAP2 0x4301 StartSession).
    static let sourceVersion = "509.11"
    /// ESPCarKit: TXT `pk` of the current listener (lowercase hex), set on main before `onListening`.
    private(set) var advertisedPublicKeyHex: String?
    // ESPCarKit: detecting a vanished phone. When the phone's Wi-Fi goes off it sometimes closes the RTSP control
    // connection, sometimes leaves it half-open (no FIN/RST ever arrives); without detection "AirPlay active" stays
    // forever. Primary: kernel TCP keepalive on the control connection. Backstop: an application watchdog over ANY
    // inbound activity of the session (never control-connection silence alone: nothing proves the phone sends RTSP
    // requests regularly when idle / locked / in a call). docs/SHOWCASE_NOTES.md §1.
    /// TCP keepalive idle time, probe interval and probe count (≈ 10 + 3 × 3 = 19 s from the last acknowledged
    /// traffic). Showcase's values (source/carplay_services.m:5445-5452), its only vanished-phone detection.
    static let keepaliveIdle = 10
    static let keepaliveInterval = 3
    static let keepaliveCount = 3
    /// TCP connection drop time (s): keepalive does not probe while our own data is unacknowledged (e.g. a /feedback
    /// response in flight when the Wi-Fi drops); this bounds that case. Our own choice.
    static let connectionDropTime = 15
    /// Before the session records (pairing / SETUP phase) and after a full TEARDOWN: close after this long without
    /// control-connection bytes. Deliberately long: a phone may idle before RECORD, the kernel keepalive (about 19 s)
    /// already catches a vanished phone in this phase, and closing early leads to an endless reset loop. Our own choice.
    static let setupSilenceTimeout: TimeInterval = 120
    /// After RECORD: close after this long without activity on any channel (control, event, video, timing, audio).
    /// Deliberately slower than keepalive: it is the backstop. Our own choice.
    static let sessionSilenceTimeout: TimeInterval = 30
    /// After RECORD, the event channel closing (seen at the moment of the Wi-Fi drop in both device cases) closes the
    /// session this soon unless any channel shows activity meanwhile: three /feedback periods (the phone POSTs
    /// /feedback every 2 s during a session — measured on hardware, and Showcase source/carplay_services.m:5446-5447).
    static let eventCloseGrace: TimeInterval = 6
    /// Activity this soon after the event channel closed is not proof of life (packets read late from socket buffers
    /// may predate the drop). Our own choice.
    static let eventCloseActivityMargin: TimeInterval = 0.5
    /// The watchdog firing more than this late means the app was suspended: check again after a fresh full timeout
    /// instead of closing (buffered packets are not read yet). Our own choice.
    static let watchdogLateThreshold: TimeInterval = 5
    /// Diagnostics: log a new maximum gap between RTSP requests after RECORD when it exceeds this. Our own choice.
    static let requestGapLogThreshold: TimeInterval = 5
    /// ESPCarKit: access units allowed in flight to main before resyncing: about 1 s at the advertised maxFPS
    /// (`PictureSettings.receiverBacklogLimit`: 30 at 30 fps, the former constant; 60 at the default 60 fps; set in
    /// `start`, receiver-queue confined). Showcase never drops frames (source/Showcase.m:5783-5786); beyond this bound
    /// we drop up to (not including) the next IDR and ask for one, never an isolated P-frame. Our own choice of bound.
    private var videoBacklogLimit = PictureSettings.receiverBacklogLimit(maxFPS: 30)
    /// ESPCarKit: the codec of the screen stream's latest VideoConfig record (main thread; ReceiverViewController
    /// passes it to the display surface). Dispatched before that record's parameter sets reach `onVideo`.
    var onVideoCodec: ((VideoStreamCodec) -> Void)?
    /// ESPCarKit: at most one `forceKeyFrame` per session per this many seconds. Our own choice.
    static let keyFrameRequestInterval: TimeInterval = 1
    /// ESPCarKit: frames dropped while waiting for an IDR (receiver backlog resync or display surface) for this
    /// long without one: send `requestUI` once. Showcase sends `requestUI` to get a fresh stream when the H.264
    /// dependency chain is broken (on return to the foreground; docs/SHOWCASE_NOTES.md §7, source/carplay_services.m
    /// :3712-3732, :3974-3985). Our own delay.
    static let keyframeWaitRequestUIDelay: TimeInterval = 3
    /// ESPCarKit: ... and after this long, stop waiting and pass non-IDR frames to the decoder again (a possibly
    /// corrupted but moving picture beats a frozen one if the phone ignores `forceKeyFrame` and sends no periodic IDR;
    /// that was the behaviour before the keyframe wait). Measured over both layers together (VideoPipelineCounters).
    /// Our own choice.
    static let keyframeWaitGiveUp: TimeInterval = 8

    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue()
            do { self.airPlayIdentity = try AirPlayCredentials() }
            catch { self.fail("AirPlay identity failed: \(error.localizedDescription)"); return }
            if configuration.audioEnabled {
                do {
                    for bits: UInt64 in [0x10000000, 0x20000000, 0x40000000] {
                        let format = try ReceiverAudioFormat(bits: bits)
                        _ = try NativeAudioDecoder(format: format)
                        _ = try NativeOpusEncoder(rate: format.sampleRate)
                    }
                    self.log("Native Opus voice encoder/decoder available (16/24/48 kHz)")
                } catch { self.fail("Wireless audio codec unavailable: \(error.localizedDescription)"); return }
            }
            self.videoBacklogLimit = PictureSettings.receiverBacklogLimit(maxFPS: configuration.maxFPS) // ESPCarKit
            // ESPCarKit: + maxFPS and the codec offer (picture options, logged once per receiver start).
            self.log("Receiver display \(configuration.width)×\(configuration.height) at up to \(configuration.maxFPS) fps; video "
                     + (configuration.requestHEVC ? "H.265 offered (H.264 also accepted)" : "H.264")
                     + "; audio \(configuration.audioEnabled ? "enabled (PCM/AAC/Opus)" : "off")")
            self.listen(configuration: configuration, identity: identity, port: configuration.port)
        }
    }
    private func listen(configuration: ReceiverConfiguration, identity: AccessoryIdentity, port: UInt16?) {
        let generation = self.generation
        do {
            // ESPCarKit: was `using: .tcp`; same TCP parameters plus keepalive (see controlParameters()).
            let candidate = try NWListener(using: Self.controlParameters(), on: port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
            if let airPlayIdentity {
                let features = CarPlayInfo.features(audio: configuration.audioEnabled)
                let txt: [String: String] = ["deviceid": configuration.deviceID,
                    "features": String(format: "0x%x,0x%x", UInt32(truncatingIfNeeded: features), UInt32(truncatingIfNeeded: features >> 32)),
                    // ESPCarKit: srcvers / pk via NativeReceiver.sourceVersion / AirPlayCredentials.publicKeyHex (same values).
                    "flags": "0x4", "model": "TDSCarKit1,1", "srcvers": Self.sourceVersion, "protovers": "1.1",
                    "pi": airPlayIdentity.identifier, "pk": airPlayIdentity.publicKeyHex]
                candidate.service = NWListener.Service(name: configuration.name, type: "_airplay._tcp", txtRecord: NWTXTRecord(txt))
                candidate.serviceRegistrationUpdateHandler = { [weak self] change in
                    self?.log("Bonjour registration: \(change)")
                    DispatchQueue.main.async { [weak self] in self?.onBonjourState?("_airplay._tcp \(change)") } // ESPCarKit
                }
            }
            listener = candidate
            candidate.stateUpdateHandler = { [weak self, weak candidate] state in
                guard let self, let candidate, self.generation == generation, self.listener === candidate else { return }
                switch state {
                case .ready:
                    guard let actualPort = candidate.port?.rawValue else { self.fail("Listener did not receive a port"); return }
                    self.log("Native RTSP listener ready on port \(actualPort)")
                    let publicKeyHex = self.airPlayIdentity?.publicKeyHex // ESPCarKit
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.advertisedPublicKeyHex = publicKeyHex // ESPCarKit
                        self.onListening?(actualPort)
                    }
                case .failed(let error):
                    if port != nil, case .posix(.EADDRINUSE) = error {
                        self.log("Port \(port!) is occupied; requesting a free port")
                        candidate.cancel(); self.listener = nil
                        self.listen(configuration: configuration, identity: identity, port: nil)
                    } else { self.fail("Listener failed: \(error.localizedDescription)") }
                default: break
                }
            }
            candidate.newConnectionHandler = { [weak self, weak candidate] connection in
                guard let self, self.generation == generation, self.listener === candidate,
                      self.connections.count < 8 else { connection.cancel(); return }
                let id = UUID(); self.connections[id] = connection
                let state = SessionState(id: id, credentials: self.airPlayIdentity) // ESPCarKit: + id
                self.sessions[id] = state
                if case .hostPort(let host, _) = connection.endpoint { state.peerAddress = "\(host)" }
                connection.stateUpdateHandler = { [weak self, weak connection] update in
                    guard let self, let connection else { return }
                    switch update {
                    case .ready:
                        self.log("Incoming control connection")
                        // ESPCarKit: does the accepted connection really carry the listener's keepalive?
                        let keepalive = (connection.parameters.defaultProtocolStack.transportProtocol
                                         as? NWProtocolTCP.Options)?.enableKeepalive
                        self.log("RTSP control connection ready (TCP keepalive requested: \(keepalive.map { $0 ? "yes" : "no" } ?? "unknown"))")
                        state.controlReady = true // ESPCarKit
                        DispatchQueue.main.async { [weak self] in self?.onControlConnected?() }
                        self.startWatchdog(id: id, state: state) // ESPCarKit
                        self.receive(connection, id: id, state: state, configuration: configuration, identity: identity)
                    case .failed(let error):
                        // ESPCarKit: shared idempotent cleanup (was controlEnded + media stop + removals); it also
                        // cancels a failed connection (e.g. TCP keepalive / drop time expired) and stops the watchdog.
                        if self.sessions[id] != nil { self.log("RTSP control connection failed: \(error.localizedDescription)") }
                        self.closeControl(connection, id: id, state: state, ending: .connectionFailed)
                    case .cancelled:
                        // ESPCarKit: see .failed; a connection this receiver cancelled (any earlier close already
                        // reported how the session ended).
                        self.closeControl(connection, id: id, state: state, ending: .closedByReceiver)
                    default: break
                    }
                }
                connection.start(queue: self.queue)
            }
            candidate.start(queue: queue)
        } catch let error as NWError {
            if port != nil, case .posix(.EADDRINUSE) = error {
                log("Port \(port!) is occupied; requesting a free port")
                listen(configuration: configuration, identity: identity, port: nil)
            } else { fail("Could not create listener: \(error.localizedDescription)") }
        } catch { fail("Could not create listener: \(error)") }
    }
    /// ESPCarKit: reports the end of a control connection that had become ready, once (diagnostics only).
    private func controlEnded(_ state: SessionState) {
        guard state.controlReady else { return }
        state.controlReady = false
        let hadMedia = state.media != nil
        let reachedRecord = state.reachedRecord // ESPCarKit
        // ESPCarKit: only the session that drives the display (latest video) dims it; an older session that ends
        // later (e.g. the dead one after a Wi-Fi drop, while the new one streams) does not.
        let drovePicture = state.hadVideo && videoSessionID == state.id
        if videoSessionID == state.id { videoSessionID = nil }
        let video = state.videoBaseline.map { "; " + videoCounters.since($0).summary } ?? "" // ESPCarKit
        DispatchQueue.main.async { [weak self] in
            if hadMedia { self?.onMediaState?("stopped (control connection closed)" + video) } // ESPCarKit: + video
            self?.onControlClosed?(reachedRecord)
            if drovePicture { self?.onVideoSessionEnded?() } // ESPCarKit
        }
    }
    private func fail(_ message: String) {
        log(message); stopOnQueue()
        DispatchQueue.main.async { [weak self] in self?.onFailure?() }
    }
    func stop() { queue.async { [weak self] in self?.stopOnQueue() } }
    func touch(x: UInt16, y: UInt16, down: Bool) {
        // ESPCarKit: to the session that drives the display (was: an arbitrary session with media).
        queue.async { [weak self] in self?.videoTargetSession()?.media?.touch(x: x, y: y, down: down) }
    }
    /// ESPCarKit: the session commands and touch go to: the one that most recently delivered video
    /// (`videoSessionID`); only while no session has delivered video, the first session with media (previous rule).
    private func videoTargetSession() -> SessionState? {
        if let id = videoSessionID { return sessions[id] }
        return sessions.values.first { $0.media != nil }
    }
    /// ESPCarKit: the display surface needs a keyframe (renderer failed / resync); asks the phone with
    /// `forceKeyFrame`, rate-limited. Same session selection as `touch`.
    func requestKeyFrame(reason: String) {
        queue.async { [weak self] in
            guard let self, let state = self.videoTargetSession() else { return }
            self.requestKeyFrame(state, reason: reason)
        }
    }
    /// ESPCarKit: the display surface has waited `keyframeWaitRequestUIDelay` for an IDR; asks the phone for a
    /// fresh stream with `requestUI` (once per wait; VideoPipelineCounters decides). Same session selection as `touch`.
    func requestUI(reason: String) {
        queue.async { [weak self] in
            guard let self, let state = self.videoTargetSession() else { return }
            self.sendRequestUI(state, reason: reason)
        }
    }
    /// ESPCarKit: `{type: requestUI}` on the session's event channel (see the RECORD case). True when written.
    @discardableResult
    private func sendRequestUI(_ state: SessionState, reason: String) -> Bool {
        guard let media = state.media else { return false }
        guard media.eventChannelConnected else { log("requestUI not sent (\(reason)): event channel not connected"); return false }
        guard media.sendCommand("requestUI") else { return false } // the media session logged why
        log("requestUI sent (\(reason))")
        return true
    }
    /// ESPCarKit: Showcase sends `{type: forceKeyFrame}` as `POST /command` on the encrypted event channel when its
    /// renderer fails / needs a resync (source/carplay_services.m:3706-3710, :3986-3992; source/Showcase.m:5858-5866).
    /// Only the first attempt of a keyframe-wait episode is logged; the end-of-wait lines carry the count.
    private func requestKeyFrame(_ state: SessionState, reason: String) {
        guard let media = state.media else { return }
        let now = PeerActivityClock.now()
        if let last = state.lastKeyFrameRequestAt, now - last < Self.nanoseconds(Self.keyFrameRequestInterval) { return }
        state.lastKeyFrameRequestAt = now
        let episode = videoCounters.activeKeyframeWaitEpisode
        let logThis = episode == nil || episode != loggedKeyFrameEpisode
        if logThis { loggedKeyFrameEpisode = episode }
        guard media.eventChannelConnected else {
            if logThis { log("forceKeyFrame not sent (\(reason)): event channel not connected") }
            return
        }
        guard media.sendCommand("forceKeyFrame") else { return } // the media session logged why (rate-limited)
        videoCounters.add(keyFrameRequests: 1)
        if logThis { log("forceKeyFrame sent (\(reason)); repeats while waiting are counted, not logged") }
    }
    /// ESPCarKit: hands one access unit to main. Never drops under normal backlog; beyond `videoBacklogLimit`
    /// in flight it drops up to (not including) the next IDR and requests a keyframe — `requestUI` once after
    /// `keyframeWaitRequestUIDelay`, and after `keyframeWaitGiveUp` without an IDR it stops dropping (see there).
    /// SPS/PPS units always pass.
    private func deliverVideo(_ data: Data, state: SessionState) {
        state.hadVideo = true
        state.videoSinceRecord += 1 // ESPCarKit: picture check (whatever happens to the unit below)
        if videoSessionID != state.id { // ESPCarKit: this session now drives the display
            if videoSessionID != nil { log("video now from a newer RTSP control session") }
            videoSessionID = state.id
            // ESPCarKit: this session's codec was held back while another session drove the display
            // (`videoCodecDetected`); it reaches main before this session's first access unit.
            if state.videoCodecReported {
                let codec = state.videoCodec
                DispatchQueue.main.async { [weak self] in self?.onVideoCodec?(codec) }
            }
        }
        if state.videoResyncing || videoInFlight >= videoBacklogLimit {
            // ESPCarKit: H.264 as before (IDR 5; SPS 7 / PPS 8 always pass); H.265 IRAP 16…21, VPS/SPS/PPS pass.
            let codec = state.videoCodec
            let types = Self.nalTypes(data, codec: codec)
            if types.contains(where: codec.keyFrameTypes.contains) {
                if state.videoResyncing { endVideoResync(state, "video resynchronized at keyframe") }
            } else if !types.contains(where: codec.isParameterSet(type:)) {
                if !state.videoResyncing {
                    state.videoResyncing = true
                    log("video backlog \(videoInFlight) frames; resyncing at next keyframe")
                }
                switch videoCounters.keyframeWaitDrop(.receiver) {
                case .giveUp:
                    // Deliver this frame even if the backlog is still over the limit (else it would restart the wait).
                    endVideoResync(state, "no keyframe after \(Int(Self.keyframeWaitGiveUp)) s; resuming without resync")
                case .requestUI:
                    videoCounters.add(dropped: 1)
                    sendRequestUI(state, reason: "no keyframe for \(Int(Self.keyframeWaitRequestUIDelay)) s")
                    requestKeyFrame(state, reason: "video backlog")
                    return
                case .wait:
                    videoCounters.add(dropped: 1)
                    requestKeyFrame(state, reason: "video backlog") // rate-limited; repeats while still waiting
                    return
                }
            }
        }
        videoInFlight += 1
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onVideo?(data)
            self.queue.async { self.videoInFlight -= 1 }
        }
    }
    /// ESPCarKit: ends the receiver-side keyframe wait (IDR arrived, give-up, or session closed), one log line.
    private func endVideoResync(_ state: SessionState, _ outcome: String) {
        guard state.videoResyncing else { return }
        state.videoResyncing = false
        if let wait = videoCounters.keyframeWaitEnded(.receiver) {
            log(outcome + String(format: " (waited %.1f s, %d keyframe requests sent)", wait.seconds, wait.keyFrameRequests))
        } else { log(outcome) }
    }
    /// ESPCarKit: NAL unit types of an Annex-B access unit (H.264: the low 5 bits of the first byte, as before;
    /// H.265: bits 1…6, `VideoStreamCodec.nalType`); empty if unparsable.
    private static func nalTypes(_ accessUnit: Data, codec: VideoStreamCodec) -> Set<UInt8> {
        Set(((try? AnnexB.units(in: accessUnit)) ?? []).compactMap { $0.first.map { codec.nalType(firstByte: $0) } })
    }
    /// ESPCarKit: a VideoConfig record of this session's screen stream named its codec (on the queue, before its
    /// parameter sets are delivered). Logged on each change, noting a mismatch with the offer. Passed on to main in order with the
    /// access units (both are `DispatchQueue.main.async` from this queue) only when this session drives the display or
    /// none does, like `deliverVideo`; otherwise `deliverVideo` passes it on when this session takes over.
    private func videoCodecDetected(_ codec: VideoStreamCodec, state: SessionState, offeredHEVC: Bool) {
        let changed = state.videoCodec != codec || !state.videoCodecReported
        state.videoCodec = codec
        state.videoCodecReported = true
        if changed {
            switch (codec, offeredHEVC) {
            case (.avc, true): log("Video codec: H.264 — H.265 was offered but the iPhone sends H.264; decoding H.264")
            case (.hevc, false): log("Video codec: H.265 (HEVC) although only H.264 was offered; decoding H.265")
            default: log("Video codec: \(codec.label)")
            }
        }
        guard videoSessionID == nil || videoSessionID == state.id else { return }
        DispatchQueue.main.async { [weak self] in self?.onVideoCodec?(codec) }
    }
    private func stopOnQueue() {
        generation = UUID(); listener?.cancel(); listener = nil
        // ESPCarKit: end every control session here, deterministically (watchdog off, session stats,
        // onControlClosed, media stopped), instead of relying on the connections' .cancelled callbacks.
        for (id, connection) in Array(connections) {
            if let state = sessions[id] { closeControl(connection, id: id, state: state, ending: .closedByReceiver) }
            else { connection.cancel() }
        }
        connections.removeAll()
        sessions.values.forEach { $0.stopWatchdog(); self.logBandwidth($0.media); $0.media?.stop(); $0.media = nil }; sessions.removeAll()
    }
    /// ESPCarKit: TCP parameters of the RTSP listener: `.tcp` plus keepalive and a connection drop time, the
    /// primary detection of a phone that vanished without FIN/RST (values and sources at `keepaliveIdle`).
    private static func controlParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = keepaliveIdle; tcp.keepaliveInterval = keepaliveInterval; tcp.keepaliveCount = keepaliveCount
        tcp.connectionDropTime = connectionDropTime
        return NWParameters(tls: nil, tcp: tcp)
    }
    /// ESPCarKit: the one cleanup for every end of a control connection (peer close, error, protocol rejection,
    /// failed/cancelled state, watchdog, receiver stop). Idempotent: watchdog off, session stats logged once,
    /// `onControlClosed` once (controlEnded), media sockets (event/video TCP, audio UDP, timing) stopped and released,
    /// bookkeeping removed, connection cancelled. `ending`: how it ended, for the picture check (reported once, by the
    /// first close of a session that had RECORDed and not been torn down).
    private func closeControl(_ connection: NWConnection, id: UUID, state: SessionState, ending: RecordedSessionEnding) {
        reportRecordedSession(state, ending: ending) // ESPCarKit
        state.stopWatchdog()
        if !state.statsLogged, let readyAt = state.readyAt {
            state.statsLogged = true
            state.noteTimingReplies()
            logSessionStats(state, readyAt: readyAt)
        }
        controlEnded(state)
        if videoSessionID == state.id { videoSessionID = nil } // ESPCarKit: never point at a removed session
        endVideoResync(state, "video resync abandoned (control connection closed)") // ESPCarKit: shared wait clock
        logBandwidth(state.media)
        state.media?.stop(); state.media = nil // after controlEnded (it reads whether media existed)
        sessions.removeValue(forKey: id); connections.removeValue(forKey: id)
        connection.cancel()
    }
    private func logSessionStats(_ state: SessionState, readyAt: UInt64) {
        let duration = Self.seconds(PeerActivityClock.now() &- readyAt)
        log(String(format: "RTSP session stats: max request gap %.1f s, max activity gap %.1f s, ",
                   Self.seconds(state.maxRequestGap), Self.seconds(state.activity.maxActivityGap))
            + "timing replies seen \(state.timingRepliesSeen ? "yes" : "no"), " + String(format: "duration %.0f s", duration)
            + (state.videoBaseline.map { ", " + videoCounters.since($0).summary } ?? "")) // ESPCarKit: + video
    }
    /// ESPCarKit: one bandwidth line per media session, when it is torn down (session TEARDOWN, control connection
    /// closed, receiver stop): its own byte counts over the time from its first RECORD to the end, which is the last
    /// peer activity on the media channels or now, whichever is earlier (a watchdog / keepalive teardown comes 15-30 s
    /// after the peer went quiet; that silence is not averaged in). Falls back to now when that moment is not after the
    /// start. Nothing without a RECORD or under 1 s. Logged once per media session.
    private func logBandwidth(_ media: CarPlayMediaSession?) {
        guard let media, !media.bandwidthLogged else { return }
        media.bandwidthLogged = true
        guard let start = media.firstRecordAt else { return }
        let now = PeerActivityClock.now()
        let lastActivity = media.lastPeerActivity // thread-safe (PeerActivityClock lock); 0 = none
        let end = min(now, lastActivity) > start ? min(now, lastActivity) : now
        let seconds = Self.seconds(end &- start)
        guard seconds >= 1 else { return }
        let bytes = media.ownBytes.snapshot()
        log(String(format: "bandwidth: video avg %.1f Mbit/s, audio avg %.0f kbit/s over %.0f s",
                   Double(bytes.video) * 8 / seconds / 1_000_000, Double(bytes.audio) * 8 / seconds / 1000, seconds))
    }
    private static func seconds(_ nanoseconds: UInt64) -> Double { Double(nanoseconds) / 1_000_000_000 }
    private static func nanoseconds(_ seconds: TimeInterval) -> UInt64 { UInt64(seconds * 1_000_000_000) }
    /// ESPCarKit: the activity watchdog of a ready control connection. Lazy: activity only updates timestamps
    /// (`PeerActivityClock`); the timer is never rescheduled per byte. When it fires it recomputes the deadline from
    /// the latest activity and either re-arms for it or closes.
    private func startWatchdog(id: UUID, state: SessionState) {
        let now = PeerActivityClock.now()
        state.activity.note(.control) // the accepted connection itself counts as control activity
        state.readyAt = now
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.watchdogFired(id) }
        state.watchdogTimer = timer
        scheduleWatchdog(state, at: now + Self.nanoseconds(Self.setupSilenceTimeout))
        timer.resume()
    }
    private func scheduleWatchdog(_ state: SessionState, at deadline: UInt64) {
        guard let timer = state.watchdogTimer else { return }
        state.watchdogDeadline = deadline
        timer.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline), leeway: .milliseconds(250))
    }
    private func watchdogFired(_ id: UUID) {
        guard let state = sessions[id], let connection = connections[id], state.watchdogTimer != nil else { return }
        let now = PeerActivityClock.now()
        state.noteTimingReplies()
        // Suspended app: the timer ran late and buffered packets are not read yet. Check again after a fresh full
        // timeout instead of closing; once per lateness episode (cleared by the next on-time check).
        if now > state.watchdogDeadline, now - state.watchdogDeadline > Self.nanoseconds(Self.watchdogLateThreshold),
           !state.lateRearmUsed {
            state.lateRearmUsed = true
            // A pending event-channel close re-arms for its short grace, else for the full timeout.
            let timeout = state.recordAccepted && state.eventClosedAt != nil ? Self.eventCloseGrace
                : (state.recordAccepted ? Self.sessionSilenceTimeout : Self.setupSilenceTimeout)
            log(String(format: "RTSP watchdog ran %.0f s late (app suspended); checking again in %.0f s",
                       Self.seconds(now - state.watchdogDeadline), timeout))
            scheduleWatchdog(state, at: now + Self.nanoseconds(timeout))
            return
        }
        state.lateRearmUsed = false
        let deadline: UInt64
        let reason: String
        var backstop = false // the all-silence rule (not the event-close rule) decided
        if state.recordAccepted {
            // Recording: ANY inbound activity of the session keeps it (never control-connection silence alone).
            let last = state.activity.last()
            var due = last + Self.nanoseconds(Self.sessionSilenceTimeout)
            var why = "no activity on any channel for \(Int(Self.sessionSilenceTimeout)) s"
            backstop = true
            if let closedAt = state.eventClosedAt {
                if last > closedAt + Self.nanoseconds(Self.eventCloseActivityMargin) {
                    // Proof of life after the event channel closed: back to the normal rule.
                    state.eventClosedAt = nil
                    log("Activity after the event channel closed; RTSP control connection kept (peer reachable)")
                } else if closedAt + Self.nanoseconds(Self.eventCloseGrace) < due {
                    due = closedAt + Self.nanoseconds(Self.eventCloseGrace)
                    why = "event channel closed and no activity for \(Int(Self.eventCloseGrace)) s"
                    backstop = false
                }
            }
            deadline = due; reason = why
        } else {
            // Pairing / SETUP phase, or after a full TEARDOWN: control-connection bytes.
            deadline = state.activity.last([.control]) + Self.nanoseconds(Self.setupSilenceTimeout)
            reason = "no RTSP control traffic for \(Int(Self.setupSilenceTimeout)) s outside a recording session"
        }
        guard now >= deadline else { scheduleWatchdog(state, at: deadline); return }
        var line = "RTSP control connection timed out: \(reason); closing (peer unreachable); silent for: "
            + silenceSummary(state, now: now) + "; event channel \(state.eventClosedAt == nil ? "open" : "closed")"
        if backstop {
            line += "; keepalive did not fire first — either keepalive is not applied to accepted connections or the phone is alive but silent"
        }
        log(line)
        closeControl(connection, id: id, state: state, ending: .connectionFailed)
    }
    /// ESPCarKit: picture check (`PictureRefusal`, docs/IOS_ARCHITECTURE.md §9b.7) — the facts of the session's
    /// latest RECORD, to main. Its end is reported once per RECORD; `.stillOpen` (the no-video check) does not use that
    /// up, so the end that may follow is still reported.
    private func reportRecordedSession(_ state: SessionState, ending: RecordedSessionEnding) {
        guard state.recordEndPending, let recordAt = state.recordAt else { return }
        if ending != .stillOpen { state.recordEndPending = false }
        let now = PeerActivityClock.now()
        let report = RecordedSessionReport(recordAccepted: true, videoAccessUnitsSinceRecord: state.videoSinceRecord,
                                           secondsSinceRecord: Self.seconds(now > recordAt ? now - recordAt : 0),
                                           ending: ending)
        DispatchQueue.main.async { [weak self] in self?.onRecordedSessionReport?(report) }
    }
    /// ESPCarKit: picture check — a session still open `PictureRefusal.noVideoTimeoutSeconds` after this RECORD
    /// (no TEARDOWN, no newer RECORD) without a single video access unit is logged and reported once.
    private func scheduleNoVideoCheck(_ state: SessionState) {
        let serial = state.recordSerial
        queue.asyncAfter(deadline: .now() + PictureRefusal.noVideoTimeoutSeconds) { [weak self, weak state] in
            guard let self, let state, self.sessions[state.id] === state, state.recordAccepted,
                  state.recordSerial == serial, state.videoSinceRecord == 0 else { return }
            self.log("No video \(Int(PictureRefusal.noVideoTimeoutSeconds)) s after RECORD; the control connection is still open")
            self.reportRecordedSession(state, ending: .stillOpen)
        }
    }
    /// ESPCarKit: diagnostics, how long each source has been silent ("never" = no activity ever seen).
    private func silenceSummary(_ state: SessionState, now: UInt64) -> String {
        let sources: [(PeerActivityClock.Source, String)] = [(.control, "control"), (.event, "event"), (.video, "video"),
                                                             (.timing, "timing"), (.audio, "audio")]
        return sources.map { source, name in
            let last = state.activity.last([source])
            return last == 0 ? "\(name) never" : name + String(format: " %.1f s", Self.seconds(now > last ? now - last : 0))
        }.joined(separator: ", ")
    }
    /// ESPCarKit: the event channel closed. After RECORD that hints at a vanished phone (device cases A and B):
    /// the deadline becomes at most `eventCloseGrace` away; any activity on any channel meanwhile cancels that.
    private func eventChannelClosed(_ state: SessionState) {
        guard state.recordAccepted, state.watchdogTimer != nil else { return }
        let now = PeerActivityClock.now()
        state.eventClosedAt = now
        let due = now + Self.nanoseconds(Self.eventCloseGrace)
        // Also when the existing deadline is already in the past (the timer is late or about to fire).
        if due < state.watchdogDeadline || state.watchdogDeadline < now { scheduleWatchdog(state, at: due) }
        log("Event channel closed after RECORD; the RTSP control connection closes in \(Int(Self.eventCloseGrace)) s "
            + "unless any channel shows activity")
    }
    /// ESPCarKit: diagnostics, RTSP request gaps after RECORD (does the phone really request every 2 s?).
    private func noteRequestGap(_ state: SessionState) {
        let now = PeerActivityClock.now()
        defer { state.lastRequestAt = now }
        if let previous = state.lastRequestAt, now > previous { requestGaps.note(Self.seconds(now - previous)) } // ESPCarKit
        guard let previous = state.lastRequestAt, now > previous, now - previous > state.maxRequestGap else { return }
        state.maxRequestGap = now - previous
        if state.maxRequestGap > Self.nanoseconds(Self.requestGapLogThreshold) {
            log(String(format: "RTSP request gap %.1f s (new maximum)", Self.seconds(state.maxRequestGap)))
        }
    }
    private final class SessionState {
        var parser = RTSPParser()
        var authenticated = false
        var setup: PairSetup?
        var verify: PairVerify?
        var cipher: ControlCipher?
        var media: CarPlayMediaSession?
        var peerAddress = ""
        var controlReady = false // ESPCarKit
        // ESPCarKit: activity watchdog and diagnostics (queue-confined, like everything here; `activity` is also
        // written from the audio render queue, under its own lock). Times are uptime nanoseconds.
        let activity = PeerActivityClock()
        var recordAccepted = false
        var reachedRecord = false // ESPCarKit: RECORD accepted at least once (a TEARDOWN does not clear it)
        var recordDiagnosticScheduled = false
        var readyAt: UInt64?
        var watchdogTimer: DispatchSourceTimer?
        var watchdogDeadline: UInt64 = .max
        var eventClosedAt: UInt64?
        var lateRearmUsed = false
        var lastRequestAt: UInt64?
        var maxRequestGap: UInt64 = 0
        var timingRepliesSeen = false
        var statsLogged = false
        // ESPCarKit: video robustness (queue-confined).
        let id: UUID // key in `sessions` / `connections`
        var hadVideo = false
        var videoResyncing = false
        var videoCodec: VideoStreamCodec = .avc // ESPCarKit: from the screen stream's VideoConfig record
        var videoCodecReported = false // ESPCarKit: the codec was logged for this session
        var lastKeyFrameRequestAt: UInt64?
        var recordRequestUISent = false // requestUI sent for the latest RECORD (else retried when the event channel connects)
        var videoBaseline: VideoPipelineCounters.Snapshot? // counters when the media session was created
        var disableBluetoothReported = false // ESPCarKit: onDisableBluetooth fired for this control connection
        // ESPCarKit: picture check (PictureRefusal): the latest RECORD (uptime ns; a counter that tells RECORDs
        // apart), video access units since it, and whether its end is still to be reported.
        var recordAt: UInt64?
        var recordSerial = 0
        var videoSinceRecord = 0
        var recordEndPending = false
        func stopWatchdog() { watchdogTimer?.cancel(); watchdogTimer = nil }
        func noteTimingReplies() { if media?.timingAnswered == true { timingRepliesSeen = true } }
        deinit { watchdogTimer?.cancel() } // ESPCarKit
        init(id: UUID, credentials: AirPlayCredentials?) { // ESPCarKit: + id
            self.id = id
            if let credentials {
                setup = PairSetup(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                    try credentials.saveController($0, key: $1)
                }
                verify = PairVerify(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                    try? credentials.controller($0)
                }
            }
        }
    }
    private func receive(_ connection: NWConnection, id: UUID, state: SessionState,
                         configuration: ReceiverConfiguration, identity: AccessoryIdentity) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, complete, error in
            guard let self, self.connections[id] != nil else { return }
            do {
                if let data, !data.isEmpty {
                    state.activity.note(.control) // ESPCarKit: activity watchdog (lazy: no rescheduling here)
                    var input = data
                    while true {
                        let plaintext = try state.cipher?.receive(input) ?? input
                        guard let request = try state.parser.append(plaintext, maximumRequests: 1).first else { break }
                        self.log("\(request.method) \(request.target.prefix(100)) [\(request.body.count) bytes]")
                        let response = try self.respond(request, state: state, configuration: configuration, identity: identity)
                        if state.recordAccepted { self.noteRequestGap(state) } // ESPCarKit: diagnostics
                        let encoded = response.encoded(for: request)
                        let wire = try state.cipher?.encrypt(encoded) ?? encoded
                        connection.send(content: wire, completion: .contentProcessed { [weak self] error in
                            if let error { self?.log("Control write failed: \(error.localizedDescription)"); connection.cancel() }
                        })
                        input = Data()
                        if state.cipher == nil, let keys = state.verify?.keys {
                            // M4 is plaintext. Only subsequent bytes use the negotiated record keys.
                            state.cipher = ControlCipher(readKey: keys.read, writeKey: keys.write)
                            input = state.parser.takeBufferedData()
                            self.log("Pair-verify accepted; encrypted control enabled")
                        }
                    }
                }
                if complete || error != nil { // ESPCarKit: was controlEnded + cancel + remove connection
                    // ESPCarKit: end of stream without an error is the phone closing the connection.
                    self.closeControl(connection, id: id, state: state,
                                      ending: error == nil ? .phoneClosedConnection : .connectionFailed)
                }
                else { self.receive(connection, id: id, state: state, configuration: configuration, identity: identity) }
            } catch {
                self.log("Control connection rejected: \(error)")
                self.closeControl(connection, id: id, state: state, ending: .connectionFailed) // ESPCarKit: was controlEnded + cancel + remove connection
            }
        }
    }
    private func respond(_ request: RTSPRequest, state: SessionState, configuration: ReceiverConfiguration,
                         identity: AccessoryIdentity) throws -> RTSPResponse {
        switch (request.method, request.target.components(separatedBy: "?")[0]) {
        case ("OPTIONS", _): return RTSPResponse()
        case ("SETUP", _):
            guard state.cipher != nil, state.authenticated, let secret = state.verify?.mediaSecret else {
                throw ProtocolError.malformed("SETUP before verified accessory session")
            }
            if state.media == nil {
                let media = CarPlayMediaSession(queue: queue, secret: secret, peerAddress: state.peerAddress, audioEnabled: configuration.audioEnabled,
                                                activity: state.activity) // ESPCarKit: + activity (watchdog)
                media.onLog = { [weak self] in self?.mediaLog($0) } // ESPCarKit: was self?.log($0)
                // ESPCarKit: H.265 offer (Setup's picture options) and the codec the phone actually sends.
                media.offerHEVC = configuration.requestHEVC
                media.onVideoCodec = { [weak self, weak state] codec in
                    guard let self, let state else { return }
                    self.videoCodecDetected(codec, state: state, offeredHEVC: configuration.requestHEVC)
                }
                // ESPCarKit: was a 3-slot semaphore that silently dropped frames; see deliverVideo.
                media.onVideo = { [weak self, weak state] data in
                    guard let self, let state else { return }
                    self.deliverVideo(data, state: state)
                }
                if state.videoBaseline == nil { state.videoBaseline = videoCounters.snapshot() } // ESPCarKit
                media.byteCounters = byteCounters // ESPCarKit: bandwidth statistics
                // ESPCarKit: RECORD's requestUI was skipped because the event channel was not connected yet
                // (Showcase does not retry; we do, once per RECORD).
                media.onEventConnected = { [weak self, weak state] in
                    guard let self, let state, state.recordAccepted, !state.recordRequestUISent else { return }
                    if self.sendRequestUI(state, reason: "event channel connected after RECORD") { state.recordRequestUISent = true }
                }
                // ESPCarKit: event channel closed → watchdog deadline at most eventCloseGrace away (weak: state owns media).
                media.onEventClosed = { [weak self, weak state] in
                    guard let self, let state else { return }
                    self.eventChannelClosed(state)
                }
                // ESPCarKit: phone commands on the event channel are handled like those on the control connection.
                media.onCommand = { [weak self, weak state] command in
                    guard let self, let state else { return }
                    self.handleCommand(command, state: state, channel: "event channel")
                }
                state.media = media
                mediaState("set up (SETUP)") // ESPCarKit
            }
            return RTSPResponse(body: try state.media!.setup(request.body), contentType: "application/x-apple-binary-plist")
        case ("RECORD", _):
            guard state.media != nil else { throw ProtocolError.malformed("RECORD before SETUP") }
            log("CarPlay RECORD accepted; waiting for video")
            state.reachedRecord = true // ESPCarKit
            if !state.recordDiagnosticScheduled { // ESPCarKit: once, 10 s after RECORD
                state.recordDiagnosticScheduled = true
                queue.asyncAfter(deadline: .now() + 10) { [weak self, weak state] in
                    guard let self, let state, state.watchdogTimer != nil else { return }
                    state.noteTimingReplies()
                    self.log("timing replies: \(state.timingRepliesSeen ? "yes" : "no") after 10 s")
                }
            }
            state.recordAccepted = true // ESPCarKit: watchdog switches to sessionSilenceTimeout (any channel)
            state.activity.setGapTracking(true) // ESPCarKit: diagnostics
            // ESPCarKit: picture check (PictureRefusal) — this RECORD's facts, reported when the session ends and,
            // without video, once after noVideoTimeoutSeconds.
            state.recordAt = PeerActivityClock.now(); state.recordSerial += 1; state.videoSinceRecord = 0
            state.recordEndPending = true
            if state.media?.firstRecordAt == nil { state.media?.firstRecordAt = state.recordAt } // ESPCarKit: bandwidth average window
            scheduleNoVideoCheck(state)
            mediaState("recording (RECORD accepted)") // ESPCarKit
            // ESPCarKit: after the 200 is sent, ask the phone for the first UI frame with `{type: requestUI}` on the
            // event channel, as Showcase does right after its RECORD response (source/carplay_services.m:4945-4949,
            // :3700-3704). Unlike Showcase, when the event channel is not connected yet it is sent once it connects
            // (media.onEventConnected, set at SETUP); `recordRequestUISent` keeps it to one per RECORD.
            state.recordRequestUISent = false
            queue.async { [weak self, weak state] in
                guard let self, let state, let media = state.media, !state.recordRequestUISent else { return }
                if !media.eventChannelConnected {
                    self.log("requestUI not sent yet (record started): event channel not connected; sending when it connects")
                } else if self.sendRequestUI(state, reason: "record started") { state.recordRequestUISent = true }
            }
            return RTSPResponse()
        case ("POST", "/pair-setup"):
            guard state.cipher == nil, let setup = state.setup else { throw ProtocolError.malformed("pair-setup unavailable") }
            let fields = try TLV8.decode(request.body)
            log("Pair-setup state \(fields[6]?.first ?? 0), method \(fields[0]?.first.map(String.init) ?? "absent")")
            let body = try setup.handle(request.body)
            if setup.complete { log("Pair-setup complete; verified controller saved") }
            return RTSPResponse(body: body, contentType: "application/pairing+tlv8")
        case ("POST", "/pair-verify"):
            guard state.cipher == nil, let verify = state.verify else { throw ProtocolError.malformed("pair-verify unavailable") }
            return RTSPResponse(body: try verify.handle(request.body), contentType: "application/pairing+tlv8")
        case ("GET", "/info"), ("POST", "/info"):
            let info = CarPlayInfo.build(configuration)
            return RTSPResponse(body: try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0),
                                contentType: "application/x-apple-binary-plist")
        case ("POST", "/auth-setup"):
            let body = try MFiSAP.respond(to: request.body, identity: identity)
            state.authenticated = true
            log("MFiSAP response generated; awaiting phone acceptance")
            return RTSPResponse(body: body)
        case ("POST", "/feedback"):
            if let feedback = try state.media?.feedback() {
                return RTSPResponse(body: feedback, contentType: "application/x-apple-binary-plist")
            }
            return RTSPResponse()
        case ("POST", "/command"):
            guard state.cipher != nil else { throw ProtocolError.malformed("command before verification") }
            // ESPCarKit: parsing moved to CarPlayCommand (shared with the event channel); same throw / answer.
            if let command = try CarPlayCommand(body: request.body) { handleCommand(command, state: state, channel: nil) }
            return RTSPResponse()
        case ("TEARDOWN", _):
            if try state.media?.teardown(request.body) == true {
                // ESPCarKit: the phone ended the whole media session (picture check; nothing after a RECORD that
                // was already reported).
                reportRecordedSession(state, ending: .phoneTeardown)
                state.noteTimingReplies() // ESPCarKit: before the media session is released
                logBandwidth(state.media)
                state.media = nil; mediaState("torn down (TEARDOWN)") // ESPCarKit: + mediaState
                endVideoResync(state, "video resync abandoned (TEARDOWN)") // ESPCarKit: shared wait clock
                // ESPCarKit: no session any more → watchdog back to setupSilenceTimeout on control bytes.
                state.recordAccepted = false; state.eventClosedAt = nil; state.lastRequestAt = nil
                state.activity.setGapTracking(false)
            }
            return RTSPResponse()
        case ("FLUSH", _):
            // ESPCarKit: the phone sends FLUSH when audio restarts; upstream answered 501. Showcase answers 200
            // (source/carplay_services.m:5377-5380, :5158-5172; docs/SHOWCASE_NOTES.md §4.3 / P1-3). Audio IS
            // buffered (CarPlayAudio schedules buffers on an AVAudioPlayerNode, capped at about 2 s, normally a
            // 40-180 ms prebuffer); answering 200 without flushing is no worse than the previous 501: at most a short
            // stale tail plays. No real flush is implemented. Other unknown methods still get 501 below.
            log("FLUSH \(request.target.prefix(80)) answered 200 OK (audio not flushed)")
            return RTSPResponse()
        default:
            log("Not implemented yet: \(request.method) \(request.target.prefix(80)); no session claimed")
            return RTSPResponse(status: 501, reason: "Not Implemented")
        }
    }
    /// ESPCarKit: one handler for phone→receiver commands, whether they came on the control connection
    /// (`channel` nil) or the event channel. Logs every command; reports `disableBluetooth` once per control
    /// connection, and only while it is open (a command delivered after its end is only logged).
    private func handleCommand(_ command: CarPlayCommand, state: SessionState, channel: String?) {
        log("CarPlay command\(channel.map { " (\($0))" } ?? ""): \(command.type); "
            + "fields: \(command.fields.keys.sorted().joined(separator: ", "))")
        if command.type == "modesChanged", let params = command.fields["params"] as? [String: Any] {
            for resource in params["resources"] as? [[String: Any]] ?? [] {
                let fields = ["resourceID", "entity", "permanentEntity"].compactMap { key -> String? in
                    guard let value = resource[key] as? NSNumber else { return nil }
                    return "\(key)=\(value)"
                }
                log("CarPlay resource: \(fields.joined(separator: ", "))")
            }
        }
        if command.type == CarPlayCommand.disableBluetooth, state.controlReady, !state.disableBluetoothReported {
            state.disableBluetoothReported = true
            DispatchQueue.main.async { [weak self] in self?.onDisableBluetooth?() }
        }
    }
    private func log(_ message: String) { DispatchQueue.main.async { [weak self] in self?.onLog?(message) } }
    // ESPCarKit: media-session lines go to onMediaLog when set (else onLog, as upstream); media state hook.
    private func mediaLog(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            (self.onMediaLog ?? self.onLog)?(message)
        }
    }
    private func mediaState(_ description: String) {
        DispatchQueue.main.async { [weak self] in self?.onMediaState?(description) }
    }
}

/// ESPCarKit: the latest and the largest RTSP request gap (seconds) since `reset()`, for the full-screen statistics.
/// Written on the receiver queue, read on main; one uncontended lock per request.
final class RequestGapMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Double?
    private var maximum: Double = 0
    func note(_ seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        last = seconds; maximum = max(maximum, seconds)
    }
    func snapshot() -> (last: Double, max: Double)? {
        lock.lock(); defer { lock.unlock() }
        return last.map { ($0, maximum) }
    }
    func reset() {
        lock.lock(); defer { lock.unlock() }
        last = nil; maximum = 0
    }
}

/// ESPCarKit: cumulative video pipeline counters, written by the receiver queue (resync drops, keyframe requests)
/// and the main-thread H264Surface (frames enqueued to the decoder, resync drops, recovery flushes). Per-session values
/// are deltas between snapshots. Thread-safe; one uncontended lock per frame.
/// Also the keyframe-wait clock shared by the two layers that drop non-IDR frames while waiting for an IDR (receiver
/// backlog resync on the receiver queue, H264Surface on main), so they escalate once and do not each wait
/// `NativeReceiver.keyframeWaitGiveUp` in sequence.
final class VideoPipelineCounters: @unchecked Sendable {
    struct Snapshot {
        var decoded = 0, droppedForResync = 0, keyFrameRequests = 0, decoderFlushes = 0
        var droppedForParameterChange = 0 // ESPCarKit: queued frames discarded because SPS/PPS changed
        var summary: String {
            "video \(decoded) frames to decoder, \(droppedForResync) dropped for resync, "
                + "\(droppedForParameterChange) dropped for SPS/PPS change, "
                + "\(keyFrameRequests) keyframe requests, \(decoderFlushes) decoder flushes"
        }
    }
    private let lock = NSLock()
    private var value = Snapshot()
    func add(decoded: Int = 0, dropped: Int = 0, droppedParameterChange: Int = 0, keyFrameRequests: Int = 0,
             flushes: Int = 0) {
        lock.lock(); defer { lock.unlock() }
        value.decoded += decoded; value.droppedForResync += dropped
        value.droppedForParameterChange += droppedParameterChange
        value.keyFrameRequests += keyFrameRequests; value.decoderFlushes += flushes
    }
    func snapshot() -> Snapshot { lock.lock(); defer { lock.unlock() }; return value }
    func since(_ base: Snapshot) -> Snapshot {
        let now = snapshot()
        return Snapshot(decoded: now.decoded - base.decoded, droppedForResync: now.droppedForResync - base.droppedForResync,
                        keyFrameRequests: now.keyFrameRequests - base.keyFrameRequests,
                        decoderFlushes: now.decoderFlushes - base.decoderFlushes,
                        droppedForParameterChange: now.droppedForParameterChange - base.droppedForParameterChange)
    }

    // MARK: keyframe-wait clock (ESPCarKit)
    enum KeyframeWaitLayer: Int { case receiver = 0, display = 1 }
    enum KeyframeWaitStep { case wait, requestUI, giveUp }
    /// Per layer (index = rawValue), uptime ns: start of the current wait (its first dropped frame; 0 = not waiting),
    /// start and end of its previous wait, keyFrameRequests at the current wait's start.
    private var waitStart: [UInt64] = [0, 0], previousStart: [UInt64] = [0, 0], previousEnd: [UInt64] = [0, 0]
    private var waitRequestBase = [0, 0]
    private var requestUIForStart: UInt64 = 0 // combined start for which `.requestUI` was returned
    private var episode = 0 // bumped when a wait starts while neither layer waits
    /// A layer dropped a non-IDR frame while waiting for an IDR (starts its wait on the first one). The wait is
    /// measured from the earliest start of this layer's wait and of the other layer's wait if the two overlapped
    /// (the picture has been frozen since then). `.requestUI` once per such combined wait after
    /// `keyframeWaitRequestUIDelay`; `.giveUp` after `keyframeWaitGiveUp` — the caller stops waiting and calls
    /// `keyframeWaitEnded`. Wall clock: a pause in the stream counts too.
    func keyframeWaitDrop(_ layer: KeyframeWaitLayer) -> KeyframeWaitStep {
        let now = PeerActivityClock.now()
        lock.lock(); defer { lock.unlock() }
        let own = layer.rawValue, other = 1 - own
        if waitStart[own] == 0 {
            if waitStart[other] == 0 { episode += 1 }
            waitStart[own] = now; waitRequestBase[own] = value.keyFrameRequests
        }
        var start = waitStart[own]
        if waitStart[other] != 0 { start = min(start, waitStart[other]) }
        else if previousStart[other] != 0, previousEnd[other] >= waitStart[own] { start = min(start, previousStart[other]) }
        let elapsed = now > start ? Double(now - start) / 1_000_000_000 : 0
        if elapsed >= NativeReceiver.keyframeWaitGiveUp { return .giveUp }
        if elapsed >= NativeReceiver.keyframeWaitRequestUIDelay, requestUIForStart != start {
            requestUIForStart = start
            return .requestUI
        }
        return .wait
    }
    /// The layer stopped waiting (IDR, give-up, reset). Its wait's duration and the keyframe requests sent meanwhile
    /// (both layers' requests count); nil when it was not waiting.
    @discardableResult
    func keyframeWaitEnded(_ layer: KeyframeWaitLayer) -> (seconds: Double, keyFrameRequests: Int)? {
        let now = PeerActivityClock.now()
        lock.lock(); defer { lock.unlock() }
        let own = layer.rawValue
        guard waitStart[own] != 0 else { return nil }
        let result = (seconds: now > waitStart[own] ? Double(now - waitStart[own]) / 1_000_000_000 : 0,
                      keyFrameRequests: value.keyFrameRequests - waitRequestBase[own])
        previousStart[own] = waitStart[own]; previousEnd[own] = now; waitStart[own] = 0
        return result
    }
    /// Id of the wait episode in progress (either layer waiting), nil when none.
    var activeKeyframeWaitEpisode: Int? {
        lock.lock(); defer { lock.unlock() }
        return waitStart.contains { $0 != 0 } ? episode : nil
    }
}
