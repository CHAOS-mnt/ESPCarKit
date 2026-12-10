import os

/// ESPCarKit addition (not from upstream TDS Car Kit).
/// Sends the app's activity-log lines to the device's unified log with a stable tag, so they can be
/// followed without a Mac: `scripts/log-ios.sh` (`idevicesyslog -u <udid> -p ESPCarKit -m ESPCK`).
/// Upstream used `NSLog("[TDSCarKit] %@", message)` for the same lines.
enum DeviceLog {
    static let tag = "ESPCK"
    private static let logger = Logger(subsystem: "io.github.chaos-mnt.espcarkit", category: "app")
    private static let bridgePrefix = "ESP32: "

    /// ESP32Transport's lines ("ESP32: …") are routed through `DiagnosticLog` (module BRIDGE) so they also
    /// appear on the bridge debug screen; `DiagnosticLog` writes them to the device log itself.
    static func note(_ message: String) {
        if message.hasPrefix(bridgePrefix) {
            DiagnosticLog.shared.append(.bridge, String(message.dropFirst(bridgePrefix.count)))
        } else {
            write(message)
        }
    }

    /// Device log only.
    static func write(_ message: String) {
        logger.notice("\(tag, privacy: .public) \(message, privacy: .public)")
    }
}
