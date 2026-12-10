import Foundation
import Darwin
import AppLocalization   // ESPCarKit: interface language (validation messages)

struct ReceiverConfiguration {
    /// ESPCarKit: the advertised name (Bonjour `_airplay._tcp`, `/info` `name`, iAP2 identification) of a fresh
    /// install until the user saves another in Setup; "TDS Car Kit" (upstream's default) until 2026-12-09. A name saved
    /// before (UserDefaults `receiverName`) is kept as it is.
    static let defaultName = "ESPCarKit"
    var name = Self.defaultName
    // ESPCarKit: `discoveryType` (`_tds-carkit._tcp.`) and `wifiChannel` removed 2026-12-08; only the removed
    // iPhone-only modes / BLE bootstrap read them (the ESP32 bridge path sends channel 0, WirelessBridgeCoordinator).
    var address: String
    var ssid: String
    var password: String
    var port: UInt16 = 7000
    var width = 1280
    var height = 720
    /// ESPCarKit, picture options (Setup tab, docs/IOS_ARCHITECTURE.md §9b): `maxFPS` of the `/info` display and
    /// whether H.265 is offered (`/info` `hevcInfo`, SETUP `enabledFeatures` "hevc"). Connect sets both from the Setup
    /// tab (`configureDisplay`); the initial values here are what upstream sent.
    var maxFPS = 30
    var requestHEVC = false
    var audioEnabled = true
    /// ESPCarKit: default false, left-hand drive (2026-12-10; upstream: true). Connect sets it from the Setup tab.
    var rightHandDrive = false
    let deviceID: String

    static func localIPv4Addresses() -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var result: [String] = []
        var current = first
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  entry.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  entry.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let value = String(cString: host)
                if String(cString: entry.pointee.ifa_name) == "en0" { result.insert(value, at: 0) }
                else { result.append(value) }
            }
        }
        return result
    }
    /// Personal Hotspot exposes an active bridge interface; never infer it from
    /// a cellular address or a hard-coded 172.20.10.x subnet.
    static func personalHotspotAddress() -> String? {
        #if targetEnvironment(macCatalyst) || os(macOS)
        return nil
        #else
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return nil }
        defer { freeifaddrs(first) }
        var current = first
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            guard String(cString: entry.pointee.ifa_name).hasPrefix("bridge"),
                  entry.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                return String(cString: host)
            }
        }
        return nil
        #endif
    }
    static func persistentDeviceID() -> String {
        if let existing = UserDefaults.standard.string(forKey: "receiverDeviceID") { return existing }
        var random = [UInt8](repeating: 0, count: 6)
        _ = SecRandomCopyBytes(kSecRandomDefault, random.count, &random)
        random[0] = (random[0] | 2) & 0xfe
        let value = random.map { String(format: "%02X", $0) }.joined(separator: ":")
        UserDefaults.standard.set(value, forKey: "receiverDeviceID")
        return value
    }
    func validate() throws {
        var parsed = in_addr()
        guard inet_pton(AF_INET, address, &parsed) == 1 else {
            throw ConfigurationError("Choose a receiver with a valid IPv4 address.", "请选择具有有效 IPv4 地址的接收端。")
        }
        if !Self.localIPv4Addresses().contains(address) {
            throw ConfigurationError("Enter a valid IPv4 address for this device.", "请为此设备输入有效的 IPv4 地址。")
        }
        guard !ssid.isEmpty, ssid.utf8.count <= 32 else {
            throw ssid.isEmpty
                ? ConfigurationError("Enter the Wi-Fi network name before starting.", "开始前请输入 Wi-Fi 网络名称。")
                : ConfigurationError("Wi-Fi network names cannot exceed 32 UTF-8 bytes.", "Wi-Fi 网络名称不能超过 32 个 UTF-8 字节。")
        }
        guard password.isEmpty || (8...63).contains(password.utf8.count) else {
            throw ConfigurationError("Enter an 8–63-byte Wi-Fi password, or leave it empty for an open network.",
                                     "请输入 8–63 字节的 Wi-Fi 密码；如果网络是开放的，请留空。")
        }
    }
}
import Security

// ESPCarKit: `password` is the Setup Wi-Fi password; the synthesized description / reflection would print it.
// Nothing logs this struct today; this keeps it that way.
extension ReceiverConfiguration: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var customMirror: Mirror {
        Mirror(self, children: ["name": name, "address": address, "ssid": ssid,
                                "password": password.isEmpty ? "<none>" : "<redacted>", "port": port, "width": width,
                                "height": height, "maxFPS": maxFPS, "requestHEVC": requestHEVC, "audioEnabled": audioEnabled, "rightHandDrive": rightHandDrive,
                                "deviceID": deviceID], displayStyle: .struct)
    }
    var description: String {
        "ReceiverConfiguration(name: \"\(name)\", address: \(address):\(port), ssid: \"\(ssid)\", password: "
            + (password.isEmpty ? "<none>" : "<redacted>") + ", \(width)x\(height)@\(maxFPS)\(requestHEVC ? ", HEVC offered" : ""))"
    }
    var debugDescription: String { description }
}

/// ESPCarKit: `message` is English (the log line); `errorDescription` is in the interface language (shown).
struct ConfigurationError: LocalizedError {
    let message: String
    let chineseMessage: String
    init(_ message: String, _ chineseMessage: String) {
        self.message = message
        self.chineseMessage = chineseMessage
    }
    var errorDescription: String? { L(message, chineseMessage) }
}
