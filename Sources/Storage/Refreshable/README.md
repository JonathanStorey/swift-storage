# Refreshable

`@Refreshable` is a binding, like `Binding(get:set:)`, to a value that something else stores, which refreshes
when the store changes elsewhere, and which views and other observers track through Observation. It is the building block for the package's storage wrappers, and for your
own.

It isn't a `DynamicProperty`, so it works the same in a view, in an `@Observable` model, in a test or in a plain
function. A view that reads it redraws when it changes, because reading it is tracked like any `@Observable` property.

## Build a storage wrapper on it

A wrapper holds an `Refreshable` and forwards to it. The compiler only takes `wrappedValue` from inside the
wrapper's own braces, so those two lines are the only ones every wrapper repeats.

```swift
@propertyWrapper
struct ScoreStorage: Sendable {
    @Refreshable private var stored: Int

    init(wrappedValue: Int, _ name: String) {
        _stored = Refreshable(get: { Scores.shared.value(for: name) ?? wrappedValue },
                                    set: { Scores.shared.setValue($0, for: name) },
                                    animation: .default)
        _stored.refresh(on: Scores.didChange)
    }

    var wrappedValue: Int {
        get { stored }
        nonmutating set { stored = newValue }
    }

    var projectedValue: Binding<Int> {
        $stored
    }
}
```

## Refresh on outside changes

With only `get` and `set`, it tells readers about every change made through it and its copies. When the value can also
change elsewhere, including through another wrapper for the same value, call `refresh` right after creating it. Each
call adds to the ones before, and lasts as long as the wrapper.

| Overload | Refreshes when |
| --- | --- |
| `refresh(on: publisher)` | A Combine publisher publishes, until it fails or finishes |
| `refresh(on: asyncSequence)` | An async sequence, such as an `AsyncStream`, produces an element, until it throws or ends |
| `refresh(on: .NSCalendarDayChanged, object:)` | A notification is posted in this process |
| `refresh(on: \.rate, of: player)` | An `@objc dynamic` property changes, through key-value observing |
| `refresh(onDarwinNotification: "com.app.scores")` | Another process, such as a widget, calls `notify_post` with the name |
| `refresh(onFolderAt: url)` | An item in the folder is added, removed, renamed or replaced |
| `refresh(every: .seconds(60), tolerance:)` | The interval passes, for values that change with time |
| `refresh(on: .appDidBecomeActive)` | The app becomes active again, on any platform |
| `refresh(onNetworkChange: NWPathMonitor())` | The network becomes usable or unusable |
| `refresh(onLinesFrom: url, session:)` | A server streaming its response sends a line |
| `refresh(onMessagesFrom: webSocketTask)` | A resumed web socket receives a message |

Apple posts many useful signals as notifications, which `refresh(on:)` takes as they are: `.NSCalendarDayChanged` at
midnight, `.NSSystemTimeZoneDidChange`, `NSLocale.currentLocaleDidChangeNotification`, `.NSUbiquityIdentityDidChange`,
`.CKAccountChanged`, `NSUbiquitousKeyValueStore.didChangeExternallyNotification` and
`.NSProcessInfoPowerStateDidChange`. The package adds `.appDidBecomeActive` and `.appWillResignActive`, under one name
on every platform.

These tell readers that something changed, and `get` reads the store again. When the news is the new value itself,
such as a price from a server, use the `from:` forms instead. Each saves every value through `set`, then tells readers:

| Overload | Saves |
| --- | --- |
| `refresh(from: publisher)` | Every value a publisher publishes |
| `refresh(from: asyncSequence)` | Every value an async sequence produces |
| `refresh(fromLinesAt: url, session:, decode:)` | The value `decode` makes from each streamed line, skipping `nil` |
| `refresh(fromMessagesOf: webSocketTask, decode:)` | The value `decode` makes from each web socket message, skipping `nil` |

Push notifications and CloudKit subscriptions reach an app only through its delegate, which a package can't take over.
Post a `Notification` from `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)` and refresh on its
name.

## Animation

Pass `animation:` to the initializer, or `transaction:` with a closure that makes a `Transaction` on the main actor,
since `Transaction` isn't `Sendable`. It applies to every change from a refresh and every write through `$`, the way
`Binding.animation(_:)` does. Direct writes in code keep the caller's `withAnimation`, as with `@State`, and view
modifiers such as `.animation(_:value:)` apply to every change.

## Caching

A storage wrapper's store changes only through `set` and the refreshes, so `Refreshable` always caches. It calls
`get` once, and again only after a refresh, and keeps what was set in between. Its refreshes must therefore report
every change the wrapper doesn't make itself. For a store with no change signal, such as the keychain, poll it with
`refresh(every:)`. A value computed from something else, such as `Date.now`, belongs in a computed property, not here.

Debug builds check that contract until a refresh is added: a cached `Equatable` value is compared with `get` on every
read, and an assertion stops the app when they differ, naming the type. Once a wrapper has a refresh, a store ahead of
the cache only means the signal is on its way, as with a poll or a folder watch, so the check stops.

Setting a value equal to the stored one still saves it, but doesn't tell readers, when the value is `Equatable`.

## Changing a value in place

`items.append(x)` reads and then writes, so two threads can lose one of the appends. `withLock` makes the whole change
one step, with the same signature as `Mutex.withLock`, and tells readers once:

```swift
_recent.withLock { $0.append(item) }    // `_`, since `$recent` is a `Binding`
```

Writes through the wrapper and all of its copies wait for one another. The body must not write through the same
wrapper, which would wait for itself. Two wrappers declared separately over the same store each have their own lock, so
a storage wrapper whose store can be declared more than once should hold one lock for that store around `withLock`, as
`UserStorage` does for user defaults.

## In an `@Observable` class

A wrapper built on `Refreshable`, or `Refreshable` itself, works in an `@Observable` class, and views that
read it redraw on every set and every refresh. Mark the property `@ObservationIgnored`:

```swift
@Observable final class Ticker {
    @ObservationIgnored @Refreshable var price: Double
    @ObservationIgnored @UserStorage("currency") var currency: String = "USD"

    init(socket: URLSessionWebSocketTask) {
        _price = Refreshable(get: { 0 }, set: { _ in })
        _price.refresh(fromMessagesOf: socket, decode: { message in
            guard case .string(let text) = message else { return nil }
            return Double(text)
        })
    }
}
```

Despite its name, `@ObservationIgnored` doesn't stop the property from being observed. It tells the `@Observable` macro
to leave the property alone, because the wrapper observes it instead of the class:

- Both the macro and a property wrapper turn the property into a computed one backed by a hidden `_price`, so they
  can't both apply, and the compiler rejects the pair.
- The class would hear only sets made through it. The wrapper hears those and every refresh, which happen inside it.

It is the same rule as for `@AppStorage` in an `@Observable` class, except that views do redraw here. A `didSet` on the
property runs only for sets through the class, so to react in code to every change, use `Observations { ticker.price }`.
A `let` property, such as `let price: Refreshable<Double>`, needs no mark, since the macro skips constants, but is
read through `price.wrappedValue`.

## When to use `DynamicProperty` instead

Make a wrapper a `DynamicProperty` only when it needs something that exists only in a view: an `@Environment` value,
`@SceneStorage`, or state that should reset when the view goes away. It can still hold an `Refreshable`, and
rebuild it in `update()` when an environment value it depends on changes. `PublicStorage` is the example in this
package.
