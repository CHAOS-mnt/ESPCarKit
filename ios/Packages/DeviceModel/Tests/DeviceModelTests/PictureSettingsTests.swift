// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition: the Setup tab's picture options (PictureSettings.swift).
import XCTest
import AppLocalization
@testable import DeviceModel

final class PictureSettingsTests: XCTestCase {
    /// `ReceiverViewController.configureDisplay` / `displayAspectHeight` as it was before the picture options existed, verbatim apart from
    /// taking the screen ratio and orientation as parameters (CGFloat is Double on every 64-bit Apple platform).
    private func formerSize(adaptiveShortOverLong landscape: Double, portrait: Bool) -> PictureSize {
        let aspect = portrait ? 1 / landscape : landscape
        let width = portrait ? Int((1280 / aspect / 16).rounded()) * 16 : 1280
        let height = portrait ? 1280 : Int((1280 * aspect / 16).rounded()) * 16
        return PictureSize(width: width, height: height)
    }

    /// Screen bounds (points) of iPad models (and the iPhone fallback ratio 720 / 1280).
    private let screens: [(Double, Double)] = [
        (768, 1024), (810, 1080), (820, 1180), (834, 1112), (834, 1194), (744, 1133), (1024, 1366),
        (1032, 1376), (834, 1210), (1640, 2360), (1488, 2266), (720, 1280),
    ]

    /// The default a fresh install asks for, and the conservative baseline; they differ in long side, frame rate and
    /// codec (only the aspect is shared).
    func testDefaultAndBaseline() {
        XCTAssertEqual(PictureSettings.standard,
                       PictureSettings(longSide: 1920, aspect: .adaptive, maxFPS: 60, codec: .h265))
        XCTAssertEqual(PictureSettings.baseline,
                       PictureSettings(longSide: 1280, aspect: .adaptive, maxFPS: 30, codec: .h264))
        XCTAssertNotEqual(PictureSettings.standard, PictureSettings.baseline)
        XCTAssertNotEqual(PictureSettings.standard.longSide, PictureSettings.baseline.longSide)
        XCTAssertNotEqual(PictureSettings.standard.maxFPS, PictureSettings.baseline.maxFPS)
        XCTAssertNotEqual(PictureSettings.standard.codec, PictureSettings.baseline.codec)
        // Both are offered values, so `sanitized` keeps them.
        XCTAssertEqual(PictureSettings.standard.sanitized(), PictureSettings.standard)
        XCTAssertEqual(PictureSettings.baseline.sanitized(), PictureSettings.baseline)
        // The default in a full-screen iPad window (1389 × 970 pt, landscape).
        XCTAssertEqual(PictureSizing.size(longSide: PictureSettings.standard.longSide, aspect: PictureSettings.standard.aspect,
                                          windowWidth: 1389, windowHeight: 970),
                       PictureSize(width: 1920, height: 1344))
        // The frame-rate dependent bounds at the default 60 fps.
        XCTAssertEqual(PictureSettings.receiverBacklogLimit(maxFPS: PictureSettings.standard.maxFPS), 60)
        XCTAssertEqual(PictureSettings.displayBacklogLimit(maxFPS: PictureSettings.standard.maxFPS), 120)
    }

    func testBaselineReproducesTheFormerSizesInBothOrientations() {
        XCTAssertEqual(PictureSettings.baseline.longSide, 1280)
        for (short, long) in screens {
            let ratio = min(short, long) / max(short, long)
            for portrait in [false, true] {
                XCTAssertEqual(PictureSizing.size(longSide: 1280, aspect: .adaptive, adaptiveShortOverLong: ratio,
                                                  portrait: portrait),
                               formerSize(adaptiveShortOverLong: ratio, portrait: portrait),
                               "\(short)×\(long) portrait \(portrait)")
            }
        }
    }

    func testKnownBaselineSizes() {
        let adaptive = { (ratio: Double, portrait: Bool) in
            PictureSizing.size(longSide: 1280, aspect: .adaptive, adaptiveShortOverLong: ratio, portrait: portrait)
        }
        XCTAssertEqual(adaptive(768.0 / 1024.0, false), PictureSize(width: 1280, height: 960))
        XCTAssertEqual(adaptive(768.0 / 1024.0, true), PictureSize(width: 960, height: 1280))
        XCTAssertEqual(adaptive(820.0 / 1180.0, false), PictureSize(width: 1280, height: 896))
        XCTAssertEqual(adaptive(820.0 / 1180.0, true), PictureSize(width: 896, height: 1280))
        XCTAssertEqual(adaptive(720.0 / 1280.0, false), PictureSize(width: 1280, height: 720))
    }

    // MARK: Adaptive follows the window

    private func window(_ width: Double, _ height: Double, long: Int = 1280, aspect: PictureAspect = .adaptive) -> PictureSize {
        PictureSizing.size(longSide: long, aspect: aspect, windowWidth: width, windowHeight: height)
    }

    /// A window that fills the screen gives exactly the former screen-based size: landscape when it is wider than
    /// tall, portrait when taller.
    func testFullScreenWindowGivesTheFormerSizes() {
        for (short, long) in screens {
            let ratio = short / long
            XCTAssertEqual(window(long, short), formerSize(adaptiveShortOverLong: ratio, portrait: false), "\(long)×\(short)")
            XCTAssertEqual(window(short, long), formerSize(adaptiveShortOverLong: ratio, portrait: true), "\(short)×\(long)")
        }
        // An iPad full screen in landscape at the baseline's 1280: 1280 × 896 (820 × 1180,
        // 834 × 1194 and a 1389 × 970 window all give it). At 1920 (the default) the size is left as
        // asked (within the 3840 × 2160 box).
        XCTAssertEqual(window(1180, 820), PictureSize(width: 1280, height: 896))
        XCTAssertEqual(window(1194, 834), PictureSize(width: 1280, height: 896))
        XCTAssertEqual(window(1389, 970), PictureSize(width: 1280, height: 896))
        XCTAssertEqual(window(1180, 820, long: 1920), PictureSize(width: 1920, height: 1328))
        XCTAssertEqual(window(1194, 834, long: 1920), PictureSize(width: 1920, height: 1344))
        XCTAssertEqual(window(1389, 970, long: 1920), PictureSize(width: 1920, height: 1344))
        XCTAssertEqual(window(820, 1180), PictureSize(width: 896, height: 1280))
    }

    /// Every tier in a full-screen iPad window (1389 × 970 pt) and at 16:9. Only 3840 in the window leaves the
    /// 3840 × 2160 box (3840 × 2688): its long side steps down to
    /// 3104, the largest whose short side fits (3104 × 970 / 1389 = 2167.7 → 2160; 3120 → 2178.8 → 2176). A cap of
    /// 36 864 macroblocks would give 3664 × 2560, which the iPhone did not deliver (H.265: TEARDOWN right after
    /// RECORD; H.264: no frame in 34 s). 2240 × 1568, 2560 × 1792 and 2880 × 2016 were delivered (H.265).
    func testEveryTierInAWindowAndAt16x9() {
        let expected: [(long: Int, window: PictureSize, wide: PictureSize)] = [
            (800, PictureSize(width: 800, height: 560), PictureSize(width: 800, height: 448)),
            (960, PictureSize(width: 960, height: 672), PictureSize(width: 960, height: 544)),
            (1280, PictureSize(width: 1280, height: 896), PictureSize(width: 1280, height: 720)),
            (1600, PictureSize(width: 1600, height: 1120), PictureSize(width: 1600, height: 896)),
            (1920, PictureSize(width: 1920, height: 1344), PictureSize(width: 1920, height: 1088)),
            (2240, PictureSize(width: 2240, height: 1568), PictureSize(width: 2240, height: 1264)),
            (2560, PictureSize(width: 2560, height: 1792), PictureSize(width: 2560, height: 1440)),
            (2880, PictureSize(width: 2880, height: 2016), PictureSize(width: 2880, height: 1616)),
            (3840, PictureSize(width: 3104, height: 2160), PictureSize(width: 3840, height: 2160)),
        ]
        XCTAssertEqual(expected.map(\.long), PictureSettings.longSideOptions)
        for tier in expected {
            XCTAssertEqual(window(1389, 970, long: tier.long), tier.window, "\(tier.long)")
            XCTAssertEqual(window(1389, 970, long: tier.long, aspect: .ratio16x9), tier.wide, "\(tier.long)")
            // A portrait window of the same shape: the same size, turned.
            XCTAssertEqual(window(970, 1389, long: tier.long),
                           PictureSize(width: tier.window.height, height: tier.window.width), "\(tier.long)")
        }
    }

    /// The limit is a 3840 × 2160 box, the same at every frame rate and codec (docs/IOS_ARCHITECTURE.md §9b.2). Both
    /// sides are multiples of 16 (2160 = 135 × 16), so no 2144 / 2176 compromise is needed: the box itself is a valid
    /// picture.
    func testTheLimitIsA3840By2160Box() {
        XCTAssertEqual(PictureSizing.maximumLongSide, 3840)
        XCTAssertEqual(PictureSizing.maximumShortSide, 2160)
        XCTAssertEqual(PictureSizing.maximumLongSide % PictureSizing.alignment, 0)
        XCTAssertEqual(PictureSizing.maximumShortSide % PictureSizing.alignment, 0)
        for long in PictureSettings.longSideOptions {
            XCTAssertEqual(long % PictureSizing.alignment, 0)
            XCTAssertLessThanOrEqual(long, PictureSizing.maximumLongSide)
        }
    }

    /// The 3840 tier for every aspect, both orientations: the box is 3840 × 2160 in landscape and 2160 × 3840 in
    /// portrait. 16:9 is exactly PlayPort's 3840 × 2160 preset; other shapes keep their ratio (within the 16-pixel
    /// rounding of the short side) with the largest long side whose short side fits.
    func testThe3840TierFitsTheBoxInEveryShape() {
        func fixed(_ aspect: PictureAspect, portrait: Bool) -> PictureSize {
            PictureSizing.size(longSide: 3840, aspect: aspect, adaptiveShortOverLong: 0.75, portrait: portrait)
        }
        XCTAssertEqual(fixed(.ratio16x9, portrait: false), PictureSize(width: 3840, height: 2160))
        XCTAssertEqual(fixed(.ratio16x9, portrait: true), PictureSize(width: 2160, height: 3840))
        XCTAssertEqual(fixed(.ratio4x3, portrait: false), PictureSize(width: 2880, height: 2160))
        XCTAssertEqual(fixed(.ratio4x3, portrait: true), PictureSize(width: 2160, height: 2880))
        XCTAssertEqual(fixed(.ratio8x3, portrait: false), PictureSize(width: 3840, height: 1440))
        XCTAssertEqual(fixed(.ratio8x3, portrait: true), PictureSize(width: 1440, height: 3840))
        // Adaptive in the full-screen iPad window, landscape and portrait; a square window (landscape).
        XCTAssertEqual(window(1389, 970, long: 3840), PictureSize(width: 3104, height: 2160))
        XCTAssertEqual(window(970, 1389, long: 3840), PictureSize(width: 2160, height: 3104))
        XCTAssertEqual(window(900, 900, long: 3840), PictureSize(width: 2160, height: 2160))
        // A 16:9 window in Adaptive gives the same as Fixed 16:9.
        XCTAssertEqual(window(1600, 900, long: 3840), PictureSize(width: 3840, height: 2160))
        // Lower tiers in that window are unchanged (delivered on hardware or below them).
        XCTAssertEqual(window(1389, 970, long: 1920), PictureSize(width: 1920, height: 1344))
        XCTAssertEqual(window(1389, 970, long: 2880), PictureSize(width: 2880, height: 2016))
    }

    /// The sizes the iPhone delivered exactly on an iPad (observed on hardware), asserted one by one so the
    /// box can never change them: Adaptive in the full-screen window 1389 × 970 pt at 2240 / 2560 / 2880, and at 2240
    /// in the resized windows 759 × 970 (portrait), 1389 × 486 and 987 × 486.
    func testTheDeviceVerifiedSizesStayExactly() {
        XCTAssertEqual(window(1389, 970, long: 2240), PictureSize(width: 2240, height: 1568))
        XCTAssertEqual(window(1389, 970, long: 2560), PictureSize(width: 2560, height: 1792))
        XCTAssertEqual(window(1389, 970, long: 2880), PictureSize(width: 2880, height: 2016))
        XCTAssertEqual(window(759, 970, long: 2240), PictureSize(width: 1760, height: 2240))
        XCTAssertEqual(window(1389, 486, long: 2240), PictureSize(width: 2240, height: 784))
        XCTAssertEqual(window(987, 486, long: 2240), PictureSize(width: 2240, height: 1104))
    }

    /// Every tier × aspect × window shape × orientation: inside the box, multiples of 16, the ratio kept within the
    /// rounding of the short side, and when the long side was reduced, one more step of 16 would leave the box.
    func testEverySizeFitsTheBoxAndKeepsItsRatio() {
        let ratios = screens.map { $0.0 / $0.1 } + [1.0, 0.5, 970.0 / 1389.0, 600.0 / 700.0]
        for long in PictureSettings.longSideOptions {
            for aspect in PictureAspect.allCases {
                for adaptive in ratios {
                    for portrait in [false, true] {
                        let size = PictureSizing.size(longSide: long, aspect: aspect, adaptiveShortOverLong: adaptive,
                                                      portrait: portrait)
                        let label = "\(long) \(aspect) \(adaptive) portrait \(portrait)"
                        let (longSide, shortSide) = portrait ? (size.height, size.width) : (size.width, size.height)
                        XCTAssertLessThanOrEqual(longSide, PictureSizing.maximumLongSide, label)
                        XCTAssertLessThanOrEqual(shortSide, PictureSizing.maximumShortSide, label)
                        XCTAssertEqual(size.width % 16, 0, label)
                        XCTAssertEqual(size.height % 16, 0, label)
                        let ratio = aspect.shortOverLong ?? adaptive
                        let exact = Double(longSide) * ratio
                        if exact >= Double(PictureSizing.minimumShortSide) {
                            XCTAssertLessThanOrEqual(abs(Double(shortSide) - exact), 8, label)
                        }
                        if longSide < long {
                            let next = Int((Double(longSide + 16) * ratio / 16).rounded()) * 16
                            XCTAssertGreaterThan(next, PictureSizing.maximumShortSide, label)
                        }
                    }
                }
            }
        }
    }

    func testResizedWindowsGetTheirOwnShape() {
        // Narrow but still wider than tall (600 / 700 → 1097.1 → 1104).
        XCTAssertEqual(window(700, 600), PictureSize(width: 1280, height: 1104))
        // Half of a landscape 1180 × 820 screen is taller than wide: portrait (1280 × 590 / 820 = 921.0 → 928).
        XCTAssertEqual(window(590, 820), PictureSize(width: 928, height: 1280))
        // Portrait window 500 × 800 → 800 × 1280.
        XCTAssertEqual(window(500, 800), PictureSize(width: 800, height: 1280))
        // Wide strip 1180 × 400 (433.9 → 432).
        XCTAssertEqual(window(1180, 400), PictureSize(width: 1280, height: 432))
        // A square window counts as landscape.
        XCTAssertEqual(window(800, 800), PictureSize(width: 1280, height: 1280))
        // Points are not pixels: only the shape counts.
        XCTAssertEqual(window(1180, 820), window(2360, 1640))
    }

    func testExtremeWindowsHitTheClamps() {
        // 1280 × 200 / 1366 = 187 → 192, below the 320 minimum short side.
        XCTAssertEqual(window(1366, 200), PictureSize(width: 1280, height: 320))
        XCTAssertEqual(window(200, 1366), PictureSize(width: 320, height: 1280))
        // A square counts as landscape: at 3840 its short side (= long side) must fit 2160, so 2160 × 2160 (a
        // 36 864-macroblock cap would give 3072 × 3072). 2240…2880 squares also become 2160 × 2160; at 1920
        // a square fits (an 8192-macroblock cap would make it 1440 × 1440).
        XCTAssertEqual(window(900, 900, long: 3840), PictureSize(width: 2160, height: 2160))
        XCTAssertEqual(window(900, 900, long: 2880), PictureSize(width: 2160, height: 2160))
        XCTAssertEqual(window(900, 900, long: 1920), PictureSize(width: 1920, height: 1920))
        // Portrait 5:8 at 3840 is 2400 × 3840 before the box; its width steps down to 2160 (3456 × 5 / 8 = 2160).
        // (2400 × 3840 under a 36 864-macroblock cap.) At 1920: 1200 × 1920 (an 8192-macroblock cap: 1136 × 1824).
        XCTAssertEqual(window(500, 800, long: 3840), PictureSize(width: 2160, height: 3456))
        XCTAssertEqual(window(500, 800, long: 1920), PictureSize(width: 1200, height: 1920))
        // Long side clamps apply as for the screen.
        XCTAssertEqual(window(1180, 820, long: 100), PictureSize(width: 640, height: 448))
        for (width, height) in [(1366.0, 200.0), (200, 1366), (900, 900), (500, 800), (4000, 10), (10, 4000)] {
            for long in PictureSettings.longSideOptions {
                let size = window(width, height, long: long)
                XCTAssertEqual(size.width % 16, 0)
                XCTAssertEqual(size.height % 16, 0)
                XCTAssertLessThanOrEqual(min(size.width, size.height), PictureSizing.maximumShortSide)
                XCTAssertLessThanOrEqual(max(size.width, size.height), PictureSizing.maximumLongSide)
                XCTAssertGreaterThanOrEqual(min(size.width, size.height), PictureSizing.minimumShortSide)
                XCTAssertEqual(size.height > size.width, height > width, "\(width)×\(height) at \(long)")
            }
        }
    }

    func testUnusableWindowFallsBackToLandscape720Over1280() {
        for (width, height) in [(0.0, 0.0), (0, 800), (-1, 800), (800, .nan), (.infinity, 800)] {
            XCTAssertEqual(window(width, height), PictureSize(width: 1280, height: 720), "\(width)×\(height)")
        }
    }

    func testFixedRatiosIgnoreTheWindowAndThePortraitOnesTurnThePicture() {
        for (width, height) in [(1180.0, 820.0), (500, 800), (1366, 200), (0, 0)] {
            XCTAssertEqual(window(width, height, aspect: .ratio16x9), PictureSize(width: 1280, height: 720))
            XCTAssertEqual(window(width, height, aspect: .ratio9x16), PictureSize(width: 720, height: 1280))
            XCTAssertEqual(window(width, height, long: 1600, aspect: .ratio8x3), PictureSize(width: 1600, height: 608))
            XCTAssertEqual(window(width, height, long: 1920, aspect: .ratio3x4), PictureSize(width: 1440, height: 1920))
        }
    }

    func testOnlyTheTwoPortraitRatiosArePortraitAndTheMenuOrderIsFixed() {
        XCTAssertEqual(PictureAspect.allCases, [.adaptive, .ratio16x9, .ratio4x3, .ratio8x3, .ratio9x16, .ratio3x4])
        XCTAssertEqual(PictureAspect.allCases.filter(\.isPortrait), [.ratio9x16, .ratio3x4])
        XCTAssertEqual(PictureAspect.ratio9x16.rawValue, "9:16")
        XCTAssertEqual(PictureAspect.ratio3x4.rawValue, "3:4")
        XCTAssertEqual(PictureAspect.ratio9x16.shortOverLong, 9.0 / 16.0)
        XCTAssertEqual(PictureAspect.ratio3x4.shortOverLong, 3.0 / 4.0)
        // Stored values from before the portrait ratios still decode.
        for raw in ["adaptive", "16:9", "4:3", "8:3"] {
            XCTAssertNotNil(PictureAspect(rawValue: raw), raw)
        }
    }

    /// The sizes `PictureSizing.size` gave for the fixed ratios when a Landscape / Portrait control existed
    /// (recorded from the old code at window 1180 × 820; fixed ratios ignore the window), now by aspect: the three
    /// landscape ratios equal the old "Landscape" and 9:16 / 3:4 equal the old "Portrait" of 16:9 / 4:3. (The old
    /// "8:3 + Portrait", 3:8, is no longer offered.) Rows: long side, then 16:9, 4:3, 8:3 landscape (width × height).
    func testPortraitRatiosEqualTheFormerPortraitControl() {
        let former: [(Int, [(Int, Int)])] = [
            (800, [(800, 448), (800, 608), (800, 320)]),
            (960, [(960, 544), (960, 720), (960, 368)]),
            (1280, [(1280, 720), (1280, 960), (1280, 480)]),
            (1600, [(1600, 896), (1600, 1200), (1600, 608)]),
            (1920, [(1920, 1088), (1920, 1440), (1920, 720)]),
            (2240, [(2240, 1264), (2240, 1680), (2240, 848)]),
            (2560, [(2560, 1440), (2560, 1920), (2560, 960)]),
            (2880, [(2880, 1616), (2880, 2160), (2880, 1088)]),
            (3840, [(3840, 2160), (2880, 2160), (3840, 1440)]),
        ]
        // Old "16:9 + Portrait" and "4:3 + Portrait" (width, height) by long side.
        let formerPortrait: [Int: ((Int, Int), (Int, Int))] = [
            800: ((448, 800), (608, 800)),
            960: ((544, 960), (720, 960)),
            1280: ((720, 1280), (960, 1280)),
            1600: ((896, 1600), (1200, 1600)),
            1920: ((1088, 1920), (1440, 1920)),
            2240: ((1264, 2240), (1680, 2240)),
            2560: ((1440, 2560), (1920, 2560)),
            2880: ((1616, 2880), (2160, 2880)),
            3840: ((2160, 3840), (2160, 2880)),
        ]
        XCTAssertEqual(former.map(\.0), PictureSettings.longSideOptions)
        for (long, sizes) in former {
            let landscape: [PictureAspect] = [.ratio16x9, .ratio4x3, .ratio8x3]
            for (aspect, (w, h)) in zip(landscape, sizes) {
                XCTAssertEqual(window(1180, 820, long: long, aspect: aspect), PictureSize(width: w, height: h),
                               "\(aspect.rawValue) at \(long)")
            }
            // Portrait, as recorded from the old "16:9 + Portrait" and "4:3 + Portrait".
            let (p916, p34) = formerPortrait[long]!
            XCTAssertEqual(window(1180, 820, long: long, aspect: .ratio9x16), PictureSize(width: p916.0, height: p916.1),
                           "9:16 at \(long)")
            XCTAssertEqual(window(1180, 820, long: long, aspect: .ratio3x4), PictureSize(width: p34.0, height: p34.1),
                           "3:4 at \(long)")
            // The window never matters to a fixed ratio.
            for (w, h) in [(500.0, 800.0), (0, 0), (1366, 200)] {
                for aspect in PictureAspect.allCases where aspect != .adaptive {
                    XCTAssertEqual(window(w, h, long: long, aspect: aspect), window(1180, 820, long: long, aspect: aspect))
                }
            }
        }
    }

    // MARK: Fit to Window (full-screen menu)

    private func fit(_ negotiated: PictureSize?, _ width: Double, _ height: Double, long: Int = 1280,
                     aspect: PictureAspect = .adaptive) -> PictureSize? {
        PictureSizing.fitToWindow(negotiated: negotiated, longSide: long, aspect: aspect, windowWidth: width,
                                  windowHeight: height)
    }

    func testFitToWindowOnlyWhenTheAdaptiveSizeChanged() {
        let fullScreen = PictureSize(width: 1280, height: 896)   // negotiated in a 1180 × 820 window
        XCTAssertNil(fit(fullScreen, 1180, 820))
        XCTAssertNil(fit(fullScreen, 2360, 1640))                 // only the shape counts
        XCTAssertEqual(fit(fullScreen, 700, 600), PictureSize(width: 1280, height: 1104))
        XCTAssertEqual(fit(fullScreen, 1180, 400), PictureSize(width: 1280, height: 432))
        // A session negotiated in the resized window, which is then made full screen again.
        XCTAssertNil(fit(PictureSize(width: 1280, height: 1104), 700, 600))
        XCTAssertEqual(fit(PictureSize(width: 1280, height: 1104), 1180, 820), fullScreen)
        // At 1920 (full screen: 1920 × 1328). A 1728 × 1200 session (what an 8192-macroblock cap gives) differs.
        XCTAssertNil(fit(PictureSize(width: 1920, height: 1328), 1180, 820, long: 1920))
        XCTAssertEqual(fit(PictureSize(width: 1920, height: 1328), 700, 600, long: 1920),
                       window(700, 600, long: 1920))
        XCTAssertEqual(fit(PictureSize(width: 1728, height: 1200), 1180, 820, long: 1920),
                       PictureSize(width: 1920, height: 1328))
        // At 3840 (in the box: 3104 × 2160 in a 1389 × 970 window). A 3664 × 2560 session (what a
        // 36 864-macroblock cap gives) differs from what a Connect would negotiate.
        XCTAssertNil(fit(PictureSize(width: 3104, height: 2160), 1389, 970, long: 3840))
        XCTAssertEqual(fit(PictureSize(width: 3104, height: 2160), 970, 1389, long: 3840),
                       PictureSize(width: 2160, height: 3104))
        XCTAssertEqual(fit(PictureSize(width: 3664, height: 2560), 1389, 970, long: 3840),
                       PictureSize(width: 3104, height: 2160))
    }

    /// Both sizes are multiples of 16: a window a few points taller or shorter rounds to the same picture.
    func testFitToWindowIgnoresResizesThatRoundToTheSameSize() {
        let fullScreen = PictureSize(width: 1280, height: 896)
        // 1280 × 819 / 1180 = 888.4, × 833 / 1180 = 903.6, 1280 × 820 / 1170 = 897.1: all round to 896.
        XCTAssertNil(fit(fullScreen, 1180, 819))
        XCTAssertNil(fit(fullScreen, 1180, 833))
        XCTAssertNil(fit(fullScreen, 1170, 820))
        // 1280 × 812 / 1180 = 880.8 → 880, × 834 / 1180 = 904.7 → 912.
        XCTAssertEqual(fit(fullScreen, 1180, 812), PictureSize(width: 1280, height: 880))
        XCTAssertEqual(fit(fullScreen, 1180, 834), PictureSize(width: 1280, height: 912))
    }

    func testFitToWindowCountsAnOrientationTurnAsAChange() {
        XCTAssertEqual(fit(PictureSize(width: 1280, height: 896), 820, 1180), PictureSize(width: 896, height: 1280))
        XCTAssertEqual(fit(PictureSize(width: 896, height: 1280), 1180, 820), PictureSize(width: 1280, height: 896))
        // Half of a landscape screen is taller than wide.
        XCTAssertEqual(fit(PictureSize(width: 1280, height: 896), 590, 820), PictureSize(width: 928, height: 1280))
    }

    func testFitToWindowIsNotOfferedForFixedRatiosWithoutVideoOrForAnUnusableWindow() {
        for aspect in PictureAspect.allCases where aspect != .adaptive {
            for (width, height) in [(1180.0, 820.0), (820, 1180), (700, 600), (1366, 200)] {
                XCTAssertNil(fit(PictureSize(width: 1280, height: 720), width, height, aspect: aspect))
                XCTAssertNil(fit(PictureSize(width: 720, height: 1280), width, height, aspect: aspect))
            }
        }
        XCTAssertNil(fit(nil, 700, 600))
        XCTAssertNil(fit(nil, 1180, 820))
        for (width, height) in [(0.0, 0.0), (0, 800), (-1, 800), (800, .nan), (.infinity, 800)] {
            XCTAssertNil(fit(PictureSize(width: 1280, height: 896), width, height), "\(width)×\(height)")
        }
    }

    /// Whatever the long side and the windows at Connect and now: offered exactly when a Connect now would negotiate
    /// another size, and then with that size.
    func testFitToWindowIsWhatAConnectWouldNegotiateNow() {
        let windows: [(Double, Double)] = [(1180, 820), (820, 1180), (1194, 834), (700, 600), (590, 820), (1180, 400),
                                           (1366, 200), (900, 900), (500, 800)]
        for long in PictureSettings.longSideOptions {
            for (connectWidth, connectHeight) in windows {
                let negotiated = window(connectWidth, connectHeight, long: long)
                for (width, height) in windows {
                    let now = window(width, height, long: long)
                    XCTAssertEqual(fit(negotiated, width, height, long: long), now == negotiated ? nil : now,
                                   "\(long): \(connectWidth)×\(connectHeight) → \(width)×\(height)")
                }
            }
        }
    }

    func testFixedRatiosIgnoreTheScreenAndSwapInPortrait() {
        for ratio in [0.75, 0.6949, 0.5625] {
            XCTAssertEqual(PictureSizing.size(longSide: 1280, aspect: .ratio16x9, adaptiveShortOverLong: ratio, portrait: false),
                           PictureSize(width: 1280, height: 720))
            XCTAssertEqual(PictureSizing.size(longSide: 1280, aspect: .ratio16x9, adaptiveShortOverLong: ratio, portrait: true),
                           PictureSize(width: 720, height: 1280))
        }
        // 1080 is not a multiple of 16: 1920 × 1088 (the coded size of 1080p).
        XCTAssertEqual(PictureSizing.size(longSide: 1920, aspect: .ratio16x9, adaptiveShortOverLong: 0.75, portrait: false),
                       PictureSize(width: 1920, height: 1088))
        XCTAssertEqual(PictureSizing.size(longSide: 960, aspect: .ratio4x3, adaptiveShortOverLong: 0.6, portrait: false),
                       PictureSize(width: 960, height: 720))
        XCTAssertEqual(PictureSizing.size(longSide: 1920, aspect: .ratio8x3, adaptiveShortOverLong: 0.75, portrait: false),
                       PictureSize(width: 1920, height: 720))
        XCTAssertEqual(PictureSizing.size(longSide: 1920, aspect: .ratio8x3, adaptiveShortOverLong: 0.75, portrait: true),
                       PictureSize(width: 720, height: 1920))
    }

    func testShortSideRoundsToMultiplesOf16() {
        // 800 × 9/16 = 450 → 448 (28.1 × 16); 1600 × 820/1180 = 1111.9 → 1104 (69.49 × 16).
        XCTAssertEqual(PictureSizing.size(longSide: 800, aspect: .ratio16x9, adaptiveShortOverLong: 0.75, portrait: false),
                       PictureSize(width: 800, height: 448))
        let air = PictureSizing.size(longSide: 1600, aspect: .adaptive, adaptiveShortOverLong: 820.0 / 1180.0, portrait: false)
        XCTAssertEqual(air, PictureSize(width: 1600, height: 1104))
        for long in PictureSettings.longSideOptions {
            for aspect in PictureAspect.allCases {
                for (short, longPoints) in screens {
                    for portrait in [false, true] {
                        let size = PictureSizing.size(longSide: long, aspect: aspect,
                                                      adaptiveShortOverLong: short / longPoints, portrait: portrait)
                        XCTAssertEqual(size.width % 16, 0)
                        XCTAssertEqual(size.height % 16, 0)
                        XCTAssertLessThanOrEqual(min(size.width, size.height), PictureSizing.maximumShortSide)
                        XCTAssertLessThanOrEqual(max(size.width, size.height), PictureSizing.maximumLongSide)
                        XCTAssertGreaterThanOrEqual(min(size.width, size.height), PictureSizing.minimumShortSide)
                        XCTAssertEqual(size.height > size.width, portrait, "\(long) \(aspect) \(short) \(portrait)")
                    }
                }
            }
        }
    }

    func testClamps() {
        // 3840 at 4:3 would be 3840 × 2880: the long side steps down until the short side fits 2160 (2896 × 3/4 =
        // 2172 → 2176 does not; 2880 × 3/4 = 2160 does). (3536 × 2656 under a 36 864-macroblock cap.)
        XCTAssertEqual(PictureSizing.size(longSide: 3840, aspect: .ratio4x3, adaptiveShortOverLong: 0.75, portrait: false),
                       PictureSize(width: 2880, height: 2160))
        XCTAssertEqual(PictureSizing.size(longSide: 3840, aspect: .ratio4x3, adaptiveShortOverLong: 0.75, portrait: true),
                       PictureSize(width: 2160, height: 2880))
        // 2880 at 4:3 is exactly at the box; 1920 at 4:3 fits (an 8192-macroblock cap would make it 1664 × 1248).
        XCTAssertEqual(PictureSizing.size(longSide: 2880, aspect: .ratio4x3, adaptiveShortOverLong: 0.75, portrait: false),
                       PictureSize(width: 2880, height: 2160))
        XCTAssertEqual(PictureSizing.size(longSide: 1920, aspect: .ratio4x3, adaptiveShortOverLong: 0.75, portrait: false),
                       PictureSize(width: 1920, height: 1440))
        // Long side: at most 3840, at least 640, rounded down to 16.
        XCTAssertEqual(PictureSizing.size(longSide: 5000, aspect: .ratio16x9, adaptiveShortOverLong: 0.75, portrait: false),
                       PictureSize(width: 3840, height: 2160))
        XCTAssertEqual(PictureSizing.size(longSide: 100, aspect: .ratio16x9, adaptiveShortOverLong: 0.75, portrait: false),
                       PictureSize(width: 640, height: 368))
        XCTAssertEqual(PictureSizing.size(longSide: 1000, aspect: .ratio16x9, adaptiveShortOverLong: 0.75, portrait: false),
                       PictureSize(width: 992, height: 560))
        // Short side: at least 320 (800 at 8:3 would be 304).
        XCTAssertEqual(PictureSizing.size(longSide: 800, aspect: .ratio8x3, adaptiveShortOverLong: 0.75, portrait: false),
                       PictureSize(width: 800, height: 320))
        XCTAssertEqual(PictureSizing.size(longSide: 800, aspect: .ratio8x3, adaptiveShortOverLong: 0.75, portrait: true),
                       PictureSize(width: 320, height: 800))
        // An unusable screen ratio falls back to 720 / 1280.
        for bad in [0, -1, 1.5, .nan, .infinity] {
            XCTAssertEqual(PictureSizing.size(longSide: 1280, aspect: .adaptive, adaptiveShortOverLong: bad, portrait: false),
                           PictureSize(width: 1280, height: 720))
        }
    }

    func testPersistenceAndSanitizing() {
        let storage = MemoryStorage()
        XCTAssertEqual(PictureSettings.load(from: storage), .standard)   // nothing stored: the default, not the baseline
        XCTAssertEqual(PictureSettings.load(from: storage), PictureSettings(longSide: 1920, aspect: .adaptive, maxFPS: 60,
                                                                            codec: .h265))
        // A stored picture is kept as it is, the baseline included (no migration to the default).
        PictureSettings.baseline.save(to: storage)
        XCTAssertEqual(PictureSettings.load(from: storage), .baseline)
        let chosen = PictureSettings(longSide: 1600, aspect: .ratio16x9, maxFPS: 60, codec: .h265)
        chosen.save(to: storage)
        XCTAssertEqual(PictureSettings.load(from: storage), chosen)
        storage.set(Data("not json".utf8), forKey: PictureSettings.storageKey)
        XCTAssertEqual(PictureSettings.load(from: storage), .standard)
        PictureSettings(longSide: 1700, aspect: .ratio4x3, maxFPS: 50, codec: .h264).save(to: storage)
        XCTAssertEqual(PictureSettings.load(from: storage),
                       PictureSettings(longSide: 1600, aspect: .ratio4x3, maxFPS: 60, codec: .h264))
        PictureSettings(longSide: 1120, aspect: .adaptive, maxFPS: 45, codec: .h264).save(to: storage)
        XCTAssertEqual(PictureSettings.load(from: storage).longSide, 960)   // tie 960 / 1280: the smaller
        XCTAssertEqual(PictureSettings.load(from: storage).maxFPS, 30)      // tie 30 / 60: the smaller
        // The larger tiers: values saved before them are still offered; others go to the nearest tier.
        for kept in [800, 960, 1280, 1600, 1920, 2240, 2560, 2880, 3840] {
            PictureSettings(longSide: kept, aspect: .adaptive, maxFPS: 30, codec: .h264).save(to: storage)
            XCTAssertEqual(PictureSettings.load(from: storage).longSide, kept)
        }
        for (stored, offered) in [(2100, 2240), (3360, 2880), (5000, 3840)] {   // 3360: tie 2880 / 3840
            PictureSettings(longSide: stored, aspect: .adaptive, maxFPS: 60, codec: .h265).save(to: storage)
            XCTAssertEqual(PictureSettings.load(from: storage).longSide, offered, "\(stored)")
        }
        storage.set(Data(#"{"longSide":1280,"aspect":"5:4","maxFPS":30,"codec":"h264"}"#.utf8), forKey: PictureSettings.storageKey)
        XCTAssertEqual(PictureSettings.load(from: storage), .standard)      // unknown aspect: nothing usable
    }

    func testFrameRateDependentBoundsKeepTheFormerValuesAt30() {
        XCTAssertEqual(PictureSettings.receiverBacklogLimit(maxFPS: 30), 30)   // NativeReceiver.videoBacklogLimit before
        XCTAssertEqual(PictureSettings.displayBacklogLimit(maxFPS: 30), 60)    // H264Surface's 60 frames before
        XCTAssertEqual(PictureSettings.receiverBacklogLimit(maxFPS: 60), 60)
        XCTAssertEqual(PictureSettings.displayBacklogLimit(maxFPS: 60), 120)
        XCTAssertEqual(PictureSettings.receiverBacklogLimit(maxFPS: 0), 1)
    }

    func testSummaryAndTitles() {
        XCTAssertEqual(PictureSettings.summary(size: PictureSize(width: 1600, height: 1104), maxFPS: 60, codec: .h264),
                       "Picture: 1600 × 1104 at up to 60 fps, H.264")
        XCTAssertEqual(PictureCodec.h265.title, "H.265 (HEVC)")
        XCTAssertEqual(PictureAspect.adaptive.title, "Adaptive")
        XCTAssertNil(PictureAspect.adaptive.shortOverLong)
    }

    func testSummaryAndTitlesInChinese() {
        AppLocalization.language = .simplifiedChinese
        defer { AppLocalization.language = .english }
        XCTAssertEqual(PictureSettings.summary(size: PictureSize(width: 1600, height: 1104), maxFPS: 60, codec: .h264),
                       "画面：1600 × 1104，最高 60 fps，H.264")
        XCTAssertEqual(PictureAspect.adaptive.title, "自适应")
        XCTAssertEqual(PictureAspect.ratio8x3.title, "8:3（超宽）")
        XCTAssertEqual(PictureAspect.ratio16x9.title, "16:9")
        XCTAssertEqual(PictureCodec.h265.title, "H.265 (HEVC)")
        AppLocalization.language = .english
        XCTAssertEqual(PictureAspect.ratio8x3.title, "8:3 (ultra-wide)")
    }
}
// `MemoryStorage` is the dictionary-backed KeyValueStorage of PhoneStoreTests.swift.
