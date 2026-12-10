// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import DeviceModel

final class BandwidthHistoryTests: XCTestCase {
    private let mbit = 1_000_000.0

    private func history(_ rates: [Double?], start: Double = 0) -> BandwidthHistory {
        var history = BandwidthHistory()
        for (i, rate) in rates.enumerated() { history.append(time: start + Double(i), bitsPerSecond: rate) }
        return history
    }

    // MARK: Trimming

    func testEmpty() {
        let h = BandwidthHistory()
        XCTAssertTrue(h.samples.isEmpty)
        XCTAssertEqual(h.scaleMaximum, mbit)
        XCTAssertNil(h.maximum)
        XCTAssertNil(h.minimum)
        XCTAssertNil(h.latest)
    }

    func testKeepsTheLastSixtySecondsAtOneSamplePerSecond() {
        var h = BandwidthHistory()
        for second in 0..<90 { h.append(time: Double(second), bitsPerSecond: Double(second) * 1000) }
        XCTAssertEqual(h.samples.count, 60)
        XCTAssertEqual(h.samples.first?.time, 30)   // 89 − 30 = 59 < 60; 89 − 29 = 60 is dropped
        XCTAssertEqual(h.samples.last?.time, 89)
        XCTAssertEqual(h.latest, 89_000)
    }

    func testTrimsByTimeNotCount() {
        var h = BandwidthHistory()
        h.append(time: 0, bitsPerSecond: mbit)
        h.append(time: 1, bitsPerSecond: mbit)
        h.append(time: 59.9, bitsPerSecond: mbit)
        XCTAssertEqual(h.samples.map(\.time), [0, 1, 59.9])
        h.append(time: 60.5, bitsPerSecond: mbit)   // a gap: the samples at 0 (60.5 s old) and nothing else go
        XCTAssertEqual(h.samples.map(\.time), [1, 59.9, 60.5])
        h.append(time: 200, bitsPerSecond: 2 * mbit)   // a long gap leaves only the newest
        XCTAssertEqual(h.samples.map(\.time), [200])
    }

    func testCapacityHoldsAtFasterAppends() {
        var h = BandwidthHistory()
        for i in 0..<100 { h.append(time: Double(i) * 0.1, bitsPerSecond: mbit) }
        XCTAssertEqual(h.samples.count, BandwidthHistory.capacity)
        XCTAssertEqual(h.samples.last!.time, 9.9, accuracy: 1e-9)
    }

    func testClockGoingBackStartsAgain() {
        var h = history([20 * mbit, 20 * mbit], start: 100)
        XCTAssertEqual(h.scaleMaximum, 20 * mbit)
        h.append(time: 5, bitsPerSecond: 3 * mbit)
        XCTAssertEqual(h.samples, [.init(time: 5, bitsPerSecond: 3 * mbit)])
        XCTAssertEqual(h.scaleMaximum, 5 * mbit)   // from scratch, not by hysteresis from 20
    }

    // MARK: nil samples

    func testNilSamplesAreKeptAsBreaksAndIgnoredForTheSummary() {
        let h = history([nil, 4 * mbit, nil, 2 * mbit, 6 * mbit, nil])
        XCTAssertEqual(h.samples.map(\.bitsPerSecond), [nil, 4 * mbit, nil, 2 * mbit, 6 * mbit, nil])
        XCTAssertEqual(h.minimum, 2 * mbit)
        XCTAssertEqual(h.maximum, 6 * mbit)
        XCTAssertNil(h.latest)   // the newest second had no rate
        XCTAssertEqual(h.scaleMaximum, 10 * mbit)
    }

    func testInvalidRatesCountAsNil() {
        let h = history([.nan, .infinity, -1, 0])
        XCTAssertEqual(h.samples.map(\.bitsPerSecond), [nil, nil, nil, 0])
        XCTAssertEqual(h.maximum, 0)
    }

    func testAllNilOrZeroIsTheOneMegabitScale() {
        XCTAssertEqual(history([nil, nil, nil]).scaleMaximum, mbit)
        XCTAssertEqual(history([0, 0, nil]).scaleMaximum, mbit)
    }

    // MARK: Steps

    func testRoundsUpToTheNextStep() {
        let cases: [(Double, Double)] = [
            (0, 1), (0.3, 1), (1, 1), (1.01, 2), (2, 2), (2.5, 5), (7, 10), (10, 10), (10.1, 15), (17, 20),
            (25, 30), (31, 40), (45, 50), (55, 60), (61, 80), (99, 100), (100, 100), (100.5, 120), (120, 120),
            (121, 140), (230, 240),
        ]
        for (value, expected) in cases {
            XCTAssertEqual(BandwidthHistory.roundedUp(value * mbit), expected * mbit, "\(value) Mbit/s")
        }
        XCTAssertEqual(BandwidthHistory.roundedUp(-5), mbit)
    }

    func testStepBelow() {
        XCTAssertNil(BandwidthHistory.stepBelow(mbit))
        XCTAssertEqual(BandwidthHistory.stepBelow(2 * mbit), mbit)
        XCTAssertEqual(BandwidthHistory.stepBelow(15 * mbit), 10 * mbit)
        XCTAssertEqual(BandwidthHistory.stepBelow(100 * mbit), 80 * mbit)
        XCTAssertEqual(BandwidthHistory.stepBelow(120 * mbit), 100 * mbit)
        XCTAssertEqual(BandwidthHistory.stepBelow(160 * mbit), 140 * mbit)
    }

    func testFirstScaleIsTheRoundedPeak() {
        XCTAssertEqual(history([nil, 8.4 * mbit]).scaleMaximum, 10 * mbit)
        XCTAssertEqual(history([12 * mbit]).scaleMaximum, 15 * mbit)
        XCTAssertEqual(history([150 * mbit]).scaleMaximum, 160 * mbit)
    }

    // MARK: Hysteresis

    func testRisesOnlyAboveTheCurrentStep() {
        var h = history([9 * mbit])
        XCTAssertEqual(h.scaleMaximum, 10 * mbit)
        h.append(time: 1, bitsPerSecond: 10 * mbit)   // equal to the step: stays
        XCTAssertEqual(h.scaleMaximum, 10 * mbit)
        h.append(time: 2, bitsPerSecond: 10.2 * mbit)   // above: up at once, to the step that holds it
        XCTAssertEqual(h.scaleMaximum, 15 * mbit)
        h.append(time: 3, bitsPerSecond: 33 * mbit)   // several steps at once
        XCTAssertEqual(h.scaleMaximum, 40 * mbit)
    }

    func testFallsOnlyBelowEightyPercentOfTheStepBelow() {
        // Scale 15 (step below: 10, threshold 8). The 15 Mbit/s peak leaves the window after 60 s.
        var h = history([15 * mbit])
        XCTAssertEqual(h.scaleMaximum, 15 * mbit)
        h.append(time: 60, bitsPerSecond: 9.5 * mbit)   // peak 9.5 would round to 10, but 9.5 ≥ 8: stays at 15
        XCTAssertEqual(h.samples.count, 1)
        XCTAssertEqual(h.scaleMaximum, 15 * mbit)
        h.append(time: 120, bitsPerSecond: 8 * mbit)   // exactly 80 %: still stays
        XCTAssertEqual(h.scaleMaximum, 15 * mbit)
        h.append(time: 180, bitsPerSecond: 7.9 * mbit)   // below 8: down, to the step that holds the peak
        XCTAssertEqual(h.scaleMaximum, 10 * mbit)
    }

    func testFallsSeveralStepsAtOnce() {
        var h = history([50 * mbit])
        XCTAssertEqual(h.scaleMaximum, 50 * mbit)
        h.append(time: 60, bitsPerSecond: 1.5 * mbit)
        XCTAssertEqual(h.scaleMaximum, 2 * mbit)
        h.append(time: 120, bitsPerSecond: nil)   // nothing left in the window: the 1 Mbit/s step (0 < 0.8)
        XCTAssertEqual(h.scaleMaximum, mbit)
    }

    func testNoFlappingAtAStepBoundary() {
        // A rate going back and forth across 10 Mbit/s: up to 15 once, then it stays (9.x never falls below 8).
        var h = BandwidthHistory()
        var scales: [Double] = []
        for second in 0..<200 {
            h.append(time: Double(second), bitsPerSecond: (second % 2 == 0 ? 9.8 : 10.3) * mbit)
            scales.append(h.scaleMaximum)
        }
        XCTAssertEqual(scales[0], 10 * mbit)
        XCTAssertEqual(Set(scales.dropFirst()), [15 * mbit])
    }

    func testAboveOneHundredStepsByTwenty() {
        var h = history([130 * mbit])
        XCTAssertEqual(h.scaleMaximum, 140 * mbit)
        h.append(time: 60, bitsPerSecond: 100 * mbit)   // 100 ≥ 0.8 × 120: stays at 140
        XCTAssertEqual(h.scaleMaximum, 140 * mbit)
        h.append(time: 120, bitsPerSecond: 95 * mbit)   // 95 < 96: down to 100
        XCTAssertEqual(h.scaleMaximum, 100 * mbit)
    }

    func testNextScaleDirectly() {
        XCTAssertEqual(BandwidthHistory.nextScale(current: mbit, peak: nil), mbit)
        XCTAssertEqual(BandwidthHistory.nextScale(current: 2 * mbit, peak: 0.79 * mbit), mbit)
        XCTAssertEqual(BandwidthHistory.nextScale(current: 2 * mbit, peak: 0.8 * mbit), 2 * mbit)
        XCTAssertEqual(BandwidthHistory.nextScale(current: 20 * mbit, peak: 12 * mbit), 20 * mbit)   // 12 = 0.8 × 15
        XCTAssertEqual(BandwidthHistory.nextScale(current: 20 * mbit, peak: 11.9 * mbit), 15 * mbit)
        XCTAssertEqual(BandwidthHistory.nextScale(current: 20 * mbit, peak: 10 * mbit), 10 * mbit)
        XCTAssertEqual(BandwidthHistory.nextScale(current: 20 * mbit, peak: 25 * mbit), 30 * mbit)
    }

    func testSamplesWithIdenticalTimesAreAppendedNotTreatedAsGoingBack() {
        var h = BandwidthHistory()
        h.append(time: 5, bitsPerSecond: 2 * mbit)
        h.append(time: 5, bitsPerSecond: 3 * mbit)
        XCTAssertEqual(h.samples.count, 2)
        XCTAssertEqual(h.latest, 3 * mbit)
    }

    // MARK: Clearing

    func testClearEmptiesAndResetsTheScale() {
        var h = history([30 * mbit, nil, 25 * mbit])
        XCTAssertEqual(h.scaleMaximum, 30 * mbit)
        h.clear()
        XCTAssertEqual(h, BandwidthHistory())
        h.append(time: 0, bitsPerSecond: 3 * mbit)   // no hysteresis carried over from before the clear
        XCTAssertEqual(h.scaleMaximum, 5 * mbit)
    }
}
