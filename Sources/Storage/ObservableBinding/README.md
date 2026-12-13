# ObservableBinding

`@ObservableBinding` is a binding, like `Binding(get:set:)`, to a value that something else stores, which views and
other observers track through Observation. It is the building block for the package's storage wrappers, and for your
own.

It isn't a `DynamicProperty`, so it works the same in a view, in an `@Observable` model, in a test or in a plain
function. A view that reads it redraws when it changes, because reading it is tracked like any `@Observable` property.

## Build a storage wrapper on it

A wrapper holds an `ObservableBinding` and forwards to it. The compiler only takes `wrappedValue` from inside the
wrapper's own braces, so those two lines are the only ones every wrapper repeats.

```swift
@propertyWrapper
struct ScoreStorage: Sendable {
    @ObservableBinding private var stored: Int

    init(wrappedValue: Int, _ name: String) {
        _stored = ObservableBinding(get: { Scores.shared.value(for: name) ?? wrappedValue },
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
| `refresh(on: publisher)` | A Combine publisher that never fails publishes |
| `refresh(on: asyncSequence)` | An async sequence, such as an `AsyncStream`, produces an element |
| `refresh(on: .NSCalendarDayChanged, object:)` | A notification is posted in this process |
| `refresh(on: \.rate, of: player)` | An `@objc dynamic` property changes, through key-value observing |
| `refresh(onDarwinNotification: "com.app.scores")` | Another process, such as a widget, calls `notify_post` with the name |
| `refresh(onFolderAt: url)` | An item in the folder is added, removed, renamed or replaced |
| `refresh(every: .seconds(60), tolerance:)` | The interval passes, for values that change with time |

## Animation

Pass `animation:` to the initializer, or `transaction:` with a closure that makes a `Transaction` on the main actor,
since `Transaction` isn't `Sendable`. It applies to every change from a refresh and every write through `$`, the way
`Binding.animation(_:)` does. Direct writes in code keep the caller's `withAnimation`, as with `@State`, and view
modifiers such as `.animation(_:value:)` apply to every change.

## Caching

A storage wrapper's store is something only `set` and the refreshes change, so `ObservableBinding` caches by default. It
calls `get` once, and again only after a refresh, and keeps what was set in between. That is correct only when the
refreshes report every change the wrapper doesn't make itself, which is the job of a storage wrapper's author anyway.

Pass `cached: false` when `get` computes its value from something else, such as `Date.now` or another `@Observable`
value. Uncached, `get` runs on every read, so a view stays current, and Observation still tracks what `get` reads.

Debug builds check that contract: a cached `Equatable` value is compared with `get` on every read, and an assertion
stops the app when they differ, naming the type.

Setting a value equal to the stored one still saves it, but doesn't tell readers, when the value is `Equatable`.

## When to use `DynamicProperty` instead

Make a wrapper a `DynamicProperty` only when it needs something that exists only in a view: an `@Environment` value,
`@SceneStorage`, or state that should reset when the view goes away. It can still hold an `ObservableBinding`, and
rebuild it in `update()` when an environment value it depends on changes. `PublicStorage` is the example in this
package.
