import Observation
import SwiftUI

/// One stored item, such as a key in user defaults, shared by every wrapper for it, so a change made through any of
/// them, or from outside, reaches every view that reads it.
///
/// A conforming class supplies its registrar, how to load and save the value, and calls `changed()` wherever outside
/// changes arrive. The extension below does the rest of the Observation work.
protocol StorageItem: AnyObject, Observable, Sendable {
    associatedtype Value: Sendable

    /// The registrar that remembers who read the value. It must be a stored property, which an extension can't add.
    var registrar: ObservationRegistrar { get }

    /// The stored value, or `nil` when nothing is stored.
    func load() -> Value?

    /// Stores the value, where `nil` removes it.
    func save(_ value: Value?)
}

extension StorageItem {

    /// The stored value, or `nil` when nothing is stored. Reading it makes the reader, such as a view's body, depend on
    /// it, and setting it tells every reader.
    var value: Value? {
        get {
            registrar.access(self, keyPath: \.value)
            return load()
        }
        set {
            registrar.withMutation(of: self, keyPath: \.value) { save(newValue) }
        }
    }

    /// Tells every reader that the value changed outside this process's wrappers, such as through `UserDefaults` itself.
    func changed() {
        registrar.withMutation(of: self, keyPath: \.value) {}
    }
}

/// Reads and writes a `StorageItem` with a default value, the getter, setter and `Binding` that every storage wrapper
/// shares. A public wrapper, such as `UserStorage`, holds one and forwards to it, since the compiler takes
/// `wrappedValue` only from inside the wrapper's own braces, never from a protocol or an extension.
///
/// It is not a `DynamicProperty`. Views update through Observation, because reading `wrappedValue` reads the item's
/// tracked `value`, so it works the same in views, models, tests and plain functions.
@propertyWrapper
struct ObservedState<Item: StorageItem>: Sendable {

    private let defaultValue: Item.Value
    private let item: Item

    /// Creates a wrapper for the item that returns the default value until something is stored.
    init(wrappedValue: Item.Value, _ item: Item) {
        self.defaultValue = wrappedValue
        self.item = item
    }

    /// The stored value, or the default value when nothing is stored.
    var wrappedValue: Item.Value {
        get { item.value ?? defaultValue }
        nonmutating set { item.value = newValue }
    }

    /// A binding to the value, for controls such as `TextField` and `Toggle`.
    var projectedValue: Binding<Item.Value> {
        Binding(get: { wrappedValue }, set: { wrappedValue = $0 })
    }
}
