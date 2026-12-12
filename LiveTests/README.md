# Live CloudKit test

A Mac app that checks `PublicStorage` against the public database of a real iCloud container (`PublicStorage.check(_:then:key:in:)`, SPI): one contribution saved, read back by name and through the collection's query, edited, edited again from the first version as a device that missed the edit would, which must merge, and deleted, in a new collection each run. It prints the creator CloudKit reports for the account's own record, and fails when the collection's query fails.

```sh
LiveTests/run.sh
```

It builds the app signed for team `8LB98M2F9C` and the container `iCloud.com.jonathanstorey.example.SwiftRecordsLive`, then runs against CloudKit's development environment. It exits 0 when the check passes, 1 when it fails, and 2 when iCloud cannot be reached. The Mac must be signed in to iCloud, and Xcode to the developer account. CI does not run it.

Change `project.yml`, then regenerate `SwiftRecordsLive.xcodeproj` with XcodeGen and commit both.
