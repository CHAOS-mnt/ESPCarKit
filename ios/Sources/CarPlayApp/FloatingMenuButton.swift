// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// The two parts of the full-screen menu button on iOS 17.4+ (FullscreenSessionViewController; the button is
// draggable, the menu itself native):
// - `FloatingMenuButton`, the control the user sees and touches. Its own touch tracking: touch-down only shows the
//   pressed look; a finger that moves more than `dragSlop` from where it went down makes the touch a drag (`onDrag`),
//   a finger that lifts before that is a tap (`onTap`). No menu, context-menu interaction or gesture recognizer is on
//   it, so nothing opens on touch-down and nothing competes for the touch: a touch is either a tap or a drag. Its face
//   is a `UIButton` with `Glass.iconButton`'s configuration and no user interaction, so it looks exactly like (and has
//   the size of) the fixed button used before iOS 17.4 (Liquid Glass on iOS 26), drawn by UIKit but never touched.
// - `MenuHostButton`, the native menu's button. On iOS 17.4+ it lies under the floating control at the same frame,
//   draws nothing and never gets a touch; the controller opens its menu with `performPrimaryAction()` after a tap.
//   It reports when the menu is about to show and about to close (`onMenuWillDisplay`, `onMenuWillEnd`), so the
//   controller can tell whether that worked. Before iOS 17.4 it is the visible button itself (both stay
//   nil).
import UIKit

/// The visible, draggable menu button (see the file comment).
final class FloatingMenuButton: UIView {
    enum DragPhase {
        case began, changed, ended
    }

    /// A tap: the finger lifted without having become a drag, still on the button (within `tapTolerance`). Also
    /// VoiceOver's activate.
    var onTap: (() -> Void)?
    /// A drag, with the finger's location in the superview's coordinates. `.began` gets the touch-down point, so the
    /// spot of the button that was touched stays under the finger; `.ended` also comes for a cancelled touch and when
    /// the button leaves the window during a drag.
    var onDrag: ((DragPhase, CGPoint) -> Void)?

    /// How far (pt) the finger moves before a press becomes a drag.
    static let dragSlop: CGFloat = 10
    /// A tap may end this far (pt) outside the bounds (it cannot get farther without becoming a drag anyway).
    private static let tapTolerance: CGFloat = 16
    private static let minimumSide: CGFloat = 44

    private let face = UIButton(type: .system)
    private var trackedTouch: UITouch?
    /// In the superview's coordinates: where the tracked touch went down, and where it was last.
    private var touchDownPoint = CGPoint.zero
    private var lastPoint = CGPoint.zero
    private var isDragging = false

    init(configuration: UIButton.Configuration) {
        super.init(frame: .zero)
        face.configuration = configuration
        face.isUserInteractionEnabled = false   // hit-testing ends at this view: every touch is tracked here
        face.isAccessibilityElement = false
        addSubview(face)   // laid out by hand (layoutSubviews): its size never feeds into this view's
        isAccessibilityElement = true
        accessibilityTraits = .button
        addInteraction(UIPointerInteraction(delegate: nil))   // the system's hover effect for a trackpad or mouse
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The face's size (its symbol plus the configuration's insets), square and at least 44 pt, as the old button
    /// was sized by its constraints.
    override var intrinsicContentSize: CGSize {
        let content = face.intrinsicContentSize
        let side = max(Self.minimumSide, content.width, content.height)
        return CGSize(width: side, height: side)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Bounds and centre, not frame: the face may carry the pressed / dragging scale.
        face.bounds = CGRect(origin: .zero, size: bounds.size)
        face.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        // The symbol follows Dynamic Type (the configuration's text style), and the size with it.
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            invalidateIntrinsicContentSize()
        }
    }

    // MARK: Touches (none is passed on: not to the superview, and the CarPlay surface is not in the responder chain)

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        // A tracked touch that is over although neither touchesEnded nor touchesCancelled reached this view: let it go
        // (ending its drag), or no touch would be tracked again.
        if let stale = trackedTouch, stale.phase == .ended || stale.phase == .cancelled { finishTracking() }
        guard trackedTouch == nil, let touch = touches.first, let container = superview else { return }
        trackedTouch = touch
        isDragging = false
        touchDownPoint = touch.location(in: container)
        lastPoint = touchDownPoint
        show(.pressed)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = trackedTouch, touches.contains(touch), let container = superview else { return }
        lastPoint = touch.location(in: container)
        if !isDragging {
            let distance = hypot(lastPoint.x - touchDownPoint.x, lastPoint.y - touchDownPoint.y)
            guard distance > Self.dragSlop else { return }
            isDragging = true
            show(.dragging)
            onDrag?(.began, touchDownPoint)
        }
        onDrag?(.changed, lastPoint)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = trackedTouch, touches.contains(touch) else { return }
        let tapArea = bounds.insetBy(dx: -Self.tapTolerance, dy: -Self.tapTolerance)
        let tapped = !isDragging && tapArea.contains(touch.location(in: self))
        finishTracking()
        if tapped { onTap?() }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = trackedTouch, touches.contains(touch) else { return }
        finishTracking()   // never a tap; a drag ends where it got to
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { finishTracking() }
    }

    /// Ends the tracked touch (and its drag, if it became one) and returns to the normal look.
    private func finishTracking() {
        guard trackedTouch != nil else { return }
        let wasDragging = isDragging
        trackedTouch = nil
        isDragging = false
        show(.normal)
        if wasDragging { onDrag?(.ended, lastPoint) }
    }

    // MARK: Look

    private enum Look {
        case normal, pressed, dragging
    }

    /// Pressed: slightly smaller; dragging: slightly larger ("lifted"). Scale only, never alpha: the face holds a
    /// visual-effect view (the glass), which does not render correctly under an alpha below 1 on it or an ancestor.
    /// Immediate with Reduce Motion.
    private func show(_ look: Look) {
        let scale: CGFloat
        switch look {
        case .normal: scale = 1
        case .pressed: scale = 0.9
        case .dragging: scale = 1.1
        }
        let changes = { self.face.transform = CGAffineTransform(scaleX: scale, y: scale) }
        if UIAccessibility.isReduceMotionEnabled {
            changes()
        } else {
            UIView.animate(withDuration: 0.15, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction],
                           animations: changes)
        }
    }

    // MARK: Accessibility

    override func accessibilityActivate() -> Bool {
        guard let onTap else { return false }
        onTap()
        return true
    }
}

/// The native menu's button (see the file comment).
final class MenuHostButton: UIButton {
    /// The menu is about to show. From UIControl's context-menu delegate method, which UIControl.h lets subclasses
    /// override as long as they call super ("Implementing UIControl Menus").
    var onMenuWillDisplay: (() -> Void)?
    /// The menu is about to close (an item chosen, a tap outside it, `dismissMenu()`). Same delegate rules.
    var onMenuWillEnd: (() -> Void)?

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                         willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                         animator: (any UIContextMenuInteractionAnimating)?) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        onMenuWillDisplay?()
    }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                         willEndFor configuration: UIContextMenuConfiguration,
                                         animator: (any UIContextMenuInteractionAnimating)?) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        onMenuWillEnd?()
    }
}
