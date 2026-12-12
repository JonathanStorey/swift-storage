# FileStorage

`@FileStorage` reads and writes a value like `@AppStorage`, but keeps it in a file of its own. A `FileRepresentable`
value, such as `String` or `Data`, is kept in its own format. Anything else that is `Codable` is kept as JSON. The value
is cached in memory, written in the background, and, in the locations another process or iCloud can change, reloaded
when the file changes on disk. Every wrapper for the same file shares one cache, so views update together.

## Use in a SwiftUI view

```swift
import Storage
import SwiftUI

struct NotesView: View {
    @FileStorage("Notes/today") private var today: String = ""   // Notes/today.txt in the app's folder
    @FileStorage("draft", .iCloud) private var draft: [String]?  // draft.json in iCloud, nil until written

    var body: some View {
        TextEditor(text: $today)
    }
}
```

A path without an extension gets the preferred extension of the type's content type, or `.json`. A path must be
relative and may not contain empty names or names starting with `.`. Setting an optional value to `nil` removes the file.

## Locations and their setup in Xcode

- `.app`, `.caches` and `.temp` need nothing.
- `.documents` needs nothing to work. To let people see the files in the Files app on iOS, open the target's Info tab
  and set both `UIFileSharingEnabled` (Application supports iTunes file sharing) and `LSSupportsOpeningDocumentsInPlace`
  (Supports opening documents in place) to YES.
- `.group("group.com.example")`: select the app target and each extension that shares the folder, open Signing &
  Capabilities, click + Capability, add App Groups, and check the same group identifier in every target.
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

`FileManager.default.url(for:)` gives the folder of a location, for example to share a stored file.
