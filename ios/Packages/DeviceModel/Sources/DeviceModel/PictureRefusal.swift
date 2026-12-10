// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition.
//
// "The iPhone refused this picture" (docs/IOS_ARCHITECTURE.md §9b.7). Observed on hardware (release build),
// the iPhone accepted RECORD for a 3664 × 2560 display and then either sent a session TEARDOWN at once without a single
// video frame (H.265; the app's automatic recovery re-invited it again and again) or kept the session up without
// video (H.264, 34 s). This file is the pure decision: `NativeReceiver` reports the facts of a session that reached
// RECORD (`RecordedSessionReport`), `ReceiverViewController` adds what the app knows (`PictureRefusalContext`) and stops
// the whole session with a message instead of letting the recovery re-invite the phone when `classify` says
// `.pictureRefused`. UIKit-free so it is tested on Linux.
import Foundation
import AppLocalization

/// How an AirPlay session that reached RECORD ended, as `NativeReceiver` saw it (or that it is still open).
public enum RecordedSessionEnding: String, Equatable, Sendable {
    /// The iPhone sent a session TEARDOWN (no `streams` in the body: the whole media session, not one stream).
    case phoneTeardown
    /// The iPhone closed the RTSP control connection (end of stream, no error) without a session TEARDOWN first.
    case phoneClosedConnection
    /// The control connection failed, timed out (TCP keepalive, the receiver's watchdog) or was rejected by the
    /// receiver — a network or protocol problem, never blamed on the picture.
    case connectionFailed
    /// This app closed it (Disconnect, backgrounding, Fit to Window, any receiver stop or restart).
    case closedByReceiver
    /// Still open: the no-video check after RECORD (`PictureRefusal.noVideoTimeoutSeconds`).
    case stillOpen
}

/// The facts of one RTSP control session after its latest RECORD (from `NativeReceiver`).
public struct RecordedSessionReport: Equatable, Sendable {
    public var recordAccepted: Bool
    /// Video access units the session delivered since that RECORD (parameter-set-only units count too).
    public var videoAccessUnitsSinceRecord: Int
    public var secondsSinceRecord: Double
    public var ending: RecordedSessionEnding

    public init(recordAccepted: Bool, videoAccessUnitsSinceRecord: Int, secondsSinceRecord: Double,
                ending: RecordedSessionEnding) {
        self.recordAccepted = recordAccepted
        self.videoAccessUnitsSinceRecord = videoAccessUnitsSinceRecord
        self.secondsSinceRecord = secondsSinceRecord
        self.ending = ending
    }
}

/// What the app knows about the running Connect when a report arrives (from `ReceiverViewController`).
public struct PictureRefusalContext: Equatable, Sendable {
    /// The Resolution tier of this Connect (`PictureSettings.longSide`).
    public var longSide: Int
    /// H.265 was requested (`/info` `hevcInfo`): chosen in Setup and decodable on this iPad.
    public var requestedHEVC: Bool
    /// Video arrived earlier in this Connect (any AirPlay session of it).
    public var videoEarlierInConnect: Bool
    /// Quick phone-initiated ends without video earlier in this Connect (`PictureRefusal.isQuickEndWithoutVideo`).
    public var earlierQuickEndsWithoutVideo: Int
    /// The app is ending or has ended the session itself: Disconnect / Cancel (the receiver no longer runs), the app
    /// in the background, Fit to Window's fast path or its full reconnect.
    public var appEndingSession: Bool

    public init(longSide: Int, requestedHEVC: Bool, videoEarlierInConnect: Bool, earlierQuickEndsWithoutVideo: Int,
                appEndingSession: Bool) {
        self.longSide = longSide
        self.requestedHEVC = requestedHEVC
        self.videoEarlierInConnect = videoEarlierInConnect
        self.earlierQuickEndsWithoutVideo = earlierQuickEndsWithoutVideo
        self.appEndingSession = appEndingSession
    }
}

public enum PictureRefusalVerdict: Equatable, Sendable {
    /// The iPhone did not send a picture at the requested size / codec: stop, say so, do not re-invite.
    case pictureRefused
    /// Video was seen: whatever ended the session, it was not a refusal of the picture.
    case normalEnd
    /// Nothing can be said about the picture (network, the baseline picture, the app's own stop, too early or too late):
    /// the usual handling (automatic recovery) applies.
    case undetermined
}

public enum PictureRefusal {
    /// A phone-initiated end this soon after RECORD with no video is "right after RECORD". On the device the refusing
    /// TEARDOWN came within the same second as RECORD; every logged healthy session delivered its first frame ≤ 1 s
    /// after RECORD. Our own choice ("a few seconds").
    public static let quickEndSeconds: Double = 5
    /// RECORD accepted, the control connection still open, and not a single video access unit for this long: the
    /// iPhone does not send this picture. Every logged session delivered its first frame ≤ 1 s after RECORD, in debug
    /// and release builds: the pair-setup that made debug builds slow (6–7 s from 0x4301 to the first frame,
    /// observed on hardware) lies before RECORD. The H.264 refusal sent nothing in 34 s. Our own choice,
    /// a wide margin for an unusually slow first frame (e.g. a prompt on the phone).
    public static let noVideoTimeoutSeconds: Double = 15

    /// Only a picture beyond `PictureSettings.baseline` can be blamed: a Resolution tier other than the baseline's
    /// (1280; aspect and frame rate do not count) or H.265. The default (`PictureSettings.standard`, 1920 and H.265) is
    /// beyond it, so it can be blamed too. With the baseline picture a failing session is always left to the usual
    /// recovery, so a flaky network is never reported as a refused picture.
    public static func isSuspect(longSide: Int, requestedHEVC: Bool) -> Bool {
        longSide != PictureSettings.baseline.longSide || requestedHEVC
    }

    /// The iPhone itself ended the session (session TEARDOWN or closing the control connection) within
    /// `quickEndSeconds` of RECORD with no video since — the observed refusal pattern, whatever the settings.
    public static func isQuickEndWithoutVideo(_ report: RecordedSessionReport) -> Bool {
        report.recordAccepted && report.videoAccessUnitsSinceRecord == 0
            && (report.ending == .phoneTeardown || report.ending == .phoneClosedConnection)
            && report.secondsSinceRecord <= quickEndSeconds
    }

    /// The decision, conservative by construction:
    /// - never while the app itself ends the session, before RECORD, or after any video in this Connect;
    /// - never for a network / protocol failure or the receiver's own close;
    /// - never with the baseline picture (`isSuspect`);
    /// - a session TEARDOWN from the iPhone within `quickEndSeconds` of RECORD without video: refused at once (one
    ///   occurrence; the device pattern);
    /// - the iPhone closing the control connection that quickly without a TEARDOWN: refused only when it is the second
    ///   quick close before any video in this Connect (`earlierQuickEndsWithoutVideo` ≥ 1: an earlier quick end without
    ///   video that the app did not cause; other ends in between do not reset it, video ends the check). A bare close was
    ///   not observed for a refusal, and a phone leaving Wi-Fi also closes its connection normally;
    /// - still open after RECORD without any video for the full `noVideoTimeoutSeconds`: refused.
    public static func classify(_ report: RecordedSessionReport, context: PictureRefusalContext) -> PictureRefusalVerdict {
        guard !context.appEndingSession, report.recordAccepted else { return .undetermined }
        if report.videoAccessUnitsSinceRecord > 0 || context.videoEarlierInConnect { return .normalEnd }
        guard isSuspect(longSide: context.longSide, requestedHEVC: context.requestedHEVC) else { return .undetermined }
        switch report.ending {
        case .connectionFailed, .closedByReceiver:
            return .undetermined
        case .stillOpen:
            return report.secondsSinceRecord >= noVideoTimeoutSeconds ? .pictureRefused : .undetermined
        case .phoneTeardown:
            return isQuickEndWithoutVideo(report) ? .pictureRefused : .undetermined
        case .phoneClosedConnection:
            return isQuickEndWithoutVideo(report) && context.earlierQuickEndsWithoutVideo >= 1
                ? .pictureRefused : .undetermined
        }
    }

    /// The text shown on the Setup tab (and the phone's card): what was asked for and what to change. The codec named
    /// is the one requested (nothing arrived to tell otherwise). Interface language; `logLine` stays English.
    public static func message(size: PictureSize, requestedHEVC: Bool) -> String {
        requestedHEVC
            ? L("The iPhone did not send a picture at \(size) (H.265). Choose a lower resolution, or H.264; 1280 with H.264 is the most compatible. If the iPhone was showing a prompt, connect again.",
                "iPhone 没有以 \(size)（H.265）发送画面。请选择较低的分辨率，或改用 H.264；1280 配合 H.264 兼容性最好。如果 iPhone 上当时有提示，请再连接一次。")
            : L("The iPhone did not send a picture at \(size) (H.264). Choose a lower resolution; 1280 is the most compatible. If the iPhone was showing a prompt, connect again.",
                "iPhone 没有以 \(size)（H.264）发送画面。请选择较低的分辨率；1280 兼容性最好。如果 iPhone 上当时有提示，请再连接一次。")
    }

    /// The one diagnostic line for a refusal.
    public static func logLine(_ report: RecordedSessionReport, size: PictureSize, requestedHEVC: Bool) -> String {
        let what: String
        switch report.ending {
        case .phoneTeardown: what = "the iPhone sent TEARDOWN"
        case .phoneClosedConnection: what = "the iPhone closed the RTSP control connection (again)"
        case .stillOpen: what = "the session stayed open"
        case .connectionFailed: what = "the connection failed"
        case .closedByReceiver: what = "the receiver closed the session"
        }
        return "Picture refused by the iPhone: \(what) " + String(format: "%.1f s", report.secondsSinceRecord)
            + " after RECORD with no video (asked \(size), \(requestedHEVC ? "H.265" : "H.264")); "
            + "stopping without reconnecting — choose a lower resolution in Setup"
    }
}
