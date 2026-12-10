// SPDX-License-Identifier: GPL-3.0-or-later
// ESPCarKit addition.
//
// The iPhones the user added on the Display tab (one card each); the list starts empty.
// Persisted as JSON through `KeyValueStorage` (UserDefaults in the app, a dictionary in the tests).
//
// The store only remembers phones; it never talks to the bridge. The app passes the selected phone's address to the
// bridge transport when the user taps Connect (`WirelessBridgeCoordinator.selectPhone`), and deletes a removed phone's
// Bluetooth bond on the bridge from `pendingBondDeletions` (kept here so a deletion requested while the bridge is not
// reachable is done on the next connection).
import Foundation
import ESPBridge

/// Minimal key-value persistence (UserDefaults conforms in the app).
public protocol KeyValueStorage: AnyObject {
    func data(forKey key: String) -> Data?
    func set(_ value: Any?, forKey key: String)
}

/// One added iPhone.
public struct StoredPhone: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    /// Bluetooth address, upper case `AA:BB:CC:DD:EE:FF` (`BDAddr.description`).
    public var address: String
    /// The name from the scan (Bluetooth name), or what the user typed; may be empty.
    public var name: String
    public var addedAt: Date
    /// When CarPlay last started with this phone (nil: never).
    public var lastConnectedAt: Date?

    public init(id: UUID = UUID(), address: String, name: String, addedAt: Date, lastConnectedAt: Date? = nil) {
        self.id = id
        self.address = address
        self.name = name
        self.addedAt = addedAt
        self.lastConnectedAt = lastConnectedAt
    }

    /// The card title: the name, or "iPhone" when none is known.
    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "iPhone" : trimmed
    }

    public var bdAddr: BDAddr? { BDAddr(string: address) }
}

public final class PhoneStore {
    /// The bridge firmware keeps at most 16 Bluetooth link keys (ESPCarKit-bridge `docs/BLUETOOTH_PROFILE.md` §3,
    /// `NVM_NUM_LINK_KEYS = 16`); bonds of other devices (e.g. a PC) count too. The app allows no more phones than that.
    public static let maximumPhones = 16

    public static let phonesKey = "Devices.phones.v1"
    public static let selectedKey = "Devices.selectedPhone.v1"
    public static let pendingBondDeletionsKey = "Devices.pendingBondDeletions.v1"

    private let storage: KeyValueStorage
    public private(set) var phones: [StoredPhone] = []
    public private(set) var selectedID: UUID?
    /// Addresses whose bridge bond still has to be deleted (the user deleted the phone while the bridge was not reachable).
    public private(set) var pendingBondDeletions: [String] = []

    public init(storage: KeyValueStorage) {
        self.storage = storage
        let decoder = JSONDecoder()
        if let data = storage.data(forKey: Self.phonesKey),
           let decoded = try? decoder.decode([StoredPhone].self, from: data) {
            phones = decoded.filter { BDAddr(string: $0.address) != nil }
        }
        if let data = storage.data(forKey: Self.selectedKey), let id = try? decoder.decode(UUID.self, from: data),
           phones.contains(where: { $0.id == id }) {
            selectedID = id
        }
        if let data = storage.data(forKey: Self.pendingBondDeletionsKey),
           let decoded = try? decoder.decode([String].self, from: data) {
            pendingBondDeletions = decoded.filter { BDAddr(string: $0) != nil }
        }
    }

    public var selected: StoredPhone? { selectedID.flatMap(phone(id:)) }

    public var isFull: Bool { phones.count >= Self.maximumPhones }

    public func phone(id: UUID) -> StoredPhone? { phones.first { $0.id == id } }

    public func phone(address: BDAddr) -> StoredPhone? {
        phones.first { BDAddr(string: $0.address) == address }
    }

    /// Adds a phone, or returns the existing one for the same address (its name is updated when a non-empty one is
    /// given). A pending bond deletion for the address is dropped: the phone is wanted again. nil when the list is full.
    @discardableResult
    public func add(address: BDAddr, name: String, now: Date = Date()) -> StoredPhone? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingBondDeletions.removeAll { BDAddr(string: $0) == address }
        defer { save() }
        if let index = phones.firstIndex(where: { BDAddr(string: $0.address) == address }) {
            if !trimmed.isEmpty { phones[index].name = trimmed }
            return phones[index]
        }
        guard !isFull else { return nil }
        let phone = StoredPhone(address: address.description, name: trimmed, addedAt: now)
        phones.append(phone)
        return phone
    }

    /// Removes the phone. `deleteBond`: remember its address until the bridge bond is deleted (`bondDeleted`).
    @discardableResult
    public func remove(id: UUID, deleteBond: Bool) -> StoredPhone? {
        guard let index = phones.firstIndex(where: { $0.id == id }) else { return nil }
        let phone = phones.remove(at: index)
        if selectedID == id { selectedID = nil }
        if deleteBond, !pendingBondDeletions.contains(phone.address) { pendingBondDeletions.append(phone.address) }
        save()
        return phone
    }

    public func select(id: UUID?) {
        guard id == nil || phones.contains(where: { $0.id == id }) else { return }
        selectedID = id
        save()
    }

    public func markConnected(id: UUID, at date: Date = Date()) {
        guard let index = phones.firstIndex(where: { $0.id == id }) else { return }
        phones[index].lastConnectedAt = date
        save()
    }

    /// The bond of `address` was deleted on the bridge (or it had none): nothing left to do for it.
    public func bondDeleted(address: BDAddr) {
        let before = pendingBondDeletions.count
        pendingBondDeletions.removeAll { BDAddr(string: $0) == address }
        if pendingBondDeletions.count != before { save() }
    }

    /// The queued bond deletions to run now (the coordinator calls this when the bridge link is ready). An entry whose
    /// phone is in the list again (re-added meanwhile) is dropped for good — the phone is wanted, its bond must stay.
    /// `excluding` (e.g. the phone of the running session) are kept queued but not returned.
    public func bondDeletionsDue(excluding excluded: Set<BDAddr> = []) -> [BDAddr] {
        let before = pendingBondDeletions.count
        pendingBondDeletions.removeAll { entry in BDAddr(string: entry).map { phone(address: $0) != nil } ?? true }
        if pendingBondDeletions.count != before { save() }
        return pendingBondDeletions.compactMap(BDAddr.init(string:)).filter { !excluded.contains($0) }
    }

    private func save() {
        let encoder = JSONEncoder()
        storage.set(try? encoder.encode(phones), forKey: Self.phonesKey)
        storage.set(selectedID.flatMap { try? encoder.encode($0) }, forKey: Self.selectedKey)
        storage.set(try? encoder.encode(pendingBondDeletions), forKey: Self.pendingBondDeletionsKey)
    }
}

#if canImport(Darwin)
extension UserDefaults: KeyValueStorage {}
#endif
