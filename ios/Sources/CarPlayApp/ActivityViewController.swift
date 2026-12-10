// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// The Activity tab (it replaced one text view of `ReceiverViewController`'s own last 200 lines): a
// timeline of the app's diagnostic log (`DiagnosticLog`, the same lines as the ESP32 screen's log and the export) —
// one list row per line with its time, a coloured source tag (APP / BRIDGE / IAP2 / SESSION / RTSP / MEDIA) and the
// message, warnings and errors marked with a symbol. Parsing, severity, the row cap and the filter are in
// `DeviceModel/ActivityTimeline` (Linux-tested).
//
// Updates: a 4 Hz timer, running only while the tab is on screen and the full-screen picture is not (`setVisible` from
// the host, plus the tab's own appearance), asks the source for its revision and takes only the lines added since the
// last one taken (`lines(after:)`), so a burst of log lines costs at most four list updates a second; the timeline keeps
// the newest `ActivityTimeline.defaultCapacity` (200) rows. Rows are identified by the log's line numbers, so an update
// is a diffable append (plus the removal of the oldest rows beyond the cap), never a reload.
// Following: the list follows new lines only while it is scrolled to the bottom; while the user reads older rows (or
// drags / scrolls) nothing is applied. A floating "Latest" button (Liquid Glass on iOS 26, `Glass.iconButton`) shows
// whenever the list is more than about one row (`bottomTolerance`) away from its bottom — whether or not new lines
// wait — and is hidden at the bottom; it jumps to the newest line and resumes following.
// Navigation bar: a filter menu (All Activity / Issues Only), a menu with Copy All, Share… and Clear, and a search field.
// Clear empties this list only; the diagnostic log, its export and the ESP32 screen's log keep their lines.
import UIKit
import AppLocalization
import DeviceModel

/// Where the Activity tab reads its lines.
protocol ActivityLogSource: AnyObject {
    /// Changes whenever a line is added or the log is cleared (cheap to poll).
    var revision: Int { get }
    /// The buffered lines added after line number `sequence`, and the number of the latest line (lines are numbered
    /// from 1).
    func lines(after sequence: Int) -> (sequence: Int, lines: [String])
}

extension DiagnosticLog: ActivityLogSource {}

final class ActivityViewController: UIViewController, UICollectionViewDelegate, UISearchResultsUpdating, LanguageRefreshing {
    private let source: ActivityLogSource
    private var timeline = ActivityTimeline()
    private var filter: ActivityFilter = .all
    private var query = ""

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, Int>!
    /// The entries of the applied snapshot by id (what the cells show).
    private var shownEntries: [Int: ActivityEntry] = [:]
    private var shownIDs: [Int] = []
    /// The source revision whose lines are in `timeline` (-1: none taken yet).
    private var takenRevision = -1
    /// The timeline changed (or the filter / search did) since the last apply.
    private var needsApply = true

    private var refreshTimer: Timer?
    private var appeared = false
    /// The host's answer: this tab is selected and the full-screen picture is not showing.
    private var hostVisible = true

    private let jumpButton = UIButton(type: .system)
    private let emptyLabel = UILabel()
    private lazy var filterItem = UIBarButtonItem(title: L("Filter", "筛选"), image: UIImage(systemName: "line.3.horizontal.decrease.circle"),
                                                  primaryAction: nil, menu: nil)
    private lazy var actionsItem = UIBarButtonItem(title: L("Actions", "操作"), image: UIImage(systemName: "ellipsis.circle"),
                                                   primaryAction: nil, menu: nil)

    init(source: ActivityLogSource = DiagnosticLog.shared) {
        self.source = source
        super.init(nibName: nil, bundle: nil)
        navigationItem.title = L("Activity", "日志")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: - Host interface

    /// The host shows / hides this tab (tab changes, full screen): updates run only while it is visible.
    func setVisible(_ visible: Bool) {
        hostVisible = visible
        updateTimer()
    }

    // MARK: - Layout

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground

        var configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
        configuration.showsSeparators = true
        let layout = UICollectionViewCompositionalLayout.list(using: configuration)
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .systemGroupedBackground
        collectionView.delegate = self
        collectionView.keyboardDismissMode = .onDrag
        collectionView.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.font = .preferredFont(forTextStyle: .body)
        emptyLabel.adjustsFontForContentSizeCategory = true
        emptyLabel.textColor = .secondaryLabel
        emptyLabel.textAlignment = .center
        emptyLabel.numberOfLines = 0

        var jump = Glass.iconButton(image: "arrow.down")
        jump.imagePadding = 6
        jump.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16)
        jumpButton.configuration = jump
        jumpButton.isHidden = true
        jumpButton.addTarget(self, action: #selector(jumpToLatest), for: .touchUpInside)
        jumpButton.translatesAutoresizingMaskIntoConstraints = false

        // Both views are in the hierarchy before any constraint is made.
        view.addSubview(collectionView)
        view.addSubview(jumpButton)
        if #available(iOS 17.0, *) {
            view.keyboardLayoutGuide.usesBottomSafeArea = false
        }
        let jumpAtSafeArea = jumpButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16)
        jumpAtSafeArea.priority = .defaultHigh
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            // The search keyboard: rows stay reachable above it.
            collectionView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            jumpButton.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            // Above the home indicator and above the keyboard; only inequalities are required, so these never conflict.
            jumpButton.bottomAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
            jumpButton.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor, constant: -16),
            jumpAtSafeArea,
        ])
        setContentScrollView(collectionView)

        let cellRegistration = UICollectionView.CellRegistration<ActivityLogCell, Int> { [weak self] cell, _, id in
            guard let entry = self?.shownEntries[id] else { return }
            cell.configure(entry)
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, id in
            collectionView.dequeueConfiguredReusableCell(using: cellRegistration, for: indexPath, item: id)
        }

        let search = UISearchController(searchResultsController: nil)
        search.searchResultsUpdater = self
        search.obscuresBackgroundDuringPresentation = false
        search.searchBar.autocapitalizationType = .none
        search.searchBar.autocorrectionType = .no
        navigationItem.searchController = search
        navigationItem.hidesSearchBarWhenScrolling = false
        definesPresentationContext = true

        actionsItem.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.actionsMenuElements() ?? [])
        }])
        navigationItem.rightBarButtonItems = [actionsItem, filterItem]
        applyTexts()
    }

    // MARK: - Language

    /// The interface language changed: every text set once above is set again, the empty state and the filter menu are
    /// rebuilt and the shown rows are reconfigured (their VoiceOver labels). The log lines themselves stay as logged.
    func applyLanguage() {
        navigationItem.title = L("Activity", "日志")
        guard isViewLoaded, dataSource != nil else { return }
        applyTexts()
        var snapshot = dataSource.snapshot()
        snapshot.reconfigureItems(snapshot.itemIdentifiers)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    /// The texts of the list, the Latest button, the search field and the bar buttons (viewDidLoad, language change).
    private func applyTexts() {
        collectionView.accessibilityLabel = L("Activity", "日志")
        jumpButton.configuration?.title = L("Latest", "最新")
        jumpButton.accessibilityLabel = L("Jump to Latest", "跳到最新")
        jumpButton.accessibilityHint = L("Shows the newest activity and follows new lines again.",
                                         "显示最新的日志，并重新跟随新的日志行。")
        navigationItem.searchController?.searchBar.placeholder = L("Search Activity", "搜索日志")
        filterItem.title = L("Filter", "筛选")
        filterItem.accessibilityLabel = L("Filter", "筛选")
        actionsItem.title = L("Actions", "操作")
        actionsItem.accessibilityLabel = L("Actions", "操作")
        updateFilterItem()
        updateEmptyState()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        appeared = true
        updateTimer()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // The list has its real size now (the update in viewWillAppear may have run before the first layout).
        if hostVisible { scrollToNewest() }
        updateJumpButton()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // A new list height (rotation, window size, keyboard) moves the bottom without a scroll event. Only the
        // button's `isHidden` can change (it is not in a stack view), so this cannot start another layout pass.
        updateJumpButton()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        appeared = false
        updateTimer()
    }

    // MARK: - Updates

    private func updateTimer() {
        let live = appeared && hostVisible && isViewLoaded
        if live, refreshTimer == nil {
            refreshTimer = Timer.scheduledTimer(timeInterval: 0.25, target: self, selector: #selector(tick),
                                                userInfo: nil, repeats: true)
            update(follow: true)   // shown again: the newest lines, at the bottom
        } else if !live {
            refreshTimer?.invalidate()
            refreshTimer = nil
        }
    }

    @objc private func tick() {
        updateJumpButton()   // also corrects a decision made on a layout pass before the list had sized its content
        update(follow: false)
    }

    /// Takes the new lines and applies them, unless the user is reading older rows (they wait until the list is back at
    /// the bottom). `follow`: apply and go to the newest line regardless (shown again, Latest, Clear, filter or search
    /// changed). The Latest button follows the scroll position, not this (`updateJumpButton`).
    private func update(follow: Bool) {
        guard isViewLoaded, dataSource != nil else { return }
        let revision = source.revision
        let pending = revision != takenRevision
        guard pending || needsApply || follow else { return }
        if !follow {
            // Never under the finger: retried on the next tick.
            guard !collectionView.isTracking, !collectionView.isDragging, !collectionView.isDecelerating else { return }
            guard shownIDs.isEmpty || isScrolledToBottom else { return }
        }
        if pending {
            let new = source.lines(after: timeline.lastSequence)
            if timeline.append(new.lines, endingAt: new.sequence).added > 0 { needsApply = true }
            takenRevision = revision
        }
        if needsApply { applyTimeline() }
        scrollToNewest()
        updateJumpButton()
    }

    private func applyTimeline() {
        needsApply = false
        let visible = timeline.visibleEntries(filter: filter, query: query)
        let ids = visible.map(\.id)
        defer { updateEmptyState() }   // also when only the filter or search changed (its wording follows them)
        guard ids != shownIDs else { return }
        shownEntries = Dictionary(uniqueKeysWithValues: visible.map { ($0.id, $0) })
        shownIDs = ids
        var snapshot = NSDiffableDataSourceSnapshot<Int, Int>()
        snapshot.appendSections([0])
        snapshot.appendItems(ids, toSection: 0)
        // Entries never change once shown (ids are line numbers), so the diff is appends and removals only.
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    /// About one row (a list row is at least 44 pt): closer to the bottom than this counts as at the bottom.
    private static let bottomTolerance: CGFloat = 44

    /// How far the end of the content is below the visible area (0 at the bottom; negative while the content is
    /// shorter than the list). Uses the adjusted insets, so the bars and the home indicator do not count.
    private var distanceFromBottom: CGFloat {
        let visibleBottom = collectionView.contentOffset.y + collectionView.bounds.height - collectionView.adjustedContentInset.bottom
        return collectionView.contentSize.height - visibleBottom
    }

    private var isScrolledToBottom: Bool { distanceFromBottom <= Self.bottomTolerance }

    /// Latest: shown whenever the list is scrolled away from its bottom by more than `bottomTolerance`, hidden at the
    /// bottom and while the list is empty. Called on every scroll (user or programmatic), after each update and on
    /// layout, so it never depends on new lines arriving.
    ///
    /// It is evaluated on every scroll, not only when new lines arrive: while this tab is on screen the log is usually
    /// quiet (updates stop during full-screen CarPlay), so a button that waits for new lines would rarely show.
    private func updateJumpButton() {
        guard isViewLoaded, collectionView != nil else { return }
        let hidden = shownIDs.isEmpty || isScrolledToBottom
        if jumpButton.isHidden != hidden { jumpButton.isHidden = hidden }
    }

    private func scrollToNewest() {
        guard !shownIDs.isEmpty else { return }
        let last = IndexPath(item: shownIDs.count - 1, section: 0)
        // Rows near the end are measured by the first scroll, which can change the content height; then to the very end
        // of the content (below the last row is the section's bottom inset), so the list is exactly at its bottom.
        collectionView.layoutIfNeeded()
        collectionView.scrollToItem(at: last, at: .bottom, animated: false)
        collectionView.layoutIfNeeded()
        let insets = collectionView.adjustedContentInset
        let bottom = max(-insets.top, collectionView.contentSize.height + insets.bottom - collectionView.bounds.height)
        collectionView.setContentOffset(CGPoint(x: collectionView.contentOffset.x, y: bottom), animated: false)
    }

    @objc private func jumpToLatest() { update(follow: true) }

    // MARK: - Empty state

    private func updateEmptyState() {
        let empty = shownIDs.isEmpty
        let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let title: String
        let detail: String
        if searching {
            title = L("No Results", "无结果")
            detail = L("No activity matches “\(query)”.", "没有与“\(query)”匹配的日志。")
        } else if filter == .issues {
            title = L("No Issues", "没有问题")
            detail = L("No warnings or errors in the latest activity.", "最新的日志中没有警告或错误。")
        } else {
            title = L("No activity yet", "还没有日志")
            detail = L("Connection events and diagnostics appear here.", "连接事件和诊断信息会显示在这里。")
        }
        if #available(iOS 17.0, *) {
            if empty {
                var configuration = searching ? UIContentUnavailableConfiguration.search() : UIContentUnavailableConfiguration.empty()
                if !searching { configuration.image = UIImage(systemName: filter == .issues ? "checkmark.circle" : "waveform.path") }
                configuration.text = title
                configuration.secondaryText = detail
                contentUnavailableConfiguration = configuration
            } else {
                contentUnavailableConfiguration = nil
            }
        } else {
            // iOS 16: a centred label as the list's background view (sized by the list itself, no constraints).
            emptyLabel.text = title + "\n" + detail
            collectionView.backgroundView = empty ? emptyLabel : nil
        }
    }

    // MARK: - Filter, actions, search

    private func updateFilterItem() {
        filterItem.image = UIImage(systemName: filter == .issues ? "line.3.horizontal.decrease.circle.fill"
                                                                 : "line.3.horizontal.decrease.circle")
        filterItem.accessibilityValue = filter == .issues ? L("Issues only", "仅问题") : L("All activity", "全部日志")
        filterItem.menu = UIMenu(title: L("Show", "显示"), options: .singleSelection, children: [
            UIAction(title: L("All Activity", "全部日志"), image: UIImage(systemName: "list.bullet"),
                     state: filter == .all ? .on : .off) { [weak self] _ in self?.setFilter(.all) },
            UIAction(title: L("Issues Only", "仅问题"), image: UIImage(systemName: "exclamationmark.triangle"),
                     state: filter == .issues ? .on : .off) { [weak self] _ in self?.setFilter(.issues) },
        ])
    }

    private func setFilter(_ newFilter: ActivityFilter) {
        guard newFilter != filter else { return }
        filter = newFilter
        updateFilterItem()
        needsApply = true
        update(follow: true)
    }

    func updateSearchResults(for searchController: UISearchController) {
        let text = searchController.searchBar.text ?? ""
        guard text != query else { return }
        query = text
        needsApply = true
        update(follow: true)
    }

    private func actionsMenuElements() -> [UIMenuElement] {
        let empty = timeline.entries.isEmpty
        let copy = UIAction(title: L("Copy All", "全部拷贝"), image: UIImage(systemName: "doc.on.doc"),
                            attributes: empty ? .disabled : []) { [weak self] _ in self?.copyAll() }
        let share = UIAction(title: L("Share…", "共享…"), image: UIImage(systemName: "square.and.arrow.up"),
                             attributes: empty ? .disabled : []) { [weak self] _ in self?.share() }
        let clear = UIAction(title: L("Clear", "清除"), image: UIImage(systemName: "trash"),
                             attributes: empty ? [.destructive, .disabled] : .destructive) { [weak self] _ in self?.clear() }
        return [UIMenu(options: .displayInline, children: [copy, share]), clear]
    }

    /// Every kept line as logged (not only the filtered ones).
    private func copyAll() {
        UIPasteboard.general.string = timeline.text
    }

    private func share() {
        let text = timeline.text
        let presenter: UIViewController = (presentedViewController as? UISearchController) ?? self   // while searching, the search controller is the presented one
        guard !text.isEmpty, presenter.presentedViewController == nil else { return }
        let controller = UIActivityViewController(activityItems: [text], applicationActivities: nil)
        controller.popoverPresentationController?.sourceItem = actionsItem   // required on iPad
        presenter.present(controller, animated: true)
    }

    /// Empties this list; only lines logged from now on appear.
    private func clear() {
        let revision = source.revision
        let latest = source.lines(after: Int.max).sequence
        timeline.clear(through: latest)
        takenRevision = revision
        needsApply = true
        update(follow: true)
    }

    // MARK: - UICollectionViewDelegate

    func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool { false }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        let lines = indexPaths.compactMap { indexPath -> String? in
            guard let id = dataSource.itemIdentifier(for: indexPath) else { return nil }
            return shownEntries[id]?.line
        }
        guard !lines.isEmpty else { return nil }
        return UIContextMenuConfiguration(actionProvider: { _ in
            UIMenu(children: [UIAction(title: L("Copy", "拷贝"), image: UIImage(systemName: "doc.on.doc")) { _ in
                UIPasteboard.general.string = lines.joined(separator: "\n")
            }])
        })
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) { updateJumpButton() }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { tick() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { tick() }
}

// MARK: - Row

/// One timeline row: time (monospaced digits) and source tag on the leading side, the message wrapping beside them;
/// warnings and errors start with a tinted symbol. At accessibility text sizes the message goes below the time and tag.
/// One stack view pinned to the content view's margins (like `HostingListCell`); no content configuration.
final class ActivityLogCell: UICollectionViewListCell {
    private let timeLabel = UILabel()
    private let tagLabel = ActivityTagLabel()
    private let messageLabel = UILabel()
    private let meta = UIStackView()
    private let row = UIStackView()
    private var entry: ActivityEntry?

    override init(frame: CGRect) {
        super.init(frame: frame)
        timeLabel.font = BridgeFonts.monospacedDigits(.footnote)
        timeLabel.adjustsFontForContentSizeCategory = true
        timeLabel.textColor = .secondaryLabel
        // Time and tag keep their width before the message (which wraps); never `.required`, so a momentarily narrow
        // cell during self-sizing cannot produce unsatisfiable constraints.
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        tagLabel.setContentHuggingPriority(.required, for: .horizontal)
        tagLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        messageLabel.setContentCompressionResistancePriority(.defaultHigh - 1, for: .horizontal)
        messageLabel.font = .preferredFont(forTextStyle: .subheadline)
        messageLabel.adjustsFontForContentSizeCategory = true
        messageLabel.textColor = .label
        messageLabel.numberOfLines = 0
        messageLabel.lineBreakMode = .byCharWrapping   // long tokens (addresses, hex) wrap instead of overflowing

        meta.addArrangedSubview(timeLabel)
        meta.addArrangedSubview(tagLabel)
        meta.spacing = 8
        meta.alignment = .firstBaseline
        row.addArrangedSubview(meta)
        row.addArrangedSubview(messageLabel)
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        let guide = contentView.layoutMarginsGuide
        let bottom = row.bottomAnchor.constraint(equalTo: guide.bottomAnchor)
        bottom.priority = .required - 1   // the cell's own height during self-sizing
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            row.topAnchor.constraint(equalTo: guide.topAnchor),
            bottom,
        ])
        isAccessibilityElement = true
        updateLayoutForTextSize()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            updateLayoutForTextSize()
            if let entry { configure(entry) }   // the message is attributed text: its font is set here, not adjusted
        }
    }

    private func updateLayoutForTextSize() {
        let large = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        row.axis = large ? .vertical : .horizontal
        row.alignment = large ? .leading : .firstBaseline
        row.spacing = large ? 4 : 10
    }

    func configure(_ entry: ActivityEntry) {
        self.entry = entry
        timeLabel.text = entry.time
        timeLabel.isHidden = entry.time == nil
        tagLabel.setTag(entry.tag)
        let text = NSMutableAttributedString()
        let font = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traitCollection)
        if let symbol = Self.symbol(for: entry.severity),
           let image = UIImage(systemName: symbol.name, withConfiguration: UIImage.SymbolConfiguration(font: font))?
            .withTintColor(symbol.color, renderingMode: .alwaysOriginal) {
            text.append(NSAttributedString(attachment: NSTextAttachment(image: image)))
            text.append(NSAttributedString(string: " "))
        }
        text.append(NSAttributedString(string: entry.message))
        text.addAttributes([.font: font, .foregroundColor: UIColor.label], range: NSRange(location: 0, length: text.length))
        messageLabel.attributedText = text
        let severity: String
        switch entry.severity {
        case .error: severity = L("Error. ", "错误。")
        case .warning: severity = L("Warning. ", "警告。")
        case .normal: severity = ""
        }
        accessibilityLabel = severity + [entry.time, entry.tag].compactMap { $0 }.joined(separator: ", ")
        accessibilityValue = entry.message
    }

    private static func symbol(for severity: ActivitySeverity) -> (name: String, color: UIColor)? {
        switch severity {
        case .error: return ("xmark.octagon.fill", .systemRed)
        case .warning: return ("exclamationmark.triangle.fill", .systemOrange)
        case .normal: return nil
        }
    }
}

/// The small coloured capsule naming a line's source. Its width is at least that of the longest module name, so the
/// messages of consecutive rows line up. Sized by its intrinsic content size (no constraints).
final class ActivityTagLabel: UILabel {
    private static let insets = UIEdgeInsets(top: 1, left: 6, bottom: 1, right: 6)
    /// The widest tag the log writes ("SESSION"); shorter tags are centred in the same width.
    private static let widestTag = "SESSION"

    override init(frame: CGRect) {
        super.init(frame: frame)
        font = UIFontMetrics(forTextStyle: .caption2).scaledFont(for: .systemFont(ofSize: 11, weight: .semibold))
        adjustsFontForContentSizeCategory = true
        textAlignment = .center
        layer.masksToBounds = true
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setTag(_ tag: String?) {
        text = tag
        isHidden = tag == nil
        let color = Self.color(for: tag)
        textColor = color
        backgroundColor = color.withAlphaComponent(0.16)
    }

    /// System colours (they adapt to light and dark mode).
    static func color(for tag: String?) -> UIColor {
        switch tag {
        case "APP": return .systemBlue
        case "BRIDGE": return .systemPurple
        case "IAP2": return .systemIndigo
        case "SESSION": return .systemTeal
        case "RTSP": return .systemGreen
        case "MEDIA": return .systemPink
        default: return .systemGray
        }
    }

    override var intrinsicContentSize: CGSize {
        let measured = super.intrinsicContentSize
        let measuringFont: UIFont = font ?? .systemFont(ofSize: 11, weight: .semibold)
        let widest = (Self.widestTag as NSString).size(withAttributes: [.font: measuringFont]).width.rounded(.up)
        return CGSize(width: max(measured.width, widest) + Self.insets.left + Self.insets.right,
                      height: measured.height + Self.insets.top + Self.insets.bottom)
    }

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: Self.insets))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
    }
}
