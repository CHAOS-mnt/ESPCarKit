// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition (not from upstream TDS Car Kit).
//
// The bandwidth trend under the Bandwidth row of the full-screen statistics panel: the last 60 s of the video bit rate
// (`BandwidthHistory`, sampled once a second by ReceiverViewController for the whole session), drawn with three
// `CAShapeLayer`s (fill, line, lone dots) over a 1 pt baseline. No grid, no axis line, no ticks; only the scale
// maximum as a small label in the top-left corner.
// - Horizontal: the newest sample at the right edge ("now"), 60 s before at the left edge, by time (not by sample
//   index); a shorter history covers only the right-hand part.
// - Vertical: 0 on the baseline, `scaleMaximum` at the top of the plot. The plot starts below the label (the label
//   never covers the line): 44 pt in all at the default text size; at larger text sizes the view grows by what the
//   label grows, so the plot keeps its height.
// - nil samples break the line and the fill; a sample with no neighbour is a 4 pt dot.
// - Its width follows the panel (no intrinsic width, low hugging and compression resistance): it never widens it.
// - No animation (paths are replaced with implicit actions off), so Reduce Motion has nothing to reduce.
// - VoiceOver: one element ("Bandwidth trend"), its value the minimum, maximum and newest rate.
import UIKit
import DeviceModel
import AppLocalization

final class SparklineView: UIView {
    /// Light #257de0, dark #338ced (the panel is always dark: FullscreenSessionViewController overrides the style).
    private static let lineColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x33 / 255, green: 0x8c / 255, blue: 0xed / 255, alpha: 1)
            : UIColor(red: 0x25 / 255, green: 0x7d / 255, blue: 0xe0 / 255, alpha: 1)
    }
    private static let fillOpacity: CGFloat = 0.15
    private static let lineWidth: CGFloat = 2
    private static let dotDiameter: CGFloat = 4
    private static let baselineHeight: CGFloat = 1
    /// Between the label's line and the top of the plot.
    private static let labelGap: CGFloat = 2
    /// The plot's height under the label: with `.caption2` at the default size (a 14 pt line) the view is 44 pt.
    private static let plotHeight: CGFloat = 28
    private static let minimumHeight: CGFloat = 44

    private let fillLayer = CAShapeLayer()
    private let lineLayer = CAShapeLayer()
    private let dotLayer = CAShapeLayer()
    private let baseline = UIView()
    private let scaleLabel = CardStyle.label(.caption2, color: .secondaryLabel, lines: 1)
    private var history = BandwidthHistory()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = true   // one element; the label inside is not read on its own
        accessibilityLabel = L("Bandwidth trend", "带宽走势")
        accessibilityTraits = .updatesFrequently
        // The panel's width comes from its text rows; this view only takes what it is given.
        setContentHuggingPriority(.fittingSizeLevel, for: .horizontal)
        setContentCompressionResistancePriority(.fittingSizeLevel, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        // A window too short for the panel squeezes this view before any text row.
        setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        for shape in [fillLayer, lineLayer, dotLayer] { layer.addSublayer(shape) }
        fillLayer.strokeColor = nil
        lineLayer.fillColor = nil
        lineLayer.lineWidth = Self.lineWidth
        lineLayer.lineJoin = .round
        lineLayer.lineCap = .round
        dotLayer.strokeColor = nil

        baseline.backgroundColor = .separator
        baseline.translatesAutoresizingMaskIntoConstraints = false
        scaleLabel.translatesAutoresizingMaskIntoConstraints = false
        // Truncates rather than widening the view (and with it the panel).
        scaleLabel.setContentCompressionResistancePriority(.fittingSizeLevel, for: .horizontal)
        addSubview(baseline)
        addSubview(scaleLabel)
        NSLayoutConstraint.activate([
            baseline.leadingAnchor.constraint(equalTo: leadingAnchor),
            baseline.trailingAnchor.constraint(equalTo: trailingAnchor),
            baseline.bottomAnchor.constraint(equalTo: bottomAnchor),
            baseline.heightAnchor.constraint(equalToConstant: Self.baselineHeight),
            scaleLabel.topAnchor.constraint(equalTo: topAnchor),
            scaleLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            scaleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
        ])
        update(history)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The label's line height (whole points): the plot starts below it.
    private var labelLineHeight: CGFloat { ceil(scaleLabel.font.lineHeight) }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric,
               height: max(Self.minimumHeight, labelLineHeight + Self.labelGap + Self.plotHeight))
    }

    /// Called by the panel at each refresh (once a second): replaces the drawing, no animation.
    func update(_ history: BandwidthHistory) {
        self.history = history
        let scale = history.samples.isEmpty ? "—" : StatisticsFormat.wholeMegabits(history.scaleMaximum)
        if scaleLabel.text != scale { scaleLabel.text = scale }
        if let first = history.samples.first, let last = history.samples.last {
            let format: (Double?) -> String = { $0.map(StatisticsFormat.bitRate) ?? "—" }
            let low = format(history.minimum), high = format(history.maximum), now = format(history.latest)
            let n = Int(min(max(last.time - first.time, 0), BandwidthHistory.window).rounded(.down))
            accessibilityValue = L("last \(n) seconds: minimum \(low), maximum \(high), now \(now)",
                                   "最近 \(n) 秒：最低 \(low)，最高 \(high)，当前 \(now)")
        } else {
            accessibilityValue = "—"
        }
        redraw()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Squeezed vertically (no room for the label row, the gap and the line): no label, no baseline; the line is not
        // drawn either (`redraw`). Not `clipsToBounds`: it would cut the 1 pt a lone dot at the right end sticks out.
        let squeezed = bounds.height < labelLineHeight + Self.labelGap + Self.lineWidth
        scaleLabel.isHidden = squeezed
        baseline.isHidden = squeezed
        redraw()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            invalidateIntrinsicContentSize()
            setNeedsLayout()
        }
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) { applyColors() }
    }

    private func applyColors() {
        let color = Self.lineColor.resolvedColor(with: traitCollection)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lineLayer.strokeColor = color.cgColor
        dotLayer.fillColor = color.cgColor
        fillLayer.fillColor = color.withAlphaComponent(Self.fillOpacity).cgColor
        CATransaction.commit()
    }

    private func redraw() {
        applyColors()
        let inset = Self.lineWidth / 2   // round caps and joins stay inside the row's edges
        let left = bounds.minX + inset, right = bounds.maxX - inset
        let bottom = bounds.maxY - Self.baselineHeight           // the fill ends on the baseline's top
        let zero = bottom - Self.lineWidth / 2                    // a 0 rate: the line just above the baseline
        let top = labelLineHeight + Self.labelGap + Self.lineWidth / 2   // `scaleMaximum`: below the label
        let line = UIBezierPath(), fill = UIBezierPath(), dots = UIBezierPath()
        if right > left, zero > top, let newest = history.samples.last?.time {
            let scale = max(history.scaleMaximum, 1)
            func point(_ sample: BandwidthHistory.Sample, _ rate: Double) -> CGPoint {
                let age = CGFloat(min(max(newest - sample.time, 0), BandwidthHistory.window) / BandwidthHistory.window)
                let level = CGFloat(min(max(rate / scale, 0), 1))
                return CGPoint(x: right - age * (right - left), y: zero - level * (zero - top))
            }
            var run: [CGPoint] = []
            func endRun() {
                defer { run.removeAll() }
                guard let first = run.first, let last = run.last else { return }
                if run.count == 1 {
                    let r = Self.dotDiameter / 2
                    dots.append(UIBezierPath(ovalIn: CGRect(x: first.x - r, y: first.y - r, width: 2 * r, height: 2 * r)))
                    return
                }
                line.move(to: first)
                fill.move(to: CGPoint(x: first.x, y: bottom))
                for p in run.dropFirst() { line.addLine(to: p) }
                for p in run { fill.addLine(to: p) }
                fill.addLine(to: CGPoint(x: last.x, y: bottom))
                fill.close()
            }
            for sample in history.samples {
                if let rate = sample.bitsPerSecond { run.append(point(sample, rate)) } else { endRun() }
            }
            endRun()
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for shape in [fillLayer, lineLayer, dotLayer] { shape.frame = bounds }
        fillLayer.path = fill.cgPath
        lineLayer.path = line.cgPath
        dotLayer.path = dots.cgPath
        CATransaction.commit()
    }
}
