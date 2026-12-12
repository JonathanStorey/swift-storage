import CloudKit
import Foundation
@testable import Storage
import Testing

/// The records `PublicStorage` writes, which never need CloudKit itself.
@MainActor
struct PublicStorageCodecTests {
    private struct Detail: Codable, Equatable {
        let title: String
    }

    private struct Like: Codable, Equatable {
        let count: Int
        let created: Date
        let tags: [String]
        let detail: Detail
        var note: String?
    }

    private struct Box<Value: Codable>: Codable {
        let value: Value
    }

    private struct Users: Codable {
        let name: String
    }

    private struct Secret: Codable {
        @Encrypted var secret: String
    }

    @Test func aContributionUsesTheSameFieldsAsEveryOtherRecord() throws {
        let cloud = PublicStorageCloud<Like>(identity: "post-123")
        let schema = try cloud.schema()
        let value = Like(count: 4, created: Date(timeIntervalSinceReferenceDate: 123.456789), tags: ["one"], detail: Detail(title: "nested"))
        let record = CKRecord(recordType: "Like", recordID: CKRecord.ID(recordName: cloud.name(for: "_account")))
        let edited = Date(timeIntervalSinceReferenceDate: 1_000)
        try cloud.encode(value, into: record, modified: edited, schema: schema)

        #expect(record.recordType == "Like")
        #expect(record["count"] as? Int64 == 4)
        #expect(record["created"] as? Double == 123.456789, "Dates round-trip exactly.")
        #expect(record["tags"] as? [String] == ["one"])
        #expect(record["json"] as? String == #"{"detail":{"title":"nested"}}"#, "Nested values are readable text.")
        #expect(record[CKRecord.collectionField] is String)
        #expect(record[CKRecord.modifiedField] as? Date == edited, "The edit's time is kept, as a database value's record keeps it.")
        let decoded = try JSONDecoder().decode(Like.self, from: CKRecordDecoder().decode(record, schema: schema))
        #expect(decoded == value)
    }

    @Test func aWholeSaveClearsWhatTheValueNoLongerHas() throws {
        let cloud = PublicStorageCloud<Like>(identity: "post-123")
        let schema = try cloud.schema()
        let value = Like(count: 1, created: .now, tags: [], detail: Detail(title: ""), note: nil)
        let record = CKRecord(recordType: "Like", recordID: CKRecord.ID(recordName: cloud.name(for: "_account")))
        try cloud.encode(value, into: record, modified: .now, schema: schema)
        #expect(record.changedKeys().contains("note"), "A nil property is sent as cleared.")
    }

    @Test func namesDependOnTheTypeTheCollectionAndTheAccount() {
        let likes = PublicStorageCloud<Like>(identity: "post-123")
        let others = PublicStorageCloud<Like>(identity: "post-456")
        let details = PublicStorageCloud<Detail>(identity: "post-123")
        #expect(likes.name(for: "_a") != likes.name(for: "_b"))
        #expect(likes.name(for: "_a") != others.name(for: "_a"))
        #expect(likes.name(for: "_a") != details.name(for: "_a"))
        #expect(CKRecord.ID.accepts(name: likes.name(for: "_a")))
    }

    @Test func aRecordWithoutACreatorIsNoContribution() throws {
        let cloud = PublicStorageCloud<Detail>(identity: "post-123")
        let schema = try cloud.schema()
        let record = CKRecord(recordType: "Detail", recordID: CKRecord.ID(recordName: cloud.name(for: "_a")))
        try cloud.encode(Detail(title: "x"), into: record, modified: .now, schema: schema)
        #expect(cloud.entry(from: record, account: "_a", schema: schema) == nil)
    }

    @Test func aListSortsByTheFieldOfATopLevelProperty() throws {
        let cloud = PublicStorageCloud<Like>(identity: "post-123")
        let schema = try cloud.schema()
        #expect(try cloud.field(sorting: \Like.count, schema: schema) == "count")
        #expect(try cloud.field(sorting: \Like.created, schema: schema) == "created")
        #expect(try cloud.field(sorting: \Like.note, schema: schema) == "note")
    }

    @Test func eachListHasItsOwnName() {
        typealias Query = PublicStorageCloud<Like>.Query
        let names: Set<String> = [
            Query(sort: nil, order: .forward, limit: nil).name,
            Query(sort: \Like.count, order: .forward, limit: nil).name,
            Query(sort: \Like.count, order: .reverse, limit: nil).name,
            Query(sort: \Like.count, order: .reverse, limit: 5).name,
        ]
        #expect(names.count == 4)
    }

    @Test func typesThePublicDatabaseCannotHoldAreRefused() {
        #expect(throws: (any Error).self) { try PublicStorageCloud<Box<Int>>(identity: "x").schema() }
        #expect(throws: (any Error).self) { try PublicStorageCloud<Users>(identity: "x").schema() }
        #expect(throws: (any Error).self) { try PublicStorageCloud<Secret>(identity: "x").schema() }
    }
}
