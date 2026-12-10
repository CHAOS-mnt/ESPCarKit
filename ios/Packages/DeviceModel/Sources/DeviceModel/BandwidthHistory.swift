// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition.
//
// The full-screen statistics panel's bandwidth trend (the sparkline under the Bandwidth row): the last 60 s of the
// video bit rate, one sample a second (ReceiverViewController's session sampler), and the vertical scale to draw it
// against. Pure data, no UIKit, so it is tested on Linux.
import Foundation

/// The last `window` seconds of bit-rate samples, and a rounded scale maximum with hysteresis.
public struct BandwidthHistory: Equatable, Sendable {
    public struct Sample: Equatable, Sendable {
        /// Monotonic seconds (the app uses `ProcessInfo.systemUptime`).
        public var time: Double
        /// nil: no rate for that second (the meter had fewer than two samples); drawn as a break, never as 0.
        public var bitsPerSecond: Double?

        public init(time: Double, bitsPerSecond: Double?) {
            self.time = time
            self.bitsPerSecond = bitsPerSecond
        }
    }

    /// Samples older than this, measured from the newest one, are dropped.
    public static let window: Double = 60
    /// At most this many samples are kept (one a second for `window` seconds), whatever their times.
    public static let capacity = 60
    /// The scale steps in Mbit/s; above the last one the scale goes up in `stepAbove` steps.
    public static let tiers: [Double] = [1, 2, 5, 10, 15, 20, 30, 40, 50, 60, 80, 100].map { $0 * 1_000_000 }
    public static let stepAbove: Double = 20_000_000
    /// A lower scale is taken only once the peak falls below this fraction of the next lower step.
    public static let downshiftFraction = 0.8

    /// Oldest first; times never decrease.
    public private(set) var samples: [Sample] = []
    /// The vertical axis maximum (bit/s): always one of the steps; 1 Mbit/s while there is no positive sample.
    public private(set) var scaleMaximum: Double = BandwidthHistory.tiers[0]

    public init() {}

    /// Adds the newest sample and drops those more than `window` seconds older (and any beyond `capacity`). A time
    /// earlier than the newest sample's (a clock that went back) starts the history again. Non-finite or negative
    /// rates count as nil. Then the scale follows the peak of what is left (`nextScale`).
    public mutating func append(time: Double, bitsPerSecond: Double?) {
        if let last = samples.last, time < last.time { clear() }
        let value = bitsPerSecond.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        samples.append(Sample(time: time, bitsPerSecond: value))
        samples.removeAll { time - $0.time >= Self.window }
        if samples.count > Self.capacity { samples.removeFirst(samples.count - Self.capacity) }
        scaleMaximum = Self.nextScale(current: scaleMaximum, peak: maximum)
    }

    /// Back to empty (a new session).
    public mutating func clear() {
        samples.removeAll()
        scaleMaximum = Self.tiers[0]
    }

    /// The largest / smallest rate in the window (nil samples ignored); nil when there is none.
    public var maximum: Double? { samples.compactMap(\.bitsPerSecond).max() }
    public var minimum: Double? { samples.compactMap(\.bitsPerSecond).min() }
    /// The newest sample's rate (nil when it had none, or there is no sample).
    public var latest: Double? { samples.last?.bitsPerSecond }

    /// The smallest step at or above `value` (1 Mbit/s for 0, nil or less).
    public static func roundedUp(_ value: Double) -> Double {
        guard value > tiers[0] else { return tiers[0] }
        if let tier = tiers.first(where: { $0 >= value }) { return tier }
        return (value / stepAbove).rounded(.up) * stepAbove
    }

    /// The step below `scale` (nil for the lowest).
    public static func stepBelow(_ scale: Double) -> Double? {
        if scale > tiers[tiers.count - 1] { return max(tiers[tiers.count - 1], scale - stepAbove) }
        return tiers.last(where: { $0 < scale })
    }

    /// Hysteresis: a peak above `current` raises the scale at once (to the step that holds it); a lower scale is taken
    /// only once the peak is below `downshiftFraction` of the step under `current` (then straight to the step that holds
    /// it); otherwise the scale stays.
    public static func nextScale(current: Double, peak: Double?) -> Double {
        let peak = peak ?? 0
        if peak > current { return roundedUp(peak) }
        if let below = stepBelow(current), peak < below * downshiftFraction { return roundedUp(peak) }
        return current
    }
}
