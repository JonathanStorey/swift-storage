import Foundation
import Testing
@testable import Storage

@Suite struct FileManagerTests {

    @Test func rewritingAFileKeepsItsCreationDate() async throws {
        let url: URL = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        try FileManager.default.write(Data("one".utf8), to: url)
        let created: Date = try #require(URL(filePath: url.path(percentEncoded: false)).resourceValues(forKeys: [.creationDateKey]).creationDate)
        try await Task.sleep(for: .milliseconds(50))
        try FileManager.default.write(Data("two".utf8), to: url)
        let rewritten: URLResourceValues = try URL(filePath: url.path(percentEncoded: false)).resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        #expect(rewritten.creationDate == created, "A rewrite is a modification, not a new file.")
        #expect(try #require(rewritten.contentModificationDate) > created)
        #expect(try Data(contentsOf: url) == Data("two".utf8))
    }

    @Test func contentsReadsTheFile() throws {
        let url: URL = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).txt")
        try Data("Dune".utf8).write(to: url)
        #expect(try FileManager.default.contents(at: url) == Data("Dune".utf8))
    }

    @Test func contentsThrowsWithoutAFile() {
        let url: URL = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).txt")
        #expect(throws: (any Error).self) { try FileManager.default.contents(at: url) }
    }

    @Test func localFolderForICloudDriveIsTheDocumentsFolderOfTheDeviceCopy() {
        #expect(FileManager.default.localFolder(for: .iCloudDrive) == FileManager.default.localFolder(for: .iCloud).appending(component: "Documents", directoryHint: .isDirectory))
    }

    @Test func localFolderIsTheLocationsFolderOutsideICloud() {
        #expect(FileManager.default.localFolder(for: .caches) == FileManager.default.url(for: .caches))
    }

    @Test func moveItemToICloudLeavesAFileICloudAlreadyHas() throws {
        let local: URL = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).txt")
        let destination: URL = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).txt")
        try Data("Dune".utf8).write(to: local)
        try Data("Emma".utf8).write(to: destination)
        #expect(try !FileManager.default.moveItemToICloud(at: local, to: destination))
        #expect(try Data(contentsOf: destination) == Data("Emma".utf8))
    }

    @Test func moveItemToICloudSkipsAMissingFile() throws {
        let local: URL = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).txt")
        let destination: URL = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).txt")
        #expect(try !FileManager.default.moveItemToICloud(at: local, to: destination))
    }

    @Test func urlForAppIsTheAppsFolderInApplicationSupport() {
        let folder: URL = URL.applicationSupportDirectory.appending(component: Bundle.main.bundleIdentifier ?? "Storage", directoryHint: .isDirectory)
        #expect(FileManager.default.url(for: .app) == folder)
    }

    @Test func urlForICloudDriveIsTheDocumentsFolderOfICloud() {
        #expect(FileManager.default.url(for: .iCloudDrive) == FileManager.default.url(for: .iCloud).appending(component: "Documents", directoryHint: .isDirectory))
    }

    #if os(macOS)
    @Test func urlForICloudIsOnTheDeviceWithoutAnAccount() {
        #expect(FileManager.default.url(for: .iCloud) == FileManager.default.localFolder(for: .iCloud))
    }
    #endif

    @Test func writeCreatesMissingFolders() throws {
        let url: URL = URL.temporaryDirectory.appending(path: "\(UUID().uuidString)/Nested/report.txt")
        try FileManager.default.write(Data("Dune".utf8), to: url)
        #expect(try Data(contentsOf: url) == Data("Dune".utf8))
    }

    @Test func writeOfNilIgnoresAMissingFile() throws {
        let url: URL = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).txt")
        try FileManager.default.write(nil, to: url)
        #expect(!FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
    }

    @Test func writeOfNilRemovesTheFile() throws {
        let url: URL = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).txt")
        try Data("Dune".utf8).write(to: url)
        try FileManager.default.write(nil, to: url)
        #expect(!FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
    }

    @Test func writeReplacesTheFile() throws {
        let url: URL = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).txt")
        try Data("Dune".utf8).write(to: url)
        try FileManager.default.write(Data("Emma".utf8), to: url)
        #expect(try Data(contentsOf: url) == Data("Emma".utf8))
    }
}

extension FileManagerTests {

    @Test func cachedFileIsSharedForTheURL() {
        let url: URL = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).json")
        #expect(FileManager.default.cachedFile(at: url) === FileManager.default.cachedFile(at: url))
    }

    @Test func cachedFileWriteKeepsTheContentsAndReachesTheDiskAfterFlush() {
        let url: URL = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).json")
        let file: FileManager.CachedFile = FileManager.default.cachedFile(at: url)
        file.write(Data("9".utf8))
        #expect(file.contents == Data("9".utf8))
        FileManager.CachedFile.flush()
        #expect((try? Data(contentsOf: url)) == Data("9".utf8))
    }

    @Test func unwatchedFileKeepsItsContentsWhenTheFileChangesOnDisk() async throws {
        let url: URL = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).json")
        let file: FileManager.CachedFile = FileManager.default.cachedFile(at: url)
        #expect(file.contents == nil)
        try Data("9".utf8).write(to: url, options: .atomic)
        try await Task.sleep(for: .milliseconds(300))
        #expect(file.contents == nil)
    }

    @Test func watchedFileReloadsWhenTheFileChangesOnDisk() async throws {
        let url: URL = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).json")
        let file: FileManager.CachedFile = FileManager.default.cachedFile(at: url, watched: true)
        #expect(file.contents == nil)
        try Data("9".utf8).write(to: url, options: .atomic)
        for _ in 0..<60 where file.contents != Data("9".utf8) {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(file.contents == Data("9".utf8))
    }
}
