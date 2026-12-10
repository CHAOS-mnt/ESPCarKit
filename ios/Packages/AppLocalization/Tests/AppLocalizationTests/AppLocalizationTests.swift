// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition: the interface language (AppLocalization.swift, docs/IOS_ARCHITECTURE.md §9c).
import XCTest
@testable import AppLocalization

final class AppLocalizationTests: XCTestCase {
    override func tearDown() {
        AppLocalization.language = .english
        super.tearDown()
    }

    func testResolveEmptyListIsEnglish() {
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: []), .english)
    }

    func testResolveEnglishRegions() {
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["en-GB"]), .english)
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["en"]), .english)
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["en_US", "zh-Hans"]), .english)
    }

    func testResolveEveryChineseVariantIsSimplifiedChinese() {
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["zh-Hans-CN", "en-US"]), .simplifiedChinese)
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["zh-Hant-TW"]), .simplifiedChinese)
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["zh_CN"]), .simplifiedChinese)
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["zh-TW"]), .simplifiedChinese)
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["zh"]), .simplifiedChinese)
    }

    func testResolveSkipsUnsupportedLanguages() {
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["fr", "zh-Hans"]), .simplifiedChinese)
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["de-DE", "en-US", "zh-Hans"]), .english)
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["fr"]), .english)
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["fr", "ja-JP"]), .english)
    }

    func testResolveIgnoresCase() {
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["ZH-HANS"]), .simplifiedChinese)
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["Zh_cn"]), .simplifiedChinese)
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["EN-us", "zh"]), .english)
    }

    func testResolveNeedsALanguageCodeNotAPrefixOfAnotherCode() {
        // The whole language code before "-" / "_" is compared: "zha" (Zhuang) is not Chinese.
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["zha", "zh-Hans"]), .simplifiedChinese)
        XCTAssertEqual(AppLanguage.resolve(preferredLanguages: ["zha-CN"]), .english)
    }

    func testNativeNamesAndLocales() {
        XCTAssertEqual(AppLanguage.english.nativeName, "English")
        XCTAssertEqual(AppLanguage.simplifiedChinese.nativeName, "简体中文")
        XCTAssertEqual(AppLanguage.allCases, [.english, .simplifiedChinese])
    }

    func testDisplayLocaleKeepsTheSystemLocaleWhenTheLanguageMatches() {
        let zhTW = Locale(identifier: "zh_TW")
        XCTAssertEqual(AppLanguage.simplifiedChinese.displayLocale(basedOn: zhTW), zhTW)
        let enGB = Locale(identifier: "en_GB")
        XCTAssertEqual(AppLanguage.english.displayLocale(basedOn: enGB), enGB)
    }

    func testDisplayLocaleReplacesOnlyTheLanguageOtherwise() {
        let enGB = Locale(identifier: "en_GB")
        let zh = AppLanguage.simplifiedChinese.displayLocale(basedOn: enGB)
        XCTAssertEqual(zh.language.languageCode?.identifier, "zh")
        XCTAssertEqual(zh.region?.identifier, "GB")
        XCTAssertEqual(AppLanguage.english.displayLocale(basedOn: Locale(identifier: "zh_CN")).language.languageCode?.identifier, "en")
        // The public property follows Locale.current.
        XCTAssertEqual(AppLanguage.english.displayLocale.language.languageCode?.identifier, "en")
        XCTAssertEqual(AppLanguage.simplifiedChinese.displayLocale.language.languageCode?.identifier, "zh")
    }

    func testDefaultLanguageIsEnglish() {
        XCTAssertEqual(AppLocalization.language, .english)
        XCTAssertEqual(L("Cancel", "取消"), "Cancel")
    }

    func testLFollowsTheLanguage() {
        AppLocalization.language = .simplifiedChinese
        defer { AppLocalization.language = .english }
        XCTAssertEqual(AppLocalization.language, .simplifiedChinese)
        XCTAssertEqual(L("Cancel", "取消"), "取消")
        AppLocalization.language = .english
        XCTAssertEqual(L("Cancel", "取消"), "Cancel")
    }

    func testLanguageCanBeSetFromAnotherThread() {
        let done = expectation(description: "set on a background queue")
        DispatchQueue.global().async {
            AppLocalization.language = .simplifiedChinese
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(AppLocalization.language, .simplifiedChinese)
        AppLocalization.language = .english
    }

    func testLocalizedTextFollowsTheLanguageAndLogsEnglish() {
        let text = LocalizedText("Pairing failed.", "配对失败。")
        XCTAssertEqual(text.current, "Pairing failed.")
        AppLocalization.language = .simplifiedChinese
        defer { AppLocalization.language = .english }
        XCTAssertEqual(text.current, "配对失败。")
        // The log side never changes with the language.
        XCTAssertEqual(text.english, "Pairing failed.")
        XCTAssertEqual(text.description, "Pairing failed.")
        XCTAssertEqual("log: \(text)", "log: Pairing failed.")
    }

    func testLocalizedTextVerbatimAndConcatenation() {
        let raw = LocalizedText(verbatim: "L2CAP channel closed")
        XCTAssertEqual(raw.english, "L2CAP channel closed")
        XCTAssertEqual(raw.chinese, "L2CAP channel closed")
        let joined = LocalizedText("Stopped: ", "已停止：") + raw
        XCTAssertEqual(joined, LocalizedText("Stopped: L2CAP channel closed", "已停止：L2CAP channel closed"))
        AppLocalization.language = .simplifiedChinese
        defer { AppLocalization.language = .english }
        XCTAssertEqual(joined.current, "已停止：L2CAP channel closed")
    }
}
