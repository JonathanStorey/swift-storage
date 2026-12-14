public import Combine
import Darwin
import notify
import Dispatch
public import Network
public import Foundation
public import Observation
public import SwiftUI
import Synchronization

/// Reads and writes a stored value through the closures it is given, like `Binding(get:set:)`, and makes every reader,
/// such as a view's body, depend on it through Observation, so it works the same in views, models, tests and plain
/// functions without being a `DynamicProperty`.
///
/// It caches the value: `get` runs once, and again only after a refresh, so it is a binding to stored values rather
/// than computed ones. Until a refresh is added, debug builds still call `get` on every read of an `Equatable` value,
/// and stop when it differs from the cache, which means the store changed somewhere the wrapper can't hear.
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
/// @Refreshable private var stored: Value
///
/// public var wrappedValue: Value {
///     get { stored }
///     nonmutating set { stored = newValue }
/// }
/// ```
@propertyWrapper
public struct Refreshable<Value: Sendable>: Observable, Sendable {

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
    /// The value last read or written, shared by every copy.
    private let cache: Cache = Cache()

    /// Creates a wrapper for the value that `get` reads and `set` writes, whose changes from refreshes and from its
    /// binding animate when an animation is given, the way `Binding.animation(_:)` animates a binding's changes.
    public init(get: @escaping @Sendable () -> Value, set: @escaping @Sendable (Value) -> Void, animation: Animation? = nil) {
        guard let animation: Animation else {
            self.init(get: get, set: set, transaction: nil)
            return
        }
        self.init(get: get, set: set, transaction: { Transaction(animation: animation) })
    }

    /// Creates a wrapper for the value that `get` reads and `set` writes, whose changes from refreshes and from its
    /// binding happen in the transaction, which is made on the main actor each time because `Transaction` isn't
    /// `Sendable`.
    public init(get: @escaping @Sendable () -> Value, set: @escaping @Sendable (Value) -> Void,
                transaction: (@MainActor @Sendable () -> Transaction)?) {
        self.load = get
        self.save = set
        self.transaction = transaction
    }

    // MARK: Refreshing on outside changes

    // The general forms. The specific ones, in the extension below, are built on these or on `observers`.

    /// Tells every reader whenever the publisher publishes, on the publisher's thread, such as a `PassthroughSubject`
    /// or a Combine pipeline. A failure ends the refresh.
    public mutating func refresh<Changes: Publisher>(on changes: Changes) {
        // A copy without this observer, so the observer doesn't keep itself alive.
        let state: Refreshable = self
        observers.append(changes.sink(receiveCompletion: { _ in }, receiveValue: { _ in state.changed() }))
    }

    /// Tells every reader whenever the async sequence produces an element, such as an `AsyncStream`, the lines of
    /// `URLSession.bytes(from:)` or, from iOS 26, `Observations`. Elements arrive through a task, so readers hear of them
    /// shortly after. An error ends the refresh.
    public mutating func refresh<Changes: AsyncSequence & Sendable>(on changes: Changes) {
        let state: Refreshable = self
        let task: Task<Void, Never> = Task {
            do { for try await _ in changes { state.changed() } } catch {}
        }
        observers.append(AnyCancellable { task.cancel() })
    }

    /// Saves every value the publisher publishes, on the publisher's thread, and tells every reader as other refreshes
    /// do, for a source whose news is the new value itself, such as a price from a server. A failure ends the refresh.
    public mutating func refresh<Values: Publisher>(from values: Values) where Values.Output == Value {
        let state: Refreshable = self
        observers.append(values.sink(receiveCompletion: { _ in }, receiveValue: { value in state.changed(to: value) }))
    }

    /// Saves every value the async sequence produces, through a task, and tells every reader as other refreshes do,
    /// for a source whose news is the new value itself, such as messages from a web socket. An error ends the refresh.
    public mutating func refresh<Values: AsyncSequence & Sendable>(from values: Values) where Values.Element == Value {
        let state: Refreshable = self
        let task: Task<Void, Never> = Task {
            do { for try await value in values { state.changed(to: value) } } catch {}
        }
        observers.append(AnyCancellable { task.cancel() })
    }

    // MARK: Value

    /// The stored value. Reading it makes the reader depend on it, and setting it tells every reader, unless the value
    /// is `Equatable` and equal to what is stored. Use `withLock` to change it based on what it holds, such as appending.
    public var wrappedValue: Value {
        get {
            registrar.access(self, keyPath: \.wrappedValue)
            return current
        }
        nonmutating set {
            withLock { $0 = newValue }
        }
    }

    /// Changes the value in place while no other write through this wrapper or its copies can slip in between, such as
    /// `withLock { $0.append(item) }`, and tells every reader once, unless the value is `Equatable` and unchanged.
    ///
    /// The body must not write through this wrapper, which would wait for itself.
    public func withLock<Result, Failure: Error>(
        _ body: (inout Value) throws(Failure) -> sending Result
    ) throws(Failure) -> sending Result {
        let (result, isChanged): (Result, Bool) = try write(body)
        if isChanged { registrar.withMutation(of: self, keyPath: \.wrappedValue) {} }
        return result
    }

    /// Changes, saves and caches the value under the write lock, without telling readers, and returns whether it
    /// changed, for `withLock` and the refreshes that bring values, which tell readers in different transactions.
    private func write<Result, Failure: Error>(
        _ body: (inout Value) throws(Failure) -> sending Result
    ) throws(Failure) -> sending (result: Result, isChanged: Bool) {
        try cache.writing.withLock { _ throws(Failure) -> sending (result: Result, isChanged: Bool) in
            let old: Value = current
            var value: Value = old
            let result: Result = try body(&value)
            // An equal value is still saved, but readers aren't told, as `@Observable` does since Swift 6.2.
            let isChanged: Bool = (value as? any Equatable)?.isEqual(to: old) != true
            save(value)
            cache.value.withLock { $0 = value }
            return (result, isChanged)
        }
    }

    /// The stored value, from the cache, calling `get` only when a refresh has emptied it, without making the reader
    /// depend on it.
    private var current: Value {
        cache.value.withLock { cached in
            if let cached: Value {
                #if DEBUG
                // Debug builds check the cache against the store, to catch a store that changes elsewhere with no
                // refresh for it. Once a refresh exists, a store ahead of the cache only means its signal is on the
                // way, as with a poll or a folder watch, so the check stops. It also skips while a write is under way,
                // when the store is briefly ahead of the cache.
                if observers.isEmpty, let cached = cached as? any Equatable {
                    cache.writing.withLockIfAvailable { _ in
                        if !cached.isEqual(to: load()) {
                            assertionFailure("Refreshable's cached value of \(Value.self) is stale: the store changed without a refresh. Add a refresh for that change, such as refresh(every:) for a store with no change signal.")
                        }
                    }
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
        let state: Refreshable = self
        return Binding(get: { state.wrappedValue }, set: { newValue in
            guard let transaction = state.transaction, Thread.isMainThread else { return state.wrappedValue = newValue }
            MainActor.assumeIsolated {
                withTransaction(transaction()) { state.wrappedValue = newValue }
            }
        })
    }

    /// Tells every reader that the value changed outside this wrapper, so the next read calls `get` again.
    private func changed() {
        cache.value.withLock { $0 = nil }
        notify()
    }

    /// Saves a value that arrived from outside, and tells every reader, unless the value is `Equatable` and unchanged.
    private func changed(to value: Value) {
        if write({ $0 = value }).isChanged { notify() }
    }

    /// Tells every reader of a change from outside. Without a transaction it happens at once, in whatever transaction
    /// the change arrived in, so a `withAnimation` around the cause applies. With one it happens in the wrapper's
    /// transaction on the main actor, at once when already there, and shortly after otherwise, since SwiftUI animates
    /// only changes made there. View modifiers such as `.animation(_:value:)` apply either way.
    private func notify() {
        guard let transaction else { return registrar.withMutation(of: self, keyPath: \.wrappedValue) {} }
        let state: Refreshable = self
        let notify: @MainActor @Sendable () -> Void = {
            withTransaction(transaction()) { state.registrar.withMutation(of: state, keyPath: \.wrappedValue) {} }
        }
        if Thread.isMainThread { MainActor.assumeIsolated(notify) } else { Task { @MainActor in notify() } }
    }

    /// The value last read or written, in a reference so every copy of the wrapper shares it.
    private final class Cache: Sendable {
        let value: Mutex<Value?> = Mutex(nil)
        /// Held for a whole write, so writes through the wrapper happen one at a time. It is a separate lock from
        /// `value` because saving can report a change synchronously, which empties `value`.
        let writing: Mutex<Void> = Mutex(())
    }
}

fileprivate extension Equatable {

    /// A Boolean value indicating whether the other value is of this type and equal to this one.
    func isEqual(to other: Any) -> Bool {
        (other as? Self) == self
    }
}

// MARK: - Specific refreshes

extension Refreshable {

    /// Tells every reader whenever the notification is posted in this process, from the object when one is given, on
    /// the posting thread, such as `NSUbiquitousKeyValueStore.didChangeExternallyNotification`.
    public mutating func refresh(on name: Notification.Name, object: AnyObject? = nil) {
        refresh(on: NotificationCenter.default.publisher(for: name, object: object))
    }

    /// Tells every reader whenever another process, such as a widget or app extension, posts the Darwin notification,
    /// which the writer posts with `notify_post(name)` after changing the value.
    public mutating func refresh(onDarwinNotification name: String) {
        let state: Refreshable = self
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
        let state: Refreshable = self
        let source: any DispatchSourceFileSystemObject = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .rename, .delete], queue: .global(qos: .utility))
        source.setEventHandler { state.changed() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        observers.append(AnyCancellable { source.cancel() })
    }

    /// Tells every reader whenever the network the monitor watches goes from usable to unusable or back, such as a value
    /// that shows a cached copy while offline, as in `refresh(onNetworkChange: NWPathMonitor())`. Pass a monitor made for
    /// one kind of interface, such as `NWPathMonitor(requiredInterfaceType: .wifi)`, to follow only that one. The monitor
    /// starts here and stops with the wrapper.
    public mutating func refresh(onNetworkChange monitor: NWPathMonitor) {
        let state: Refreshable = self
        let task: Task<Void, Never> = Task {
            // The first path is the network as it is now, which is no change.
            var last: NWPath.Status?
            for await path in monitor where path.status != last {
                if last != nil { state.changed() }
                last = path.status
            }
        }
        observers.append(AnyCancellable { task.cancel() })
    }

    /// Tells every reader every interval, for a value that changes with time, such as "5 minutes ago".
    public mutating func refresh(every interval: Duration, tolerance: Duration? = nil) {
        let state: Refreshable = self
        let task: Task<Void, Never> = Task {
            while true {
                do { try await Task.sleep(for: interval, tolerance: tolerance) } catch { return }
                state.changed()
            }
        }
        observers.append(AnyCancellable { task.cancel() })
    }

    /// Tells every reader whenever the resource at the URL sends a line, such as an event from a server that streams
    /// them, which the session reads while the wrapper lives. An error, or the end of the response, ends the refresh.
    public mutating func refresh(onLinesFrom url: URL, session: URLSession = .shared) {
        refresh(on: session.lines(from: url))
    }

    /// Saves the value that `decode` makes from every line the resource at the URL sends, skipping lines it returns
    /// `nil` for, and tells every reader. An error, or the end of the response, ends the refresh.
    public mutating func refresh(fromLinesAt url: URL, session: URLSession = .shared,
                                 decode: @escaping @Sendable (String) -> Value?) {
        refresh(from: session.lines(from: url).compactMap(decode))
    }

    /// Tells every reader whenever the web socket receives a message. Resume the task first. Closing it ends the
    /// refresh.
    public mutating func refresh(onMessagesFrom task: URLSessionWebSocketTask) {
        refresh(on: task.messages)
    }

    /// Saves the value that `decode` makes from every message the web socket receives, skipping messages it returns
    /// `nil` for, and tells every reader. Resume the task first. Closing it ends the refresh.
    public mutating func refresh(fromMessagesOf task: URLSessionWebSocketTask,
                                 decode: @escaping @Sendable (URLSessionWebSocketTask.Message) -> Value?) {
        refresh(from: task.messages.compactMap(decode))
    }
}

fileprivate extension URLSession {

    /// The lines of the resource at the URL, as they arrive, until the response ends or the reader stops.
    func lines(from url: URL) -> AsyncThrowingStream<String, any Error> {
        AsyncThrowingStream { continuation in
            let task: Task<Void, Never> = Task {
                do {
                    for try await line in try await bytes(from: url).0.lines { continuation.yield(line) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

fileprivate extension URLSessionWebSocketTask {

    /// The messages the web socket receives, until it closes.
    var messages: AsyncThrowingStream<Message, any Error> {
        AsyncThrowingStream { [self] in try await receive() }
    }
}
