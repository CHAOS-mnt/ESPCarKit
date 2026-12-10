// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// The Activity tab's model (UIKit-free, tested on Linux): the app's diagnostic log lines
// (`DiagnosticLog`: "HH:mm:ss.SSS [MODULE] message") parsed into entries with a time, a source tag and a severity,
// kept up to a row cap, and filtered for display. The view (`ActivityViewController`) only renders these entries.
//
// Severity is derived conservatively from wording the app already treats as a problem: the words that are never
// rate-limited (`ChattyLogLines.protectedWords` / `protectedPhrases` in WirelessCarPlay) and the session log's own
// `error:` / `timeout:` category prefixes (`WirelessBridgeCoordinator` writes "<category>: <message>"). Everything else
// is normal. A problem word used as a counter name ("rejected=0" in the Audio health line) does not count.
import Foundation

/// How a log line reads: normal, a warning, or an error.
public enum ActivitySeverity: Int, Comparable, Sendable {
    case normal, warning, error

    public static func < (lhs: ActivitySeverity, rhs: ActivitySeverity) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// One parsed log line.
public struct ActivityEntry: Hashable, Sendable, Identifiable {
    /// Unique and increasing within a timeline (the log's own line number); the list's item identifier.
    public let id: Int
    /// The time as logged ("12:34:56.789"); nil when the line has none.
    public let time: String?
    /// The source tag without brackets ("BRIDGE"); nil when the line has none.
    public let tag: String?
    /// The rest of the line (may contain newlines).
    public let message: String
    public let severity: ActivitySeverity
    /// The line as logged (Copy / Share).
    public let line: String

    public init(id: Int, time: String?, tag: String?, message: String, severity: ActivitySeverity, line: String) {
        self.id = id
        self.time = time
        self.tag = tag
        self.message = message
        self.severity = severity
        self.line = line
    }
}

/// Which entries the Activity tab shows.
public enum ActivityFilter: String, CaseIterable, Sendable {
    /// Every entry.
    case all
    /// Warnings and errors only.
    case issues
}

public enum ActivityLogParser {
    /// Longest tag accepted inside the leading brackets (the app's modules are at most 7 letters: "SESSION").
    static let maximumTagLength = 12

    /// Splits "HH:mm:ss[.SSS] [TAG] message". Each part is optional: a line without a time may still have a tag, a line
    /// with neither is all message. Only the first line of a multi-line entry is searched for the prefix.
    public static func parse(_ line: String, id: Int) -> ActivityEntry {
        var rest = Substring(line)
        var time: String?
        if let end = timeEnd(in: rest), end == rest.endIndex || rest[end] == " " {
            time = String(rest[..<end])
            rest = rest[end...].drop { $0 == " " }
        }
        var tag: String?
        if rest.first == "[", let close = rest.firstIndex(of: "]") {
            let candidate = rest[rest.index(after: rest.startIndex)..<close]
            let after = rest.index(after: close)
            if !candidate.isEmpty, candidate.count <= maximumTagLength,
               candidate.allSatisfy({ ($0.isASCII && $0.isUppercase) || ($0.isASCII && $0.isNumber) || $0 == "_" }),
               candidate.first?.isLetter == true,
               after == rest.endIndex || rest[after] == " " {
                tag = String(candidate)
                rest = rest[after...].drop { $0 == " " }
            }
        }
        let message = String(rest)
        return ActivityEntry(id: id, time: time, tag: tag, message: message, severity: severity(of: message), line: line)
    }

    /// The end of a leading "HH:mm:ss" with an optional ".S" to ".SSS" fraction; nil when the text does not start so.
    private static func timeEnd(in text: Substring) -> Substring.Index? {
        let chars = Array(text.prefix(12))
        func digit(_ i: Int) -> Bool { i < chars.count && chars[i].isASCII && chars[i].isNumber }
        guard digit(0), digit(1), chars.count > 2, chars[2] == ":", digit(3), digit(4), chars.count > 5, chars[5] == ":",
              digit(6), digit(7) else { return nil }
        var length = 8
        if chars.count > 8, chars[8] == ".", digit(9) {
            length = 10
            while length < 12, digit(length) { length += 1 }
        }
        return text.index(text.startIndex, offsetBy: length)
    }

    // MARK: Severity

    /// Whole words that mark an error.
    static let errorWords: Set<String> = ["error", "errors", "fail", "fails", "failed", "failure", "failures"]
    /// Whole words that mark a warning.
    static let warningWords: Set<String> = ["reject", "rejects", "rejected", "timeout", "timeouts", "warning", "warnings"]
    /// Phrases (case-insensitive) that mark a warning.
    static let warningPhrases = ["timed out", "not implemented", "could not", "cannot"]

    /// Error: the session log's `error:` category or an error word; warning: its `timeout:` category, a warning word or
    /// phrase; else normal. Words are matched whole and case-insensitively; a word directly followed by "=" is a counter
    /// name, not a problem.
    public static func severity(of message: String) -> ActivitySeverity {
        let lower = message.lowercased()
        if lower.hasPrefix("error:") { return .error }
        var warning = lower.hasPrefix("timeout:") || warningPhrases.contains { lower.contains($0) }
        var word = ""
        var index = lower.startIndex
        func finish(next: Character?) -> ActivitySeverity? {
            defer { word = "" }
            guard !word.isEmpty, next != "=" else { return nil }
            if errorWords.contains(word) { return .error }
            if warningWords.contains(word) { warning = true }
            return nil
        }
        while index < lower.endIndex {
            let character = lower[index]
            if character.isLetter {
                word.append(character)
            } else if let found = finish(next: character) {
                return found
            }
            index = lower.index(after: index)
        }
        if let found = finish(next: nil) { return found }
        return warning ? .warning : .normal
    }
}

/// The entries the Activity tab keeps: appended in log order, the oldest dropped beyond `capacity`.
public struct ActivityTimeline: Sendable {
    /// The previous Activity view kept its last 200 lines; the timeline keeps the same number of rows.
    public static let defaultCapacity = 200

    public let capacity: Int
    public private(set) var entries: [ActivityEntry] = []
    /// The source's number of the last line taken (0: none yet). Lines are numbered from 1 by the source.
    public private(set) var lastSequence = 0

    public init(capacity: Int = ActivityTimeline.defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    /// Takes `lines`, the source's lines numbered `sequence - lines.count + 1 … sequence` (the most recent of those
    /// appended after `lastSequence`; older ones may have left the source's buffer). Nothing happens for a `sequence`
    /// that is not after `lastSequence`. Returns how many entries were added and how many old ones were dropped.
    @discardableResult
    public mutating func append(_ lines: [String], endingAt sequence: Int) -> (added: Int, dropped: Int) {
        guard sequence > lastSequence else { return (0, 0) }
        // Never number a line at or before `lastSequence`, even if the source returned more lines than it numbered.
        let fresh = lines.suffix(sequence - lastSequence)
        let kept = fresh.suffix(capacity)
        let first = sequence - kept.count + 1
        entries += kept.enumerated().map { ActivityLogParser.parse($0.element, id: first + $0.offset) }
        lastSequence = sequence
        let dropped = max(0, entries.count - capacity)
        if dropped > 0 { entries.removeFirst(dropped) }
        return (kept.count, dropped)
    }

    /// Removes every entry; only lines after `sequence` (the source's latest line number) are taken from now on.
    public mutating func clear(through sequence: Int) {
        entries.removeAll()
        lastSequence = max(lastSequence, sequence)
    }

    /// The entries to show for a filter and a search text (case-insensitive, in the tag or the message; blank: all).
    public func visibleEntries(filter: ActivityFilter, query: String = "") -> [ActivityEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { entry in
            if filter == .issues, entry.severity == .normal { return false }
            guard !needle.isEmpty else { return true }
            return entry.message.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                || entry.tag?.range(of: needle, options: .caseInsensitive) != nil
        }
    }

    /// Every kept line as logged, oldest first (Copy All / Share).
    public var text: String { entries.map(\.line).joined(separator: "\n") }
}
