import Foundation
import Observation
import Testing
@testable import Storage

private struct Point: Codable, Equatable, Sendable {
    var x: Int
    var y: Int
}

@Observable
private final class Settings {
    @ObservationIgnored @UserStorage("StorageTests.Settings.volume") var volume: Int = 5
}

@Suite(.serialized) struct UserStorageTests {

    @Test func wrappedValueIsDefaultWhenNothingIsStored() {
        #expect(UserStorage(wrappedValue: 3, UUID().uuidString).wrappedValue == 3)
    }

    @Test func initWithoutDefaultStartsNil() {
        #expect(UserStorage<String?>(UUID().uuidString).wrappedValue == nil)
    }

    @Test func codableValueRoundTripsAsJSON() {
        let key: String = UUID().uuidString
        let storage: UserStorage<Point> = UserStorage(wrappedValue: Point(x: 0, y: 0), key)
        storage.wrappedValue = Point(x: 1, y: 2)
        #expect(storage.wrappedValue == Point(x: 1, y: 2))
        #expect(UserDefaults.standard.object(forKey: key) is Data)
        UserDefaults.standard.removeObject(forKey: key)
    }

    @Test func propertyListValueIsStoredAsIsSoAppStorageCanShareIt() {
        let key: String = UUID().uuidString
        UserStorage(wrappedValue: 0, key).wrappedValue = 7
        #expect(UserDefaults.standard.integer(forKey: key) == 7)
        UserDefaults.standard.set(9, forKey: key)
        #expect(UserStorage(wrappedValue: 0, key).wrappedValue == 9)
        UserDefaults.standard.removeObject(forKey: key)
    }

    @Test func settingNilRemovesTheKey() {
        let key: String = UUID().uuidString
        let storage: UserStorage<Int?> = UserStorage(key)
        storage.wrappedValue = 4
        storage.wrappedValue = nil
        #expect(UserDefaults.standard.object(forKey: key) == nil)
        #expect(storage.wrappedValue == nil)
    }

    @Test func limitViolationAllowsValuesUnder4MB() {
        #expect(UserDefaults.limitViolation(writing: Data(count: 4_194_303)) == nil)
    }

    @Test func limitViolationCatches4MB() {
        #expect(UserDefaults.limitViolation(writing: Data(count: 4_194_304)) != nil)
    }

    @Test func writeThroughOneWrapperNotifiesAnother() async {
        let key: String = UUID().uuidString
        let reader: UserStorage<Int?> = UserStorage(key)
        let writer: UserStorage<Int?> = UserStorage(key)
        await confirmation { changed in
            withObservationTracking({ _ = reader.wrappedValue }, onChange: { changed() })
            writer.wrappedValue = 1
        }
        #expect(reader.wrappedValue == 1)
        writer.wrappedValue = nil
    }

    @Test func withLockKeepsConcurrentChangesAcrossWrappers() async {
        let key: String = UUID().uuidString
        let first: UserStorage<Int> = UserStorage(wrappedValue: 0, key)
        let second: UserStorage<Int> = UserStorage(wrappedValue: 0, key)
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<100 {
                let storage: UserStorage<Int> = index.isMultiple(of: 2) ? first : second
                group.addTask { storage.withLock { $0 += 1 } }
            }
        }
        #expect(first.wrappedValue == 100)
        #expect(second.wrappedValue == 100)
        UserDefaults.standard.removeObject(forKey: key)
    }

    @Test func writeThroughUserDefaultsNotifies() async {
        let key: String = UUID().uuidString
        let reader: UserStorage<Int?> = UserStorage(key)
        await confirmation { changed in
            withObservationTracking({ _ = reader.wrappedValue }, onChange: { changed() })
            UserDefaults.standard.set(2, forKey: key)
        }
        #expect(reader.wrappedValue == 2)
        UserDefaults.standard.removeObject(forKey: key)
    }

    @Test func writeToAnotherKeyDoesNotNotify() async {
        let key: String = UUID().uuidString
        let other: String = UUID().uuidString
        let reader: UserStorage<Int?> = UserStorage(key)
        await confirmation(expectedCount: 0) { changed in
            withObservationTracking({ _ = reader.wrappedValue }, onChange: { changed() })
            UserDefaults.standard.set(3, forKey: other)
        }
        UserDefaults.standard.removeObject(forKey: other)
    }

    @Test func observableClassUpdatesThroughWrapper() async {
        let settings: Settings = Settings()
        await confirmation { changed in
            withObservationTracking({ _ = settings.volume }, onChange: { changed() })
            UserDefaults.standard.set(9, forKey: "StorageTests.Settings.volume")
        }
        #expect(settings.volume == 9)
        UserDefaults.standard.removeObject(forKey: "StorageTests.Settings.volume")
    }
}
