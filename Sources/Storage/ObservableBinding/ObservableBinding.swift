import Combine
import Darwin
import notify
import Dispatch
import Foundation
import Observation
import SwiftUI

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
/// A public wrapper holds one and forwards to it, since the compiler takes `wrappedValue` only from inside the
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
struct ObservableBinding<Value: Sendable>: Observable, Sendable {

    private let load: @Sendable () -> Value
    /// A struct around a shared reference, so every copy of the wrapper tracks the same readers.
    private let registrar: ObservationRegistrar = ObservationRegistrar()
    private let save: @Sendable (Value) -> Void
    /// Stops every refresh source when the last copy of the wrapper goes away. `AnyCancellable` isn't marked `Sendable`, but
    /// this is only written by `refresh`, which is `mutating` and so has the copy to itself, and is never read.
    nonisolated(unsafe) private var observers: [AnyCancellable] = []

    /// Creates a wrapper for the value that `get` reads and `set` writes.
    init(get: @escaping @Sendable () -> Value, set: @escaping @Sendable (Value) -> Void) {
        self.load = get
        self.save = set
    }

    // MARK: Refreshing on outside changes

    // The general forms. The specific ones, in the extension below, are built on these or on `observers`. Each takes
    // an optional animation for the change it reports, which then reaches readers on the main actor, since SwiftUI
    // animates only changes made there.

    /// Tells every reader whenever the publisher publishes, on the publisher's thread, such as a `PassthroughSubject`
    /// or a Combine pipeline.
    mutating func refresh<Changes: Publisher>(on changes: Changes, animation: Animation? = nil) where Changes.Failure == Never {
        // A copy without this observer, so the observer doesn't keep itself alive.
        let state: ObservableBinding = self
        observers.append(changes.sink { _ in state.changed(animation: animation) })
    }

    /// Tells every reader whenever the async sequence produces an element, such as an `AsyncStream` or, from iOS 26,
    /// `Observations`. Elements arrive through a task, so readers hear of them shortly after.
    mutating func refresh<Changes: AsyncSequence & Sendable>(on changes: Changes, animation: Animation? = nil) where Changes.Failure == Never {
        let state: ObservableBinding = self
        let task: Task<Void, Never> = Task {
            for await _ in changes { state.changed(animation: animation) }
        }
        observers.append(AnyCancellable { task.cancel() })
    }

    // MARK: Value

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

    /// Tells every reader that the value changed outside this wrapper, at once without an animation, and with one on
    /// the main actor shortly after.
    private func changed(animation: Animation?) {
        changed(transaction: animation.map { Transaction(animation: $0) })
    }

    /// Tells every reader that the value changed outside this wrapper, at once without a transaction, and inside it on
    /// the main actor shortly after.
    private func changed(transaction: Transaction?) {
        guard let transaction: Transaction else { return registrar.withMutation(of: self, keyPath: \.wrappedValue) {} }
        let state: ObservableBinding = self
        Task { @MainActor in
            withTransaction(transaction) { state.changed(transaction: nil) }
        }
    }
}

// MARK: - Specific refreshes

extension ObservableBinding {

    /// Tells every reader whenever the notification is posted in this process, from the object when one is given, on
    /// the posting thread, such as `NSUbiquitousKeyValueStore.didChangeExternallyNotification`.
    mutating func refresh(on name: Notification.Name, object: AnyObject? = nil, animation: Animation? = nil) {
        refresh(on: NotificationCenter.default.publisher(for: name, object: object), animation: animation)
    }

    /// Tells every reader whenever another process, such as a widget or app extension, posts the Darwin notification,
    /// which the writer posts with `notify_post(name)` after changing the value.
    mutating func refresh(onDarwinNotification name: String, animation: Animation? = nil) {
        let state: ObservableBinding = self
        var token: Int32 = 0
        guard notify_register_dispatch(name, &token, .global(qos: .utility), { _ in state.changed(animation: animation) }) == NOTIFY_STATUS_OK else { return }
        let registered: Int32 = token
        observers.append(AnyCancellable { notify_cancel(registered) })
    }

    /// Tells every reader whenever the property at the key path of the object changes, through key-value observing, on
    /// the changing thread. The property must be `@objc dynamic`.
    mutating func refresh<Root: NSObject, Property>(on keyPath: KeyPath<Root, Property>, of object: Root, animation: Animation? = nil) {
        refresh(on: object.publisher(for: keyPath, options: [.new]), animation: animation)
    }

    /// Tells every reader whenever an item in the folder is added, removed, renamed or replaced, such as a file saved
    /// atomically. Writing into an existing file in place doesn't count.
    mutating func refresh(onFolderAt url: URL, animation: Animation? = nil) {
        let descriptor: Int32 = open(url.path(percentEncoded: false), O_EVTONLY)
        guard descriptor >= 0 else { return }
        let state: ObservableBinding = self
        let source: any DispatchSourceFileSystemObject = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .rename, .delete], queue: .global(qos: .utility))
        source.setEventHandler { state.changed(animation: animation) }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        observers.append(AnyCancellable { source.cancel() })
    }

    /// Tells every reader every interval, for a value that changes with time, such as "5 minutes ago".
    mutating func refresh(every interval: Duration, tolerance: Duration? = nil, animation: Animation? = nil) {
        let state: ObservableBinding = self
        let task: Task<Void, Never> = Task {
            while true {
                do { try await Task.sleep(for: interval, tolerance: tolerance) } catch { return }
                state.changed(animation: animation)
            }
        }
        observers.append(AnyCancellable { task.cancel() })
    }
}
