# Plan: `@Dynamic`

This folder will hold the `Dynamic` library: a single class macro that makes a model observable while leaving its
property wrappers alone, so a model can hold `@FileStorage` the way a view does. This file is the plan for that pull
request. It becomes `README.md` when the macro lands.

## The problem

`@Observable` rewrites every stored `var` in a class into a computed property. A property wrapper can't be applied to
a computed property, so a model that holds `@FileStorage` must opt each one out by hand. `PublicStorageSync` does this
today:

```swift
@MainActor @Observable
final class PublicStorageSync<Element: Codable> {
    @ObservationIgnored @FileStorage private var outbox: Outbox
}
```

`@ObservationIgnored` costs nothing here, since `FileStorage` already reports every read and write through its shared
`CachedFile`. It is boilerplate that only exists to get past the macro. Worse, it trains people to add
`@ObservationIgnored` to make a wrapper compile, and that also makes `@State`, `@Environment`, `@SceneStorage` and
`@PublicStorage` compile inside a class, where they silently never work.

## What we learned getting here

A long prototype (a class-based `DynamicPropertyWrapper` protocol, a Mirror walker that calls `update()` outside
SwiftUI, and push-based leaf wrappers) settled five things.

1. **Push does the everyday work.** Once a wrapper reports changes through Observation, readers in views and models
   update without anyone calling `update()`. `FileStorage` already does this, through `CachedFile` and its folder watcher.
2. **A shared cache beats a class wrapper for lifetime.** A class wrapper created in a view is rebuilt with the view.
   `FileStorage` is a struct whose state lives in `CachedFile.files`, so every copy is the same live value. Nothing
   needs to survive inside the wrapper.
3. **Pull is only for deliberate refresh points.** It remains useful for the first read, for sources that can't announce
   changes, and for moments like a scene returning to `.active`, which is exactly what `PublicStorage.update()` does.
   It is not a general mechanism.
4. **The macro is where the friction is.** The one thing every experiment kept hitting was `@Observable` refusing
   wrapped properties. A macro that skips them removes the friction with no runtime machinery at all.
5. **View-only wrappers fail silently in a class.** A macro can see attribute names, so it can turn that runtime
   failure into a compile error.

So the practical version is small: an `@Observable` that respects wrappers and refuses view-only ones.

## Scope

### In

- `@Dynamic`, an attached class macro that:
  - adds `Observable` conformance, an `ObservationRegistrar`, `access(keyPath:)` and `withMutation(keyPath:_:)`
  - tracks every plain stored instance `var`
  - leaves alone any property that carries an attribute, such as `@FileStorage`, `@ObservationIgnored` or `@available`,
    as well as `let`, `static`, `lazy` and computed properties
  - reports an error for a struct, an enum or an actor, for `@Observable` on the same class, and for view-only
    wrappers on a property
- Macro expansion tests and runtime tests.
- `Sources/Dynamic/README.md` in the style of the other folders.

### Out, and why

| Left out | Reason |
| --- | --- |
| The `update()` lifecycle and Mirror walker | Push and the shared cache already keep values current (lessons 1 and 2). See Phase 2 for the one case that may earn it back. |
| Class-based wrappers and a `DynamicPropertyWrapper` protocol | `FileStorage` as a struct over `CachedFile` is the better design (lesson 2). |
| A `binding` extension | `FileStorage` already projects a `Binding`. |
| A standalone `DynamicProperty` stand-in | The package is Apple-only and already imports SwiftUI. |
| Adopting `@Dynamic` in `Storage` itself | It would make every client build swift-syntax. `PublicStorageSync` keeps `@Observable` until that cost is worth it. |

## Usage

Before:

```swift
@MainActor @Observable
final class Library {
    @ObservationIgnored @FileStorage("Library/books") var books: [Book] = []
    var filter: String = ""
    @ObservationIgnored private var lastSync: Date?
}
```

After:

```swift
import Dynamic
import Storage

@MainActor @Dynamic
final class Library {
    @FileStorage("Library/books") var books: [Book] = []   // left alone, FileStorage tracks itself
    var filter: String = ""                                // tracked
    @ObservationIgnored private var lastSync: Date?        // still opted out on purpose
}
```

A view that reads `library.books` or `library.filter` redraws when either changes. So does any other code using
`withObservationTracking(_:onChange:)` or `Observations`.

## Design

### Macro declaration (`Sources/Dynamic/Dynamic.swift`)

```swift
@_exported public import Observation

@attached(member, names: named(_$observationRegistrar), named(access), named(withMutation))
@attached(memberAttribute)
@attached(extension, conformances: Observable)
public macro Dynamic() = #externalMacro(module: "DynamicMacros", type: "DynamicMacro")

@attached(accessor, names: named(init), named(get), named(set), named(_modify))
@attached(peer, names: prefixed(_))
public macro DynamicTracked() = #externalMacro(module: "DynamicMacros", type: "DynamicTrackedMacro")
```

`@_exported public import Observation` is needed because the package enables `InternalImportsByDefault` and
`MemberImportVisibility`. Without it, a client file using `@Dynamic` would have to import Observation itself before the
expansion's `Observation.ObservationRegistrar` could resolve.

### Roles

| Role | Adds |
| --- | --- |
| member | `@ObservationIgnored private let _$observationRegistrar`, plus `internal nonisolated func access<Member>(keyPath: KeyPath<Type, Member>)` and `internal nonisolated func withMutation<Member, Result>(keyPath: KeyPath<Type, Member>, _ mutation: () throws -> Result) rethrows -> Result` |
| memberAttribute | `@DynamicTracked` on each trackable stored `var` |
| extension | `extension Type: Observation.Observable {}` when it isn't already declared |
| `@DynamicTracked` accessor | `@storageRestrictions(initializes: _name) init(initialValue)`, plus `get`, `set` and `_modify` routed through the registrar, mirroring Apple's `ObservationTrackedMacro` |
| `@DynamicTracked` peer | `@ObservationIgnored private var _name` with the original type and initial value |

`Type` is the class name with its generic parameters, such as `PublicStorageSync<Element>`. `Self` can't be used,
because it isn't allowed in a parameter position of a non-final class.

### What counts as trackable

A `VariableDeclSyntax` is tracked when it meets all of these:

- it is a `var` with exactly one binding and an identifier pattern
- it has no accessor block, so it isn't computed and has no observers
- it has no `static`, `class`, `lazy` or `override` modifier
- it has no attributes at all

The last rule is what makes the macro small. Any attribute means the author has said something about the property, so
the macro stays out of the way.

### Diagnostics (`DynamicDiagnostic: DiagnosticMessage`)

| Case | Severity | Trigger |
| --- | --- | --- |
| `notAClass` | error | Attached to a struct, enum or actor. Use `DynamicProperty` for a struct. |
| `redundantObservable` | error | `@Observable` on the same class. |
| `viewOnlyWrapper(String)` | error | A property wrapped in `State`, `Environment`, `EnvironmentObject`, `StateObject`, `ObservedObject`, `FocusState`, `FocusedValue`, `FocusedBinding`, `AccessibilityFocusState`, `AppStorage`, `SceneStorage`, `Namespace`, `GestureState`, `ScaledMetric`, `Query`, `FetchRequest`, `SectionedFetchRequest` or `PublicStorage`. |

`PublicStorage` is on the list because it is built from `@State`, `@SceneStorage` and `@Environment`. The message
for it should point to `PublicStorageSync`, or say that `PublicStorage` belongs in a view.

`AppStorage` can read and write outside a view, but only a view hears about its changes, so a model holding it would
never notify anyone. It belongs on the list with a message suggesting `@FileStorage` or a plain tracked property.

## Package changes

```swift
dependencies: [
    .package(url: "https://github.com/JonathanStorey/swift-versioning", branch: "main"),
    .package(url: "https://github.com/swiftlang/swift-syntax.git", from: "602.0.0"),
],
products: [
    .library(name: "Storage", targets: ["Storage"]),
    .library(name: "Dynamic", targets: ["Dynamic"]),
],
targets: [
    // existing Storage and StorageTests unchanged
    .macro(name: "DynamicMacros", dependencies: [
        .product(name: "SwiftSyntax", package: "swift-syntax"),
        .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
        .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
        .product(name: "SwiftDiagnostics", package: "swift-syntax"),
        .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
    ], swiftSettings: swiftSettings),
    .target(name: "Dynamic", dependencies: ["DynamicMacros"], exclude: ["README.md"], swiftSettings: swiftSettings),
    .testTarget(name: "DynamicTests", dependencies: [
        "Dynamic", "DynamicMacros", "Storage",
        .product(name: "SwiftSyntaxMacrosGenericTestSupport", package: "swift-syntax"),
    ], swiftSettings: swiftSettings),
]
```

A tagged swift-syntax version lets SwiftPM 6.1 and later use prebuilt swift-syntax for macros, which keeps CI on
`macos-26` from compiling it from source. Clients that import only `Storage` never build it, because `Storage`
doesn't depend on `Dynamic`.

## Files

| File | Contents |
| --- | --- |
| `Sources/Dynamic/Dynamic.swift` | The two macro declarations and the Observation re-export. |
| `Sources/Dynamic/README.md` | Usage, rules, diagnostics and limits, replacing this plan. |
| `Sources/DynamicMacros/DynamicMacro.swift` | `enum DynamicMacro: MemberMacro, MemberAttributeMacro, ExtensionMacro`. |
| `Sources/DynamicMacros/DynamicTrackedMacro.swift` | `enum DynamicTrackedMacro: AccessorMacro, PeerMacro`. |
| `Sources/DynamicMacros/DynamicDiagnostic.swift` | `enum DynamicDiagnostic: DiagnosticMessage`. |
| `Sources/DynamicMacros/Extensions/SwiftSyntax.swift` | Queries on existing syntax types: `ClassDeclSyntax.typeName: String`, `AttributeListSyntax.attributeNodes: [AttributeSyntax]`, `AttributeSyntax.shortName: String`, `VariableDeclSyntax.trackedName: String?`. |
| `Sources/DynamicMacros/Plugin.swift` | The `CompilerPlugin` entry point. |
| `Tests/DynamicTests/DynamicExpansionTests.swift` | Expansion and diagnostic tests. |
| `Tests/DynamicTests/DynamicRuntimeTests.swift` | Observation behaviour with real `FileStorage`. |

## Tests

### Expansion (Swift Testing with `assertMacroExpansion` from `SwiftSyntaxMacrosGenericTestSupport`)

- A plain `var` gets `@DynamicTracked`, and its accessors and peer expand as expected.
- `@FileStorage`, `@ObservationIgnored` and `@available` properties are left untouched.
- `let`, `static var`, `lazy var`, computed properties and properties with `didSet` are left untouched.
- A generic class uses `Type<Parameters>` in the `access` and `withMutation` signatures.
- A class that already declares `: Observable` gets no extension.
- Each diagnostic fires on the right node with the right message, including `@PublicStorage`.

### Runtime

- A `@MainActor @Dynamic` class with `@FileStorage` and a plain `var` compiles under the package's settings (Swift 6
  mode, `InferIsolatedConformances`, `NonisolatedNonsendingByDefault`).
- `withObservationTracking` fires for a write to the plain `var`.
- `withObservationTracking` fires for a write to the `@FileStorage` property, through `CachedFile`.
- `withObservationTracking` fires when a second `@FileStorage` for the same file writes, proving the shared cache
  reaches the model.
- An initializer that assigns a tracked property, such as `self.filter = "x"`, works through the init accessor.
- A nonisolated `@Dynamic` class works too, so the macro doesn't assume the main actor.

## Phase 2, only after a spike

Lesson 3 left one real use for pull: a model-level version of what `PublicStorage.update()` does when a scene returns to
`.active`. If a `@Dynamic` class declares `func update()`, the macro could also add `DynamicProperty` conformance, so a
view holding the model as a plain field calls it before `body`.

This stays out of the first pull request. Before it goes in, a spike has to answer one question: does SwiftUI reliably
call `update()` on a class conforming to `DynamicProperty` held as a plain view field, on every `body`, across
iOS 18, iOS 26 and macOS? If it doesn't, Phase 2 is dropped, and the name `@Dynamic` should be reconsidered, since the
macro would then be purely about observation.

## Risks

- **Build cost.** swift-syntax is the heaviest dependency the package would take on. Keeping it in its own product
  contains the cost, but resolving the package still fetches it.
- **Drift from Apple's macro.** `@Observable` may gain features such as better `_modify` handling, `Sendable`
  registrar changes or isolation tweaks. `@DynamicTracked` should mirror `ObservationTrackedMacro` closely and be
  checked against it each Xcode release.
- **Small win.** The library itself saves one attribute today. The case for merging rests on client models that hold
  `@FileStorage`, and on the view-only diagnostics.

## Done when

- [ ] `swift test` passes on `macos-26` CI with the new targets.
- [ ] `PublicStorageSync` is unchanged, and `Storage` doesn't depend on swift-syntax.
- [ ] `Sources/Dynamic/README.md` replaces this plan.
