import Foundation
import Observation
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import Storage

/// A type that is `FileRepresentable` but not `Codable`, kept as plain text.
private struct Note: Equatable, Sendable {
    var text: String
}

extension Note: FileRepresentable {
    static var contentType: UTType { .plainText }

    init(fileContents: Data) throws {
        self.init(text: try String(fileContents: fileContents))
    }

    func fileContents() -> Data {
        text.fileContents()
    }
}

@Suite struct FileStorageTests {

    #if os(macOS)
    @Test func absolutePathStopsTheApp() async {
        await #expect(processExitsWith: .failure) { _ = FileStorage<Int>(wrappedValue: 0, "/theme", .temp) }
    }
    #endif

    @Test func urlNamesTheFileInItsLocation() {
        let path: String = UUID().uuidString
        let storage: FileStorage<String> = FileStorage(wrappedValue: "", "Settings/\(path)", .caches)
        #expect(storage.url == FileManager.default.url(for: .caches).appending(path: "Settings/\(path).txt"))
    }

    @Test func readingTheURLIsToldWhenTheWriteReachesTheDisk() async {
        let storage: FileStorage<String> = FileStorage(wrappedValue: "", UUID().uuidString, .caches)
        await confirmation("The write reaching the disk tells what read the URL.") { saved in
            withObservationTracking { _ = storage.url } onChange: { saved() }
            storage.wrappedValue = "Dune"
            FileManager.CachedFile.flush()
        }
    }

    @Test func modifiedFollowsEachWriteToTheDisk() async throws {
        let storage: FileStorage<String> = FileStorage(wrappedValue: "", UUID().uuidString, .caches)
        #expect(storage.modified == nil, "Nothing is stored yet.")
        storage.wrappedValue = "Dune"
        FileManager.CachedFile.flush()
        let first: Date = try #require(storage.modified)
        try await Task.sleep(for: .milliseconds(50))
        storage.wrappedValue = "Arrakis"
        FileManager.CachedFile.flush()
        #expect(try #require(storage.modified) > first)
    }

    @Test func createdStaysThroughRewritesUntilTheFileIsRemoved() async throws {
        let storage: FileStorage<String?> = FileStorage(UUID().uuidString, .caches)
        #expect(storage.created == nil, "Nothing is stored yet.")
        storage.wrappedValue = "Dune"
        FileManager.CachedFile.flush()
        let first: Date = try #require(storage.created)
        try await Task.sleep(for: .milliseconds(50))
        storage.wrappedValue = "Arrakis"
        FileManager.CachedFile.flush()
        #expect(storage.created == first, "A rewrite is a modification.")
        storage.wrappedValue = nil
        FileManager.CachedFile.flush()
        #expect(storage.created == nil)
    }

    @Test func cachesKeepTheValue() {
        let storage: FileStorage<String> = FileStorage(wrappedValue: "", UUID().uuidString, .caches)
        storage.wrappedValue = "Dune"
        #expect(storage.wrappedValue == "Dune")
    }

    @Test func documentsHoldAnyValue() {
        let data: FileStorage<Data?> = FileStorage("\(UUID().uuidString).png", .documents)
        let number: FileStorage<Int?> = FileStorage(UUID().uuidString, .documents)
        #expect(data.wrappedValue == nil)
        #expect(number.wrappedValue == nil)
    }

    #if os(macOS)
    @Test func iCloudDriveKeepsDataOnTheDeviceWithoutAnAccount() {
        let storage: FileStorage<Data> = FileStorage(wrappedValue: Data(), "\(UUID().uuidString).pdf", .iCloudDrive)
        storage.wrappedValue = Data([4])
        #expect(storage.wrappedValue == Data([4]))
    }

    @Test func iCloudKeepsTheFileOnTheDeviceWithoutAnAccount() {
        let storage: FileStorage<Int> = FileStorage(wrappedValue: 0, UUID().uuidString, .iCloud)
        storage.wrappedValue = 4
        #expect(storage.wrappedValue == 4)
    }
    #endif

    #if os(macOS)
    @Test func pathWithHiddenNameStopsTheApp() async {
        await #expect(processExitsWith: .failure) { _ = FileStorage<Int>(wrappedValue: 0, "Settings/.theme", .temp) }
    }

    @Test func pathWithParentFolderStopsTheApp() async {
        await #expect(processExitsWith: .failure) { _ = FileStorage<Int>(wrappedValue: 0, "../theme", .temp) }
    }
    #endif

    @Test func wrappedValueAddsTheDefaultExtensionWhenOnlyAFolderHasADot() {
        let path: String = "Exports.2026/\(UUID().uuidString)"
        let storage: FileStorage<[Int]> = FileStorage(wrappedValue: [], path, .temp)
        storage.wrappedValue = [3]
        FileManager.CachedFile.flush()
        #expect((try? Data(contentsOf: URL.temporaryDirectory.appending(path: "\(path).json"))) == Data("[3]".utf8))
    }

    @Test func wrappedValueChangeNotifiesObservers() async {
        let storage: FileStorage<Int?> = FileStorage(UUID().uuidString, .temp)
        await confirmation { changed in
            withObservationTracking({ _ = storage.wrappedValue }, onChange: { changed() })
            storage.wrappedValue = 1
        }
    }

    @Test func writeThroughOneWrapperNotifiesAnother() async {
        let path: String = UUID().uuidString
        let reader: FileStorage<Int?> = FileStorage(path, .temp)
        let writer: FileStorage<Int?> = FileStorage(path, .temp)
        await confirmation { changed in
            withObservationTracking({ _ = reader.wrappedValue }, onChange: { changed() })
            writer.wrappedValue = 1
        }
        #expect(reader.wrappedValue == 1)
    }

    @Test func withLockKeepsConcurrentChangesAcrossWrappers() async {
        let path: String = UUID().uuidString
        let first: FileStorage<Int> = FileStorage(wrappedValue: 0, path, .temp)
        let second: FileStorage<Int> = FileStorage(wrappedValue: 0, path, .temp)
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<100 {
                let storage: FileStorage<Int> = index.isMultiple(of: 2) ? first : second
                group.addTask { storage.withLock { $0 += 1 } }
            }
        }
        #expect(first.wrappedValue == 100)
        #expect(second.wrappedValue == 100)
    }

    @Test func wrappedValueIsDefaultWhenNothingIsStored() {
        #expect(FileStorage(wrappedValue: 7, UUID().uuidString, .temp).wrappedValue == 7)
    }

    @Test func wrappedValueIsSharedByEveryWrapperForTheFile() {
        let path: String = "Shared/\(UUID().uuidString)"
        let first: FileStorage<String> = FileStorage(wrappedValue: "", path, .temp)
        let second: FileStorage<String> = FileStorage(wrappedValue: "", path, .temp)
        first.wrappedValue = "Dune"
        #expect(second.wrappedValue == "Dune")
    }

    @Test func wrappedValueKeepsAStringAsText() {
        let path: String = UUID().uuidString
        let storage: FileStorage<String> = FileStorage(wrappedValue: "", path, .temp)
        storage.wrappedValue = "Dune"
        FileManager.CachedFile.flush()
        #expect((try? String(contentsOf: URL.temporaryDirectory.appending(path: "\(path).txt"), encoding: .utf8)) == "Dune")
    }

    @Test func wrappedValueKeepsAStringAsTextUnderAnyExtension() {
        let path: String = "\(UUID().uuidString).json"
        let storage: FileStorage<String?> = FileStorage(path, .temp)
        storage.wrappedValue = "# Dune"
        FileManager.CachedFile.flush()
        #expect((try? Data(contentsOf: URL.temporaryDirectory.appending(path: path))) == Data("# Dune".utf8))
    }

    @Test func wrappedValueKeepsAFileRepresentableTypeThatIsNotCodable() {
        let path: String = UUID().uuidString
        let storage: FileStorage<Note?> = FileStorage(path, .temp)
        storage.wrappedValue = Note(text: "Dune")
        FileManager.CachedFile.flush()
        #expect((try? String(contentsOf: URL.temporaryDirectory.appending(path: "\(path).txt"), encoding: .utf8)) == "Dune")
        #expect(storage.wrappedValue == Note(text: "Dune"))
    }

    @Test func wrappedValueKeepsDataAsIs() {
        let path: String = "\(UUID().uuidString).png"
        let storage: FileStorage<Data?> = FileStorage(path, .temp)
        storage.wrappedValue = Data([1, 2, 3])
        FileManager.CachedFile.flush()
        #expect((try? Data(contentsOf: URL.temporaryDirectory.appending(path: path))) == Data([1, 2, 3]))
    }

    @Test func wrappedValueKeepsDataUnderTheDataExtensionByDefault() {
        let path: String = UUID().uuidString
        let storage: FileStorage<Data?> = FileStorage(path, .temp)
        storage.wrappedValue = Data([5])
        FileManager.CachedFile.flush()
        #expect((try? Data(contentsOf: URL.temporaryDirectory.appending(path: "\(path).data"))) == Data([5]))
    }

    @Test func wrappedValueKeepsJSONUnderTheGivenExtension() {
        let path: String = "\(UUID().uuidString).txt"
        let storage: FileStorage<[Int]> = FileStorage(wrappedValue: [], path, .temp)
        storage.wrappedValue = [3]
        FileManager.CachedFile.flush()
        #expect((try? Data(contentsOf: URL.temporaryDirectory.appending(path: path))) == Data("[3]".utf8))
    }

    @Test func wrappedValueRemovesTheFileWhenSetToNil() {
        let path: String = UUID().uuidString
        let storage: FileStorage<[String]?> = FileStorage(path, .temp)
        storage.wrappedValue = ["Dune", "Emma"]
        FileManager.CachedFile.flush()
        #expect(FileManager.default.fileExists(atPath: URL.temporaryDirectory.appending(path: "\(path).json").path(percentEncoded: false)))
        storage.wrappedValue = nil
        FileManager.CachedFile.flush()
        #expect(storage.wrappedValue == nil)
        #expect(!FileManager.default.fileExists(atPath: URL.temporaryDirectory.appending(path: "\(path).json").path(percentEncoded: false)))
    }

    @Test func wrappedValueWritesJSONInTheBackground() {
        let path: String = "Nested/Folder/\(UUID().uuidString)"
        let storage: FileStorage<[Int]> = FileStorage(wrappedValue: [], path, .temp)
        storage.wrappedValue = [1, 2]
        FileManager.CachedFile.flush()
        let data: Data? = try? Data(contentsOf: URL.temporaryDirectory.appending(path: "\(path).json"))
        #expect(data.flatMap { try? JSONDecoder().decode([Int].self, from: $0) } == [1, 2])
    }

    @Test func projectedValueWritesThrough() {
        let storage: FileStorage<Bool> = FileStorage(wrappedValue: false, UUID().uuidString, .temp)
        storage.projectedValue.wrappedValue = true
        #expect(storage.wrappedValue)
    }
}
