// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition.
//
// Helpers for the full-screen statistics panel: reading the receiver's existing "Audio health" log line (so the
// media path needs no new hook), a frame-rate meter over counter samples, and number formatting.
import Foundation

/// One "Audio health" line of `CarPlayAudio` (logged every 5 s per playing stream):
/// `Audio health (main): packets=1200, queued=180ms, underruns=0, late=0, overflow=0, rejected=0`.
public struct AudioHealth: Equatable, Sendable {
    /// "main" / "alt" / "aux", or nil for an untagged stream.
    public var stream: String?
    public var packets: Int
    public var queuedMilliseconds: Int
    public var underruns: Int
    public var late: Int
    public var overflow: Int
    public var rejected: Int

    public init(stream: String?, packets: Int, queuedMilliseconds: Int, underruns: Int, late: Int, overflow: Int,
                rejected: Int) {
        self.stream = stream
        self.packets = packets
        self.queuedMilliseconds = queuedMilliseconds
        self.underruns = underruns
        self.late = late
        self.overflow = overflow
        self.rejected = rejected
    }

    /// nil for any other line (or a malformed one).
    public static func parse(_ line: String) -> AudioHealth? {
        guard line.hasPrefix("Audio health"), let colon = line.firstIndex(of: ":") else { return nil }
        var stream: String?
        let head = line[..<colon]
        if let open = head.firstIndex(of: "("), let close = head.lastIndex(of: ")"), open < close {
            stream = String(head[head.index(after: open)..<close])
        }
        var values: [String: Int] = [:]
        for part in line[line.index(after: colon)...].split(separator: ",") {
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let key = pair[0].trimmingCharacters(in: .whitespaces)
            let digits = pair[1].trimmingCharacters(in: .whitespaces).prefix { $0.isNumber || $0 == "-" }
            if let value = Int(digits) { values[key] = value }
        }
        guard let packets = values["packets"], let queued = values["queued"], let underruns = values["underruns"] else {
            return nil
        }
        return AudioHealth(stream: stream, packets: packets, queuedMilliseconds: queued, underruns: underruns,
                           late: values["late"] ?? 0, overflow: values["overflow"] ?? 0, rejected: values["rejected"] ?? 0)
    }
}

/// Frames per second from a monotonically increasing frame counter, sampled about once a second.
public struct FrameRateMeter: Sendable {
    private var samples: [(time: Double, count: Int)] = []
    /// The rate is taken over (at most) this window.
    public var window: Double

    public init(window: Double = 3) { self.window = window }

    /// Adds a sample; returns the rate over the window (nil until two samples span some time). A counter that went
    /// backwards (a new session) restarts the meter, and so does a gap to the previous sample longer than `window`.
    public mutating func add(count: Int, at time: Double) -> Double? {
        // A counter that went backwards restarts the meter; so does a gap longer than the window (e.g. the panel was
        // hidden): the old samples would otherwise average over the time nobody sampled.
        if let last = samples.last, count < last.count || time < last.time || time - last.time > window { samples.removeAll() }
        samples.append((time, count))
        while let first = samples.first, samples.count > 2, time - first.time > window { samples.removeFirst() }
        guard let first = samples.first, let last = samples.last, last.time - first.time > 0.2 else { return nil }
        return Double(last.count - first.count) / (last.time - first.time)
    }

    public mutating func reset() { samples.removeAll() }
}

public enum StatisticsFormat {
    /// "0:42", "12:03", "1:02:03".
    public static func duration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// "8.5 Mbit/s" from 1 000 000 bit/s up (one decimal), else "640 kbit/s" (rounded down; decimal units).
    public static func bitRate(_ bitsPerSecond: Double) -> String {
        guard bitsPerSecond.isFinite else { return "—" }
        if bitsPerSecond >= 1_000_000 { return String(format: "%.1f Mbit/s", (bitsPerSecond / 100_000).rounded() / 10) }
        return "\(max(0, Int((bitsPerSecond / 1000).rounded(.down)))) kbit/s"
    }

    /// A whole-number rate step for an axis label: "10 Mbit/s", "100 Mbit/s", "1 Mbit/s" (no decimal).
    public static func wholeMegabits(_ bitsPerSecond: Double) -> String {
        guard bitsPerSecond.isFinite else { return "—" }
        return "\(Int((bitsPerSecond / 1_000_000).rounded())) Mbit/s"
    }

    /// "1.9 s".
    public static func seconds(_ value: Double) -> String { String(format: "%.1f s", value) }
}
