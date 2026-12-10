// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition.
//
// The Setup tab's picture options (resolution, aspect ratio, frame rate, video codec) and the size of the CarPlay
// display that the receiver advertises in `/info` (docs/IOS_ARCHITECTURE.md §9b). UIKit-free so the sizing is tested
// on Linux; ReceiverViewController reads its window's size and calls `PictureSizing.size(longSide:aspect:windowWidth:…)`.
//
// Two fixed values: `standard`, the default a fresh install asks for (1920 long side, adaptive, 60 fps, H.265), and
// `baseline` (1280 long side, adaptive, 30 fps, H.264), the conservative picture upstream TDS Car Kit always asked for;
// only a picture beyond the baseline can be blamed when the iPhone sends none (`PictureRefusal.isSuspect`).
// At 1280 / adaptive the sizing is upstream's `ReceiverViewController.configureDisplay` exactly, with the same
// floating-point steps, whenever the window fills the screen (adaptive follows the app's window instead of the screen,
// so a resized window on iPadOS 26 gets a picture of its own shape; a full-screen window has the screen's shape).
// `PictureSizing.fitToWindow` decides whether the full-screen menu offers "Fit to Window" (a new session for the window's
// current shape, chosen by the user; nothing reconnects by itself).
import Foundation
import AppLocalization

/// The picture's shape: follow the app's window, or a fixed ratio (letterboxed by the aspect-fit display). The two
/// portrait ratios (9:16, 3:4) give the orientation; the menu order is the declaration order.
public enum PictureAspect: String, Codable, CaseIterable, Sendable {
    case adaptive
    case ratio16x9 = "16:9"
    case ratio4x3 = "4:3"
    case ratio8x3 = "8:3"
    case ratio9x16 = "9:16"
    case ratio3x4 = "3:4"

    /// Shown in the Setup tab's menu (interface language).
    public var title: String {
        switch self {
        case .adaptive: return L("Adaptive", "自适应")
        case .ratio16x9: return "16:9"
        case .ratio4x3: return "4:3"
        case .ratio8x3: return L("8:3 (ultra-wide)", "8:3（超宽）")
        case .ratio9x16: return "9:16"
        case .ratio3x4: return "3:4"
        }
    }

    /// True for the fixed portrait ratios: the long side is the picture's height.
    public var isPortrait: Bool { self == .ratio9x16 || self == .ratio3x4 }

    /// Short side over long side for a fixed ratio; nil when adaptive.
    public var shortOverLong: Double? {
        switch self {
        case .adaptive: return nil
        case .ratio16x9: return 9.0 / 16.0
        case .ratio4x3: return 3.0 / 4.0
        case .ratio8x3: return 3.0 / 8.0
        case .ratio9x16: return 9.0 / 16.0
        case .ratio3x4: return 3.0 / 4.0
        }
    }
}

/// The video codec the receiver asks the iPhone for. What the phone actually sends is detected from the stream.
public enum PictureCodec: String, Codable, CaseIterable, Sendable {
    case h264
    case h265

    public var title: String { self == .h264 ? "H.264" : "H.265 (HEVC)" }
}

/// A picture size in pixels.
public struct PictureSize: Equatable, Sendable, CustomStringConvertible {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    /// "1600 × 1104".
    public var description: String { "\(width) × \(height)" }
}

/// The stored picture options (one JSON value in UserDefaults under `storageKey`).
public struct PictureSettings: Codable, Equatable, Sendable {
    /// The long side of the picture in pixels (one of `longSideOptions`).
    public var longSide: Int
    public var aspect: PictureAspect
    /// `maxFPS` of the `/info` display description (one of `frameRateOptions`).
    public var maxFPS: Int
    public var codec: PictureCodec

    public init(longSide: Int, aspect: PictureAspect, maxFPS: Int, codec: PictureCodec) {
        self.longSide = longSide
        self.aspect = aspect
        self.maxFPS = maxFPS
        self.codec = codec
    }

    /// The default: what a fresh install (nothing stored) asks for, and what the Setup tab marks "(default)". Beyond
    /// `baseline` in long side, frame rate and codec; H.265 is only requested where this iPad decodes it in hardware
    /// (otherwise H.264 is used, docs/IOS_ARCHITECTURE.md §9b.4).
    public static let standard = PictureSettings(longSide: 1920, aspect: .adaptive, maxFPS: 60, codec: .h265)
    /// The conservative picture (upstream TDS Car Kit's fixed 1280 long side, 30 fps, H.264): the reference for
    /// "beyond the baseline" (`PictureRefusal.isSuspect`). Not the default.
    public static let baseline = PictureSettings(longSide: 1280, aspect: .adaptive, maxFPS: 30, codec: .h264)
    /// Long sides offered (multiples of 16, within `PictureSizing`'s limits). 3840 is PlayPort's largest edge. Tiers whose picture does not fit `PictureSizing`'s
    /// 3840 × 2160 box step down until it does (3840 in a 1389 × 970 pt window: 3104 × 2160; 16:9 stays 3840 × 2160).
    public static let longSideOptions = [800, 960, 1280, 1600, 1920, 2240, 2560, 2880, 3840]
    /// Showcase, PlayPort and CarWithin all keep `maxFPS` within 30…60 (docs/IOS_ARCHITECTURE.md §9b); nothing lower.
    public static let frameRateOptions = [30, 60]
    public static let storageKey = "pictureSettings"

    /// The stored options, or `standard` when nothing (or nothing readable) is stored; values that are not offered
    /// are replaced (`sanitized`).
    public static func load(from storage: KeyValueStorage) -> PictureSettings {
        guard let data = storage.data(forKey: storageKey),
              let stored = try? JSONDecoder().decode(PictureSettings.self, from: data) else { return standard }
        return stored.sanitized()
    }

    public func save(to storage: KeyValueStorage) {
        storage.set(try? JSONEncoder().encode(self), forKey: Self.storageKey)
    }

    /// The nearest offered long side and frame rate (ties: the smaller value).
    public func sanitized() -> PictureSettings {
        func nearest(_ value: Int, in options: [Int]) -> Int {
            options.min { abs($0 - value) < abs($1 - value) || (abs($0 - value) == abs($1 - value) && $0 < $1) } ?? value
        }
        return PictureSettings(longSide: nearest(longSide, in: Self.longSideOptions), aspect: aspect,
                               maxFPS: nearest(maxFPS, in: Self.frameRateOptions), codec: codec)
    }

    /// "Picture: 1600 × 1104 at up to 60 fps, H.264" (the Setup tab's live line, interface language).
    public static func summary(size: PictureSize, maxFPS: Int, codec: PictureCodec) -> String {
        L("Picture: \(size) at up to \(maxFPS) fps, \(codec.title)", "画面：\(size)，最高 \(maxFPS) fps，\(codec.title)")
    }

    // MARK: Frame-count bounds that depend on the frame rate

    /// Access units the receiver lets queue for the main thread before it resyncs at the next keyframe: about one
    /// second of video (30 at 30 fps, upstream's constant; 60 at 60 fps, the default).
    public static func receiverBacklogLimit(maxFPS: Int) -> Int { max(1, maxFPS) }

    /// Frames the display surface keeps waiting for the decoder before it flushes and resyncs: about two seconds of
    /// video (60 at 30 fps, upstream's constant; 120 at 60 fps, the default).
    public static func displayBacklogLimit(maxFPS: Int) -> Int { 2 * max(1, maxFPS) }
}

/// The CarPlay display size advertised to the phone (`widthPixels` / `heightPixels`, the touch descriptor's maxima).
public enum PictureSizing {
    /// Both sides are multiples of this (H.264 / H.265 macroblock and coding-block friendly; Showcase uses the same).
    public static let alignment = 16
    /// The picture fits a 3840 × 2160 box (4K UHD) — 3840 × 2160 in landscape, 2160 × 3840 in portrait: the long side
    /// is at most `maximumLongSide` AND the short side at most `maximumShortSide`, whatever the frame rate and codec.
    /// 3840 × 2160 is PlayPort's largest preset (server/.../DisplayState.kt:37, :53). Both limits are multiples of
    /// `alignment` (2160 = 135 × 16), so the box itself is a valid picture: 3840 at 16:9 is exactly 3840 × 2160.
    ///
    /// Why a box (observed on an iPad and an iPhone, release build; docs/IOS_ARCHITECTURE.md §9b.2): the
    /// iPhone delivered exactly 2240 × 1568, 2560 × 1792 and 2880 × 2016 (H.265), but not the 3664 × 2560 that a cap of
    /// 36 864 macroblocks per picture (H.264 level 5.1's MaxFS, which 3664 × 2560 = 36 640 met) gives the 3840 tier
    /// in that window: with H.265 it sent TEARDOWN right after RECORD without a frame, with H.264 it kept the session 34 s
    /// without a frame. Inference: its CarPlay encoder takes at most 3840 × 2160, and the height 2560
    /// exceeded it. 3104 × 2160 and 3840 × 2160 were delivered exactly; the box inference holds for that iPhone.
    /// Showcase's own limit is a long side of 1920 (source/Showcase.m:990-991).
    /// Every picture in the box is within H.264 level 5.1's MaxFS (3840 × 2160 is 32 400 macroblocks) and H.265 level
    /// 5's MaxLumaPs (8 912 896 samples). `maxFPS` stays an upper bound the phone may not reach at large sizes.
    public static let maximumLongSide = 3840
    /// See `maximumLongSide`.
    public static let maximumShortSide = 2160
    /// Lower bounds: Showcase lists nothing narrower than 640; the short side is kept at 320 or more.
    public static let minimumLongSide = 640
    public static let minimumShortSide = 320
    /// The aspect used when the window's is unknown or unusable (and on an iPhone, as before): 720 / 1280.
    public static let fallbackShortOverLong = 720.0 / 1280.0

    /// The picture size for the Setup choices and the app's window (its width and height in points: only the shape
    /// counts) — what `configureDisplay` negotiates at Connect and the Setup tab's live line shows.
    ///
    /// Adaptive: the window's shape decides both the ratio (`min / max` of its sides) and the orientation (taller than
    /// wide: portrait). A window that fills the screen has the screen's ratio, so this is then exactly the
    /// screen-based size. An unusable window size (zero, negative, not finite) gives `fallbackShortOverLong` in
    /// landscape. Fixed ratios ignore the window; `aspect.isPortrait` (9:16, 3:4) decides their orientation. A square window counts as landscape.
    public static func size(longSide: Int, aspect: PictureAspect, windowWidth: Double, windowHeight: Double) -> PictureSize {
        guard aspect == .adaptive else {
            return size(longSide: longSide, aspect: aspect, adaptiveShortOverLong: fallbackShortOverLong,
                        portrait: aspect.isPortrait)
        }
        guard windowWidth.isFinite, windowHeight.isFinite, windowWidth > 0, windowHeight > 0 else {
            return size(longSide: longSide, aspect: .adaptive, adaptiveShortOverLong: fallbackShortOverLong,
                        portrait: false)
        }
        return size(longSide: longSide, aspect: .adaptive,
                    adaptiveShortOverLong: min(windowWidth, windowHeight) / max(windowWidth, windowHeight),
                    portrait: windowHeight > windowWidth)
    }

    /// "Fit to Window" in the full-screen menu (docs/IOS_ARCHITECTURE.md §9b.6): the size a new Connect would negotiate
    /// for the window as it is now, or nil when the action would change nothing (the menu then does not offer it).
    ///
    /// nil when no session shows video (`negotiated` nil), for a fixed ratio (its size does not depend on the window),
    /// for an unusable window size (zero, negative, not finite: there is nothing to fit to) and when the new size equals
    /// `negotiated`. Otherwise the new size, which differs from `negotiated` in width or height. Both are multiples of
    /// `alignment`, so a window resized by a few points usually rounds to the same size: the plain comparison is already
    /// a hysteresis. A turn from landscape to portrait (or back) swaps width and height, so it always counts as a change
    /// (sizes are not compared as unordered pairs); only a square picture is the same both ways.
    public static func fitToWindow(negotiated: PictureSize?, longSide: Int, aspect: PictureAspect,
                                   windowWidth: Double, windowHeight: Double) -> PictureSize? {
        guard let negotiated, aspect == .adaptive, windowWidth.isFinite, windowHeight.isFinite,
              windowWidth > 0, windowHeight > 0 else { return nil }
        let fitted = size(longSide: longSide, aspect: aspect, windowWidth: windowWidth, windowHeight: windowHeight)
        return fitted == negotiated ? nil : fitted
    }

    /// The picture size for a long side, an aspect choice, the short-over-long ratio adaptive uses (the window's;
    /// ignored by fixed ratios) and the CarPlay orientation (portrait: the long side is the
    /// height).
    ///
    /// The long side is taken as given (rounded down to `alignment`, clamped to the limits), the short side follows
    /// the ratio rounded to the nearest multiple of `alignment` — the same expressions, in the same order, as the code
    /// this replaces, so 1280 / adaptive gives exactly the old sizes. While the short side exceeds `maximumShortSide`
    /// the long side steps down by `alignment` (the ratio is kept, within the rounding of the short side), so the
    /// result is the largest long side whose short side fits the box.
    ///
    /// For a fixed ratio the caller passes `aspect.isPortrait` as `portrait` (the overload taking the window's size
    /// does so); only adaptive takes the window's orientation.
    public static func size(longSide: Int, aspect: PictureAspect, adaptiveShortOverLong: Double,
                            portrait: Bool) -> PictureSize {
        var ratio = aspect.shortOverLong ?? adaptiveShortOverLong
        if !ratio.isFinite || ratio <= 0 || ratio > 1 { ratio = fallbackShortOverLong }
        // The old code's `displayAspectHeight`: height over width of the picture.
        let aspectHeight = portrait ? 1 / ratio : ratio
        var long = min(max(longSide, minimumLongSide), maximumLongSide) / alignment * alignment
        var size = shape(long: long, aspectHeight: aspectHeight, portrait: portrait)
        while (portrait ? size.width : size.height) > maximumShortSide, long - alignment >= minimumLongSide {
            long -= alignment
            size = shape(long: long, aspectHeight: aspectHeight, portrait: portrait)
        }
        if portrait { size.width = max(size.width, minimumShortSide) } else { size.height = max(size.height, minimumShortSide) }
        return size
    }

    /// The old `configureDisplay` expressions with 1280 replaced by `long`.
    private static func shape(long: Int, aspectHeight: Double, portrait: Bool) -> PictureSize {
        let l = Double(long)
        let unit = Double(alignment)
        let width = portrait ? Int((l / aspectHeight / unit).rounded()) * alignment : long
        let height = portrait ? long : Int((l * aspectHeight / unit).rounded()) * alignment
        return PictureSize(width: width, height: height)
    }
}
