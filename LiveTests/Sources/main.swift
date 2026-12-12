import AppKit
import CloudKit
import Foundation
@_spi(Testing) import Storage

/// Checks `PublicStorage` against the user's real iCloud development container, prints the result, and exits 0 when it
/// passed, 1 when it failed, and 2 when iCloud cannot be reached.

/// A contribution to a public collection, with a nested value that goes in the `json` field.
struct Probe: Codable, Equatable {
    var title: String
    var note: String?
    var tally: [String: Int]
}

/// Runs the check, and answers the exit code.
func runCheck() async -> Int32 {
    let container = CKContainer(identifier: "iCloud.com.jonathanstorey.example.SwiftRecordsLive")
    let account: CKAccountStatus = (try? await container.accountStatus()) ?? .couldNotDetermine
    guard account == .available else {
        print("iCloud is not available (account status \(account.rawValue)). Sign in to iCloud in System Settings.")
        return 2
    }
    print("Container \(container.containerIdentifier ?? "")")
    // One account's contribution to a public collection, in a collection of its own each run.
    let start: ContinuousClock.Instant = .now
    let (problems, notes) = await PublicStorage<Probe?>.check(
        Probe(title: "First", note: "Cleared by the edit", tally: ["a": 1]),
        then: Probe(title: "Second", note: nil, tally: ["a": 1]),
        meanwhile: Probe(title: "First", note: "Cleared by the edit", tally: ["c": 3]),
        merging: Probe(title: "Second", note: nil, tally: ["c": 3]),
        sortedBy: \Probe.title,
        key: "live-\(UUID().uuidString)", in: container)
    for note in notes { print("      \(note)") }
    guard problems.isEmpty else {
        print("FAIL  publicStorage: \(problems.joined(separator: " "))")
        return 1
    }
    print("PASS  publicStorage  (\(ContinuousClock.now - start))")
    return 0
}

/// Runs the check once the app has launched.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            let code: Int32 = await runCheck()
            exit(code)
        }
    }
}

let delegate = AppDelegate()
NSApplication.shared.delegate = delegate
NSApplication.shared.setActivationPolicy(.accessory)
NSApplication.shared.run()
