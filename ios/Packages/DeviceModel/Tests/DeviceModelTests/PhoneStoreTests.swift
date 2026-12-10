// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
import ESPBridge
@testable import DeviceModel

/// In-memory storage (the tests never touch UserDefaults or the file system).
final class MemoryStorage: KeyValueStorage {
    var values: [String: Any] = [:]
    func data(forKey key: String) -> Data? { values[key] as? Data }
    func set(_ value: Any?, forKey key: String) {
        if let value { values[key] = value } else { values.removeValue(forKey: key) }
    }
}

final class PhoneStoreTests: XCTestCase {
    private let a = BDAddr(string: "aa:bb:cc:dd:ee:01")!
    private let b = BDAddr(string: "AA:BB:CC:DD:EE:02")!

    func testStartsEmptyAndIgnoresTheOldPhoneAddressKey() {
        let storage = MemoryStorage()
        storage.values["ESP32Bridge.phoneAddress"] = "AA:BB:CC:DD:EE:01"   // the old single-phone setting: not read
        let store = PhoneStore(storage: storage)
        XCTAssertTrue(store.phones.isEmpty)
        XCTAssertNil(store.selected)
        XCTAssertTrue(store.pendingBondDeletions.isEmpty)
    }

    func testAddPersistsAndReloads() {
        let storage = MemoryStorage()
        let store = PhoneStore(storage: storage)
        let date = Date(timeIntervalSince1970: 1_000)
        let phone = store.add(address: a, name: "  Anna’s iPhone ", now: date)
        XCTAssertEqual(phone?.address, "AA:BB:CC:DD:EE:01")
        XCTAssertEqual(phone?.name, "Anna’s iPhone")
        XCTAssertEqual(phone?.addedAt, date)
        store.select(id: phone?.id)

        let reloaded = PhoneStore(storage: storage)
        XCTAssertEqual(reloaded.phones, store.phones)
        XCTAssertEqual(reloaded.selected?.id, phone?.id)
    }

    func testAddingTheSameAddressUpdatesTheNameOnly() {
        let store = PhoneStore(storage: MemoryStorage())
        let first = store.add(address: a, name: "")
        XCTAssertEqual(first?.displayName, "iPhone")
        let second = store.add(address: BDAddr(string: "AABBCCDDEE01")!, name: "Work")
        XCTAssertEqual(store.phones.count, 1)
        XCTAssertEqual(second?.id, first?.id)
        XCTAssertEqual(store.phones.first?.name, "Work")
        _ = store.add(address: a, name: "")   // an empty name keeps the known one
        XCTAssertEqual(store.phones.first?.name, "Work")
    }

    func testRemoveQueuesTheBondDeletionAndClearsTheSelection() {
        let storage = MemoryStorage()
        let store = PhoneStore(storage: storage)
        let phone = store.add(address: a, name: "A")!
        store.add(address: b, name: "B")
        store.select(id: phone.id)
        XCTAssertEqual(store.remove(id: phone.id, deleteBond: true)?.address, a.description)
        XCTAssertNil(store.selected)
        XCTAssertEqual(store.pendingBondDeletions, [a.description])
        XCTAssertEqual(PhoneStore(storage: storage).pendingBondDeletions, [a.description])
        store.bondDeleted(address: a)
        XCTAssertTrue(store.pendingBondDeletions.isEmpty)
    }

    func testAddingAgainCancelsAPendingBondDeletion() {
        let store = PhoneStore(storage: MemoryStorage())
        let phone = store.add(address: a, name: "A")!
        store.remove(id: phone.id, deleteBond: true)
        store.add(address: a, name: "A")
        XCTAssertTrue(store.pendingBondDeletions.isEmpty)
    }

    func testBondDeletedPersistsAndIgnoresUnknownAddresses() {
        let storage = MemoryStorage()
        let store = PhoneStore(storage: storage)
        let first = store.add(address: a, name: "A")!
        let second = store.add(address: b, name: "B")!
        store.remove(id: first.id, deleteBond: true)
        store.remove(id: second.id, deleteBond: true)
        store.bondDeleted(address: BDAddr(string: "AA:BB:CC:DD:EE:99")!)   // not queued: nothing changes
        XCTAssertEqual(store.pendingBondDeletions, [a.description, b.description])
        store.bondDeleted(address: BDAddr(string: "aabbccddee01")!)        // any spelling of the address
        XCTAssertEqual(store.pendingBondDeletions, [b.description])
        XCTAssertEqual(PhoneStore(storage: storage).pendingBondDeletions, [b.description])
    }

    func testBondDeletionsDueSkipTheExcludedAndDropReaddedPhones() {
        let storage = MemoryStorage()
        let store = PhoneStore(storage: storage)
        let first = store.add(address: a, name: "A")!
        let second = store.add(address: b, name: "B")!
        store.remove(id: first.id, deleteBond: true)
        store.remove(id: second.id, deleteBond: true)
        XCTAssertEqual(store.bondDeletionsDue(), [a, b])
        // The session's phone is never returned, but stays queued.
        XCTAssertEqual(store.bondDeletionsDue(excluding: [a]), [b])
        XCTAssertEqual(store.pendingBondDeletions, [a.description, b.description])
        // An entry whose phone is in the list again (e.g. stored data from before `add` dropped it) is dropped for good.
        storage.values[PhoneStore.pendingBondDeletionsKey] = try? JSONEncoder().encode([a.description, b.description])
        let reloaded = PhoneStore(storage: storage)
        storage.values[PhoneStore.phonesKey] = try? JSONEncoder().encode([StoredPhone(address: b.description, name: "B",
                                                                                       addedAt: Date())])
        let withPhone = PhoneStore(storage: storage)
        XCTAssertEqual(reloaded.bondDeletionsDue(), [a, b])
        XCTAssertEqual(withPhone.bondDeletionsDue(), [a])
        XCTAssertEqual(withPhone.pendingBondDeletions, [a.description])
        XCTAssertEqual(PhoneStore(storage: storage).pendingBondDeletions, [a.description])
    }

    func testRemoveWithoutBondDeletion() {
        let store = PhoneStore(storage: MemoryStorage())
        let phone = store.add(address: a, name: "A")!
        store.remove(id: phone.id, deleteBond: false)
        XCTAssertTrue(store.phones.isEmpty)
        XCTAssertTrue(store.pendingBondDeletions.isEmpty)
    }

    func testMarkConnected() {
        let store = PhoneStore(storage: MemoryStorage())
        let phone = store.add(address: a, name: "A")!
        let date = Date(timeIntervalSince1970: 2_000)
        store.markConnected(id: phone.id, at: date)
        XCTAssertEqual(store.phone(id: phone.id)?.lastConnectedAt, date)
        XCTAssertEqual(store.phone(address: a)?.id, phone.id)
    }

    func testCapacityFollowsTheBridgeBondLimit() {
        let store = PhoneStore(storage: MemoryStorage())
        for index in 0..<PhoneStore.maximumPhones {
            XCTAssertNotNil(store.add(address: BDAddr(bytes: [0, 0, 0, 0, 1, UInt8(index)])!, name: ""))
        }
        XCTAssertTrue(store.isFull)
        XCTAssertNil(store.add(address: BDAddr(bytes: [0, 0, 0, 0, 2, 0])!, name: ""))
        // An existing phone can still be "added" again (name update).
        XCTAssertNotNil(store.add(address: BDAddr(bytes: [0, 0, 0, 0, 1, 0])!, name: "x"))
    }

    func testSelectingAnUnknownPhoneIsIgnored() {
        let store = PhoneStore(storage: MemoryStorage())
        store.select(id: UUID())
        XCTAssertNil(store.selectedID)
    }

    func testCorruptStoredDataStartsEmpty() {
        let storage = MemoryStorage()
        storage.values[PhoneStore.phonesKey] = Data("not json".utf8)
        XCTAssertTrue(PhoneStore(storage: storage).phones.isEmpty)
    }
}
