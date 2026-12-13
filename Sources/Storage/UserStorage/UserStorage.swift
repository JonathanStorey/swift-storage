import Foundation
public import SwiftUI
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

    @ObservedState private var stored: Value

    /// Creates storage for the key that returns the default value until something is stored.
    public init(wrappedValue: Value, _ key: String) {
        _stored = ObservedState(wrappedValue: wrappedValue, id: ["UserDefaults", key, String(reflecting: Value.self)],
                                load: { UserDefaults.standard.object(Value.self, forKey: key) },
                                save: { UserDefaults.standard.set(encoding: $0, forKey: key) },
                                watch: { changed in UserDefaults.addObserver(forKey: key, using: changed) })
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

extension UserDefaults {

    /// The user defaults limit that writing the data would break, or `nil` when it fits under 4 MB.
    static func limitViolation(writing data: Data) -> String? {
        data.count < 4_194_304 ? nil : "UserStorage value is \(data.count) bytes, over the 4 MB user defaults allows."
    }
}

/// What each watched key held when last checked, so a write to another key doesn't count as a change to it.
private let snapshots: Mutex<[String: NSObject]> = Mutex([:])

fileprivate extension UserDefaults {

    /// The value for the key, as stored when it is a property-list value and decoded from JSON otherwise, or `nil` when
    /// nothing is stored or it can't be read as the type.
    func object<Value: Decodable>(_ type: Value.Type, forKey key: String) -> Value? {
        switch object(forKey: key) {
        case let value as Value: return value
        case let data as Data: return try? JSONDecoder().decode(Value.self, from: data)
        default: return nil
        }
    }

    /// Stores a property-list value as it is, so `AppStorage` can share the key, and anything else as JSON, where `nil`
    /// removes the key.
    func set<Value: Encodable>(encoding value: Value?, forKey key: String) {
        // An optional `Value` set to `nil` arrives as a value that encodes to "null", which removes the key too.
        guard let value: Value, let data: Data = try? JSONEncoder().encode(value), data != Data("null".utf8) else {
            return removeObject(forKey: key)
        }
        assert(Self.limitViolation(writing: data) == nil, Self.limitViolation(writing: data) ?? "")
        switch value as Any {
        case is Bool, is Data, is Date, is Double, is Int, is String: set(value, forKey: key)
        default: set(data, forKey: key)
        }
    }

    /// Calls the block after each write in this process that changes the key in the standard user defaults, for as long
    /// as the process runs. It is static because `UserDefaults` isn't `Sendable`, so the observer can't capture an
    /// instance, and reads `standard` afresh instead.
    static func addObserver(forKey key: String, using block: @escaping @Sendable () -> Void) {
        snapshots.withLock { $0[key] = UserDefaults.standard.object(forKey: key) as? NSObject }
        // Posted synchronously, on the writing thread, after every write to any key.
        _ = NotificationCenter.default.addObserver(forName: didChangeNotification, object: nil, queue: nil) { _ in
            let differs: Bool = snapshots.withLock { snapshots in
                let current: NSObject? = UserDefaults.standard.object(forKey: key) as? NSObject
                guard current != snapshots[key] else { return false }
                snapshots[key] = current
                return true
            }
            if differs { block() }
        }
    }
}
