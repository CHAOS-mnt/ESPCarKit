// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// Building blocks of the app's inset-grouped `UICollectionView` lists:
// - `BridgeListRow`: the value of a content-configured row; the screens diff it to reconfigure only changed rows (the
//   ESP32 screen and its Diagnostics, the Setup tab).
// - `HostingListCell`: hosts one persistent control view (text field row, switch row, pop-up row) that the view
//   controller owns. The control is never recreated, so typed text, the first responder, switch animations and button
//   state survive every list update. Used by the Setup tab (`SetupViewController`); the ESP32 screen has no hosted
//   controls.
// - `FieldRowView`, `SwitchRowView`, `PopUpRowView`: those persistent rows (Dynamic Type aware; the Setup tab, and
//   `FieldRowView` also on Add iPhone).
// - `BridgeLogExport`: the log export of the ESP32 screen's Diagnostics and of the log screen.
import AppLocalization
import UIKit

enum BridgeFonts {
    /// A Dynamic Type font for `style` with monospaced digits (scales with the user's text size).
    static func monospacedDigits(_ style: UIFont.TextStyle) -> UIFont {
        let size = UIFont.preferredFont(forTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)).pointSize
        return UIFontMetrics(forTextStyle: style).scaledFont(for: .monospacedDigitSystemFont(ofSize: size, weight: .regular))
    }

    /// A Dynamic Type monospaced font for `style` (log text).
    static func monospaced(_ style: UIFont.TextStyle) -> UIFont {
        let size = UIFont.preferredFont(forTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)).pointSize
        return UIFontMetrics(forTextStyle: style).scaledFont(for: .monospacedSystemFont(ofSize: size, weight: .regular))
    }
}

/// Content of one content-configured list row. Equal values render identically, so a row is reconfigured only
/// when its value changes.
struct BridgeListRow: Hashable {
    enum Style: Hashable {
        /// Title leading, value trailing (stacked when long).
        case value
        /// Title with a secondary line below.
        case subtitle
        /// The status card: large tinted symbol, headline and detail.
        case summary
        /// A tappable action in the tint colour.
        case action
        /// A tappable destructive action (red).
        case destructive
        /// Pushes a detail screen (disclosure indicator).
        case navigation
        /// Small explanatory or feedback text inside a section.
        case note
    }

    var style: Style
    var text: String
    var secondaryText: String?
    var symbol: String?
    var tone: BridgeTone?
    var isEnabled = true
    /// Trailing text accessory (e.g. RSSI).
    var trailingText: String?
    var showsActivity = false
    /// Monospaced digits for the secondary text / trailing text.
    var numeric = false

    var isSelectable: Bool {
        switch style {
        case .action, .destructive, .navigation: return isEnabled
        case .value, .subtitle, .summary, .note: return false
        }
    }

    func apply(to cell: UICollectionViewListCell, activityIndicator: UIActivityIndicatorView?) {
        var content: UIListContentConfiguration
        var accessories: [UICellAccessory] = []
        var traits: UIAccessibilityTraits = []
        switch style {
        case .value:
            content = .valueCell()
            content.secondaryTextProperties.numberOfLines = 0
        case .subtitle:
            content = .subtitleCell()
            content.secondaryTextProperties.numberOfLines = 0
            content.secondaryTextProperties.color = .secondaryLabel
        case .summary:
            content = .subtitleCell()
            content.textProperties.font = .preferredFont(forTextStyle: .headline)
            content.secondaryTextProperties.font = .preferredFont(forTextStyle: .subheadline)
            content.secondaryTextProperties.color = tone == .failure ? .systemRed : .secondaryLabel
            content.secondaryTextProperties.numberOfLines = 0
            content.textToSecondaryTextVerticalPadding = 4
            content.imageToTextPadding = 14
            content.imageProperties.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .largeTitle)
            content.directionalLayoutMargins.top = 14
            content.directionalLayoutMargins.bottom = 14
        case .action, .destructive:
            content = .cell()
            let color: UIColor = !isEnabled ? .tertiaryLabel : style == .destructive ? .systemRed : .tintColor
            content.textProperties.color = color
            content.imageProperties.tintColor = color
            // A short line below, e.g. why the action is unavailable.
            content.secondaryTextProperties.font = .preferredFont(forTextStyle: .footnote)
            content.secondaryTextProperties.color = .secondaryLabel
            content.secondaryTextProperties.numberOfLines = 0
            traits.insert(.button)
            if !isEnabled { traits.insert(.notEnabled) }
        case .navigation:
            content = .valueCell()
            accessories.append(.disclosureIndicator())
            traits.insert(.button)
        case .note:
            content = .cell()
            content.textProperties.font = .preferredFont(forTextStyle: .footnote)
            content.textProperties.color = tone == .failure ? .systemRed : tone == .ready ? .label : .secondaryLabel
            content.imageProperties.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
            traits.insert(.staticText)
        }
        content.text = text
        content.secondaryText = secondaryText
        content.textProperties.adjustsFontForContentSizeCategory = true
        content.secondaryTextProperties.adjustsFontForContentSizeCategory = true
        if numeric {
            content.secondaryTextProperties.font = BridgeFonts.monospacedDigits(style == .subtitle ? .subheadline : .body)
        }
        if let symbol {
            content.image = UIImage(systemName: symbol)
            if let tone, style != .action, style != .destructive { content.imageProperties.tintColor = tone.color }
        }
        if let trailingText {
            accessories.append(.label(text: trailingText, options: .init(
                tintColor: .secondaryLabel, font: numeric ? BridgeFonts.monospacedDigits(.body) : .preferredFont(forTextStyle: .body),
                adjustsFontForContentSizeCategory: true)))
        }
        if showsActivity, let activityIndicator {
            activityIndicator.startAnimating()
            accessories.append(.customView(configuration: .init(customView: activityIndicator, placement: .trailing())))
        }
        cell.contentConfiguration = content
        cell.accessories = accessories
        cell.accessibilityTraits = traits
    }
}

/// A list cell that hosts one persistent view owned by the view controller (see the file comment).
final class HostingListCell: UICollectionViewListCell {
    private weak var hosted: UIView?

    /// Never sets a content configuration (that would replace `contentView` and drop the hosted view).
    func host(_ view: UIView) {
        if hosted === view, view.superview === contentView { return }
        if let old = hosted, old.superview === contentView { old.removeFromSuperview() }
        view.removeFromSuperview()
        view.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(view)
        let guide = contentView.layoutMarginsGuide
        let bottom = view.bottomAnchor.constraint(equalTo: guide.bottomAnchor)
        bottom.priority = .required - 1   // the cell's own height during self-sizing
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            view.topAnchor.constraint(equalTo: guide.topAnchor),
            bottom,
            separatorLayoutGuide.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        ])
        hosted = view
    }
}

/// "Label   [text field]  (!) [trailing]" form row; stacks vertically at accessibility text sizes.
final class FieldRowView: UIView {
    let titleLabel = UILabel()
    let field = UITextField()
    private let stack = UIStackView()
    private let invalidIcon = UIImageView(image: UIImage(systemName: "exclamationmark.circle.fill"))
    private var titleWidth: NSLayoutConstraint!

    /// Shows the red "invalid" marker next to the field.
    var isInvalid = false {
        didSet {
            guard isInvalid != oldValue else { return }
            invalidIcon.isHidden = !isInvalid
            field.accessibilityValue = nil
            field.accessibilityHint = isInvalid ? L("Invalid entry; see the note below.", "输入无效；请看下方说明。") : nil
        }
    }

    /// The row title (also the field's VoiceOver label). Settable for a language change.
    var title: String {
        get { titleLabel.text ?? "" }
        set {
            titleLabel.text = newValue
            field.accessibilityLabel = newValue
        }
    }

    init(title: String, trailing: UIView? = nil) {
        super.init(frame: .zero)
        titleLabel.text = title
        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0
        titleLabel.isAccessibilityElement = false
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.accessibilityLabel = title
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartDashesType = .no
        field.smartQuotesType = .no
        field.smartInsertDeleteType = .no
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.heightAnchor.constraint(greaterThanOrEqualToConstant: 32).isActive = true

        invalidIcon.tintColor = .systemRed
        invalidIcon.isHidden = true
        invalidIcon.isAccessibilityElement = false
        invalidIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body)
        invalidIcon.setContentHuggingPriority(.required, for: .horizontal)
        invalidIcon.setContentCompressionResistancePriority(.required, for: .horizontal)

        let fieldLine = UIStackView(arrangedSubviews: [field, invalidIcon] + (trailing.map { [$0] } ?? []))
        fieldLine.spacing = 8
        fieldLine.alignment = .center
        trailing?.setContentHuggingPriority(.required, for: .horizontal)
        trailing?.setContentCompressionResistancePriority(.required, for: .horizontal)

        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(fieldLine)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        titleWidth = titleLabel.widthAnchor.constraint(equalToConstant: 0)
        titleWidth.priority = .defaultHigh
        updateLayoutForTextSize()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            updateLayoutForTextSize()
        }
    }

    /// Side by side with aligned fields normally; label above the field at accessibility sizes.
    private func updateLayoutForTextSize() {
        let large = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        stack.axis = large ? .vertical : .horizontal
        stack.alignment = large ? .fill : .center
        stack.spacing = large ? 4 : 12
        titleWidth.constant = UIFontMetrics(forTextStyle: .body).scaledValue(for: 132, compatibleWith: traitCollection)
        titleWidth.isActive = !large
    }
}

/// A switch row with an optional explanation below the title. VoiceOver reads it as one switch.
final class SwitchRowView: UIView {
    let toggle = UISwitch()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()

    /// The row title (also the switch's VoiceOver label). Settable for a language change.
    var title: String {
        get { titleLabel.text ?? "" }
        set {
            titleLabel.text = newValue
            toggle.accessibilityLabel = newValue
        }
    }

    /// The explanation below the title (also the switch's VoiceOver hint). Empty: no second line (the label is hidden,
    /// so the row is as tall as a one-line row) and no hint.
    var subtitle: String {
        get { subtitleLabel.text ?? "" }
        set {
            subtitleLabel.text = newValue
            subtitleLabel.isHidden = newValue.isEmpty
            toggle.accessibilityHint = newValue.isEmpty ? nil : newValue
        }
    }

    /// Disables the switch and dims the title (the standard disabled look of a settings row).
    var isEnabled: Bool {
        get { toggle.isEnabled }
        set {
            toggle.isEnabled = newValue
            titleLabel.textColor = newValue ? .label : .secondaryLabel
        }
    }

    init(title: String, subtitle: String) {
        super.init(frame: .zero)
        titleLabel.text = title
        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0
        subtitleLabel.text = subtitle
        subtitleLabel.font = .preferredFont(forTextStyle: .footnote)
        subtitleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.numberOfLines = 0
        titleLabel.isAccessibilityElement = false
        subtitleLabel.isAccessibilityElement = false
        subtitleLabel.isHidden = subtitle.isEmpty
        toggle.accessibilityLabel = title
        toggle.accessibilityHint = subtitle.isEmpty ? nil : subtitle
        toggle.setContentHuggingPriority(.required, for: .horizontal)
        toggle.setContentCompressionResistancePriority(.required, for: .horizontal)

        let labels = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        labels.axis = .vertical
        labels.spacing = 2
        let row = UIStackView(arrangedSubviews: [labels, toggle])
        row.spacing = 12
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

/// "Title            [Value ⌃⌄]" settings row: a title (with an optional secondary line below it) and a trailing pop-up
/// button (`UIButton` with a menu, `showsMenuAsPrimaryAction` and `changesSelectionAsPrimaryAction`; the button shows
/// the selected element's title). Built like `SwitchRowView`: one stack view, pinned to the row's edges. VoiceOver
/// reads the button with the row's title as its label.
final class PopUpRowView: UIView {
    let button = UIButton(type: .system)
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()

    /// The row title (also the button's VoiceOver label). Settable for a language change.
    var title: String {
        get { titleLabel.text ?? "" }
        set {
            titleLabel.text = newValue
            button.accessibilityLabel = newValue
        }
    }

    /// The secondary line (nil hides it). Changing it changes the row's height: the host re-sizes the cell.
    var subtitle: String? {
        get { subtitleLabel.text }
        set {
            subtitleLabel.text = newValue
            subtitleLabel.isHidden = newValue == nil
            button.accessibilityHint = newValue
        }
    }

    /// Disables the button and dims the title (the standard disabled look of a settings row).
    var isEnabled: Bool {
        get { button.isEnabled }
        set {
            button.isEnabled = newValue
            titleLabel.textColor = newValue ? .label : .secondaryLabel
        }
    }

    init(title: String) {
        super.init(frame: .zero)
        titleLabel.text = title
        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0
        titleLabel.isAccessibilityElement = false
        subtitleLabel.font = .preferredFont(forTextStyle: .footnote)
        subtitleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.numberOfLines = 0
        subtitleLabel.isAccessibilityElement = false
        subtitleLabel.isHidden = true

        var configuration = UIButton.Configuration.plain()
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 0)
        configuration.titleLineBreakMode = .byTruncatingMiddle
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.preferredFont(forTextStyle: .body)
            return outgoing
        }
        button.configuration = configuration
        button.showsMenuAsPrimaryAction = true
        button.changesSelectionAsPrimaryAction = true
        button.accessibilityLabel = title
        button.setContentHuggingPriority(.required, for: .horizontal)
        // The title wraps before the value is truncated (labels have the default 750).
        button.setContentCompressionResistancePriority(.defaultHigh + 1, for: .horizontal)

        let labels = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        labels.axis = .vertical
        labels.spacing = 2
        let row = UIStackView(arrangedSubviews: [labels, button])
        row.spacing = 12
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

/// Writes the full diagnostic log (a header with the app version first, then the session-start captures, then the
/// rolling buffer) to a temporary file and returns a share sheet for it.
enum BridgeLogExport {
    static func shareController() throws -> UIActivityViewController {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ESPCarKit-log-\(formatter.string(from: Date())).txt")
        try Data(DiagnosticLog.shared.exportText().utf8).write(to: url, options: .atomic)
        return UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
}
