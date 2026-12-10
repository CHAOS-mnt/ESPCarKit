// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// The interface language choice (docs/IOS_ARCHITECTURE.md §9c). The only source of truth is the `AppleLanguages` key in
// the app's own defaults domain — the same value iPadOS writes from Settings › Apps › ESPCarKit › Language (offered
// because the bundle has en.lproj and zh-Hans.lproj; the system restarts the app after changing it) — so the Setup tab
// and the Settings app never disagree. No key: follow the system (`Locale.preferredLanguages`).
//
// `applyAtLaunch()` runs first in `application(_:didFinishLaunchingWithOptions:)`, before any interface or text exists.
// `choose(_:)` (the Setup tab) writes the key, switches `AppLocalization.language` at once and posts
// `.appLanguageDidChange`; `ReceiverViewController` redraws the live pages (`LanguageRefreshing`). The app's own texts
// switch immediately; texts that come from iPadOS (share sheet, system menu items, the search field's Cancel,
// permission alerts) follow `AppleLanguages` only from the next launch.
import Foundation
import AppLocalization

extension Notification.Name {
    /// Posted on the main thread after `AppLocalization.language` or the choice changed (`AppLanguageSettings.choose`).
    static let appLanguageDidChange = Notification.Name("io.github.chaos-mnt.espcarkit.appLanguageDidChange")
}

/// A live page that shows every text again after the interface language changed.
protocol LanguageRefreshing: AnyObject {
    func applyLanguage()
}

enum AppLanguageSettings {
    private static let key = "AppleLanguages"

    /// Main thread only. The choice is read from `persistentDomain(forName:)` once, at launch, and kept here: the app does
    /// not rely on that domain showing a value written with `set(_:forKey:)` at once, and the choice is asked for
    /// repeatedly. `choose(_:)` updates the cache itself after writing.
    nonisolated(unsafe) private static var cachedChoice: AppLanguage?
    nonisolated(unsafe) private static var choiceLoaded = false

    private static func loadChoice() -> AppLanguage? {
        guard let languages = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?[key]
                as? [String], let first = languages.first else { return nil }
        return AppLanguage.resolve(preferredLanguages: [first])
    }

    /// The language chosen in Setup (or in the Settings app); nil: follow the system. From the cache (main thread).
    static var choice: AppLanguage? {
        if !choiceLoaded { cachedChoice = loadChoice(); choiceLoaded = true }
        return cachedChoice
    }

    /// Sets `AppLocalization.language` from the choice, or from the system's languages. Call before any text is made.
    static func applyAtLaunch() {
        cachedChoice = loadChoice()
        choiceLoaded = true
        let language = choice ?? AppLanguage.resolve(preferredLanguages: Locale.preferredLanguages)
        AppLocalization.language = language
        DiagnosticLog.shared.append(.app, "Language: \(language.rawValue) (\(choice == nil ? "system" : "chosen") at launch)")
    }

    /// Stores `newChoice` (nil: follow the system) and switches the interface language at once. Nothing happens when
    /// neither the choice nor the resulting language changes.
    static func choose(_ newChoice: AppLanguage?) {
        let oldChoice = choice
        let oldLanguage = AppLocalization.language
        let language: AppLanguage
        if let newChoice {
            if oldChoice != newChoice { UserDefaults.standard.set([newChoice.rawValue], forKey: key) }
            language = newChoice
        } else {
            if oldChoice != nil { UserDefaults.standard.removeObject(forKey: key) }
            // Without the app's own key this reads the global domain: the system's language list.
            language = AppLanguage.resolve(
                preferredLanguages: UserDefaults.standard.stringArray(forKey: key) ?? Locale.preferredLanguages)
        }
        cachedChoice = newChoice
        choiceLoaded = true
        guard newChoice != oldChoice || language != oldLanguage else { return }
        AppLocalization.language = language
        DiagnosticLog.shared.append(.app, "Language: \(language.rawValue) ("
                                    + (newChoice == nil ? "following the system" : "chosen") + " in Setup)")
        let post = { NotificationCenter.default.post(name: .appLanguageDidChange, object: nil) }
        if Thread.isMainThread { post() } else { DispatchQueue.main.async(execute: post) }
    }
}
