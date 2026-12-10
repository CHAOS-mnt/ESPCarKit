// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// The one place that decides between Liquid Glass (iOS / iPadOS 26) and the earlier look. The deployment target is
// iOS 16.4, so every iOS 26 symbol is used only behind `#available(iOS 26.0, *)` here; the rest of the UI asks this
// file for button configurations, floating chrome and corner shapes.
//
// HIG: glass is for controls and navigation that float above content — here the full-screen menu button and the
// statistics panel over the CarPlay picture (bars and the tab bar get it from the system). Content (the device cards,
// the Add iPhone sheet, lists) keeps solid system backgrounds, and its buttons are filled / tinted (`primaryButton` /
// `secondaryButton`), never glass. Corners of floating chrome are concentric with their container
// (`UICornerRadius.containerConcentric`).
//
// Every iOS 26 symbol used here was checked against the SDK the build uses (iPhoneOS 27.1 SDK in the xtool Darwin
// SDK bundle, UIKit.framework): `UIButton.Configuration.glass()` (UIKit.swiftinterface, `@available(iOS 26.0, …)`),
// `UIGlassEffect(style:)` + `isInteractive` (Headers/UIGlassEffect.h, API_AVAILABLE(ios(26.0))),
// `UIView.cornerConfiguration`, `UICornerConfiguration.corners(radius:)` / `.capsule(maximumRadius:)`,
// `UICornerRadius.fixed(_:)` / `.containerConcentric(minimum:)` (UIKit.swiftinterface, iOS 26.0).
import UIKit

enum Glass {
    /// Liquid Glass is available (iOS / iPadOS 26 or later).
    static var isAvailable: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    // MARK: Buttons

    /// The main action inside a content card or sheet (Connect, Pair, Add iPhone, Search…): a filled capsule on every
    /// system version (content is not glass, per the HIG). `tint` overrides the accent colour.
    static func primaryButton(title: String, image: String? = nil, tint: UIColor? = nil) -> UIButton.Configuration {
        var configuration = UIButton.Configuration.filled()
        configuration.cornerStyle = .capsule
        if let tint { configuration.baseBackgroundColor = tint }
        return decorate(configuration, title: title, image: image)
    }

    /// A secondary action inside content (Cancel, Enter Address…, Pair Again…): a tinted capsule on every system version.
    /// `tint` colours the text and the tint (e.g. red for Cancel / Disconnect).
    static func secondaryButton(title: String, image: String? = nil, tint: UIColor? = nil) -> UIButton.Configuration {
        var configuration = UIButton.Configuration.tinted()
        configuration.cornerStyle = .capsule
        if let tint {
            configuration.baseBackgroundColor = tint
            configuration.baseForegroundColor = tint
        }
        return decorate(configuration, title: title, image: image)
    }

    /// An icon-only floating control (the full-screen menu button).
    static func iconButton(image: String) -> UIButton.Configuration {
        var configuration: UIButton.Configuration
        if #available(iOS 26.0, *) {
            configuration = .glass()
        } else {
            configuration = .filled()
            configuration.baseBackgroundColor = UIColor.black.withAlphaComponent(0.45)
            configuration.background.visualEffect = UIBlurEffect(style: .systemThinMaterialDark)
            configuration.baseForegroundColor = .white
        }
        configuration.cornerStyle = .capsule
        configuration.image = UIImage(systemName: image)
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body, scale: .large)
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)
        return configuration
    }

    private static func decorate(_ base: UIButton.Configuration, title: String, image: String?) -> UIButton.Configuration {
        var configuration = base
        configuration.title = title
        configuration.buttonSize = .large
        if let image {
            configuration.image = UIImage(systemName: image)
            configuration.imagePadding = 6
            configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body)
        }
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.preferredFont(forTextStyle: .headline)
            return outgoing
        }
        return configuration
    }

    // MARK: Floating panels

    /// A floating panel over content (the statistics overlay): Liquid Glass on iOS 26 (not interactive: it is read-only),
    /// a thin material blur before. Put the panel's subviews into `contentView`.
    static func panel(cornerRadius: CGFloat) -> UIVisualEffectView {
        let view: UIVisualEffectView
        if #available(iOS 26.0, *) {
            view = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
        } else {
            view = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterialDark))
        }
        applyConcentricCorners(to: view, minimum: cornerRadius)
        return view
    }

    // MARK: Corners

    /// Corners concentric with the container (window / parent with its own corner configuration), at least `minimum`.
    /// Before iOS 26: a fixed continuous radius of `minimum`.
    static func applyConcentricCorners(to view: UIView, minimum: CGFloat) {
        if #available(iOS 26.0, *) {
            view.cornerConfiguration = .corners(radius: .containerConcentric(minimum: minimum))
            view.clipsToBounds = true
        } else {
            view.layer.cornerRadius = minimum
            view.layer.cornerCurve = .continuous
            view.clipsToBounds = true
        }
    }

    /// A fixed continuous corner radius (cards). Uses the corner configuration on iOS 26 so that nested views can be
    /// concentric with it.
    static func applyCorners(to view: UIView, radius: CGFloat) {
        if #available(iOS 26.0, *) {
            view.cornerConfiguration = .corners(radius: .fixed(Double(radius)))
        } else {
            view.layer.cornerRadius = radius
            view.layer.cornerCurve = .continuous
        }
    }
}
