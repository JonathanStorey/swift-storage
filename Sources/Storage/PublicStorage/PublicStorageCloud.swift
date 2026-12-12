import CloudKit
import CryptoKit
import Foundation
import os
import Versioning

/// One public collection of `Element` values in the public database, where each iCloud account has at most one record,
/// named for the account, so no other account can write it.
///
/// Records use `CKRecordEncoder`'s fields, the same as every record this package writes, with the collection's
/// name in `collectionField` and the time of the edit in `modifiedField`, as a database value's record has it.
@MainActor
struct PublicStorageCloud<Element: Codable> {
    struct Entry: Codable {
        let name: String
        let date: Date
        let value: Element
        /// When the value was last edited, as its `CKRecord.modifiedField` holds, or else when CloudKit saved it.
        let modified: Date?
        /// The record's system fields, kept for the account's own contribution only, so its next save updates the
        /// record that edit started from.
        let tag: CKRecord.SystemFields?
    }

    let identity: String
    /// The name of the files that keep the collection on this device.
    let storageKey: String
    /// The app's default container when `nil`, made only when a request needs it.
    private let container: CKContainer?

    init(identity: String, container: CKContainer? = nil) {
        self.identity = identity
        self.container = container
        self.storageKey = Self.digest([String(describing: Element.self), identity])
    }

    var cloudContainer: CKContainer { container ?? .default() }
    private var database: CKDatabase { cloudContainer.publicCloudDatabase }
    /// The value of `collectionField` on every record of this collection.
    var collection: String { Self.digest([identity]) }

    /// The schema of `Element`, whose title names the record type.
    ///
    /// - Throws: `EncodingError.invalidValue` when `Element` is not a named type, is named `Users`, which CloudKit keeps
    ///   for itself, or holds what the public database cannot, such as an `@Encrypted` property.
    func schema() throws -> JSONSchema {
        let schema: JSONSchema = try JSONSchema(for: Element.self)
        let recordType: CKRecord.RecordType = schema.title ?? ""
        guard CKRecord.accepts(name: recordType), recordType != "Users" else {
            throw EncodingError.invalidValue(recordType, .init(codingPath: [], debugDescription: "\(recordType) cannot be used as a CloudKit record type."))
        }
        try schema.checkPublicRecord()
        return schema
    }

    /// The record name of `account`'s contribution, which only that account can create or change.
    func name(for account: String) -> String {
        Self.digest([String(describing: Element.self), identity, account])
    }

    /// Which contributions a list holds, and in what order.
    struct Query: Hashable {
        /// The property sorted by, a top-level one with a CloudKit field type, or `nil` for creation order.
        let sort: PartialKeyPath<Element>?
        let order: SortOrder
        /// The most contributions listed, or `nil` for all.
        let limit: Int?

        /// A name for the list, unique among a collection's lists, to keep it on this device under.
        var name: String {
            "\(sort.map { String(describing: $0) } ?? "created").\(order == .forward ? "forward" : "reverse").\(limit.map(String.init) ?? "all")"
        }
    }

    /// Every other account's readable contribution, as `query` lists them, leaving out `account`'s own, and the
    /// signed-in account's own while `account` is not known yet, since CloudKit names its creator
    /// `CKCurrentUserDefaultName`. A record that fails to arrive or to decode is left out, and the rest still load.
    ///
    /// Without a sort, every contribution is read and ordered by creation date here, so the query needs no sortable
    /// index. With one, CloudKit sorts and stops at the limit, asking for one more in case one is the account's own.
    func others(account: String?, query: Query) async throws -> [Entry] {
        let schema: JSONSchema = try schema()
        let request = CKQuery(recordType: schema.title ?? "", predicate: NSPredicate(format: "%K == %@", CKRecord.collectionField, collection))
        if let sort = query.sort {
            request.sortDescriptors = [NSSortDescriptor(key: try field(sorting: sort, schema: schema), ascending: query.order == .forward)]
        }
        let own: String? = account.map { name(for: $0) }
        let wanted: Int = query.limit ?? .max
        var entries: [Entry] = [], names: Set<String> = []
        var page = try await database.records(matching: request, resultsLimit: query.limit.map { $0 + 1 } ?? CKQueryOperation.maximumResults)
        while true {
            for (id, result) in page.matchResults where entries.count < wanted {
                switch result {
                case .success(let record):
                    guard let entry = entry(from: record, account: account, schema: schema), entry.name != own,
                          names.insert(entry.name).inserted else { continue }
                    entries.append(entry)
                case .failure(let error):
                    publicStorageLogger.error("Reading \(id.recordName, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                }
            }
            guard entries.count < wanted, let cursor = page.queryCursor else { break }
            try Task.checkCancellation()
            page = try await database.records(continuingMatchFrom: cursor, resultsLimit: query.limit.map { $0 + 1 - entries.count } ?? CKQueryOperation.maximumResults)
        }
        if query.sort == nil {
            entries.sort { $0.date == $1.date ? $0.name < $1.name : $0.date < $1.date }
            if query.order == .reverse { entries.reverse() }
        }
        return entries
    }

    /// The field CloudKit sorts by for `keyPath`: a top-level stored property with a single CloudKit field value.
    ///
    /// - Throws: `EncodingError.invalidValue` for any other key path, such as a computed or nested property, a list,
    ///   or a `Decimal`, which CloudKit holds as text.
    func field(sorting keyPath: PartialKeyPath<Element>, schema: JSONSchema) throws -> String {
        guard let path = JSONRepresentation.Path(keyPath: keyPath), path.count == 1, case .key(let name) = path[0],
              CKRecord.accepts(fieldName: name), name != "json", schema.properties?[name]?.isSortableField == true
        else {
            let message = "PublicStorage can sort \(Element.self) only by a stored top-level property CloudKit holds as one number, string or date, not by \(keyPath)."
            assertionFailure(message)
            throw EncodingError.invalidValue(keyPath, .init(codingPath: [], debugDescription: message))
        }
        return name
    }

    /// `account`'s contribution, read directly by its name, or `nil` when it has none.
    func own(account: String, schema: JSONSchema) async throws -> Entry? {
        do {
            let record: CKRecord = try await database.record(for: CKRecord.ID(recordName: name(for: account)))
            return entry(from: record, account: account, schema: schema)
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
    }

    /// Saves `value` as `account`'s contribution, edited at `modified` from `base`, the contribution it started from,
    /// or deletes it when `nil`, and returns what CloudKit saved.
    ///
    /// The record is saved only when unchanged since `base`. When another of the account's devices changed it since,
    /// the two merge as the database merges a value: a key changed on one side keeps that change, a key changed on
    /// both goes to the later edit, and to this one when either date is missing or they are equal, and `Mergeable`
    /// values merge by their own rule. The merge is saved at once, unless it is what CloudKit already has. A
    /// contribution deleted elsewhere is saved again, since the edit is newer. A deletion always stands.
    ///
    /// - Throws: `CKError(.notAuthenticated)` when the signed-in account is no longer `account`, so a draft never goes
    ///   out under another account, which could then claim `account`'s name.
    func send(_ value: Element?, modified: Date, base: Entry?, account: String) async throws -> Entry? {
        let id = CKRecord.ID(recordName: name(for: account))
        // A base read under another account, such as one shown before the account was known, is not this record's.
        let base: Entry? = base?.name == id.recordName ? base : nil
        guard try await cloudContainer.userRecordID().recordName == account else { throw CKError(.notAuthenticated) }
        try Task.checkCancellation()
        guard var value else {
            do {
                _ = try await database.deleteRecord(withID: id)
            } catch let error as CKError where error.code == .unknownItem {
                // Already gone, which is what the deletion asked for.
            }
            return nil
        }
        let schema: JSONSchema = try schema()
        var modified: Date = modified
        // The record this edit started from, so CloudKit refuses the save when it changed since.
        var record: CKRecord = base?.tag.map(CKRecord.init(systemFields:)) ?? CKRecord(recordType: schema.title ?? "", recordID: id)
        // Each conflict merges and saves again, and a few in a row mean another device keeps saving: a later write
        // tries again.
        for _ in 0..<3 {
            try encode(value, into: record, modified: modified, schema: schema)
            do {
                let saved = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false)
                guard let result = saved.saveResults[id] else { throw CKError(.internalError) }
                return entry(from: try result.get(), account: account, schema: schema)
            } catch let error as CKError where error.code == .unknownItem {
                record = CKRecord(recordType: schema.title ?? "", recordID: id)
            } catch let error as CKError where error.code == .serverRecordChanged {
                guard let server = error.serverRecord, let theirs = entry(from: server, account: account, schema: schema) else { throw error }
                let strategy = DefaultMerge<Element>(favoring: theirs.modified.map { $0 > modified } == true ? .theirs : .ours)
                let merged: Element
                do {
                    if let base {
                        merged = try strategy.merge(base: base.value, ours: value, theirs: theirs.value)
                    } else {
                        // Made on two devices before either saved, with no common ancestor.
                        merged = try strategy.merge(ours: value, theirs: theirs.value)
                    }
                } catch {
                    merged = value
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                if try encoder.encode(merged) == encoder.encode(theirs.value) { return theirs }
                value = merged
                modified = max(modified, theirs.modified ?? modified)
                record = server
            }
        }
        throw CKError(.serverRecordChanged)
    }

    /// Sets `record`'s fields to `value`, edited at `modified`, clearing every declared field without a value, so
    /// saving the record clears what `value` no longer has.
    func encode(_ value: Element, into record: CKRecord, modified: Date, schema: JSONSchema) throws {
        do {
            _ = try CKRecordEncoder().encode(JSONEncoder().encode(value), into: record, schema: schema, clearing: true)
            record[CKRecord.collectionField] = collection as NSString
            record[CKRecord.modifiedField] = modified as NSDate
        } catch {
            assertionFailure("PublicStorage could not encode \(Element.self): \(error)")
            throw error
        }
    }

    /// The contribution `record` holds, or `nil` when it is not one: a record belongs only at the name of the account
    /// that created it. CloudKit names the signed-in account's own records' creator `CKCurrentUserDefaultName` rather
    /// than its user record name, so that one counts as `account`.
    func entry(from record: CKRecord, account: String?, schema: JSONSchema) -> Entry? {
        guard let creator = record.creatorUserRecordID?.recordName,
              let owner = creator == CKCurrentUserDefaultName ? account : creator,
              record.recordID.recordName == name(for: owner),
              let date = record.creationDate
        else { return nil }
        do {
            let value: Element = try JSONDecoder().decode(Element.self, from: CKRecordDecoder().decode(record, schema: schema))
            return Entry(name: record.recordID.recordName, date: date, value: value,
                         modified: record[CKRecord.modifiedField] as? Date ?? record.modificationDate,
                         tag: owner == account ? record.systemFields : nil)
        } catch {
            publicStorageLogger.error("Decoding \(record.recordID.recordName, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// A SHA-256 hex digest of `parts`, each prefixed with its length so no two lists share one. It is 64 ASCII
    /// characters, always a valid record name.
    private static func digest(_ parts: [String]) -> String {
        var hash = SHA256()
        for part in parts {
            hash.update(data: Data("\(part.utf8.count):".utf8))
            hash.update(data: Data(part.utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

extension PublicStorageCloud.Entry: Sendable where Element: Sendable {}

let publicStorageLogger = Logger(subsystem: "Storage", category: "PublicStorage")

extension CKRecord {
    /// The field naming the public collection a `PublicStorage` record belongs to, which its query filters on.
    static let collectionField: CKRecord.FieldKey = "SD_collection"

    /// The field holding when the value was last edited on the device that saved it, so the later edit wins where two
    /// devices changed one property.
    static let modifiedField: CKRecord.FieldKey = "SD_modified"
}
