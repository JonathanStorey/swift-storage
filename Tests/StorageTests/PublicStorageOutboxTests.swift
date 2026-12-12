import Foundation
@testable import Storage
import Testing

/// The drafts `PublicStorage` keeps on disk, read the way a later launch reads them, which never needs CloudKit itself.
@MainActor
struct PublicStorageOutboxTests {
    private struct Like: Codable, Equatable {
        let emoji: String
    }

    /// Another type whose contributions decode from a `Like`'s, so only the file's name tells them apart.
    private struct Reaction: Codable {
        let emoji: String
    }

    /// Writes `json` as the outbox of the `Like` collection `key`, as an earlier launch left it, and returns its file.
    private func writeOutbox(_ json: String, key: String) throws -> URL {
        // Written before any FileStorage reads it, as an earlier launch would have.
        let file: URL = FileManager.default.url(for: .app)
            .appending(path: "\(PublicStorageSync<Like>.outboxes)/\(PublicStorageCloud<Like>(identity: key).storageKey).json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: file)
        return file
    }

    @Test func anEditMadeBeforeTheAccountWasKnownWaitsForTheNextLaunch() throws {
        let key: String = UUID().uuidString
        let file: URL = try writeOutbox(#"""
            {"key":"\#(key)","drafts":{},"unassigned":{"revision":"\#(UUID().uuidString)","value":{"emoji":"👍"},"modified":0}}
            """#, key: key)
        defer { try? FileManager.default.removeItem(at: file) }

        #expect(PublicStorageSync<Like>.pendingKeys().contains(key), "sendPending() finds the collection by the key its outbox keeps.")
        #expect(!PublicStorageSync<Reaction>.pendingKeys().contains(key), "Another type's collections are not this one's.")
        let relaunched = PublicStorageSync<Like>(cloud: PublicStorageCloud(identity: key))
        #expect(relaunched.mine(cached: Data()) == Like(emoji: "👍"), "The edit shows at once, before any refresh.")
    }

    @Test func anAccountsDraftWaitsForTheNextLaunch() throws {
        let key: String = UUID().uuidString
        let file: URL = try writeOutbox(#"""
            {"key":"\#(key)","drafts":{"_account":{"revision":"\#(UUID().uuidString)","modified":0}}}
            """#, key: key)
        defer { try? FileManager.default.removeItem(at: file) }

        #expect(PublicStorageSync<Like>.pendingKeys().contains(key), "A deletion waiting under a known account is found too.")
    }

    @Test func aSentOutboxIsNotPending() throws {
        let key: String = UUID().uuidString
        let file: URL = try writeOutbox(#"{"key":"\#(key)","drafts":{}}"#, key: key)
        defer { try? FileManager.default.removeItem(at: file) }

        #expect(!PublicStorageSync<Like>.pendingKeys().contains(key))
    }
}
