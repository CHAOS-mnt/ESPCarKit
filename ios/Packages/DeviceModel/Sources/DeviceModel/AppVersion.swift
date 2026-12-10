// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition.
//
// The app's version as shown in Setup › About, in the export header and in the launch line of the diagnostic log
// (docs/IOS_DEVELOPMENT.md "版本号"). Three Info.plist values: `CFBundleShortVersionString` (the release version,
// edited by hand in ios/Info.plist), `CFBundleVersion` (the build number: the number of commits of the repository the
// build was made from, written by scripts/build-ios.sh) and `ESPCarKitCommit` (the short commit, "-dirty" when tracked
// files had uncommitted changes, "unknown" outside a git checkout). Pure so it is tested on Linux; the app passes
// `Bundle.main.infoDictionary`.
import Foundation

public struct AppVersion: Equatable, Sendable {
    public static let versionKey = "CFBundleShortVersionString"
    public static let buildKey = "CFBundleVersion"
    public static let commitKey = "ESPCarKitCommit"

    /// Nil when missing or blank.
    public var version: String?
    public var build: String?
    public var commit: String?

    public init(version: String?, build: String?, commit: String?) {
        self.version = Self.cleaned(version)
        self.build = Self.cleaned(build)
        self.commit = Self.cleaned(commit)
    }

    /// From an Info.plist dictionary (nil: no dictionary). Non-string values (a number typed into the plist) are
    /// shown as written.
    public init(info: [String: Any]?) {
        func value(_ key: String) -> String? { info?[key].map { $0 as? String ?? "\($0)" } }
        self.init(version: value(Self.versionKey), build: value(Self.buildKey), commit: value(Self.commitKey))
    }

    /// "0.1.1 (57, abc1234)". A missing build or commit is left out of the parentheses ("0.1.1 (abc1234)",
    /// "0.1.1 (57)", "0.1.1" when both are missing); a missing version reads "unknown". Values are shown as stored, so
    /// a build made outside a git checkout reads "0.1.1 (0, unknown)".
    public var display: String {
        let details = [build, commit].compactMap { $0 }
        let head = version ?? "unknown"
        return details.isEmpty ? head : "\(head) (\(details.joined(separator: ", ")))"
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
