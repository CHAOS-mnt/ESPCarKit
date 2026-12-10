// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition. Our own design. The only
// reference fact used: PlayPort waits 750 ms after closing the session before it starts a new wireless bootstrap when
// the display changes (server/.../CarPlayServer.kt `applyDisplay` L290-305 / `restartWireless` L307-324).
import Foundation

/// Timing of `FastRefitMachine`. Seconds.
public struct FastRefitConfiguration: Equatable, Sendable {
    /// The default `pauseSeconds`: 0.3 s, our own choice (PlayPort waits 750 ms before its new bootstrap, but that
    /// bootstrap reaches its 0x4301 only after a whole new RFCOMM + iAP2 setup; here the 0x4301 follows the pause
    /// directly). If the phone ignores the invitation, the `controlConnectionTimeout` fallback (a full reconnect)
    /// follows, and the app's log line for it names the pause.
    public static let defaultPauseSeconds: Double = 0.3
    /// Between ending the old AirPlay session (receiver stopped: RTSP control connection and streams closed) and
    /// listening again / inviting the phone (`defaultPauseSeconds`). Also lets the main queue drain the old session's
    /// last callbacks (queued within milliseconds of the stop).
    public var pauseSeconds: Double
    /// From the 0x4301 (and, before it, from asking the receiver to listen again) until the phone's RTSP control
    /// connection: then fall back to a full reconnect. Observed on hardware, the RTSP connection arrived about 1 s after
    /// 0x4301; 8 s is about half the app's 15 s "no RTSP control connection" watchdog
    /// (`WirelessBridgeCoordinator.controlConnectionGraceSeconds`). Our own choice.
    public var controlConnectionTimeout: Double
    /// From the RTSP control connection until the first video frame (pair-verify, SETUP, RECORD). Release build:
    /// 0x4301 → first frame < 1 s; a debug build's pair-setup took 3–6 s. Same value as the 15 s watchdog above.
    public var firstFrameTimeout: Double

    public init(pauseSeconds: Double = FastRefitConfiguration.defaultPauseSeconds, controlConnectionTimeout: Double = 8,
                firstFrameTimeout: Double = 15) {
        self.pauseSeconds = max(0, pauseSeconds)
        self.controlConnectionTimeout = max(0, controlConnectionTimeout)
        self.firstFrameTimeout = max(0, firstFrameTimeout)
    }
}

/// Why the fast path gave up (the app then runs the full reconnect once).
public enum FastRefitFallbackReason: Equatable, Sendable, CustomStringConvertible {
    /// Bluetooth / iAP2 cannot carry an invitation (checked before anything is torn down).
    case linkNotUsable(String)
    /// The receiver did not report listening again in time.
    case receiverNotListening(seconds: Int)
    /// The receiver failed (listener error) during the refit.
    case receiverFailed
    /// The 0x4301 could not be sent (the link went away or was not usable any more).
    case invitationNotSent(String)
    /// No RTSP control connection after the invitation.
    case noControlConnection(seconds: Int)
    /// The phone's control connection(s) closed before a video frame arrived.
    case controlConnectionClosed
    /// A control connection arrived but no video frame followed in time.
    case noFirstFrame(seconds: Int)

    public var description: String {
        switch self {
        case .linkNotUsable(let why): return "the Bluetooth link cannot carry an invitation (\(why))"
        case .receiverNotListening(let s): return "the receiver was not listening again after \(s) s"
        case .receiverFailed: return "the receiver failed"
        case .invitationNotSent(let why): return "StartSession could not be sent (\(why))"
        case .noControlConnection(let s): return "no connection after \(s) s"
        case .controlConnectionClosed: return "the iPhone closed its connection before the first video frame"
        case .noFirstFrame(let s): return "no video \(s) s after the iPhone connected"
        }
    }
}

public enum FastRefitStage: Equatable, Sendable, CustomStringConvertible {
    case idle
    /// The old AirPlay session was ended; the pause runs. Video still queued from it is dropped.
    case endingAirPlay
    /// The receiver was asked to listen again with the new display; the invitation follows when it listens.
    case restartingReceiver
    /// 0x4301 sent over the kept iAP2 link; waiting for the phone's RTSP control connection.
    case waitingForControlConnection
    /// The phone connected; waiting for its first video frame.
    case waitingForFirstFrame
    case finished
    /// Gave up; the app runs the full reconnect (exactly once: every later input is ignored).
    case fellBack(FastRefitFallbackReason)
    case cancelled

    public var description: String {
        switch self {
        case .idle: return "idle"
        case .endingAirPlay: return "ending the AirPlay session"
        case .restartingReceiver: return "restarting the receiver"
        case .waitingForControlConnection: return "waiting for the iPhone's RTSP connection"
        case .waitingForFirstFrame: return "waiting for the first video frame"
        case .finished: return "finished"
        case .fellBack(let reason): return "fell back (\(reason))"
        case .cancelled: return "cancelled"
        }
    }
}

/// What the app must do now.
public enum FastRefitAction: Equatable, Sendable {
    /// Stop the receiver (RTSP control connection, streams, listener) — not the bootstrap, not the bridge link.
    case endAirPlaySession
    /// Start the receiver again with the new display (same name, device ID and port); report `receiverListening`.
    case restartReceiver
    /// Send 0x4301 over the kept link; report `invitationSent` or `invitationFailed`.
    case sendInvitation
    /// First video frame of the new session: done. `seconds` since `begin`.
    case finish(seconds: Double)
    /// Give up: run the full reconnect (stop everything, wait, Connect) once.
    case fallBack(FastRefitFallbackReason)
}

/// Fit to Window's fast path as a pure, clock-driven state machine: end only the AirPlay session, pause, listen again
/// with the new display, invite the phone again over the kept iAP2 link, wait for its RTSP connection and first frame;
/// any failure or timeout yields exactly one `fallBack`. Feed it events with a monotonic `now` (seconds), call `tick` at
/// `nextDeadline`, execute the returned actions. One instance per Fit to Window; it never restarts itself.
public struct FastRefitMachine: Equatable, Sendable {
    public let configuration: FastRefitConfiguration
    public private(set) var stage: FastRefitStage = .idle
    public private(set) var startedAt: Double?
    private var stageStartedAt: Double?
    private var deadline: Double?

    public init(configuration: FastRefitConfiguration = FastRefitConfiguration()) {
        self.configuration = configuration
    }

    /// Between `begin` and finish / fallback / cancel.
    public var isActive: Bool {
        switch stage {
        case .endingAirPlay, .restartingReceiver, .waitingForControlConnection, .waitingForFirstFrame: return true
        case .idle, .finished, .fellBack, .cancelled: return false
        }
    }

    /// Video that arrives now belongs to the old session (queued before the receiver stopped; the new session cannot
    /// send any before it has been invited and connected): drop it.
    public var dropsVideo: Bool { stage == .endingAirPlay || stage == .restartingReceiver }

    /// When `tick` must be called next (nil: only on events).
    public var nextDeadline: Double? { isActive ? deadline : nil }

    /// Seconds since `begin` (for the log).
    public func elapsed(now: Double) -> Double { startedAt.map { max(0, now - $0) } ?? 0 }

    /// Fit to Window chosen. `linkProblem`: why the kept link cannot carry an invitation (nil: it can) — then nothing
    /// is torn down by the fast path and the full reconnect runs at once.
    public mutating func begin(now: Double, linkProblem: String?) -> [FastRefitAction] {
        guard stage == .idle else { return [] }
        startedAt = now
        if let linkProblem { return fallBack(.linkNotUsable(linkProblem)) }
        enter(.endingAirPlay, now: now, timeout: configuration.pauseSeconds)
        return [.endAirPlaySession]
    }

    public mutating func tick(now: Double) -> [FastRefitAction] {
        guard isActive, let deadline, now >= deadline else { return [] }
        let waited = Self.whole(now - (stageStartedAt ?? now))
        switch stage {
        case .endingAirPlay:
            enter(.restartingReceiver, now: now, timeout: configuration.controlConnectionTimeout)
            return [.restartReceiver]
        case .restartingReceiver:
            return fallBack(.receiverNotListening(seconds: waited))
        case .waitingForControlConnection:
            return fallBack(.noControlConnection(seconds: waited))
        case .waitingForFirstFrame:
            return fallBack(.noFirstFrame(seconds: waited))
        default:
            return []
        }
    }

    /// The receiver listens again (new display).
    public mutating func receiverListening(now: Double) -> [FastRefitAction] {
        guard stage == .restartingReceiver else { return [] }
        return [.sendInvitation]
    }

    public mutating func invitationSent(now: Double) -> [FastRefitAction] {
        guard stage == .restartingReceiver else { return [] }
        enter(.waitingForControlConnection, now: now, timeout: configuration.controlConnectionTimeout)
        return []
    }

    public mutating func invitationFailed(_ why: String, now: Double) -> [FastRefitAction] {
        guard stage == .restartingReceiver else { return [] }
        return fallBack(.invitationNotSent(why))
    }

    /// An RTSP control connection arrived. Before the receiver was restarted it can only be the old session's (ignored).
    public mutating func controlConnected(now: Double) -> [FastRefitAction] {
        switch stage {
        case .restartingReceiver, .waitingForControlConnection:
            enter(.waitingForFirstFrame, now: now, timeout: configuration.firstFrameTimeout)
        default:
            break
        }
        return []
    }

    /// A control connection closed; `remaining`: control connections still open. The old session's closes (while
    /// ending / restarting) are expected; after the phone connected, losing every connection before video is a failure.
    public mutating func controlClosed(remaining: Int, now: Double) -> [FastRefitAction] {
        guard stage == .waitingForFirstFrame, remaining == 0 else { return [] }
        return fallBack(.controlConnectionClosed)
    }

    /// A video frame of the new session (the app does not report frames while `dropsVideo`).
    public mutating func videoFrame(now: Double) -> [FastRefitAction] {
        switch stage {
        case .waitingForControlConnection, .waitingForFirstFrame:
            let seconds = elapsed(now: now)
            stage = .finished
            deadline = nil
            return [.finish(seconds: seconds)]
        default:
            return []
        }
    }

    public mutating func receiverFailed(now: Double) -> [FastRefitAction] {
        guard isActive else { return [] }
        return fallBack(.receiverFailed)
    }

    /// The user cancelled (or the app went to the background): no further actions; the app stops everything itself.
    /// Returns whether a refit was active.
    @discardableResult
    public mutating func cancel() -> Bool {
        guard isActive else { return false }
        stage = .cancelled
        deadline = nil
        return true
    }

    // MARK: - Private

    private mutating func enter(_ next: FastRefitStage, now: Double, timeout: Double) {
        stage = next
        stageStartedAt = now
        deadline = now + timeout
    }

    private mutating func fallBack(_ reason: FastRefitFallbackReason) -> [FastRefitAction] {
        stage = .fellBack(reason)
        deadline = nil
        return [.fallBack(reason)]
    }

    static func whole(_ seconds: Double) -> Int { max(0, Int(seconds.rounded())) }
}
