import CloudKit
import Foundation
import Observation
import os
#if os(macOS)
import AppKit
#elseif os(watchOS)
import WatchKit
#else
import UIKit
#endif

@MainActor @Observable
final class PublicStorageSync<Element: Codable> {
    typealias Entry = PublicStorageCloud<Element>.Entry

    private struct Draft: Codable {
        let revision: UUID
        let value: Element?
        /// When the value was edited.
        let modified: Date
        /// The contribution the edit started from, which its save merges against when another device changed it
        /// since.
        var base: Entry?
    }

    /// The drafts of one collection, kept on disk until CloudKit confirms them. Both shapes of a collection, the list
    /// and the account's own contribution, share it, since they share this queue.
    ///
    /// It is `@unchecked Sendable` for `FileStorage`, whose cache could hand one decoded value to two threads. Only
    /// this main-actor class reads and writes its file, so it never leaves the main actor.
    private struct Outbox: Codable, @unchecked Sendable {
        /// The collection's key, so `PublicStorage.sendPending()` can find the collection at launch.
        let key: String
        /// Each account's draft, by its user record name.
        var drafts: [String: Draft] = [:]
        /// The latest edit made before any refresh learned the account, which the next refresh gives to the account it
        /// learns.
        var unassigned: Draft?
    }

    /// What CloudKit last confirmed, kept in the caches folder so a later launch, or a new window, shows it at once,
    /// before its first refresh. It is `@unchecked Sendable` for the same reason as `Outbox`.
    private struct Kept: Codable, @unchecked Sendable {
        /// Each list, by its query's name.
        var lists: [String: [Entry]] = [:]
        /// The account whose own contribution `own` is, so another account's is never shown.
        var account: String?
        var own: Entry?
    }

    typealias Query = PublicStorageCloud<Element>.Query

    let cloud: PublicStorageCloud<Element>

    /// Each list read, by what it lists.
    private var lists: [Query: [Entry]] = [:]
    /// The account's own contribution as CloudKit last confirmed it, once read.
    private var own: Entry?
    private var isOwnKnown = false
    /// What went wrong at the last refresh of each list, or of the account's own contribution under `nil`.
    private var refreshErrors: [Query?: any Error] = [:]
    private var writeError: (any Error)?
    private var isOffline = false
    @ObservationIgnored private var isSending = false
    /// The drafts waiting to be sent, kept in the app's folder as `PublicStorage/<storage key>.json`. FileStorage tells
    /// observers of each change itself.
    @ObservationIgnored @FileStorage private var outbox: Outbox
    /// What CloudKit last confirmed, as `PublicStorage/<storage key>.json` in the caches folder. FileStorage tells
    /// observers of each change itself.
    @ObservationIgnored @FileStorage private var kept: Kept
    /// What a property has asked for, the lists by their queries and the account's own contribution as `nil`, which
    /// each refresh again when the app becomes active.
    @ObservationIgnored private var started: Set<Query?> = []
    /// The account's own edit waiting to be sent: one made before the account was known, which is always the newer,
    /// or else the account's draft.
    private var draft: Draft? { outbox.unassigned ?? PublicStorageRegistry.shared.account.flatMap { outbox.drafts[$0] } }
    private var refreshTasks: [Query?: Task<Void, Never>] = [:]
    @ObservationIgnored private var wakeup: Task<Void, Never>?
    @ObservationIgnored private var accountObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var activationObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var accountGeneration = 0
    @ObservationIgnored private var confirmedRevision = 0
    @ObservationIgnored private var retryCount = 0
    @ObservationIgnored private var sendAfter = Date.distantPast

    init(cloud: PublicStorageCloud<Element>) {
        self.cloud = cloud
        _outbox = FileStorage(wrappedValue: Outbox(key: cloud.identity), "\(Self.outboxes)/\(cloud.storageKey)")
        _kept = FileStorage(wrappedValue: Kept(), "\(Self.outboxes)/\(cloud.storageKey)", .caches)
        do {
            _ = try cloud.schema()
        } catch {
            writeError = error
            logFailure(error, during: "Preparing public storage")
        }
        accountObserver = observePublicStorage(.CKAccountChanged) { [weak self] in await self?.accountChanged() }
        activationObserver = observePublicStorage(appDidBecomeActive) { [weak self] in self?.refreshStarted() }
    }

    isolated deinit {
        wakeup?.cancel()
        for observer in [accountObserver, activationObserver].compactMap(\.self) { NotificationCenter.default.removeObserver(observer) }
    }

    /// The state of the list `query` reads, or of the account's own contribution when `nil`: a write needing attention
    /// or a failed refresh first, then a write waiting offline, then a write waiting or a refresh under way.
    func status(of query: Query?) -> PublicStorageStatus {
        if let error = writeError ?? refreshErrors[query] { return .error(error) }
        if draft != nil { return isOffline ? .offline : .syncing }
        return refreshTasks[query] != nil ? .syncing : .synced
    }

    /// Every other account's contribution, as `query` lists them, or as an earlier refresh kept them.
    func others(for query: Query) -> [Element] {
        (lists[query] ?? kept.lists[query.name] ?? []).map(\.value)
    }

    /// The account's own contribution with its draft applied, or as an earlier refresh kept it for the same account.
    func mine() -> Element? {
        if let draft { return draft.value }
        if isOwnKnown { return own?.value }
        let kept: Kept = kept
        return kept.account != nil && kept.account == PublicStorageRegistry.shared.account ? kept.own?.value : nil
    }

    /// Reads the list `query` lists, or the account's own contribution when `nil`, the first time a property asks for
    /// it, and marks it to read again each time the app becomes active.
    func start(_ query: Query?) {
        guard started.insert(query).inserted else { return }
        Task { await refresh(query) }
    }

    /// Queues `value` as the account's contribution, or its deletion when `nil`, and keeps it on disk at once. Before
    /// any refresh has learned the account, such as in a launch that never reached the network, it waits unassigned,
    /// and the first refresh that learns the account gives it to that account.
    func submit(_ value: Element?) {
        do {
            _ = try cloud.schema()
            let account: String? = PublicStorageRegistry.shared.account
            // A draft not yet sent keeps the base it started from, since the server has not seen it.
            let base: Entry? = account.flatMap { outbox.drafts[$0] }.map(\.base) ?? outbox.unassigned.map(\.base) ?? own
            let edit = Draft(revision: UUID(), value: value, modified: .now, base: base)
            if let account {
                outbox.drafts[account] = edit
                // This edit replaces one made before the account was known.
                outbox.unassigned = nil
            } else {
                outbox.unassigned = edit
            }
            writeError = nil
            retryCount = 0
            sendAfter = .now.addingTimeInterval(0.5)
            scheduleWrite()
        } catch {
            writeError = error
            logFailure(error, during: "Queueing a contribution")
        }
    }

    /// Reads the list `query` lists, or only the account's own contribution when `nil`, and retries a waiting write.
    /// Every refresh reads the account's own contribution too, by its name, which is cheap.
    func refresh(_ query: Query?) async {
        if let running = refreshTasks[query] {
            await running.value
            return
        }
        let generation = accountGeneration
        let task = Task { await load(query, generation: generation) }
        refreshTasks[query] = task
        await task.value
        if generation == accountGeneration {
            refreshTasks[query] = nil
        }
    }

    /// Reads again everything a property has asked for, since the app may have been away from the network.
    private func refreshStarted() {
        for query in started { Task { await refresh(query) } }
    }

    private func load(_ query: Query?, generation: Int) async {
        do {
            _ = try cloud.schema()
            let account: String? = try await currentAccount()
            guard generation == accountGeneration else { return }
            if account != PublicStorageRegistry.shared.account {
                PublicStorageRegistry.shared.account = account
                writeError = nil
            }
            // An edit made before the account was known is that account's newest, and starts from the base of any
            // draft the account already had.
            if let account, var unassigned = outbox.unassigned {
                if let earlier = outbox.drafts[account] { unassigned.base = earlier.base }
                outbox.drafts[account] = unassigned
                outbox.unassigned = nil
            }
            let revision = confirmedRevision
            var read: Entry? = nil
            if let account { read = try await cloud.own(account: account, schema: cloud.schema()) }
            guard generation == accountGeneration else { return }
            // A save confirmed meanwhile is newer than what this read.
            if revision == confirmedRevision {
                own = read
                isOwnKnown = true
                kept.account = account
                kept.own = read
            }
            if let query {
                let others: [Entry] = try await cloud.others(account: account, query: query)
                guard generation == accountGeneration else { return }
                lists[query] = others
                kept.lists[query.name] = others
                publicStorageLogger.debug("CloudKit refresh succeeded. Contributions: \(others.count, privacy: .public)")
            }
            isOffline = false
            refreshErrors[query] = nil
        } catch {
            guard generation == accountGeneration else { return }
            refreshErrors[query] = error
            if (error as? CKError)?.code == .networkUnavailable { isOffline = true }
            logFailure(error, during: "Refreshing from CloudKit")
            if outbox.unassigned != nil {
                // The account is still not known, so the edit waiting for it asks again later.
                retryCount = min(retryCount + 1, 6)
                sendAfter = .now.addingTimeInterval(Double(1 << retryCount))
            }
        }
        if draft != nil, wakeup == nil {
            if PublicStorageRegistry.shared.account == nil, refreshErrors[query] == nil {
                // No one is signed in, so the edit waits, still on disk, until an account change refreshes again.
                writeError = CKError(.notAuthenticated)
                logFailure(CKError(.notAuthenticated), during: "Queueing a contribution")
            } else {
                scheduleWrite()
            }
        }
    }

    private func accountChanged() async {
        accountGeneration += 1
        for task in refreshTasks.values { task.cancel() }
        wakeup?.cancel()
        wakeup = nil
        PublicStorageRegistry.shared.account = nil
        own = nil
        isOwnKnown = false
        kept = Kept()
        writeError = nil
        // Each list left out the old account's own contribution, and lists the new one's.
        let queries: [Query] = Array(lists.keys)
        refreshTasks = [:]
        await refresh(nil)
        for query in queries { await refresh(query) }
    }

    private func currentAccount() async throws -> String? {
        do {
            return try await cloud.cloudContainer.userRecordID().recordName
        } catch let error as CKError where error.code == .notAuthenticated {
            return nil
        }
    }

    private func scheduleWrite() {
        wakeup?.cancel()
        wakeup = Task {
            do {
                try await Task.sleep(for: .seconds(max(0, sendAfter.timeIntervalSinceNow)))
            } catch {
                return
            }
            wakeup = nil
            await write()
        }
    }

    private func write() async {
        // An edit made before the account was known waits for a refresh to learn it, which schedules the next try.
        if outbox.unassigned != nil {
            await refresh(nil)
            return
        }
        guard !isSending, let account = PublicStorageRegistry.shared.account, let draft else { return }
        let generation = accountGeneration
        let operation = draft.value == nil ? "CloudKit delete" : "CloudKit save"
        isSending = true
        writeError = nil
        defer {
            isSending = false
            if let current = self.draft, generation != accountGeneration || current.revision != draft.revision {
                scheduleWrite()
            }
        }
        do {
            let saved = try await cloud.send(draft.value, modified: draft.modified, base: draft.base, account: account)
            guard generation == accountGeneration, PublicStorageRegistry.shared.account == account else { return }
            publicStorageLogger.debug("\(operation, privacy: .public) succeeded")
            own = saved
            isOwnKnown = true
            confirmedRevision += 1
            retryCount = 0
            isOffline = false
            if outbox.drafts[account]?.revision == draft.revision {
                outbox.drafts.removeValue(forKey: account)
            } else {
                // A later edit made while this one was in flight now starts from what was just saved.
                outbox.drafts[account]?.base = saved
            }
        } catch {
            guard generation == accountGeneration, PublicStorageRegistry.shared.account == account else { return }
            logFailure(error, during: operation)
            let cloudError = error as? CKError
            isOffline = cloudError?.code == .networkUnavailable
            guard self.draft?.revision == draft.revision else { return }
            switch cloudError?.code {
            case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited,
                 .zoneBusy, .serverResponseLost, .serverRecordChanged:
                retryCount = min(retryCount + 1, 6)
                let delay = max(Double(1 << retryCount), cloudError?.retryAfterSeconds ?? 0)
                sendAfter = .now.addingTimeInterval(delay)
                publicStorageLogger.debug("Retrying \(operation, privacy: .public) in \(delay, privacy: .public) seconds")
                scheduleWrite()
            default:
                writeError = error
            }
        }
    }

    private func logFailure(_ error: any Error, during operation: String) {
        let details = error as NSError
        publicStorageLogger.error("\(operation, privacy: .public) failed with \(details.domain, privacy: .public) code \(details.code, privacy: .public)")
    }

    /// The key of each collection of `Element` with an edit still waiting on this device, in any account, such as
    /// one made offline in an earlier launch.
    static func pendingKeys() -> [String] {
        do {
            let folder: URL = FileManager.default.url(for: .app).appending(path: outboxes, directoryHint: .isDirectory)
            let files: [URL] = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            return files.compactMap { file in
                // A collection of another type may decode too, but its file is named for that type.
                guard let outbox = try? JSONDecoder().decode(Outbox.self, from: Data(contentsOf: file)),
                      file.lastPathComponent == PublicStorageCloud<Element>(identity: outbox.key).storageKey + ".json",
                      outbox.unassigned != nil || !outbox.drafts.isEmpty
                else { return nil }
                return outbox.key
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        } catch {
            publicStorageLogger.error("Listing waiting edits failed: \(String(describing: error), privacy: .public)")
            return []
        }
    }

    /// The folder in the app's folder holding every collection's outbox, as `<storage key>.json`.
    static var outboxes: String { "PublicStorage" }
}

/// Posted when the app becomes active, on each platform.
@MainActor private let appDidBecomeActive: Notification.Name = {
    #if os(macOS)
    NSApplication.didBecomeActiveNotification
    #elseif os(watchOS)
    WKApplication.didBecomeActiveNotification
    #else
    UIApplication.didBecomeActiveNotification
    #endif
}()

/// Runs `onChange` on the main actor each time the notification is posted.
private func observePublicStorage(
    _ name: Notification.Name, _ onChange: @escaping @MainActor @Sendable () async -> Void
) -> any NSObjectProtocol {
    NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
        Task { await onChange() }
    }
}
