public import CloudKit
public import SwiftUI
import Foundation
public import Versioning

/// The state of a `@PublicStorage` property: of the account's own contribution, and of the list it reads.
public enum PublicStorageStatus: Sendable {
    /// Nothing is pending and the last refresh succeeded.
    case synced
    /// A refresh is under way.
    case loading
    /// The account's own edit is waiting to be sent, in flight, or scheduled for another attempt.
    case syncing
    /// The account's own edit is waiting for a network connection.
    case offline
    /// A write or the last refresh needs attention.
    case error(any Error)
}

/// What a `@PublicStorage` property can hold: a list of every other account's contributions, or the account's own one.
public protocol PublicStorageValue: DiffableByElement where Element: Codable & Sendable {
    /// What a `@PublicStorage` property holding this value gives as `$`.
    associatedtype Projection

    /// The property reading the default collection, which `@PublicStorage()` makes.
    @MainActor static func defaultStorage() -> PublicStorage<Self>
}

extension Array: PublicStorageValue where Element: Codable & Sendable {
    public typealias Projection = PublicStorageStatus

    @MainActor public static func defaultStorage() -> PublicStorage<Self> { PublicStorage("") }
}

extension Optional: PublicStorageValue where Wrapped: Codable & Sendable {
    public typealias Projection = Binding<Wrapped?>

    @MainActor public static func defaultStorage() -> PublicStorage<Self> { PublicStorage("") }
}

/// A collection in the app's public CloudKit database, where each iCloud account has at most one contribution, read
/// as every other account's contributions or as the account's own, by the property's type:
///
/// ```swift
/// @PublicStorage("post-1") private var others: [Like]   // $others: PublicStorageStatus
/// @PublicStorage("post-1") private var mine: Like?      // $mine: Binding<Like?>, where nil deletes it
///
/// Text("\(others.count + (mine == nil ? 0 : 1)) likes")
/// ```
///
/// The list never holds the account's own contribution, so a view shows and counts it through `mine`. The list changes
/// only when it refreshes. `mine` changes at once, and its edits are sent shortly after. Both properties of one key
/// and type share one queue of writes, in every window.
///
/// Without a key, such as `@PublicStorage private var mine: Like?`, the property reads the type's default collection.
@MainActor @propertyWrapper
public struct PublicStorage<Value: PublicStorageValue>: DynamicProperty {
    typealias Query = PublicStorageCloud<Value.Element>.Query

    @Environment(\.scenePhase) private var scenePhase
    @SceneStorage private var data: Data
    @State private var viewState = ViewState()

    private let cloud: PublicStorageCloud<Value.Element>
    /// The list this reads, or `nil` for the account's own contribution.
    private let query: Query?
    /// The value: the list, or the account's own contribution.
    private let read: @MainActor (PublicStorageSync<Value.Element>, Data) -> Value
    /// `$`: the status for a list, or a `Binding` for the account's own contribution.
    private let project: @MainActor (PublicStorageSync<Value.Element>, Binding<Data>) -> Value.Projection

    public var wrappedValue: Value {
        read(sync, data)
    }

    public var projectedValue: Value.Projection {
        project(sync, $data)
    }

    /// The state of the account's own contribution, and of the list this reads.
    public var status: PublicStorageStatus {
        sync.status(of: query)
    }

    /// Reads the collection again, and gives a waiting write another try.
    public func refresh() async {
        sync.restore(data, for: query)
        await sync.refresh(query)
        Self.keep(sync, query, in: $data)
    }

    /// Sends the account's own edits to every collection of `Value.Element` still waiting on this device, such as likes
    /// made offline in an earlier launch. Call it once at launch, as `PublicStorage<Like?>.sendPending()`, since a
    /// waiting edit otherwise goes out only once a view shows its collection again. Each is sent, or retried until
    /// it is, in the background.
    public static func sendPending() {
        for key in PublicStorageSync<Value.Element>.pendingKeys() {
            let sync: PublicStorageSync<Value.Element> = PublicStorageRegistry.shared.sync(for: PublicStorageCloud(identity: key))
            // The refresh learns the account and schedules the write, which holds the queue until CloudKit confirms it.
            Task {
                sync.restore(Data(), for: nil)
                await sync.refresh(nil)
            }
        }
    }

    /// The type's default collection, as a list or the account's own contribution by the property's type. It lets a
    /// property be written with no arguments at all, so a view's initializer never needs it.
    public init() {
        self = Value.defaultStorage()
    }

    /// Every other account's contribution to the collection `key`, oldest first, all of them.
    public init<Element>(_ key: String) where Value == [Element] {
        self.init(key, list: Query(sort: nil, order: .forward, limit: nil))
    }

    /// Every other account's contribution to the collection `key`, sorted by `sort` in `order`, at most `limit` of them,
    /// which CloudKit sorts and limits, so a long collection is not read whole.
    ///
    /// `sort` must name a stored top-level property CloudKit holds as one number, string or date. Before release,
    /// mark its field sortable when deploying the schema.
    public init<Element, Sorted: Comparable>(_ key: String = "", sort: KeyPath<Element, Sorted>, order: SortOrder = .forward, limit: Int? = nil)
    where Value == [Element] {
        self.init(key, list: Query(sort: sort, order: order, limit: limit))
    }

    /// The list `query` reads from the collection `key`.
    private init<Element>(_ key: String, list query: Query) where Value == [Element] {
        self.init(key, query: query, read: { sync, cached in sync.others(for: query, cached: cached) },
                  project: { sync, _ in sync.status(of: query) })
    }

    /// The account's own contribution to the collection `key`, read by its name. Set it through `$` to save it, or to
    /// `nil` to delete it.
    public init<Element>(_ key: String) where Value == Element? {
        self.init(key, query: nil, read: { sync, cached in sync.mine(cached: cached) }, project: { sync, storage in
            Binding(get: { @MainActor in sync.mine(cached: storage.wrappedValue) }, set: { @MainActor value in
                sync.submit(value)
                Self.keep(sync, nil, in: storage)
            })
        })
    }

    private init(_ key: String, query: Query?, read: @escaping @MainActor (PublicStorageSync<Value.Element>, Data) -> Value,
                 project: @escaping @MainActor (PublicStorageSync<Value.Element>, Binding<Data>) -> Value.Projection) {
        let cloud = PublicStorageCloud<Value.Element>(identity: key)
        self.cloud = cloud
        self.query = query
        self.read = read
        self.project = project
        _data = SceneStorage(wrappedValue: Data(), "Storage.PublicStorage.\(cloud.storageKey).\(query?.name ?? "mine")")
    }

    public nonisolated func update() {
        MainActor.assumeIsolated { updateOnMainActor() }
    }

    private var sync: PublicStorageSync<Value.Element> {
        if let current = viewState.sync, current.cloud.storageKey == cloud.storageKey {
            return current
        }
        let current = PublicStorageRegistry.shared.sync(for: cloud)
        viewState.sync = current
        return current
    }

    private func updateOnMainActor() {
        let (sync, query, storage) = (sync, query, $data)
        // A new collection or list reads afresh.
        let key = "\(cloud.storageKey).\(query?.name ?? "mine")"
        let reload = viewState.key != key || (scenePhase == .active && viewState.phase != .active)
        viewState.key = key
        viewState.phase = scenePhase
        // Only a new key or a return to `.active` has anything to restore or reload.
        guard reload else { return }
        Task { @MainActor in
            guard viewState.key == key else { return }
            sync.restore(storage.wrappedValue, for: query)
            await sync.refresh(query)
            guard viewState.key == key else { return }
            Self.keep(sync, query, in: storage)
        }
    }

    /// Keeps what the view shows in its scene's storage, so it shows at once when the scene returns.
    private static func keep(_ sync: PublicStorageSync<Value.Element>, _ query: Query?, in storage: Binding<Data>) {
        if let snapshot = sync.snapshot(for: query), snapshot != storage.wrappedValue {
            storage.wrappedValue = snapshot
        }
    }

    private final class ViewState {
        var sync: PublicStorageSync<Value.Element>?
        var key: String?
        var phase: ScenePhase?
    }
}

/// Multiple windows showing the same collection share one write queue, and every collection shares the account.
@MainActor
final class PublicStorageRegistry {
    static let shared = PublicStorageRegistry()

    /// The signed-in account's user record name, as the last refresh learned it, kept across launches so an edit made
    /// offline goes to the account at once. `nil` until a refresh learns it, and while no one is signed in.
    var account: String? = UserDefaults.standard.string(forKey: PublicStorageRegistry.accountKey) {
        didSet { UserDefaults.standard.set(account, forKey: PublicStorageRegistry.accountKey) }
    }

    private static let accountKey = "Storage.PublicStorage.account"

    private struct Key: Hashable {
        let scope: String
        let element: ObjectIdentifier
    }

    private final class Reference {
        weak var value: AnyObject?
        init(_ value: AnyObject) { self.value = value }
    }

    private var sessions: [Key: Reference] = [:]

    func sync<Element: Codable & Sendable>(for cloud: PublicStorageCloud<Element>) -> PublicStorageSync<Element> {
        let key = Key(scope: cloud.storageKey, element: ObjectIdentifier(Element.self))
        if let current = sessions[key]?.value as? PublicStorageSync<Element> { return current }
        sessions = sessions.filter { $0.value.value != nil }
        let current = PublicStorageSync(cloud: cloud)
        sessions[key] = Reference(current)
        return current
    }
}

extension PublicStorage where Value.Element: Equatable {
    /// Plays a contribution's life against the public database of `container`, in the collection `key`, and returns
    /// what went wrong, and a note on each step, such as the creator CloudKit reports for the account's own record.
    ///
    /// It saves `first` and reads it back by name. It lists the collection, unsorted and then sorted by `sort` with a
    /// limit, each of which must run and leave the account's own contribution out. It saves `second` over it, then
    /// `third` as another of the account's devices would, edited from `first` without having seen `second`, which must
    /// merge with `second` into `merged`. Then it deletes the contribution.
    @_spi(Testing)
    public static func check(_ first: Value.Element, then second: Value.Element, meanwhile third: Value.Element,
                             merging merged: Value.Element, sortedBy sort: PartialKeyPath<Value.Element>,
                             key: String, in container: CKContainer) async -> (problems: [String], notes: [String]) {
        let cloud = PublicStorageCloud<Value.Element>(identity: key, container: container)
        var problems: [String] = [], notes: [String] = []
        do {
            let schema: JSONSchema = try cloud.schema()
            let account: String = try await container.userRecordID().recordName
            let id = CKRecord.ID(recordName: cloud.name(for: account))
            let original: PublicStorageCloud<Value.Element>.Entry? = try await cloud.send(first, modified: .now, base: nil, account: account)
            if original?.value != first { problems.append("The save answered \(String(describing: original?.value)), not \(first).") }
            let record: CKRecord = try await container.publicCloudDatabase.record(for: id)
            notes.append("CloudKit names the account's own record's creator \(record.creatorUserRecordID?.recordName ?? "nil"); the account is \(account).")
            let own: Value.Element? = try await cloud.own(account: account, schema: schema)?.value
            if own != first { problems.append("Reading the contribution by name found \(String(describing: own)), not \(first).") }
            // The query lists a new record only once CloudKit has indexed it, so wait until it lists the account's own,
            // and only then check that each list leaves it out.
            let request = CKQuery(recordType: schema.title ?? "", predicate: NSPredicate(format: "%K == %@", CKRecord.collectionField, cloud.collection))
            let start: ContinuousClock.Instant = .now
            var isIndexed = false
            while !isIndexed, ContinuousClock.now - start < .seconds(45) {
                isIndexed = try await container.publicCloudDatabase.records(matching: request).matchResults.contains { $0.0 == id }
                if !isIndexed { try await Task.sleep(for: .seconds(3)) }
            }
            notes.append(isIndexed ? "The query listed the new record after \(ContinuousClock.now - start)." : "The query had not listed the new record after 45 seconds.")
            for query in [Query(sort: nil, order: .forward, limit: nil), Query(sort: sort, order: .reverse, limit: 5)] {
                do {
                    let listed: [Value.Element] = try await cloud.others(account: account, query: query).map(\.value)
                    notes.append("The query \(query.name) listed \(listed.count) other contribution(s).")
                    if listed.contains(first) { problems.append("The query \(query.name) listed the account's own contribution.") }
                } catch {
                    problems.append("The query \(query.name) failed: \(error)")
                }
            }
            let edited: Value.Element? = try await cloud.send(second, modified: .now, base: original, account: account)?.value
            var reread: Value.Element? = try await cloud.own(account: account, schema: schema)?.value
            if edited != second || reread != second {
                problems.append("After the edit, the save answered \(String(describing: edited)) and a read found \(String(describing: reread)), not \(second).")
            }
            let stale: Value.Element? = try await cloud.send(third, modified: .now, base: original, account: account)?.value
            reread = try await cloud.own(account: account, schema: schema)?.value
            if stale != merged || reread != merged {
                problems.append("After an edit from a device that missed the last one, the save answered \(String(describing: stale)) and a read found \(String(describing: reread)), not \(merged).")
            }
            _ = try await cloud.send(nil, modified: .now, base: nil, account: account)
            if let left = try await cloud.own(account: account, schema: schema)?.value {
                problems.append("After the deletion, a read still found \(left).")
            }
        } catch {
            problems.append("The check threw \(error)")
        }
        return (problems, notes)
    }
}
