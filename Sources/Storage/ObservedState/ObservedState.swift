import Combine
import Foundation
import Observation
import SwiftUI

/// Reads and writes a stored value through the closures it is given, like `Binding(get:set:)`, and makes every reader,
/// such as a view's body, depend on it through Observation, so it works the same in views, models, tests and plain
/// functions without being a `DynamicProperty`.
///
/// With only `get` and `set` it is complete for a value that changes only through it and its copies. When the value
/// can change elsewhere, including through another wrapper for the same value, since each wrapper tracks its own
/// readers, call `watch` once, right after creating it, with what reports those changes. The watch lives as long as
/// the last copy of the wrapper, so a view that SwiftUI rebuilds never piles them up.
///
/// A public wrapper holds one and forwards to it, since the compiler takes `wrappedValue` only from inside the
/// wrapper's own braces:
///
/// ```swift
/// @ObservedState private var stored: Value
///
/// public var wrappedValue: Value {
///     get { stored }
///     nonmutating set { stored = newValue }
/// }
/// ```
@propertyWrapper
struct ObservedState<Value: Sendable>: Observable, Sendable {

    private let load: @Sendable () -> Value
    /// A struct around a shared reference, so every copy of the wrapper tracks the same readers.
    private let registrar: ObservationRegistrar = ObservationRegistrar()
    private let save: @Sendable (Value) -> Void
    /// Stops the watch when the last copy of the wrapper goes away. `AnyCancellable` isn't marked `Sendable`, but this
    /// is only written by `watch`, which is `mutating` and so has the copy to itself, and is never read.
    nonisolated(unsafe) private var observer: AnyCancellable?

    /// Creates a wrapper for the value that `get` reads and `set` writes.
    init(get: @escaping @Sendable () -> Value, set: @escaping @Sendable (Value) -> Void) {
        self.load = get
        self.save = set
    }

    /// Tells every reader whenever the publisher publishes, for a value that can change outside this wrapper.
    mutating func watch<Changes: Publisher>(_ changes: Changes) where Changes.Failure == Never {
        // A copy without the observer, so the observer doesn't keep itself alive.
        let state: ObservedState = self
        observer = changes.sink { _ in state.changed() }
    }

    /// Tells every reader whenever the notification is posted, for a value that can change outside this wrapper.
    mutating func watch(_ name: Notification.Name, object: AnyObject? = nil) {
        watch(NotificationCenter.default.publisher(for: name, object: object))
    }

    /// The stored value. Reading it makes the reader depend on it, and setting it tells every reader.
    var wrappedValue: Value {
        get {
            registrar.access(self, keyPath: \.wrappedValue)
            return load()
        }
        nonmutating set {
            registrar.withMutation(of: self, keyPath: \.wrappedValue) { save(newValue) }
        }
    }

    /// A binding to the value, for controls such as `TextField` and `Toggle`.
    var projectedValue: Binding<Value> {
        Binding(get: { wrappedValue }, set: { wrappedValue = $0 })
    }

    /// Tells every reader that the value changed outside this wrapper.
    private func changed() {
        registrar.withMutation(of: self, keyPath: \.wrappedValue) {}
    }
}
