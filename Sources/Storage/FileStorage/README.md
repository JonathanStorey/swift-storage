# FileStorage

`@FileStorage` reads and writes a value like `@AppStorage`, but keeps each value in a file of its own instead of in
`UserDefaults`. It suits values that are too large for `UserDefaults`, that people should see in the Files app or iCloud
Drive, or that other processes, such as app extensions, read and write.

- The value is read from disk once and kept in memory after that.
- A new value is kept in memory at once and written to disk in the background, so setting it never blocks the caller.
- Every `@FileStorage` for the same file shares one copy, so every view that shows it updates together.
- In the locations that another process or iCloud can change, the value reloads when the file changes on disk.
- `_recent.withLock { $0.append(item) }` changes a value in place without losing a change made at the same time through
  any `@FileStorage` for the same file.
- Pass `animation:` to animate changes from disk and through `$`, as with `@UserStorage`.
- It works in an `@Observable` class marked `@ObservationIgnored`, which hands its observation to `@FileStorage`. It is
  built on `RefreshableBinding`, whose README explains both.

## Use in a SwiftUI view

```swift
import Storage
import SwiftUI

struct NotesView: View {
    @FileStorage("Notes/today") private var today: String = ""       // Notes/today.txt, kept as plain text
    @FileStorage("Settings/recent") private var recent: [String] = []  // Settings/recent.json, kept as JSON
    @FileStorage("draft", .iCloud) private var draft: Draft?           // draft.json in iCloud, nil until written

    var body: some View {
        TextEditor(text: $today)
    }
}
```

`$today` is a `Binding<String>` for controls such as `TextEditor`, `TextField` and `Toggle`. A view that reads the
value updates through Observation whenever it changes, so no `DynamicProperty` or `@State` is needed.

The value's type must be `Sendable`, and either `Codable` or `FileRepresentable`. A property can also be optional with
no default, as `draft` is above.
It is then `nil` until something is written, and setting it to `nil` removes the file.

## How a value is kept on disk

The value's type picks the file's format:

| Type | Format on disk | Extension added to a path without one |
| --- | --- | --- |
| `String` | UTF-8 text | `.txt` |
| `Data` | The bytes exactly as they are | `.data` |
| Any other `FileRepresentable` type | The type's own format | The preferred extension of its `contentType` |
| Any other `Codable` type | JSON | `.json` |
| An optional of any of the above | The same as the wrapped type | The same as the wrapped type |

A path that already has an extension keeps it whatever the format, so `@FileStorage("cover.png") var cover: Data?` keeps
the image's bytes in `cover.png`, and `@FileStorage("README.md") var readme: String = ""` keeps Markdown text in
`README.md`.

When the file is missing, or its contents can't be decoded as the value's type, the property returns its default value
(or `nil`). The decoded value is cached, so the decoder runs only after the file changes.

Each new value replaces the file in place, still atomically, so the file keeps its creation date and only its
modification date moves. The backing property's `created` and `modified` give when the file was first written and
last changed, and its `url` gives the file for anything else the value doesn't hold:

```swift
@FileStorage("Settings/theme") private var theme: String = "Light"

if let saved = _theme.modified {
    Text("Saved \(saved, style: .relative) ago")
}
let size: Int? = try? _theme.url.resourceValues(forKeys: [.fileSizeKey]).fileSize
```

`created` belongs to this device's file. In `.iCloud` and `.iCloudDrive` each device keeps its own copy, so there it
is when this device first had the file, and a restore from backup can reset it anywhere. Keep a date that must travel
with the value, such as when a document was started, in the value itself.

A new value reaches the file in the background, shortly after it is set. A view that reads `created`, `modified` or `url` in its
`body` updates again once the write reaches the disk, or the file changes there, so a "last saved" label stays
current. A view that reads only the value is not updated again.

## FileRepresentable

`FileRepresentable` is how a type tells `@FileStorage` to keep it in a format of its own instead of as JSON. Without it,
a `String` would be stored as a quoted JSON string (`"Dune"`), and `Data` as base-64 text. With it, a `String` is stored
as plain text that any editor can open, and `Data` is stored as the raw bytes of an image, PDF or other file.

The protocol has three requirements:

```swift
public protocol FileRepresentable {
    /// The kind of file the value is kept in, whose preferred extension a path without one gets.
    static var contentType: UTType { get }

    /// Creates the value from a file's contents, throwing when they aren't in the type's format.
    init(fileContents: Data) throws

    /// Returns the value as the contents of a file.
    func fileContents() throws -> Data
}
```

`String`, `Data` and `Optional` (when its `Wrapped` type conforms) already conform. To keep a type of your own in its
own format, conform it in an extension, which leaves the struct's memberwise initializer in place:

```swift
import Storage
import UniformTypeIdentifiers

struct Note: Sendable {
    var text: String
}

extension Note: FileRepresentable {
    static var contentType: UTType { UTType(filenameExtension: "md", conformingTo: .plainText) ?? .plainText }

    init(fileContents: Data) throws {
        self.init(text: try String(fileContents: fileContents))
    }

    func fileContents() -> Data {
        text.fileContents()
    }
}

// Kept as Markdown text in Notes/today.md.
@FileStorage("Notes/today") var today: Note = Note(text: "")
```

A few rules apply to a conforming type:

- It doesn't need to be `Codable`. A type that is both, such as `String`, is kept in its own format rather than as JSON.
- It must be `Sendable`, because every `@FileStorage` for a file shares one cache of decoded values, which hands the
  same value to every thread that reads it.
- When `init(fileContents:)` throws, the property returns its default value, just as it does for a missing file.
- When `fileContents()` throws, the file is removed and the property returns its default value. A JSON value that fails
  to encode is treated the same way.
- When `contentType` has no preferred extension, the path must name one, and a debug build stops on a path without one.

## Locations

The second argument picks the folder the file lives in. It defaults to `.app`.

| Location | Folder | Reloads on outside changes |
| --- | --- | --- |
| `.app` | The app's own folder in Application Support, backed up and hidden from the user | No |
| `.caches` | The app's caches folder, not backed up, and emptied by the system when space runs low | No |
| `.temp` | The temporary folder, not backed up, and emptied by the system when the app isn't running | No |
| `.documents` | The app's Documents folder, backed up and visible in the Files app when the app shares its files | Yes |
| `.group("group.com.example")` | The shared container of an app group, which the app and its extensions all read and write | Yes |
| `.iCloud` | The app's iCloud container, synced across the user's devices and hidden from iCloud Drive | Yes |
| `.iCloudDrive` | The Documents folder of the app's iCloud container, visible in iCloud Drive when made public | Yes |

Only the locations that another process or iCloud can change are watched, since nothing else can change a file in the
others behind the app's back. In iCloud, when two devices change the same file, the version iCloud picks is kept.

A path must be relative and may not contain empty names or names starting with `.`, so a path such as `../secrets` or
`/etc/hosts` stops the app.

`FileManager.default.url(for:)` gives the folder of a location, for example to share a stored file with `ShareLink`:

```swift
let url: URL = FileManager.default.url(for: .documents).appending(path: "Notes/today.txt")
```

## Setup in Xcode

- `.app`, `.caches` and `.temp` need nothing.
- `.documents` needs nothing to work. To let people see the files in the Files app on iOS, open the target's Info tab
  and set both `UIFileSharingEnabled` (Application supports iTunes file sharing) and `LSSupportsOpeningDocumentsInPlace`
  (Supports opening documents in place) to YES.
- `.group("group.com.example")`: select the app target and each extension that shares the folder, open Signing &
  Capabilities, click + Capability, add App Groups, and check the same group identifier in every target. A debug build
  stops when the app can't reach the group.
- `.iCloud` and `.iCloudDrive`:
  1. Select the app target, open Signing & Capabilities, click + Capability, and add iCloud.
  2. Under iCloud, check iCloud Documents and select or create the container named `iCloud.` followed by the bundle
     identifier. The first container listed is used.
  3. `.iCloud` keeps files hidden in the container. For `.iCloudDrive`, show the files in iCloud Drive by adding
     `NSUbiquitousContainers` to the Info tab: a dictionary keyed by the container identifier, holding
     `NSUbiquitousContainerIsDocumentScopePublic` set to YES, `NSUbiquitousContainerName` set to the folder's name, and
     `NSUbiquitousContainerSupportedFolderLevels` set to Any. Raise the build number so iCloud Drive notices the change.
  4. Run on a device or simulator signed in to iCloud. While iCloud is unavailable, files are kept in a folder on the
     device and moved into iCloud once it's available.

## Limits

- The whole file is kept in memory, so `@FileStorage` suits settings, documents and images rather than large media.
- A value that can't be encoded leaves the file as it was, and stops debug builds.
- Writes happen in the background and their errors are not reported. A value that fails to write stays in memory for
  this launch only.
