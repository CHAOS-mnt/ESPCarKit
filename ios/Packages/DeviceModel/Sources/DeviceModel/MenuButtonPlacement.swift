// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition.
//
// Where the full-screen menu button sits. The user drags the button anywhere inside the safe area; its place is stored as a normalized anchor:
// fractions of the free area, so the button keeps its relative place when the window is rotated or resized and is
// always fully visible. UIKit-free so the mapping is tested on Linux; FullscreenSessionViewController passes its
// view's size, its safe-area insets, on iPadOS 26 the corner taken by the window controls (`keepOut`) and the
// button's size and writes the resulting centre into two constraint constants.
import Foundation

/// The menu button's place as fractions of the free area. `x`: 0 = leading edge, 1 = trailing edge (mirrored in a
/// right-to-left layout); `y`: 0 = top, 1 = bottom. The free area is the set of centres that keep the whole button
/// inside the safe area, at least `margin` from each of its edges (`MenuButtonPlacement`).
public struct MenuButtonAnchor: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    /// The top-trailing corner: where the button was before it could be moved, and where Reset Position puts it.
    public static let standard = MenuButtonAnchor(x: 1, y: 0)
    /// One JSON value in UserDefaults; nothing stored = `standard`.
    public static let storageKey = "fullscreenMenuButtonAnchor"

    /// Each component clamped to 0…1; a component that is not a finite number becomes the standard one.
    public func sanitized() -> MenuButtonAnchor {
        func clean(_ value: Double, _ standard: Double) -> Double { value.isFinite ? min(max(value, 0), 1) : standard }
        return MenuButtonAnchor(x: clean(x, Self.standard.x), y: clean(y, Self.standard.y))
    }

    /// The stored anchor (sanitized), or `standard` when nothing (or nothing readable) is stored.
    public static func load(from storage: KeyValueStorage) -> MenuButtonAnchor {
        guard let data = storage.data(forKey: storageKey),
              let stored = try? JSONDecoder().decode(MenuButtonAnchor.self, from: data) else { return standard }
        return stored.sanitized()
    }

    /// Stores the sanitized anchor; the standard anchor removes the stored value.
    public func save(to storage: KeyValueStorage) {
        let clean = sanitized()
        storage.set(clean == Self.standard ? nil : try? JSONEncoder().encode(clean), forKey: Self.storageKey)
    }
}

/// The geometry an anchor is mapped in, in points: the container (UIKit: the full-screen view's `bounds.size`), its
/// safe-area insets, the button's size and the margin kept from the safe area's edges. Coordinates have their origin
/// at the container's top-left corner (x grows to the right in both layout directions). Every input that is not a
/// finite, non-negative number counts as 0.
public struct MenuButtonPlacement: Equatable, Sendable {
    public struct Point: Equatable, Sendable {
        public var x: Double
        public var y: Double

        public init(x: Double, y: Double) {
            self.x = x
            self.y = y
        }
    }

    /// A rectangle in the container's coordinates.
    public struct Rect: Equatable, Sendable {
        public var x: Double
        public var y: Double
        public var width: Double
        public var height: Double

        public init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }
    }

    public let containerWidth: Double
    public let containerHeight: Double
    public let insetTop: Double
    public let insetLeft: Double
    public let insetBottom: Double
    public let insetRight: Double
    public let buttonWidth: Double
    public let buttonHeight: Double
    public let margin: Double
    /// Right-to-left layout: the leading edge is the right one, so anchor x 1 (trailing) is at the left.
    public let rightToLeft: Bool
    /// An area inside the safe area that the button keeps `margin` clear of, like the safe area's edges (iPadOS 26:
    /// the window controls' corner); nil = none. Only a centre that would put the button there is moved (`center`);
    /// the rest of the free area stays available. A rectangle with a value that is not finite or without a positive
    /// width and height counts as none.
    public let keepOut: Rect?

    public init(containerWidth: Double, containerHeight: Double, insetTop: Double, insetLeft: Double, insetBottom: Double,
                insetRight: Double, buttonWidth: Double, buttonHeight: Double, margin: Double, rightToLeft: Bool = false,
                keepOut: Rect? = nil) {
        func clean(_ value: Double) -> Double { value.isFinite ? max(value, 0) : 0 }
        self.containerWidth = clean(containerWidth)
        self.containerHeight = clean(containerHeight)
        self.insetTop = clean(insetTop)
        self.insetLeft = clean(insetLeft)
        self.insetBottom = clean(insetBottom)
        self.insetRight = clean(insetRight)
        self.buttonWidth = clean(buttonWidth)
        self.buttonHeight = clean(buttonHeight)
        self.margin = clean(margin)
        self.rightToLeft = rightToLeft
        if let rect = keepOut, [rect.x, rect.y, rect.width, rect.height].allSatisfy(\.isFinite),
           rect.width > 0, rect.height > 0 {
            self.keepOut = rect
        } else {
            self.keepOut = nil
        }
    }

    /// The button's centre for `anchor` (sanitized first). On an axis where the button and its margins do not fit
    /// into the safe area, the button is centred in the safe area on that axis. A centre that would put the button
    /// (with its margin) over `keepOut` is moved just past the nearest side of it along one axis, the shorter move
    /// that stays in the free area; if no side has room, the button stays at the anchor's centre.
    public func center(for anchor: MenuButtonAnchor) -> Point {
        let clean = anchor.sanitized()
        let center = Point(x: horizontal.position(at: rightToLeft ? 1 - clean.x : clean.x),
                           y: vertical.position(at: clean.y))
        guard let rect = keepOut else { return center }
        let halfWidth = buttonWidth / 2 + margin, halfHeight = buttonHeight / 2 + margin
        // Overlap of the open rectangles: a button with its margin just touching the area is clear of it.
        guard center.x + halfWidth > rect.x, center.x - halfWidth < rect.x + rect.width,
              center.y + halfHeight > rect.y, center.y - halfHeight < rect.y + rect.height else { return center }
        var candidates: [Point] = []
        for x in [rect.x - halfWidth, rect.x + rect.width + halfWidth] where horizontal.contains(x) {
            candidates.append(Point(x: x, y: center.y))
        }
        for y in [rect.y - halfHeight, rect.y + rect.height + halfHeight] where vertical.contains(y) {
            candidates.append(Point(x: center.x, y: y))
        }
        // Each candidate differs from `center` on one axis only, so this sum is the length of the move.
        func move(_ p: Point) -> Double { abs(p.x - center.x) + abs(p.y - center.y) }
        return candidates.min { move($0) < move($1) } ?? center
    }

    /// The anchor of the free-area point nearest to `center` (a centre outside the free area is clamped onto it). On an
    /// axis without a free range (the button does not fit), and for a coordinate that is not a finite number, the
    /// component of `current` is kept, so the old place comes back when the container grows again. `keepOut` plays
    /// no part: an anchor may lie in it (`center` moves the button out), so the place comes back without it.
    public func anchor(forCenter center: Point, keeping current: MenuButtonAnchor) -> MenuButtonAnchor {
        let kept = current.sanitized()
        let x = horizontal.fraction(of: center.x).map { rightToLeft ? 1 - $0 : $0 }
        return MenuButtonAnchor(x: x ?? kept.x, y: vertical.fraction(of: center.y) ?? kept.y)
    }

    /// Where a centre proposed by a drag ends up: the nearest point of the free area (then moved out of `keepOut`).
    public func clampedCenter(_ center: Point, keeping current: MenuButtonAnchor) -> Point {
        self.center(for: anchor(forCenter: center, keeping: current))
    }

    private var horizontal: Axis {
        Axis(length: containerWidth, startInset: insetLeft, endInset: insetRight, button: buttonWidth, margin: margin)
    }

    private var vertical: Axis {
        Axis(length: containerHeight, startInset: insetTop, endInset: insetBottom, button: buttonHeight, margin: margin)
    }

    /// One axis: the range of centre coordinates that keep the button inside the safe area with the margin.
    private struct Axis {
        /// The safe area on this axis; never inverted (insets that overlap leave an empty safe area at `start`).
        let start: Double
        let end: Double
        /// Smallest and largest centre coordinate; `upper > lower` when the button can move on this axis.
        let lower: Double
        let upper: Double

        init(length: Double, startInset: Double, endInset: Double, button: Double, margin: Double) {
            start = min(startInset, length)
            end = max(start, length - endInset)
            lower = start + margin + button / 2
            upper = end - margin - button / 2
        }

        /// Exact at both ends (fraction 0 gives `lower`, 1 gives `upper`); the safe area's middle without a range.
        func position(at fraction: Double) -> Double {
            guard upper > lower else { return start + (end - start) / 2 }
            return (1 - fraction) * lower + fraction * upper
        }

        /// The fraction of `coordinate` clamped to 0…1; nil without a range or for a coordinate that is not finite.
        func fraction(of coordinate: Double) -> Double? {
            guard upper > lower, coordinate.isFinite else { return nil }
            return min(max((coordinate - lower) / (upper - lower), 0), 1)
        }

        /// Whether a centre at `coordinate` keeps the button in the free range (false without a range).
        func contains(_ coordinate: Double) -> Bool {
            upper > lower && coordinate >= lower && coordinate <= upper
        }
    }
}
