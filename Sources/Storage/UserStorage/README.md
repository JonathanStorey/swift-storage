# UserStorage

`@UserStorage` reads and writes a value in user defaults like `@AppStorage`, for any `Codable` value, and from anywhere,
not only views.

```swift
import Storage

struct SettingsView: View {
    @UserStorage("volume") private var volume: Int = 5                        // kept as a number
    @UserStorage("recent") private var recent: [String] = []                  // kept as JSON
    @UserStorage("lastOpened") private var lastOpened: Date?                  // nil until written
    @UserStorage("theme", animation: .default) private var theme: String = "Light"

    var body: some View {
        Stepper("Volume \(volume)", value: $volume)
    }
}
```

- `Bool`, `Data`, `Date`, `Double`, `Int` and `String` are kept as they are, so `@AppStorage` can share the key. Anything
  else is kept as JSON.
- Setting `nil` removes the key. Debug builds stop on a value of 4 MB or more, which user defaults doesn't allow.
- A view redraws when its key changes, whether through `@UserStorage`, `@AppStorage` or `UserDefaults` itself, and not
  when another key changes. Keys with dots work.
- It works in an `@Observable` class too. Mark the property `@ObservationIgnored`, which hands its observation to
  `@UserStorage` rather than turning it off. See the `RefreshableBinding` README for why.
- `_recent.withLock { $0.append(item) }` changes a value in place without losing a change made at the same time,
  through any `@UserStorage` in the process. The body must not call `withLock` itself. Writes from `@AppStorage`,
  `UserDefaults` directly or another process aren't covered.
- Changes made by another process, such as a widget, aren't seen until something in this process writes to user
  defaults.

It is built on `RefreshableBinding`. See its README for how.
