// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition: "the iPhone refused this picture" (PictureRefusal.swift, docs/IOS_ARCHITECTURE.md §9b.7).
import XCTest
import AppLocalization
@testable import DeviceModel

final class PictureRefusalTests: XCTestCase {
    private func report(_ ending: RecordedSessionEnding, after seconds: Double, video: Int = 0,
                        record: Bool = true) -> RecordedSessionReport {
        RecordedSessionReport(recordAccepted: record, videoAccessUnitsSinceRecord: video, secondsSinceRecord: seconds,
                              ending: ending)
    }

    private func context(long: Int = 3840, hevc: Bool = true, videoEarlier: Bool = false, quickEnds: Int = 0,
                         appEnding: Bool = false) -> PictureRefusalContext {
        PictureRefusalContext(longSide: long, requestedHEVC: hevc, videoEarlierInConnect: videoEarlier,
                              earlierQuickEndsWithoutVideo: quickEnds, appEndingSession: appEnding)
    }

    private let allEndings: [RecordedSessionEnding] = [.phoneTeardown, .phoneClosedConnection, .connectionFailed,
                                                        .closedByReceiver, .stillOpen]

    /// The case observed on hardware: 3664 × 2560 H.265, RECORD, then a 42-byte session TEARDOWN in the same
    /// second, 0 frames. One occurrence is enough.
    func testTheObservedH265TeardownIsRecognisedAtOnce() {
        XCTAssertEqual(PictureRefusal.classify(report(.phoneTeardown, after: 0.1), context: context()), .pictureRefused)
        // Any tier other than the baseline's or H.265 is enough; up to `quickEndSeconds` after RECORD.
        XCTAssertEqual(PictureRefusal.classify(report(.phoneTeardown, after: 0.1), context: context(hevc: false)),
                       .pictureRefused)
        XCTAssertEqual(PictureRefusal.classify(report(.phoneTeardown, after: 5), context: context(long: 1280)),
                       .pictureRefused)
        XCTAssertEqual(PictureRefusal.classify(report(.phoneTeardown, after: 5.01), context: context()), .undetermined)
        XCTAssertEqual(PictureRefusal.classify(report(.phoneTeardown, after: 30), context: context()), .undetermined)
    }

    /// The device case at 12:00:50: 3664 × 2560 H.264, RECORD, the video channel connected, /feedback every 2 s, no
    /// frame in 34 s. Refused only after the full timeout.
    func testTheObservedH264SilenceIsRecognisedAfterTheFullTimeout() {
        let h264 = context(hevc: false)
        XCTAssertEqual(PictureRefusal.noVideoTimeoutSeconds, 15)
        XCTAssertEqual(PictureRefusal.classify(report(.stillOpen, after: 15), context: h264), .pictureRefused)
        XCTAssertEqual(PictureRefusal.classify(report(.stillOpen, after: 34), context: h264), .pictureRefused)
        XCTAssertEqual(PictureRefusal.classify(report(.stillOpen, after: 14.9), context: h264), .undetermined)
        XCTAssertEqual(PictureRefusal.classify(report(.stillOpen, after: 1), context: h264), .undetermined)
    }

    /// The baseline picture (1280 tier, H.264) is never blamed, however the session ended; any other tier, or H.265 at
    /// 1280, can be.
    func testTheBaselinePictureIsNeverBlamed() {
        XCTAssertFalse(PictureRefusal.isSuspect(longSide: PictureSettings.baseline.longSide,
                                                requestedHEVC: PictureSettings.baseline.codec == .h265))
        for ending in allEndings {
            for seconds in [0.0, 1, 5, 15, 60] {
                for quickEnds in [0, 1, 5] {
                    XCTAssertNotEqual(PictureRefusal.classify(report(ending, after: seconds),
                                                              context: context(long: 1280, hevc: false, quickEnds: quickEnds)),
                                      .pictureRefused, "\(ending) \(seconds)")
                }
            }
        }
        XCTAssertFalse(PictureRefusal.isSuspect(longSide: 1280, requestedHEVC: false))
        XCTAssertTrue(PictureRefusal.isSuspect(longSide: 1280, requestedHEVC: true))
        for long in PictureSettings.longSideOptions where long != 1280 {
            XCTAssertTrue(PictureRefusal.isSuspect(longSide: long, requestedHEVC: false), "\(long)")
        }
    }

    /// The default (1920, H.265) is beyond the baseline, so it can be blamed: the observed refusal patterns are
    /// recognised with it as with any other picture beyond the baseline. On an iPad without hardware H.265 decoding the
    /// default requests H.264 and its 1920 tier alone still makes it suspect.
    func testTheDefaultPictureCanBeBlamed() {
        let standard = PictureSettings.standard
        XCTAssertTrue(PictureRefusal.isSuspect(longSide: standard.longSide, requestedHEVC: standard.codec == .h265))
        XCTAssertTrue(PictureRefusal.isSuspect(longSide: standard.longSide, requestedHEVC: false))
        let atDefault = context(long: standard.longSide, hevc: true)
        XCTAssertEqual(PictureRefusal.classify(report(.phoneTeardown, after: 0.1), context: atDefault), .pictureRefused)
        XCTAssertEqual(PictureRefusal.classify(report(.stillOpen, after: 15), context: atDefault), .pictureRefused)
        XCTAssertEqual(PictureRefusal.classify(report(.stillOpen, after: 15), context: context(long: standard.longSide, hevc: false)),
                       .pictureRefused)
        XCTAssertEqual(PictureRefusal.classify(report(.phoneTeardown, after: 0.1),
                                               context: context(long: standard.longSide, hevc: false)),
                       .pictureRefused)
        XCTAssertEqual(PictureRefusal.classify(report(.stillOpen, after: 14.9), context: atDefault), .undetermined)
        XCTAssertEqual(PictureRefusal.classify(report(.phoneClosedConnection, after: 0.2), context: atDefault), .undetermined)
        XCTAssertEqual(PictureRefusal.classify(report(.phoneClosedConnection, after: 0.2),
                                               context: context(long: standard.longSide, hevc: true, quickEnds: 1)),
                       .pictureRefused)
        // Network failures and the app's own stops are still never blamed, nor anything after video.
        XCTAssertEqual(PictureRefusal.classify(report(.connectionFailed, after: 0.1), context: atDefault), .undetermined)
        XCTAssertEqual(PictureRefusal.classify(report(.phoneTeardown, after: 0.1),
                                               context: context(long: standard.longSide, hevc: true, appEnding: true)),
                       .undetermined)
        XCTAssertEqual(PictureRefusal.classify(report(.phoneTeardown, after: 0.1, video: 1), context: atDefault), .normalEnd)
    }

    /// Video since RECORD, or earlier in this Connect: a normal end, never a refusal.
    func testVideoMeansNormalEnd() {
        for ending in allEndings {
            for seconds in [0.1, 15, 60] {
                XCTAssertEqual(PictureRefusal.classify(report(ending, after: seconds, video: 1), context: context()),
                               .normalEnd, "\(ending)")
                XCTAssertEqual(PictureRefusal.classify(report(ending, after: seconds), context: context(videoEarlier: true)),
                               .normalEnd, "\(ending)")
            }
        }
        XCTAssertFalse(PictureRefusal.isQuickEndWithoutVideo(report(.phoneTeardown, after: 0.1, video: 3)))
    }

    /// The app's own stops never count: Disconnect / Cancel, backgrounding, Fit to Window (fast path or full
    /// reconnect) — whatever the report says; nor does a session that never reached RECORD.
    func testTheAppsOwnStopsAndSessionsBeforeRecordNeverCount() {
        for ending in allEndings {
            for seconds in [0.1, 15, 60] {
                XCTAssertEqual(PictureRefusal.classify(report(ending, after: seconds),
                                                       context: context(quickEnds: 3, appEnding: true)),
                               .undetermined, "\(ending)")
                XCTAssertEqual(PictureRefusal.classify(report(ending, after: seconds, record: false),
                                                       context: context(quickEnds: 3)),
                               .undetermined, "\(ending)")
            }
        }
        // The receiver's own close is never a refusal even when the app's flags were not set yet.
        XCTAssertEqual(PictureRefusal.classify(report(.closedByReceiver, after: 0.1), context: context(quickEnds: 3)),
                       .undetermined)
    }

    /// A failed / timed-out / rejected connection is a network or protocol problem, not the picture.
    func testConnectionFailuresAreNotBlamedOnThePicture() {
        for seconds in [0.0, 0.5, 5, 15, 40] {
            XCTAssertEqual(PictureRefusal.classify(report(.connectionFailed, after: seconds), context: context(quickEnds: 3)),
                           .undetermined)
        }
        XCTAssertFalse(PictureRefusal.isQuickEndWithoutVideo(report(.connectionFailed, after: 0.1)))
        XCTAssertFalse(PictureRefusal.isQuickEndWithoutVideo(report(.closedByReceiver, after: 0.1)))
        XCTAssertFalse(PictureRefusal.isQuickEndWithoutVideo(report(.stillOpen, after: 0.1)))
    }

    /// The iPhone closing its control connection right after RECORD without a TEARDOWN (not observed for a refusal; a
    /// phone leaving Wi-Fi closes normally too) is refused only as the second quick close before any video in this
    /// Connect (the host counts the earlier quick ends without video; other ends in between do not reset the count).
    func testABareCloseIsRefusedOnlyAsTheSecondQuickCloseBeforeAnyVideo() {
        XCTAssertTrue(PictureRefusal.isQuickEndWithoutVideo(report(.phoneClosedConnection, after: 0.2)))
        XCTAssertTrue(PictureRefusal.isQuickEndWithoutVideo(report(.phoneTeardown, after: 5)))
        XCTAssertFalse(PictureRefusal.isQuickEndWithoutVideo(report(.phoneClosedConnection, after: 5.5)))
        XCTAssertEqual(PictureRefusal.classify(report(.phoneClosedConnection, after: 0.2), context: context()),
                       .undetermined)
        XCTAssertEqual(PictureRefusal.classify(report(.phoneClosedConnection, after: 0.2), context: context(quickEnds: 1)),
                       .pictureRefused)
        XCTAssertEqual(PictureRefusal.classify(report(.phoneClosedConnection, after: 6), context: context(quickEnds: 1)),
                       .undetermined)
        XCTAssertEqual(PictureRefusal.classify(report(.phoneClosedConnection, after: 0.2),
                                               context: context(long: 1280, hevc: false, quickEnds: 1)),
                       .undetermined)
    }

    /// The timeouts leave room for a healthy first frame: every logged session delivered it ≤ 1 s after RECORD (debug
    /// builds were slower only before RECORD, in pair-setup). Both limits are well above that.
    func testTheTimeoutsLeaveRoomForAHealthyFirstFrame() {
        let slowestLoggedFirstFrameAfterRecord = 1.0
        XCTAssertGreaterThanOrEqual(PictureRefusal.noVideoTimeoutSeconds, 10 * slowestLoggedFirstFrameAfterRecord)
        XCTAssertGreaterThan(PictureRefusal.quickEndSeconds, slowestLoggedFirstFrameAfterRecord)
        XCTAssertLessThan(PictureRefusal.quickEndSeconds, PictureRefusal.noVideoTimeoutSeconds)
    }

    func testMessageAndLogLine() {
        XCTAssertEqual(PictureRefusal.message(size: PictureSize(width: 3664, height: 2560), requestedHEVC: true),
                       "The iPhone did not send a picture at 3664 × 2560 (H.265). Choose a lower resolution, or H.264; 1280 with H.264 is the most compatible. If the iPhone was showing a prompt, connect again.")
        XCTAssertEqual(PictureRefusal.message(size: PictureSize(width: 3104, height: 2160), requestedHEVC: false),
                       "The iPhone did not send a picture at 3104 × 2160 (H.264). Choose a lower resolution; 1280 is the most compatible. If the iPhone was showing a prompt, connect again.")
        XCTAssertEqual(PictureRefusal.logLine(report(.phoneTeardown, after: 0.04), size: PictureSize(width: 3664, height: 2560),
                                              requestedHEVC: true),
                       "Picture refused by the iPhone: the iPhone sent TEARDOWN 0.0 s after RECORD with no video "
                       + "(asked 3664 × 2560, H.265); stopping without reconnecting — choose a lower resolution in Setup")
        XCTAssertTrue(PictureRefusal.logLine(report(.stillOpen, after: 15), size: PictureSize(width: 3664, height: 2560),
                                             requestedHEVC: false)
                      .hasPrefix("Picture refused by the iPhone: the session stayed open 15.0 s after RECORD with no video"))
    }

    func testMessageInChineseAndLogLineStaysEnglish() {
        AppLocalization.language = .simplifiedChinese
        defer { AppLocalization.language = .english }
        XCTAssertEqual(PictureRefusal.message(size: PictureSize(width: 3664, height: 2560), requestedHEVC: true),
                       "iPhone 没有以 3664 × 2560（H.265）发送画面。请选择较低的分辨率，或改用 H.264；1280 配合 H.264 兼容性最好。如果 iPhone 上当时有提示，请再连接一次。")
        XCTAssertEqual(PictureRefusal.message(size: PictureSize(width: 3104, height: 2160), requestedHEVC: false),
                       "iPhone 没有以 3104 × 2160（H.264）发送画面。请选择较低的分辨率；1280 兼容性最好。如果 iPhone 上当时有提示，请再连接一次。")
        XCTAssertTrue(PictureRefusal.logLine(report(.phoneTeardown, after: 0.04), size: PictureSize(width: 3664, height: 2560),
                                             requestedHEVC: true)
                      .hasPrefix("Picture refused by the iPhone: the iPhone sent TEARDOWN"))
    }
}
