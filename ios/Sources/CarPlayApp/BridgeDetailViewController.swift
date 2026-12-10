// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// The ESP32 screen: an inset-grouped list (readable width), system-managed rows only (no hosted controls). Two modes:
// - `.detail` (tap on the paired ESP32 card), top to bottom: the header (the bridge's name, one plain status line, none while idle —
//   `BridgeDetailLogic.header`, the card's wording — and the firmware version once known); "Other Devices Paired with
//   the ESP32" (bonds that belong to no iPhone card, swipe to remove; only when there are any); Pair Again… (Cancel
//   Pairing while it runs; disabled while an iPhone is connecting or CarPlay runs) and, after the connection was given
//   up, Try Again; Forget This Bridge…; one Diagnostics row
//   (the technical facts and the log, `BridgeDiagnosticsViewController`).
// - `.pairing` (the "Pair" button of the empty ESP32 card): one status row (instruction → progress → result) and one
//   button (Pair / Cancel Pairing / Try Again). Closes itself once the bridge key is stored.
// The screen has no switches, key or address entry, or connect / disconnect controls: the link is managed by
// `BridgeLinkPolicy` and the pairing flow finds the bridge itself. Rows and wording: docs/IOS_ARCHITECTURE.md §9
// ("ESP32 详情页").
//
// The screen only shows the bridge link's state: the app keeps the link up while it is in the foreground
// (`BridgeLinkPolicy`), so the status, the firmware and the bridge's pairings are current when it opens. Try Again asks for an attempt now. Leaving the flow while a
// pairing with the bridge runs cancels the pairing (`viewDidDisappear`; a cancelled swipe-down keeps it). Both modes are
// modal (no swipe-down; a swipe offers to stop it) while a pairing runs. Pairing never takes a bridge the user has not
// seen: one candidate is confirmed, several are listed (`presentPairingChoiceIfNeeded`).
//
// Refresh: a 4 Hz timer while the screen (or one of its pushed screens) is shown, never per status callback. Each tick
// computes the rows, reconfigures only rows whose content changed and rebuilds the snapshot only when rows appear or
// disappear. Rows are identified by item identifiers, never by index.
import UIKit
import ESPBridge
import WirelessCarPlay
import DeviceModel
import AppLocalization

final class BridgeDetailViewController: UIViewController, UICollectionViewDelegate,
    UIAdaptivePresentationControllerDelegate {
    enum Mode { case detail, pairing }

    private enum Section: Hashable {
        // `.detail`
        case header, otherDevices, actions, forget, diagnostics
        // `.pairing`
        case pairingStatus, pairingAction

        var headerText: String? {
            switch self {
            case .otherDevices: return L("Other Devices Paired with the ESP32", "与 ESP32 配对的其他设备")
            default: return nil
            }
        }

        /// Static footers only (dynamic notes are rows, which resize reliably when reconfigured).
        var footerText: String? {
            switch self {
            case .otherDevices:
                return L("They are not in your iPhone list but still take up some of the ESP32's \(PhoneStore.maximumPhones) "
                            + "pairing slots. Swipe left to remove one you no longer use.",
                         "它们不在你的 iPhone 列表中，但仍占用 ESP32 共 \(PhoneStore.maximumPhones) 个配对位置中的几个。"
                            + "向左轻扫可移除不再使用的设备。")
            case .actions:
                return L("To pair again, tap Pair Again, then briefly press the BOOT button on the ESP32.",
                         "如需重新配对，请轻点“重新配对”，然后短按 ESP32 上的 BOOT 按钮。")
            case .forget:
                return L("Removes the ESP32's key from this iPad. Your iPhones stay in the list.",
                         "从这台 iPad 上移除 ESP32 的密钥。你的 iPhone 仍保留在列表中。")
            case .header, .diagnostics, .pairingStatus, .pairingAction:
                return nil
            }
        }
    }

    private enum Item: Hashable {
        case header, firmware
        /// A bond on the bridge that belongs to no iPhone card (keyed by its address).
        case otherDevice(String)
        case pair, tryAgain
        case forget, forgetNote
        case diagnostics
        case pairingStatus, bluetoothNote, pairingButton
    }

    let mode: Mode
    /// Called after Forget This Bridge succeeded (the sheet is dismissed by the Display tab).
    var onForgetBridge: (() -> Void)?
    private let coordinator: WirelessBridgeCoordinator

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Section, Item>!
    /// The content each row was last rendered with.
    private var renderedRows: [Item: BridgeListRow] = [:]
    /// The status row's indicator (connecting, or a pairing step that waits for the bridge).
    private let statusActivity = UIActivityIndicatorView(style: .medium)

    // MARK: State

    private var refreshTimer: Timer?
    /// What the pairing row / button does now.
    private var pairAction: BridgeDetailPairAction = .pairAgain
    private var pairingButton: BridgePairingButton = .pair
    /// The pairing attempt whose outcome was last handled (each outcome is handled once).
    private var alertedPairingAttempt = 0
    /// The attempt whose bridge choice was asked for (once each), and that prompt while it is up.
    private var pairingChoicePromptedAttempt = 0
    private weak var pairingChoiceAlert: UIAlertController?
    /// The bridge's pairings (LIST_BONDS, loaded automatically on each ready link of the detail screen): the last list
    /// (nil = not loaded on this link), a request in flight, a failure (not retried on this link), the request token (a
    /// late answer of an older request is ignored), and the deletions sent and not answered yet.
    private var bondList: [BDAddr]?
    private var bondListLoading = false
    private var bondListFailed = false
    private var bondListRequest = 0
    private var bondDeletionsInFlight = Set<BDAddr>()

    init(coordinator: WirelessBridgeCoordinator, mode: Mode = .detail) {
        self.coordinator = coordinator
        self.mode = mode
        super.init(nibName: nil, bundle: nil)
        title = mode == .pairing ? L("Pair ESP32", "配对 ESP32") : "ESP32"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: - Layout

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        navigationItem.largeTitleDisplayMode = .always
        // Outcomes of attempts that ended before this screen opened are not alerted; a running one is.
        let transportStatus = coordinator.status.transport
        alertedPairingAttempt = transportStatus.pairingAttemptID - (transportStatus.pairing.isActive ? 1 : 0)
        statusActivity.hidesWhenStopped = false
        statusActivity.accessibilityLabel = L("In progress", "正在进行")
        setUpCollectionView()
    }

    private func setUpCollectionView() {
        let layout = UICollectionViewCompositionalLayout { [weak self] index, environment in
            let section = self?.section(at: index)
            var configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
            configuration.headerMode = section?.headerText != nil ? .supplementary : .none
            configuration.footerMode = section?.footerText != nil ? .supplementary : .none
            if section == .otherDevices {
                configuration.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in
                    self?.otherDeviceSwipeActions(at: indexPath)
                }
            }
            let layoutSection = NSCollectionLayoutSection.list(using: configuration, layoutEnvironment: environment)
            layoutSection.contentInsetsReference = .readableContent   // a centred column on the iPad's width
            return layoutSection
        }
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .systemGroupedBackground
        collectionView.delegate = self
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        let rowRegistration = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [weak self] cell, _, item in
            guard let self, let row = self.renderedRows[item] else { return }
            let activity = item == .header || item == .pairingStatus ? self.statusActivity : nil
            row.apply(to: cell, activityIndicator: activity)
        }
        let headerRegistration = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionHeader) { [weak self] header, _, indexPath in
            var content = UIListContentConfiguration.groupedHeader()
            content.text = self?.section(at: indexPath.section)?.headerText
            header.contentConfiguration = content
        }
        let footerRegistration = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionFooter) { [weak self] footer, _, indexPath in
            var content = UIListContentConfiguration.groupedFooter()
            content.text = self?.section(at: indexPath.section)?.footerText
            footer.contentConfiguration = content
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, item in
            collectionView.dequeueConfiguredReusableCell(using: rowRegistration, for: indexPath, item: item)
        }
        dataSource.supplementaryViewProvider = { collectionView, kind, indexPath in
            if kind == UICollectionView.elementKindSectionHeader {
                return collectionView.dequeueConfiguredReusableSupplementary(using: headerRegistration, for: indexPath)
            }
            return collectionView.dequeueConfiguredReusableSupplementary(using: footerRegistration, for: indexPath)
        }
    }

    /// The section shown at `index` (from the snapshot; nil before the first apply).
    private func section(at index: Int) -> Section? {
        dataSource?.sectionIdentifier(for: index)
    }

    // MARK: - Appearance and observation

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if navigationItem.rightBarButtonItem == nil, navigationController?.viewControllers.first === self,
           navigationController?.presentingViewController != nil || presentingViewController != nil {
            navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(close))
            // A swipe-down blocked while a pairing runs (isModalInPresentation) offers to stop it.
            navigationController?.presentationController?.delegate = self
        }
        startObserving()
    }

    /// Leaving the flow is decided here, not in `viewWillDisappear`: an interactive swipe-down that the user lets go of
    /// again (cancelled) has called `viewWillDisappear` already, and must not cancel a pairing.
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // A pushed Diagnostics / Log screen keeps the pairing prompts and the refresh going; leaving the flow stops them.
        if isMovingFromParent || isBeingDismissed || navigationController?.isBeingDismissed == true {
            stopObserving()
        }
    }

    /// Idempotent: the 4 Hz refresh timer and an immediate refresh. (Bluetooth pairing requests of phones are handled
    /// by the Display tab, `DevicesViewController`, which owns the coordinator's pairing callbacks.)
    private func startObserving() {
        if refreshTimer == nil {
            refreshTimer = Timer.scheduledTimer(timeInterval: 0.25, target: self, selector: #selector(timerFired),
                                                userInfo: nil, repeats: true)
        }
        refresh()
    }

    private func stopObserving() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        // Leaving the flow (Done, a swipe-down the user confirmed): a pairing started here ends with it.
        // The bridge link itself is the app's, not this screen's: it stays.
        if coordinator.status.transport.pairing.isActive {
            DiagnosticLog.shared.append(.app, "\(mode == .pairing ? "Pair ESP32 sheet" : "ESP32 screen") closed; "
                                        + "cancelling the bridge pairing")
            coordinator.cancelPairing()
        }
    }

    @objc private func timerFired() {
        // The whole flow left the window by a path that skipped viewWillDisappear (e.g. dismissed while a pushed
        // screen was on top): stop, which also releases the timer's hold on this controller.
        if view.window == nil, navigationController?.view.window == nil {
            stopObserving()
            return
        }
        refresh()
    }

    /// Presents alerts from the navigation controller so they also appear while a pushed screen is on top.
    private var alertHost: UIViewController { navigationController ?? self }

    // MARK: - Refresh

    private func refresh() {
        guard isViewLoaded, dataSource != nil else { return }
        let status = coordinator.status
        let t = status.transport
        // Both modes are modal while a pairing with the bridge runs (Pair on the sheet, Pair Again here): a swipe then
        // offers to stop it.
        let presented: UIViewController = navigationController ?? self
        if presented.isModalInPresentation != t.pairing.isActive { presented.isModalInPresentation = t.pairing.isActive }

        let sections = mode == .pairing ? pairingSections(status) : detailSections(status)
        var layout: [(Section, [Item])] = []
        var rows: [Item: BridgeListRow] = [:]
        for (section, sectionRows) in sections {
            layout.append((section, sectionRows.map { item, _ in item }))
            for (item, row) in sectionRows where rows[item] == nil { rows[item] = row }
        }
        applySnapshot(layout, rows: rows)
        presentPairingChoiceIfNeeded(status)
        reportPairingOutcome(status)
    }

    /// The detail screen's sections with each row's content (see the file comment for the order).
    private func detailSections(_ s: WirelessBridgeStatus) -> [(Section, [(Item, BridgeListRow)])] {
        let t = s.transport
        let input = DevicesViewController.bridgeStatusInput(s)
        let sessionActive = coordinator.receiverSessionActive
        let step = BridgeStatusPresentation.pairingStep(t.pairing)
        var sections: [(Section, [(Item, BridgeListRow)])] = []

        let header = BridgeDetailLogic.header(input, pairingStep: step,
                                              bluetoothProblem: DevicesViewController.bluetoothProblem(t.ble.bluetoothState))
        // Idle: no status, no hint: just the icon and the name (the list row draws no second line for nil text).
        let headerLines = [header.status, header.hint].compactMap { $0 }
        var headerRows: [(Item, BridgeListRow)] = [(.header, BridgeListRow(
            style: .summary, text: DevicesViewController.bridgeName(s),
            secondaryText: headerLines.isEmpty ? nil : headerLines.joined(separator: "\n"), symbol: "cpu",
            tone: BridgeTone(header.indicator), showsActivity: header.showsActivity))]
        if let firmware = t.firmwareVersion, !firmware.isEmpty {
            headerRows.append((.firmware, BridgeListRow(style: .value, text: L("Firmware", "固件"), secondaryText: firmware)))
        }
        sections.append((.header, headerRows))

        let others = otherDevices(s)
        if !others.isEmpty {
            sections.append((.otherDevices, others.map { address in
                (.otherDevice(address.description), otherDeviceRow(address, sessionActive: sessionActive))
            }))
        }

        let actions = BridgeDetailLogic.actions(input, pairingActive: t.pairing.isActive, sessionActive: sessionActive)
        pairAction = actions.pair
        // Pair Again is disabled while a session owns the bridge link (the row says why; the coordinator refuses it too);
        // Cancel Pairing is always available while a pairing runs.
        var actionRows: [(Item, BridgeListRow)] = [(.pair, actions.pair == .cancelPairing
            ? BridgeListRow(style: .destructive, text: L("Cancel Pairing", "取消配对"))
            : BridgeListRow(style: .action, text: L("Pair Again…", "重新配对…"),
                            secondaryText: actions.pairEnabled ? nil : BridgeDetailLogic.pairUnavailableDuringSessionText,
                            isEnabled: actions.pairEnabled))]
        if actions.tryAgain { actionRows.append((.tryAgain, BridgeListRow(style: .action, text: L("Try Again", "重试")))) }
        sections.append((.actions, actionRows))

        var forgetRows: [(Item, BridgeListRow)] = [(.forget, BridgeListRow(
            style: .destructive, text: L("Forget This Bridge…", "忽略此桥接器…"), isEnabled: actions.forgetEnabled))]
        if actions.forgetBlockedBySession {
            forgetRows.append((.forgetNote, BridgeListRow(style: .note, text: WirelessBridgeCoordinator.forgetUnavailableDuringSessionNote,
                                                          symbol: "info.circle")))
        }
        sections.append((.forget, forgetRows))

        sections.append((.diagnostics, [(.diagnostics, BridgeListRow(style: .navigation, text: L("Diagnostics", "诊断")))]))
        return sections
    }

    /// The pairing sheet: one status row (plus the Bluetooth guidance when it is the problem) and one button.
    private func pairingSections(_ s: WirelessBridgeStatus) -> [(Section, [(Item, BridgeListRow)])] {
        let t = s.transport
        let step = BridgeStatusPresentation.pairingStep(t.pairing)
        let bluetoothProblem = DevicesViewController.bluetoothProblem(t.ble.bluetoothState)
        let state = BridgeDetailLogic.pairingStatus(step, bluetoothProblem: bluetoothProblem)
        pairingButton = state.button
        var statusRows: [(Item, BridgeListRow)] = [(.pairingStatus, BridgeListRow(
            style: .summary, text: state.title, secondaryText: state.detail, symbol: "cpu",
            tone: BridgeTone(state.indicator), showsActivity: state.showsActivity))]
        if let bluetoothProblem, step != .waitingForBluetooth {
            statusRows.append((.bluetoothNote, BridgeListRow(style: .note, text: bluetoothProblem,
                                                             symbol: "exclamationmark.triangle.fill", tone: .failure)))
        }
        let button = BridgeListRow(style: state.button == .cancel ? .destructive : .action, text: state.button.title)
        return [(.pairingStatus, statusRows), (.pairingAction, [(.pairingButton, button)])]
    }

    /// Structural changes (rows appearing / disappearing) rebuild the snapshot; otherwise only rows whose content
    /// changed are reconfigured.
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

    // MARK: - Other devices paired with the bridge (LIST_BONDS / DELETE_BOND, BRIDGE_PROTOCOL.md §5.9 / §5.10)

    /// The bridge's bonds that belong to no iPhone card, loading the list once per ready link.
    private func otherDevices(_ s: WirelessBridgeStatus) -> [BDAddr] {
        guard s.transport.linkReady else {
            if bondList != nil || bondListLoading || bondListFailed {
                bondList = nil   // a list from an earlier bridge link is not shown as current
                bondListLoading = false
                bondListFailed = false
                bondListRequest += 1
            }
            return []
        }
        // Not while an iPhone is connecting or CarPlay runs (nothing can be removed then anyway). Sent after this refresh,
        // never from inside it (a completion delivered at once would refresh re-entrantly).
        if bondList == nil, !bondListLoading, !bondListFailed, !coordinator.receiverSessionActive {
            bondListLoading = true
            DispatchQueue.main.async { [weak self] in self?.loadBonds() }
        }
        // Pairings of iPhones deleted from the app are left out too: their queued deletion removes them.
        let store = coordinator.phoneStore
        let phones = store.phones.compactMap(\.bdAddr)
        let pendingDeletions = store.pendingBondDeletions.compactMap(BDAddr.init(string:))
        return BridgeDetailLogic.otherPairedDevices(bonds: bondList ?? [], phones: phones, pendingDeletions: pendingDeletions)
    }

    private func otherDeviceRow(_ address: BDAddr, sessionActive: Bool) -> BridgeListRow {
        let removing = bondDeletionsInFlight.contains(address)
        return BridgeListRow(style: .subtitle, text: L("Unknown device", "未知设备"), secondaryText: address.description,
                             symbol: "dot.radiowaves.left.and.right", isEnabled: !sessionActive && !removing,
                             trailingText: removing ? L("Removing…", "正在移除…") : nil, numeric: true)
    }

    private func loadBonds() {
        guard coordinator.status.transport.linkReady else {
            bondListLoading = false   // the link went down meanwhile; asked again on the next ready link
            return
        }
        bondListLoading = true
        bondListRequest += 1
        let request = bondListRequest
        coordinator.listBonds { [weak self] result in
            guard let self, request == self.bondListRequest else { return }
            self.bondListLoading = false
            switch result {
            case .success(let bonds): self.bondList = bonds.map(\.address)
            case .failure(let error):
                self.bondListFailed = true
                DiagnosticLog.shared.append(.app, "ESP32 screen: could not list the bridge's pairings: \(error)")
            }
            self.refresh()
        }
    }

    private func otherDeviceSwipeActions(at indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard case .otherDevice(let address)? = dataSource.itemIdentifier(for: indexPath),
              renderedRows[.otherDevice(address)]?.isEnabled == true else { return nil }
        let remove = UIContextualAction(style: .destructive, title: L("Remove", "移除")) { [weak self] _, _, done in
            guard let self else { done(false); return }
            // The row's current position (the list may have changed since the swipe began), never the captured one.
            let current = self.dataSource.indexPath(for: .otherDevice(address))
            let source = current.flatMap { self.collectionView.cellForItem(at: $0) } ?? self.collectionView!
            self.confirmRemoveBond(address, from: source)
            done(false)   // the row goes away only once the bridge confirmed the deletion
        }
        remove.image = UIImage(systemName: "trash")
        return UISwipeActionsConfiguration(actions: [remove])
    }

    private func confirmRemoveBond(_ address: String, from sourceView: UIView) {
        guard let bd = BDAddr(string: address), !coordinator.receiverSessionActive else { return }
        let alert = UIAlertController(
            title: L("Remove this pairing?", "移除此配对？"),
            message: L("The ESP32 forgets the device \(address). It would have to pair again to use the ESP32.",
                       "ESP32 将移除与设备 \(address) 的配对。该设备需要重新配对才能使用 ESP32。"),
            preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: L("Remove Pairing", "移除配对"), style: .destructive) { [weak self] _ in self?.removeBond(bd) })
        alert.addAction(UIAlertAction(title: L("Cancel", "取消"), style: .cancel))
        alert.popoverPresentationController?.sourceView = sourceView
        alert.popoverPresentationController?.sourceRect = sourceView.bounds
        alertHost.present(alert, animated: true)
    }

    private func removeBond(_ address: BDAddr) {
        // Checked again: a session may have started while the confirmation was up.
        guard !coordinator.receiverSessionActive, coordinator.status.transport.linkReady else { return }
        bondDeletionsInFlight.insert(address)
        coordinator.deleteBond(address: address, reason: "removed from the ESP32 screen's other paired devices") { [weak self] done in
            guard let self else { return }
            self.bondDeletionsInFlight.remove(address)
            if !done {
                self.showMessage(L("Could not remove the pairing", "无法移除配对"),
                                 L("The ESP32 did not remove it. Try again.", "ESP32 没有移除它。请重试。"))
            }
            self.bondList = nil   // reloaded by the next refresh
            self.bondListFailed = false
            self.refresh()
        }
        refresh()
    }

    // MARK: - Forget This Bridge

    /// Asks before Forget This Bridge. Unavailable while the receiver runs (the row is disabled with a note; checked
    /// again here and in the coordinator).
    private func confirmForgetBridge(from sourceView: UIView) {
        guard !coordinator.receiverSessionActive else {
            showMessage(L("Forget This Bridge is unavailable", "无法忽略此桥接器"), WirelessBridgeCoordinator.forgetUnavailableDuringSessionNote)
            return
        }
        let alert = UIAlertController(
            title: L("Forget this bridge?", "忽略此桥接器？"),
            message: L("Disconnects the ESP32 and removes its key and its remembered name from this iPad. To use it again, "
                        + "pair it again. Your iPhones stay in the list. ",
                       "将断开 ESP32 的连接，并从这台 iPad 上移除它的密钥和记住的名称。如需再次使用，请重新配对。"
                        + "你的 iPhone 仍保留在列表中。") + ESP32Transport.resetBindingHint,
            preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: L("Forget This Bridge", "忽略此桥接器"), style: .destructive) { [weak self] _ in self?.forgetThisBridge() })
        alert.addAction(UIAlertAction(title: L("Cancel", "取消"), style: .cancel))
        alert.popoverPresentationController?.sourceView = sourceView
        alert.popoverPresentationController?.sourceRect = sourceView.bounds
        alertHost.present(alert, animated: true)
    }

    /// The confirmation's action handler. The bridge is forgotten at once (coordinator, synchronously); only closing this
    /// sheet waits until the action sheet has finished animating away. A dismiss request
    /// made while the action sheet is still being dismissed is ignored by UIKit without an error (or, for
    /// `navigationController.dismiss`, only dismisses the action sheet), which would leave the ESP32 screen open on the
    /// forgotten bridge.
    private func forgetThisBridge() {
        do {
            try coordinator.forgetBridge()
        } catch WirelessBridgeCoordinator.ForgetBridgeError.sessionRunning {
            whenPresentationSettled { [weak self] in
                self?.showMessage(L("Forget This Bridge is unavailable", "无法忽略此桥接器"), WirelessBridgeCoordinator.forgetUnavailableDuringSessionNote)
            }
            return
        } catch {
            // A Keychain refusal changes nothing in the coordinator (no disconnect, no settings reset), so the ESP32 card
            // stays and this sheet stays open: the alert is shown here.
            whenPresentationSettled { [weak self] in
                self?.showMessage(L("Could not forget the bridge", "无法忽略桥接器"),
                                  L("The bridge key could not be removed from this iPad's Keychain "
                                        + "(\(error.localizedDescription)). Try again.",
                                    "无法从这台 iPad 的钥匙串中移除桥接器密钥（\(error.localizedDescription)）。请重试。"))
            }
            refresh()
            return
        }
        // The Display tab's refresh (onForgetBridge) shows the empty ESP32 card and closes this sheet as soon as no
        // presentation transition runs (it retries on every refresh, `closeBridgeDetailIfUnpaired`); closing it from
        // here as well is harmless: `closeSheet` does nothing once the sheet is being dismissed or gone.
        onForgetBridge?()
        refresh()
        whenPresentationSettled { [weak self] in self?.closeSheet() }
    }

    /// Runs `action` once nothing is presented over this flow and no presentation transition of it runs (e.g. the
    /// confirmation action sheet whose button was just tapped may still be animating away; a present or dismiss
    /// requested meanwhile is ignored by UIKit). Checked every 50 ms; after about 3 s `action` runs anyway.
    private func whenPresentationSettled(attemptsLeft: Int = 60, _ action: @escaping () -> Void) {
        let host = alertHost
        let busy = host.presentedViewController != nil || host.isBeingPresented || host.transitionCoordinator != nil
        guard busy, attemptsLeft > 0 else {
            action()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.whenPresentationSettled(attemptsLeft: attemptsLeft - 1, action)
        }
    }

    // MARK: - Pair with Bridge (BRIDGE_PROTOCOL.md §4.5)

    /// Only ever reached from the user's tap (Pair / Try Again on the sheet, Pair Again here). The advertised "pairing
    /// open" flags only choose among candidates here; they never start a pairing by themselves, and never pick a bridge
    /// without the user seeing which one (§4.5: they are unauthenticated, and the paired bridge later receives the
    /// iPhone's Wi-Fi password). The search reads the bridges until one reports the window open (the user may press BOOT
    /// after tapping Pair), then collects (`.choosingBridge`, `presentPairingChoiceIfNeeded`): one → confirm it (address
    /// and signal); several → the user picks (strongest signal first). It ends at the attempt's deadline (60 s from the
    /// tap, extended for the collection, the choice and the key exchange).
    private func pairTapped() {
        guard !coordinator.status.scanBlockedByAirPlay else {
            showMessage(L("Pairing unavailable", "无法配对"), WirelessBridgeCoordinator.pairingUnavailableDuringCarPlayNote)
            return
        }
        if let refusal = coordinator.startPairing() {
            showMessage(L("Cannot pair", "无法配对"), refusal.current)
        }
        refresh()
    }

    /// One bridge offered for pairing: its button title in a list (address and signal), the question when it is the
    /// only one, and what picking it does.
    private struct PairingChoice {
        let title: String
        let question: String
        let pick: () -> Void
    }

    private static var pairingChoiceWarning: String {
        L("Only pair with your own bridge: check that this is your ESP32's address. The paired bridge receives your "
            + "iPhone's Wi-Fi password when CarPlay starts.",
          "只与你自己的桥接器配对：请确认这是你的 ESP32 的地址。CarPlay 启动时，配对的桥接器会收到 iPhone 的 Wi-Fi 密码。")
    }

    /// The signal strength for the bridge choice: "strong signal" / "信号强" (a list button), and the word alone for the
    /// question ("strong" / "强").
    private static func signalText(_ signal: BridgeSignalStrength) -> (phrase: String, word: String) {
        switch signal {
        case .strong: return (L("strong signal", "信号强"), L("strong", "强"))
        case .medium: return (L("medium signal", "信号中等"), L("medium", "中等"))
        case .weak: return (L("weak signal", "信号弱"), L("weak", "弱"))
        case .unknown: return (L("unknown signal", "信号未知"), L("unknown", "未知"))
        }
    }

    /// One candidate → "Pair with this bridge?" (it names the bridge, the user must see which one is paired); several →
    /// "Pair with which bridge?" with one button each (in the given order). `onCancel`: Cancel also ends the pairing
    /// attempt that is waiting for this choice.
    @discardableResult
    private func presentPairingChoice(_ choices: [PairingChoice], severalNote: String,
                                      onCancel: (() -> Void)?) -> UIAlertController? {
        guard let first = choices.first else { return nil }
        let alert: UIAlertController
        if choices.count == 1 {
            alert = UIAlertController(title: L("Pair with this bridge?", "与此桥接器配对？"),
                                      message: first.question + "\n\n" + Self.pairingChoiceWarning, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: L("Cancel", "取消"), style: .cancel) { _ in onCancel?() })
            let pair = UIAlertAction(title: L("Pair", "配对"), style: .default) { _ in first.pick() }
            alert.addAction(pair)
            alert.preferredAction = pair
        } else {
            alert = UIAlertController(title: L("Pair with which bridge?", "要与哪个桥接器配对？"),
                                      message: severalNote + L(" ", "") + Self.pairingChoiceWarning, preferredStyle: .alert)
            for choice in choices {
                alert.addAction(UIAlertAction(title: choice.title, style: .default) { _ in choice.pick() })
            }
            alert.addAction(UIAlertAction(title: L("Cancel", "取消"), style: .cancel) { _ in onCancel?() })
        }
        alertHost.present(alert, animated: true)
        return alert
    }

    /// The pairing search found bridges with an open window and waits for the user (`.choosingBridge`). Asked once per
    /// attempt; a prompt still up when the choice is no longer pending (cancelled, overall deadline) is closed.
    private func presentPairingChoiceIfNeeded(_ status: WirelessBridgeStatus) {
        let t = status.transport
        let choices: [PairingChoice]
        let severalNote: String
        switch t.pairing {
        case .choosingBridge(let list):
            guard pairingChoicePromptedAttempt != t.pairingAttemptID, alertHost.presentedViewController == nil else { return }
            let duplicates = BridgeBLEPairingCollector.duplicateAddresses(in: list)
            choices = list.map { candidate in
                let duplicate = duplicates.contains(candidate.address)
                    ? L(" (address also claimed by another device)", "（另一台设备也声称使用此地址）") : ""
                let signal = Self.signalText(candidate.signal)
                return PairingChoice(title: "\(candidate.address) — \(signal.phrase)" + duplicate,
                                     question: L("Pair with bridge \(candidate.address)? Signal: \(signal.word).",
                                                 "与桥接器 \(candidate.address) 配对？信号：\(signal.word)。")
                                        + duplicate) { [weak self] in
                    guard let self else { return }
                    if let refusal = self.coordinator.choosePairingBridge(candidate) {
                        self.showMessage(L("Cannot pair", "无法配对"), refusal.current)
                    }
                    self.refresh()
                }
            }
            severalNote = L("Several bridges have their pairing window open (strongest signal first; your bridge is "
                                + "usually the nearest).",
                            "有多个桥接器打开了配对窗口（信号最强的排在最前；你的桥接器通常是最近的那个）。")
        default:
            if let alert = pairingChoiceAlert, alert.presentingViewController != nil, !alert.isBeingDismissed {
                alert.dismiss(animated: true)
            }
            pairingChoiceAlert = nil
            return
        }
        pairingChoicePromptedAttempt = t.pairingAttemptID
        pairingChoiceAlert = presentPairingChoice(
            choices, severalNote: severalNote,
            onCancel: { [weak self] in
                self?.coordinator.cancelPairing()
                self?.refresh()
            })
    }

    /// "Pair Again…" (a key is stored): confirm, because the new pairing replaces it once it succeeds.
    private func confirmPairAgain() {
        let alert = UIAlertController(
            title: L("Pair again?", "重新配对？"),
            message: L("Pairing makes a new key. It replaces the stored one only once the ESP32 has confirmed it; if pairing "
                        + "fails, the current key is kept. After you tap Pair, briefly press the BOOT button on the ESP32.",
                       "配对会生成新密钥。只有在 ESP32 确认后，它才会替换已存储的密钥；如果配对失败，当前密钥会保留。"
                        + "轻点“配对”后，请短按 ESP32 上的 BOOT 按钮。"),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L("Cancel", "取消"), style: .cancel))
        alert.addAction(UIAlertAction(title: L("Pair", "配对"), style: .default) { [weak self] _ in self?.pairTapped() })
        alertHost.present(alert, animated: true)
    }

    /// Handles each finished attempt's outcome once. Success has no alert: the pairing
    /// sheet closes by itself and the ESP32 card becomes the device card; after Pair Again the detail screen stays, with
    /// the new key (and its date) on Diagnostics. A failure (the reason and what to do) stays in the sheet's status row
    /// with Try Again, and is alerted on the detail screen; the rare "interrupted pairing completed" is alerted too.
    private func reportPairingOutcome(_ status: WirelessBridgeStatus) {
        let t = status.transport
        guard t.pairingAttemptID > alertedPairingAttempt, !t.pairing.isActive, alertHost.presentedViewController == nil else {
            return
        }
        switch t.pairing {
        case .paired:
            alertedPairingAttempt = t.pairingAttemptID
            if mode == .pairing { closeSheet() }
        case .interruptedPairingCompleted:
            alertedPairingAttempt = t.pairingAttemptID
            showMessage(L("Paired with the bridge", "已与桥接器配对"), ESP32PairingState.interruptedPairingCompletedText,
                        closesSheet: mode == .pairing)
        case .failed(let why):
            alertedPairingAttempt = t.pairingAttemptID
            // The pairing sheet shows the failure in its status row, with Try Again; the detail screen's header returns
            // to the bridge's state, so Pair Again's failure is alerted.
            if mode == .detail { showMessage(L("Pairing failed", "配对失败"), why.current) }
        case .cancelled, .idle:
            alertedPairingAttempt = t.pairingAttemptID
        case .waitingForBluetooth, .waitingForPairingWindow, .lookingForBridge, .choosingBridge,
             .connecting, .exchangingKeys, .verifying:
            break
        }
    }

    // MARK: - Actions

    private func showDiagnostics() {
        let diagnostics = BridgeDiagnosticsViewController { [coordinator] in coordinator.status }
        diagnostics.onAppear = { [weak self] in self?.startObserving() }
        navigationController?.pushViewController(diagnostics, animated: true)
    }

    /// Done: closes at once (a running pairing ends with the flow, `stopObserving`).
    @objc private func close() {
        dismiss(animated: true)
    }

    // MARK: - UIAdaptivePresentationControllerDelegate

    /// A swipe-down refused because a pairing runs (`isModalInPresentation`).
    func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
        guard coordinator.status.transport.pairing.isActive, alertHost.presentedViewController == nil else { return }
        let alert = UIAlertController(title: L("Pairing in progress", "正在配对"),
                                      message: L("Stop pairing with the bridge before closing this screen?",
                                                 "要停止与桥接器配对并关闭此页面吗？"),
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L("Keep Pairing", "继续配对"), style: .cancel))
        alert.addAction(UIAlertAction(title: L("Stop Pairing", "停止配对"), style: .destructive) { [weak self] _ in
            self?.coordinator.cancelPairing()
            self?.refresh()
        })
        alertHost.present(alert, animated: true)
    }

    // MARK: - UICollectionViewDelegate

    func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool {
        isSelectable(dataSource.itemIdentifier(for: indexPath))
    }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        isSelectable(dataSource.itemIdentifier(for: indexPath))
    }

    /// Actions and navigation rows per their state; value rows, notes and the other devices (swipe) are not.
    private func isSelectable(_ item: Item?) -> Bool {
        guard let item else { return false }
        if case .otherDevice = item { return false }
        return renderedRows[item]?.isSelectable ?? false
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard let item = dataSource.itemIdentifier(for: indexPath) else { return }
        switch item {
        case .pair:
            switch pairAction {
            case .pairAgain: confirmPairAgain()
            case .cancelPairing: coordinator.cancelPairing()
            }
        case .tryAgain: coordinator.retryBridgeLink()
        case .forget: confirmForgetBridge(from: collectionView.cellForItem(at: indexPath) ?? collectionView)
        case .diagnostics: showDiagnostics()
        case .pairingButton:
            switch pairingButton {
            case .pair, .tryAgain: pairTapped()
            case .cancel: coordinator.cancelPairing()
            }
        case .header, .firmware, .otherDevice, .forgetNote, .pairingStatus, .bluetoothNote:
            break
        }
        refresh()
    }

    // MARK: - Alerts

    /// `closesSheet`: OK also closes this sheet (pairing mode, after the bridge key was stored).
    private func showMessage(_ title: String, _ message: String, closesSheet: Bool = false) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L("OK", "好"), style: .default) { [weak self] _ in
            if closesSheet { self?.closeSheet() }
        })
        alertHost.present(alert, animated: true)
    }

    /// Closes this sheet (its navigation controller) unless it is already being dismissed; leaving the flow then runs
    /// `stopObserving` (viewDidDisappear).
    private func closeSheet() {
        let presented: UIViewController = navigationController ?? self
        guard let presenter = presented.presentingViewController, !presented.isBeingDismissed else { return }
        presenter.dismiss(animated: true)
    }
}
