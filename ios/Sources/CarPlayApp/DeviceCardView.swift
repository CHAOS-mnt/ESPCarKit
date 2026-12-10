// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// The cards of the Display tab:
// - `PlaceholderCardView`: an empty slot (dashed outline, icon, one line of guidance, one button) — "Pair" for the
//   ESP32, "Add iPhone" for the phones.
// - `BridgeCardView`: the paired ESP32 (name; coloured state and attention hint only when there is something to say, so
//   an idle card is just the name; there is no "Connects over Bluetooth" line, it says nothing once the bridge is
//   reached over Bluetooth LE only); the whole card
//   is a button that opens the ESP32 detail screen.
// - `PhoneCardView`: one added iPhone (name, last connected, state, connect progress, failure hint, Connect / Cancel,
//   a ••• menu with Pair Again… and Delete iPhone…; the same actions plus Connect as a context menu on a long press or
//   secondary click on the card).
// - `CardGridView`: lays the phone cards out in one to three columns depending on the width.
//
// Cards are content, not floating chrome: they use solid grouped backgrounds and filled / tinted buttons (no Liquid
// Glass inside content, per the HIG; `Glass.primaryButton` / `secondaryButton`). Cards and their buttons show pointer
// hover effects (iPad trackpad / mouse). Each card view is created once per device and updated in place with `apply`,
// which only touches what changed, so a refresh never restarts an animation or moves VoiceOver focus.
import UIKit
import DeviceModel
import AppLocalization

/// Shared metrics and helpers.
enum CardStyle {
    static let cornerRadius: CGFloat = 26
    static let padding: CGFloat = 20
    static let minimumCardWidth: CGFloat = 300

    static func label(_ style: UIFont.TextStyle, color: UIColor = .label, weight: UIFont.Weight? = nil, lines: Int = 0) -> UILabel {
        let label = UILabel()
        if let weight {
            let base = UIFont.preferredFont(forTextStyle: style)
            label.font = UIFontMetrics(forTextStyle: style).scaledFont(for: .systemFont(ofSize: base.pointSize, weight: weight))
        } else {
            label.font = .preferredFont(forTextStyle: style)
        }
        label.adjustsFontForContentSizeCategory = true
        label.textColor = color
        label.numberOfLines = lines
        return label
    }

    /// A rounded icon well (concentric with the card on iOS 26). Its size follows Dynamic Type (also when the text
    /// size changes while the card is shown), capped so that it never crowds the title at accessibility sizes.
    static func iconWell(symbol: String, tint: UIColor) -> UIView {
        IconWellView(symbol: symbol, tint: tint)
    }

    /// Pointer hover (iPad trackpad / mouse) for a large card: a soft overlay tint over its rounded shape; no scaling and
    /// no shadow (the card is content, the pointer only shows what it is over). nil before the card is in a window.
    static func cardPointerStyle(for view: UIView, radius: CGFloat = cornerRadius) -> UIPointerStyle? {
        guard view.window != nil else { return nil }
        let preview = UITargetedPreview(view: view)
        return UIPointerStyle(effect: .hover(preview, preferredTintMode: .overlay, prefersShadow: false,
                                             prefersScaledContent: false),
                              shape: .roundedRect(view.bounds, radius: radius))
    }

    static func color(for indicator: BridgeIndicator) -> UIColor {
        switch indicator {
        case .good: return .systemGreen
        case .busy: return .systemOrange
        case .attention: return .systemRed
        case .idle: return .clear   // no state line is shown while idle
        }
    }

    static func color(for connection: PhoneConnection) -> UIColor {
        switch connection {
        case .connected: return .systemGreen
        case .connecting: return .systemOrange
        case .idle: return .clear   // no state line is shown while idle
        case .unavailable: return .systemOrange   // needs the user (pair the ESP32 / pair it again)
        }
    }

    /// Animations respect Reduce Motion (then changes happen at once).
    static func animate(_ changes: @escaping () -> Void) {
        if UIAccessibility.isReduceMotionEnabled {
            changes()
        } else {
            UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: changes)
        }
    }
}

/// The rounded icon well of the cards: 48 pt at the default text size, scaled with `.title2` up to 72 pt, re-sized when
/// the text size changes while it is shown.
final class IconWellView: UIView {
    private let imageView: UIImageView
    private var sizeConstraints: [NSLayoutConstraint] = []
    private static let baseSize: CGFloat = 48
    private static let maximumSize: CGFloat = 72

    init(symbol: String, tint: UIColor) {
        imageView = UIImageView(image: UIImage(systemName: symbol))
        super.init(frame: .zero)
        backgroundColor = tint.withAlphaComponent(0.15)
        Glass.applyConcentricCorners(to: self, minimum: 12)
        imageView.tintColor = tint
        imageView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .title2)
        imageView.adjustsImageSizeForAccessibilityContentSizeCategory = true
        imageView.contentMode = .center
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)
        translatesAutoresizingMaskIntoConstraints = false
        let size = currentSize()
        sizeConstraints = [widthAnchor.constraint(equalToConstant: size), heightAnchor.constraint(equalToConstant: size)]
        NSLayoutConstraint.activate(sizeConstraints + [
            imageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            imageView.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -8),
            imageView.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor, constant: -8),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func currentSize() -> CGFloat {
        min(Self.maximumSize, UIFontMetrics(forTextStyle: .title2).scaledValue(for: Self.baseSize, compatibleWith: traitCollection))
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory else { return }
        let size = currentSize()
        sizeConstraints.forEach { $0.constant = size }
    }
}

/// A small coloured dot followed by a state text ("● Connected").
final class StatusLineView: UIView {
    private let dot = UIView()
    let label = CardStyle.label(.subheadline, color: .secondaryLabel, weight: .medium)
    private let activity = UIActivityIndicatorView(style: .medium)

    override init(frame: CGRect) {
        super.init(frame: frame)
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.layer.cornerRadius = 5
        activity.hidesWhenStopped = true
        activity.transform = CGAffineTransform(scaleX: 0.8, y: 0.8)
        let stack = UIStackView(arrangedSubviews: [dot, label, activity])
        stack.spacing = 8
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 10),
            dot.heightAnchor.constraint(equalToConstant: 10),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func set(text: String, color: UIColor, busy: Bool) {
        if label.text != text { label.text = text }
        dot.backgroundColor = color
        if busy != activity.isAnimating { busy ? activity.startAnimating() : activity.stopAnimating() }
    }
}

// MARK: - Placeholder

final class PlaceholderCardView: UIView, UIPointerInteractionDelegate {
    let button = UIButton(type: .system)
    private let border = CAShapeLayer()
    private let titleLabel = CardStyle.label(.headline, color: .secondaryLabel)
    private let messageLabel = CardStyle.label(.subheadline, color: .secondaryLabel)
    private let buttonImage: String
    var onTap: (() -> Void)?

    /// Laid out like an idle device card (icon well, title and one line of guidance, then the full-width button, the
    /// same paddings), so an empty slot is about as tall as an idle iPhone / ESP32 card and the grid looks even.
    init(symbol: String, title: String, message: String, buttonTitle: String, buttonImage: String) {
        self.buttonImage = buttonImage
        super.init(frame: .zero)
        border.fillColor = UIColor.clear.cgColor
        border.lineWidth = 1.5
        border.lineDashPattern = [7, 5]
        layer.addSublayer(border)
        let iconWell = CardStyle.iconWell(symbol: symbol, tint: .secondaryLabel)
        titleLabel.text = title
        titleLabel.accessibilityTraits = .header
        messageLabel.text = message
        button.configuration = Glass.primaryButton(title: buttonTitle, image: buttonImage)
        button.isPointerInteractionEnabled = true
        button.addAction(UIAction { [weak self] _ in self?.onTap?() }, for: .primaryActionTriggered)
        button.accessibilityHint = message

        let titles = UIStackView(arrangedSubviews: [titleLabel, messageLabel])
        titles.axis = .vertical
        titles.spacing = 2
        let header = UIStackView(arrangedSubviews: [iconWell, titles])
        header.spacing = 14
        header.alignment = .center
        let stack = UIStackView(arrangedSubviews: [header, button])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        // Natural height, as `SolidCardView` (999: a stretching container would leave the extra height below).
        let hug = stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -CardStyle.padding)
        hug.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: CardStyle.padding),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -CardStyle.padding),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: CardStyle.padding),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -CardStyle.padding),
            hug,
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        updateBorderColor()
        // The empty slot has one action: a tap anywhere on it does what its button does (the button keeps its own
        // touches — a control's default action wins over a gesture recognizer on an ancestor — and stays the one
        // VoiceOver element with the action).
        let tap = UITapGestureRecognizer(target: self, action: #selector(slotTapped))
        addGestureRecognizer(tap)
        addInteraction(UIPointerInteraction(delegate: self))
    }

    @objc private func slotTapped() {
        guard isActionEnabled else { return }
        onTap?()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Disabled: the button is unavailable and the card is dimmed (the iPhone side before the ESP32 is paired).
    var isActionEnabled: Bool = true {
        didSet {
            guard isActionEnabled != oldValue else { return }
            button.isEnabled = isActionEnabled
            CardStyle.animate { self.alpha = self.isActionEnabled ? 1 : 0.55 }
        }
    }

    /// The interface language changed: title, message and button text again (the card is created once).
    func setTexts(title: String, message: String, buttonTitle: String) {
        titleLabel.text = title
        button.configuration = Glass.primaryButton(title: buttonTitle, image: buttonImage)
        setMessage(message)
    }

    func setMessage(_ text: String) {
        guard messageLabel.text != text else { return }
        messageLabel.text = text
        button.accessibilityHint = text
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        border.frame = bounds
        border.path = UIBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), cornerRadius: CardStyle.cornerRadius).cgPath
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateBorderColor()
    }

    private func updateBorderColor() {
        border.strokeColor = UIColor.tertiaryLabel.resolvedColor(with: traitCollection).cgColor
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        isActionEnabled ? CardStyle.cardPointerStyle(for: self) : nil
    }
}

// MARK: - Solid card base

/// A solid rounded card. Tappable variants highlight while touched; every card shows a pointer hover (iPad trackpad /
/// mouse) over its rounded shape.
class SolidCardView: UIControl, UIPointerInteractionDelegate {
    let stack = UIStackView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        addInteraction(UIPointerInteraction(delegate: self))
        backgroundColor = .secondarySystemGroupedBackground
        Glass.applyCorners(to: self, radius: CardStyle.cornerRadius)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.06
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: 3)
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        // The card is exactly as tall as its content: nothing stretches it (`CardGridView` rows are top-aligned, the
        // ESP32 slot takes the card's height), so it grows when a line or the connect progress appears and shrinks when
        // they go (an idle iPhone card stretched to the "Add iPhone" card's height would keep a large empty area under
        // Connect). Hugging at 999 rather than required: should a container ever
        // stretch the card, the extra height goes below the content instead of breaking a required constraint.
        let hug = stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -CardStyle.padding)
        hug.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: CardStyle.padding),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -CardStyle.padding),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: CardStyle.padding),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -CardStyle.padding),
            hug,
        ])
    }

    /// Applies a content change (lines shown / hidden) so that the card's new height, and everything it moves in its
    /// column, animate together: lays out the enclosing scroll view (the column), not only this card — the card's own
    /// frame is set by its superviews, so `self.layoutIfNeeded()` alone would resize the content inside an unchanged
    /// frame and leave the height change to a later, unanimated pass. Respects Reduce Motion (`CardStyle.animate`).
    func animateContentChange(_ changes: @escaping () -> Void) {
        CardStyle.animate {
            changes()
            var host: UIView = self
            while let parent = host.superview {
                host = parent
                if parent is UIScrollView { break }
            }
            host.layoutIfNeeded()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var highlightsOnTouch = false

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        CardStyle.cardPointerStyle(for: self)
    }

    override var isHighlighted: Bool {
        didSet {
            guard highlightsOnTouch, isHighlighted != oldValue else { return }
            let highlighted = isHighlighted
            CardStyle.animate {
                self.backgroundColor = highlighted ? .tertiarySystemGroupedBackground : .secondarySystemGroupedBackground
                if !UIAccessibility.isReduceMotionEnabled {
                    self.transform = highlighted ? CGAffineTransform(scaleX: 0.985, y: 0.985) : .identity
                }
            }
        }
    }
}

// MARK: - ESP32 card

struct BridgeCardContent: Equatable {
    var name: String
    var state: BridgeCardState
}

final class BridgeCardView: SolidCardView {
    private let nameLabel = CardStyle.label(.title3, weight: .semibold)
    private let status = StatusLineView()
    private let hintLabel = CardStyle.label(.footnote, color: .systemOrange)
    private var content: BridgeCardContent?

    override init(frame: CGRect) {
        super.init(frame: frame)
        highlightsOnTouch = true
        let chevron = UIImageView(image: UIImage(systemName: "chevron.right"))
        chevron.tintColor = .tertiaryLabel
        chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body, scale: .small)
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        let header = UIStackView(arrangedSubviews: [CardStyle.iconWell(symbol: "cpu", tint: .systemBlue), nameLabel, chevron])
        header.spacing = 14
        header.alignment = .center
        hintLabel.isHidden = true
        status.isHidden = true   // only while there is a state worth a line (not when idle)
        [header, status, hintLabel].forEach(stack.addArrangedSubview)
        stack.isUserInteractionEnabled = false   // the whole card is the button (see hitTest)
        isAccessibilityElement = true
        accessibilityTraits = .button
        applyLanguage()
    }

    /// The fixed texts (set in `init`) and the next `apply`, which then draws the derived texts again.
    func applyLanguage() {
        accessibilityHint = L("Opens the bridge's details and settings.", "打开桥接器的详细信息和设置。")
        content = nil
    }

    /// One tap target: every point of the card belongs to the control itself, so no subview (labels, stack views,
    /// the icon well) can take the touch. Otherwise only the icon and the chevron would react.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01, self.point(inside: point, with: event) else { return nil }
        return self
    }

    /// VoiceOver double-tap: the same as a tap on the card.
    override func accessibilityActivate() -> Bool {
        sendActions(for: .touchUpInside)
        return true
    }

    func apply(_ new: BridgeCardContent) {
        guard new != content else { return }
        let old = content
        content = new
        if nameLabel.text != new.name { nameLabel.text = new.name }
        if let text = new.state.stateText {
            status.set(text: text, color: CardStyle.color(for: new.state.indicator), busy: new.state.indicator == .busy)
        }
        hintLabel.text = new.state.hint
        hintLabel.textColor = new.state.indicator == .attention ? .systemRed : .systemOrange
        let statusHidden = new.state.stateText == nil
        let hintHidden = new.state.hint == nil
        if hintLabel.isHidden != hintHidden || status.isHidden != statusHidden {
            let changes = {
                if self.status.isHidden != statusHidden { self.status.isHidden = statusHidden }
                if self.hintLabel.isHidden != hintHidden { self.hintLabel.isHidden = hintHidden }
            }
            old == nil ? changes() : animateContentChange(changes)
        }
        accessibilityLabel = L("ESP32 bridge, \(new.name)", "ESP32 桥接器，\(new.name)")
        accessibilityValue = [new.state.stateText, new.state.hint].compactMap { $0 }.joined(separator: ". ")
    }
}

// MARK: - iPhone card

struct PhoneCardContent: Equatable {
    var name: String
    /// "Last connected 5 minutes ago"; nil when it never was (nothing is shown then).
    var lastConnected: String?
    var state: PhoneCardState
    /// A problem from the app itself (e.g. Wi-Fi password missing), shown before the state's problem.
    var localProblem: String?
    var deleteEnabled: Bool
}

final class PhoneCardView: SolidCardView {
    var onConnect: (() -> Void)?
    var onCancel: (() -> Void)?
    var onDelete: (() -> Void)?
    var onRepair: (() -> Void)?
    /// Where confirmations of the menu's actions point (the ••• button), also when chosen from the context menu.
    var menuAnchor: UIView { menuButton }

    private let nameLabel = CardStyle.label(.title3, weight: .semibold)
    private let lastLabel = CardStyle.label(.subheadline, color: .secondaryLabel)
    private let menuButton = UIButton(type: .system)
    private let status = StatusLineView()
    private let detailLabel = CardStyle.label(.footnote, color: .secondaryLabel)
    private let progress = UIProgressView(progressViewStyle: .default)
    /// State line, detail and progress; hidden as a whole when none of them has anything to show (idle card).
    private let statusBlock = UIStackView()
    private let problemLabel = CardStyle.label(.footnote, color: .systemRed)
    private let repairButton = UIButton(type: .system)
    private let primaryButton = UIButton(type: .system)
    private let summary = UIView()   // VoiceOver: name, state and details as one element
    private var content: PhoneCardContent?
    private var shownAction: PhoneCardAction?

    override init(frame: CGRect) {
        super.init(frame: frame)
        let titles = UIStackView(arrangedSubviews: [nameLabel, lastLabel])
        titles.axis = .vertical
        titles.spacing = 2
        var menuConfiguration = UIButton.Configuration.plain()
        menuConfiguration.image = UIImage(systemName: "ellipsis.circle")
        menuConfiguration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .title3)
        menuButton.configuration = menuConfiguration
        menuButton.showsMenuAsPrimaryAction = true
        menuButton.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            menuButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            menuButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        let header = UIStackView(arrangedSubviews: [CardStyle.iconWell(symbol: "iphone", tint: .systemIndigo), titles, menuButton])
        header.spacing = 14
        header.alignment = .center

        progress.isHidden = true
        progress.isAccessibilityElement = false
        detailLabel.isHidden = true
        problemLabel.isHidden = true
        repairButton.isHidden = true
        repairButton.addAction(UIAction { [weak self] _ in self?.onRepair?() }, for: .primaryActionTriggered)
        primaryButton.addAction(UIAction { [weak self] _ in self?.primaryTapped() }, for: .primaryActionTriggered)
        primaryButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true

        [status, detailLabel, progress].forEach(statusBlock.addArrangedSubview)
        statusBlock.axis = .vertical
        statusBlock.spacing = 6
        [header, statusBlock, problemLabel, repairButton, primaryButton].forEach(stack.addArrangedSubview)
        stack.setCustomSpacing(16, after: problemLabel)
        stack.setCustomSpacing(16, after: statusBlock)

        // One VoiceOver element for the information (header + status), then the buttons.
        summary.isAccessibilityElement = true
        summary.accessibilityTraits = .staticText
        summary.translatesAutoresizingMaskIntoConstraints = false
        insertSubview(summary, belowSubview: stack)
        NSLayoutConstraint.activate([
            summary.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            summary.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            summary.topAnchor.constraint(equalTo: header.topAnchor),
            summary.bottomAnchor.constraint(equalTo: problemLabel.bottomAnchor),
        ])
        [nameLabel, lastLabel, detailLabel, problemLabel].forEach { $0.isAccessibilityElement = false }
        accessibilityElements = [summary, primaryButton, repairButton, menuButton]
        isAccessibilityElement = false

        [menuButton, repairButton, primaryButton].forEach { $0.isPointerInteractionEnabled = true }
        // Long press / secondary click on the card: the same actions as the ••• menu, plus Connect (UIControl's own
        // UIContextMenuInteraction, configured by the overrides below).
        isContextMenuInteractionEnabled = true
        applyLanguage()
    }

    /// The fixed texts (set once per card) in the current language. Also forgets what was drawn, so the next `apply`
    /// (every refresh passes the content) draws the derived texts, the button, the menus and the accessibility texts again.
    func applyLanguage() {
        menuButton.accessibilityLabel = L("More", "更多")
        repairButton.configuration = Glass.secondaryButton(title: L("Pair Again…", "重新配对…"), image: "arrow.triangle.2.circlepath")
        repairButton.accessibilityHint = L("Deletes the bridge's Bluetooth pairing with this iPhone and pairs again.",
                                           "删除桥接器与此 iPhone 的蓝牙配对并重新配对。")
        menuButton.menu = nil
        content = nil
        shownAction = nil
    }

    // MARK: Context menu

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                         configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let content else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            guard let self else { return nil }
            var connectChildren: [UIMenuElement] = []
            if case .connect(let enabled) = content.state.action {
                connectChildren.append(UIAction(title: L("Connect", "连接"), image: UIImage(systemName: "play.fill"),
                                                attributes: enabled ? [] : .disabled) { [weak self] _ in self?.onConnect?() })
            }
            let rest = self.makeMenu(content).children
            return UIMenu(children: (connectChildren.isEmpty ? [] : [UIMenu(options: .displayInline, children: connectChildren)])
                          + rest)
        }
    }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                         previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration)
        -> UITargetedPreview? {
        let parameters = UIPreviewParameters()
        parameters.visiblePath = UIBezierPath(roundedRect: bounds, cornerRadius: CardStyle.cornerRadius)
        return UITargetedPreview(view: self, parameters: parameters)
    }

    func apply(_ new: PhoneCardContent) {
        guard new != content else { return }
        let old = content
        content = new
        if nameLabel.text != new.name { nameLabel.text = new.name }
        if lastLabel.text != new.lastConnected { lastLabel.text = new.lastConnected }
        if lastLabel.isHidden != (new.lastConnected == nil) { lastLabel.isHidden = new.lastConnected == nil }
        let state = new.state
        var busy = false
        if case .connecting = state.connection { busy = true }
        let stateTitle = state.connection.title   // nil while idle: no state line
        if let stateTitle { status.set(text: stateTitle, color: CardStyle.color(for: state.connection), busy: busy) }

        let detail = state.detail
        detailLabel.text = detail
        let problem = new.localProblem ?? state.problem
        problemLabel.text = problem.map { "⚠︎ " + $0 }
        var fraction: Float?
        if case .connecting(let step) = state.connection { fraction = Float(step.number) / Float(ConnectStep.count) }
        if let fraction { progress.setProgress(fraction, animated: old != nil && !UIAccessibility.isReduceMotionEnabled) }

        let changes = {
            if self.status.isHidden != (stateTitle == nil) { self.status.isHidden = stateTitle == nil }
            if self.detailLabel.isHidden != (detail == nil) { self.detailLabel.isHidden = detail == nil }
            if self.problemLabel.isHidden != (problem == nil) { self.problemLabel.isHidden = problem == nil }
            if self.progress.isHidden != (fraction == nil) { self.progress.isHidden = fraction == nil }
            if self.repairButton.isHidden != !state.offersBondRepair { self.repairButton.isHidden = !state.offersBondRepair }
            let blockEmpty = self.status.isHidden && self.detailLabel.isHidden && self.progress.isHidden
            if self.statusBlock.isHidden != blockEmpty { self.statusBlock.isHidden = blockEmpty }
        }
        // The card grows when the state line / steps / progress appear and shrinks back when they go (animated).
        old == nil ? changes() : animateContentChange(changes)

        if state.action != shownAction {
            shownAction = state.action
            switch state.action {
            case .connect(let enabled):
                primaryButton.configuration = Glass.primaryButton(title: L("Connect", "连接"), image: "play.fill")
                primaryButton.isEnabled = enabled
                primaryButton.accessibilityHint = L("Starts CarPlay with this iPhone.", "使用此 iPhone 启动 CarPlay。")
            case .cancel:
                primaryButton.configuration = Glass.secondaryButton(title: L("Cancel", "取消"), image: "xmark", tint: .systemRed)
                primaryButton.isEnabled = true
                primaryButton.accessibilityHint = L("Stops connecting.", "停止连接。")
            case .disconnect:
                primaryButton.configuration = Glass.secondaryButton(title: L("Disconnect", "断开连接"), image: "stop.fill", tint: .systemRed)
                primaryButton.isEnabled = true
                primaryButton.accessibilityHint = L("Ends CarPlay.", "结束 CarPlay。")
            }
        }
        if old?.deleteEnabled != new.deleteEnabled || old?.state.canRepair != state.canRepair || menuButton.menu == nil {
            menuButton.menu = makeMenu(new)
        }
        repairButton.isEnabled = state.canRepair
        summary.accessibilityLabel = "\(new.name), iPhone"
        summary.accessibilityValue = [stateTitle, detail, problem, new.lastConnected].compactMap { $0 }.joined(separator: ". ")
    }

    /// The ••• menu (and the context menu's lower part): Pair Again… (disabled during another phone's session and once
    /// CarPlay runs, `PhoneCardState.canRepair`) and Delete iPhone… (disabled during any session).
    private func makeMenu(_ content: PhoneCardContent) -> UIMenu {
        let repair = UIAction(title: L("Pair Again…", "重新配对…"), image: UIImage(systemName: "arrow.triangle.2.circlepath"),
                              attributes: content.state.canRepair ? [] : .disabled) { [weak self] _ in self?.onRepair?() }
        let delete = UIAction(title: L("Delete iPhone…", "删除 iPhone…"), image: UIImage(systemName: "trash"),
                              attributes: content.deleteEnabled ? .destructive : [.destructive, .disabled]) { [weak self] _ in
            self?.onDelete?()
        }
        return UIMenu(children: [UIMenu(options: .displayInline, children: [repair]), delete])
    }

    private func primaryTapped() {
        switch shownAction {
        case .connect: onConnect?()
        case .cancel, .disconnect: onCancel?()
        case nil: break
        }
    }
}

// MARK: - Grid

/// Lays out `cards` in as many columns of at least `CardStyle.minimumCardWidth` as fit (one to three), top-aligned, each
/// card at its natural height. The card views are kept; only the row stacks are rebuilt when the cards or the column
/// count change.
final class CardGridView: UIView {
    private let rows = UIStackView()
    private var columns = 0
    private(set) var cards: [UIView] = []
    private let spacing: CGFloat = 16

    override init(frame: CGRect) {
        super.init(frame: frame)
        rows.axis = .vertical
        rows.spacing = spacing
        rows.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rows)
        NSLayoutConstraint.activate([
            rows.leadingAnchor.constraint(equalTo: leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: trailingAnchor),
            rows.topAnchor.constraint(equalTo: topAnchor),
            rows.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setCards(_ newCards: [UIView]) {
        guard newCards != cards else { return }
        cards = newCards
        rebuild()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let fitting = max(1, min(3, Int((bounds.width + spacing) / (CardStyle.minimumCardWidth + spacing))))
        let wanted = traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? 1 : fitting
        if wanted != columns, bounds.width > 0 {
            columns = wanted
            rebuild()
        }
    }

    private func rebuild() {
        let columnCount = max(1, columns)
        rows.arrangedSubviews.forEach { row in
            (row as? UIStackView)?.arrangedSubviews.forEach { $0.removeFromSuperview() }
            row.removeFromSuperview()
        }
        var index = 0
        while index < cards.count {
            let row = UIStackView()
            row.axis = .horizontal
            row.spacing = spacing
            row.distribution = .fillEqually
            // Top-aligned, each card at its own natural height: heights are not equalised, so one card growing (connect
            // progress) moves nothing else in its row, and an idle card is never stretched to a taller neighbour.
            row.alignment = .top
            for column in 0..<columnCount {
                if index + column < cards.count {
                    row.addArrangedSubview(cards[index + column])
                } else {
                    // Keeps the last row's cards at column width; no height of its own.
                    let filler = UIView()
                    let flat = filler.heightAnchor.constraint(equalToConstant: 0)
                    flat.priority = .defaultLow
                    flat.isActive = true
                    row.addArrangedSubview(filler)
                }
            }
            rows.addArrangedSubview(row)
            index += columnCount
        }
    }
}
