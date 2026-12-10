// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// The full-screen CarPlay picture. It only re-hosts the existing `H264Surface` (same view; sizing, `.resizeAspect`,
// touch mapping and the "Reconnecting to iPhone…" overlay stay inside the surface and are unchanged). The surface is
// pinned to all four edges of the view on an iPad, and to the view's safe area elsewhere (`pictureFillsSafeAreaOnly`);
// the waiting overlay always covers the whole view. ReceiverViewController (the window's root) adds this controller's
// view over its own view, so its hidden status bar and home indicator rules apply as before. The orientation is not
// held: the interface follows the device, the surface letterboxes the picture and maps touches from its current
// bounds, and the button and panel below are laid out against the safe area, so they follow a rotation.
//
// Chrome (Liquid Glass on iOS 26, a dark material before; see `Glass`):
// - a menu button, inside the safe area, always shown at full strength (never dimmed
//   or hidden: a dimmed button, or a hidden corner zone that brings it back, is too hard to see). Only the button's own frame takes touches; everything else goes to CarPlay. Its native `UIMenu`: Show
//   Statistics (toggle), Fit to Window (only while `fitToWindowAvailable` says so) and Disconnect. The
//   items are built each time the menu opens (`UIDeferredMenuElement.uncached`), so the menu always reflects the window
//   size and session state of that moment; nothing rebuilds it on a resize or a state change.
//   Draggable on iOS 17.4+: top-right by default; a drag moves it anywhere inside the
//   safe area (12 pt margin, the fixed button's corner inset; not over iPadOS 26's window controls) and it stays where dropped.
//   The place is a `MenuButtonAnchor` (DeviceModel: fractions of the free area, kept in UserDefaults), so it keeps its
//   relative place across rotations and window resizes; VoiceOver's "Reset Position" action puts it back in the
//   corner. See "Menu button" below for the two arrangements (draggable from iOS 17.4, fixed before) and how a tap and
//   a drag are told apart.
// - the statistics panel in the top-left corner: read-only (touches pass through to CarPlay), updated once a second
//   from `statisticsProvider`. A two-column grid: the titles hug their text, the values take the rest of the width,
//   right-aligned, monospaced digits, one line each; the panel is as wide as its content within a minimum and a
//   maximum relative to the screen width. At accessibility text sizes each row stacks (title over value) and values
//   may wrap. Under the Bandwidth row, a block of its own: the last 60 s of the video rate (`SparklineView`, as wide as
//   the rows and never widening the panel); the rates and the trend come from ReceiverViewController's session sampler,
//   so they are already there when the panel opens.
// - the waiting overlay: during Fit to Window's fast path the full screen stays; the
//   surface keeps the old session's last frame, dimmed under a centred spinner, until the new session's first frame
//   (`setWaitingForPicture`, driven by ReceiverViewController). It lies above the picture and under the statistics
//   panel and the menu button (both stay usable) and takes the touches that would reach the picture.
import UIKit
import DeviceModel
import AppLocalization

/// What the statistics panel shows (built by ReceiverViewController from the receiver and coordinator).
struct SessionStatisticsSnapshot {
    var duration: Double?
    var framesDelivered: Int
    var framesPerSecond: Double?
    var droppedFrames: Int
    var decoderFlushes: Int
    var keyframeRequests: Int
    var audio: AudioHealth?
    var requestGap: (last: Double, max: Double)?
    var bridge: String
    var bluetooth: String
    /// ESPCarKit, picture options: negotiated (and, if different, decoded) size, maxFPS and the codec that arrived.
    var picture: String
    /// ESPCarKit: inbound bit/s over the meter window (nil until two samples).
    var videoBitsPerSecond: Double? = nil
    var audioBitsPerSecond: Double? = nil
    /// ESPCarKit: the last 60 s of the video rate, for the trend under the Bandwidth row (`SparklineView`).
    var bandwidthHistory = BandwidthHistory()
}

final class FullscreenSessionViewController: UIViewController {
    /// Whether the picture (and the size negotiated for it) is limited to the safe area. True on every device but an
    /// iPad: on a Face ID iPhone the sensor housing (Dynamic Island / notch) and the rounded display corners sit on the
    /// screen edges where CarPlay draws its dock / status bar and touch targets, and the bottom edge is the system's
    /// home gesture area; outside the safe area the view's black background shows. An iPad's picture fills the whole
    /// view. `ReceiverViewController.pictureAreaSize` reads this too, so the negotiated size matches the rect shown.
    static var pictureFillsSafeAreaOnly: Bool { UIDevice.current.userInterfaceIdiom != .pad }

    var onDisconnect: (() -> Void)?
    var statisticsProvider: (() -> SessionStatisticsSnapshot)?
    /// "Fit to Window": asked when the menu opens (true: the item is shown); `onFitToWindow` when it is chosen.
    var fitToWindowAvailable: (() -> Bool)?
    var onFitToWindow: (() -> Void)?
    /// One line for the Activity log: each programmatic menu request, a tap let go, a first flash, and the switch to
    /// the fallback sheet (`openMenu`).
    var onLog: ((String) -> Void)?

    let surface: H264Surface
    /// The native menu's button: the visible control before iOS 17.4; from iOS 17.4 the invisible host under
    /// `floatingButton` (see "Menu button").
    private let menuButton = MenuHostButton(type: .system)
    /// iOS 17.4+: the visible, draggable control (`FloatingMenuButton`); never created on earlier systems.
    private lazy var floatingButton = FloatingMenuButton(configuration: Glass.iconButton(image: "ellipsis"))
    /// Which arrangement `viewDidLoad` built: true = draggable (`floatingButton` + host), false = the fixed native button.
    private var menuButtonIsDraggable = false
    /// Draggable arrangement: the control's only position constraints (its centre against the view's left and top
    /// edges), created once in `setUpDraggableMenuButton`. Their constants are written by `applyMenuButtonPosition`.
    private var menuButtonCenter: (x: NSLayoutConstraint, y: NSLayoutConstraint)?
    /// Where the control is (the source of truth; the constants are derived from it in every layout pass).
    private var menuButtonAnchor = MenuButtonAnchor.load(from: UserDefaults.standard)
    /// Control centre minus finger, fixed when a drag begins; nil when no drag is in progress.
    private var menuButtonGrabOffset: CGPoint?
    /// Programmatic menu (`openMenu`): the number of the latest request, what the native menu reported since then,
    /// how many requests in a row ended in a menu that only flashed (rule (c)), and whether this session has switched
    /// to the fallback sheet (for good: one controller per session).
    private var menuRequests = 0
    private var menuReport = MenuReport()
    private var menuFlashes = 0
    private var usesMenuSheet = false
    private weak var menuSheet: UIAlertController?
    private let statsPanel = Glass.panel(cornerRadius: 22)
    private let statsGrid = UIStackView()
    private var statsRows: [(row: UIStackView, title: UILabel, value: UILabel)] = []
    /// The bandwidth trend: its own arranged view in `statsGrid`, right after the Bandwidth row (`bandwidthRow`).
    private let bandwidthTrend = SparklineView()
    private var statsTimer: Timer?
    private var showsStatistics = false
    /// Fit to Window's fast path: dims the picture under `waitingIndicator` (see the note at the top). Both are in the
    /// hierarchy with their constraints from `viewDidLoad`; only `isHidden` / the animation change.
    private let waitingOverlay = UIView()
    private let waitingIndicator = UIActivityIndicatorView(style: .large)
    /// True from the end of the old AirPlay session until the new session's first frame (Fit to Window's fast path).
    private(set) var isWaitingForPicture = false
    private static let edgeInset: CGFloat = 12
    /// How long a request waits for the programmatic menu to be seen opening before the fallback sheet takes over
    /// (also how long a let-go tap waits for the menu to report closing; `openMenu`).
    private static let menuOpenTimeout: TimeInterval = 0.8
    /// A native menu that closes sooner than this after showing, with nothing chosen, only flashed (`openMenu`).
    private static let menuFlashLimit: CFTimeInterval = 0.3
    /// Position constants closer than this (pt) to the computed ones are left alone (no write, no new layout pass).
    private static let positionTolerance: CGFloat = 0.01
    // Texts are computed when a controller (one per session) builds its views, in the language of that moment; the menu's
    // entries are built each time it opens.
    private static var menuLabel: String { L("CarPlay options", "CarPlay 选项") }
    private static var menuHint: String {
        L("Shows statistics, fits the picture to the window, or disconnects.", "显示统计信息、让画面适应窗口，或断开连接。")
    }
    private static var rowTitles: [String] {
        [L("Session", "会话"), L("Picture", "画面"), L("Video", "视频"), L("Bandwidth", "带宽"), L("Dropped", "丢帧"),
         L("Keyframe requests", "关键帧请求"), L("Audio", "音频"), L("RTSP request gap", "RTSP 请求间隔"),
         L("Bridge", "桥接器"), L("Bluetooth", "蓝牙")]
    }
    /// The index of "Bandwidth" in `rowTitles` (and in `updateStatistics`' values): the trend follows that row.
    private static let bandwidthRow = 3

    init(surface: H264Surface) {
        self.surface = surface
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        overrideUserInterfaceStyle = .dark   // chrome over video: dark glass / light text in both appearances

        // Every view is in the hierarchy before the first constraint is activated: a constraint between two items
        // without a common ancestor raises an Objective-C exception.
        // The order of the adds is the z-order: the picture at the bottom, the waiting overlay
        // above it, then the statistics panel, the menu button on top (if the two ever overlap, the button stays
        // usable). Each arrangement of the menu button (see "Menu button") adds all of its views here, before its set-up
        // constrains anything.
        if #available(iOS 17.4, *) {
            addSubviews([surface, waitingOverlay, statsPanel, menuButton, floatingButton])   // the host under the control covering it
            setUpDraggableMenuButton()
        } else {
            addSubviews([surface, waitingOverlay, statsPanel, menuButton])
            setUpFixedMenuButton()
        }
        if Self.pictureFillsSafeAreaOnly {
            let safe = view.safeAreaLayoutGuide
            NSLayoutConstraint.activate([
                surface.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
                surface.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
                surface.topAnchor.constraint(equalTo: safe.topAnchor),
                surface.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            ])
        } else {
            NSLayoutConstraint.activate([
                surface.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                surface.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                surface.topAnchor.constraint(equalTo: view.topAnchor),
                surface.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
        }
        setUpWaitingOverlay()
        setUpStatisticsPanel()
    }

    private func addSubviews(_ subviews: [UIView]) {
        for subview in subviews {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)   // the surface may come from an earlier host: addSubview moves it here
        }
    }

    /// Every layout pass (first layout, rotation, window resize, safe-area change, and the pass a drag asks for) puts
    /// the draggable control at its anchor for the current size.
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        applyMenuButtonPosition()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        statsTimer?.invalidate()
        statsTimer = nil
        endMenuInteraction()
    }

    /// The session ends (ReceiverViewController's `hideFullscreen` calls this first).
    override func willMove(toParent parent: UIViewController?) {
        super.willMove(toParent: parent)
        if parent == nil { endMenuInteraction() }
    }

    // MARK: - Menu button
    //
    // Two arrangements, chosen once in viewDidLoad by the system version:
    // - iOS 17.4+ (draggable): `floatingButton`, our own control (FloatingMenuButton.swift), is the one the user sees
    //   and touches: its own touch tracking tells a tap from a drag (10 pt of movement), and nothing opens on
    //   touch-down. A drag moves it (anchor, two centre constraints). A tap opens the native menu of `menuButton`, which
    //   lies under the control at the same frame (constrained to its edges), draws nothing (no configuration), is not
    //   hidden, is fully opaque and enabled (a control that is hidden or not in a window is no place to present a menu
    //   from), is no accessibility element and never gets a touch (the control covers it): `performPrimaryAction()`
    //   (UIControl.h, iOS 17.4: "Performs the control's primary action."), whose primary action is the menu
    //   (`showsMenuAsPrimaryAction`). Whether that presents the menu is not documented, so `openMenu` checks it and
    //   falls back to an action sheet with the same entries (`menuEntries`) for the rest of the session.
    // - Earlier systems (no way to open a menu programmatically): `menuButton` itself is the visible control,
    //   fixed in the top-trailing corner, the menu opening on touch-down. Not draggable.
    // Either way the button is a sibling above the surface (added in viewDidLoad): its frame takes the touches, every
    // other point goes to CarPlay; a touch that begins on it stays its own while it is dragged (the surface is neither
    // its ancestor nor in its responder chain, and FloatingMenuButton passes no touch on).

    /// The native menu, the same in both arrangements: built from `menuEntries()` each time it opens.
    private func setUpNativeMenu() {
        menuButton.showsMenuAsPrimaryAction = true
        menuButton.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.menuElements() ?? [])
        }])
    }

    /// Before iOS 17.4: the native button as the visible control, fixed in the top-trailing corner.
    private func setUpFixedMenuButton() {
        menuButton.configuration = Glass.iconButton(image: "ellipsis")
        menuButton.accessibilityLabel = Self.menuLabel
        menuButton.accessibilityHint = Self.menuHint
        menuButton.isPointerInteractionEnabled = true
        setUpNativeMenu()
        NSLayoutConstraint.activate([
            menuButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: Self.edgeInset),
            menuButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -Self.edgeInset),
            menuButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            menuButton.heightAnchor.constraint(equalTo: menuButton.widthAnchor),
        ])
    }

    /// iOS 17.4+: the draggable control on top, the menu's host under it (see "Menu button").
    @available(iOS 17.4, *)
    private func setUpDraggableMenuButton() {
        menuButtonIsDraggable = true
        setUpNativeMenu()
        menuButton.isAccessibilityElement = false
        menuButton.accessibilityElementsHidden = true
        // What `openMenu` goes by. Only will-display counts as proof that the menu shows: `.menuActionTriggered`
        // ("before the menu presents") and the deferred element being filled can come for a presentation that is
        // then refused.
        menuButton.onMenuWillDisplay = { [weak self] in
            self?.menuReport.shownAt = CACurrentMediaTime()
            self?.menuReport.endedAt = nil
        }
        menuButton.onMenuWillEnd = { [weak self] in self?.menuReport.endedAt = CACurrentMediaTime() }

        floatingButton.accessibilityLabel = Self.menuLabel
        floatingButton.accessibilityHint = Self.menuHint
        floatingButton.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: L("Reset Position", "重置位置")) { [weak self] _ in
                self?.resetMenuButtonPosition()
                return true
            },
        ]
        floatingButton.onTap = { [weak self] in self?.openMenu() }
        floatingButton.onDrag = { [weak self] phase, finger in self?.dragMenuButton(phase, finger: finger) }

        // Position: two constraints from the control to its own superview, created once here; nothing else refers to
        // the control's place, so no constraint can conflict with them or be squeezed by a move. The constants are the
        // centre in the view's coordinates (`applyMenuButtonPosition`; until the first layout pass they are 0).
        let centerX = floatingButton.centerXAnchor.constraint(equalTo: view.leftAnchor)
        let centerY = floatingButton.centerYAnchor.constraint(equalTo: view.topAnchor)
        menuButtonCenter = (centerX, centerY)
        NSLayoutConstraint.activate([
            centerX,
            centerY,
            floatingButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            floatingButton.heightAnchor.constraint(equalTo: floatingButton.widthAnchor),
            // The host has the control's frame (layout ignores the control's pressed / dragging scale), so the menu
            // opens at the control.
            menuButton.leadingAnchor.constraint(equalTo: floatingButton.leadingAnchor),
            menuButton.trailingAnchor.constraint(equalTo: floatingButton.trailingAnchor),
            menuButton.topAnchor.constraint(equalTo: floatingButton.topAnchor),
            menuButton.bottomAnchor.constraint(equalTo: floatingButton.bottomAnchor),
        ])
    }

    /// The control the user sees (VoiceOver focus after the statistics panel closes).
    private var visibleMenuControl: UIView { menuButtonIsDraggable ? floatingButton : menuButton }

    /// What the native menu reported since the latest request (`openMenu`): when the request was made and when the
    /// menu was about to show and to close (`CACurrentMediaTime`; a new will-display clears the close), whether one
    /// of its items ran, and whether a tap was already let go because the menu looked open.
    private struct MenuReport {
        var requestedAt: CFTimeInterval?
        var shownAt: CFTimeInterval?
        var endedAt: CFTimeInterval?
        var actionRan = false
        var tapLetGo = false
    }

    /// A tap on the floating control: the native menu, opened from its host. Nothing proves on Linux that
    /// `performPrimaryAction()` presents a menu, and only the host's will-display counts as proof that it did. A tap
    /// is, by what the latest request saw:
    /// - no will-display yet, less than `menuOpenTimeout` after the request: ignored (the menu may be on its way);
    /// - will-display and no will-end, first tap since: let go with `dismissMenu()` (a menu that is open closes,
    ///   reporting will-end, and the next tap opens it again);
    /// - anything else: a new request (`menu: requested`).
    /// The session switches to the action sheet for good (Disconnect must stay reachable) when:
    /// (a) no will-display comes within `menuOpenTimeout` of a request, the scene foreground-active when that time is
    ///     up (otherwise nothing happens and the next tap makes a new request);
    /// (b) a let-go tap's will-end has not come `menuOpenTimeout` later, or another tap comes before it: no menu was
    ///     on screen;
    /// (c) a tap follows the second request in a row whose menu closed within `menuFlashLimit` of showing, with no
    ///     item chosen and not by a let-go tap: they only flashed. After the first such flash the tap makes a new
    ///     request; any other close (an item that ran included) starts the count again.
    /// Each switch logs its reason.
    @available(iOS 17.4, *)
    private func openMenu() {
        guard !usesMenuSheet else { return presentMenuSheet() }
        let last = menuReport
        if let shownAt = last.shownAt {
            if let endedAt = last.endedAt {   // (c)
                let flashed = endedAt - shownAt < Self.menuFlashLimit && !last.actionRan && !last.tapLetGo
                menuFlashes = flashed ? menuFlashes + 1 : 0
                if menuFlashes >= 2 {
                    return switchToMenuSheet(
                        "menu: native menu closed right after showing, twice in a row; using the fallback sheet")
                }
                if flashed { onLog?("menu: native menu closed right after showing; requesting it once more") }
            } else if !last.tapLetGo {   // (b), first tap: the menu may be open
                return letGoOfMenu()
            } else {   // (b), second tap
                return switchToMenuSheet("menu: native menu reported showing but is not on screen; using the fallback sheet")
            }
        } else if let requestedAt = last.requestedAt, CACurrentMediaTime() - requestedAt < Self.menuOpenTimeout {
            return   // still pending: (a) decides
        }
        menuRequests += 1
        let request = menuRequests
        menuReport = MenuReport(requestedAt: CACurrentMediaTime())
        onLog?("menu: requested")
        menuButton.performPrimaryAction()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.menuOpenTimeout) { [weak self] in   // (a)
            guard let self, request == self.menuRequests, self.menuReport.shownAt == nil, !self.usesMenuSheet,
                  self.viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive else { return }
            self.switchToMenuSheet("menu: native presentation did not open; using the fallback sheet")
        }
    }

    /// Rule (b), first tap: asks a menu that may be open to close and switches to the sheet if it does not report
    /// closing within `menuOpenTimeout` (a second tap before then switches too: `openMenu`).
    private func letGoOfMenu() {
        menuReport.tapLetGo = true
        menuButton.contextMenuInteraction?.dismissMenu()
        onLog?("menu: tap while a menu is reported open; asked it to close")
        let request = menuRequests
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.menuOpenTimeout) { [weak self] in
            guard let self, request == self.menuRequests, self.menuReport.tapLetGo, self.menuReport.endedAt == nil,
                  !self.usesMenuSheet, self.viewIfLoaded?.window != nil else { return }
            self.switchToMenuSheet("menu: dismissMenu() reported no close; using the fallback sheet")
        }
    }

    private func switchToMenuSheet(_ reason: String) {
        usesMenuSheet = true
        onLog?(reason)
        presentMenuSheet()
    }

    /// The fallback: the same entries as an action sheet (a popover at the control on iPad). The sheet has no
    /// checkmarks, so the statistics entry says what it does ("Hide Statistics" while shown). Not while one is shown.
    private func presentMenuSheet() {
        guard viewIfLoaded?.window != nil, menuSheet?.presentingViewController == nil else { return }
        let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        for entry in menuEntries() {
            sheet.addAction(UIAlertAction(title: entry.sheetTitle, style: entry.destructive ? .destructive : .default) { _ in
                entry.handler()
            })
        }
        sheet.addAction(UIAlertAction(title: L("Cancel", "取消"), style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = visibleMenuControl
            popover.sourceRect = visibleMenuControl.bounds
        }
        menuSheet = sheet
        present(sheet, animated: true)
    }

    /// The session ends or the view goes away: a drag in progress keeps where it got to, an open native menu and an
    /// open sheet close. A sheet still being presented is dismissed once that transition completes.
    private func endMenuInteraction() {
        endMenuButtonDrag()
        menuButton.contextMenuInteraction?.dismissMenu()
        if let sheet = menuSheet, sheet.presentingViewController != nil, !sheet.isBeingDismissed {
            if sheet.isBeingPresented, let coordinator = sheet.transitionCoordinator {
                coordinator.animate(alongsideTransition: nil) { _ in sheet.dismiss(animated: false) }
            } else {
                sheet.dismiss(animated: false)
            }
        }
    }

    /// One entry of the full-screen menu. The native menu and the fallback sheet are both built from `menuEntries()`,
    /// so they cannot offer different choices.
    private struct MenuEntry {
        var title: String
        var sheetTitle: String
        var image: String
        var subtitle: String?
        var isOn = false
        var destructive = false
        var handler: () -> Void
    }

    private func menuEntries() -> [MenuEntry] {
        var entries = [
            MenuEntry(title: L("Show Statistics", "显示统计信息"),
                      sheetTitle: showsStatistics ? L("Hide Statistics", "隐藏统计信息") : L("Show Statistics", "显示统计信息"),
                      image: "chart.bar.xaxis", isOn: showsStatistics) { [weak self] in self?.toggleStatistics() },
        ]
        // Only when the window's shape asks for another picture size (ReceiverViewController decides). SF Symbol
        // available since iOS 13. The sheet has no subtitles, so its title carries the menu's warning.
        if fitToWindowAvailable?() == true {
            entries.append(MenuEntry(title: L("Fit to Window", "适应窗口"),
                                     sheetTitle: L("Fit to Window (Reconnects iPhone)", "适应窗口（将重新连接 iPhone）"),
                                     image: "arrow.up.left.and.arrow.down.right",
                                     subtitle: L("Reconnects the iPhone", "将重新连接 iPhone")) { [weak self] in self?.onFitToWindow?() })
        }
        entries.append(MenuEntry(title: L("Disconnect", "断开连接"), sheetTitle: L("Disconnect", "断开连接"), image: "xmark.circle",
                                 destructive: true) { [weak self] in self?.onDisconnect?() })
        return entries
    }

    private func menuElements() -> [UIMenuElement] {
        menuEntries().map { entry in
            let action = UIAction(title: entry.title, image: UIImage(systemName: entry.image),
                                  attributes: entry.destructive ? .destructive : [],
                                  state: entry.isOn ? .on : .off) { [weak self] _ in
                self?.menuReport.actionRan = true   // the menu did show: not a flash, the count restarts (`openMenu`, (c))
                entry.handler()
            }
            // Fit to Window: a new session, CarPlay and its audio stop meanwhile.
            if let subtitle = entry.subtitle { action.subtitle = subtitle }
            return action
        }
    }

    // MARK: - Menu button position (draggable arrangement)

    /// The geometry for the control's size, the view's size, its safe area and the window controls' corner.
    private func menuButtonPlacement() -> MenuButtonPlacement {
        let size = view.bounds.size
        let insets = view.safeAreaInsets
        let button = menuButtonSize()
        return MenuButtonPlacement(containerWidth: Double(size.width), containerHeight: Double(size.height),
                                   insetTop: Double(insets.top), insetLeft: Double(insets.left),
                                   insetBottom: Double(insets.bottom), insetRight: Double(insets.right),
                                   buttonWidth: Double(button.width), buttonHeight: Double(button.height),
                                   margin: Double(Self.edgeInset),
                                   rightToLeft: view.effectiveUserInterfaceLayoutDirection == .rightToLeft,
                                   keepOut: windowControlsArea(buttonHeight: button.height))
    }

    /// The control's size from its content and its own constraints (at least 44 pt, square), not its laid-out bounds:
    /// those are pixel-snapped where the control sits, so a size read from them could change with the position and
    /// the position with it, layout passes that never settle. Both constraints are held by the control, so the fitting
    /// includes them; `max` repeats them in case it does not. FloatingMenuButton has no alignment insets, so this is
    /// also the size the centre constraints align.
    private func menuButtonSize() -> CGSize {
        let fitted = floatingButton.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        let side = max(44, fitted.width, fitted.height)
        return CGSize(width: side, height: side)
    }

    /// iPadOS 26 windowing: the top corner taken by the window controls (close / minimise / tile) of a windowed app,
    /// in `view`'s coordinates, which the control is kept out of (`MenuButtonPlacement.keepOut`: only there, the rest
    /// of the safe area stays free); nil before iOS 26 and without the controls. From the corner-adapted safe-area
    /// insets (UIKit `edgeInsets(for: .safeArea(cornerAdaptation:))`, iOS 26 SDK): the horizontal adaptation moves the
    /// side edge past the controls (the corner's width; whichever side moved, so also right-to-left), the vertical one
    /// moves the top edge below them (the corner's height). If only the side edge moved, the height is the safe area's
    /// top plus one button and the margin (a guess at the controls' band). Outside a window both equal the safe area.
    private func windowControlsArea(buttonHeight: CGFloat) -> MenuButtonPlacement.Rect? {
        guard #available(iOS 26.0, *) else { return nil }
        let safe = view.safeAreaInsets
        let side = view.edgeInsets(for: .safeArea(cornerAdaptation: .horizontal))
        let below = view.edgeInsets(for: .safeArea(cornerAdaptation: .vertical)).top
        let height = Double(below > safe.top ? below : safe.top + buttonHeight + Self.edgeInset)
        if side.left > safe.left {
            return MenuButtonPlacement.Rect(x: 0, y: 0, width: Double(side.left), height: height)
        }
        if side.right > safe.right {
            return MenuButtonPlacement.Rect(x: Double(view.bounds.width - side.right), y: 0, width: Double(side.right),
                                            height: height)
        }
        return nil
    }

    /// Writes the anchor's centre into the two constants, only where a value really changes: this runs in every layout
    /// pass and a written constant asks for another one (which then writes nothing).
    private func applyMenuButtonPosition() {
        guard let constraints = menuButtonCenter else { return }
        let center = menuButtonPlacement().center(for: menuButtonAnchor)
        let x = CGFloat(center.x), y = CGFloat(center.y)
        if abs(constraints.x.constant - x) > Self.positionTolerance { constraints.x.constant = x }
        if abs(constraints.y.constant - y) > Self.positionTolerance { constraints.y.constant = y }
    }

    /// The control follows the finger (clamped to the free area) and stays where it is dropped; the anchor is stored
    /// when the drag ends. The grab point stays under the finger.
    private func dragMenuButton(_ phase: FloatingMenuButton.DragPhase, finger: CGPoint) {
        guard let constraints = menuButtonCenter else { return }
        switch phase {
        case .began:
            menuButtonGrabOffset = CGPoint(x: constraints.x.constant - finger.x, y: constraints.y.constant - finger.y)
        case .changed:
            guard let offset = menuButtonGrabOffset else { return }
            let proposed = MenuButtonPlacement.Point(x: Double(finger.x + offset.x), y: Double(finger.y + offset.y))
            menuButtonAnchor = menuButtonPlacement().anchor(forCenter: proposed, keeping: menuButtonAnchor)
            applyMenuButtonPosition()
        case .ended:
            endMenuButtonDrag()
        }
    }

    private func endMenuButtonDrag() {
        guard menuButtonGrabOffset != nil else { return }
        menuButtonGrabOffset = nil
        menuButtonAnchor.save(to: UserDefaults.standard)
    }

    /// VoiceOver's "Reset Position": back to the top-trailing corner (the stored value is removed).
    private func resetMenuButtonPosition() {
        menuButtonAnchor = .standard
        menuButtonAnchor.save(to: UserDefaults.standard)
        applyMenuButtonPosition()
        CardStyle.animate { self.view.layoutIfNeeded() }
        UIAccessibility.post(notification: .layoutChanged, argument: floatingButton)
    }

    // MARK: - Waiting overlay (Fit to Window's fast path)

    /// Called from viewDidLoad, after `waitingOverlay` was added to `view` (`addSubviews`); the indicator is added to the
    /// overlay before any constraint refers to it, so every constraint joins views already in one hierarchy.
    private func setUpWaitingOverlay() {
        waitingOverlay.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        waitingOverlay.isUserInteractionEnabled = true   // swallows touches: none reaches the picture while waiting
        waitingOverlay.isAccessibilityElement = true
        waitingOverlay.accessibilityLabel = L("Fitting the picture to the window", "正在让画面适应窗口")
        waitingIndicator.color = .white
        waitingIndicator.hidesWhenStopped = false   // shown / hidden with the overlay
        waitingIndicator.translatesAutoresizingMaskIntoConstraints = false
        waitingOverlay.addSubview(waitingIndicator)
        NSLayoutConstraint.activate([
            waitingOverlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            waitingOverlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            waitingOverlay.topAnchor.constraint(equalTo: view.topAnchor),
            waitingOverlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            waitingIndicator.centerXAnchor.constraint(equalTo: waitingOverlay.centerXAnchor),
            waitingIndicator.centerYAnchor.constraint(equalTo: waitingOverlay.centerYAnchor),
        ])
        applyWaitingForPicture()
    }

    /// Fit to Window's fast path: true when the old AirPlay session ends (the surface keeps its last frame), false at
    /// the new session's first frame. Only toggles `isHidden` and the spinner; may be called before the view loads.
    func setWaitingForPicture(_ waiting: Bool) {
        guard waiting != isWaitingForPicture else { return }
        isWaitingForPicture = waiting
        applyWaitingForPicture()
    }

    private func applyWaitingForPicture() {
        guard isViewLoaded else { return }   // viewDidLoad applies it
        waitingOverlay.isHidden = !isWaitingForPicture
        if isWaitingForPicture { waitingIndicator.startAnimating() } else { waitingIndicator.stopAnimating() }
    }

    // MARK: - Statistics

    private func setUpStatisticsPanel() {
        statsPanel.isUserInteractionEnabled = false   // read-only: CarPlay below stays usable
        statsPanel.isHidden = true
        statsPanel.alpha = 0
        statsGrid.axis = .vertical
        statsGrid.spacing = 8
        for (index, title) in Self.rowTitles.enumerated() {
            let titleLabel = CardStyle.label(.subheadline, color: .secondaryLabel, lines: 1)
            titleLabel.text = title
            // Titles hug their text and are never squeezed; the value takes the rest of the row.
            titleLabel.setContentHuggingPriority(.required, for: .horizontal)
            titleLabel.setContentCompressionResistancePriority(UILayoutPriority(999), for: .horizontal)
            let valueLabel = UILabel()
            valueLabel.font = BridgeFonts.monospacedDigits(.subheadline)
            valueLabel.adjustsFontForContentSizeCategory = true
            valueLabel.textColor = .label
            valueLabel.textAlignment = .right
            valueLabel.numberOfLines = 1
            valueLabel.lineBreakMode = .byTruncatingMiddle   // only when the panel is at its maximum width
            valueLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
            valueLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            let row = UIStackView(arrangedSubviews: [titleLabel, valueLabel])
            row.spacing = 20
            row.alignment = .firstBaseline
            row.isAccessibilityElement = true
            row.accessibilityLabel = title
            statsGrid.addArrangedSubview(row)
            statsRows.append((row, titleLabel, valueLabel))
            // The trend: a block of its own under the Bandwidth row, as wide as the rows (the grid fills its width; the
            // trend adds no width of its own), the grid's spacing above and below, and read by VoiceOver between the
            // Bandwidth and Dropped rows (the stack's order). Not in `statsRows`: the rows' indices stay as they were.
            if index == Self.bandwidthRow { statsGrid.addArrangedSubview(bandwidthTrend) }
        }
        let heading = CardStyle.label(.headline, lines: 1)
        heading.text = L("Statistics", "统计信息")
        heading.accessibilityTraits = .header
        let stack = UIStackView(arrangedSubviews: [heading, statsGrid])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        statsPanel.contentView.addSubview(stack)   // into contentView, never into the effect view itself
        let safe = view.safeAreaLayoutGuide
        // The fixed button: the panel's trailing edge stays left of it. The draggable control can be
        // anywhere, also over the panel (where it stays on top and usable), so the limit is the safe area's edge.
        let trailingLimit = menuButtonIsDraggable ? safe.trailingAnchor : menuButton.leadingAnchor
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: statsPanel.contentView.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: statsPanel.contentView.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: statsPanel.contentView.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: statsPanel.contentView.bottomAnchor, constant: -14),
            // Top-left corner, inside the safe area, never past `trailingLimit`, never off the bottom edge.
            statsPanel.topAnchor.constraint(equalTo: safe.topAnchor, constant: Self.edgeInset),
            statsPanel.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: Self.edgeInset),
            statsPanel.trailingAnchor.constraint(lessThanOrEqualTo: trailingLimit, constant: -Self.edgeInset),
            statsPanel.bottomAnchor.constraint(lessThanOrEqualTo: safe.bottomAnchor, constant: -Self.edgeInset),
            // As wide as the content (the stack's fitting width), between a minimum and half the screen.
            statsPanel.widthAnchor.constraint(lessThanOrEqualTo: safe.widthAnchor, multiplier: 0.5),
            statsPanelMinimumWidth,
        ])
        avoidWindowControls()
        updateStatisticsLayout()
    }

    /// iPadOS 26 windowing: in a window (not full screen) the window controls (close / minimise / tile) sit in the
    /// top-left corner, where the panel is. The corner-adapted safe-area guide (UIKit `layoutGuide(for:
    /// .safeArea(cornerAdaptation: .horizontal))`, iOS 26 SDK; verified in the SDK's UIKit interface) has its leading
    /// edge moved past them, so the panel's leading edge stays at least `edgeInset` beyond it (only if the guide belongs
    /// to `view`). Without window controls the panel keeps its old place (safe area + `edgeInset`). Earlier systems:
    /// exactly the old place (required).
    /// Legal in viewDidLoad: the guide belongs to `view` (UIKit adds it there; its frame follows once the view is in a
    /// window) and the panel is already a subview of `view`.
    private func avoidWindowControls() {
        let usual = statsPanel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: Self.edgeInset)
        guard #available(iOS 26.0, *) else {
            usual.isActive = true
            return
        }
        let clear = view.layoutGuide(for: .safeArea(cornerAdaptation: .horizontal))
        // Above the minimum width (.defaultHigh): the place wins; it only yields where the window controls force it.
        usual.priority = UILayoutPriority(UILayoutPriority.defaultHigh.rawValue + 10)
        var constraints = [usual]
        if clear.owningView === view {
            constraints.append(statsPanel.leadingAnchor.constraint(greaterThanOrEqualTo: clear.leadingAnchor, constant: Self.edgeInset))
        }
        NSLayoutConstraint.activate(constraints)
    }

    /// 300 pt at the default text size, scaled with Dynamic Type (`updateStatisticsLayout`); yields to the maximum.
    private lazy var statsPanelMinimumWidth: NSLayoutConstraint = {
        let minimum = statsPanel.widthAnchor.constraint(greaterThanOrEqualToConstant: 300)
        minimum.priority = .defaultHigh
        return minimum
    }()

    /// Rows side by side (title | value) normally; stacked at accessibility text sizes, where values may wrap.
    private func updateStatisticsLayout() {
        statsPanelMinimumWidth.constant = UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: 300, compatibleWith: traitCollection)
        let accessibility = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        for (row, title, value) in statsRows {
            row.axis = accessibility ? .vertical : .horizontal
            row.alignment = accessibility ? .leading : .firstBaseline
            row.spacing = accessibility ? 2 : 20
            value.textAlignment = accessibility ? .natural : .right
            value.numberOfLines = accessibility ? 0 : 1
            // Stacked rows: a title wider than the panel's maximum (half the screen) wraps instead of being a required
            // width that conflicts with that maximum (unsatisfiable constraints, broken arbitrarily at run time).
            title.numberOfLines = accessibility ? 0 : 1
            title.setContentCompressionResistancePriority(accessibility ? .defaultHigh : UILayoutPriority(999), for: .horizontal)
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            updateStatisticsLayout()
        }
    }

    private func toggleStatistics() {
        showsStatistics.toggle()
        let shown = showsStatistics
        statsTimer?.invalidate()
        statsTimer = nil
        if shown {
            updateStatistics()
            // Stops itself once this controller is gone (a host that removes it without the disappear callbacks).
            statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                self.updateStatistics()
            }
            statsPanel.isHidden = false
        }
        CardStyle.animate { self.statsPanel.alpha = shown ? 1 : 0 }
        if !shown {
            if UIAccessibility.isReduceMotionEnabled {
                statsPanel.isHidden = true
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self, !self.showsStatistics else { return }
                    self.statsPanel.isHidden = true
                }
            }
        }
        UIAccessibility.post(notification: .layoutChanged, argument: shown ? statsPanel : visibleMenuControl)
    }

    private func updateStatistics() {
        guard let s = statisticsProvider?() else { return }
        let fps = s.framesPerSecond.map { String(format: " · %.0f fps", $0) } ?? ""
        let video = L("\(s.framesDelivered) frames", "\(s.framesDelivered) 帧") + fps
        let audio = s.audio.map { health in
            L("\(health.queuedMilliseconds) ms buffer · \(health.underruns) underrun\(health.underruns == 1 ? "" : "s")",
              "缓冲 \(health.queuedMilliseconds) ms · \(health.underruns) 次欠载")
        } ?? "—"
        let gap = s.requestGap.map { gap in
            L("last \(StatisticsFormat.seconds(gap.last)) · max \(StatisticsFormat.seconds(gap.max))",
              "最近 \(StatisticsFormat.seconds(gap.last)) · 最长 \(StatisticsFormat.seconds(gap.max))")
        } ?? "—"
        let bandwidth: String
        if let v = s.videoBitsPerSecond.map(StatisticsFormat.bitRate) {
            let a = StatisticsFormat.bitRate(s.audioBitsPerSecond ?? 0) // always shown: the row keeps its width
            bandwidth = L("video \(v) · audio \(a)", "视频 \(v) · 音频 \(a)")
        } else {
            bandwidth = "—"
        }
        let values = [
            s.duration.map(StatisticsFormat.duration) ?? "—",
            s.picture,
            video,
            bandwidth,
            "\(s.droppedFrames)" + (s.decoderFlushes > 0 ? L(" · \(s.decoderFlushes) flushes", " · 清空解码器 \(s.decoderFlushes) 次") : ""),
            "\(s.keyframeRequests)",
            audio,
            gap,
            s.bridge,
            s.bluetooth,
        ]
        for (index, value) in values.enumerated() where index < statsRows.count {
            let entry = statsRows[index]
            if entry.value.text != value { entry.value.text = value }
            entry.row.accessibilityValue = value
        }
        bandwidthTrend.update(s.bandwidthHistory)
    }
}
