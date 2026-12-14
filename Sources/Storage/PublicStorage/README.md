# PublicStorage

`@PublicStorage` gives a SwiftUI view a collection from the public database of the app’s default CloudKit
container, where each iCloud account has at most one contribution. Use a stable key, such as a post ID, to name a
collection of a given model type. The property’s type picks what it reads, as `@Referenced` does: a list of every
other account’s contributions, or the account’s own one.

## Use in a SwiftUI view

```swift
import Storage
import SwiftUI

private struct Like: Codable {
    let emoji: String
}

struct PostLikes: View {
    @PublicStorage("post-123") private var others: [Like]
    @PublicStorage("post-123") private var mine: Like?

    var body: some View {
        List {
            // The list never holds your own contribution, so count it through `mine`.
            Text("\(others.count + (mine == nil ? 0 : 1)) likes")

            if let mine {
                Button("Remove my \(mine.emoji) reaction", role: .destructive) {
                    $mine.wrappedValue = nil
                }
            } else {
                Button("Like") {
                    $mine.wrappedValue = Like(emoji: "👍")
                }
            }

            ForEach(others.indices, id: \.self) { index in
                Text(others[index].emoji)
            }

            if case .error(let error) = $others {
                Text(error.localizedDescription)
            }
        }
        .refreshable {
            await _others.refresh()
        }
    }
}
```

`$mine` is a `Binding<Like?>`: setting it saves your contribution, and setting it to `nil` deletes it. `mine`
changes at once, and the edit is sent shortly after. `others` changes only when it refreshes, and never holds your
own contribution, even before PublicStorage knows your account, so your edits never move rows you can’t identify.
When no one is signed in, `others` holds every contribution.

`$others` is the `PublicStorageStatus`. A property of either shape also has `status` and `refresh()` on its backing
property, such as `_mine.status`. Both properties of one key and type share one queue of writes.

Without a key, such as `@PublicStorage private var mine: Like?`, a property reads the type’s default collection. For
a key supplied at runtime, initialize the backing property
in the view’s initializer, such as `_others = PublicStorage(postID)`.

## Sorting and limits

```swift
@PublicStorage("leaderboard", sort: \.score, order: .reverse, limit: 50) private var top: [Score]
```

Without `sort`, every contribution is read and ordered by creation date, oldest first. With it, CloudKit sorts and
stops at the limit, so a long collection is not read whole. A limit asks CloudKit for one more, in case one is your
own. `sort` must name a stored top-level property CloudKit holds as one number, string or date. Anything else, such as
a computed or nested property, stops a debug build and reports `.error`. In development, CloudKit makes the field
sortable when it is first saved. Before release, check that it is sortable when deploying the schema.

## Refresh and write status

PublicStorage refreshes the first time a property is read, whenever the app becomes active, and when the iCloud
account changes. Each refresh reads your own contribution by its name, which shows at
once, and a list’s query, which can lag a new save by several seconds. Call `await _others.refresh()` to reload
manually and give a waiting write another try.

Your latest edit is sent after 500 ms without another edit. Transient failures retry automatically.

| Status | Meaning |
| --- | --- |
| `.synced` | Nothing is pending and the last refresh succeeded. |
| `.syncing` | Your edit is waiting for the debounce, in flight, or scheduled for another attempt, or a refresh is under way. |
| `.offline` | Your edit is waiting for a connection. `mine` already shows it. |
| `.error(let error)` | A write or the last refresh needs attention. A queued edit remains for retry. |

## Sign-in and offline behavior

- Public reads work without a signed-in iCloud account when the CloudKit schema grants public read access.
- Every save or delete is applied locally and kept on disk at once, online or not, through `@FileStorage` in the
  app’s folder as `PublicStorage/<digest>.json`. Pending changes survive closing
  the window or relaunching the app. PublicStorage remembers the iCloud account across launches, for every
  collection, and verifies the active account before uploading.
- A save or delete made before PublicStorage has ever learned the account, such as in a first launch that never
  reaches the network, waits unassigned and goes to the account the first successful refresh learns. Only when that
  refresh finds no one signed in does it produce `.error` with CloudKit’s `notAuthenticated` error. The edit stays
  queued until someone signs in.
- An account switch keeps the previous account’s drafts queued under that original account.
- What CloudKit last confirmed is kept in the caches folder, as `PublicStorage/<digest>.json`, so a new window or a
  later launch shows it at once, even offline, until its first refresh. Your own contribution is kept only for the
  account it belongs to. Windows showing the same collection share the live collection and write queue while the app
  is running.

## In a view or a model

`@PublicStorage` isn't a `DynamicProperty`, so it works outside views too. In an `@Observable` class, mark it
`@ObservationIgnored`, which hands its observation to `@PublicStorage` rather than turning it off:

```swift
@Observable final class PostModel {
    @ObservationIgnored @PublicStorage("post-123") var others: [Like]
    @ObservationIgnored @PublicStorage("post-123") var mine: Like?
}
```

## Sending waiting edits at launch

A waiting edit is sent while a view shows its collection. To send the ones left from an earlier launch, such as three
posts liked offline, without reopening each post, call `sendPending()` for each contribution type once at launch:

```swift
@main
struct LikesApp: App {
    init() {
        PublicStorage<Like?>.sendPending()
    }

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
```

It finds every collection of that type with an edit waiting on this device and sends each in the background,
retrying until CloudKit confirms it. `PublicStorage<[Like]>.sendPending()` does the same, since both shapes share one
queue.

## CloudKit setup

1. Enable the app’s iCloud capability with CloudKit and configure its default container.
2. In development, nothing else: the first contribution saved creates the record type, named for the model’s Swift
   name such as `Like`, its fields, including `SD_collection` and `SD_modified`, and the queryable index on
   `SD_collection` that the collection’s query filters on. The query is not sorted, since PublicStorage sorts the
   collection itself, so no sortable index is needed.
3. Check the record type’s security roles: read for `_world`, create for `_icloud`, and write for `_creator`.
4. Before release, save a contribution of each type in development, check that `SD_collection` is queryable, and
   deploy the schema to production in the CloudKit Console. Production creates nothing on its own.

A new contribution can take several seconds to appear in other people’s queries. Your own appears at once, since
PublicStorage reads it by name.

Records use the same fields as every record this package writes, as `CKRecordEncoder` describes: each
coding key with a CloudKit field type is its own field, and everything else, such as a nested struct, goes in one
readable `json` String field. Dates are `Double` seconds, so they round-trip exactly. Keep deployed field types
stable. A type whose name CloudKit refuses, a generic type, and a type with an `@Encrypted` property, which the
public database cannot encrypt, are refused.

## How a contribution is found

Each account's contribution is the record named by a digest of the type, the collection key and the account's
user record name, and the `_creator` write role lets only the account that created it change it. A record at any
other name, or created by another account, is ignored, so no one can add entries for someone else. CloudKit reports
the signed-in account's own records as created by `CKCurrentUserDefaultName` rather than its user record name, and
PublicStorage counts those as the account's.

A save takes no fetch first. PublicStorage checks that the signed-in account is still the one that made the change,
so a draft never goes out under another account.

## Edits from two devices

Only one account writes a contribution, so the only conflict is between that account's own devices, such as a Mac
and an iPhone that both edited while offline. PublicStorage settles it the way swift-database merges a value:

- Each save carries the time of the edit in `SD_modified`, not the time it reached CloudKit.
- A save names the record its edit started from, so CloudKit refuses it when another device saved since.
- The two then merge key by key against the version both started from. A key changed on one side keeps that change.
  A key changed on both goes to the later edit, and to this device's edit when either time is missing or they are
  equal. A `Mergeable` value merges by its own rule, so a counter can sum.
- The merge is saved at once, with no wait, unless it is what CloudKit already has.
- A deletion always stands. An edit to a contribution deleted on another device saves it again, since it is newer.

User record names are visible as the creators of public records, so someone could create a record at another
account's name first, and that account could then not contribute to the collection. CloudKit offers no way to
reserve a name, and the record would be ignored by everyone else.

PublicStorage asserts on a contribution encoding failure in debug builds and reports `.error` in release
builds. If a record cannot be read or decoded, the rest of the collection still loads.

To inspect sync, filter Xcode or Console logs by subsystem `Storage` and category `PublicStorage`. Enable
debug-level messages to see successful operations and retry delays.
