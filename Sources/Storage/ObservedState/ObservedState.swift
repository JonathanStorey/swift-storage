import Observation
import SwiftUI
import Synchronization

/// Reads and writes a stored value through the closures it is given, like `Binding(get:set:)`, and makes every reader,
/// such as a view's body, depend on it through Observation, so it works the same in views, models, tests and plain
/// functions without being a `DynamicProperty`.
///
/// Every wrapper with the same `id` shares one item, so a write through any of them reaches every reader. The first
/// wrapper for an `id` supplies the closures, and `watch` runs once, then, to wire outside changes to `changed`.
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
struct ObservedState<Value: Sendable>: Sendable {

    private let defaultValue: Value
    private let item: Item

    /// Creates a wrapper that returns the default value while `load` returns `nil`, where setting `nil` calls `save`
    /// with `nil`.
    init(wrappedValue: Value, id: [String], load: @escaping @Sendable () -> Value?, save: @escaping @Sendable (Value?) -> Void,
         watch: (_ changed: @escaping @Sendable () -> Void) -> Void = { _ in }) {
        self.defaultValue = wrappedValue
        self.item = Item.shared(id: id, load: load, save: save, watch: watch)
    }

    /// The stored value, or the default value when nothing is stored.
    var wrappedValue: Value {
        get { item.value ?? defaultValue }
        nonmutating set { item.value = newValue }
    }

    /// A binding to the value, for controls such as `TextField` and `Toggle`.
    var projectedValue: Binding<Value> {
        Binding(get: { wrappedValue }, set: { wrappedValue = $0 })
    }

    /// The stored value shared by every wrapper with one `id`, and the registrar that remembers who read it.
    private final class Item: Observable, Sendable {

        private let load: @Sendable () -> Value?
        private let registrar: ObservationRegistrar = ObservationRegistrar()
        private let save: @Sendable (Value?) -> Void

        private init(load: @escaping @Sendable () -> Value?, save: @escaping @Sendable (Value?) -> Void) {
            self.load = load
            self.save = save
        }

        /// The one item for the `id`, made from these closures when it is the first, and then watched.
        static func shared(id: [String], load: @escaping @Sendable () -> Value?, save: @escaping @Sendable (Value?) -> Void,
                           watch: (_ changed: @escaping @Sendable () -> Void) -> Void) -> Item {
            let (item, isNew): (Item, Bool) = observedItems.withLock { items in
                if let existing: Item = items[id] as? Item { return (existing, false) }
                let created: Item = Item(load: load, save: save)
                items[id] = created
                return (created, true)
            }
            // Outside the lock, since `watch` can do anything.
            if isNew { watch { item.changed() } }
            return item
        }

        /// The stored value, or `nil` when nothing is stored. Reading it makes the reader depend on it, and setting it
        /// tells every reader.
        var value: Value? {
            get {
                registrar.access(self, keyPath: \.value)
                return load()
            }
            set {
                registrar.withMutation(of: self, keyPath: \.value) { save(newValue) }
            }
        }

        /// Tells every reader that the value changed somewhere else.
        func changed() {
            registrar.withMutation(of: self, keyPath: \.value) {}
        }
    }
}

/// Every item in use, by `id`. A generic type can't hold a static stored property, so the registry lives here.
private let observedItems: Mutex<[[String]: any Sendable]> = Mutex([:])
