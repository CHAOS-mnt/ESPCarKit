// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// Screens pushed from the ESP32 screen:
// - `BridgeDiagnosticsViewController` (its Diagnostics row): the technical facts as grouped key–value rows, and the log.
// - `BridgeLogViewController` (Diagnostics › View Log): the live DiagnosticLog (latest lines) full height, with Export
//   and Clear.
// Both refresh with a 4 Hz timer while visible and touch only what changed.
import UIKit
import DeviceModel
import AppLocalization

final class BridgeLogViewController: UIViewController, UITextViewDelegate {
    /// Called from viewWillAppear (the bridge screen makes sure it keeps observing pairing requests).
    var onAppear: (() -> Void)?

    private let textView = UITextView()
    private let emptyLabel = UILabel()
    /// Shown while new lines are held back (text selected or scrolled up); jumps to the end and resumes following.
    private let newLinesButton = UIButton(type: .system)
    private var refreshTimer: Timer?
    private var shownRevision = -1
    private var shownText: String?
    private lazy var exportItem = UIBarButtonItem(barButtonSystemItem: .action, target: self, action: #selector(exportLogs))
    /// Only this many of the most recent log lines are shown (Export writes the full log and the session-start captures).
    static let maxShownLines = 300

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L("Log", "日志")
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemBackground

        exportItem.accessibilityLabel = L("Export Logs", "导出日志")
        let clearItem = UIBarButtonItem(title: L("Clear", "清除"), style: .plain, target: self, action: #selector(clearLogs))
        clearItem.accessibilityLabel = L("Clear Logs", "清除日志")
        navigationItem.rightBarButtonItems = [exportItem, clearItem]

        textView.isEditable = false
        textView.isSelectable = true
        textView.dataDetectorTypes = []
        textView.font = BridgeFonts.monospaced(.caption1)
        textView.adjustsFontForContentSizeCategory = true
        textView.textColor = .label
        textView.backgroundColor = .systemBackground
        textView.alwaysBounceVertical = true
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 8, bottom: 12, right: 8)
        textView.delegate = self
        textView.accessibilityLabel = L("Diagnostic log", "诊断日志")
        textView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(textView)

        emptyLabel.text = L("No log entries", "没有日志条目")
        emptyLabel.font = .preferredFont(forTextStyle: .body)
        emptyLabel.adjustsFontForContentSizeCategory = true
        emptyLabel.textColor = .secondaryLabel
        emptyLabel.isHidden = true
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(emptyLabel)

        var buttonConfiguration = UIButton.Configuration.filled()
        buttonConfiguration.cornerStyle = .capsule
        buttonConfiguration.buttonSize = .small
        buttonConfiguration.title = L("New lines ↓", "新内容 ↓")
        newLinesButton.configuration = buttonConfiguration
        newLinesButton.accessibilityLabel = L("New log lines", "新的日志行")
        newLinesButton.accessibilityHint = L("Jumps to the end of the log and follows new lines again.", "跳到日志末尾并继续显示新内容。")
        newLinesButton.isHidden = true
        newLinesButton.addTarget(self, action: #selector(jumpToEnd), for: .touchUpInside)
        newLinesButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(newLinesButton)

        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: view.topAnchor),
            textView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            textView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            newLinesButton.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            newLinesButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
        ])
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        onAppear?()
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(timeInterval: 0.25, target: self, selector: #selector(refresh),
                                            userInfo: nil, repeats: true)
        refresh()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    @objc private func refresh() { update(force: false) }

    /// While the user drags or the view decelerates the text is left alone (retried on the next tick), so the
    /// view never jumps under the finger. New lines are also held back while text is selected or the view is
    /// scrolled away from the bottom (the "New lines ↓" button then offers to jump to the end); otherwise the view
    /// follows them at the bottom. `force` (Clear, the button) updates and jumps to the end regardless.
    private func update(force: Bool) {
        let revision = DiagnosticLog.shared.revision
        guard force || revision != shownRevision else { return }
        guard !textView.isTracking, !textView.isDragging, !textView.isDecelerating else { return }
        let firstFill = shownText == nil
        if !force, !firstFill, textView.selectedRange.length > 0 || !isScrolledToBottom {
            newLinesButton.isHidden = false   // retried on the next tick; the revision stays unshown
            return
        }
        newLinesButton.isHidden = true
        let snapshot = DiagnosticLog.shared.snapshot()
        shownRevision = snapshot.revision
        let text = snapshot.lines.suffix(Self.maxShownLines).joined(separator: "\n")
        guard text != shownText else { return }   // nothing changed: the text view is not touched
        shownText = text
        textView.text = text
        emptyLabel.isHidden = !text.isEmpty
        textView.layoutIfNeeded()
        if !text.isEmpty {
            textView.scrollRangeToVisible(NSRange(location: text.utf16.count - 1, length: 1))
        }
    }

    @objc private func jumpToEnd() {
        textView.selectedRange = NSRange(location: 0, length: 0)
        update(force: true)
        if let text = shownText, !text.isEmpty {
            textView.scrollRangeToVisible(NSRange(location: text.utf16.count - 1, length: 1))
        }
    }

    private var isScrolledToBottom: Bool {
        let visibleBottom = textView.contentOffset.y + textView.bounds.height - textView.adjustedContentInset.bottom
        return visibleBottom >= textView.contentSize.height - 40
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { refresh() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { refresh() }

    @objc private func clearLogs() {
        DiagnosticLog.shared.clear()
        update(force: true)
    }

    @objc private func exportLogs() {
        let share: UIActivityViewController
        do {
            share = try BridgeLogExport.shareController()
        } catch {
            let alert = UIAlertController(title: L("Export failed", "导出失败"), message: error.localizedDescription, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: L("OK", "好"), style: .default))
            present(alert, animated: true)
            return
        }
        share.popoverPresentationController?.barButtonItem = exportItem
        present(share, animated: true)
    }
}

/// The ESP32 screen's Diagnostics: the technical facts for troubleshooting (`BridgeDetailLogic.diagnostics`), read-only,
/// and the log (View Log, Export Log…). Rows are identified by "section.row" ids, never by index; the snapshot is
/// rebuilt only when rows appear or disappear, otherwise only rows whose value changed are reconfigured.
final class BridgeDiagnosticsViewController: UIViewController, UICollectionViewDelegate {
    var onAppear: (() -> Void)?

    private static let logSection = "log"
    private static let viewLogItem = "log.view"
    private static let exportLogItem = "log.export"

    private let status: () -> WirelessBridgeStatus
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<String, String>!
    /// Shown value rows by item id ("section.row"); section titles by section id.
    private var rows: [String: BridgeDiagnosticsRow] = [:]
    /// Set on every refresh, in the current language.
    private var sectionTitles: [String: String] = [:]
    private var refreshTimer: Timer?

    init(status: @escaping () -> WirelessBridgeStatus) {
        self.status = status
        super.init(nibName: nil, bundle: nil)
        title = L("Diagnostics", "诊断")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemGroupedBackground
        let layout = UICollectionViewCompositionalLayout { _, environment in
            var configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
            configuration.headerMode = .supplementary
            let section = NSCollectionLayoutSection.list(using: configuration, layoutEnvironment: environment)
            section.contentInsetsReference = .readableContent
            return section
        }
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .systemGroupedBackground
        collectionView.delegate = self
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        let cellRegistration = UICollectionView.CellRegistration<UICollectionViewListCell, String> { [weak self] cell, _, id in
            Self.row(for: id, values: self?.rows ?? [:]).apply(to: cell, activityIndicator: nil)
        }
        let headerRegistration = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionHeader) { [weak self] header, _, indexPath in
            guard let self else { return }
            var content = UIListContentConfiguration.groupedHeader()
            content.text = self.dataSource.sectionIdentifier(for: indexPath.section).flatMap { self.sectionTitles[$0] }
            header.contentConfiguration = content
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, id in
            collectionView.dequeueConfiguredReusableCell(using: cellRegistration, for: indexPath, item: id)
        }
        dataSource.supplementaryViewProvider = { collectionView, _, indexPath in
            collectionView.dequeueConfiguredReusableSupplementary(using: headerRegistration, for: indexPath)
        }
    }

    private static func row(for id: String, values: [String: BridgeDiagnosticsRow]) -> BridgeListRow {
        switch id {
        case viewLogItem: return BridgeListRow(style: .navigation, text: L("View Log", "查看日志"))
        case exportLogItem: return BridgeListRow(style: .action, text: L("Export Log…", "导出日志…"))
        default:
            let row = values[id]
            return BridgeListRow(style: .value, text: row?.title ?? "", secondaryText: row?.value, numeric: row?.numeric ?? false)
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        onAppear?()
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(timeInterval: 0.25, target: self, selector: #selector(refresh),
                                            userInfo: nil, repeats: true)
        refresh()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    @objc private func refresh() {
        let sections = BridgeDetailLogic.diagnostics(BridgeStatusPresentation.diagnosticsInput(status()))
        sectionTitles[Self.logSection] = L("Log", "日志")
        var newRows: [String: BridgeDiagnosticsRow] = [:]
        var layout: [(String, [String])] = []
        for section in sections {
            sectionTitles[section.id] = section.title
            let ids = section.rows.map { "\(section.id).\($0.id)" }
            for (id, row) in zip(ids, section.rows) { newRows[id] = row }
            layout.append((section.id, ids))
        }
        layout.append((Self.logSection, [Self.viewLogItem, Self.exportLogItem]))
        let changed = newRows.compactMap { id, row in rows[id] != nil && rows[id] != row ? id : nil }
        rows = newRows
        let current = dataSource.snapshot()
        let structureChanged = current.sectionIdentifiers != layout.map(\.0)
            || layout.contains { section, ids in current.itemIdentifiers(inSection: section) != ids }
        if structureChanged {
            var snapshot = NSDiffableDataSourceSnapshot<String, String>()
            for (section, ids) in layout {
                snapshot.appendSections([section])
                snapshot.appendItems(ids, toSection: section)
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

    // MARK: - UICollectionViewDelegate (only the log rows are selectable)

    func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool {
        dataSource.itemIdentifier(for: indexPath).map { $0 == Self.viewLogItem || $0 == Self.exportLogItem } ?? false
    }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        self.collectionView(collectionView, shouldHighlightItemAt: indexPath)
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        switch dataSource.itemIdentifier(for: indexPath) {
        case Self.viewLogItem?:
            let log = BridgeLogViewController()
            log.onAppear = onAppear
            navigationController?.pushViewController(log, animated: true)
        case Self.exportLogItem?:
            exportLog(from: collectionView.cellForItem(at: indexPath) ?? collectionView)
        default:
            break
        }
    }

    private func exportLog(from sourceView: UIView) {
        let share: UIActivityViewController
        do {
            share = try BridgeLogExport.shareController()
        } catch {
            let alert = UIAlertController(title: L("Export failed", "导出失败"), message: error.localizedDescription, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: L("OK", "好"), style: .default))
            present(alert, animated: true)
            return
        }
        share.popoverPresentationController?.sourceView = sourceView
        share.popoverPresentationController?.sourceRect = sourceView.bounds
        present(share, animated: true)
    }
}
