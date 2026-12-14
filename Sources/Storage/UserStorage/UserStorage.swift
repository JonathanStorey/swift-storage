import Combine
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

    @RefreshableBinding private var stored: Value

    /// Creates storage for the key that returns the default value until something is stored, where changes from
    /// outside and through `$` animate when an animation is given.
    public init(wrappedValue: Value, _ key: String, animation: Animation? = nil) {
        _stored = RefreshableBinding(get: { UserDefaults.standard.object(Value.self, forKey: key) ?? wrappedValue },
                                    set: { UserDefaults.standard.set(encoding: $0, forKey: key) }, animation: animation)
        _stored.refresh(on: UserDefaults.changes(forKey: key))
    }

    /// Creates storage for the key that returns `nil` until something is stored.
    public init(_ key: String, animation: Animation? = nil) where Value: ExpressibleByNilLiteral {
        self.init(wrappedValue: nil, key, animation: animation)
    }

    /// The stored value, or the default value when nothing is stored, where setting `nil` removes it. Debug builds stop
    /// on a value of 4 MB or more.
    public var wrappedValue: Value {
        get { stored }
        nonmutating set { withLock { $0 = newValue } }
    }

    /// A binding to the value, for controls such as `TextField` and `Toggle`.
    public var projectedValue: Binding<Value> {
        $stored
    }

    /// Changes the value in place while no other `withLock` from any `UserStorage` in the process can slip in between,
    /// such as `_recent.withLock { $0.append(item) }`. The body must not call `withLock` on any `UserStorage`.
    public func withLock<Result, Failure: Error>(
        _ body: (inout Value) throws(Failure) -> sending Result
    ) throws(Failure) -> sending Result {
        // Every wrapper for a key has its own cache, so one lock for the process makes their changes atomic together.
        // A write empties the other wrappers' caches synchronously, through `UserDefaults.didChangeNotification`,
        // before the lock is released, so the next body always starts from the stored value.
        try userDefaultsWriting.withLock { _ throws(Failure) -> sending Result in try _stored.withLock(body) }
    }
}

/// Held by `UserStorage.withLock`, so changes in place through separate wrappers of the same key don't lose each other.
private let userDefaultsWriting: Mutex<Void> = Mutex(())

extension UserDefaults {

    /// The user defaults limit that writing the data would break, or `nil` when it fits under 4 MB.
    static func limitViolation(writing data: Data) -> String? {
        data.count < 4_194_304 ? nil : "UserStorage value is \(data.count) bytes, over the 4 MB user defaults allows."
    }
}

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

    /// Publishes what the key in the standard user defaults holds after each write in this process that changes it.
    /// It is static because `UserDefaults` isn't `Sendable`, so it reads `standard` afresh instead of capturing an
    /// instance.
    static func changes(forKey key: String) -> some Publisher<NSObject?, Never> {
        // Posted synchronously, on the writing thread, after every write to any key. Comparing with what the key held
        // before keeps writes to other keys from counting.
        NotificationCenter.default.publisher(for: didChangeNotification)
            .map { _ in UserDefaults.standard.object(forKey: key) as? NSObject }
            .prepend(UserDefaults.standard.object(forKey: key) as? NSObject)
            .removeDuplicates()
            .dropFirst()
    }
}
