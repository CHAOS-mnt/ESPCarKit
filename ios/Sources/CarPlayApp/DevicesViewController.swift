// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// The Display tab: the ESP32 card on the left, a thin vertical divider, the iPhone cards on the right (regular width);
// stacked in one scrolling column in compact width (Split View, Slide Over, portrait iPad mini).
//
// - Nothing paired: an empty ESP32 placeholder ("Pair") and an empty iPhone placeholder ("Add iPhone", disabled until
//   the ESP32 is paired). Paired = a bridge key is stored (or the Keychain cannot be read right now).
// - Paired: the ESP32 card (tap → `BridgeDetailViewController`), one card per added iPhone (Connect / Cancel, progress,
//   Pair Again…, Delete iPhone…) and an "Add iPhone" card after the last one (→ `AddPhoneViewController`).
// - Connect / Cancel are handed to the host (`ReceiverViewController` owns the receiver); this screen only shows the
//   progress, derived from the coordinator's status by `DeviceCardLogic` (DeviceModel package).
//
// Refresh discipline (as on the bridge screens): a 2 Hz timer while this tab is on screen; card views are created once
// per device and updated in place only when their derived content changed; the layout is rebuilt only when cards
// appear or disappear.
//
// Also handled here, because this screen lives as long as the app: the bridge's PAIRING_CONFIRM_REQUESTs (forwarded to
// the Add iPhone sheet while it is open — it accepts only the chosen iPhone's — otherwise the request is rejected automatically). Bond deletions of removed
// phones are queued in the coordinator's `PhoneStore` and run by the coordinator whenever the bridge link is ready.
import UIKit
import ESPBridge
import DeviceModel
import AppLocalization

final class DevicesViewController: UIViewController {
    // MARK: Host interface (set by ReceiverViewController)

    /// Connect was tapped on a phone card.
    var onConnect: ((StoredPhone) -> Void)?
    /// Cancel / Disconnect on the connecting / connected card.
    var onCancel: (() -> Void)?
    /// The receiver runs (started by Connect) for this phone.
    var sessionPhoneID: UUID? { didSet { refresh() } }
    /// Shown as a banner above the cards (e.g. the accessory identity files are missing); disables Connect.
    var setupProblem: String? { didSet { refresh() } }
    /// A problem of the last Connect attempt found by the app itself (e.g. no Wi-Fi password), shown on that card.
    var connectProblem: (phoneID: UUID, text: String)? { didSet { refresh() } }
    /// One line under the iPhones header ("CarPlay uses the Wi-Fi network “…”").
    var networkNote: String? { didSet { if isViewLoaded { networkLabel.text = networkNote; networkLabel.isHidden = networkNote == nil } } }

    let coordinator: WirelessBridgeCoordinator
    let phoneStore: PhoneStore

    // MARK: Views

    private let leftScroll = UIScrollView()
    private let rightScroll = UIScrollView()
    private let divider = UIView()
    private let columns = UIStackView()
    private let bridgeColumn = UIStackView()
    private let phoneColumn = UIStackView()
    private let rightContent = UIStackView()
    private let banner = UILabel()
    private let bannerContainer = UIView()
    private let networkLabel = CardStyle.label(.footnote, color: .secondaryLabel)
    private let bridgeHeader = CardStyle.label(.title2, weight: .bold)
    private let phonesHeader = CardStyle.label(.title2, weight: .bold)
    private let bridgePlaceholder = PlaceholderCardView(
        symbol: "cpu", title: "ESP32",
        message: L("Pair the ESP32 bridge to get started.", "配对 ESP32 桥接器即可开始使用。"),
        buttonTitle: L("Pair", "配对"), buttonImage: "plus")
    private let bridgeCard = BridgeCardView()
    private let bridgeSlot = UIView()
    private let phoneGrid = CardGridView()
    private let addPhoneCard = PlaceholderCardView(
        symbol: "iphone", title: "iPhone",
        message: L("Add your iPhone. It needs no app.", "添加你的 iPhone。iPhone 无需安装 App。"),
        buttonTitle: L("Add iPhone", "添加 iPhone"), buttonImage: "plus")
    private var phoneCards: [UUID: PhoneCardView] = [:]
    private var compact: Bool?
    private var showsBridgeCard: Bool?
    private var leftColumnWidth: [NSLayoutConstraint] = []

    // MARK: State

    private var refreshTimer: Timer?
    private weak var addPhoneFlow: AddPhoneViewController?
    private weak var pairingAlert: UIAlertController?
    private var presentedPairing: BridgePairingRequest?
    /// An action waiting for the bridge link (Pair Again on a phone while the bridge was not connected).
    private var whenReady: (action: () -> Void, deadline: Date, failure: () -> Void)?
    /// Pair Again connected the bridge itself: it is disconnected again once the repair is over (the phone's RFCOMM
    /// session opened, or `repairWatchSeconds` passed), unless the receiver was started meanwhile.
    private var repairWatch: (address: BDAddr, deadline: Date)?
    private var repairTimer: Timer?
    private static let repairWatchSeconds: TimeInterval = 60
    private static let lastBridgeNameKey = WirelessBridgeCoordinator.lastBridgeNameDefaultsKey
    private let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    init(coordinator: WirelessBridgeCoordinator, phoneStore: PhoneStore) {
        self.coordinator = coordinator
        self.phoneStore = phoneStore
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: - Layout

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground

        banner.font = .preferredFont(forTextStyle: .subheadline)
        banner.adjustsFontForContentSizeCategory = true
        banner.numberOfLines = 0
        banner.textColor = .label
        bannerContainer.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.15)
        Glass.applyCorners(to: bannerContainer, radius: 16)
        let bannerIcon = UIImageView(image: UIImage(systemName: "exclamationmark.triangle.fill"))
        bannerIcon.tintColor = .systemOrange
        bannerIcon.setContentHuggingPriority(.required, for: .horizontal)
        bannerIcon.isAccessibilityElement = false
        let bannerStack = UIStackView(arrangedSubviews: [bannerIcon, banner])
        bannerStack.spacing = 10
        bannerStack.alignment = .firstBaseline
        bannerStack.translatesAutoresizingMaskIntoConstraints = false
        bannerContainer.addSubview(bannerStack)
        NSLayoutConstraint.activate([
            bannerStack.leadingAnchor.constraint(equalTo: bannerContainer.leadingAnchor, constant: 14),
            bannerStack.trailingAnchor.constraint(equalTo: bannerContainer.trailingAnchor, constant: -14),
            bannerStack.topAnchor.constraint(equalTo: bannerContainer.topAnchor, constant: 12),
            bannerStack.bottomAnchor.constraint(equalTo: bannerContainer.bottomAnchor, constant: -12),
        ])
        bannerContainer.isHidden = true

        bridgeColumn.axis = .vertical
        bridgeColumn.spacing = 12
        bridgeHeader.accessibilityTraits = .header
        phonesHeader.accessibilityTraits = .header
        bridgeColumn.addArrangedSubview(bridgeHeader)
        bridgeColumn.addArrangedSubview(bridgeSlot)
        bridgePlaceholder.onTap = { [weak self] in self?.showBridgePairing() }
        bridgeCard.addAction(UIAction { [weak self] _ in self?.showBridgeDetail() }, for: .touchUpInside)

        phoneColumn.axis = .vertical
        phoneColumn.spacing = 12
        networkLabel.text = networkNote
        networkLabel.isHidden = networkNote == nil
        // Header → cards with the same spacing as the ESP32 column, so the first cards of both columns line up; the
        // network note follows the cards.
        phoneColumn.addArrangedSubview(phonesHeader)
        phoneColumn.addArrangedSubview(phoneGrid)
        phoneColumn.addArrangedSubview(networkLabel)
        addPhoneCard.onTap = { [weak self] in self?.showAddPhone() }

        rightContent.axis = .vertical
        rightContent.spacing = 28
        rightContent.addArrangedSubview(bannerContainer)
        rightContent.addArrangedSubview(phoneColumn)

        divider.backgroundColor = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.widthAnchor.constraint(equalToConstant: 1 / max(UIScreen.main.scale, 1)).isActive = true

        for scroll in [leftScroll, rightScroll] {
            scroll.alwaysBounceVertical = true
            scroll.translatesAutoresizingMaskIntoConstraints = false
        }
        Self.embed(bridgeColumn, in: leftScroll)
        Self.embed(rightContent, in: rightScroll)

        columns.axis = .horizontal
        columns.alignment = .fill
        columns.translatesAutoresizingMaskIntoConstraints = false
        columns.addArrangedSubview(leftScroll)
        columns.addArrangedSubview(divider)
        columns.addArrangedSubview(rightScroll)
        view.addSubview(columns)
        let leftWidth = leftScroll.widthAnchor.constraint(equalTo: view.widthAnchor, multiplier: 0.36)
        leftWidth.priority = .defaultHigh
        leftColumnWidth = [leftWidth, leftScroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 320),
                           leftScroll.widthAnchor.constraint(lessThanOrEqualToConstant: 440)]
        // Both columns and the divider end at the safe area: above a bottom tab bar (and below a top one), never
        // running through or behind it.
        NSLayoutConstraint.activate([
            columns.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            columns.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            columns.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            columns.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        applySizeClass()
        applyFixedTexts()
        refresh()
    }

    /// The texts set once, not by `refresh`: the section headers and the placeholder cards' title, button and ESP32
    /// message (the iPhone card's message follows the state in `refresh`). Called from `viewDidLoad` and `applyLanguage`.
    private func applyFixedTexts() {
        bridgeHeader.text = L("ESP32 Bridge", "ESP32 桥接器")
        phonesHeader.text = L("iPhones", "iPhone")
        bridgePlaceholder.setTexts(title: "ESP32", message: L("Pair the ESP32 bridge to get started.", "配对 ESP32 桥接器即可开始使用。"),
                                   buttonTitle: L("Pair", "配对"))
        addPhoneCard.setTexts(title: "iPhone", message: addPhoneMessage(), buttonTitle: L("Add iPhone", "添加 iPhone"))
    }

    /// `content` fills the scroll view's width (minus margins) and scrolls vertically.
    private static func embed(_ content: UIView, in scroll: UIScrollView) {
        content.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 24),
            content.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            content.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 24),
            content.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -24),
        ])
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.horizontalSizeClass != traitCollection.horizontalSizeClass
            || previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            applySizeClass()
        }
    }

    /// Regular width: two columns with the divider. Compact width (or accessibility text sizes): one scrolling column,
    /// the ESP32 section first.
    private func applySizeClass() {
        let isCompact = traitCollection.horizontalSizeClass == .compact
            || traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        guard isCompact != compact else { return }
        compact = isCompact
        bridgeColumn.removeFromSuperview()
        if isCompact {
            NSLayoutConstraint.deactivate(leftColumnWidth)
            rightContent.insertArrangedSubview(bridgeColumn, at: 1)
            leftScroll.isHidden = true
            divider.isHidden = true
        } else {
            Self.embed(bridgeColumn, in: leftScroll)
            leftScroll.isHidden = false
            divider.isHidden = false
            NSLayoutConstraint.activate(leftColumnWidth)
        }
    }

    // MARK: - Appearance and refresh

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        startObserving()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    /// The host shows / hides this tab: refresh only while it is visible.
    func setVisible(_ visible: Bool) {
        if visible {
            startObserving()
        } else {
            refreshTimer?.invalidate()
            refreshTimer = nil
        }
    }

    private func startObserving() {
        coordinator.onPairingRequest = { [weak self] request in self?.handlePairingRequest(request) }
        coordinator.onPairingComplete = { [weak self] address, success in self?.handlePairingComplete(address, success) }
        if refreshTimer == nil {
            refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        }
        refresh()
    }

    private func tick() {
        guard viewIfLoaded?.window != nil, !view.isHidden else { return }
        refresh()
    }

    /// Builds the card model input from the coordinator's status (the app-side half of `DeviceCardLogic`).
    func statusInput(_ s: WirelessBridgeStatus) -> DeviceStatusInput {
        let t = s.transport
        var input = Self.bridgeStatusInput(s)
        let rfcommWords = t.rfcommState.split(separator: " ", maxSplits: 1).map(String.init)
        switch rfcommWords.first {
        case "OPEN": input.phoneLink = .open(t.sessionRemoteAddress.flatMap(BDAddr.init(string:)))
        case "CONNECTING": input.phoneLink = .connecting(rfcommWords.count > 1 ? BDAddr(string: rfcommWords[1]) : nil)
        default: input.phoneLink = .idle
        }
        if let hint = coordinator.transport.failureHint {
            input.phoneHint = hint.userText.current
            input.phoneHintAddress = hint.address
            input.phoneHintSuggestsDeletingBond = hint.suggestsDeletingBond
        }
        input.receiverRunning = sessionPhoneID != nil
        input.sessionPhone = sessionPhoneID.flatMap { phoneStore.phone(id: $0)?.bdAddr }
        if let session = s.session {
            switch session.stage {
            case .stopped: input.bootstrap = .none
            case .waitingForTransport: input.bootstrap = .waiting
            case .linking, .identifying, .authenticating, .ready, .wifiConfigurationSent: input.bootstrap = .linking
            case .sessionRequested, .transportNotified, .postTransportWiFiConfigurationSent: input.bootstrap = .invited
            case .identificationRejected, .authenticationFailed, .linkFailed:
                input.bootstrap = .failed(BridgeStatusPresentation.bootstrapFailureText(stage: session.stage,
                                                                                        lastError: session.lastError))
            }
        }
        input.controlConnections = s.receiver.controlConnections
        input.videoFrames = s.receiver.videoFrames
        input.fastRefitActive = s.fastRefitActive
        input.invitationUnanswered = s.invitationUnanswered
        return input
    }

    /// The bridge half of the card input: everything the ESP32 card (and the ESP32 screen's header and Diagnostics,
    /// `BridgeDetailLogic`) derive from; the phone and session fields are left at their defaults.
    static func bridgeStatusInput(_ s: WirelessBridgeStatus) -> DeviceStatusInput {
        let t = s.transport
        var input = DeviceStatusInput()
        input.bridgeKeyStored = t.pskStored
        input.keychainUnreadable = s.configuration.pskUnavailable
        input.bridgePairing = t.pairing.isActive
        input.bridgeKeyRejected = t.needsPairing
        input.bridgeUnsupportedText = t.unsupportedBridge?.userText.current
        if t.linkReady {
            input.bridgeLink = .ready
        } else if t.transportState.hasPrefix("failed") {
            let why = t.transportState.hasPrefix("failed: ") ? String(t.transportState.dropFirst("failed: ".count)) : nil
            input.bridgeLink = .failed(t.lastError?.current ?? why ?? L("The bridge could not be reached.", "无法连接桥接器。"))
        } else if t.transportState == "connecting" {
            input.bridgeLink = t.bridgeNotFound ? .searching : .connecting(reconnecting: t.reconnectAttempts > 0)
        } else {
            input.bridgeLink = .idle
        }
        input.bridgeBluetoothProblem = bluetoothProblem(t.ble.bluetoothState)
        input.connectPending = s.connectPending
        return input
    }

    func refresh() {
        guard isViewLoaded else { return }
        let status = coordinator.status
        let input = statusInput(status)
        rememberBridgeName(status)
        runPendingBridgeWork(status)
        if let pending = status.pendingPairing, pending != presentedPairing { handlePairingRequest(pending) }

        if bannerContainer.isHidden != (setupProblem == nil) || banner.text != setupProblem {
            banner.text = setupProblem
            CardStyle.animate { self.bannerContainer.isHidden = self.setupProblem == nil }
        }

        // ESP32 side.
        let bridgeState = DeviceCardLogic.bridgeCard(input)
        setBridgeCardShown(bridgeState != nil)
        if let bridgeState {
            bridgeCard.apply(BridgeCardContent(name: Self.bridgeName(status), state: bridgeState))
        }

        // iPhone side.
        let paired = input.bridgePaired
        var cards: [UIView] = []
        var seen = Set<UUID>()
        for phone in phoneStore.phones {
            seen.insert(phone.id)
            let card = phoneCards[phone.id] ?? makePhoneCard(for: phone.id)
            guard let address = phone.bdAddr else { continue }
            var state = DeviceCardLogic.phoneCard(address: address, input)
            if setupProblem != nil, case .connect = state.action { state.action = .connect(enabled: false) }
            let local = connectProblem.flatMap { $0.phoneID == phone.id && sessionPhoneID == nil ? $0.text : nil }
            card.apply(PhoneCardContent(name: phone.displayName, lastConnected: lastConnectedText(phone), state: state,
                                        localProblem: local, deleteEnabled: state.canDelete))
            cards.append(card)
        }
        for id in phoneCards.keys where !seen.contains(id) {
            phoneCards[id]?.removeFromSuperview()
            phoneCards[id] = nil
        }
        addPhoneCard.isActionEnabled = paired && !phoneStore.isFull && sessionPhoneID == nil
        addPhoneCard.setMessage(addPhoneMessage(paired: paired))
        cards.append(addPhoneCard)
        if cards != phoneGrid.cards {
            let first = phoneGrid.cards.isEmpty
            if first || UIAccessibility.isReduceMotionEnabled {
                phoneGrid.setCards(cards)
            } else {
                UIView.transition(with: phoneGrid, duration: 0.3, options: [.transitionCrossDissolve, .allowUserInteraction]) {
                    self.phoneGrid.setCards(cards)
                }
            }
        }
    }

    /// The guidance line of the "Add iPhone" card for the current state.
    private func addPhoneMessage(paired: Bool? = nil) -> String {
        let paired = paired ?? statusInput(coordinator.status).bridgePaired
        let max = PhoneStore.maximumPhones
        if !paired { return L("Available once the ESP32 is paired.", "配对 ESP32 后可用。") }
        if sessionPhoneID != nil { return L("Available when CarPlay is not running.", "CarPlay 未运行时可用。") }
        if phoneStore.isFull {
            return L("This app keeps up to \(max) iPhones (the bridge stores \(max) Bluetooth pairings). Delete one to add another.",
                     "此 App 最多可添加 \(max) 部 iPhone（桥接器可存储 \(max) 个蓝牙配对）。请删除一部后再添加。")
        }
        return phoneStore.phones.isEmpty ? L("Add your iPhone. It needs no app.", "添加你的 iPhone。iPhone 无需安装 App。")
                                         : L("Add another iPhone.", "添加另一部 iPhone。")
    }

    /// Placeholder ↔ device card, cross-dissolved (instant with Reduce Motion). Not paired: the ESP32 detail screen is
    /// closed too (it only exists while paired) — checked on every refresh, see `closeBridgeDetailIfUnpaired`.
    private func setBridgeCardShown(_ shown: Bool) {
        defer { if !shown { closeBridgeDetailIfUnpaired() } }
        guard shown != showsBridgeCard else { return }
        let animated = showsBridgeCard != nil && !UIAccessibility.isReduceMotionEnabled
        showsBridgeCard = shown
        let swap = {
            self.bridgeSlot.subviews.forEach { $0.removeFromSuperview() }
            let card: UIView = shown ? self.bridgeCard : self.bridgePlaceholder
            card.translatesAutoresizingMaskIntoConstraints = false
            self.bridgeSlot.addSubview(card)
            NSLayoutConstraint.activate([
                card.leadingAnchor.constraint(equalTo: self.bridgeSlot.leadingAnchor),
                card.trailingAnchor.constraint(equalTo: self.bridgeSlot.trailingAnchor),
                card.topAnchor.constraint(equalTo: self.bridgeSlot.topAnchor),
                card.bottomAnchor.constraint(equalTo: self.bridgeSlot.bottomAnchor),
            ])
        }
        if animated {
            UIView.transition(with: bridgeSlot, duration: 0.35, options: [.transitionCrossDissolve, .allowUserInteraction],
                              animations: swap)
        } else {
            swap()
        }
    }

    /// Forgotten (or the key vanished): the ESP32 detail screen only exists while paired, so it is closed — together with
    /// anything presented over it — by its presenter. Not while a presentation transition runs (e.g. Forget's action
    /// sheet still animating away: UIKit would ignore the request, and dismissing the navigation controller would only
    /// dismiss that action sheet); the next refresh (2 Hz) tries again, so it never stays open.
    private func closeBridgeDetailIfUnpaired() {
        guard let detail = presentedChain().compactMap({ $0 as? UINavigationController }).first(where: {
            ($0.viewControllers.first as? BridgeDetailViewController)?.mode == .detail
        }), !detail.isBeingDismissed, !detail.isBeingPresented, detail.transitionCoordinator == nil,
              let presenter = detail.presentingViewController else { return }
        if let over = detail.presentedViewController, over.isBeingDismissed || over.isBeingPresented { return }
        presenter.dismiss(animated: true)
    }

    private func makePhoneCard(for id: UUID) -> PhoneCardView {
        let card = PhoneCardView()
        card.onConnect = { [weak self] in
            guard let self, let phone = self.phoneStore.phone(id: id) else { return }
            self.connectProblem = nil
            self.onConnect?(phone)
            self.refresh()
        }
        card.onCancel = { [weak self] in self?.onCancel?() }
        // The Delete confirmation points at the card's ••• button (also when chosen from the context menu).
        card.onDelete = { [weak self, weak card] in self?.confirmDelete(id, from: card?.menuAnchor) }
        card.onRepair = { [weak self, weak card] in self?.confirmRepair(id, from: card?.menuAnchor) }
        phoneCards[id] = card
        return card
    }

    /// nil when the phone was never connected (nothing is shown: a new phone is not a problem).
    private func lastConnectedText(_ phone: StoredPhone) -> String? {
        guard let date = phone.lastConnectedAt else { return nil }
        if Date().timeIntervalSince(date) < 60 { return L("Last connected just now", "上次连接：刚刚") }
        relativeFormatter.locale = AppLocalization.language.displayLocale
        let ago = relativeFormatter.localizedString(for: date, relativeTo: Date())
        return L("Last connected \(ago)", "上次连接：\(ago)")
    }

    // MARK: - ESP32 texts

    /// Only from a ready link (a name left over in the status after Forget This Bridge must not be stored again).
    private func rememberBridgeName(_ s: WirelessBridgeStatus) {
        guard s.transport.linkReady, s.transport.pskStored, let name = s.transport.bridgeName, !name.isEmpty,
              UserDefaults.standard.string(forKey: Self.lastBridgeNameKey) != name else { return }
        UserDefaults.standard.set(name, forKey: Self.lastBridgeNameKey)
    }

    /// The bridge's reported name, or the one remembered from its last connection (also the ESP32 screen's header).
    static func bridgeName(_ s: WirelessBridgeStatus) -> String {
        if let name = s.transport.bridgeName, !name.isEmpty { return name }
        if let stored = UserDefaults.standard.string(forKey: Self.lastBridgeNameKey) { return stored }
        return L("ESP32 Bridge", "ESP32 桥接器")
    }

    /// The iPad's Bluetooth state (`BLEBridgeCarrierStatus.bluetoothState`, known once the Bluetooth LE carrier has
    /// looked for a bridge) as guidance; nil when it is on or not known.
    static func bluetoothProblem(_ state: String?) -> String? {
        switch state {
        case "off":
            return L("Bluetooth is off on this iPad. Turn it on in Control Center or Settings > Bluetooth.",
                     "这台 iPad 的蓝牙已关闭。请在控制中心或“设置”>“蓝牙”中打开。")
        case "unauthorized":
            return L("This app is not allowed to use Bluetooth. Allow it in Settings > Apps > ESPCarKit > Bluetooth.",
                     "此 App 未获准使用蓝牙。请在“设置”>“App”>“ESPCarKit”>“蓝牙”中允许。")
        case "unsupported":
            return L("This iPad cannot use Bluetooth LE, which the ESP32 needs.", "这台 iPad 无法使用 ESP32 所需的低功耗蓝牙。")
        default:
            return nil
        }
    }

    // MARK: - Navigation

    private func showBridgeDetail() {
        presentBridgeScreen(mode: .detail)
    }

    private func showBridgePairing() {
        presentBridgeScreen(mode: .pairing)
    }

    private func presentBridgeScreen(mode: BridgeDetailViewController.Mode) {
        guard nothingPresented else { return }
        let detail = BridgeDetailViewController(coordinator: coordinator, mode: mode)
        detail.onForgetBridge = { [weak self] in self?.refresh() }
        let navigation = UINavigationController(rootViewController: detail)
        navigation.navigationBar.prefersLargeTitles = true
        navigation.modalPresentationStyle = mode == .pairing ? .formSheet : .pageSheet
        present(navigation, animated: true)
    }

    private func showAddPhone() {
        guard nothingPresented else { return }
        let flow = AddPhoneViewController(coordinator: coordinator, phoneStore: phoneStore)
        flow.onFinished = { [weak self] _ in self?.refresh() }
        addPhoneFlow = flow
        let navigation = UINavigationController(rootViewController: flow)
        navigation.modalPresentationStyle = .formSheet
        present(navigation, animated: true)
    }

    // MARK: - Delete / Pair Again

    /// The card state of a phone now (for the guards of Delete / Pair Again, which the menus may have offered earlier).
    private func currentCardState(_ phone: StoredPhone) -> PhoneCardState? {
        phone.bdAddr.map { DeviceCardLogic.phoneCard(address: $0, statusInput(coordinator.status)) }
    }

    private func confirmDelete(_ id: UUID, from source: UIView?) {
        guard let phone = phoneStore.phone(id: id), currentCardState(phone)?.canDelete == true else { return }
        let alert = UIAlertController(
            title: L("Delete “\(phone.displayName)”?", "删除“\(phone.displayName)”？"),
            message: L("Removes this iPhone from the app and deletes its Bluetooth pairing on the ESP32. To use it again, "
                + "add it again (the iPhone then pairs again). You may also want to forget the bridge in the iPhone's "
                + "Settings > Bluetooth.",
                "从 App 中移除此 iPhone，并删除它在 ESP32 上的蓝牙配对。若要再次使用，请重新添加（iPhone 会再次配对）。"
                + "你也可以在 iPhone 的“设置”>“蓝牙”中忽略此桥接器。"),
            preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: L("Delete iPhone", "删除 iPhone"), style: .destructive) { [weak self] _ in self?.delete(id) })
        alert.addAction(UIAlertAction(title: L("Cancel", "取消"), style: .cancel))
        alert.popoverPresentationController?.sourceView = source ?? view
        alert.popoverPresentationController?.sourceRect = (source ?? view).bounds
        topPresented().present(alert, animated: true)
    }

    private func delete(_ id: UUID) {
        // Checked again: a session may have started while the confirmation was up.
        guard let current = phoneStore.phone(id: id), currentCardState(current)?.canDelete == true,
              let phone = phoneStore.remove(id: id, deleteBond: true) else { return }
        DiagnosticLog.shared.append(.app, "iPhone \(phone.address) removed from the app by the user")
        if coordinator.transport.configuration.phoneAddress == phone.bdAddr {
            // nil when it was the selected phone: then auto-connect has no target (no ACL-peer / single-bond fallback).
            coordinator.selectPhone(phoneStore.selected?.bdAddr, name: phoneStore.selected?.name ?? "")
        }
        // A Bluetooth session (or connect) with the removed phone is not kept up.
        if let address = phone.bdAddr { coordinator.resetPhoneConnection(to: address, reason: "iPhone removed from the app") }
        // Its bond is deleted now if the bridge is connected, else at the next connection (queued in the coordinator).
        coordinator.runPendingBondDeletions()
        refresh()
    }

    /// Pair Again's wait for the bridge link (kept up by the app; still coming up, e.g. right after launch).
    private func runPendingBridgeWork(_ s: WirelessBridgeStatus) {
        guard s.transport.linkReady else {
            if let pending = whenReady, Date() > pending.deadline {
                whenReady = nil
                pending.failure()
            }
            return
        }
        if let pending = whenReady {
            whenReady = nil
            pending.action()
        }
    }

    /// Pair Again… (link key mismatch: the iPhone forgot the bridge): confirm, then delete the bond and reconnect to
    /// this phone, which pairs again (the old "Delete Bond & Retry"). Only when no session runs, or for the session's
    /// own phone before CarPlay has started (`PhoneCardState.canRepair`).
    private func confirmRepair(_ id: UUID, from source: UIView?) {
        guard let phone = phoneStore.phone(id: id), let address = phone.bdAddr,
              currentCardState(phone)?.canRepair == true else { return }
        let alert = UIAlertController(
            title: L("Pair “\(phone.displayName)” again?", "重新配对“\(phone.displayName)”？"),
            message: L("Deletes the ESP32's Bluetooth pairing with this iPhone and connects again, which pairs it anew. "
                + "Use this when the iPhone has forgotten the bridge. Unlock the iPhone and keep Settings > Bluetooth open, "
                + "then confirm the pairing on the iPhone.",
                "删除 ESP32 与此 iPhone 的蓝牙配对，然后重新连接并配对。适用于 iPhone 已忽略此桥接器的情况。"
                + "请解锁 iPhone 并保持“设置”>“蓝牙”打开，然后在 iPhone 上确认配对。"),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L("Cancel", "取消"), style: .cancel))
        alert.addAction(UIAlertAction(title: L("Pair Again", "重新配对"), style: .destructive) { [weak self] _ in
            guard let self, let phone = self.phoneStore.phone(id: id),
                  self.currentCardState(phone)?.canRepair == true else { return }   // a session may have started meanwhile
            self.phoneStore.select(id: id)
            self.coordinator.selectPhone(address, name: phone.name)
            let t = self.coordinator.status.transport
            // Outside a session the repair's Bluetooth to the phone ends with it (`endPhoneRepair` closes the RFCOMM
            // session it opened), so Bluetooth to the phone is not left open until the user taps Connect. The bridge
            // link is the app's (kept while it is in the foreground) and stays.
            let outsideSession = !self.coordinator.receiverSessionActive
            let repair: () -> Void = { [weak self] in
                guard let self else { return }
                self.coordinator.deleteBondAndRetry(address: address.description)
                if outsideSession { self.watchRepair(address) }
            }
            let unreachable: () -> Void = { [weak self] in
                self?.showMessage(L("Could not reach the ESP32", "无法连接 ESP32"),
                                  L("The bridge did not connect within 20 seconds. Check that it is powered and reachable, "
                                    + "then try again.",
                                    "桥接器在 20 秒内没有连接上。请检查它是否已通电且在范围内，然后重试。"))
            }
            if t.linkReady {
                repair()
            } else {
                // A link stopped after a failure is tried again: Pair Again needs it (a user action, as Try Again).
                if t.transportState.hasPrefix("failed") { self.coordinator.retryBridgeLink() }
                self.whenReady = (repair, Date().addingTimeInterval(20), unreachable)
                self.startRepairTimer()   // runs the wait even while this tab is not visible
            }
            self.refresh()
        })
        topPresented().present(alert, animated: true)
    }

    /// After a repair outside a session: end it (auto-connect off, the phone's RFCOMM session closed) once the phone's
    /// session opened or after `repairWatchSeconds`, unless the receiver started meanwhile (it then owns the phone's
    /// Bluetooth).
    private func watchRepair(_ address: BDAddr) {
        repairWatch = (address, Date().addingTimeInterval(Self.repairWatchSeconds))
        startRepairTimer()
    }

    private func startRepairTimer() {
        guard repairTimer == nil else { return }
        repairTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.repairTick() }
    }

    private func repairTick() {
        runPendingBridgeWork(coordinator.status)
        if let watch = repairWatch {
            let s = coordinator.status
            let opened: Bool
            if case .open(let session)? = coordinator.transport.rfcommActivity, session.remoteAddress == watch.address {
                opened = true
            } else {
                opened = false
            }
            if coordinator.started || sessionPhoneID != nil {
                repairWatch = nil   // the receiver owns the phone's Bluetooth now
            } else if opened || Date() > watch.deadline || !s.transport.linkReady && s.transport.transportState == "idle" {
                repairWatch = nil
                DiagnosticLog.shared.append(.app, "Pair Again for \(watch.address) "
                                            + (opened ? "reconnected the iPhone" : "is over") + "; closing Bluetooth to "
                                            + "the iPhone until Connect (the bridge link stays)")
                coordinator.endPhoneRepair(watch.address)
            }
        }
        if repairWatch == nil, whenReady == nil {
            repairTimer?.invalidate()
            repairTimer = nil
        }
    }

    // MARK: - Bluetooth pairing requests (PAIRING_CONFIRM_REQUEST)

    private func handlePairingRequest(_ request: BridgePairingRequest) {
        // While Add iPhone is open it decides alone: only the chosen iPhone's request is put to the user.
        if let flow = addPhoneFlow, flow.isActive {
            flow.handlePairingRequest(request)
            return
        }
        // No pairing in progress: never offer an Accept button for an unsolicited request.
        guard presentedPairing != request else { return }   // already answered (refresh re-offers the pending request)
        presentedPairing = request
        coordinator.replyToPairing(request, accept: false)
        DiagnosticLog.shared.append(.app, "rejected a Bluetooth pairing request from \(request.address): no pairing in progress")
    }

    private func handlePairingComplete(_ address: String, _ success: Bool) {
        addPhoneFlow?.handlePairingComplete(address: address, success: success)
        presentedPairing = nil
        if let alert = pairingAlert, alert.presentingViewController != nil { alert.dismiss(animated: true) }
        pairingAlert = nil
        refresh()
    }

    /// Presentations happen on the window's root (this is a child view controller): the chain starts there.
    private func presentedChain() -> [UIViewController] {
        var chain: [UIViewController] = []
        var current = view.window?.rootViewController?.presentedViewController
        while let next = current {
            chain.append(next)
            current = next.presentedViewController
        }
        return chain
    }

    /// The top of the presentation chain (or the root when nothing is presented).
    private func topPresented() -> UIViewController {
        var top: UIViewController = view.window?.rootViewController ?? self
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    /// Nothing (sheet, alert) is presented over the app.
    private var nothingPresented: Bool { presentedChain().allSatisfy { $0.isBeingDismissed } }

    private func showMessage(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L("OK", "好"), style: .default))
        topPresented().present(alert, animated: true)
    }
}

// MARK: - Interface language (docs/IOS_ARCHITECTURE.md §9c)

extension DevicesViewController: LanguageRefreshing {
    /// The interface language changed. The section headers and placeholder cards are set again, and every device card
    /// forgets what it drew (`applyLanguage()` of the card: fixed texts, accessibility texts, menus), so the `refresh()`
    /// that follows draws each of them again in full even though the status did not change. The host
    /// (`ReceiverViewController.languageChanged`) sets the network note and the setup banner afterwards.
    func applyLanguage() {
        guard isViewLoaded else { return }
        applyFixedTexts()
        bridgeCard.applyLanguage()
        phoneCards.values.forEach { $0.applyLanguage() }
        refresh()
    }
}
