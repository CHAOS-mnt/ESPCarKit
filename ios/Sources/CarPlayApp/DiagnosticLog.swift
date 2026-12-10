// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// Shared, bounded, module-tagged log for the ESP32 bridge screens and the Activity tab (which reads only new lines,
// `lines(after:)`, through `ActivityLogSource`). Every kept line is mirrored to the
// device log (`DeviceLog`, tag ESPCK) as "[MODULE] message". Thread-safe; appends may come from any queue.
// Callers must never pass secrets (Wi-Fi passphrase, Bridge PSK, key material).
//
// Noise control: known-chatty lines (`ChattyLogLines`: upstream POST /feedback, modesChanged, CarPlay resource,
// Audio health, the bridge reconnect loop) go through a `ChattyLogFilter`; suppressed lines are neither kept nor
// mirrored, and a summary line is written instead. Lines that look like problems are never limited; an
// Audio health line whose underrun / late / overflow / rejected counters changed always passes.
//
// Session-start captures: `markBootstrapStart` keeps the next `captureLines` lines (plus a little context) in a
// separate buffer, for the most recent `maximumCaptures` bootstraps, so the handshake survives the rolling buffer.
// `rememberPinCandidate(_:)` (StartSession sent) copies that bootstrap's capture, and `promotePinCandidate()`
// (an AirPlay control connection arrived) pins the copy: one pinned capture, replaced by the next pin, so
// automatic resets and later bootstraps cannot evict the bootstrap that led to AirPlay.
// `exportText()` starts with a header naming the app version (`BundleVersion`), then writes the pinned capture, then
// the rolling captures, then the rolling buffer;
// `writeLatestExport` puts the same text in Documents/Logs/espcarkit-latest.log (USB file sharing; excluded
// from backup).
import Foundation
import WirelessCarPlay

final class DiagnosticLog {
    enum Module: String {
        case bridge = "BRIDGE"
        case iap2 = "IAP2"
        case session = "SESSION"
        case rtsp = "RTSP"
        case media = "MEDIA"
        case app = "APP"
    }

    static let shared = DiagnosticLog()
    static let capacity = 2000
    static let captureLines = 400
    static let maximumCaptures = 3
    /// Rolling-buffer lines copied into a new capture as context (the lines just before the mark).
    static let captureContextLines = 20
    static let latestExportFileName = "espcarkit-latest.log"

    private struct Capture {
        var id: Int
        var title: String
        var lines: [String]
        var remaining: Int
    }

    private let lock = NSLock()
    private var lines: [String] = []
    private var captures: [Capture] = []
    /// Capture of the most recent bootstrap that led to an AirPlay control connection (kept off the rolling list).
    private var pinned: Capture?
    /// Copy of the capture of the bootstrap that sent StartSession; pinned when an AirPlay control connection follows.
    private var pinCandidate: Capture?
    private var nextCaptureID = 0
    private var revisionCounter = 0
    /// Lines stored since launch (never reset, also not by `clear()`): the number of the latest line, for
    /// `lines(after:)` (the Activity tab).
    private var storedLineCount = 0
    private var limiter = ChattyLogFilter()
    private let fileQueue = DispatchQueue(label: "io.github.chaos-mnt.espcarkit.diagnosticlog.file", qos: .utility)

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private static var uptime: Double { ProcessInfo.processInfo.systemUptime }

    /// Changes whenever a line is appended or the log is cleared (for cheap UI polling).
    var revision: Int { lock.lock(); defer { lock.unlock() }; return revisionCounter }

    func append(_ module: Module, _ message: String) {
        let now = Self.uptime
        var kept: [(Module, String)] = []
        lock.lock()
        kept += dueSummaries(now: now)
        if let outcome = limiter.submit(module: module.rawValue, message: message, now: now) {
            kept += outcome.summaries.map { (Self.module(ofKey: $0.key) ?? module, Self.summaryText($0)) }
            if outcome.emit {
                kept.append((module, outcome.suppressedBefore > 0
                             ? "\(message) (+\(outcome.suppressedBefore) similar suppressed)" : message))
            }
        } else {
            kept.append((module, message))
        }
        store(kept)
        lock.unlock()
        mirror(kept)
    }

    /// Starts a session-start capture (the coordinator calls this when a bootstrap begins on a new transport session).
    /// Returns the capture's id (for `rememberPinCandidate`).
    @discardableResult
    func markBootstrapStart(_ title: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let header = "==== \(Self.formatter.string(from: Date())) \(title) (up to \(Self.captureContextLines) lines of context, "
            + "then the first \(Self.captureLines) lines) ===="
        captures.append(Capture(id: nextCaptureID, title: title, lines: [header] + lines.suffix(Self.captureContextLines),
                                remaining: Self.captureLines))
        let id = nextCaptureID
        nextCaptureID += 1
        if captures.count > Self.maximumCaptures { captures.removeFirst(captures.count - Self.maximumCaptures) }
        return id
    }

    /// Remembers a copy of capture `id` as the pin candidate (the coordinator calls this when StartSession was sent
    /// and no control connection is open), so later eviction cannot lose it. The copy keeps receiving the lines
    /// appended to that capture until it is replaced by another candidate or promoted.
    func rememberPinCandidate(_ id: Int) {
        lock.lock()
        if let capture = captures.first(where: { $0.id == id }) { pinCandidate = capture }
        lock.unlock()
    }

    /// Pins the candidate (the coordinator calls this when an AirPlay control connection follows StartSession): it is
    /// kept, and exported first, until the next pin or `clear()`. It keeps collecting its remaining lines.
    func promotePinCandidate() {
        lock.lock()
        if let candidate = pinCandidate { pinned = candidate; pinCandidate = nil }
        lock.unlock()
    }

    func snapshot() -> (revision: Int, lines: [String]) {
        lock.lock(); defer { lock.unlock() }
        return (revisionCounter, lines)
    }

    /// The rolling-buffer lines stored after line number `sequence` (lines are numbered from 1 since launch; lines that
    /// already left the buffer, or were cleared, are not returned), and the number of the latest line.
    func lines(after sequence: Int) -> (sequence: Int, lines: [String]) {
        lock.lock(); defer { lock.unlock() }
        let newer = min(max(0, storedLineCount - sequence), lines.count)
        return (storedLineCount, Array(lines.suffix(newer)))
    }

    /// Clears the rolling buffer, the session-start captures and the rate limiter.
    func clear() {
        lock.lock()
        lines.removeAll()
        captures.removeAll()
        pinned = nil
        pinCandidate = nil
        limiter.reset()
        revisionCounter &+= 1
        lock.unlock()
    }

    /// Rolling buffer only.
    func text() -> String { snapshot().lines.joined(separator: "\n") }

    /// Export: pending rate-limit summaries are written first, then the session-start captures (oldest first),
    /// then the rolling buffer. Contains only lines that are also in the on-screen log (plus section headers).
    func exportText() -> String {
        let now = Self.uptime
        lock.lock()
        let pending = limiter.flush(now: now).map { (Self.module(ofKey: $0.key) ?? .app, Self.summaryText($0)) }
        store(pending)
        let pinnedCapture = pinned
        let captured = captures.filter { $0.id != pinned?.id }   // the pinned one is exported once, first
        let rolling = lines
        lock.unlock()
        mirror(pending)

        var out: [String] = []
        out.append("ESPCarKit \(BundleVersion.display) diagnostic log, exported \(ISO8601DateFormatter().string(from: Date()))")
        out.append("")
        if let pinnedCapture {
            out.append("######## PINNED SESSION-START CAPTURE (last bootstrap that led to an AirPlay control connection): "
                       + "\(pinnedCapture.title) ########")
            out += pinnedCapture.lines
            out.append("")
        }
        if captured.isEmpty {
            out.append(pinnedCapture == nil ? "==== No session-start captures ====" : "==== No other session-start captures ====")
        } else {
            for (index, capture) in captured.enumerated() {
                out.append("######## SESSION-START CAPTURE \(index + 1) of \(captured.count): \(capture.title) ########")
                out += capture.lines
                out.append("")
            }
            out.append("######## END OF SESSION-START CAPTURES ########")
        }
        out.append("")
        out.append("######## ROLLING LOG (most recent \(rolling.count) of at most \(Self.capacity) lines) ########")
        out += rolling
        return out.joined(separator: "\n")
    }

    /// Writes `exportText()` to Documents/Logs/espcarkit-latest.log (overwritten) off the calling queue.
    func writeLatestExport(reason: String) {
        let text = exportText()
        fileQueue.async {
            do {
                let fileManager = FileManager.default
                var directory = try fileManager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                    .appendingPathComponent("Logs", isDirectory: true)
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try directory.setResourceValues(values)
                let url = directory.appendingPathComponent(Self.latestExportFileName)
                try Data(text.utf8).write(to: url, options: .atomic)
                DeviceLog.write("[APP] log written to Documents/Logs/\(Self.latestExportFileName) (\(reason))")
            } catch {
                // On screen too (append mirrors the line to the device log).
                self.append(.app, "could not write Documents/Logs/\(Self.latestExportFileName) (\(reason)): "
                            + error.localizedDescription)
            }
        }
    }

    // MARK: - Private (lock held unless noted)

    private func dueSummaries(now: Double) -> [(Module, String)] {
        limiter.dueSummaries(now: now).map { (Self.module(ofKey: $0.key) ?? .app, Self.summaryText($0)) }
    }

    private func store(_ kept: [(Module, String)]) {
        guard !kept.isEmpty else { return }
        let time = Self.formatter.string(from: Date())
        for (module, message) in kept {
            let line = "\(time) [\(module.rawValue)] \(message)"
            lines.append(line)
            storedLineCount += 1
            if var capture = captures.last, capture.remaining > 0 {
                capture.lines.append(line)
                capture.remaining -= 1
                captures[captures.count - 1] = capture
                if pinned?.id == capture.id { pinned = capture }
                if pinCandidate?.id == capture.id { pinCandidate = capture }
            }
        }
        if lines.count > Self.capacity { lines.removeFirst(lines.count - Self.capacity) }
        revisionCounter &+= 1
    }

    /// Lock not held.
    private func mirror(_ kept: [(Module, String)]) {
        for (module, message) in kept { DeviceLog.write("[\(module.rawValue)] \(message)") }
    }

    private static func summaryText(_ summary: LogRateLimiter.Summary) -> String {
        "\(summary.text) (similar lines suppressed)"
    }

    /// `ChattyLogLines` keys are "MODULE|normalised message".
    private static func module(ofKey key: String) -> Module? {
        key.split(separator: "|", maxSplits: 1).first.flatMap { Module(rawValue: String($0)) }
    }
}
