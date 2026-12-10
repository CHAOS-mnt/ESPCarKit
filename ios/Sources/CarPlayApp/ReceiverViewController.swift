import UIKit
import AppLocalization   // ESPCarKit: interface language (docs/IOS_ARCHITECTURE.md §9c)
import VideoToolbox   // ESPCarKit: VTIsHardwareDecodeSupported (H.265 option)
import TDSCarKitCore
import DeviceModel
import WirelessCarPlay   // ESPCarKit: FastRefitMachine (Fit to Window's fast path)

// ESPCarKit: single-mode iPad receiver. Removed 2026-12-08 because this project does not use them (the upstream
// source stays available at the pinned commit, see THIRD_PARTY_NOTICES.md): the iPhone modes ("This iPhone" /
// "Send to iPad": mode control, role cards, receiver picker, same-device transport, `--test-local-transport`), the
// browser display (LocalWebDisplay and its standby switch / link), the experimental "Bluetooth setup" switch
// (BLEBootstrap), Wi-Fi name detection (NEHotspotNetwork / CoreLocation), the hidden Wi-Fi channel field and the
// welcome sheet. Stored settings only those features read (connectionMode, sendToReceiver, browserStandby,
// hasSeenWelcomeV2, wifiChannel) are no longer read.
//
// ESPCarKit, 2026-12-08 UI redesign: the Display tab is now `DevicesViewController` (an ESP32 card and one card per
// iPhone); its Connect / Cancel call `connect(_:)` / `stop()` here, which keep the receiver start / stop code of the
// former "Start CarPlay display" button. The inline video preview, the Start button, the "Show CarPlay full screen"
// button, the status / help texts of the Display tab and the nav-bar "ESP32 Bridge" button are gone; the first video
// frame shows the picture full screen at once (`FullscreenSessionViewController`, which re-hosts the same
// `H264Surface`). Setup and Activity were redesigned later (see the last note above the class).
//
// ESPCarKit, tab bar: the hand-built bottom tab strip was replaced by a real `UITabBarController` (same titles and
// SF Symbols); the Display page is `DevicesViewController`; Setup and Activity were plain pages hosting the unchanged
// scroll views until their redesign (see the last note above the class).
//
// Container structure: this controller is the WINDOW'S ROOT (no
// UINavigationController around it any more) and hosts the tab bar controller as a child filling its view; every tab
// has its own UINavigationController (the Display tab: title "ESPCarKit"). So the tab bar controller
// is not nested in a navigation controller and gets the system's own treatment (iPadOS 18+ / 26: the floating tab bar,
// Liquid Glass — both also need the iOS 26 SDK stamp, see ios/Package.swift). The tab bar controller is not the
// window's root itself because the full-screen picture must cover everything and the status bar / home indicator
// answers must come from the session state: as the root, this controller is the one UIKit asks for
// `prefersStatusBarHidden` / `prefersHomeIndicatorAutoHidden` — it does not delegate them to children (orientation:
// not restricted, see the orientation note above `showFullscreen`) — and the full screen is a child
// view controller added over this view (no modal presentation that
// could collide with a sheet or alert being shown when the first frame arrives). While full screen, the tab bar
// controller's whole view is hidden.
//
// ESPCarKit, 2026-12-09: the ESP32 hotspot mode (Connect reading the bridge's Wi-Fi first and inviting the iPhone
// to the bridge's access point) was removed with the feature; Connect always uses the Wi-Fi from the Setup tab.
//
// ESPCarKit, picture options (2026-12-09; docs/IOS_ARCHITECTURE.md §9b): a "Picture" group — resolution (long
// side), aspect ratio (adaptive / fixed), frame rate and video codec — stored as one value (`PictureSettings`),
// applied at the next Connect by `configureDisplay`, locked while a session runs. The default is 1920, adaptive,
// 60 fps, H.265 (2026-12-10; `PictureSettings.standard`); the baseline 1280, adaptive, 30 fps, H.264 gives exactly
// upstream's picture sizes and display entry when the window fills the screen. Adaptive follows the app's window (on
// an iPhone its safe area, 2026-12-11; `pictureAreaSize`), so the window's shape decides landscape or portrait too;
// only the fixed ratios decide it themselves (9:16 and 3:4 are portrait), and the "Picture:" line follows window
// resizes, rotations and safe-area changes (`viewDidLayoutSubviews`, `viewSafeAreaInsetsDidChange`).
//
// ESPCarKit, Fit to Window (2026-12-09; docs/IOS_ARCHITECTURE.md §9b.6): when the window's
// current shape would give another Adaptive picture size than the running session negotiated, the full-screen menu
// offers "Fit to Window" (`fitToWindow()`). Nothing reconnects by itself. It first tries
// a fast path — end only the AirPlay session, listen again with the new size, invite the phone again over the
// Bluetooth / iAP2 link that now stays up during CarPlay (`startFastRefit`) — and falls back once to
// Disconnect + Connect on the same iPhone (`fullReconnect`).
//
// ESPCarKit, Setup / Activity redesign (2026-12-09; docs/IOS_ARCHITECTURE.md §9a): the
// Setup tab is `SetupViewController` (an inset-grouped list; it owns the Setup controls, loads their stored values and
// saves them — the same keys, at the same moments — and reports the network name edits), the Activity tab is
// `ActivityViewController` (a timeline of `DiagnosticLog`). This controller kept the session orchestration: Connect
// reads `setup.entries`, validates exactly as before, calls `setup.saveForConnect` (the former `saveSettings`) and,
// for missing or invalid Wi-Fi details, `revealSettings(focus:problem:)`; `setEditing` locks the Setup tab
// (`setup.isLocked`); the picture size and "Fit to Window" read the picture options from it. Its own log buffer
// (`lines`, 200 lines) and the text view are gone: `log` writes to `DiagnosticLog` as before, which Activity shows.
final class ReceiverViewController: UIViewController, UITabBarControllerDelegate {
    private let receiver = NativeReceiver()
    // ESPCarKit: Display / Setup / Activity in a UITabBarController (child of this controller).
    private let tabs = UITabBarController()
    private var activeTab: Int { tabs.selectedIndex }
    /// H.265 is offered only when this device decodes it in hardware (all iPads with an A9 or later chip).
    private let hevcDecodeSupported = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
    private lazy var setup = SetupViewController(hevcDecodeSupported: hevcDecodeSupported)
    private let activity = ActivityViewController()
    /// This iPad's IPv4 address for the receiver (the former IP field's value: set when the app starts, returns to the
    /// foreground and at every Connect; shown read-only on the Setup tab).
    private var receiverAddress: String? {
        didSet { setup.receiverAddress = receiverAddress }
    }
    /// What the running session asked for, and the codec that arrived (full-screen statistics).
    private var sessionPicture: (size: PictureSize, maxFPS: Int)?
    private var sessionCodec: VideoStreamCodec?
    /// ESPCarKit: the picture check of the running Connect (`recordedSessionReported`): its Resolution tier and
    /// whether H.265 was requested (set at Connect), whether any video access unit arrived in this Connect (any of its
    /// AirPlay sessions, Fit to Window's included: set in `onVideo` for every unit not dropped as the old session's,
    /// parameter-set-only units too, and kept across the fast refit), and the iPhone's quick ends without video so far
    /// (a bare close is refused only as the second quick close before any video in this Connect).
    private var sessionLongSide = PictureSettings.baseline.longSide   // not consulted before the first Connect (running is false)
    private var sessionRequestsHEVC = false
    private var videoSeenThisConnect = false
    private var quickEndsWithoutVideo = 0
    // ESPCarKit: ESP32 bridge invitation (always on); it needs the Wi-Fi details too.
    private let bridgeCoordinator = WirelessBridgeCoordinator()
    // ESPCarKit: the added iPhones (owned by the coordinator, which also runs their queued bond deletions) and the
    // Display tab built on them.
    private var phoneStore: PhoneStore { bridgeCoordinator.phoneStore }
    private lazy var devices = DevicesViewController(coordinator: bridgeCoordinator, phoneStore: phoneStore)
    private let videoSurface = H264Surface()
    private var fullscreen: FullscreenSessionViewController?
    override var prefersStatusBarHidden: Bool { fullscreen != nil }
    override var prefersHomeIndicatorAutoHidden: Bool { fullscreen != nil }
    private var displayedVideo = false
    /// ESPCarKit: full screen was shown during the current session (stop() then returns to the Display tab).
    private var shownFullscreenThisSession = false
    private var identity: AccessoryIdentity?
    private var running = false
    // ESPCarKit: the phone Connect was tapped on, and the full-screen statistics.
    private var sessionPhoneID: UUID?
    private var firstFrameAt: Date?
    private var videoBaseline = VideoPipelineCounters.Snapshot()
    private var frameRate = FrameRateMeter()
    private var byteBaseline = MediaByteCounters.Snapshot() // ESPCarKit: bandwidth statistics
    private var videoByteRate = FrameRateMeter() // a meter over cumulative bytes: bytes per second
    private var audioByteRate = FrameRateMeter()
    /// ESPCarKit: the session sampler (`startStatisticsSampling`): feeds the three meters and the bandwidth trend
    /// once a second from the session's start to its end, whether or not the statistics panel is shown; the panel only
    /// reads the latest results below.
    private var statisticsSampler: Timer?
    private var sampledFrameRate: Double?
    private var sampledVideoBits: Double?
    private var sampledAudioBits: Double?
    private var bandwidthHistory = BandwidthHistory()
    private var lastAudioHealth: AudioHealth?
    private static var identityProblem: String {
        L("The accessory identity files are missing or invalid. Add certificate.p7b, leaf.cer "
          + "and private.x963 to this app's Documents/Identity folder (Files app), then come back to the app.",
          "配件身份文件缺失或无效。请将 certificate.p7b、leaf.cer 和 private.x963 添加到此 App 的 Documents/Identity "
          + "文件夹（“文件” App），然后回到此 App。")
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !running { updateControls() }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        receiverAddress = ReceiverConfiguration.localIPv4Addresses().first
        // ESPCarKit: Display / Setup / Activity in a UITabBarController (child of this controller, filling its
        // view; see the note at the top of the class). Same titles and SF Symbols as the former hand-built strip.
        let tabSymbols = ["car.side", "slider.horizontal.3", "waveform.path"]
        let pages: [UIViewController] = [devices, setup, activity]
        for (index, page) in pages.enumerated() {
            page.tabBarItem = UITabBarItem(title: Self.tabTitles[index], image: UIImage(systemName: tabSymbols[index]), tag: index)
        }
        devices.onConnect = { [weak self] phone in self?.connect(phone) }
        devices.onCancel = { [weak self] in self?.stop() }
        // Setup: its "Picture:" line uses this controller's picture size (the window is this controller's view);
        // network name edits update the Display tab's network note (as before).
        setup.pictureSize = { [weak self] in
            self?.pictureSize() ?? PictureSizing.size(longSide: PictureSettings.standard.longSide, aspect: .adaptive,
                                                      windowWidth: 0, windowHeight: 0)
        }
        setup.onNetworkNameChanged = { [weak self] in self?.refreshNetworkSummary() }
        setup.onPictureProblemCleared = { [weak self] in self?.pictureProblemCleared() }   // the card drops the refusal
        // Each tab in its own navigation controller (the title bar it had before, now per tab). Display keeps the
        // app's name; Setup and Activity title themselves ("Setup", "Activity").
        devices.navigationItem.title = "ESPCarKit"
        tabs.viewControllers = pages.map { page in
            let navigation = UINavigationController(rootViewController: page)
            navigation.tabBarItem = page.tabBarItem
            return navigation
        }
        if #unavailable(iOS 26.0) {
            // Before iOS 26: the same opaque bar on every tab. (By default it is transparent while the content does not
            // scroll under it, which the Display tab never does — so only Setup's bar would have a background.)
            // On iOS 26 the system's glass tab bar is left alone.
            let appearance = UITabBarAppearance()
            appearance.configureWithDefaultBackground()
            tabs.tabBar.standardAppearance = appearance
            tabs.tabBar.scrollEdgeAppearance = appearance
        }
        tabs.delegate = self
        addChild(tabs)
        tabs.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(tabs.view)
        NSLayoutConstraint.activate([
            tabs.view.topAnchor.constraint(equalTo: view.topAnchor),
            tabs.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tabs.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tabs.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        tabs.didMove(toParent: self)
        selectTab(0)
        // ESPCarKit: receiver lines tagged RTSP / MEDIA; diagnostics hooks feed the bridge screens.
        receiver.onLog = { [weak self] in self?.log($0, module: .rtsp) }
        receiver.onMediaLog = { [weak self] line in
            self?.log(line, module: .media)
            self?.noteAudioHealth(line) // ESPCarKit: full-screen statistics read the existing "Audio health" line
        }
        receiver.onBonjourState = { [weak self] in self?.bridgeCoordinator.receiverBonjourChanged($0) }
        receiver.onControlClosed = { [weak self] reachedRecord in
            guard let self else { return }
            self.bridgeCoordinator.receiverControlClosed(reachedRecord: reachedRecord) // ESPCarKit: reachedRecord
            if self.fastRefit != nil {   // ESPCarKit: Fit to Window's fast path
                let remaining = self.bridgeCoordinator.receiverDiagnostics.controlConnections
                self.driveFastRefit { $0.controlClosed(remaining: remaining, now: $1) }
            }
        }
        receiver.onMediaState = { [weak self] in self?.bridgeCoordinator.receiverMediaStateChanged($0) }
        receiver.onDisableBluetooth = { [weak self] in self?.bridgeCoordinator.receiverPhoneRequestedBluetoothOff() } // ESPCarKit
        receiver.onRecordedSessionReport = { [weak self] in self?.recordedSessionReported($0) } // ESPCarKit: picture check
        receiver.onControlConnected = { [weak self] in
            guard let self else { return }
            self.bridgeCoordinator.receiverControlConnected() // ESPCarKit
            if let machine = self.fastRefit, machine.stage == .restartingReceiver || machine.stage == .waitingForControlConnection {
                self.logFastRefit("RTSP control connection from the iPhone")
                self.driveFastRefit { $0.controlConnected(now: $1) }
            }
        }
        receiver.onVideo = { [weak self] data in
            guard let self, self.running else { return }
            // ESPCarKit: Fit to Window's fast path — access units the old session queued before the receiver
            // stopped are dropped (never shown, not counted).
            if self.fastRefit?.dropsVideo == true { return }
            self.videoSeenThisConnect = true // ESPCarKit: picture check (also when the unit cannot be shown)
            self.bridgeCoordinator.receiverVideoFrame() // ESPCarKit
            do {
                try self.videoSurface.enqueue(accessUnit: data)
                if !self.displayedVideo {
                    self.displayedVideo = true
                    self.firstFrameAt = Date()
                    if let id = self.sessionPhoneID { self.phoneStore.markConnected(id: id) }
                    self.log("Video data delivered to the native display layer")
                    // ESPCarKit: as before the redesign, full screen only after the first access unit was enqueued
                    // successfully. (No inline preview any more, so on every idiom, not only iPad.)
                    self.showFullscreen()
                }
                // ESPCarKit: Fit to Window's fast path ends (waiting overlay off) on the new session's first real
                // picture, not on its parameter-set-only VideoConfig record nor on pictures dropped while the surface
                // waits for the first keyframe (`hasPicture`). A no-op once the machine has finished.
                if self.fastRefit != nil, self.videoSurface.hasPicture { self.driveFastRefit { $0.videoFrame(now: $1) } }
            } catch { self.log("Video display error: \(error)") }
        }
        videoSurface.onLog = { [weak self] in self?.log($0) }
        // ESPCarKit: H.264 / H.265 from the stream's VideoConfig record, before its parameter sets (same main
        // queue order); the surface decodes whatever arrives, whatever was offered.
        receiver.onVideoCodec = { [weak self] codec in
            guard let self, self.running, self.fastRefit?.dropsVideo != true else { return }
            self.sessionCodec = codec
            self.videoSurface.codec = codec
        }
        // ESPCarKit: video robustness — keyframe requests, shared counters, and the session-ended overlay
        // (a control connection that delivered video closed while the receiver keeps running).
        videoSurface.counters = receiver.videoCounters
        videoSurface.onKeyframeNeeded = { [weak self] in self?.receiver.requestKeyFrame(reason: $0) }
        videoSurface.onRequestUI = { [weak self] in self?.receiver.requestUI(reason: $0) } // ESPCarKit: keyframe-wait fallback
        // ESPCarKit: fired only for the session that most recently delivered video (NativeReceiver.videoSessionID),
        // so a stale session ending after a newer one took over does not dim the live picture.
        receiver.onVideoSessionEnded = { [weak self] in
            guard let self, self.running, self.displayedVideo else { return }
            self.videoSurface.showSessionEnded(L("Reconnecting to iPhone…", "正在重新连接 iPhone…"))
            self.log("CarPlay session ended; last frame dimmed until the next session's first keyframe")
        }
        videoSurface.onTouch = { [weak self] point, down in
            // ESPCarKit: none while Fit to Window's fast path waits for the new picture (its overlay is up): the old
            // session is gone and the new size applies from the new session's first frame.
            guard let self, self.fastRefit == nil else { return }
            self.receiver.touch(x: UInt16(clamping: Int(point.x)), y: UInt16(clamping: Int(point.y)), down: down)
        }
        receiver.onFailure = { [weak self] in
            guard let self else { return }
            // ESPCarKit: during Fit to Window's fast path a receiver failure falls back to the full reconnect.
            if self.fastRefit?.isActive == true {
                self.driveFastRefit { $0.receiverFailed(now: $1) }
            } else {
                self.stop()
            }
        }
        loadIdentity()
        setup.loadSavedPassword()   // ESPCarKit: was loadWiFiPassword() (Keychain read at launch)
        // ESPCarKit: the bridge's auto-connect targets the phone used last (the phone list replaced the stored
        // single phone address; nothing is migrated).
        if let phone = phoneStore.selected { bridgeCoordinator.selectPhone(phone.bdAddr, name: phone.name) }
        updateControls()
        #if targetEnvironment(macCatalyst)
        log("Running the native UIKit target on Mac Catalyst; no external receiver process")
        #elseif targetEnvironment(simulator)
        log("Simulator: Bluetooth hardware connections are not validated here")
        #else
        log("Running native iPad/iPhone target")
        #endif
        // ESPCarKit: the interface language changed in Setup (AppLanguageSettings.choose).
        NotificationCenter.default.addObserver(self, selector: #selector(languageChanged), name: .appLanguageDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(foregrounded), name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(backgrounded), name: UIApplication.didEnterBackgroundNotification, object: nil)
        // ESPCarKit: the bridge link is kept while the app is active (launch, return from the background).
        NotificationCenter.default.addObserver(self, selector: #selector(becameActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        if UIApplication.shared.applicationState == .active { becameActive() }
    }
    /// ESPCarKit: the tab titles in the interface language (the SF Symbols are set once in viewDidLoad).
    private static var tabTitles: [String] { [L("Display", "设备"), L("Setup", "设置"), L("Activity", "日志")] }

    /// ESPCarKit: the interface language changed (docs/IOS_ARCHITECTURE.md §9c). The tab titles are set again, the
    /// three root pages show every text again, and the Display tab's network note and setup banner are made again
    /// (the Picture row only when no session runs: it is recomputed from the window then). "ESPCarKit" (the Display
    /// tab's navigation title) is the app's name and stays.
    ///
    /// The `popToRootViewController` below is a defensive no-op today: the ESP32 screen and the pairing page are
    /// presented modally by `DevicesViewController.presentBridgeScreen`, and the Diagnostics / log pages are pushed on
    /// that modal's own navigation stack, so the three tabs' stacks never hold a sub-page. A modal covers the tab bar,
    /// so the language (Setup tab) cannot be changed while one is open.
    @objc private func languageChanged() {
        let navigations = tabs.viewControllers ?? []
        for (index, navigation) in navigations.enumerated() {
            if index < Self.tabTitles.count { navigation.tabBarItem.title = Self.tabTitles[index] }
            if index != tabs.selectedIndex { (navigation as? UINavigationController)?.popToRootViewController(animated: false) }
        }
        let pages: [LanguageRefreshing] = [devices, setup, activity]
        for page in pages { page.applyLanguage() }
        if !running {
            updateControls()
        } else {
            // A session is running: leave the Picture row alone, make only the texts that are language-dependent.
            refreshNetworkSummary()
            devices.setupProblem = identity == nil ? Self.identityProblem : nil
        }
    }

    /// ESPCarKit: the area the full-screen picture will fill, whose shape Adaptive follows (it followed
    /// the screen before, so a resized iPadOS 26 window still got the screen's shape). This controller is the window's
    /// root and its view fills the window; the full-screen controller's view is pinned to this view's edges, so the
    /// two have the same bounds and safe area.
    /// - iPad: the surface is pinned to the view's edges too (the picture is drawn under the status bar / home
    ///   indicator), so the area is `view.bounds` itself, safe-area insets included. Full screen, it is the screen's
    ///   bounds (same ratio as before).
    /// - Any other device (ESPCarKit, 2026-12-11): the surface is pinned to the safe area
    ///   (`FullscreenSessionViewController.pictureFillsSafeAreaOnly`), so the area is `view.bounds` without
    ///   `safeAreaInsets`. On a Face ID iPhone the sensor housing and the rounded corners sit on the screen edges where
    ///   CarPlay draws its dock / status bar and touch targets, and the bottom edge is the home gesture area; outside
    ///   the safe area the full-screen view's black background shows.
    private var pictureAreaSize: CGSize {
        guard FullscreenSessionViewController.pictureFillsSafeAreaOnly else { return view.bounds.size }
        return view.bounds.inset(by: view.safeAreaInsets).size
    }
    /// ESPCarKit: the picture size for the current Setup choices and window (the long side was fixed at 1280 and
    /// the aspect always followed the screen; `PictureSettings.baseline` in a full-screen window gives exactly that,
    /// PictureSettingsTests). The fixed 9:16 and 3:4 ratios are the portrait ones.
    private func pictureSize() -> PictureSize {
        let area = pictureAreaSize
        let entries = setup.entries
        return PictureSizing.size(longSide: entries.picture.longSide, aspect: entries.picture.aspect,
                                  windowWidth: Double(area.width), windowHeight: Double(area.height))
    }
    /// ESPCarKit: the picture area (`pictureAreaSize`) the Setup tab's "Picture:" line was last computed for.
    private var pictureSummaryAreaSize: CGSize = .zero
    /// ESPCarKit: window resized (iPadOS 26 windows, Split View, Stage Manager), rotated or its safe area changed:
    /// refresh the "Picture:" line so it shows what the next Connect negotiates. Only when the picture area changed;
    /// the Setup tab only reconfigures one list row, on the next main-queue turn and only when its text changed, so
    /// this cannot loop. A running session keeps its negotiated size (the surface letterboxes and maps touches
    /// through the aspect-fit rect of its current bounds, `H264Surface.send`); its full-screen menu then offers Fit to
    /// Window (`fitToWindowSize()`, evaluated when the menu opens).
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        refreshPictureSummaryIfAreaChanged()
    }
    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        refreshPictureSummaryIfAreaChanged()
    }
    private func refreshPictureSummaryIfAreaChanged() {
        guard !running, pictureAreaSize != pictureSummaryAreaSize else { return }
        refreshPictureSummary()
    }
    private func configureDisplay(_ config: inout ReceiverConfiguration) {
        let size = pictureSize()
        let entries = setup.entries
        config.rightHandDrive = entries.rightHandDrive
        config.width = size.width
        config.height = size.height
        config.maxFPS = entries.picture.maxFPS      // ESPCarKit: was the constant 30 in CarPlayInfo
        config.requestHEVC = setup.requestsHEVC     // ESPCarKit: H.265 only when chosen and decodable here
    }

    /// Recomputes the Setup tab's Picture: line for the current window.
    private func refreshPictureSummary() {
        pictureSummaryAreaSize = pictureAreaSize
        setup.refreshPictureSummary()
    }

    /// ESPCarKit: programmatic tab change (`selectedIndex`; the delegate is not called for it, so the same follow-up
    /// as for a tap runs here).
    private func selectTab(_ index: Int) {
        view.endEditing(true)
        if tabs.selectedIndex != index { tabs.selectedIndex = index }
        tabChanged()
    }
    /// What a tab change does besides showing the page (the tab bar controller shows / hides the pages itself).
    private func tabChanged() {
        devices.setVisible(activeTab == 0 && fullscreen == nil)
        activity.setVisible(activeTab == 2 && fullscreen == nil)
    }
    func tabBarController(_ tabBarController: UITabBarController, shouldSelect viewController: UIViewController) -> Bool {
        view.endEditing(true)
        return true
    }
    func tabBarController(_ tabBarController: UITabBarController, didSelect viewController: UIViewController) {
        tabChanged()
    }
    /// Connect found missing or invalid Wi-Fi details: the Setup tab is selected, shows `problem` in its Wi-Fi section
    /// and focuses `focus` (the former `revealSettings()` followed by the field's `becomeFirstResponder()`). Also used
    /// when the iPhone refused the picture (`focus` `.resolution`: the problem under the Picture section's Resolution).
    private func revealSettings(focus: SetupViewController.Field?, problem: String) {
        selectTab(1)
        setup.reveal(focus, problem: problem)
    }
    // ESPCarKit, 2026-12-09: full screen no longer holds an orientation. There is no
    // `supportedInterfaceOrientations` override (UIKit's default, intersected with Info.plist's four orientations, at
    // all times), no iPadOS 26 `prefersInterfaceOrientationLocked`, and no `requestGeometryUpdate` at full-screen entry:
    // the interface follows the device like the rest of the app. The picture size negotiated with the phone is fixed at
    // Connect (`configureDisplay`): Adaptive takes the window's shape at that moment, the fixed ratios their own
    // (9:16 and 3:4 are portrait). When the window is rotated or resized during a session the surface shows the picture
    // aspect-fit (letterboxed) and maps touches through the aspect-fit rect of its current bounds (`H264Surface.send`).
    // On the device the lock was released whenever the full-screen menu (`UIMenu`) opened — the scene rotated to the
    // physical orientation at once — and it did not re-engage in the other orientation.
    /// ESPCarKit: the former full-screen container, now `FullscreenSessionViewController` (same surface over this
    /// view — its edges on an iPad, its safe area elsewhere, `FullscreenSessionViewController.pictureFillsSafeAreaOnly`;
    /// same status bar / home indicator handling; no orientation handling, see above).
    /// One controller per session: `fullscreen` is set before the controller's view is built, so a call from anything
    /// below (the guard) returns at once; within a running session later sessions' frames go to the same picture
    /// (`displayedVideo` stays set), and after `stop()` (`hideFullscreen` takes the surface back) the next session's
    /// first frame builds a new controller around the same surface. Fit to Window's fast path keeps the controller
    /// (waiting overlay); its new session's first frame finds it here.
    private func showFullscreen() {
        guard fullscreen == nil else { return }
        view.endEditing(true)
        let controller = FullscreenSessionViewController(surface: videoSurface)
        fullscreen = controller
        controller.onDisconnect = { [weak self] in
            self?.log("Disconnect chosen in the full-screen menu")
            self?.stop()
        }
        controller.statisticsProvider = { [weak self] in self?.statisticsSnapshot() ?? Self.emptyStatistics }
        controller.fitToWindowAvailable = { [weak self] in self?.fitToWindowSize() != nil }   // asked at every menu open
        controller.onFitToWindow = { [weak self] in self?.fitToWindow() }
        controller.onLog = { [weak self] message in self?.log(message) }   // the menu's open requests and fallback
        addChild(controller)
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(controller.view)
        NSLayoutConstraint.activate([
            controller.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            controller.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controller.view.topAnchor.constraint(equalTo: view.topAnchor),
            controller.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        controller.didMove(toParent: self)
        shownFullscreenThisSession = true
        devices.setVisible(false)
        activity.setVisible(false)   // ESPCarKit: the Activity list is not updated behind the picture
        tabs.view.isHidden = true   // tab bar, navigation bars and pages; restored in hideFullscreen() (stop())
        setNeedsStatusBarAppearanceUpdate(); setNeedsUpdateOfHomeIndicatorAutoHidden()
    }

    private func hideFullscreen() {
        guard let controller = fullscreen else { return }
        controller.willMove(toParent: nil)
        videoSurface.removeFromSuperview()
        controller.viewIfLoaded?.removeFromSuperview()   // teardown never builds the controller's view
        controller.removeFromParent()
        fullscreen = nil
        tabs.view.isHidden = false
        setNeedsStatusBarAppearanceUpdate(); setNeedsUpdateOfHomeIndicatorAutoHidden()
        devices.setVisible(activeTab == 0)
        activity.setVisible(activeTab == 2)
    }

    // MARK: - ESPCarKit: Fit to Window (full-screen menu)

    /// Fit to Window between its Disconnect and its Connect: the scheduled Connect (dropped by `stop()`). The
    /// coordinator's `connectPending` follows it, so the wait counts as a session everywhere `receiverSessionActive` is
    /// asked (no Forget This Bridge or bond deletions on the ESP32 screen) and the ESP32 card shows it as connecting:
    /// every path that sets or clears the pending Connect (the wait starting, its Connect running, Cancel, backgrounding,
    /// any other `stop()`) goes through this property.
    private var refitConnect: DispatchWorkItem? {
        didSet { bridgeCoordinator.connectPending = refitConnect != nil }
    }
    /// How long Fit to Window's full reconnect waits after its Disconnect before its Connect: the app's existing wait
    /// between the end of an AirPlay session and the next invitation of the phone
    /// (`WirelessBridgeCoordinator.releaseHoldDebounceSeconds`, 4 s).
    private static let refitSettleSeconds: TimeInterval = 4

    /// Fit to Window's fast path (docs/IOS_ARCHITECTURE.md §9b.6): the running refit; nil when
    /// none. Driven only through `driveFastRefit`.
    private var fastRefit: FastRefitMachine?
    private var fastRefitTimer: DispatchWorkItem?
    /// The phone of the refit (for the full-reconnect fallback).
    private var fastRefitPhoneID: UUID?
    /// The listening receiver configuration the invitation is sent for (set when the restarted receiver listens).
    private var fastRefitListening: ReceiverConfiguration?
    /// The running session's receiver configuration as it listens (with its port): the fast refit restarts the
    /// receiver from it with only the display changed (same name, device ID, address, Wi-Fi details and port).
    private var sessionReceiverConfiguration: ReceiverConfiguration?
    private var monotonicNow: Double { ProcessInfo.processInfo.systemUptime }

    /// The size Fit to Window would negotiate now; nil when the full-screen menu does not offer it. Only while a session
    /// shows video (not while the fast path runs: `fastRefit` is set from its start until the new session's first
    /// picture; `displayedVideo` may turn true earlier, on the new stream's parameter sets), only
    /// in Adaptive (the running session's own choice: the picture options are locked while it runs), only when the
    /// window's current shape gives another size (`PictureSizing.fitToWindow`).
    private func fitToWindowSize() -> PictureSize? {
        let area = pictureAreaSize
        let picture = setup.entries.picture
        return PictureSizing.fitToWindow(negotiated: running && displayedVideo && fastRefit == nil
                                                     ? sessionPicture?.size : nil,
                                         longSide: picture.longSide, aspect: picture.aspect,
                                         windowWidth: Double(area.width), windowHeight: Double(area.height))
    }

    /// Fit to Window chosen: first the fast path — end only the AirPlay session, listen again
    /// with the window's shape and invite the phone again over the Bluetooth / iAP2 link that stays up during CarPlay
    /// (`startFastRefit`); if that link cannot carry an invitation, or the phone does not connect in time, the full
    /// reconnect (`fullReconnect`) runs once. Chosen twice: `fastRefit` / `refitConnect` is set
    /// (and the menu no longer offers it, see `fitToWindowSize`), so the second choice does nothing.
    private func fitToWindow() {
        guard fastRefit == nil, refitConnect == nil, running, displayedVideo, let negotiated = sessionPicture?.size,
              let id = sessionPhoneID, phoneStore.phone(id: id) != nil else { return }
        guard let fitted = fitToWindowSize() else {
            log("Fit to Window: the picture (\(negotiated)) already fits the window; nothing to do")
            return
        }
        let area = pictureAreaSize
        log("Fit to Window: picture \(negotiated) → \(fitted) (picture area \(Int(area.width)) × \(Int(area.height)) pt); "
            + "fast path: ending only the AirPlay session and inviting the iPhone again over the kept Bluetooth link")
        startFastRefit(phoneID: id)
    }

    /// Fit to Window's full reconnect (the fast path's fallback): what the user would do by
    /// hand — Disconnect in this menu (`stop()`), then Connect on the same iPhone's card (`connect(_:)`) — so the new
    /// session negotiates the window's shape. No teardown or start code of its own; the window's size is read when that
    /// Connect runs (`configureDisplay`), whatever it was when chosen.
    ///
    /// The Connect is not made in the same main-queue turn as the Disconnect: the old receiver stops asynchronously on
    /// its own queue (`NativeReceiver.stop()`, no completion), and its access units already queued for main would then
    /// arrive with `running` set again. It waits `refitSettleSeconds` instead, which also gives the phone (its RTSP
    /// connection and RFCOMM session closed; the bridge link itself stays up) the app's usual pause before the next
    /// invitation.
    /// Meanwhile this phone's card shows Connect's first step with Cancel; Cancel,
    /// backgrounding or any other `stop()` drops the pending Connect. A Connect that cannot start shows its usual problem
    /// on the card (on the Display tab; on Setup for missing or invalid Wi-Fi details, as for a manual Connect).
    private func fullReconnect(phoneID id: UUID) {
        guard refitConnect == nil, let phone = phoneStore.phone(id: id) else { stop(); return }
        log("Fit to Window: disconnecting, then connecting \(phone.displayName) again")
        stop()
        sessionPhoneID = id
        devices.sessionPhoneID = id
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.refitConnect != nil else { return }
            self.refitConnect = nil
            // connect(_:) sets both itself, and leaves them clear when it cannot start.
            self.sessionPhoneID = nil
            self.devices.sessionPhoneID = nil
            guard let phone = self.phoneStore.phone(id: id) else { self.updateControls(); return }
            self.connect(phone)
        }
        refitConnect = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.refitSettleSeconds, execute: work)
    }

    // MARK: - ESPCarKit: Fit to Window's fast path
    //
    // Sequence (the stages and timeouts are `FastRefitMachine`'s; each stage is logged as "fast refit [+N ms]: …"):
    //  1. `endAirPlayForRefit`: the coordinator is told first (`beginFastRefit`: the end of the control connections is
    //     not "AirPlay ended" for the hold / the recovery policy), the full screen stays with its waiting overlay (the
    //     last frame dimmed under a spinner, touches not forwarded), and the receiver stops
    //     (`NativeReceiver.stop()`: RTSP control connection, streams, listener) — the same receiver stop as `stop()`,
    //     without `bridgeCoordinator.receiverStopped()`: the bootstrap, the bridge link and RFCOMM stay up.
    //  2. After `FastRefitConfiguration.pauseSeconds`, `restartReceiverForRefit`: the session's configuration with the
    //     window's new size (`configureDisplay`, the same code as at Connect: `/info`, HID descriptor, touch size), then
    //     `NativeReceiver.start` (same name, device ID, port; Bonjour as at Connect).
    //  3. When it listens: `bridgeCoordinator.fastRefitInvite` sends 0x4301 over the kept iAP2 link
    //     (`WirelessCarPlaySession.inviteAgain`, the bootstrap's own StartSession code).
    //  4. The phone's RTSP connection, then its first frame: the overlay goes, the new picture replaces the old one.
    // Any failure or timeout: `fullReconnect` once (its `stop()` leaves the full screen for the Display tab, as before).
    // Backgrounding / Disconnect in the full-screen menu: `stop()` (everything stops, the full screen goes).

    private func startFastRefit(phoneID: UUID) {
        var machine = FastRefitMachine()
        let actions = machine.begin(now: monotonicNow, linkProblem: bridgeCoordinator.fastRefitUnavailableReason)
        fastRefit = machine
        fastRefitPhoneID = phoneID
        performFastRefit(actions)
        armFastRefitTimer()
    }

    /// Feeds one input to the refit machine and executes what it decides.
    private func driveFastRefit(_ input: (inout FastRefitMachine, Double) -> [FastRefitAction]) {
        guard var machine = fastRefit else { return }
        let actions = input(&machine, monotonicNow)
        fastRefit = machine
        performFastRefit(actions)
        armFastRefitTimer()
    }

    private func performFastRefit(_ actions: [FastRefitAction]) {
        for action in actions {
            switch action {
            case .endAirPlaySession:
                endAirPlayForRefit()
            case .restartReceiver:
                restartReceiverForRefit()
            case .sendInvitation:
                sendFastRefitInvitation()
            case .finish(let seconds):
                logFastRefit("first video frame; done in \(Int((seconds * 1000).rounded())) ms (\(sessionPicture?.size.description ?? "?"))")
                fullscreen?.setWaitingForPicture(false)   // the new picture replaces the dimmed one
                endFastRefitState(succeeded: true)        // touches are forwarded again (`fastRefit` nil)
            case .fallBack(let reason):
                fallBackFromFastRefit(reason)
            }
        }
    }

    /// "fast refit [+1234 ms]: …" (milliseconds since Fit to Window was chosen; the log lines carry wall-clock ms too).
    private func logFastRefit(_ message: String) {
        let elapsed = fastRefit?.elapsed(now: monotonicNow) ?? 0
        log("fast refit [+\(Int((elapsed * 1000).rounded())) ms]: \(message)")
    }

    private func armFastRefitTimer() {
        fastRefitTimer?.cancel(); fastRefitTimer = nil
        guard let deadline = fastRefit?.nextDeadline else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.fastRefitTimer = nil
            self.driveFastRefit { $0.tick(now: $1) }
        }
        fastRefitTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - monotonicNow) + 0.01, execute: work)
    }

    /// Step 1. Video the old session queued for main is dropped until the receiver listens again (`dropsVideo`).
    /// The full screen stays: the surface keeps the old session's last frame (`reset(keepingImage:)`: `flush()` keeps the displayed
    /// image, as for "Reconnecting to iPhone…"; the new parameter sets go through the surface's format change), dimmed
    /// under the waiting overlay until the new session's first frame (`.finish`). Touches are dropped meanwhile
    /// (`onTouch` while `fastRefit` is set; the surface has no format either).
    private func endAirPlayForRefit() {
        logFastRefit("ending the AirPlay session (receiver stops; bridge, RFCOMM and iAP2 link stay up)")
        bridgeCoordinator.beginFastRefit()
        fullscreen?.setWaitingForPicture(true)
        displayedVideo = false; videoSurface.reset(keepingImage: fullscreen != nil)
        videoSurface.codec = .avc    // until the new stream names its codec (a change only flushes: image kept)
        receiver.onListening = nil; receiver.stop()
    }

    /// Step 2.
    private func restartReceiverForRefit() {
        guard var config = sessionReceiverConfiguration, let identity else {
            driveFastRefit { $0.receiverFailed(now: $1) }
            return
        }
        configureDisplay(&config)   // the window's shape now (same code as Connect)
        logFastRefit("receiver starting again for \(config.width) × \(config.height) (port \(config.port), "
                     + "same name and device ID)")
        videoSurface.touchSize = CGSize(width: config.width, height: config.height)
        videoSurface.backlogLimit = PictureSettings.displayBacklogLimit(maxFPS: config.maxFPS)
        sessionPicture = (PictureSize(width: config.width, height: config.height), config.maxFPS)
        sessionCodec = nil
        resetStatistics()
        bridgeCoordinator.receiverRestartingForRefit()
        receiver.onListening = { [weak self] port in
            guard let self, self.running, self.fastRefit?.isActive == true else { return }
            var live = config; live.port = port
            self.sessionReceiverConfiguration = live
            self.fastRefitListening = live
            self.bridgeCoordinator.receiverListening(port: port)
            self.logFastRefit("receiver listening on port \(port)")
            self.driveFastRefit { $0.receiverListening(now: $1) }
        }
        receiver.start(configuration: config, identity: identity)
    }

    /// Step 3.
    private func sendFastRefitInvitation() {
        guard let live = fastRefitListening else {
            driveFastRefit { $0.invitationFailed("the receiver is not listening", now: $1) }
            return
        }
        if let why = bridgeCoordinator.fastRefitInvite(receiver: live, listeningPort: live.port,
                                                       publicKeyHex: receiver.advertisedPublicKeyHex,
                                                       sourceVersion: NativeReceiver.sourceVersion) {
            driveFastRefit { $0.invitationFailed(why, now: $1) }
            return
        }
        let timeout = Int(fastRefit?.configuration.controlConnectionTimeout ?? 0)
        logFastRefit("StartSession (0x4301) sent over the kept iAP2 link; waiting up to \(timeout) s for the iPhone")
        driveFastRefit { $0.invitationSent(now: $1) }
    }

    /// Clears the refit (timer, machine, coordinator flag). `succeeded`: the new session shows video.
    private func endFastRefitState(succeeded: Bool) {
        fastRefitTimer?.cancel(); fastRefitTimer = nil
        fastRefit = nil
        fastRefitPhoneID = nil
        fastRefitListening = nil
        bridgeCoordinator.endFastRefit(succeeded: succeeded)
    }

    /// The fast path gave up: the full reconnect, exactly once (it never starts another fast refit). Its `stop()` leaves
    /// the full screen (waiting overlay included) for the Display tab, where the phone's card shows the progress.
    private func fallBackFromFastRefit(_ reason: FastRefitFallbackReason) {
        let id = fastRefitPhoneID
        // The pause before the new invitation is named where a too-short pause could be the cause — the phone did not
        // connect, closed its connection before the first frame, or sent no first frame — so the device log shows it.
        // Not for the other reasons (link unusable: nothing was torn down; the receiver or the invitation failed here).
        var pause = ""
        let pauseMayMatter: Bool
        switch reason {
        case .noControlConnection, .controlConnectionClosed, .noFirstFrame: pauseMayMatter = true
        case .linkNotUsable, .receiverNotListening, .receiverFailed, .invitationNotSent: pauseMayMatter = false
        }
        if pauseMayMatter, let seconds = fastRefit?.configuration.pauseSeconds {
            pause = " (pause before the new invitation: \(Int((seconds * 1000).rounded())) ms)"
        }
        log("fast refit: \(reason)\(pause); falling back to a full reconnect")
        endFastRefitState(succeeded: false)
        guard let id else { stop(); return }
        fullReconnect(phoneID: id)
    }
    // MARK: - ESPCarKit: "the iPhone refused this picture" (docs/IOS_ARCHITECTURE.md §9b.7)

    /// A control session that reached RECORD ended, or has had no video for `PictureRefusal.noVideoTimeoutSeconds`
    /// (`NativeReceiver.onRecordedSessionReport`). `PictureRefusal.classify` decides. The app's own stops never count:
    /// Disconnect / Cancel / a receiver failure (`stop()` cleared `running` first), backgrounding, Fit to Window's fast
    /// path (`fastRefit`) and its full reconnect (`refitConnect`); nor does anything after video in this Connect.
    private func recordedSessionReported(_ report: RecordedSessionReport) {
        let appEnding = !running || fastRefit != nil || refitConnect != nil
            || UIApplication.shared.applicationState == .background
        let context = PictureRefusalContext(longSide: sessionLongSide, requestedHEVC: sessionRequestsHEVC,
                                            videoEarlierInConnect: videoSeenThisConnect,
                                            earlierQuickEndsWithoutVideo: quickEndsWithoutVideo,
                                            appEndingSession: appEnding)
        switch PictureRefusal.classify(report, context: context) {
        case .pictureRefused:
            pictureRefused(report)
        case .undetermined:
            if !appEnding, PictureRefusal.isQuickEndWithoutVideo(report) { quickEndsWithoutVideo += 1 }
        case .normalEnd:
            break
        }
    }

    /// The iPhone did not send the requested picture: everything stops exactly as for Disconnect (`stop()`: the full
    /// screen if it were up, the receiver, the wireless bootstrap with its automatic recovery, RFCOMM auto-connect off
    /// and Bluetooth to the iPhone closed — nothing re-invites or pages the phone; the bridge link itself stays up, as
    /// after any Disconnect, `BridgeLinkPolicy`), and the Setup tab shows why under Resolution (the phone's card too).
    /// The settings are not changed.
    private func pictureRefused(_ report: RecordedSessionReport) {
        guard let size = sessionPicture?.size else { return }
        let hevc = sessionRequestsHEVC
        let phoneID = sessionPhoneID
        log(PictureRefusal.logLine(report, size: size, requestedHEVC: hevc))
        stop()
        let problem = PictureRefusal.message(size: size, requestedHEVC: hevc)
        if let phoneID {
            devices.connectProblem = (phoneID, problem)
            pictureRefusalOnCard = (phoneID, problem)
        }
        revealSettings(focus: .resolution, problem: problem)
    }

    /// The refusal text put on a phone's card by `pictureRefused`: removed from the card when the user changes a picture
    /// option (`SetupViewController.onPictureProblemCleared`), but only while the card still shows exactly it (a later
    /// Connect problem on any card is left alone).
    private var pictureRefusalOnCard: (phoneID: UUID, text: String)?

    private func pictureProblemCleared() {
        defer { pictureRefusalOnCard = nil }
        guard let shown = pictureRefusalOnCard, let current = devices.connectProblem,
              current.phoneID == shown.phoneID, current.text == shown.text else { return }
        devices.connectProblem = nil
    }

    /// ESPCarKit: shown under the iPhones header of the Display tab (was a line on the old Display tab).
    private func refreshNetworkSummary() {
        let entries = setup.entries
        if !entries.networkName.isEmpty {
            devices.networkNote = L("CarPlay network: \(entries.networkName)", "CarPlay 网络：\(entries.networkName)")
        } else {
            devices.networkNote = L("This display is advertised as “\(entries.receiverName)”.",
                                    "CarPlay 显示屏的名称为“\(entries.receiverName)”。")
        }
    }
    private func loadIdentity() {
        do {
            // ESPCarKit: Documents/Identity first, then the bundle's Identity/ (see IdentityFiles.swift).
            guard let found = IdentityFiles.locate() else { return }
            let folder = found.url
            identity = try AccessoryIdentity(certificateChain: Data(contentsOf: folder.appendingPathComponent("certificate.p7b")),
                leafCertificate: Data(contentsOf: folder.appendingPathComponent("leaf.cer")),
                privateKeyX963: Data(contentsOf: folder.appendingPathComponent("private.x963")))
            log("Certificate and private key match; ECDSA challenge self-test passed (\(found.source))")
        } catch {
            log("Add accessory authentication files to Documents/Identity (Files app) or .local/Identity before building. Identity error: \(error.localizedDescription)")
        }
    }
    /// ESPCarKit: Connect on an iPhone card (the former "Start CarPlay display"): the phone becomes the bridge's
    /// target, then the receiver starts and, once listening, the wireless bootstrap (unchanged sequence).
    private func connect(_ phone: StoredPhone) {
        setup.clearProblem()
        guard !running else { return }
        receiverAddress = ReceiverConfiguration.personalHotspotAddress() ?? ReceiverConfiguration.localIPv4Addresses().first
        let entries = setup.entries   // ESPCarKit: the Setup tab's values (SetupViewController)
        guard entries.openNetwork || !entries.password.isEmpty else {
            let problem = L("Enter the Wi-Fi password in Setup, or select Open Network if it has no password.",
                            "请在“设置”中输入 Wi-Fi 密码；如果网络没有密码，请选择“开放网络”。")
            devices.connectProblem = (phone.id, problem)
            revealSettings(focus: .password, problem: problem); return
        }
        let password = entries.openNetwork ? "" : entries.password
        guard let identity else {
            devices.connectProblem = (phone.id, Self.identityProblem)
            return
        }
        var config = ReceiverConfiguration(name: entries.receiverName, address: receiverAddress ?? "",
            ssid: entries.networkName, password: password, audioEnabled: entries.audioEnabled, deviceID: ReceiverConfiguration.persistentDeviceID())
        configureDisplay(&config)
        do { try config.validate() } catch {
            devices.connectProblem = (phone.id, error.localizedDescription)
            log("Cannot start: \((error as? ConfigurationError)?.message ?? error.localizedDescription)")   // English
            revealSettings(focus: config.ssid.isEmpty ? .networkName : nil, problem: error.localizedDescription)
            return
        }
        guard setup.saveForConnect(config) else {   // ESPCarKit: was saveSettings (same keys, same Keychain item)
            devices.connectProblem = (phone.id, L("Could not save the Wi-Fi password securely. Please retry.",
                                                  "无法安全地存储 Wi-Fi 密码。请重试。"))
            return
        }
        view.endEditing(true)
        devices.connectProblem = nil
        pictureRefusalOnCard = nil
        setup.clearProblem()
        phoneStore.select(id: phone.id)
        bridgeCoordinator.selectPhone(phone.bdAddr, name: phone.name)
        log("Connect: starting CarPlay with \(phone.displayName) (\(phone.address))")
        sessionPhoneID = phone.id
        devices.sessionPhoneID = phone.id
        shownFullscreenThisSession = false
        // ESPCarKit, picture options: touches always scale to the negotiated size (also the HID descriptor
        // maximum). The display's backlog bound follows the frame rate (60 frames at 30 fps, as before); the statistics
        // show what was asked for and what arrives.
        videoSurface.touchSize = CGSize(width: config.width, height: config.height)
        videoSurface.backlogLimit = PictureSettings.displayBacklogLimit(maxFPS: config.maxFPS)
        sessionPicture = (PictureSize(width: config.width, height: config.height), config.maxFPS)
        sessionCodec = nil
        // ESPCarKit: picture check (`recordedSessionReported`) for this Connect.
        sessionLongSide = entries.picture.longSide
        sessionRequestsHEVC = config.requestHEVC
        videoSeenThisConnect = false
        quickEndsWithoutVideo = 0
        running = true; setEditing(false)
        UIApplication.shared.isIdleTimerDisabled = true
        bridgeCoordinator.receiverStarting() // ESPCarKit
        resetStatistics()   // after receiverStarting(): the first sample must not read the previous session frame count
        receiver.onListening = { [weak self] port in
            guard let self, self.running else { return }
            var live = config; live.port = port
            self.sessionReceiverConfiguration = live   // ESPCarKit: Fit to Window's fast path restarts from it
            // ESPCarKit: invite the iPhone over the ESP32 bridge (iAP2 0x4301 with this listener's port).
            self.bridgeCoordinator.receiverListening(port: port)
            self.bridgeCoordinator.start(receiver: live, listeningPort: port, publicKeyHex: self.receiver.advertisedPublicKeyHex,
                                         sourceVersion: NativeReceiver.sourceVersion, identity: identity)
        }
        receiver.start(configuration: config, identity: identity)
    }
    /// Cancel / Disconnect, receiver failure and backgrounding: everything stops. The Display tab (the cards) is selected
    /// only when this session had gone full screen; a stop while the user is on Setup or Activity leaves them there.
    private func stop() {
        stopStatisticsSampling()   // ESPCarKit: every way out of a session (and Fit to Window's wait) ends here
        if var machine = fastRefit {
            // Fit to Window's fast path in progress (Disconnect in the full-screen menu, which stays up during it;
            // backgrounding; a receiver stop): it ends here and everything below stops as for any Disconnect (bootstrap,
            // Bluetooth to the phone — the bridge link stays —, full screen and its waiting overlay gone, cards idle).
            let stage = machine.stage
            machine.cancel()
            fastRefit = machine
            logFastRefit("cancelled while \(stage); stopping everything")
            endFastRefitState(succeeded: false)
        }
        sessionReceiverConfiguration = nil
        if let pending = refitConnect {
            // Fit to Window between its Disconnect and its Connect: the Connect is dropped. Nothing else runs then (the
            // receiver started again only from that Connect), so only the card's progress is cleared.
            pending.cancel()
            refitConnect = nil
            if !running {
                sessionPhoneID = nil
                devices.sessionPhoneID = nil
                // No bootstrap runs; this only ends a Pair Again made on the session's phone during the wait (its card
                // offered it), so auto-connect is off again outside a session (`WirelessBridgeCoordinator.stop`).
                bridgeCoordinator.stop()
                updateControls()
                log("Fit to Window: reconnect cancelled")
                return
            }
        }
        let returnToDisplay = shownFullscreenThisSession || fullscreen != nil
        shownFullscreenThisSession = false
        hideFullscreen()
        displayedVideo = false; videoSurface.reset()
        videoSurface.codec = .avc    // ESPCarKit: until the next stream names its codec
        running = false; receiver.onListening = nil; receiver.stop()
        bridgeCoordinator.receiverStopped() // ESPCarKit: receiver stopped → bridge bootstrap stops
        UIApplication.shared.isIdleTimerDisabled = false; setEditing(true)
        sessionPhoneID = nil
        devices.sessionPhoneID = nil
        updateControls()
        if returnToDisplay { selectTab(0) }
        log("Receiver stopped")
    }
    /// Refreshes the network note, the Setup tab's "Picture:" line and the Display tab's setup banner
    /// (ESPCarKit: was `modeChanged()`, which also switched between the removed iPhone modes; the orientation row
    /// is shown on an iPad only by the Setup tab itself).
    private func updateControls() {
        refreshNetworkSummary()
        refreshPictureSummary()   // ESPCarKit: the window's size is known once the view is in a window
        devices.setupProblem = identity == nil ? Self.identityProblem : nil
    }
    /// ESPCarKit: every Setup control is disabled while a session runs or starts (the Setup tab shows why).
    private func setEditing(_ value: Bool) {
        setup.isLocked = !value
    }
    @objc private func foregrounded() {
        guard !running else { return }
        if identity == nil { loadIdentity() } // ESPCarKit: pick up files dropped into Documents/Identity
        receiverAddress = ReceiverConfiguration.personalHotspotAddress() ?? ReceiverConfiguration.localIPv4Addresses().first
        updateControls()
    }
    @objc private func backgrounded() {
        if running || refitConnect != nil { stop() }   // + Fit to Window's wait
        stopStatisticsSampling()   // ESPCarKit: already stopped by stop(); never left running in the background
        bridgeCoordinator.appEnteredBackground()   // ESPCarKit: then the bridge link is released (no background modes)
    }
    /// ESPCarKit: connects the bridge link if a bridge is paired (`BridgeLinkPolicy`; idempotent while active).
    @objc private func becameActive() {
        bridgeCoordinator.appBecameActive()
    }
    private func log(_ message: String, module: DiagnosticLog.Module = .app) { // ESPCarKit: + module
        // ESPCarKit: was NSLog("[TDSCarKit] %@", message); DiagnosticLog mirrors to the device log (ESPCK). The
        // Activity tab shows DiagnosticLog (the former 200-line buffer of this controller and its text view are gone).
        DiagnosticLog.shared.append(module, message)
    }

    // MARK: - ESPCarKit: full-screen statistics

    private static let emptyStatistics = SessionStatisticsSnapshot(
        duration: nil, framesDelivered: 0, framesPerSecond: nil, droppedFrames: 0, decoderFlushes: 0, keyframeRequests: 0,
        audio: nil, requestGap: nil, bridge: "—", bluetooth: "—", picture: "—")

    /// A session starts: Connect (`connect(_:)`) and Fit to Window's fast path (`restartReceiverForRefit`, a new
    /// AirPlay session on the same Connect). Clears every meter and the bandwidth trend and (re)starts the sampler.
    private func resetStatistics() {
        firstFrameAt = nil
        videoBaseline = receiver.videoCounters.snapshot()
        frameRate.reset()
        byteBaseline = receiver.byteCounters.snapshot(); videoByteRate.reset(); audioByteRate.reset()
        sampledFrameRate = nil; sampledVideoBits = nil; sampledAudioBits = nil
        bandwidthHistory.clear()
        lastAudioHealth = nil
        receiver.requestGaps.reset()
        startStatisticsSampling()
    }

    /// One sampler at most: any running one is replaced. A first sample at once (the meters need two), then one a second
    /// (the meters' 3 s window and the panel's 1 s refresh are as before, when the panel fed them). In the common run
    /// loop mode, so a drag of the menu button or a scroll does not hold it up. The closure holds `self` weakly and the
    /// timer stops itself if this controller is gone. Stopped by `stop()` and on backgrounding.
    private func startStatisticsSampling() {
        statisticsSampler?.invalidate()
        sampleStatistics()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            self.sampleStatistics()
        }
        RunLoop.main.add(timer, forMode: .common)
        statisticsSampler = timer
    }

    private func stopStatisticsSampling() {
        statisticsSampler?.invalidate()
        statisticsSampler = nil
    }

    private func sampleStatistics() {
        let now = ProcessInfo.processInfo.systemUptime
        sampledFrameRate = frameRate.add(count: bridgeCoordinator.status.receiver.videoFrames, at: now)
        let bytes = receiver.byteCounters.since(byteBaseline)
        sampledVideoBits = videoByteRate.add(count: bytes.video, at: now).map { $0 * 8 }
        sampledAudioBits = audioByteRate.add(count: bytes.audio, at: now).map { $0 * 8 }
        // No picture yet (the link is still being set up): a break in the trend, not a 0. The text row keeps its value.
        bandwidthHistory.append(time: now, bitsPerSecond: firstFrameAt == nil ? nil : sampledVideoBits)
    }

    /// Keeps the latest "Audio health" values, preferring the main stream (type 100).
    private func noteAudioHealth(_ line: String) {
        guard let health = AudioHealth.parse(line) else { return }
        if health.stream == "main" || lastAudioHealth?.stream != "main" { lastAudioHealth = health }
    }

    private func statisticsSnapshot() -> SessionStatisticsSnapshot {
        let status = bridgeCoordinator.status
        let video = receiver.videoCounters.since(videoBaseline)
        let frames = status.receiver.videoFrames
        let t = status.transport
        let bridgeState = DeviceCardLogic.bridgeCard(devices.statusInput(status))?.stateText
            ?? (t.linkReady ? L("Connected", "已连接") : L("Not connected", "未连接"))
        let bluetooth: String
        if t.rfcommState == "OPEN" {
            bluetooth = L("Connected", "已连接")
        } else if t.rfcommState.hasPrefix("CONNECTING") {
            bluetooth = L("Connecting", "正在连接")
        } else {
            bluetooth = L("Not connected", "未连接")
        }
        return SessionStatisticsSnapshot(
            duration: firstFrameAt.map { Date().timeIntervalSince($0) },
            framesDelivered: frames, framesPerSecond: sampledFrameRate,   // rates: the sampler's latest
            droppedFrames: video.droppedForResync + video.droppedForParameterChange,
            decoderFlushes: video.decoderFlushes, keyframeRequests: video.keyFrameRequests,
            audio: lastAudioHealth, requestGap: receiver.requestGaps.snapshot(),
            bridge: L("\(bridgeState) · Bluetooth LE", "\(bridgeState) · 低功耗蓝牙"),
            bluetooth: bluetooth, picture: pictureStatistics(),
            videoBitsPerSecond: sampledVideoBits, audioBitsPerSecond: sampledAudioBits,
            bandwidthHistory: bandwidthHistory)
    }

    /// ESPCarKit: "1280 × 896 · up to 30 fps · H.264"; the decoded size first, with the negotiated one, when the
    /// phone sends another size.
    private func pictureStatistics() -> String {
        guard let asked = sessionPicture else { return "—" }
        var text = asked.size.description
        if let decoded = videoSurface.decodedSize,
           Int(decoded.width) != asked.size.width || Int(decoded.height) != asked.size.height {
            text = L("\(Int(decoded.width)) × \(Int(decoded.height)) (asked \(asked.size))",
                     "\(Int(decoded.width)) × \(Int(decoded.height))（请求 \(asked.size)）")
        }
        text += L(" · up to \(asked.maxFPS) fps", " · 最高 \(asked.maxFPS) fps")
        if let codec = sessionCodec { text += codec == .avc ? " · H.264" : " · H.265" }
        return text
    }
}
