// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition.
//
// The interface language (docs/IOS_ARCHITECTURE.md §9c). The app ships no string tables for its own text: every
// user-visible string is written in place as `L("English", "中文")` and evaluated when it is shown, so switching the
// language at run time only means setting `AppLocalization.language` and redrawing. Logs, protocol fields and
// identifiers stay English and never go through `L()`.
import Foundation

/// The languages the interface is available in.
public enum AppLanguage: String, CaseIterable, Sendable {
    case english = "en"
    case simplifiedChinese = "zh-Hans"

    /// The language's own name ("English" / "简体中文"), shown in menus the same in every interface language.
    public var nativeName: String {
        switch self {
        case .english: return "English"
        case .simplifiedChinese: return "简体中文"
        }
    }

    /// For user-visible date formatting. When the system locale already speaks this language it is returned as it is, so
    /// the user's region format and 12/24-hour preference survive; otherwise only the language is replaced.
    /// Log formatters keep `en_US_POSIX`.
    public var displayLocale: Locale { displayLocale(basedOn: .current) }

    func displayLocale(basedOn current: Locale) -> Locale {
        let code = self == .english ? "en" : "zh"
        if current.language.languageCode?.identifier == code { return current }
        // Only the language is replaced; the region (and so the date format) comes from the current locale.
        // (Locale.Components(locale:) lost the region on Linux, so the identifier is built by hand.)
        guard let region = current.region?.identifier else { return Locale(identifier: rawValue) }
        return Locale(identifier: "\(rawValue)_\(region)")
    }

    /// Picks the interface language from a language preference list (for example `["zh-Hans-CN", "en-US"]`): the first
    /// entry starting with "zh" or "en" (case-insensitive, "-" or "_" separated) decides. Every Chinese entry
    /// (including zh-Hant / zh-TW / zh_CN) maps to Simplified Chinese; no match falls back to English.
    public static func resolve(preferredLanguages: [String]) -> AppLanguage {
        for entry in preferredLanguages {
            let code = entry.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
            if code == "zh" { return .simplifiedChinese }
            if code == "en" { return .english }
        }
        return .english
    }
}

public enum AppLocalization {
    private final class Storage: @unchecked Sendable {
        private let lock = NSLock()
        private var value: AppLanguage = .english
        var language: AppLanguage {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
    }

    private static let storage = Storage()

    /// The current interface language. Thread-safe; `.english` until the app sets it at launch.
    public static var language: AppLanguage {
        get { storage.language }
        set { storage.language = newValue }
    }
}

/// Returns `english` or `chinese` for the current interface language. Every user-visible string goes through this.
public func L(_ english: String, _ chinese: String) -> String {
    AppLocalization.language == .simplifiedChinese ? chinese : english
}

/// A user-visible sentence in both languages, for text that is kept as state (a stored error, the reason a pairing
/// failed, a refusal returned to the caller) and is also written to the log. Store this instead of a `String`: the log
/// takes `english` (also what `description` and string interpolation give, so a log line can never turn Chinese), the
/// screen takes `current`, which follows a language change even for text stored before it (docs/IOS_ARCHITECTURE.md
/// §9c.2 rule 10).
public struct LocalizedText: Equatable, Hashable, Sendable, CustomStringConvertible {
    /// For the log, exports and every comparison or prefix check the code makes.
    public var english: String
    public var chinese: String

    public init(_ english: String, _ chinese: String) {
        self.english = english
        self.chinese = chinese
    }

    /// The same text in both languages: technical detail (protocol names, codes, addresses, system error text) that is
    /// shown as it is.
    public init(verbatim text: String) {
        self.init(text, text)
    }

    /// For the screen: the text in the current interface language.
    public var current: String { L(english, chinese) }

    /// `english`, so that `"\(text)"` in a log line stays English.
    public var description: String { english }

    /// Each language joined with its own counterpart (for composing a stored sentence from parts).
    public static func + (lhs: LocalizedText, rhs: LocalizedText) -> LocalizedText {
        LocalizedText(lhs.english + rhs.english, lhs.chinese + rhs.chinese)
    }
}
