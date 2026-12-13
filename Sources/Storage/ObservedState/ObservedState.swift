import Observation
import SwiftUI
import Synchronization

/// Reads and writes a stored value through the closures it is given, like `Binding(get:set:)`, and makes every reader,
/// such as a view's body, depend on it through Observation, so it works the same in views, models, tests and plain
/// functions without being a `DynamicProperty`.
///
/// Every wrapper with the same `id` shares one registrar, so a write through any of them reaches every reader of any of
/// them. `watch` runs once, for the first wrapper with an `id`, to call `changed` whenever the value changes outside
/// these wrappers.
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

    private let defaultValue: Value
    private let load: @Sendable () -> Value?
    /// Shared by every wrapper with the same `id`. A registrar is a struct around a shared reference, so every copy of
    /// it, and of this wrapper, tracks the same readers.
    private let registrar: ObservationRegistrar
    private let save: @Sendable (Value?) -> Void

    /// Creates a wrapper for the stored value that `id` names, which returns the default value while `get` returns
    /// `nil`, where setting `nil` calls `set` with `nil`.
    init(wrappedValue: Value, id: String, get: @escaping @Sendable () -> Value?, set: @escaping @Sendable (Value?) -> Void,
         watch: (_ changed: @escaping @Sendable () -> Void) -> Void = { _ in }) {
        self.defaultValue = wrappedValue
        self.load = get
        self.save = set
        let (registrar, isNew): (ObservationRegistrar, Bool) = registrars.withLock { registrars in
            if let existing: ObservationRegistrar = registrars[id] { return (existing, false) }
            let created: ObservationRegistrar = ObservationRegistrar()
            registrars[id] = created
            return (created, true)
        }
        self.registrar = registrar
        // Outside the lock, since `watch` can do anything.
        if isNew {
            let state: ObservedState = self
            watch { state.changed() }
        }
    }

    /// The stored value, or the default value when nothing is stored. Reading it makes the reader depend on it, and
    /// setting it tells every reader.
    var wrappedValue: Value {
        get {
            registrar.access(self, keyPath: \.wrappedValue)
            return load() ?? defaultValue
        }
        nonmutating set {
            registrar.withMutation(of: self, keyPath: \.wrappedValue) { save(newValue) }
        }
    }

    /// A binding to the value, for controls such as `TextField` and `Toggle`.
    var projectedValue: Binding<Value> {
        Binding(get: { wrappedValue }, set: { wrappedValue = $0 })
    }

    /// Tells every reader that the value changed outside these wrappers.
    private func changed() {
        registrar.withMutation(of: self, keyPath: \.wrappedValue) {}
    }
}

/// The registrar for each `id` in use.
private let registrars: Mutex<[String: ObservationRegistrar]> = Mutex([:])
