// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition: the displayed app version (AppVersion.swift).
import XCTest
@testable import DeviceModel

final class AppVersionTests: XCTestCase {
    private func display(_ info: [String: Any]?) -> String { AppVersion(info: info).display }

    func testAllThreeValues() {
        XCTAssertEqual(display(["CFBundleShortVersionString": "0.1.1", "CFBundleVersion": "57",
                                "ESPCarKitCommit": "abc1234"]), "0.1.1 (57, abc1234)")
    }

    func testMissingBuildNumber() {
        XCTAssertEqual(display(["CFBundleShortVersionString": "0.1.1", "ESPCarKitCommit": "abc1234"]),
                       "0.1.1 (abc1234)")
        // Blank counts as missing.
        XCTAssertEqual(display(["CFBundleShortVersionString": "0.1.1", "CFBundleVersion": " ",
                                "ESPCarKitCommit": "abc1234"]), "0.1.1 (abc1234)")
    }

    func testMissingCommit() {
        XCTAssertEqual(display(["CFBundleShortVersionString": "0.1.1", "CFBundleVersion": "57"]), "0.1.1 (57)")
        XCTAssertEqual(display(["CFBundleShortVersionString": "0.1.1", "CFBundleVersion": "57", "ESPCarKitCommit": ""]),
                       "0.1.1 (57)")
    }

    func testDirtyCommitIsShownAsStored() {
        XCTAssertEqual(display(["CFBundleShortVersionString": "0.1.1", "CFBundleVersion": "57",
                                "ESPCarKitCommit": "abc1234-dirty"]), "0.1.1 (57, abc1234-dirty)")
    }

    func testBuildOutsideAGitCheckout() {
        XCTAssertEqual(display(["CFBundleShortVersionString": "0.1.1", "CFBundleVersion": "0",
                                "ESPCarKitCommit": "unknown"]), "0.1.1 (0, unknown)")
    }

    func testOnlyTheVersionOrNothing() {
        XCTAssertEqual(display(["CFBundleShortVersionString": "0.1.1"]), "0.1.1")
        XCTAssertEqual(display(["CFBundleVersion": "57", "ESPCarKitCommit": "abc1234"]), "unknown (57, abc1234)")
        XCTAssertEqual(display([:]), "unknown")
        XCTAssertEqual(display(nil), "unknown")
    }

    func testNonStringValuesAndWhitespace() {
        XCTAssertEqual(display(["CFBundleShortVersionString": " 0.1.1\n", "CFBundleVersion": 57,
                                "ESPCarKitCommit": "abc1234"]), "0.1.1 (57, abc1234)")
    }

    func testKeys() {
        XCTAssertEqual(AppVersion.versionKey, "CFBundleShortVersionString")
        XCTAssertEqual(AppVersion.buildKey, "CFBundleVersion")
        XCTAssertEqual(AppVersion.commitKey, "ESPCarKitCommit")
    }
}
