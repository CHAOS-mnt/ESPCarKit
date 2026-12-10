// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit / PlayPort).
import Foundation

/// Per-key log rate limiting. Pure and deterministic: the caller passes the time (seconds, any monotonic origin).
///
/// `.summarize` rule (default): the first `burst` occurrences of a key pass; later ones are suppressed and counted,
/// and one summary ("<label> ×27 in last 30 s") is produced per `interval` while suppression goes on. A key that
/// stayed silent for a whole `interval` starts over with a fresh burst.
/// `.sample` rule: at most one occurrence per `interval` passes; the passed one reports how many were suppressed
/// since the previous one. No summary lines (except from `flush`).
///
/// Summaries are produced by `submit` (the key's own window, when it is over), `dueSummaries(now:)` (windows that
/// are over; call it regularly, e.g. at `nextDeadline`) and `flush(now:)` (everything pending, regardless of time).
public struct LogRateLimiter: Sendable {
    public struct Rule: Equatable, Sendable {
        public enum Mode: Equatable, Sendable {
            case summarize
            case sample
        }
        /// Occurrences passed before limiting starts (`.summarize` only).
        public var burst: Int
        /// Seconds per summary window / between sampled lines.
        public var interval: Double
        public var mode: Mode

        public init(burst: Int = 3, interval: Double = 30, mode: Mode = .summarize) {
            self.burst = max(0, burst)
            self.interval = max(0.001, interval)
            self.mode = mode
        }
    }

    public struct Summary: Equatable, Sendable, CustomStringConvertible {
        public var key: String
        public var label: String
        /// Suppressed occurrences in the window.
        public var count: Int
        /// Window length in whole seconds (rounded up, at least 1).
        public var seconds: Int
        public var text: String { "\(label) ×\(count) in last \(seconds) s" }
        public var description: String { text }
    }

    public struct Outcome: Equatable, Sendable {
        /// Write this occurrence.
        public var emit: Bool
        /// `.sample`: occurrences suppressed since the previous written one (0 for `.summarize`).
        public var suppressedBefore: Int
        /// Write these before the occurrence: this key's previous window, if it was over.
        public var summaries: [Summary]
    }

    private struct Entry: Sendable {
        var label: String
        var rule: Rule
        var burstUsed = 0
        var suppressed = 0
        /// Start of the open summary window (`.summarize`, at least one occurrence suppressed).
        var windowStart: Double?
        var lastSeen: Double
        var lastEmitted: Double?
        var order: Int

        var isQuiet: Bool { windowStart == nil && suppressed == 0 }
    }

    /// Bound on tracked keys; quiet keys are forgotten first, and a key that cannot be tracked is never limited.
    public let maximumKeys: Int
    private var entries: [String: Entry] = [:]
    private var nextOrder = 0

    public init(maximumKeys: Int = 256) {
        self.maximumKeys = max(1, maximumKeys)
    }

    public var trackedKeyCount: Int { entries.count }

    /// Earliest time at which `dueSummaries` has something to return (nil: nothing pending).
    public var nextDeadline: Double? {
        entries.values.compactMap { entry in
            guard entry.rule.mode == .summarize, let start = entry.windowStart else { return nil }
            return start + entry.rule.interval
        }.min()
    }

    /// Records one occurrence of `key`. `label` (used in summaries) is taken from the first occurrence.
    /// `force`: the caller writes this occurrence anyway (e.g. the first of its kind); it is tracked as written,
    /// never counted as suppressed.
    public mutating func submit(key: String, label: String, rule: Rule = Rule(), now: Double, force: Bool = false) -> Outcome {
        var summaries: [Summary] = []
        var entry: Entry
        if let existing = entries[key] {
            entry = existing
            entry.rule = rule
        } else {
            if entries.count >= maximumKeys, !evictQuietKey() {
                return Outcome(emit: true, suppressedBefore: 0, summaries: [])
            }
            entry = Entry(label: label, rule: rule, lastSeen: now, order: nextOrder)
            nextOrder += 1
        }
        defer { entries[key] = entry }

        switch rule.mode {
        case .sample:
            entry.lastSeen = now
            if !force, let last = entry.lastEmitted, now - last < rule.interval {
                entry.suppressed += 1
                return Outcome(emit: false, suppressedBefore: 0, summaries: [])
            }
            let suppressed = entry.suppressed
            entry.suppressed = 0
            entry.lastEmitted = now
            return Outcome(emit: true, suppressedBefore: suppressed, summaries: [])
        case .summarize:
            if let start = entry.windowStart, now >= start + rule.interval {
                summaries.append(Self.summary(key, entry, seconds: rule.interval))
                entry.windowStart = nil
                entry.suppressed = 0
            }
            if entry.windowStart == nil, entry.burstUsed > 0, now - entry.lastSeen >= rule.interval {
                entry.burstUsed = 0   // silent for a whole interval: start over
            }
            entry.lastSeen = now
            if force || entry.burstUsed < rule.burst {
                entry.burstUsed += 1
                entry.lastEmitted = now
                return Outcome(emit: true, suppressedBefore: 0, summaries: summaries)
            }
            if entry.windowStart == nil { entry.windowStart = now }
            entry.suppressed += 1
            return Outcome(emit: false, suppressedBefore: 0, summaries: summaries)
        }
    }

    /// Summaries of `.summarize` windows that are over at `now` (ordered by window start, then first use).
    public mutating func dueSummaries(now: Double) -> [Summary] {
        collect { entry in
            guard entry.rule.mode == .summarize, let start = entry.windowStart, now >= start + entry.rule.interval else {
                return nil
            }
            return entry.rule.interval
        }
    }

    /// Everything pending, regardless of time (export, end of a link). Burst state is kept.
    public mutating func flush(now: Double) -> [Summary] {
        collect { entry in
            switch entry.rule.mode {
            case .summarize:
                guard let start = entry.windowStart else { return nil }
                return min(max(now - start, 0), entry.rule.interval)
            case .sample:
                guard entry.suppressed > 0 else { return nil }
                return max(now - (entry.lastEmitted ?? now), 0)
            }
        }
    }

    /// Forgets all keys (pending counts are dropped; `flush` first to keep them).
    public mutating func reset() {
        entries.removeAll()
    }

    /// Collapses every run of decimal digits into "#", so lines that differ only in numbers share a key.
    public static func normalized(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var inDigits = false
        for character in text {
            if character.isASCII, character.isNumber {
                if !inDigits { result.append("#") }
                inDigits = true
            } else {
                result.append(character)
                inDigits = false
            }
        }
        return result
    }

    // MARK: - Private

    /// For each entry, `window` returns the summary's window length when it should be summarised now.
    private mutating func collect(_ window: (Entry) -> Double?) -> [Summary] {
        var due: [(start: Double, order: Int, summary: Summary)] = []
        for (key, entry) in entries {
            guard let seconds = window(entry), entry.suppressed > 0 else { continue }
            due.append((entry.windowStart ?? entry.lastEmitted ?? 0, entry.order, Self.summary(key, entry, seconds: seconds)))
            var updated = entry
            updated.windowStart = nil
            updated.suppressed = 0
            entries[key] = updated
        }
        return due.sorted { ($0.start, $0.order) < ($1.start, $1.order) }.map(\.summary)
    }

    private static func summary(_ key: String, _ entry: Entry, seconds: Double) -> Summary {
        Summary(key: key, label: entry.label, count: entry.suppressed, seconds: max(1, Int(seconds.rounded(.up))))
    }

    private mutating func evictQuietKey() -> Bool {
        guard let victim = entries.filter({ $0.value.isQuiet }).min(by: { $0.value.lastSeen < $1.value.lastSeen })?.key else {
            return false
        }
        entries.removeValue(forKey: victim)
        return true
    }
}

/// Which app log lines are known to be chatty, and how to limit them. Pure; used by the app's `DiagnosticLog`.
/// Lines that look like problems are never limited.
public enum ChattyLogLines {
    /// Lines containing one of these words (case-insensitive, whole words, so "POSIXErrorCode" in an NWError
    /// description does not count) are never rate-limited.
    public static let protectedWords: Set<String> = [
        "error", "errors", "fail", "fails", "failed", "failure", "failures",
        "reject", "rejects", "rejected", "timeout", "timeouts",
    ]
    /// …nor lines containing one of these phrases (case-insensitive).
    public static let protectedPhrases = ["timed out", "not implemented"]

    public struct Match: Equatable, Sendable {
        public var key: String
        public var label: String
        public var rule: LogRateLimiter.Rule
        /// `Audio health:` lines: their problem counters (the caller passes the line when one increased).
        public var audioHealth: AudioHealthCounters?
    }

    /// Problem counters of the receiver's periodic audio line (CarPlayAudio.swift):
    /// `Audio health: packets=…, queued=…ms, underruns=…, late=…, overflow=…, rejected=…`.
    public struct AudioHealthCounters: Equatable, Sendable {
        public var underruns: Int
        public var late: Int
        public var overflow: Int
        public var rejected: Int

        public init(underruns: Int, late: Int, overflow: Int, rejected: Int) {
            self.underruns = underruns; self.late = late; self.overflow = overflow; self.rejected = rejected
        }

        /// nil unless all four counters are present as integers.
        public init?(parsing message: String) {
            guard let body = ChattyLogLines.audioHealthBody(message) else { return nil }
            var values: [String: Int] = [:]
            for field in body.split(separator: ",") {
                let parts = field.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let name = parts[0].trimmingCharacters(in: .whitespaces)
                if let value = Int(parts[1].trimmingCharacters(in: .whitespaces)) { values[name] = value }
            }
            guard let underruns = values["underruns"], let late = values["late"], let overflow = values["overflow"],
                  let rejected = values["rejected"] else { return nil }
            self.init(underruns: underruns, late: late, overflow: overflow, rejected: rejected)
        }

        /// Any counter differs from `previous` in a way that must be seen: it grew, or it went down (counters
        /// restarted with a new audio stream, so later growth is measured from the new values).
        public func mustPass(after previous: AudioHealthCounters) -> Bool {
            self != previous
        }
    }

    static let audioHealthPrefix = "Audio health"

    /// The part of an audio health line after `Audio health:` / `Audio health (tag):`. The tag (letters only, e.g.
    /// `main` / `alt` / `aux`) names the stream, so several streams are sampled separately: the key is the line with
    /// its digits collapsed, and the tag has none. nil: not an audio health line.
    static func audioHealthBody(_ message: String) -> Substring? {
        guard message.hasPrefix(audioHealthPrefix) else { return nil }
        var rest = message.dropFirst(audioHealthPrefix.count)
        if rest.hasPrefix(" (") {
            guard let close = rest.firstIndex(of: ")") else { return nil }
            let tag = rest[rest.index(rest.startIndex, offsetBy: 2)..<close]
            guard !tag.isEmpty, tag.allSatisfy({ $0.isLetter }) else { return nil }
            rest = rest[rest.index(after: close)...]
        }
        guard rest.hasPrefix(":") else { return nil }
        return rest.dropFirst()
    }

    public static func isProtected(_ message: String) -> Bool {
        let lowered = message.lowercased()
        if protectedPhrases.contains(where: lowered.contains) { return true }
        return lowered.split(whereSeparator: { !$0.isLetter }).contains { protectedWords.contains(String($0)) }
    }

    /// nil: write the line as is. `module` is the log's module tag ("RTSP", "BRIDGE", …).
    public static func match(module: String, message: String,
                             summarize: LogRateLimiter.Rule = LogRateLimiter.Rule(),
                             healthInterval: Double = 30) -> Match? {
        // Checked before the protected words: the audio line always contains the field name "rejected".
        if audioHealthBody(message) != nil {
            // Periodic receiver statistics: keep one per interval (unparseable: write as is).
            guard let counters = AudioHealthCounters(parsing: message) else { return nil }
            let normalized = LogRateLimiter.normalized(message)
            return Match(key: "\(module)|\(normalized)", label: normalized,
                         rule: LogRateLimiter.Rule(burst: 1, interval: healthInterval, mode: .sample), audioHealth: counters)
        }
        guard !isProtected(message) else { return nil }
        let rule: LogRateLimiter.Rule
        if summarizedPrefixes.contains(where: message.hasPrefix) {
            rule = summarize
        } else if module == "BRIDGE", bridgeReconnectPrefixes.contains(where: message.hasPrefix)
                    || bridgeReconnectFragments.contains(where: message.contains) {
            rule = bridgeReconnectLoop
        } else {
            return nil
        }
        let normalized = LogRateLimiter.normalized(message)
        return Match(key: "\(module)|\(normalized)", label: normalized, rule: rule, audioHealth: nil)
    }

    /// Upstream receiver lines repeated during a running CarPlay session.
    static let summarizedPrefixes = ["POST /feedback", "CarPlay command: modesChanged", "CarPlay resource:"]
    /// ESP32Transport / BLE carrier reconnect loop lines (module BRIDGE). The bridge link is kept while
    /// the app is in the foreground, so with the ESP32 switched off or out of range this loop runs for hours: one search
    /// (≤ 15 s) and one back-off wait (≤ 5 s) per round, each round writing "looking for", "… not found over BLE",
    /// "connection closed" and "reconnecting in" — and, with other bridges or BLE devices in range, "skipping …" per
    /// device seen and "no usable bridge found over BLE". (A line with a protected word, e.g. "… rejected earlier", is
    /// still never limited.)
    static let bridgeReconnectPrefixes = ["reconnecting in ", "BLE: looking for ", "BLE: connection closed", "BLE: skipping "]
    static let bridgeReconnectFragments = [" not found over BLE", " usable bridge found over BLE"]
    /// The loop repeats every ~20 s, so a 30 s window would still write a summary per key every 30 s: the first 3 lines
    /// of each kind pass, then one summary per kind every 5 minutes while it goes on (≈ 50 lines an hour in all).
    public static let bridgeReconnectLoop = LogRateLimiter.Rule(burst: 3, interval: 300)
}

/// `ChattyLogLines` + `LogRateLimiter` for the app's log, including the state the audio rule needs (the
/// counters of the last `Audio health:` line passed per key). Pure; the caller passes the time.
public struct ChattyLogFilter: Sendable {
    public private(set) var limiter = LogRateLimiter()
    private var lastPassedAudioHealth: [String: ChattyLogLines.AudioHealthCounters] = [:]

    public init() {}

    /// nil: not a chatty line, write it as is. Otherwise the limiter's outcome for it.
    public mutating func submit(module: String, message: String, now: Double) -> LogRateLimiter.Outcome? {
        guard let match = ChattyLogLines.match(module: module, message: message) else { return nil }
        var force = false
        if let counters = match.audioHealth, let previous = lastPassedAudioHealth[match.key] {
            force = counters.mustPass(after: previous)
        }
        let outcome = limiter.submit(key: match.key, label: match.label, rule: match.rule, now: now, force: force)
        if outcome.emit, let counters = match.audioHealth { lastPassedAudioHealth[match.key] = counters }
        return outcome
    }

    public mutating func dueSummaries(now: Double) -> [LogRateLimiter.Summary] { limiter.dueSummaries(now: now) }

    public mutating func flush(now: Double) -> [LogRateLimiter.Summary] { limiter.flush(now: now) }

    public mutating func reset() {
        limiter.reset()
        lastPassedAudioHealth.removeAll()
    }
}
