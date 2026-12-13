import Foundation
public import SwiftUI
import Observation
import Synchronization

/// Reads and writes a value in user defaults like `AppStorage`, for any `Codable` value, from anywhere, not only views.
///
/// ```swift
/// @UserStorage("volume") private var volume: Int = 5           // kept as a number, so @AppStorage("volume") shares it
/// @UserStorage("recent") private var recent: [String] = []     // kept as JSON
/// @UserStorage("lastOpened") private var lastOpened: Date?     // nil until written
/// ```
///
/// A view that reads the value redraws when that key changes, whether through this wrapper, `AppStorage` or
/// `UserDefaults` itself, and not when another key changes. Changes made by another process, such as a widget, aren't
/// seen until something in this process writes to user defaults.
@propertyWrapper
public struct UserStorage<Value: Codable & Sendable>: Sendable {

    @ObservedState<UserDefaultsItem<Value>> private var stored: Value

    /// Creates storage for the key that returns the default value until something is stored.
    public init(wrappedValue: Value, _ key: String) {
        _stored = ObservedState(wrappedValue: wrappedValue, UserDefaultsItem.shared(for: key))
    }

    /// Creates storage for the key that returns `nil` until something is stored.
    public init(_ key: String) where Value: ExpressibleByNilLiteral {
        self.init(wrappedValue: nil, key)
    }

    /// The stored value, or the default value when nothing is stored, where setting `nil` removes it. Debug builds stop
    /// on a value of 4 MB or more.
    public var wrappedValue: Value {
        get { stored }
        nonmutating set { stored = newValue }
    }

    /// A binding to the value, for controls such as `TextField` and `Toggle`.
    public var projectedValue: Binding<Value> {
        $stored
    }
}

/// Every key in use, by key and value type, so every wrapper for one shares a single item.
private let userDefaultsItems: Mutex<[[String]: any Sendable]> = Mutex([:])

/// One key in the standard user defaults, keeping property-list values as they are, so `AppStorage` can share the key,
/// and anything else as JSON.
final class UserDefaultsItem<Value: Codable & Sendable>: StorageItem {

    let registrar: ObservationRegistrar = ObservationRegistrar()
    private let key: String
    /// What the key held when last checked, so a change to another key doesn't count as a change to this one.
    private let snapshot: Mutex<NSObject?>

    private init(key: String) {
        self.key = key
        self.snapshot = Mutex(UserDefaults.standard.object(forKey: key) as? NSObject)
        // Posted synchronously, on the writing thread, after every write in this process to any key. The item lives for
        // the rest of the process, so the observer is never removed.
        _ = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.defaultsChanged()
        }
    }

    /// The one item for the key and value type.
    static func shared(for key: String) -> UserDefaultsItem {
        userDefaultsItems.withLock { items in
            let id: [String] = [key, String(reflecting: Value.self)]
            if let existing: UserDefaultsItem = items[id] as? UserDefaultsItem { return existing }
            let created: UserDefaultsItem = UserDefaultsItem(key: key)
            items[id] = created
            return created
        }
    }

    /// The user defaults limit that writing the data would break, or `nil` when it fits under 4 MB.
    static func limitViolation(writing data: Data) -> String? {
        data.count < 4_194_304 ? nil : "UserStorage value is \(data.count) bytes, over the 4 MB user defaults allows."
    }

    func load() -> Value? {
        switch UserDefaults.standard.object(forKey: key) {
        case let value as Value: return value
        case let data as Data: return try? JSONDecoder().decode(Value.self, from: data)
        default: return nil
        }
    }

    func save(_ value: Value?) {
        // An optional `Value` set to `nil` arrives as a value that encodes to "null", which removes the key too.
        guard let value: Value, let data: Data = try? JSONEncoder().encode(value), data != Data("null".utf8) else {
            return UserDefaults.standard.removeObject(forKey: key)
        }
        assert(Self.limitViolation(writing: data) == nil, Self.limitViolation(writing: data) ?? "")
        switch value as Any {
        case is Bool, is Data, is Date, is Double, is Int, is String: UserDefaults.standard.set(value, forKey: key)
        default: UserDefaults.standard.set(data, forKey: key)
        }
    }

    /// Tells readers of this key when the write that posted the notification changed it.
    private func defaultsChanged() {
        let differs: Bool = snapshot.withLock { snapshot in
            let current: NSObject? = UserDefaults.standard.object(forKey: key) as? NSObject
            guard current != snapshot else { return false }
            snapshot = current
            return true
        }
        if differs { changed() }
    }
}
