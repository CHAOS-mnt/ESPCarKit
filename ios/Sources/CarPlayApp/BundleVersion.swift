// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// This build's version from the app's Info.plist (`DeviceModel.AppVersion`; keys and where the values come from:
// docs/IOS_DEVELOPMENT.md "版本号"). Shown in Setup › About, in the first line of the exported diagnostic log and in
// the launch line of the log.
import Foundation
import DeviceModel

enum BundleVersion {
    /// "0.1.1 (57, abc1234)".
    static let display = AppVersion(info: Bundle.main.infoDictionary).display
}
