// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// The "Add iPhone" sheet, step by step, on top of the existing coordinator functions:
//  0. While the sheet is open the bridge's RFCOMM auto-connect is held off (`holdAutoConnectForAddPhone`; released on
//     every exit path), so nothing reconnects the previously selected phone meanwhile.
//  1. Prepare — "Unlock the iPhone, open Settings > Bluetooth and keep it open". The bridge link is kept up by the app
//     while it is in the foreground (`BridgeLinkPolicy`); the sheet only waits for it if it is still coming up.
//  2. Search — the bridge's inquiry (`startScan`, ≈ 10 s; refused while CarPlay runs; "Disconnect iPhone & Search"
//     after a confirmation when an RFCOMM session is open), results as they arrive (phones first; name, signal).
//     Firmware without scan support, or the user's choice: type the address instead (Manual).
//  3. Pair — LIST_BONDS: a phone the bridge is already bonded with skips pairing. Otherwise any other RFCOMM activity
//     (another device's session or connect, or a connect left over from an earlier attempt) is reset and its end
//     awaited, then the sheet sends RFCOMM_CONNECT to the chosen address itself
//     (BUSY is retried every second). That connection is what pairs the iPhone: BRIDGE_PROTOCOL.md §5.3 — a
//     host-initiated RFCOMM_CONNECT authorises pairing with exactly that address, whatever the pairing mode, without a
//     PAIRING_CONFIRM_REQUEST (the bridge accepts, the user confirms on the iPhone). The bridge's pairing mode
//     (SET_PAIRING_MODE, which would let any device in range bond) is therefore not opened by this sheet.
//     A PAIRING_CONFIRM_REQUEST can still arrive (e.g. HOST_CONFIRMS left set on the bridge): while the sheet is open it
//     is accepted only on the user's tap and only if its address is the chosen iPhone's; any other is rejected at once
//     and logged. Success: PAIRING_COMPLETE(success) for that address or the RFCOMM session opening with it. Failure:
//     the existing hint texts (`BridgeFailureHint`), PAIRING_COMPLETE(failed), the connect ending without a session, or
//     no outcome within 60 s. Cancel / failure / timeout reset the RFCOMM activity with the chosen iPhone (§5.4:
//     RFCOMM_DISCONNECT(0) cancels a pending connect), so a pairing cannot complete after the user gave up.
//  4. Done — the phone is in `PhoneStore` (selected, the bridge's target) and its card appears on the Display tab.
//  Every exit: the RFCOMM session (or connect) the sheet opened is closed unless a receiver session runs
//  (`WirelessBridgeCoordinator.closePhoneConnectionAfterScreen`; the bridge link stays up), then the auto-connect hold is
//  released — outside a session that opens nothing, so Bluetooth to the new phone is connected only when the user taps
//  Connect.
//
// Bluetooth facts behind the texts: the iPhone is only discoverable, and only accepts a new pairing, while it is
// unlocked with Settings > Bluetooth open (docs/IOS_ARCHITECTURE.md §5.2a, ESPCarKit-bridge docs/BLUETOOTH_PROFILE.md §3).
// The bridge keeps at most 16 Bluetooth pairings.
import UIKit
import ESPBridge
import DeviceModel
import AppLocalization

final class AddPhoneViewController: UIViewController {
    var onFinished: ((StoredPhone?) -> Void)?
    /// The sheet is open (its cleanup has not run): pairing requests go to `handlePairingRequest`.
    var isActive: Bool { isViewLoaded && !tornDown }

    private struct Candidate: Equatable {
        var address: BDAddr
        var name: String
    }

    private enum Step: Equatable {
        case prepare
        case search
        case manual
        case pairing(Candidate)
        case failed(Candidate, String)
        case done(StoredPhone)
    }

    private let coordinator: WirelessBridgeCoordinator
    private let phoneStore: PhoneStore
    private var step: Step = .prepare

    // Views (rebuilt per step; updated in place within a step).
    private let scroll = UIScrollView()
    private let content = UIStackView()
    private let statusLine = StatusLineView()
    private let noteLabel = CardStyle.label(.footnote, color: .secondaryLabel)
    private let primaryButton = UIButton(type: .system)
    private let secondaryButton = UIButton(type: .system)
    private let resultsStack = UIStackView()
    private var resultRows: [BDAddr: UIButton] = [:]
    private let addressRow = FieldRowView(title: L("Address", "地址"))
    private let nameRow = FieldRowView(title: L("Name", "名称"))
    private let confirmBox = UIStackView()
    private let codeLabel = CardStyle.label(.largeTitle, weight: .bold)

    // Flow state.
    private var refreshTimer: Timer?
    /// The end-of-flow cleanup ran (the RFCOMM activity the sheet opened closed unless a session runs, auto-connect hold released; the bridge link stays).
    private var tornDown = false
    /// Increased by every pairing attempt and by its end: a late completion of an older attempt does nothing.
    private var attemptID = 0
    private var pairingStartedAt: Date?
    /// LIST_BONDS of the attempt: sent / answered (no bond with the candidate: connect).
    private var bondCheckInFlight = false
    private var bondCheckDone = false
    /// The RFCOMM activity with another device was reset for this attempt; its end is awaited before connecting.
    private var resetOtherSent = false
    /// RFCOMM_CONNECT to the candidate sent, no RESPONSE yet / accepted by the bridge (its outcome is awaited).
    private var connectInFlight = false
    private var connectStarted = false
    /// After RESPONSE(BUSY): not before this time (§5.3: retry every second).
    private var nextConnectAt = Date.distantPast
    private var pairingRequest: BridgePairingRequest?
    private var pairingCompleted: (address: BDAddr, success: Bool)?
    private static let pairingTimeout: TimeInterval = 60

    init(coordinator: WirelessBridgeCoordinator, phoneStore: PhoneStore) {
        self.coordinator = coordinator
        self.phoneStore = phoneStore
        super.init(nibName: nil, bundle: nil)
        title = L("Add iPhone", "添加 iPhone")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(cancelTapped))
        // The system Cancel follows the language only from the next launch (accepted, §9c).
        // No swipe-down: Cancel ends the flow cleanly (pairing mode, target phone). Set on the presented navigation controller.
        (navigationController ?? self).isModalInPresentation = true

        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.keyboardDismissMode = .interactive
        view.addSubview(scroll)
        content.axis = .vertical
        content.spacing = 16
        content.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(content)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 24),
            content.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            content.leadingAnchor.constraint(equalTo: view.readableContentGuide.leadingAnchor, constant: 8),
            content.trailingAnchor.constraint(equalTo: view.readableContentGuide.trailingAnchor, constant: -8),
        ])

        primaryButton.addAction(UIAction { [weak self] _ in self?.primaryTapped() }, for: .primaryActionTriggered)
        secondaryButton.addAction(UIAction { [weak self] _ in self?.secondaryTapped() }, for: .primaryActionTriggered)
        [primaryButton, secondaryButton].forEach { $0.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true }
        resultsStack.axis = .vertical
        resultsStack.spacing = 8
        noteLabel.isHidden = true

        addressRow.field.placeholder = "AA:BB:CC:DD:EE:FF"
        addressRow.field.keyboardType = .asciiCapable
        addressRow.field.accessibilityLabel = L("iPhone Bluetooth address", "iPhone 蓝牙地址")
        nameRow.field.placeholder = L("Optional, e.g. Anna’s iPhone", "可选，例如“小安的 iPhone”")
        nameRow.field.autocapitalizationType = .words
        for field in [addressRow.field, nameRow.field] {
            field.borderStyle = .roundedRect
            field.addAction(UIAction { [weak self] _ in self?.update() }, for: .editingChanged)
        }

        confirmBox.axis = .vertical
        confirmBox.spacing = 10
        confirmBox.alignment = .center

        // No automatic RFCOMM_CONNECT (to the previously selected phone) while the sheet is open. The bridge link is
        // kept up by the app (`BridgeLinkPolicy`); only a link stopped after a failure is tried again — opening the sheet
        // is a user action that needs it (as Try Again).
        coordinator.holdAutoConnectForAddPhone()
        if coordinator.status.transport.transportState.hasPrefix("failed") { coordinator.retryBridgeLink() }
        render()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if refreshTimer == nil {
            refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.update() }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        refreshTimer?.invalidate()
        refreshTimer = nil
        // Dismissed by something other than Cancel / Done (e.g. the presenter): the same cleanup as Cancel.
        if isBeingDismissed || navigationController?.isBeingDismissed == true {
            abandon(reason: "sheet dismissed")
        }
    }

    // MARK: - Steps

    private func go(_ next: Step) {
        step = next
        render()
        if !UIAccessibility.isReduceMotionEnabled {
            UIView.transition(with: content, duration: 0.25, options: .transitionCrossDissolve, animations: nil)
        }
        UIAccessibility.post(notification: .screenChanged, argument: content.arrangedSubviews.first)
        if case .pairing(let candidate) = next { startPairing(candidate) }
    }

    /// Rebuilds the content for the current step (once per step; `update` changes what is inside).
    private func render() {
        content.arrangedSubviews.forEach { $0.removeFromSuperview() }
        resultsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        resultRows.removeAll()
        confirmBox.arrangedSubviews.forEach { $0.removeFromSuperview() }
        noteLabel.text = nil
        noteLabel.isHidden = true

        switch step {
        case .prepare:
            addHero(symbol: "iphone.radiowaves.left.and.right", title: L("Get your iPhone ready", "准备好你的 iPhone"))
            addSteps([L("Unlock the iPhone.", "解锁 iPhone。"),
                      L("Open Settings > Bluetooth and keep that screen open.", "打开“设置”>“蓝牙”，并保持该页面打开。"),
                      L("Keep the iPhone near the ESP32.", "让 iPhone 靠近 ESP32。")])
            content.addArrangedSubview(statusLine)
            content.addArrangedSubview(noteLabel)
            addButtons(primary: Glass.primaryButton(title: L("Search for iPhone", "搜索 iPhone"), image: "magnifyingglass"),
                       secondary: Glass.secondaryButton(title: L("Enter Address Manually", "手动输入地址"), image: "keyboard"))
        case .search:
            addHero(symbol: "dot.radiowaves.left.and.right", title: L("Choose your iPhone", "选择你的 iPhone"))
            content.addArrangedSubview(statusLine)
            content.addArrangedSubview(resultsStack)
            content.addArrangedSubview(noteLabel)
            addButtons(primary: Glass.primaryButton(title: L("Search Again", "再次搜索"), image: "arrow.clockwise"),
                       secondary: Glass.secondaryButton(title: L("Enter Address Manually", "手动输入地址"), image: "keyboard"))
        case .manual:
            addHero(symbol: "keyboard", title: L("Enter the iPhone's address", "输入 iPhone 的地址"))
            content.addArrangedSubview(body(L("On the iPhone: Settings > General > About > Bluetooth. Keep Settings > "
                                              + "Bluetooth open afterwards for pairing.",
                                              "在 iPhone 上：“设置”>“通用”>“关于本机”>“蓝牙”。之后请保持“设置”>“蓝牙”打开，以便配对。")))
            content.addArrangedSubview(addressRow)
            content.addArrangedSubview(nameRow)
            content.addArrangedSubview(noteLabel)
            addButtons(primary: Glass.primaryButton(title: L("Continue", "继续"), image: "arrow.right"), secondary: nil)
        case .pairing(let candidate):
            let who = candidate.name.isEmpty ? candidate.address.description : candidate.name
            addHero(symbol: "link", title: L("Pairing with \(who)", "正在与 \(who) 配对"))
            addSteps([L("Keep the iPhone unlocked with Settings > Bluetooth open.", "保持 iPhone 处于解锁状态，并打开“设置”>“蓝牙”。"),
                      L("When the iPhone asks, tap Pair. If it shows a code, check that it matches the one shown here.",
                        "iPhone 询问时，轻点“配对”。如果 iPhone 显示代码，请确认它与此处显示的代码一致。")])
            content.addArrangedSubview(statusLine)
            content.addArrangedSubview(confirmBox)
            content.addArrangedSubview(noteLabel)
            addButtons(primary: nil, secondary: Glass.secondaryButton(title: L("Cancel Pairing", "取消配对"), image: "xmark", tint: .systemRed))
        case .failed(_, let why):
            addHero(symbol: "exclamationmark.triangle", title: L("Pairing did not complete", "配对未完成"), tint: .systemOrange)
            content.addArrangedSubview(body(why))
            addButtons(primary: Glass.primaryButton(title: L("Try Again", "重试"), image: "arrow.clockwise"),
                       secondary: Glass.secondaryButton(title: L("Choose Another iPhone", "选择另一部 iPhone"), image: "list.bullet"))
        case .done(let phone):
            addHero(symbol: "checkmark.circle.fill", title: L("\(phone.displayName) is ready", "\(phone.displayName) 已就绪"), tint: .systemGreen)
            content.addArrangedSubview(body(L("Tap Connect on its card to start CarPlay.", "轻点其卡片上的“连接”即可启动 CarPlay。")))
            addButtons(primary: Glass.primaryButton(title: L("Done", "完成")), secondary: nil)
        }
        update()
    }

    private func addHero(symbol: String, title: String, tint: UIColor = .systemBlue) {
        let icon = UIImageView(image: UIImage(systemName: symbol))
        icon.tintColor = tint
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 44, weight: .regular)
        icon.contentMode = .center
        icon.isAccessibilityElement = false
        let label = CardStyle.label(.title2, weight: .bold)
        label.text = title
        label.textAlignment = .center
        label.accessibilityTraits = .header
        let stack = UIStackView(arrangedSubviews: [icon, label])
        stack.axis = .vertical
        stack.spacing = 12
        stack.alignment = .center
        content.addArrangedSubview(stack)
    }

    private func addSteps(_ lines: [String]) {
        let box = UIStackView()
        box.axis = .vertical
        box.spacing = 10
        for (index, line) in lines.enumerated() {
            let number = CardStyle.label(.headline, color: .systemBlue)
            number.text = "\(index + 1)"
            number.setContentHuggingPriority(.required, for: .horizontal)
            number.isAccessibilityElement = false
            let text = CardStyle.label(.body)
            text.text = line
            text.accessibilityLabel = L("Step \(index + 1): \(line)", "第 \(index + 1) 步：\(line)")
            let row = UIStackView(arrangedSubviews: [number, text])
            row.spacing = 12
            row.alignment = .firstBaseline
            box.addArrangedSubview(row)
        }
        let card = UIView()
        card.backgroundColor = .secondarySystemGroupedBackground
        Glass.applyCorners(to: card, radius: 20)
        box.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(box)
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 18),
            box.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -18),
            box.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            box.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
        ])
        content.addArrangedSubview(card)
    }

    private func body(_ text: String) -> UILabel {
        let label = CardStyle.label(.body, color: .secondaryLabel)
        label.text = text
        label.textAlignment = .center
        return label
    }

    private func addButtons(primary: UIButton.Configuration?, secondary: UIButton.Configuration?) {
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 10
        if let primary { primaryButton.configuration = primary; stack.addArrangedSubview(primaryButton) }
        if let secondary { secondaryButton.configuration = secondary; stack.addArrangedSubview(secondaryButton) }
        content.setCustomSpacing(24, after: content.arrangedSubviews.last ?? content)
        content.addArrangedSubview(stack)
    }

    // MARK: - Live update (4 Hz)

    private func update() {
        guard isViewLoaded else { return }
        let s = coordinator.status
        let t = s.transport
        switch step {
        case .prepare, .search:
            updateBridgeLine(s)
            let scanning = t.inquiryActive
            var note: String?
            var canScan = t.linkReady && !scanning
            if s.scanBlockedByAirPlay {
                note = WirelessBridgeCoordinator.scanUnavailableDuringAirPlayNote
                canScan = false
            } else if t.inquirySupported == false {
                note = L("This ESP32 firmware cannot search for devices. Enter the iPhone's address instead.",
                         "此 ESP32 固件无法搜索设备。请改为输入 iPhone 的地址。")
                canScan = false
            } else if t.linkReady, t.rfcommActive, !scanning {
                note = L("The ESP32 is connected to an iPhone over Bluetooth. Searching disconnects it first.",
                         "ESP32 已通过蓝牙连接到一部 iPhone。搜索会先断开该连接。")
            }
            if let bonds = t.bondCount, bonds >= PhoneStore.maximumPhones {
                note = [note, L("The ESP32 already stores \(bonds) Bluetooth pairings, its maximum. Delete an iPhone you no "
                                + "longer use first, or the bridge may drop an older pairing.",
                                "ESP32 已存储 \(bonds) 个蓝牙配对，已达上限。请先删除不再使用的 iPhone，否则桥接器可能会丢弃较早的配对。")]
                    .compactMap { $0 }.joined(separator: "\n")
            }
            if step == .search {
                if scanning {
                    statusLine.set(text: L("Searching… (about 10 seconds)", "正在搜索…（约 10 秒）"), color: .systemOrange, busy: true)
                } else if t.linkReady {
                    statusLine.set(text: s.scanNote ?? L("Search finished", "搜索完成"), color: .systemGray, busy: false)
                }
                if !scanning, s.scanResults.isEmpty, s.scanNote != nil {
                    note = [note, L("No iPhone found. Make sure it is unlocked with Settings > Bluetooth open, then search again.",
                                    "未找到 iPhone。请确认它已解锁且已打开“设置”>“蓝牙”，然后再次搜索。")]
                        .compactMap { $0 }.joined(separator: "\n")
                }
                updateResults(s.scanResults)
                let configuration = scanning ? Glass.secondaryButton(title: L("Stop", "停止"), image: "stop.fill")
                    : Glass.primaryButton(title: L("Search Again", "再次搜索"), image: "arrow.clockwise")
                if primaryButton.configuration?.title != configuration.title { primaryButton.configuration = configuration }
                primaryButton.isEnabled = scanning || canScan
            } else {
                let needsDisconnect = t.linkReady && t.rfcommActive
                let title = needsDisconnect ? L("Disconnect iPhone & Search", "断开 iPhone 并搜索") : L("Search for iPhone", "搜索 iPhone")
                if primaryButton.configuration?.title != title {
                    primaryButton.configuration = Glass.primaryButton(title: title, image: "magnifyingglass")
                }
                primaryButton.isEnabled = canScan
            }
            setNote(note)
        case .manual:
            let text = (addressRow.field.text ?? "").trimmingCharacters(in: .whitespaces)
            let valid = BDAddr(string: text)?.nonZero != nil
            addressRow.isInvalid = !text.isEmpty && !valid && !addressRow.field.isFirstResponder
            primaryButton.isEnabled = valid
            setNote(!text.isEmpty && !valid ? L("Use the form AA:BB:CC:DD:EE:FF.", "请使用 AA:BB:CC:DD:EE:FF 的格式。") : nil)
        case .pairing(let candidate):
            updatePairing(candidate, s)
        case .failed, .done:
            break
        }
    }

    private func updateBridgeLine(_ s: WirelessBridgeStatus) {
        let t = s.transport
        if t.linkReady {
            if step == .prepare { statusLine.set(text: L("ESP32 connected", "ESP32 已连接"), color: .systemGreen, busy: false) }
        } else if let problem = DevicesViewController.bluetoothProblem(t.ble.bluetoothState) {
            statusLine.set(text: problem, color: .systemRed, busy: false)
        } else if t.transportState.hasPrefix("failed") {
            let why = t.lastError?.current ?? t.transportState
            statusLine.set(text: L("Can't reach the ESP32: \(why)", "无法连接 ESP32：\(why)"), color: .systemRed, busy: false)
        } else {
            statusLine.set(text: L("Connecting to the ESP32…", "正在连接 ESP32…"), color: .systemOrange, busy: true)
        }
    }

    private func setNote(_ text: String?) {
        if noteLabel.text != text { noteLabel.text = text }
        if noteLabel.isHidden != (text == nil) { noteLabel.isHidden = text == nil }
    }

    /// One row per device, phones first; rows are updated in place (a name reported later replaces "Unnamed device").
    private func updateResults(_ results: [InquiryResultEvent]) {
        let ordered = results.filter(\.isPhone) + results.filter { !$0.isPhone }
        let addresses = ordered.map(\.address)
        if addresses != resultsStack.arrangedSubviews.compactMap({ view in resultRows.first { $0.value === view }?.key }) {
            resultsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
            for result in ordered {
                let row = resultRows[result.address] ?? makeResultRow(result.address)
                resultsStack.addArrangedSubview(row)
            }
        }
        for result in ordered { configure(resultRows[result.address], with: result) }
    }

    private func makeResultRow(_ address: BDAddr) -> UIButton {
        let row = UIButton(type: .system)
        row.addAction(UIAction { [weak self] _ in self?.pick(address) }, for: .primaryActionTriggered)
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 56).isActive = true
        resultRows[address] = row
        return row
    }

    private func configure(_ row: UIButton?, with result: InquiryResultEvent) {
        guard let row else { return }
        var configuration = UIButton.Configuration.gray()
        configuration.cornerStyle = .large
        configuration.baseForegroundColor = .label
        configuration.background.backgroundColor = .secondarySystemGroupedBackground
        configuration.title = result.name.isEmpty ? L("Unnamed device", "未命名设备") : result.name
        let known = phoneStore.phone(address: result.address) != nil
        let signal = Self.signalText(result.rssiDBm)
        configuration.subtitle = [result.isPhone ? L("iPhone or phone", "iPhone 或手机") : L("Other device", "其他设备"), signal,
                                  known ? L("already added", "已添加") : nil,
                                  result.address.description].compactMap { $0 }.joined(separator: " · ")
        configuration.image = UIImage(systemName: result.isPhone ? "iphone" : "dot.radiowaves.left.and.right")
        configuration.imagePadding = 12
        configuration.titleAlignment = .leading
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 14, bottom: 12, trailing: 14)
        if row.configuration?.title != configuration.title || row.configuration?.subtitle != configuration.subtitle {
            row.configuration = configuration
            row.contentHorizontalAlignment = .leading
            row.accessibilityLabel = configuration.title
            row.accessibilityValue = configuration.subtitle
            row.accessibilityHint = L("Pairs this device with the ESP32.", "将此设备与 ESP32 配对。")
        }
    }

    /// Signal strength in words (RSSI in dBm).
    private static func signalText(_ rssi: Int?) -> String {
        guard let rssi else { return L("signal unknown", "信号未知") }
        switch rssi {
        case (-60)...: return L("strong signal", "信号强")
        case (-75)...: return L("good signal", "信号良好")
        default: return L("weak signal", "信号弱")
        }
    }

    // MARK: - Actions

    private func primaryTapped() {
        switch step {
        case .prepare:
            startSearch()
        case .search:
            if coordinator.status.transport.inquiryActive {
                coordinator.cancelScan()
            } else {
                startSearch()
            }
        case .manual:
            view.endEditing(true)
            guard let address = BDAddr(string: (addressRow.field.text ?? "").trimmingCharacters(in: .whitespaces))?.nonZero else { return }
            go(.pairing(Candidate(address: address, name: nameRow.field.text ?? "")))
        case .failed(let candidate, _):
            go(.pairing(candidate))
        case .done(let phone):
            finish(phone)
        case .pairing:
            break
        }
        update()
    }

    private func secondaryTapped() {
        switch step {
        case .prepare, .search:
            if coordinator.status.transport.inquiryActive { coordinator.cancelScan() }
            go(.manual)
            addressRow.field.becomeFirstResponder()
        case .pairing(let candidate):
            endPairingAttempt(candidate, succeeded: false, reason: "cancelled by the user")
            go(.prepare)
        case .failed:
            go(.prepare)
        case .manual, .done:
            break
        }
    }

    private func startSearch() {
        let s = coordinator.status
        guard !s.scanBlockedByAirPlay else { return }
        if s.transport.rfcommActive {
            let alert = UIAlertController(
                title: L("Disconnect the iPhone and search?", "断开 iPhone 并搜索？"),
                message: L("The ESP32 cannot search while it is connected to an iPhone over Bluetooth. This closes that "
                    + "connection.", "ESP32 通过蓝牙连接到 iPhone 时无法搜索。这会关闭该连接。"),
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: L("Cancel", "取消"), style: .cancel))
            alert.addAction(UIAlertAction(title: L("Disconnect & Search", "断开并搜索"), style: .destructive) { [weak self] _ in
                self?.coordinator.startScan(disconnectingPhone: true)
                if self?.step != .search { self?.go(.search) }
            })
            present(alert, animated: true)
            return
        }
        coordinator.startScan()
        if step != .search { go(.search) }
    }

    private func pick(_ address: BDAddr) {
        if coordinator.status.transport.inquiryActive { coordinator.cancelScan() }
        let name = coordinator.status.scanResults.first { $0.address == address }?.name ?? ""
        go(.pairing(Candidate(address: address, name: name)))
    }

    // MARK: - Pairing

    private func startPairing(_ candidate: Candidate) {
        guard phoneStore.phone(address: candidate.address) != nil || !phoneStore.isFull else {
            go(.failed(candidate, L("This app already keeps \(PhoneStore.maximumPhones) iPhones. Delete one first.",
                                    "此 App 中已有 \(PhoneStore.maximumPhones) 部 iPhone。请先删除一部。")))
            return
        }
        // Bluetooth is not touched while AirPlay is active (the same rule as the scan).
        guard !coordinator.scanBlockedByAirPlay else {
            go(.failed(candidate, L("Pairing is unavailable while CarPlay is running. Try again when CarPlay has ended.",
                                    "CarPlay 运行期间无法配对。请在 CarPlay 结束后重试。")))
            return
        }
        attemptID += 1
        pairingStartedAt = Date()
        bondCheckInFlight = false
        bondCheckDone = false
        resetOtherSent = false
        connectInFlight = false
        connectStarted = false
        nextConnectAt = .distantPast
        pairingRequest = nil
        pairingCompleted = nil
        DiagnosticLog.shared.append(.app, "Add iPhone: pairing \(candidate.address)"
                                    + (candidate.name.isEmpty ? "" : " (\"\(candidate.name)\")") + " started")
        update()
    }

    /// LIST_BONDS: a phone the bridge already has a bond with needs no pairing.
    private func startBondCheck(_ candidate: Candidate) {
        bondCheckInFlight = true
        let attempt = attemptID
        coordinator.listBonds { [weak self] result in
            guard let self, attempt == self.attemptID, case .pairing(let current) = self.step, current == candidate else { return }
            self.bondCheckInFlight = false
            switch result {
            case .success(let bonds):
                self.bondCheckDone = true
                if bonds.contains(where: { $0.address == candidate.address }) {
                    DiagnosticLog.shared.append(.app, "Add iPhone: \(candidate.address) is already bonded on the bridge; "
                                                + "pairing skipped")
                    self.succeed(candidate)
                    return
                }
            case .failure(let error):
                // Link lost meanwhile: asked again once it is back. Otherwise connect anyway (a bonded phone just opens).
                if self.coordinator.status.transport.linkReady {
                    DiagnosticLog.shared.append(.app, "Add iPhone: LIST_BONDS failed (\(error)); connecting anyway")
                    self.bondCheckDone = true
                }
            }
            self.update()
        }
    }

    /// RFCOMM_CONNECT to the candidate (the activity with any other device has ended). BUSY: again in 1 s.
    private func issueConnect(_ candidate: Candidate) {
        connectInFlight = true
        let attempt = attemptID
        coordinator.connectPhone(candidate.address) { [weak self] result in
            guard let self, attempt == self.attemptID, case .pairing(let current) = self.step, current == candidate else { return }
            self.connectInFlight = false
            switch result {
            case .success:
                self.connectStarted = true
            case .failure(.failed(status: .busy, _)):
                self.nextConnectAt = Date().addingTimeInterval(1)
            case .failure(let error):
                // A lost link is waited out (connected again when it is back); anything else ends the attempt.
                guard self.coordinator.status.transport.linkReady else { break }
                self.fail(candidate, L("The ESP32 could not start the connection to the iPhone (\(error)).",
                                       "ESP32 无法发起与 iPhone 的连接（\(error)）。"),
                          logged: "The ESP32 could not start the connection to the iPhone (\(error)).")
                return
            }
            self.update()
        }
    }

    private func updatePairing(_ candidate: Candidate, _ s: WirelessBridgeStatus) {
        let t = s.transport
        guard pairingStartedAt != nil else { return }   // the step is being entered; `startPairing` follows
        if let completed = pairingCompleted, completed.address == candidate.address {
            if completed.success {
                succeed(candidate)
            } else {
                // The bridge's hint for this phone if there is one (shown in the interface language, logged in English).
                let hint = coordinator.transport.failureHint.flatMap { $0.address == candidate.address ? $0.userText : nil }
                fail(candidate, hint?.current
                     ?? L("The iPhone did not accept the pairing. Keep Settings > Bluetooth open and try again.",
                          "iPhone 没有接受配对。请保持“设置”>“蓝牙”打开，然后重试。"),
                     logged: hint?.english
                        ?? "The iPhone did not accept the pairing. Keep Settings > Bluetooth open and try again.")
            }
            return
        }
        let activity = coordinator.rfcommActivityAddress
        if case .open(let session)? = coordinator.transport.rfcommActivity, session.remoteAddress == candidate.address {
            succeed(candidate)
            return
        }
        if let started = pairingStartedAt, Date().timeIntervalSince(started) > Self.pairingTimeout {
            fail(candidate, L("The iPhone did not answer. Unlock it, keep Settings > Bluetooth open and near the ESP32, then try again.",
                              "iPhone 没有响应。请解锁 iPhone 并让它靠近 ESP32，保持“设置”>“蓝牙”打开，然后重试。"),
                 logged: "The iPhone did not answer. Unlock it, keep Settings > Bluetooth open and near the ESP32, then try again.")
            return
        }
        guard t.linkReady else {
            // The link dropped: whatever was under way on it is gone; start over once it is back.
            connectStarted = false
            resetOtherSent = false
            updateBridgeLine(s)
            return
        }
        if !bondCheckDone {
            if !bondCheckInFlight { startBondCheck(candidate) }
            statusLine.set(text: L("Checking the ESP32's pairings…", "正在检查 ESP32 的配对…"), color: .systemOrange, busy: true)
            return
        }
        if connectStarted {
            if activity == nil {
                // The connect ended without a session (RFCOMM_CONNECT_FAILED): the hint says why.
                let hint = coordinator.transport.failureHint.flatMap { $0.address == candidate.address ? $0.userText : nil }
                fail(candidate, hint?.current
                     ?? L("The iPhone could not be reached. Unlock it, keep Settings > Bluetooth open and near the ESP32, "
                          + "then try again.",
                          "无法连接 iPhone。请解锁 iPhone 并让它靠近 ESP32，保持“设置”>“蓝牙”打开，然后重试。"),
                     logged: hint?.english
                        ?? "The iPhone could not be reached. Unlock it, keep Settings > Bluetooth open and near the ESP32, "
                        + "then try again.")
                return
            }
        } else if !connectInFlight {
            if activity != nil {
                // Something else keeps the bridge busy — another device's session or connect, or a connect left over
                // from an earlier attempt (cancelled then; its end is still on its way): reset it and wait until it has
                // ended, so this attempt's outcome cannot be confused with it. (An open session with the candidate
                // already counted as success above.)
                if !resetOtherSent {
                    resetOtherSent = true
                    coordinator.resetPhoneConnection(to: nil, reason: "Add iPhone connects to \(candidate.address)")
                }
                statusLine.set(text: L("Ending the ESP32's other Bluetooth connection…", "正在结束 ESP32 的其他蓝牙连接…"), color: .systemOrange, busy: true)
                return
            }
            if Date() >= nextConnectAt { issueConnect(candidate) }
        }
        if let request = pairingRequest {
            statusLine.set(text: L("Confirm the pairing", "确认配对"), color: .systemOrange, busy: false)
            showConfirmation(request, for: candidate)
        } else {
            statusLine.set(text: connectStarted ? L("Waiting for the iPhone… Tap Pair on the iPhone when it asks.",
                                                      "正在等待 iPhone…请在 iPhone 询问时轻点“配对”。")
                                                : L("Contacting the iPhone…", "正在连接 iPhone…"),
                           color: .systemOrange, busy: true)
        }
    }

    private func showConfirmation(_ request: BridgePairingRequest, for candidate: Candidate) {
        guard confirmBox.arrangedSubviews.isEmpty else { return }
        let prompt = CardStyle.label(.body)
        prompt.textAlignment = .center
        let who = candidate.name.isEmpty ? request.address : "“\(candidate.name)” (\(request.address))"
        prompt.text = request.showNumeric
            ? L("\(who) asks to pair with the ESP32. Does the iPhone show this code?", "\(who) 请求与 ESP32 配对。iPhone 上是否显示了这个代码？")
            : L("\(who) asks to pair with the ESP32.", "\(who) 请求与 ESP32 配对。")
        confirmBox.addArrangedSubview(prompt)
        if request.showNumeric {
            codeLabel.text = request.displayNumber
            codeLabel.font = BridgeFonts.monospacedDigits(.largeTitle)
            let digits = request.displayNumber.map(String.init).joined(separator: " ")
            codeLabel.accessibilityLabel = L("Code \(digits)", "代码 \(digits)")
            confirmBox.addArrangedSubview(codeLabel)
        }
        let accept = UIButton(type: .system)
        accept.configuration = Glass.primaryButton(title: request.showNumeric ? L("Codes Match", "代码一致") : L("Accept", "接受"), image: "checkmark")
        accept.addAction(UIAction { [weak self] _ in self?.reply(accept: true) }, for: .primaryActionTriggered)
        let reject = UIButton(type: .system)
        reject.configuration = Glass.secondaryButton(title: L("Reject", "拒绝"), image: "xmark", tint: .systemRed)
        reject.addAction(UIAction { [weak self] _ in self?.reply(accept: false) }, for: .primaryActionTriggered)
        let buttons = UIStackView(arrangedSubviews: [reject, accept])
        buttons.spacing = 12
        buttons.distribution = .fillEqually
        confirmBox.addArrangedSubview(buttons)
        UIAccessibility.post(notification: .layoutChanged, argument: prompt)
    }

    private func reply(accept: Bool) {
        guard let request = pairingRequest else { return }
        // Only a request from the chosen iPhone is ever held here (`handlePairingRequest`); checked again anyway.
        let allowed: Bool
        if case .pairing(let candidate) = step, BDAddr(string: request.address) == candidate.address { allowed = true } else { allowed = false }
        coordinator.replyToPairing(request, accept: accept && allowed)
        pairingRequest = nil
        confirmBox.arrangedSubviews.forEach { $0.removeFromSuperview() }
        update()
    }

    /// From `DevicesViewController` (it owns the coordinator's pairing callbacks), for every PAIRING_CONFIRM_REQUEST
    /// while this sheet is open. Only a request whose address is the chosen iPhone's, during its pairing step, is put
    /// to the user; every other one is rejected at once and logged (a foreign device must never get bonded).
    func handlePairingRequest(_ request: BridgePairingRequest) {
        guard request != pairingRequest else { return }
        if case .pairing(let candidate) = step, BDAddr(string: request.address) == candidate.address {
            if let old = pairingRequest { coordinator.replyToPairing(old, accept: false) }
            DiagnosticLog.shared.append(.app, "Add iPhone: pairing confirmation requested by the chosen iPhone \(request.address)")
            pairingRequest = request
            confirmBox.arrangedSubviews.forEach { $0.removeFromSuperview() }
            update()
            return
        }
        let expected: String
        if case .pairing(let candidate) = step { expected = "the chosen iPhone is \(candidate.address)" } else { expected = "no iPhone is being paired" }
        DiagnosticLog.shared.append(.app, "Add iPhone: pairing request from \(request.address) rejected (\(expected))")
        coordinator.replyToPairing(request, accept: false)
    }

    func handlePairingComplete(address: String, success: Bool) {
        // Only while this attempt's own connect is under way (a late result of a cancelled earlier attempt is ignored).
        guard case .pairing = step, connectInFlight || connectStarted, let completed = BDAddr(string: address) else { return }
        pairingCompleted = (completed, success)
        if let request = pairingRequest, BDAddr(string: request.address) == completed {
            pairingRequest = nil
            confirmBox.arrangedSubviews.forEach { $0.removeFromSuperview() }
        }
        update()
    }

    private func succeed(_ candidate: Candidate) {
        endPairingAttempt(candidate, succeeded: true, reason: "paired")
        guard let phone = phoneStore.add(address: candidate.address, name: candidate.name) else {
            go(.failed(candidate, L("This app already keeps \(PhoneStore.maximumPhones) iPhones. Delete one first.",
                                    "此 App 中已有 \(PhoneStore.maximumPhones) 部 iPhone。请先删除一部。")))
            return
        }
        phoneStore.select(id: phone.id)
        coordinator.selectPhone(candidate.address, name: candidate.name)
        DiagnosticLog.shared.append(.app, "Add iPhone: \(candidate.address) added")
        go(.done(phone))
    }

    /// `why` is shown; `logged` is the English text for the log (the bridge's hint as `BridgeFailureHint.userText.english`).
    private func fail(_ candidate: Candidate, _ why: String, logged: String) {
        endPairingAttempt(candidate, succeeded: false, reason: "did not complete")
        DiagnosticLog.shared.append(.app, "Add iPhone: pairing \(candidate.address) did not complete: \(logged)")
        go(.failed(candidate, why))
    }

    /// Ends the attempt: later completions of it do nothing, a held confirmation is rejected, and — unless it succeeded —
    /// the RFCOMM activity with the candidate (connect in progress or open session) is reset, so the pairing cannot
    /// complete afterwards.
    private func endPairingAttempt(_ candidate: Candidate, succeeded: Bool, reason: String) {
        attemptID += 1
        if let request = pairingRequest {
            coordinator.replyToPairing(request, accept: false)
            pairingRequest = nil
        }
        if !succeeded {
            coordinator.resetPhoneConnection(to: candidate.address, reason: "Add iPhone pairing \(reason)")
        }
        pairingStartedAt = nil
        bondCheckInFlight = false
        bondCheckDone = false
        resetOtherSent = false
        connectInFlight = false
        connectStarted = false
    }

    // MARK: - End

    @objc private func cancelTapped() {
        if case .done(let phone) = step {
            finish(phone)
            return
        }
        abandon(reason: "cancelled by the user")
        onFinished?(nil)
        dismiss(animated: true)
    }

    private func finish(_ phone: StoredPhone?) {
        tearDown()
        onFinished?(phone)
        dismiss(animated: true)
    }

    /// No phone added (Cancel, or the sheet went away otherwise): stop the scan and the pairing attempt, then the common
    /// cleanup. Idempotent.
    private func abandon(reason: String) {
        guard !tornDown else { return }
        if coordinator.status.transport.inquiryActive { coordinator.cancelScan() }
        if case .pairing(let candidate) = step { endPairingAttempt(candidate, succeeded: false, reason: reason) }
        tearDown()
    }

    /// Safety net: a flow released without tearDown() (e.g. never presented) still lets go of the hold. The
    /// coordinator's release is idempotent.
    deinit {
        if !tornDown { coordinator.releaseAutoConnectHold() }
    }

    /// Every exit path: the RFCOMM session the sheet opened to pair the phone (or a connect still in progress) is closed
    /// unless a receiver session runs, and then the auto-connect hold is released, which outside a session opens
    /// nothing: Bluetooth to the phone is connected only when the user taps Connect. The bridge link itself stays up
    /// (kept while the app is in the foreground). Idempotent.
    private func tearDown() {
        guard !tornDown else { return }
        tornDown = true
        refreshTimer?.invalidate()
        refreshTimer = nil
        coordinator.closePhoneConnectionAfterScreen("Add iPhone")
        coordinator.releaseAutoConnectHold()
    }
}
