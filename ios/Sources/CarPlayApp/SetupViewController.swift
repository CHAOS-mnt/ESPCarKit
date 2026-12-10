// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// The Setup tab (it replaced a hand-built scroll view inside `ReceiverViewController`, from upstream
// TDS Car Kit). An inset-grouped `UICollectionView` list: persistent control rows hosted in cells (`HostingListCell`
// with `FieldRowView` / `SwitchRowView` / `PopUpRowView`, BridgeDebugComponents.swift; this tab is their only list user
// — the ESP32 screen, `BridgeDetailViewController`, has no hosted controls),
// content-configured rows (`BridgeListRow`, shared with the ESP32 screen), section headers and static footers, a
// diffable data source that rebuilds the snapshot only when rows appear or disappear and otherwise reconfigures only
// rows whose content changed (the ESP32 screen refreshes its rows the same way).
//
// Sections: (while a session runs or starts: a banner row) · Wi-Fi (network name, password with show / hide, Open
// Network, an inline problem row from Connect, the Keychain status, Forget Saved Password, this iPad's IP address) ·
// Picture (Resolution, Aspect Ratio — Adaptive, 16:9, 4:3, 8:3, 9:16, 3:4 —,
// Frame Rate, Video Codec, the live "Picture: W × H at up to N
// fps" row) · Driving · Audio · Receiver (the advertised name) · Language · About (the app version, `BundleVersion`).
//
// Behaviour is the former Setup tab's, unchanged (the host, `ReceiverViewController`, still decides when):
// - Stored values and keys: `wifiSSID`, `receiverName` (default `ReceiverConfiguration.defaultName`, "ESPCarKit",
//   upstream used "TDS Car Kit"; a saved name is kept), `speakerAudio` (default on) — saved
//   only at Connect (`saveForConnect`, with the password in the Keychain, `WiFiCredentials`); `rightHandDrive`
//   (default off, i.e. left-hand drive; upstream's default is on) and `pictureSettings` (`PictureSettings`, default `PictureSettings.standard`) —
//   saved on change. (`portraitDisplay`, the former
//   Landscape / Portrait choice, is no longer read or written and not migrated.)
// - Editing the network name clears the password, Open Network and the Keychain status; leaving the field loads that
//   network's saved password from the Keychain. The IP address is not editable: Connect always replaced whatever the
//   old field held with this iPad's current address before using it.
// - `isLocked` (the host's former `setEditing(false)`): every control is disabled; picture and driving changes are
//   refused while locked.
// - `reveal(_:problem:)` (the host's `revealSettings()`, Connect found missing or invalid Wi-Fi details): shows the
//   problem inline in the Wi-Fi section, scrolls to the field and focuses it. With `.resolution` (the
//   iPhone refused the picture, docs/IOS_ARCHITECTURE.md §9b.7) the problem row is shown right under Resolution in the
//   Picture section and scrolled to (nothing is focused, no menu opens, no setting changes); it goes away when a picture
//   option changes or Connect starts, not when the Wi-Fi details are edited.
//
// Keyboard: the list ends at the keyboard's top (`keyboardLayoutGuide`) and the focused field's row is scrolled into
// view; Return moves from the network name to the password, then ends editing.
import UIKit
import AppLocalization
import DeviceModel

/// What Connect reads from the Setup tab.
struct SetupEntries {
    var receiverName: String
    var networkName: String
    /// The password field as typed (Connect sends an empty password when `openNetwork` is on).
    var password: String
    var openNetwork: Bool
    var audioEnabled: Bool
    var rightHandDrive: Bool
    var picture: PictureSettings
}

final class SetupViewController: UIViewController, UICollectionViewDelegate, UITextFieldDelegate, LanguageRefreshing {
    /// What `reveal` points at. `.resolution`: the Picture section's Resolution row (the iPhone refused the picture).
    enum Field { case networkName, password, resolution }

    // MARK: Host interface (set by ReceiverViewController)

    /// The picture size the next Connect would negotiate (the host owns the window and `configureDisplay`).
    var pictureSize: (() -> PictureSize)?
    /// The network name was edited (the host refreshes the Display tab's network note).
    var onNetworkNameChanged: (() -> Void)?
    /// The iPhone's refusal of the picture (`reveal(.resolution, …)`) was cleared because a picture option (Resolution,
    /// aspect, frame rate, codec) changed: the host removes the same text from the phone's card.
    /// Not called when Connect clears it (Connect clears the card's problem itself).
    var onPictureProblemCleared: (() -> Void)?
    /// A session runs or is starting: every control is disabled and a banner says why.
    var isLocked = false {
        didSet {
            guard isLocked != oldValue else { return }
            if isLocked { viewIfLoaded?.endEditing(true) }
            applyEnabledState()
            refresh()
        }
    }
    /// This iPad's current IPv4 address (shown read-only; the host reads it at Connect and when the app returns).
    var receiverAddress: String? {
        didSet { if receiverAddress != oldValue { refresh() } }
    }

    // MARK: Section and item model

    private enum Section: Int, CaseIterable {
        case locked, wifi, picture, driving, audio, receiver, language, about

        var header: String? {
            switch self {
            case .locked: return nil
            case .wifi: return "Wi-Fi"
            case .picture: return L("Picture", "画面")
            case .driving: return L("Driving", "驾驶")
            case .audio: return L("Audio", "音频")
            case .receiver: return L("Receiver", "接收端")
            case .language: return L("Language", "语言")
            case .about: return L("About", "关于")
            }
        }

        /// Static footers only (dynamic text is in rows, which resize reliably when reconfigured).
        var footer: String? {
            switch self {
            case .locked, .driving, .audio, .language, .about: return nil
            case .wifi:
                return L("The iPhone joins this network for CarPlay video and sound, so this iPad must be on the same "
                         + "network. This app only passes the name and password to the iPhone — it does not join or create "
                         + "the network.",
                         "iPhone 会加入此网络来传输 CarPlay 的画面和声音，因此这台 iPad 必须连接同一网络。此 App 只把网络名称和"
                         + "密码传给 iPhone，不会加入或创建该网络。")
            case .picture:
                return L("Higher resolutions and 60 fps need a stronger Wi-Fi link; use lower values if the picture stutters.",
                         "更高的分辨率和 60 fps 需要更强的 Wi-Fi 连接；如果画面卡顿，请调低这些值。")
            case .receiver:
                return L("The name of this CarPlay display.", "CarPlay 显示屏的名称。")
            }
        }
    }

    private enum Item: Hashable {
        case locked
        case networkName, password, openNetwork, problem, passwordStatus, forgetPassword, ipAddress
        case resolution, aspect, frameRate, codec, pictureSummary
        case driveSide
        case audio
        case receiverName
        case language
        case version
    }

    private let hevcDecodeSupported: Bool
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Section, Item>!
    private var renderedRows: [Item: BridgeListRow] = [:]

    // MARK: Persistent controls (hosted in cells, never recreated)

    // Titles, subtitles and placeholders are set (and set again on a language change) by `applyControlTexts`.
    private let networkNameRow = FieldRowView(title: "")
    private let passwordVisibilityButton = UIButton(type: .system)
    private lazy var passwordRow = FieldRowView(title: "", trailing: passwordVisibilityButton)
    private let openNetworkRow = SwitchRowView(title: "", subtitle: "")
    private let resolutionRow = PopUpRowView(title: "")
    private let aspectRow = PopUpRowView(title: "")
    private let frameRateRow = PopUpRowView(title: "")
    private let codecRow = PopUpRowView(title: "")
    private let driveRow = PopUpRowView(title: "")
    private let audioRow = SwitchRowView(title: "", subtitle: "")
    private let receiverNameRow = FieldRowView(title: "")
    /// The interface language. Not affected by `isLocked`: it only changes the app's own texts.
    private let languageRow = PopUpRowView(title: "")

    private var networkNameField: UITextField { networkNameRow.field }
    private var passwordField: UITextField { passwordRow.field }
    private var receiverNameField: UITextField { receiverNameRow.field }
    private var openNetworkSwitch: UISwitch { openNetworkRow.toggle }
    private var audioSwitch: UISwitch { audioRow.toggle }

    // MARK: State

    private var picture: PictureSettings
    private var rightHandDrive: Bool
    /// The Keychain status under the password (loaded, saved, removed, or an error).
    private var passwordStatus: PasswordStatus?

    private enum PasswordStatus {
        case loaded, readFailed, saved, removed, removeFailed

        var text: String {
            switch self {
            case .loaded: return L("Saved Wi-Fi details loaded from Keychain", "已从钥匙串载入存储的 Wi-Fi 信息")
            case .readFailed: return L("Could not read the saved Wi-Fi password. Enter it above.",
                                       "无法读取存储的 Wi-Fi 密码。请在上方输入。")
            case .saved: return L("Wi-Fi password saved in Keychain", "Wi-Fi 密码已存储在钥匙串中")
            case .removed: return L("Saved password removed from this device", "已从此设备删除已存储的密码")
            case .removeFailed: return L("Could not remove the saved password.", "无法删除已存储的密码。")
            }
        }

        var isFailure: Bool { self == .readFailed || self == .removeFailed }
    }
    /// The problem Connect found in the Wi-Fi details (shown inline until the details are edited or Connect succeeds),
    /// or the iPhone's refusal of the picture (`field` `.resolution`: under Resolution until a picture option changes
    /// or Connect starts).
    private var problem: (text: String, field: Field?)?
    private var isPictureProblem: Bool { problem?.field == .resolution }
    /// The live "Picture:" line as last shown.
    private var pictureSummaryText = ""
    /// The screen long side (pixels) the Resolution menu's notes were made for (nil: not known then).
    private var markedScreenLongSide: Int?
    private var refreshScheduled = false

    init(hevcDecodeSupported: Bool) {
        self.hevcDecodeSupported = hevcDecodeSupported
        let defaults = UserDefaults.standard
        picture = PictureSettings.load(from: defaults)
        rightHandDrive = defaults.object(forKey: "rightHandDrive") as? Bool ?? false   // default: left-hand drive
        super.init(nibName: nil, bundle: nil)
        navigationItem.title = L("Setup", "设置")
        receiverNameField.text = defaults.string(forKey: "receiverName") ?? ReceiverConfiguration.defaultName
        networkNameField.text = defaults.string(forKey: "wifiSSID")
        audioSwitch.isOn = defaults.object(forKey: "speakerAudio") as? Bool ?? true
        setUpControls()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: - Values for Connect

    var entries: SetupEntries {
        SetupEntries(receiverName: receiverNameField.text ?? ReceiverConfiguration.defaultName,
                     networkName: networkNameField.text ?? "",
                     password: passwordField.text ?? "", openNetwork: openNetworkSwitch.isOn,
                     audioEnabled: audioSwitch.isOn, rightHandDrive: rightHandDrive,
                     picture: picture)
    }

    /// H.265 is requested only when chosen and decodable in hardware here.
    var requestsHEVC: Bool { picture.codec == .h265 && hevcDecodeSupported }

    /// Loads the saved password of the entered network from the Keychain (at launch, and when the network name field
    /// is left).
    @objc func loadSavedPassword() {
        do {
            if let saved = try WiFiCredentials.password(for: networkNameField.text ?? "") {
                passwordField.text = saved
                openNetworkSwitch.isOn = saved.isEmpty
                passwordStatus = .loaded
            }
        } catch {
            passwordStatus = .readFailed
        }
        refresh()
    }

    /// Connect: stores the Wi-Fi password in the Keychain and the network name, audio choice and receiver name in
    /// UserDefaults. False (nothing else stored) when the Keychain refuses the password.
    func saveForConnect(_ config: ReceiverConfiguration) -> Bool {
        do { try WiFiCredentials.save(config.password, for: config.ssid) }
        catch { return false }
        passwordStatus = .saved
        UserDefaults.standard.set(config.ssid, forKey: "wifiSSID")
        UserDefaults.standard.set(audioSwitch.isOn, forKey: "speakerAudio")
        UserDefaults.standard.set(config.name, forKey: "receiverName")
        refresh()
        return true
    }

    /// Shows `problem` in the Wi-Fi section, scrolls to `field` (or the problem) and focuses the field. The host selects
    /// this tab first. `.resolution`: the problem is shown under Resolution and the list scrolls there (no focus).
    func reveal(_ field: Field?, problem text: String) {
        problem = (text, field)
        networkNameRow.isInvalid = field == .networkName
        passwordRow.isInvalid = field == .password
        loadViewIfNeeded()
        refresh()
        // After the tab switch has put this view in the window and the snapshot is laid out.
        DispatchQueue.main.async { [weak self] in self?.focusRevealed(field, retries: 3) }
    }

    /// Removes the problem row (Connect started, or the Wi-Fi details were edited).
    func clearProblem() {
        guard problem != nil else { return }
        problem = nil
        networkNameRow.isInvalid = false
        passwordRow.isInvalid = false
        refresh()
    }

    /// The window changed size, the picture options changed or a session ended: recomputes the "Picture:" line and
    /// reconfigures its row only when the text changed (never reloads a section, so an open menu or the keyboard is
    /// not disturbed). Called from the host's `viewDidLayoutSubviews`, so the list update runs on the next main-queue
    /// turn, outside that layout pass.
    func refreshPictureSummary() {
        let text = currentPictureSummary()
        guard text != pictureSummaryText else { return }
        pictureSummaryText = text
        scheduleRefresh()
    }

    private func currentPictureSummary() -> String {
        let size = pictureSize?() ?? PictureSizing.size(longSide: picture.longSide, aspect: picture.aspect, windowWidth: 0,
                                                        windowHeight: 0)
        return PictureSettings.summary(size: size, maxFPS: picture.maxFPS, codec: requestsHEVC ? .h265 : .h264)
    }

    // MARK: - Layout

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        pictureSummaryText = currentPictureSummary()
        setUpCollectionView()
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardDidShow),
                                               name: UIResponder.keyboardDidShowNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(concealPassword),
                                               name: UIApplication.willResignActiveNotification, object: nil)
        applyEnabledState()
        refresh()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshPictureSummary()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // In a window now: the Resolution menu can mark the tiers above this screen (no menu is open yet).
        if screenPixelLongSide != markedScreenLongSide { refreshResolutionMenu() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        concealPassword()
    }

    private func setUpControls() {
        passwordField.isSecureTextEntry = true
        applyControlTexts()
        networkNameField.returnKeyType = .next
        networkNameField.clearButtonMode = .whileEditing
        networkNameField.addTarget(self, action: #selector(networkNameChanged), for: .editingChanged)
        networkNameField.addTarget(self, action: #selector(loadSavedPassword), for: .editingDidEnd)

        passwordField.returnKeyType = .done
        passwordField.addTarget(self, action: #selector(wifiDetailsEdited), for: .editingChanged)
        passwordVisibilityButton.setImage(UIImage(systemName: "eye"), for: .normal)
        passwordVisibilityButton.addTarget(self, action: #selector(togglePasswordVisibility), for: .touchUpInside)

        receiverNameField.returnKeyType = .done

        for field in [networkNameField, passwordField, receiverNameField] { field.delegate = self }
        openNetworkSwitch.addTarget(self, action: #selector(wifiDetailsEdited), for: .valueChanged)
        refreshPictureRows()
        refreshDriveRow()
        refreshLanguageMenu()
    }

    /// The hosted rows' titles, subtitles, placeholders and VoiceOver labels (at init and on a language change).
    private func applyControlTexts() {
        networkNameRow.title = L("Network Name", "网络名称")
        networkNameField.placeholder = L("Required", "必填")
        passwordRow.title = L("Password", "密码")
        passwordField.placeholder = L("Required unless the network is open", "必填（开放网络除外）")
        passwordVisibilityButton.accessibilityLabel = passwordField.isSecureTextEntry
            ? L("Show Password", "显示密码") : L("Hide Password", "隐藏密码")
        openNetworkRow.title = L("Open Network", "开放网络")
        openNetworkRow.subtitle = L("The network has no password.", "此网络没有密码。")
        resolutionRow.title = L("Resolution", "分辨率")
        aspectRow.title = L("Aspect Ratio", "宽高比")
        aspectRow.subtitle = L("Adaptive follows the window’s shape. 9:16 and 3:4 are portrait pictures.",
                               "“自适应”跟随窗口的形状。9:16 和 3:4 是竖向画面。")
        frameRateRow.title = L("Frame Rate", "帧率")
        codecRow.title = L("Video Codec", "视频编码")
        driveRow.title = L("Driver’s Seat", "驾驶座")
        audioRow.title = L("Play Audio on This iPad", "在这台 iPad 上播放音频")   // no subtitle: the title says it all
        receiverNameRow.title = L("Name", "名称")
        languageRow.title = L("Language", "语言")
    }

    // MARK: - Language

    /// The interface language changed (`AppLanguageSettings.choose`, via the host): every text set once is set again —
    /// the title, the hosted rows, the menus, the content rows (reconfigured where their text changed) and the visible
    /// section headers and footers (the others are configured when they scroll in). A problem text from the host keeps
    /// its language until it is replaced.
    func applyLanguage() {
        navigationItem.title = L("Setup", "设置")
        applyControlTexts()
        refreshPictureRows()
        refreshDriveRow()
        refreshLanguageMenu()
        pictureSummaryText = currentPictureSummary()
        guard isViewLoaded, let collectionView, dataSource != nil else { return }
        refresh()
        invalidateCellSize(for: .aspect)   // its note changes length with the language
        for kind in [UICollectionView.elementKindSectionHeader, UICollectionView.elementKindSectionFooter] {
            for indexPath in collectionView.indexPathsForVisibleSupplementaryElements(ofKind: kind) {
                guard let view = collectionView.supplementaryView(forElementKind: kind, at: indexPath)
                        as? UICollectionViewListCell else { continue }
                configureSupplementary(view, kind: kind, section: indexPath.section)
            }
        }
    }

    /// Follow the system (nil), English or Simplified Chinese; the languages are named in their own language.
    private func refreshLanguageMenu() {
        let current = AppLanguageSettings.choice
        let options: [AppLanguage?] = [nil] + AppLanguage.allCases.map { Optional($0) }
        languageRow.button.menu = UIMenu(children: options.map { option in
            UIAction(title: option?.nativeName ?? L("System", "跟随系统"), state: option == current ? .on : .off) { _ in
                AppLanguageSettings.choose(option)
            }
        })
    }

    /// A section header or footer (list cells with the grouped header / footer configuration).
    private func configureSupplementary(_ view: UICollectionViewListCell, kind: String, section index: Int) {
        let header = kind == UICollectionView.elementKindSectionHeader
        let section = section(at: index)
        var content = header ? UIListContentConfiguration.groupedHeader() : UIListContentConfiguration.groupedFooter()
        content.text = header ? section?.header : section?.footer
        view.contentConfiguration = content
    }

    private func setUpCollectionView() {
        let layout = UICollectionViewCompositionalLayout { [weak self] index, environment in
            let section = self?.section(at: index)
            var configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
            configuration.headerMode = section?.header != nil ? .supplementary : .none
            configuration.footerMode = section?.footer != nil ? .supplementary : .none
            let layoutSection = NSCollectionLayoutSection.list(using: configuration, layoutEnvironment: environment)
            layoutSection.contentInsetsReference = .readableContent   // a centred column on the iPad's width
            return layoutSection
        }
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .systemGroupedBackground
        collectionView.keyboardDismissMode = .interactive
        // Hosted rows change height without a reconfigure (a subtitle appearing, Dynamic Type).
        collectionView.selfSizingInvalidation = .enabledIncludingConstraints
        collectionView.delegate = self
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        if #available(iOS 17.0, *) {
            // Without a keyboard the list runs to the bottom edge (its safe-area insets keep the content clear).
            view.keyboardLayoutGuide.usesBottomSafeArea = false
        }
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            // Keyboard avoidance: the list ends above the (docked) keyboard.
            collectionView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
        setContentScrollView(collectionView)

        let rowRegistration = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [weak self] cell, _, item in
            guard let row = self?.renderedRows[item] else { return }
            row.apply(to: cell, activityIndicator: nil)
        }
        let hostingRegistration = UICollectionView.CellRegistration<HostingListCell, Item> { [weak self] cell, _, item in
            guard let view = self?.hostedView(for: item) else { return }
            cell.host(view)
        }
        let headerRegistration = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionHeader) { [weak self] header, kind, indexPath in
            self?.configureSupplementary(header, kind: kind, section: indexPath.section)
        }
        let footerRegistration = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionFooter) { [weak self] footer, kind, indexPath in
            self?.configureSupplementary(footer, kind: kind, section: indexPath.section)
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { [weak self] collectionView, indexPath, item in
            if self?.hostedView(for: item) != nil {
                return collectionView.dequeueConfiguredReusableCell(using: hostingRegistration, for: indexPath, item: item)
            }
            return collectionView.dequeueConfiguredReusableCell(using: rowRegistration, for: indexPath, item: item)
        }
        dataSource.supplementaryViewProvider = { collectionView, kind, indexPath in
            if kind == UICollectionView.elementKindSectionHeader {
                return collectionView.dequeueConfiguredReusableSupplementary(using: headerRegistration, for: indexPath)
            }
            return collectionView.dequeueConfiguredReusableSupplementary(using: footerRegistration, for: indexPath)
        }
    }

    /// The section shown at `index` (from the snapshot; the declaration order is the fallback before the first apply).
    private func section(at index: Int) -> Section? {
        dataSource?.sectionIdentifier(for: index) ?? Section(rawValue: index)
    }

    private func hostedView(for item: Item) -> UIView? {
        switch item {
        case .networkName: return networkNameRow
        case .password: return passwordRow
        case .openNetwork: return openNetworkRow
        case .resolution: return resolutionRow
        case .aspect: return aspectRow
        case .frameRate: return frameRateRow
        case .codec: return codecRow
        case .driveSide: return driveRow
        case .audio: return audioRow
        case .receiverName: return receiverNameRow
        case .language: return languageRow
        case .locked, .problem, .passwordStatus, .forgetPassword, .ipAddress, .pictureSummary, .version: return nil
        }
    }

    /// Re-sizes the cell showing `item` (a hosted row whose content height changed); nothing while it is not shown.
    private func invalidateCellSize(for item: Item) {
        guard let collectionView, let indexPath = dataSource?.indexPath(for: item),
              let cell = collectionView.cellForItem(at: indexPath) else { return }
        cell.invalidateIntrinsicContentSize()
    }

    // MARK: - Refresh

    /// Coalesces refreshes requested during a layout pass into one on the next main-queue turn.
    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.refreshScheduled = false
            self?.refresh()
        }
    }

    private func refresh() {
        guard isViewLoaded, dataSource != nil else { return }
        var sections: [(Section, [Item])] = []
        if isLocked { sections.append((.locked, [.locked])) }
        var wifi: [Item] = [.networkName, .password, .openNetwork]
        if problem != nil, !isPictureProblem { wifi.append(.problem) }
        if passwordStatus != nil { wifi.append(.passwordStatus) }
        wifi += [.forgetPassword, .ipAddress]
        sections.append((.wifi, wifi))
        var pictureItems: [Item] = [.resolution]
        if isPictureProblem { pictureItems.append(.problem) }   // the iPhone refused the picture: right under Resolution
        // All six ratios are offered on every device (the app is only installed on iPads).
        pictureItems.append(.aspect)
        pictureItems += [.frameRate, .codec, .pictureSummary]
        sections.append((.picture, pictureItems))
        sections.append((.driving, [.driveSide]))
        sections.append((.audio, [.audio]))
        sections.append((.receiver, [.receiverName]))
        sections.append((.language, [.language]))
        sections.append((.about, [.version]))

        var rows: [Item: BridgeListRow] = [:]
        for (_, items) in sections {
            for item in items where hostedView(for: item) == nil { rows[item] = row(for: item) }
        }
        applySnapshot(sections, rows: rows)
    }

    /// Structural changes (rows appearing / disappearing) rebuild the snapshot; otherwise only rows whose content
    /// changed are reconfigured. Hosted controls are never reconfigured. (Same as the ESP32 screen.)
    private func applySnapshot(_ sections: [(Section, [Item])], rows: [Item: BridgeListRow]) {
        let changed = rows.compactMap { item, row in renderedRows[item] != nil && renderedRows[item] != row ? item : nil }
        renderedRows = rows
        let current = dataSource.snapshot()
        let structureChanged = current.sectionIdentifiers != sections.map(\.0)
            || sections.contains { section, items in current.itemIdentifiers(inSection: section) != items }
        if structureChanged {
            var snapshot = NSDiffableDataSourceSnapshot<Section, Item>()
            for (section, items) in sections {
                snapshot.appendSections([section])
                snapshot.appendItems(items, toSection: section)
            }
            let existing = Set(current.itemIdentifiers)
            snapshot.reconfigureItems(changed.filter { existing.contains($0) })
            dataSource.apply(snapshot, animatingDifferences: current.numberOfItems > 0 && view.window != nil)
        } else if !changed.isEmpty {
            var snapshot = current
            snapshot.reconfigureItems(changed)
            dataSource.apply(snapshot, animatingDifferences: false)
        }
    }

    private func row(for item: Item) -> BridgeListRow {
        switch item {
        case .locked:
            return BridgeListRow(style: .summary,
                                 text: L("Settings can’t be changed while CarPlay is connected.", "CarPlay 连接期间无法更改设置。"),
                                 secondaryText: L("Disconnect to change them. Changes apply at the next Connect.",
                                                  "断开连接后即可更改。更改在下次连接时生效。"),
                                 symbol: "lock.fill", tone: .idle)
        case .problem:
            return BridgeListRow(style: .note, text: problem?.text ?? "", symbol: "exclamationmark.circle.fill", tone: .failure)
        case .passwordStatus:
            let failure = passwordStatus?.isFailure ?? false
            return BridgeListRow(style: .note, text: passwordStatus?.text ?? "",
                                 symbol: failure ? "exclamationmark.circle.fill" : "key.fill",
                                 tone: failure ? .failure : nil)
        case .forgetPassword:
            return BridgeListRow(style: .destructive, text: L("Forget Saved Password", "删除已存储的密码"), isEnabled: !isLocked)
        case .ipAddress:
            return BridgeListRow(style: .value, text: L("IP Address", "IP 地址"),
                                 secondaryText: receiverAddress ?? L("Not available", "不可用"),
                                 numeric: true)
        case .pictureSummary:
            return BridgeListRow(style: .note, text: pictureSummaryText, tone: .ready)
        case .version:
            return BridgeListRow(style: .value, text: L("Version", "版本"), secondaryText: BundleVersion.display, numeric: true)
        case .networkName, .password, .openNetwork, .resolution, .aspect, .frameRate, .codec, .driveSide,
             .audio, .receiverName, .language:
            return BridgeListRow(style: .note, text: "")   // hosted; never rendered as a row
        }
    }

    // MARK: - Enabled state

    /// Every control follows `isLocked` (the former `setEditing`).
    private func applyEnabledState() {
        let enabled = !isLocked
        for row in [networkNameRow, passwordRow, receiverNameRow] {
            row.field.isEnabled = enabled
            row.field.textColor = enabled ? .label : .secondaryLabel
            row.titleLabel.textColor = enabled ? .label : .secondaryLabel
        }
        passwordVisibilityButton.isEnabled = enabled
        openNetworkRow.isEnabled = enabled
        audioRow.isEnabled = enabled
        for row in [resolutionRow, aspectRow, frameRateRow, codecRow, driveRow] { row.isEnabled = enabled }
    }

    // MARK: - Picture

    /// Menus and selections from `picture`, then the "Picture:" line.
    private func refreshPictureRows() {
        refreshResolutionMenu()
        aspectRow.button.menu = UIMenu(children: PictureAspect.allCases.map { aspect in
            UIAction(title: aspect == .adaptive ? L("Adaptive (fill this window)", "自适应（填满此窗口）")
                                                : L("Fixed \(aspect.title)", "固定 \(aspect.title)"),
                     state: aspect == picture.aspect ? .on : .off) { [weak self] _ in self?.pictureChanged { $0.aspect = aspect } }
        })
        frameRateRow.button.menu = UIMenu(children: PictureSettings.frameRateOptions.map { fps in
            UIAction(title: "\(fps) fps", state: fps == picture.maxFPS ? .on : .off) { [weak self] _ in
                self?.pictureChanged { $0.maxFPS = fps }
            }
        })
        let shownCodec: PictureCodec = requestsHEVC ? .h265 : .h264
        codecRow.button.menu = UIMenu(children: PictureCodec.allCases.map { codec in
            let unavailable = codec == .h265 && !hevcDecodeSupported
            return UIAction(title: codec.title, subtitle: unavailable ? L("Not supported by this iPad", "这台 iPad 不支持") : nil,
                            attributes: unavailable ? .disabled : [], state: codec == shownCodec ? .on : .off) { [weak self] _ in
                self?.pictureChanged { $0.codec = codec }
            }
        })
        let codecNote = hevcDecodeSupported ? nil : L("This iPad cannot decode H.265 in hardware, so H.264 is always used.",
                                                      "这台 iPad 无法硬件解码 H.265，因此始终使用 H.264。")
        if codecRow.subtitle != codecNote {
            codecRow.subtitle = codecNote
            invalidateCellSize(for: .codec)
        }
        refreshPictureSummary()
    }

    /// Every long side offered; those at or above the long side of this iPad's screen in pixels carry a note (a sharper
    /// picture than the screen can show only costs Wi-Fi bandwidth). The screen is known once the view is in a window
    /// (`viewDidAppear` rebuilds the menu then); before that no tier is marked.
    private func refreshResolutionMenu() {
        let screenLongSide = screenPixelLongSide
        markedScreenLongSide = screenLongSide
        resolutionRow.button.menu = UIMenu(children: PictureSettings.longSideOptions.map { long in
            let aboveScreen = screenLongSide.map { long >= $0 } ?? false
            return UIAction(title: long == PictureSettings.standard.longSide ? L("\(long) (default)", "\(long)（默认）") : "\(long)",
                            subtitle: aboveScreen ? L("Above this iPad’s screen", "超过这台 iPad 的屏幕") : nil,
                            state: long == picture.longSide ? .on : .off) { [weak self] _ in
                self?.pictureChanged { $0.longSide = long }
            }
        })
    }

    /// The long side of this iPad's screen in pixels (`nativeBounds` does not turn with the device), or nil while the
    /// view is not in a window.
    private var screenPixelLongSide: Int? {
        guard let bounds = viewIfLoaded?.window?.windowScene?.screen.nativeBounds,
              bounds.width > 0, bounds.height > 0 else { return nil }
        return Int(max(bounds.width, bounds.height))
    }

    private func pictureChanged(_ change: (inout PictureSettings) -> Void) {
        guard !isLocked else { refreshPictureRows(); return }
        change(&picture)
        picture.save(to: UserDefaults.standard)
        refreshPictureRows()
        clearPictureProblem()   // the refused picture is no longer what Connect would ask for
    }

    /// A picture option changed while the iPhone's refusal of the picture was shown: the row goes, and the host is told
    /// (`onPictureProblemCleared`) so the phone's card drops the same text. Nothing when no picture problem is shown.
    private func clearPictureProblem() {
        guard isPictureProblem else { return }
        clearProblem()
        onPictureProblemCleared?()
    }

    // MARK: - Driving

    private func refreshDriveRow() {
        driveRow.button.menu = UIMenu(children: [false, true].map { right in
            UIAction(title: right ? L("Right-hand drive", "右舵") : L("Left-hand drive (default)", "左舵（默认）"), state: right == rightHandDrive ? .on : .off) { [weak self] _ in
                self?.driveChanged(rightHand: right)
            }
        })
    }

    private func driveChanged(rightHand: Bool) {
        guard !isLocked else { refreshDriveRow(); return }
        rightHandDrive = rightHand
        UserDefaults.standard.set(rightHand, forKey: "rightHandDrive")
        refreshDriveRow()
    }

    // MARK: - Wi-Fi

    /// A new network name: its password is not known yet (the Keychain is read when the field is left).
    @objc private func networkNameChanged() {
        passwordField.text = ""
        openNetworkSwitch.isOn = false
        passwordStatus = nil
        if !isPictureProblem { clearProblem() }
        onNetworkNameChanged?()
        refresh()
    }

    /// Editing the Wi-Fi details clears a Wi-Fi problem, not the iPhone's refusal of the picture.
    @objc private func wifiDetailsEdited() { if !isPictureProblem { clearProblem() } }

    private func forgetPassword() {
        guard !isLocked else { return }
        do {
            try WiFiCredentials.forget(networkNameField.text ?? "")
            passwordField.text = ""
            passwordStatus = .removed
        } catch {
            passwordStatus = .removeFailed
        }
        refresh()
    }

    @objc private func togglePasswordVisibility() {
        let text = passwordField.text
        passwordField.isSecureTextEntry.toggle()
        // Re-set the text so a secure field does not wipe it on the next keystroke.
        passwordField.text = nil
        passwordField.text = text
        let hidden = passwordField.isSecureTextEntry
        passwordVisibilityButton.setImage(UIImage(systemName: hidden ? "eye" : "eye.slash"), for: .normal)
        passwordVisibilityButton.accessibilityLabel = hidden ? L("Show Password", "显示密码") : L("Hide Password", "隐藏密码")
    }

    /// Hides a revealed password again (leaving the tab, the app resigning active).
    @objc private func concealPassword() {
        guard !passwordField.isSecureTextEntry else { return }
        togglePasswordVisibility()
    }

    // MARK: - Reveal and keyboard

    private func focusRevealed(_ field: Field?, retries: Int) {
        guard isViewLoaded, let collectionView, let dataSource else { return }
        guard view.window != nil else {
            if retries > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.focusRevealed(field, retries: retries - 1)
                }
            }
            return
        }
        let item: Item
        switch field {
        case .networkName: item = .networkName
        case .password: item = .password
        case .resolution: item = .resolution   // the problem row is directly below it
        case nil: item = .problem
        }
        collectionView.layoutIfNeeded()
        if let indexPath = dataSource.indexPath(for: item) {
            collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
            collectionView.layoutIfNeeded()
        }
        switch field {
        case .networkName: networkNameField.becomeFirstResponder()
        case .password: passwordField.becomeFirstResponder()
        case .resolution, nil: break
        }
    }

    @objc private func keyboardDidShow() { scrollFocusedFieldVisible() }

    /// Keeps the row of the focused field visible above the keyboard.
    private func scrollFocusedFieldVisible() {
        guard isViewLoaded, view.window != nil else { return }
        let fields: [(UITextField, Item)] = [(networkNameField, .networkName), (passwordField, .password),
                                             (receiverNameField, .receiverName)]
        guard let item = fields.first(where: { $0.0.isFirstResponder })?.1,
              let indexPath = dataSource.indexPath(for: item),
              let attributes = collectionView.layoutAttributesForItem(at: indexPath) else { return }
        collectionView.scrollRectToVisible(attributes.frame.insetBy(dx: 0, dy: -12), animated: true)
    }

    // MARK: - UITextFieldDelegate

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        if textField === networkNameField {
            passwordField.becomeFirstResponder()
        } else {
            textField.resignFirstResponder()
        }
        return true
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        DispatchQueue.main.async { [weak self] in self?.scrollFocusedFieldVisible() }
    }

    // MARK: - UICollectionViewDelegate

    func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool {
        isSelectable(dataSource.itemIdentifier(for: indexPath))
    }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        isSelectable(dataSource.itemIdentifier(for: indexPath))
    }

    /// Content rows per their state; a tap on a text field row focuses its field.
    private func isSelectable(_ item: Item?) -> Bool {
        guard let item else { return false }
        switch item {
        case .networkName, .password, .receiverName: return !isLocked
        default: return renderedRows[item]?.isSelectable ?? false
        }
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let item = dataSource.itemIdentifier(for: indexPath) else { return }
        switch item {
        case .networkName: networkNameField.becomeFirstResponder()
        case .password: passwordField.becomeFirstResponder()
        case .receiverName: receiverNameField.becomeFirstResponder()
        case .forgetPassword: forgetPassword()
        default: break
        }
    }
}
