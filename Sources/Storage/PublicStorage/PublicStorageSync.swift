import CloudKit
import Foundation
import Observation
import os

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

    /// The drafts of one collection, kept on disk until CloudKit confirms them.
    private struct Outbox: Codable {
        /// The collection's key, so `PublicStorage.sendPending()` can find the collection at launch.
        let key: String
        /// Each account's draft, by its user record name.
        var drafts: [String: Draft] = [:]
        /// The latest edit made before any refresh learned the account, which the next refresh gives to the account it
        /// learns.
        var unassigned: Draft?
    }

    /// What a view keeps to show at once when its scene returns: the list it shows, or the account's own contribution
    /// and its draft.
    private struct Snapshot: Codable {
        var others: [Entry]?
        var own: Entry?
        var draft: Draft?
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
    private var outbox: Outbox
    /// The account's own edit waiting to be sent: one made before the account was known, which is always the newer,
    /// or else the account's draft.
    private var draft: Draft? { outbox.unassigned ?? PublicStorageRegistry.shared.account.flatMap { outbox.drafts[$0] } }
    private var refreshTasks: [Query?: Task<Void, Never>] = [:]
    @ObservationIgnored private var wakeup: Task<Void, Never>?
    @ObservationIgnored private var accountObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var accountGeneration = 0
    @ObservationIgnored private var confirmedRevision = 0
    @ObservationIgnored private var retryCount = 0
    @ObservationIgnored private var sendAfter = Date.distantPast

    init(cloud: PublicStorageCloud<Element>) {
        self.cloud = cloud
        outbox = Outbox(key: cloud.identity)
        do {
            _ = try cloud.schema()
            let file = try outboxFile()
            if FileManager.default.fileExists(atPath: file.path) {
                outbox = try JSONDecoder().decode(Outbox.self, from: Data(contentsOf: file))
            }
        } catch {
            writeError = error
            logFailure(error, during: "Preparing public storage")
        }
    }

    isolated deinit {
        wakeup?.cancel()
        if let accountObserver { NotificationCenter.default.removeObserver(accountObserver) }
    }

    /// The state of the list `query` reads, or of the account's own contribution when `nil`: a write needing attention
    /// or a failed refresh first, then a write waiting, then a refresh under way.
    func status(of query: Query?) -> PublicStorageStatus {
        if let error = writeError ?? refreshErrors[query] { return .error(error) }
        if draft != nil { return isOffline ? .offline : .syncing }
        return refreshTasks[query] != nil ? .loading : .synced
    }

    /// Every other account's contribution, as `query` lists them, or as the view last kept them in `cached`.
    func others(for query: Query, cached: Data) -> [Element] {
        (lists[query] ?? Self.snapshot(cached)?.others ?? []).map(\.value)
    }

    /// The account's own contribution with its draft applied, or as the view last kept it in `cached`.
    func mine(cached: Data) -> Element? {
        if let draft { return draft.value }
        if isOwnKnown { return own?.value }
        let snapshot: Snapshot? = Self.snapshot(cached)
        return snapshot?.draft.map(\.value) ?? snapshot?.own?.value
    }

    /// What the view reading `query`, or the account's own contribution when `nil`, keeps for its scene.
    func snapshot(for query: Query?) -> Data? {
        let snapshot: Snapshot
        if let query {
            guard let others = lists[query] else { return nil }
            snapshot = Snapshot(others: others)
        } else {
            guard isOwnKnown || draft != nil else { return nil }
            snapshot = Snapshot(own: own, draft: draft)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(snapshot)
    }

    /// Starts from what the view kept in `cached` until a refresh replaces it, and follows account changes.
    func restore(_ cached: Data, for query: Query?) {
        if let snapshot = Self.snapshot(cached) {
            if let query, lists[query] == nil, let others = snapshot.others { lists[query] = others }
            if query == nil, !isOwnKnown, let kept = snapshot.own {
                own = kept
                isOwnKnown = true
            }
        }
        if accountObserver == nil {
            accountObserver = observePublicStorageAccount { [weak self] in await self?.accountChanged() }
        }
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
            try persist()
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

    private static func snapshot(_ cached: Data) -> Snapshot? {
        cached.isEmpty ? nil : try? JSONDecoder().decode(Snapshot.self, from: cached)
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
                try persist()
            }
            let revision = confirmedRevision
            var read: Entry? = nil
            if let account { read = try await cloud.own(account: account, schema: cloud.schema()) }
            guard generation == accountGeneration else { return }
            // A save confirmed meanwhile is newer than what this read.
            if revision == confirmedRevision {
                own = read
                isOwnKnown = true
            }
            if let query {
                let others: [Entry] = try await cloud.others(account: account, query: query)
                guard generation == accountGeneration else { return }
                lists[query] = others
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
            do { try persist() } catch {
                writeError = error
                logFailure(error, during: "Saving the local outbox")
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
            let files: [URL] = try FileManager.default.contentsOfDirectory(at: outboxes, includingPropertiesForKeys: nil)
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

    /// The folder holding every collection's outbox.
    private static var outboxes: URL {
        get throws {
            try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                .appending(path: "Storage/PublicStorage", directoryHint: .isDirectory)
        }
    }

    /// The file keeping this collection's drafts.
    func outboxFile() throws -> URL {
        try Self.outboxes.appending(path: cloud.storageKey + ".json", directoryHint: .notDirectory)
    }

    private func persist() throws {
        let file = try outboxFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(outbox).write(to: file, options: .atomic)
    }
}

private func observePublicStorageAccount(
    _ onChange: @escaping @MainActor @Sendable () async -> Void
) -> any NSObjectProtocol {
    NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: nil) { _ in
        Task { await onChange() }
    }
}
