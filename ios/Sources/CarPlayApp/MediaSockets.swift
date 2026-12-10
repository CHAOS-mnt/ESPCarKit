import Foundation
import Darwin
import os
import TDSCarKitCore

/// Queue-confined socket helpers. Ports are bound synchronously before SETUP replies.
final class MediaTCPListener {
    let port: UInt16
    private var source: DispatchSourceRead?
    var onConnection: ((MediaTCPConnection) -> Void)?
    // ESPCarKit: + lowLatency (event channel): accepted sockets get TCP_NODELAY, SO_NET_SERVICE_TYPE = VO,
    // IP_TOS 0xC0 and SO_KEEPALIVE (system default timers), as Showcase does on its event socket
    // (source/carplay_services.m:2726-2732, SO_KEEPALIVE :2730; set_event_socket_qos :2096-2118; docs/SHOWCASE_NOTES.md
    // §1.1). Its private SO_TRAFFIC_CLASS is not used. A failed option is only logged. Default false: video/other
    // listeners unchanged.
    init(queue: DispatchQueue, peerAddress: String, lowLatency: Bool = false) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
        var allowed = in_addr()
        guard inet_pton(AF_INET, peerAddress, &allowed) == 1 else { close(fd); throw ProtocolError.malformed("IPv4 media peer required") }
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(fd, 2) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { close(fd); throw POSIXError(.EIO) }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) } }
        guard named == 0 else { close(fd); throw POSIXError(.EIO) }
        port = UInt16(bigEndian: address.sin_port)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        self.source = source
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var remote = sockaddr_in(); var count = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &remote) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &count) } }
            guard client >= 0 else { return }
            guard remote.sin_addr.s_addr == allowed.s_addr, let callback = self.onConnection else { close(client); return }
            let options = lowLatency ? Self.applyLowLatency(client) : nil // ESPCarKit
            let connection = MediaTCPConnection(fd: client, queue: queue)
            connection.socketOptions = options // ESPCarKit
            callback(connection)
        }
        source.setCancelHandler { close(fd) }; source.resume()
    }
    /// ESPCarKit: see `init(lowLatency:)`; returns a one-line result for the log.
    private static func applyLowLatency(_ fd: Int32) -> String {
        func set(_ level: Int32, _ name: Int32, _ value: Int32) -> String {
            var value = value
            return setsockopt(fd, level, name, &value, socklen_t(MemoryLayout<Int32>.size)) == 0 ? "ok" : "failed (errno \(errno))"
        }
        return "TCP_NODELAY " + set(IPPROTO_TCP, TCP_NODELAY, 1)
            + ", SO_NET_SERVICE_TYPE VO " + set(SOL_SOCKET, SO_NET_SERVICE_TYPE, NET_SERVICE_TYPE_VO)
            + ", IP_TOS 0xC0 " + set(IPPROTO_IP, IP_TOS, 0xC0)
            + ", SO_KEEPALIVE " + set(SOL_SOCKET, SO_KEEPALIVE, 1) // ESPCarKit
    }
    func stop() { source?.cancel(); source = nil; onConnection = nil }
    deinit { stop() }
}

final class MediaTCPConnection {
    private let io: DispatchIO
    private let queue: DispatchQueue
    private var pending = 0
    private var stopped = false
    private var closeNotified = false // ESPCarKit: onClose fires at most once
    /// ESPCarKit: result of the low-latency socket options (event channel only), for the log.
    var socketOptions: String?
    var onBytes: ((Data) throws -> Void)?
    var onClose: (() -> Void)?
    init(fd: Int32, queue: DispatchQueue) {
        self.queue = queue
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        io = DispatchIO(type: .stream, fileDescriptor: fd, queue: queue) { _ in close(fd) }
        io.setLimit(lowWater: 1); io.setLimit(highWater: 65536)
    }
    func start() {
        io.read(offset: 0, length: Int.max, queue: queue) { [weak self] done, data, error in
            guard let self, !self.stopped else { return }
            do { if let data, !data.isEmpty { try self.onBytes?(Data(data)) } }
            catch { self.stop(); self.notifyClose(); return }
            if done || error != 0 { self.stop(); self.notifyClose() }
        }
    }
    /// ESPCarKit: bytes `send` accepts in flight (was an inline 256 KiB literal).
    static let outputLimit = 256 * 1024
    /// ESPCarKit: `send` of `bytes` bytes would be accepted (not stopped, fits the output queue). Lets a caller
    /// that encrypts with a nonce counter check BEFORE encrypting, so a refused write never consumes a nonce. Queue.
    func canSend(bytes: Int) -> Bool { !stopped && pending + bytes <= Self.outputLimit }
    func send(_ data: Data) throws {
        guard canSend(bytes: data.count) else { throw ProtocolError.limitExceeded("event output queue") } // ESPCarKit
        pending += data.count
        let bytes = data.withUnsafeBytes { DispatchData(bytes: $0) }
        io.write(offset: 0, data: bytes, queue: queue) { [weak self] done, _, error in
            guard let self else { return }
            if done { self.pending -= data.count }
            if error != 0 { self.stop(); self.notifyClose() } // ESPCarKit: once
        }
    }
    // ESPCarKit: shared by the read and send error paths so the close callback fires at most once.
    private func notifyClose() { guard !closeNotified else { return }; closeNotified = true; onClose?() }
    func stop() { guard !stopped else { return }; stopped = true; io.close(flags: .stop); onBytes = nil }
    deinit { stop() }
}

/// ESPCarKit: cumulative inbound media bytes of the receiver (all sessions; per-session values are deltas between
/// snapshots, like `VideoPipelineCounters`). Video: bytes read from the video TCP socket (ciphertext incl. framing,
/// i.e. what crossed Wi-Fi, before decryption). Audio: `wire` datagrams of every audio stream (before decryption).
/// Thread-safe: video is added on the receiver queue, audio on CarPlayAudio's render queue; the UI reads on main.
final class MediaByteCounters: @unchecked Sendable {
    struct Snapshot { var video = 0, audio = 0 }
    private let lock = NSLock()
    private var value = Snapshot()
    func add(video: Int = 0, audio: Int = 0) {
        lock.lock(); defer { lock.unlock() }
        value.video += video; value.audio += audio
    }
    func snapshot() -> Snapshot { lock.lock(); defer { lock.unlock() }; return value }
    func since(_ base: Snapshot) -> Snapshot {
        let now = snapshot()
        return Snapshot(video: now.video - base.video, audio: now.audio - base.audio)
    }
}

/// ESPCarKit: inbound activity of one RTSP control session (control bytes, event/video TCP bytes, timing and
/// audio UDP datagrams from the peer), read lazily by NativeReceiver's watchdog. Times are uptime nanoseconds
/// (`DispatchTime`), 0 = never. Thread-safe: audio packets are noted on CarPlayAudio's render queue, everything else
/// on the receiver queue. One uncontended lock per note, no dispatch per packet.
final class PeerActivityClock: @unchecked Sendable {
    enum Source: Int, CaseIterable { case control, event, video, timing, audio }
    static let mediaSources: [Source] = [.event, .video, .timing, .audio]
    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    // ESPCarKit: os_unfair_lock (was NSLock); needs a stable address, hence the heap pointer.
    private let lock: UnsafeMutablePointer<os_unfair_lock> = {
        let pointer = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        pointer.initialize(to: os_unfair_lock())
        return pointer
    }()
    deinit { lock.deinitialize(count: 1); lock.deallocate() }
    private var last = [UInt64](repeating: 0, count: Source.allCases.count)
    private var gapTracking = false
    private var gapFrom: UInt64 = 0
    private var maxGap: UInt64 = 0
    func note(_ source: Source) {
        let now = Self.now()
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        last[source.rawValue] = max(last[source.rawValue], now)
        if gapTracking, now > gapFrom { maxGap = max(maxGap, now - gapFrom); gapFrom = now }
    }
    /// Latest activity among `sources` (all when nil).
    func last(_ sources: [Source]? = nil) -> UInt64 {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        var result: UInt64 = 0 // no allocation while holding the lock
        if let sources { for source in sources { result = max(result, last[source.rawValue]) } }
        else { for value in last { result = max(result, value) } }
        return result
    }
    /// Largest gap between consecutive activity (any source) while tracking was on, in ns.
    var maxActivityGap: UInt64 { os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }; return maxGap }
    /// On: gaps are measured from now (the trailing silence before a close is not a gap). Off: no measuring.
    func setGapTracking(_ on: Bool) {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        if on, !gapTracking { gapFrom = Self.now() }
        gapTracking = on
    }
}

final class MediaTiming {
    let port: UInt16
    /// ESPCarKit: a timing datagram arrived from the peer (`reply`: an answer to our request, else the peer's own
    /// request). On the queue. Feeds the receiver's activity watchdog.
    var onPeerDatagram: ((_ reply: Bool) -> Void)?
    private var source: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var pending: Data?
    private var offset: Double = 0
    private let origin = Date().timeIntervalSince1970 + 2_208_988_800
    private let monotonic = ProcessInfo.processInfo.systemUptime
    private func now() -> Double { origin + ProcessInfo.processInfo.systemUptime - monotonic + offset }
    func timestamp() -> UInt64 { Self.encode(now()).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) } }
    private static func encode(_ time: Double) -> Data {
        let seconds = UInt64(time.rounded(.down)), fraction = UInt64((time - time.rounded(.down)) * 4_294_967_296)
        let value = (seconds << 32) | fraction
        return Data(stride(from: 56, through: 0, by: -8).map { UInt8(truncatingIfNeeded: value >> $0) })
    }
    private static func decode(_ bytes: Data) -> Double {
        let value = bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return Double(value >> 32) + Double(value & 0xffffffff) / 4_294_967_296
    }
    init(queue: DispatchQueue, peerAddress: String, peerPort: UInt16) throws {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var remote = sockaddr_in(); remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); remote.sin_family = sa_family_t(AF_INET); remote.sin_port = peerPort.bigEndian
        guard inet_pton(AF_INET, peerAddress, &remote.sin_addr) == 1 else { close(fd); throw ProtocolError.malformed("timing peer") }
        var local = sockaddr_in(); local.sin_len = remote.sin_len; local.sin_family = remote.sin_family
        let bound = withUnsafePointer(to: &local) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { close(fd); throw POSIXError(.EIO) }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &local) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) } }
        guard named == 0 else { close(fd); throw POSIXError(.EIO) }
        port = UInt16(bigEndian: local.sin_port)
        let send: (Data) -> Void = { data in
            data.withUnsafeBytes { bytes in
                _ = withUnsafePointer(to: &remote) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            }
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue); self.source = source
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var bytes = [UInt8](repeating: 0, count: 2048), peer = sockaddr_in(); var count = socklen_t(MemoryLayout<sockaddr_in>.size)
            let length = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &bytes, bytes.count, 0, $0, &count) } }
            guard length == 32, peer.sin_addr.s_addr == remote.sin_addr.s_addr, peer.sin_port == remote.sin_port else { return }
            let message = Data(bytes.prefix(length))
            self.onPeerDatagram?(bytes[1] == 211) // ESPCarKit: activity watchdog hook
            if bytes[1] == 210 {
                var response = Data([0x80, 211, 0, 7]) + Data(count: 4)
                response += message.suffix(8); response += Self.encode(self.now()); response += Self.encode(self.now()); send(response)
            } else if bytes[1] == 211, let pending = self.pending, message.subdata(in: 8..<16) == pending {
                let t1 = Self.decode(pending), t2 = Self.decode(message.subdata(in: 16..<24)), t3 = Self.decode(message.suffix(8)), t4 = self.now()
                let rtt = (t4 - t1) - (t3 - t2)
                if rtt >= 0, rtt < 1 { self.offset += ((t2 - t1) + (t3 - t4)) / 2 }
                self.pending = nil
            }
        }
        source.setCancelHandler { close(fd) }; source.resume()
        if peerPort != 0 {
            let timer = DispatchSource.makeTimerSource(queue: queue); self.timer = timer
            timer.schedule(deadline: .now(), repeating: 1)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let stamp = Self.encode(self.now()); self.pending = stamp
                send(Data([0x80, 210, 0, 7]) + Data(count: 20) + stamp)
            }
            timer.resume()
        }
    }
    func stop() { timer?.cancel(); timer = nil; source?.cancel(); source = nil }
    deinit { stop() }
}
