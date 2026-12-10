// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition: the draggable full-screen menu button (MenuButtonPlacement.swift).
import XCTest
@testable import DeviceModel

final class MenuButtonPlacementTests: XCTestCase {
    /// `FullscreenSessionViewController.edgeInset`: the inset of the fixed button before it could be moved.
    private let edgeInset = 12.0

    /// (width, height, top, left, bottom, right): full-screen landscape / portrait iPads with and without the status
    /// bar and home indicator insets, a resized iPadOS 26 window, a narrow window, a phone-sized one.
    private let containers: [(Double, Double, Double, Double, Double, Double)] = [
        (1180, 820, 0, 0, 0, 0), (1180, 820, 24, 0, 20, 0), (820, 1180, 24, 0, 20, 0), (1366, 1024, 24, 0, 20, 0),
        (1194, 834, 0, 0, 20, 0), (700, 600, 32, 0, 0, 0), (375, 667, 20, 0, 0, 0), (667, 375, 0, 44, 21, 44),
    ]
    /// Button sizes: the minimum (44), the default text size, a large Dynamic Type size; one not square.
    private let buttons: [(Double, Double)] = [(44, 44), (48, 48), (61.5, 61.5), (50, 46)]

    private func placement(_ c: (Double, Double, Double, Double, Double, Double), _ b: (Double, Double),
                           margin: Double = 12, rightToLeft: Bool = false) -> MenuButtonPlacement {
        MenuButtonPlacement(containerWidth: c.0, containerHeight: c.1, insetTop: c.2, insetLeft: c.3, insetBottom: c.4,
                            insetRight: c.5, buttonWidth: b.0, buttonHeight: b.1, margin: margin, rightToLeft: rightToLeft)
    }

    private func assertEqual(_ a: MenuButtonPlacement.Point, _ b: MenuButtonPlacement.Point, _ message: String = "",
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.x, b.x, accuracy: 1e-9, "x " + message, file: file, line: line)
        XCTAssertEqual(a.y, b.y, accuracy: 1e-9, "y " + message, file: file, line: line)
    }

    private func assertEqual(_ a: MenuButtonAnchor, _ b: MenuButtonAnchor, _ message: String = "",
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.x, b.x, accuracy: 1e-9, "x " + message, file: file, line: line)
        XCTAssertEqual(a.y, b.y, accuracy: 1e-9, "y " + message, file: file, line: line)
    }

    /// The fixed corner placement: top = safe top + 12, trailing = safe trailing − 12 (leading in a right-to-left layout).
    func testStandardAnchorIsTheFormerTopTrailingPlacement() {
        XCTAssertEqual(MenuButtonAnchor.standard, MenuButtonAnchor(x: 1, y: 0))
        for c in containers {
            for b in buttons {
                let (width, _, top, left, _, right) = c
                let former = MenuButtonPlacement.Point(x: width - right - edgeInset - b.0 / 2, y: top + edgeInset + b.1 / 2)
                XCTAssertEqual(placement(c, b, margin: edgeInset).center(for: .standard), former, "\(c) \(b)")
                let formerRTL = MenuButtonPlacement.Point(x: left + edgeInset + b.0 / 2, y: top + edgeInset + b.1 / 2)
                XCTAssertEqual(placement(c, b, margin: edgeInset, rightToLeft: true).center(for: .standard), formerRTL,
                               "RTL \(c) \(b)")
            }
        }
    }

    func testRoundTrip() {
        let fractions = [0, 0.1, 0.25, 0.5, 0.75, 0.9, 1]
        for c in containers {
            for b in buttons {
                for rightToLeft in [false, true] {
                    for margin in [8.0, 12] {
                        let p = placement(c, b, margin: margin, rightToLeft: rightToLeft)
                        for x in fractions {
                            for y in fractions {
                                let anchor = MenuButtonAnchor(x: x, y: y)
                                let center = p.center(for: anchor)
                                assertEqual(p.anchor(forCenter: center, keeping: .standard), anchor, "\(c) \(b) \(anchor)")
                                assertEqual(p.clampedCenter(center, keeping: .standard), center, "\(c) \(b) \(anchor)")
                            }
                        }
                    }
                }
            }
        }
    }

    func testClampingAtAllFourEdges() {
        let c = (1180.0, 820.0, 24.0, 10.0, 20.0, 30.0)
        let b = (48.0, 44.0)
        for rightToLeft in [false, true] {
            let p = placement(c, b, margin: 8, rightToLeft: rightToLeft)
            let leftX = 10 + 8 + 24.0, rightX = 1180 - 30 - 8 - 24.0
            let topY = 24 + 8 + 22.0, bottomY = 820 - 20 - 8 - 22.0
            let leftAnchor = rightToLeft ? 1.0 : 0, rightAnchor = rightToLeft ? 0.0 : 1
            let cases: [(MenuButtonPlacement.Point, MenuButtonPlacement.Point, MenuButtonAnchor)] = [
                (.init(x: -500, y: 400), .init(x: leftX, y: 400), MenuButtonAnchor(x: leftAnchor, y: (400 - topY) / (bottomY - topY))),
                (.init(x: 5000, y: 400), .init(x: rightX, y: 400), MenuButtonAnchor(x: rightAnchor, y: (400 - topY) / (bottomY - topY))),
                (.init(x: 600, y: -500), .init(x: 600, y: topY), MenuButtonAnchor(x: rightToLeft ? 1 - (600 - leftX) / (rightX - leftX) : (600 - leftX) / (rightX - leftX), y: 0)),
                (.init(x: 600, y: 5000), .init(x: 600, y: bottomY), MenuButtonAnchor(x: rightToLeft ? 1 - (600 - leftX) / (rightX - leftX) : (600 - leftX) / (rightX - leftX), y: 1)),
                // Just inside the safe area but within the margin: still pushed out to the margin.
                (.init(x: 15, y: 30), .init(x: leftX, y: topY), MenuButtonAnchor(x: leftAnchor, y: 0)),
                (.init(x: 1179, y: 819), .init(x: rightX, y: bottomY), MenuButtonAnchor(x: rightAnchor, y: 1)),
            ]
            for (proposed, clamped, anchor) in cases {
                assertEqual(p.clampedCenter(proposed, keeping: .standard), clamped, "\(proposed) RTL \(rightToLeft)")
                assertEqual(p.anchor(forCenter: proposed, keeping: .standard), anchor, "\(proposed) RTL \(rightToLeft)")
            }
            // The button's edges at the clamped corners: inside the safe area by exactly the margin.
            let topLeft = p.clampedCenter(.init(x: -1e6, y: -1e6), keeping: .standard)
            XCTAssertEqual(topLeft.x - b.0 / 2, 10 + 8)
            XCTAssertEqual(topLeft.y - b.1 / 2, 24 + 8)
            let bottomRight = p.clampedCenter(.init(x: 1e6, y: 1e6), keeping: .standard)
            XCTAssertEqual(bottomRight.x + b.0 / 2, 1180 - 30 - 8)
            XCTAssertEqual(bottomRight.y + b.1 / 2, 820 - 20 - 8)
        }
    }

    /// A drop keeps its relative place when the container changes (rotation, window resize) and stays fully visible.
    func testAnchorFollowsContainerChanges() {
        let b = (48.0, 48.0)
        let landscape = placement((1180, 820, 24, 0, 20, 0), b)
        let portrait = placement((820, 1180, 24, 0, 20, 0), b)
        let small = placement((500, 400, 32, 0, 0, 0), b)
        let bottomLeft = landscape.anchor(forCenter: .init(x: -1, y: 10_000), keeping: .standard)
        assertEqual(bottomLeft, MenuButtonAnchor(x: 0, y: 1))
        assertEqual(portrait.center(for: bottomLeft), .init(x: 12 + 24, y: 1180 - 20 - 12 - 24))
        assertEqual(small.center(for: bottomLeft), .init(x: 12 + 24, y: 400 - 12 - 24))
        let middle = landscape.anchor(forCenter: .init(x: 590, y: (24 + 820 - 20) / 2), keeping: .standard)
        assertEqual(middle, MenuButtonAnchor(x: 0.5, y: 0.5))
        assertEqual(portrait.center(for: middle), .init(x: 410, y: (24 + 1180 - 20) / 2))
        for p in [landscape, portrait, small] {
            for anchor in [bottomLeft, middle, .standard, MenuButtonAnchor(x: 0.3, y: 0.8)] {
                let center = p.center(for: anchor)
                XCTAssertGreaterThanOrEqual(center.x - b.0 / 2, p.insetLeft + p.margin)
                XCTAssertLessThanOrEqual(center.x + b.0 / 2, p.containerWidth - p.insetRight - p.margin)
                XCTAssertGreaterThanOrEqual(center.y - b.1 / 2, p.insetTop + p.margin)
                XCTAssertLessThanOrEqual(center.y + b.1 / 2, p.containerHeight - p.insetBottom - p.margin)
            }
        }
    }

    func testContainerSmallerThanTheButton() {
        let anchor = MenuButtonAnchor(x: 0.2, y: 0.7)
        // Both axes: centred in the (safe) container whatever the anchor; a drag keeps the stored anchor.
        let tiny = placement((30, 30, 0, 0, 0, 0), (48, 48))
        for a in [anchor, .standard, MenuButtonAnchor(x: 0, y: 1)] {
            assertEqual(tiny.center(for: a), .init(x: 15, y: 15))
        }
        assertEqual(tiny.anchor(forCenter: .init(x: 0, y: 30), keeping: anchor), anchor)
        // Only the height is too small (40 − 2 × 12 < 48): y centred in the safe area, x still moves.
        let strip = placement((1180, 60, 20, 0, 0, 0), (48, 48))
        XCTAssertEqual(strip.center(for: anchor).y, 40)
        XCTAssertEqual(strip.center(for: .standard).x, 1180 - 12 - 24)
        assertEqual(strip.anchor(forCenter: .init(x: 12 + 24, y: 0), keeping: anchor), MenuButtonAnchor(x: 0, y: 0.7))
        // Exactly fits (no range): the middle, anchor kept.
        let exact = placement((72, 72, 0, 0, 0, 0), (48, 48))
        assertEqual(exact.center(for: anchor), .init(x: 36, y: 36))
        assertEqual(exact.anchor(forCenter: .init(x: 0, y: 72), keeping: anchor), anchor)
        // Insets that overlap: an empty safe area at the leading inset, never inverted.
        let overlap = placement((1180, 820, 500, 600, 400, 700), (48, 48))
        assertEqual(overlap.center(for: anchor), .init(x: 600, y: 500))
        // Zero-sized container (before the first layout).
        let zero = placement((0, 0, 0, 0, 0, 0), (48, 48))
        assertEqual(zero.center(for: .standard), .init(x: 0, y: 0))
        assertEqual(zero.anchor(forCenter: .init(x: 10, y: 10), keeping: anchor), anchor)
    }

    func testInvalidInputsAreSanitized() {
        let p = MenuButtonPlacement(containerWidth: .nan, containerHeight: -820, insetTop: -24, insetLeft: .infinity,
                                    insetBottom: .nan, insetRight: -.infinity, buttonWidth: -48, buttonHeight: .nan,
                                    margin: -12)
        for value in [p.containerWidth, p.containerHeight, p.insetTop, p.insetLeft, p.insetBottom, p.insetRight,
                      p.buttonWidth, p.buttonHeight, p.margin] {
            XCTAssertEqual(value, 0)
        }
        assertEqual(p.center(for: .standard), .init(x: 0, y: 0))
        // Negative insets, button size and margin count as 0 in an otherwise valid container.
        let q = MenuButtonPlacement(containerWidth: 1000, containerHeight: 800, insetTop: -24, insetLeft: -10,
                                    insetBottom: -20, insetRight: -30, buttonWidth: 48, buttonHeight: 48, margin: -8)
        assertEqual(q.center(for: .standard), .init(x: 1000 - 24, y: 24))
        assertEqual(q.center(for: MenuButtonAnchor(x: 0, y: 1)), .init(x: 24, y: 800 - 24))

        XCTAssertEqual(MenuButtonAnchor(x: .nan, y: .nan).sanitized(), .standard)
        XCTAssertEqual(MenuButtonAnchor(x: .infinity, y: -.infinity).sanitized(), .standard)
        XCTAssertEqual(MenuButtonAnchor(x: 2, y: -1).sanitized(), MenuButtonAnchor(x: 1, y: 0))
        XCTAssertEqual(MenuButtonAnchor(x: -0.5, y: 7).sanitized(), MenuButtonAnchor(x: 0, y: 1))
        XCTAssertEqual(MenuButtonAnchor(x: 0.3, y: 0.7).sanitized(), MenuButtonAnchor(x: 0.3, y: 0.7))

        let r = placement((1180, 820, 24, 0, 20, 0), (48, 48))
        assertEqual(r.center(for: MenuButtonAnchor(x: .nan, y: .nan)), r.center(for: .standard))
        assertEqual(r.center(for: MenuButtonAnchor(x: 5, y: -5)), r.center(for: .standard))
        let kept = MenuButtonAnchor(x: 0.3, y: 0.7)
        assertEqual(r.anchor(forCenter: .init(x: .nan, y: .nan), keeping: kept), kept)
        assertEqual(r.anchor(forCenter: .init(x: .infinity, y: 400), keeping: kept),
                    MenuButtonAnchor(x: 0.3, y: (400 - 24 - 12 - 24) / (820 - 20 - 12 - 24 - (24 + 12 + 24))))
        // A kept component that is itself invalid is sanitized too.
        assertEqual(r.anchor(forCenter: .init(x: .nan, y: .nan), keeping: MenuButtonAnchor(x: .nan, y: 9)),
                    MenuButtonAnchor(x: 1, y: 1))
    }

    func testPersistence() {
        let storage = MemoryStorage()
        XCTAssertEqual(MenuButtonAnchor.load(from: storage), .standard)
        let anchor = MenuButtonAnchor(x: 0.25, y: 0.625)
        anchor.save(to: storage)
        XCTAssertNotNil(storage.values[MenuButtonAnchor.storageKey])
        XCTAssertEqual(MenuButtonAnchor.load(from: storage), anchor)
        // Reset Position: the standard anchor removes the stored value.
        MenuButtonAnchor.standard.save(to: storage)
        XCTAssertNil(storage.values[MenuButtonAnchor.storageKey])
        XCTAssertEqual(MenuButtonAnchor.load(from: storage), .standard)
        // Saved sanitized (NaN cannot be encoded as JSON; it becomes the standard component).
        MenuButtonAnchor(x: .nan, y: 0.5).save(to: storage)
        XCTAssertEqual(MenuButtonAnchor.load(from: storage), MenuButtonAnchor(x: 1, y: 0.5))
        MenuButtonAnchor(x: .nan, y: .nan).save(to: storage)
        XCTAssertNil(storage.values[MenuButtonAnchor.storageKey])
        // Damaged or out-of-range stored values.
        storage.values[MenuButtonAnchor.storageKey] = Data("not json".utf8)
        XCTAssertEqual(MenuButtonAnchor.load(from: storage), .standard)
        storage.values[MenuButtonAnchor.storageKey] = Data(#"{"x": 3, "y": -2}"#.utf8)
        XCTAssertEqual(MenuButtonAnchor.load(from: storage), MenuButtonAnchor(x: 1, y: 0))
        storage.values[MenuButtonAnchor.storageKey] = Data(#"{"x": 0.5}"#.utf8)
        XCTAssertEqual(MenuButtonAnchor.load(from: storage), .standard)
    }

    // MARK: Keep-out area (iPadOS 26 window controls)

    /// Landscape iPad window, 48 pt button, 12 pt margin: centres x 36…1144, y 60…764; a button with its margin
    /// reaches 36 pt around its centre.
    private let window = (1180.0, 820.0, 24.0, 0.0, 20.0, 0.0)
    /// The window controls' corner: up to x 100, down to y 60.
    private let controls = MenuButtonPlacement.Rect(x: 0, y: 0, width: 100, height: 60)

    private func placement(keepOut: MenuButtonPlacement.Rect?, rightToLeft: Bool = false,
                           _ c: (Double, Double, Double, Double, Double, Double)? = nil) -> MenuButtonPlacement {
        let c = c ?? window
        return MenuButtonPlacement(containerWidth: c.0, containerHeight: c.1, insetTop: c.2, insetLeft: c.3,
                                   insetBottom: c.4, insetRight: c.5, buttonWidth: 48, buttonHeight: 48, margin: 12,
                                   rightToLeft: rightToLeft, keepOut: keepOut)
    }

    /// Outside the controls' band the whole safe area is available, the leading edge included.
    func testKeepOutRestrictsOnlyItsOwnCorner() {
        let p = placement(keepOut: controls)
        XCTAssertEqual(p.keepOut, controls)
        // The default top-trailing place is where it always was.
        assertEqual(p.center(for: .standard), .init(x: 1144, y: 60))
        // Bottom-leading corner, and the leading edge just below the band (button top 72 = band 60 + margin 12).
        assertEqual(p.center(for: MenuButtonAnchor(x: 0, y: 1)), .init(x: 36, y: 764))
        let belowBand = MenuButtonAnchor(x: 0, y: 36 / 704.0)
        assertEqual(p.center(for: belowBand), .init(x: 36, y: 96))
        assertEqual(p.clampedCenter(.init(x: -50, y: 300), keeping: .standard), .init(x: 36, y: 300))
        // Right of the band (button left 112 = 100 + margin) at the top edge.
        assertEqual(p.center(for: MenuButtonAnchor(x: 100 / 1108.0, y: 0)), .init(x: 136, y: 60))
        // Wherever the anchor is, the button with its margin is clear of the area and inside the free area.
        let fractions = stride(from: 0.0, through: 1, by: 0.05)
        for x in fractions {
            for y in fractions {
                let c = p.center(for: MenuButtonAnchor(x: x, y: y))
                let clear = c.x - 36 >= 100 - 1e-9 || c.y - 36 >= 60 - 1e-9
                XCTAssertTrue(clear, "\(x) \(y) → \(c)")
                XCTAssertTrue((36...1144).contains(c.x) && (60...764).contains(c.y), "\(x) \(y) → \(c)")
            }
        }
    }

    func testKeepOutPushesAlongTheShorterAxis() {
        // Top-leading corner: down by 36 (to y 96) is shorter than right by 100 (to x 136).
        assertEqual(placement(keepOut: controls).center(for: MenuButtonAnchor(x: 0, y: 0)), .init(x: 36, y: 96))
        // Just right of the area, inside its band: right by 16 beats down by 36.
        assertEqual(placement(keepOut: controls).clampedCenter(.init(x: 120, y: 60), keeping: .standard),
                    .init(x: 136, y: 60))
        // A narrow, tall area: right by 60 beats down by 176.
        let tall = placement(keepOut: .init(x: 0, y: 0, width: 60, height: 200))
        assertEqual(tall.center(for: MenuButtonAnchor(x: 0, y: 0)), .init(x: 96, y: 60))
        // Right-to-left: the controls in the top-right corner; anchor x 0 (leading) is there.
        let rtl = placement(keepOut: .init(x: 1080, y: 0, width: 100, height: 60), rightToLeft: true)
        assertEqual(rtl.center(for: MenuButtonAnchor(x: 0, y: 0)), .init(x: 1144, y: 96))
        assertEqual(rtl.center(for: .standard), .init(x: 36, y: 60))
        assertEqual(rtl.center(for: MenuButtonAnchor(x: 0, y: 1)), .init(x: 1144, y: 764))
        // An axis without a free range (too low for the button): only the other axis can move it.
        let strip = placement(keepOut: controls, (1180, 60, 20, 0, 0, 0))
        assertEqual(strip.center(for: MenuButtonAnchor(x: 0, y: 0.5)), .init(x: 136, y: 40))
        // No side with room (the area covers everything): the anchor's centre, nothing better exists.
        let covered = placement(keepOut: .init(x: 0, y: 0, width: 1180, height: 820))
        assertEqual(covered.center(for: MenuButtonAnchor(x: 0.3, y: 0.7)),
                    placement(keepOut: nil).center(for: MenuButtonAnchor(x: 0.3, y: 0.7)))
        // Larger than the container and starting off it (negative origin): kept, and still the anchor's centre.
        let beyond = placement(keepOut: .init(x: -50, y: -40, width: 1300, height: 900))
        XCTAssertNotNil(beyond.keepOut)
        for anchor in [MenuButtonAnchor(x: 0.3, y: 0.7), .standard, MenuButtonAnchor(x: 0, y: 1)] {
            let c = beyond.center(for: anchor)
            XCTAssertTrue(c.x.isFinite && c.y.isFinite, "\(anchor) → \(c)")
            assertEqual(c, placement(keepOut: nil).center(for: anchor), "\(anchor)")
        }
    }

    /// The anchor of a drop in the area is kept as it is: the button shows outside the area while it is there and
    /// returns to the dropped place without it (the window back to full screen).
    func testKeepOutDoesNotChangeTheAnchor() {
        let with = placement(keepOut: controls), without = placement(keepOut: nil)
        let dropped = with.anchor(forCenter: .init(x: 36, y: 60), keeping: .standard)
        assertEqual(dropped, MenuButtonAnchor(x: 0, y: 0))
        assertEqual(dropped, without.anchor(forCenter: .init(x: 36, y: 60), keeping: .standard))
        assertEqual(with.center(for: dropped), .init(x: 36, y: 96))
        assertEqual(without.center(for: dropped), .init(x: 36, y: 60))
    }

    func testWithoutKeepOutNothingChanges() {
        let anchors = [MenuButtonAnchor.standard, MenuButtonAnchor(x: 0, y: 0), MenuButtonAnchor(x: 0, y: 1),
                       MenuButtonAnchor(x: 0.4, y: 0.6)]
        // nil, or an area the button can never reach (above the safe area; beyond the container).
        let unreachable: [MenuButtonPlacement.Rect?] = [nil, .init(x: 0, y: 0, width: 1180, height: 24),
                                                       .init(x: 2000, y: 0, width: 100, height: 820)]
        for c in containers {
            for b in buttons {
                for rightToLeft in [false, true] {
                    let plain = placement(c, b, rightToLeft: rightToLeft)
                    XCTAssertNil(plain.keepOut)
                    for area in unreachable where area == nil || c == window {
                        let p = MenuButtonPlacement(containerWidth: c.0, containerHeight: c.1, insetTop: c.2,
                                                    insetLeft: c.3, insetBottom: c.4, insetRight: c.5, buttonWidth: b.0,
                                                    buttonHeight: b.1, margin: 12, rightToLeft: rightToLeft, keepOut: area)
                        for anchor in anchors {
                            assertEqual(p.center(for: anchor), plain.center(for: anchor), "\(c) \(b) \(anchor)")
                        }
                    }
                }
            }
        }
    }

    func testDegenerateKeepOutCountsAsNone() {
        let degenerate: [MenuButtonPlacement.Rect] = [
            .init(x: 0, y: 0, width: 0, height: 60), .init(x: 0, y: 0, width: 100, height: 0),
            .init(x: 0, y: 0, width: -100, height: 60), .init(x: 100, y: 60, width: -100, height: -60),
            .init(x: .nan, y: 0, width: 100, height: 60), .init(x: 0, y: 0, width: .infinity, height: 60),
            .init(x: 0, y: -.infinity, width: 100, height: 60), .init(x: 0, y: 0, width: 100, height: .nan),
        ]
        let plain = placement(keepOut: nil)
        for area in degenerate {
            let p = placement(keepOut: area)
            XCTAssertNil(p.keepOut, "\(area)")
            XCTAssertEqual(p, plain, "\(area)")
        }
        // A zero-sized container (before the first layout): no free range on either axis, nowhere to move.
        let zero = placement(keepOut: controls, (0, 0, 0, 0, 0, 0))
        assertEqual(zero.center(for: .standard), .init(x: 0, y: 0))
    }
}
