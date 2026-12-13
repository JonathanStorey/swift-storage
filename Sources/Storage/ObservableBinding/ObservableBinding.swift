public import Combine
import Darwin
import notify
import Dispatch
public import Foundation
public import Observation
public import SwiftUI
import Synchronization

/// Reads and writes a stored value through the closures it is given, like `Binding(get:set:)`, and makes every reader,
/// such as a view's body, depend on it through Observation, so it works the same in views, models, tests and plain
/// functions without being a `DynamicProperty`.
///
/// With only `get` and `set` it is complete for a value that changes only through it and its copies. When the value
/// can change elsewhere, including through another wrapper for the same value, since each wrapper tracks its own
/// readers, call one of the `refresh` overloads, right after creating it, with what reports those changes. Each one
/// adds to the ones before, and lives as long as the last copy of the wrapper, so a view that SwiftUI rebuilds never
/// piles them up.
///
/// A storage wrapper holds one and forwards to it, since the compiler takes `wrappedValue` only from inside the
/// wrapper's own braces:
///
/// ```swift
/// @ObservableBinding private var stored: Value
///
/// public var wrappedValue: Value {
///     get { stored }
///     nonmutating set { stored = newValue }
/// }
/// ```
@propertyWrapper
public struct ObservableBinding<Value: Sendable>: Observable, Sendable {

    private let load: @Sendable () -> Value
    /// A struct around a shared reference, so every copy of the wrapper tracks the same readers.
    private let registrar: ObservationRegistrar = ObservationRegistrar()
    private let save: @Sendable (Value) -> Void
    /// The transaction, such as an animation, for changes from refreshes and from the binding, or `nil` for none.
    private let transaction: (@MainActor @Sendable () -> Transaction)?
    /// Stops every refresh source when the last copy of the wrapper goes away. `AnyCancellable` isn't marked
    /// `Sendable`, but this is only written by `refresh`, which is `mutating` and so has the copy to itself, and is
    /// never read.
    nonisolated(unsafe) private var observers: [AnyCancellable] = []
    /// The value last read or written, shared by every copy, or `nil` when the wrapper doesn't cache.
    private let cache: Cache?

    /// Creates a wrapper for the value that `get` reads and `set` writes, whose changes from refreshes and from its
    /// binding animate when an animation is given, the way `Binding.animation(_:)` animates a binding's changes.
    ///
    /// When `cached`, as it is unless told otherwise, it calls `get` only after a refresh, and keeps what it read or was
    /// set in between, which is correct only when its refreshes report every change the wrapper doesn't make itself.
    /// Pass `false` when `get` computes its value from something else, such as the time or another `@Observable`
    /// value, which then stays tracked.
    public init(get: @escaping @Sendable () -> Value, set: @escaping @Sendable (Value) -> Void, animation: Animation? = nil,
                cached: Bool = true) {
        guard let animation: Animation else {
            self.init(get: get, set: set, transaction: nil, cached: cached)
            return
        }
        self.init(get: get, set: set, transaction: { Transaction(animation: animation) }, cached: cached)
    }

    /// Creates a wrapper for the value that `get` reads and `set` writes, whose changes from refreshes and from its
    /// binding happen in the transaction, which is made on the main actor each time because `Transaction` isn't
    /// `Sendable`.
    ///
    /// When `cached`, as it is unless told otherwise, it calls `get` only after a refresh, and keeps what it read or was
    /// set in between, which is correct only when its refreshes report every change the wrapper doesn't make itself.
    /// Pass `false` when `get` computes its value from something else, such as the time or another `@Observable`
    /// value, which then stays tracked. Debug builds still call
    /// `get` on every read of an `Equatable` value, and stop when it differs from the cache.
    public init(get: @escaping @Sendable () -> Value, set: @escaping @Sendable (Value) -> Void,
                transaction: (@MainActor @Sendable () -> Transaction)?, cached: Bool = true) {
        self.load = get
        self.save = set
        self.transaction = transaction
        self.cache = cached ? Cache() : nil
    }

    // MARK: Refreshing on outside changes

    // The general forms. The specific ones, in the extension below, are built on these or on `observers`.

    /// Tells every reader whenever the publisher publishes, on the publisher's thread, such as a `PassthroughSubject`
    /// or a Combine pipeline.
    public mutating func refresh<Changes: Publisher>(on changes: Changes) where Changes.Failure == Never {
        // A copy without this observer, so the observer doesn't keep itself alive.
        let state: ObservableBinding = self
        observers.append(changes.sink { _ in state.changed() })
    }

    /// Tells every reader whenever the async sequence produces an element, such as an `AsyncStream` or, from iOS 26,
    /// `Observations`. Elements arrive through a task, so readers hear of them shortly after.
    public mutating func refresh<Changes: AsyncSequence & Sendable>(on changes: Changes) where Changes.Failure == Never {
        let state: ObservableBinding = self
        let task: Task<Void, Never> = Task {
            for await _ in changes { state.changed() }
        }
        observers.append(AnyCancellable { task.cancel() })
    }

    // MARK: Value

    /// The stored value. Reading it makes the reader depend on it, and setting it tells every reader, unless the value
    /// is `Equatable` and equal to what is stored.
    public var wrappedValue: Value {
        get {
            registrar.access(self, keyPath: \.wrappedValue)
            return current
        }
        nonmutating set {
            defer { cache?.value.withLock { $0 = newValue } }
            // An equal value is still saved, but readers aren't told, as `@Observable` does since Swift 6.2.
            if (newValue as? any Equatable)?.isEqual(to: current) == true { return save(newValue) }
            registrar.withMutation(of: self, keyPath: \.wrappedValue) { save(newValue) }
        }
    }

    /// The stored value, from the cache when there is one, without making the reader depend on it.
    private var current: Value {
        guard let cache else { return load() }
        return cache.value.withLock { cached in
            if let cached: Value {
                #if DEBUG
                // Debug builds check the cache against the store, to catch a change that no refresh reported.
                if let cached = cached as? any Equatable, !cached.isEqual(to: load()) {
                    assertionFailure("ObservableBinding's cached value of \(Value.self) is stale: the store changed without a refresh. Add a refresh for that change, or don't cache.")
                }
                #endif
                return cached
            }
            let loaded: Value = load()
            cached = loaded
            return loaded
        }
    }

    /// A binding to the value, for controls such as `TextField` and `Toggle`, whose changes from the main actor
    /// happen in the wrapper's transaction. Writes in code keep the caller's transaction, as with `State`.
    public var projectedValue: Binding<Value> {
        let state: ObservableBinding = self
        return Binding(get: { state.wrappedValue }, set: { newValue in
            guard let transaction = state.transaction, Thread.isMainThread else { return state.wrappedValue = newValue }
            MainActor.assumeIsolated {
                withTransaction(transaction()) { state.wrappedValue = newValue }
            }
        })
    }

    /// Tells every reader that the value changed outside this wrapper. Without a transaction it happens at once, in
    /// whatever transaction the change arrived in, so a `withAnimation` around the cause applies. With one it happens in
    /// the wrapper's transaction on the main actor, at once when already there, and shortly after otherwise, since
    /// SwiftUI animates only changes made there. View modifiers such as `.animation(_:value:)` apply either way.
    private func changed() {
        // The next read calls `get` again.
        cache?.value.withLock { $0 = nil }
        guard let transaction else { return registrar.withMutation(of: self, keyPath: \.wrappedValue) {} }
        let state: ObservableBinding = self
        let notify: @MainActor @Sendable () -> Void = {
            withTransaction(transaction()) { state.registrar.withMutation(of: state, keyPath: \.wrappedValue) {} }
        }
        if Thread.isMainThread { MainActor.assumeIsolated(notify) } else { Task { @MainActor in notify() } }
    }

    /// The value last read or written, in a reference so every copy of the wrapper shares it.
    private final class Cache: Sendable {
        let value: Mutex<Value?> = Mutex(nil)
    }
}

fileprivate extension Equatable {

    /// A Boolean value indicating whether the other value is of this type and equal to this one.
    func isEqual(to other: Any) -> Bool {
        (other as? Self) == self
    }
}

// MARK: - Specific refreshes

extension ObservableBinding {

    /// Tells every reader whenever the notification is posted in this process, from the object when one is given, on
    /// the posting thread, such as `NSUbiquitousKeyValueStore.didChangeExternallyNotification`.
    public mutating func refresh(on name: Notification.Name, object: AnyObject? = nil) {
        refresh(on: NotificationCenter.default.publisher(for: name, object: object))
    }

    /// Tells every reader whenever another process, such as a widget or app extension, posts the Darwin notification,
    /// which the writer posts with `notify_post(name)` after changing the value.
    public mutating func refresh(onDarwinNotification name: String) {
        let state: ObservableBinding = self
        var token: Int32 = 0
        guard notify_register_dispatch(name, &token, .global(qos: .utility), { _ in state.changed() }) == NOTIFY_STATUS_OK else { return }
        let registered: Int32 = token
        observers.append(AnyCancellable { notify_cancel(registered) })
    }

    /// Tells every reader whenever the property at the key path of the object changes, through key-value observing, on
    /// the changing thread. The property must be `@objc dynamic`.
    public mutating func refresh<Root: NSObject, Property>(on keyPath: KeyPath<Root, Property>, of object: Root) {
        refresh(on: object.publisher(for: keyPath, options: [.new]))
    }

    /// Tells every reader whenever an item in the folder is added, removed, renamed or replaced, such as a file saved
    /// atomically. Writing into an existing file in place doesn't count.
    public mutating func refresh(onFolderAt url: URL) {
        let descriptor: Int32 = open(url.path(percentEncoded: false), O_EVTONLY)
        guard descriptor >= 0 else { return }
        let state: ObservableBinding = self
        let source: any DispatchSourceFileSystemObject = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .rename, .delete], queue: .global(qos: .utility))
        source.setEventHandler { state.changed() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        observers.append(AnyCancellable { source.cancel() })
    }

    /// Tells every reader every interval, for a value that changes with time, such as "5 minutes ago".
    public mutating func refresh(every interval: Duration, tolerance: Duration? = nil) {
        let state: ObservableBinding = self
        let task: Task<Void, Never> = Task {
            while true {
                do { try await Task.sleep(for: interval, tolerance: tolerance) } catch { return }
                state.changed()
            }
        }
        observers.append(AnyCancellable { task.cancel() })
    }
}
