public import Foundation
public import SwiftUI
import os
import UniformTypeIdentifiers

/// Reads and writes a value like `AppStorage`, kept in its own file inside the location in its own format when it is `FileRepresentable` and as JSON when it is only `Codable`, cached in memory, written in the background, and, in the locations another process or iCloud can change, reloaded when the file changes on disk.
///
/// ```swift
/// @FileStorage("Settings/theme") private var theme: String = "Light"   // Settings/theme.txt in the app's folder
/// @FileStorage("draft", .iCloud) private var draft: Draft?              // draft.json in iCloud, nil until written
/// ```
///
/// `Value` must be `Sendable` because every wrapper for a file shares one cache of decoded values, which hands the same value to every thread that reads it.
@propertyWrapper
public struct FileStorage<Value: Sendable>: Sendable {

    /// The folder a file is kept in.
    public typealias Location = FileManager.Location

    private let decode: @Sendable (Data) throws -> Value
    private let defaultValue: Value
    private let encode: @Sendable (Value) throws -> Data
    private let file: FileManager.CachedFile

    /// Creates storage for the path in the format the coders give, where a path without an extension gets the default extension, stopping on a path that could leave the location, and stopping debug builds on a path without an extension when there is no default one.
    private init(wrappedValue: Value, path: String, location: Location, defaultExtension: String?, decode: @escaping @Sendable (Data) throws -> Value, encode: @escaping @Sendable (Value) throws -> Data) {
        let violation: String? = path.pathViolation
        precondition(violation == nil, violation ?? "")
        if defaultExtension == nil, !path.hasPathExtension { assertionFailure("The FileStorage path \"\(path)\" needs an extension, since \(Value.self)'s content type has no preferred one.") }
        self.decode = decode
        self.defaultValue = wrappedValue
        self.encode = encode
        self.file = location.file(defaultExtension.map { path.withPathExtension($0) } ?? path)
    }

    /// Creates storage for the path, kept as JSON, that returns the default value until something is stored, where a path without an extension, such as "Settings/recent", gets ".json".
    public init(wrappedValue: Value, _ path: String, _ location: Location = .app) where Value: Codable {
        self.init(wrappedValue: wrappedValue, path: path, location: location, defaultExtension: "json", decode: { try JSONDecoder().decode(Value.self, from: $0) }, encode: { try JSONEncoder().encode($0) })
    }

    /// Creates storage for the path, kept in the type's own format, that returns the default value until something is stored, where a path without an extension, such as "Notes/today", gets the preferred extension of the type's content type, and debug builds stop when the content type has none.
    public init(wrappedValue: Value, _ path: String, _ location: Location = .app) where Value: FileRepresentable {
        self.init(wrappedValue: wrappedValue, path: path, location: location, defaultExtension: Value.contentType.preferredFilenameExtension, decode: { try Value(fileContents: $0) }, encode: { try $0.fileContents() })
    }

    /// Creates storage for a type that is both, such as `String`, kept in its own format rather than as JSON. Without this more specific overload, a call for such a type would be ambiguous.
    public init(wrappedValue: Value, _ path: String, _ location: Location = .app) where Value: Codable & FileRepresentable {
        // Calls the designated initializer directly, since `self.init(wrappedValue:_:_:)` would resolve back to this overload.
        self.init(wrappedValue: wrappedValue, path: path, location: location, defaultExtension: Value.contentType.preferredFilenameExtension, decode: { try Value(fileContents: $0) }, encode: { try $0.fileContents() })
    }

    /// Creates storage for the path, kept as JSON, that returns `nil` until something is stored.
    public init(_ path: String, _ location: Location = .app) where Value: Codable & ExpressibleByNilLiteral {
        self.init(wrappedValue: nil, path, location)
    }

    /// Creates storage for the path, kept in the type's own format, that returns `nil` until something is stored.
    public init(_ path: String, _ location: Location = .app) where Value: FileRepresentable & ExpressibleByNilLiteral {
        self.init(wrappedValue: nil, path, location)
    }

    /// Creates storage for the path, kept in the type's own format rather than as JSON, that returns `nil` until something is stored.
    public init(_ path: String, _ location: Location = .app) where Value: Codable & FileRepresentable & ExpressibleByNilLiteral {
        self.init(wrappedValue: nil, path, location)
    }

    /// The value kept in the file, or the default value when there is none or it can't be read, where setting `nil` removes the file.
    public var wrappedValue: Value {
        get {
            guard let data: Data = file.contents else { return defaultValue }
            return DecodedValues.decode(data, with: decode) ?? defaultValue
        }
        nonmutating set {
            let mirror: Mirror = Mirror(reflecting: newValue)
            guard mirror.displayStyle != .optional || !mirror.children.isEmpty else { return file.write(nil) }
            do {
                file.write(try encode(newValue))
            } catch {
                // Keeps the file as it was, since writing `nil` would remove it.
                fileStorageLogger.error("Encoding \(Value.self, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Where the file is kept, for what the value doesn't hold, such as when it was last changed:
    ///
    /// ```swift
    /// let changed: Date? = try _theme.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    /// ```
    ///
    /// A new value reaches the file in the background, shortly after it is set, and a view that reads `url` updates
    /// again once it has, so what it shows of the file stays current. Rewriting the file keeps its creation date, so
    /// only its modification date moves.
    public var url: URL {
        file.savedURL
    }

    /// When the file was first written on this device, or `nil` before anything is stored. A rewrite keeps it, so it
    /// moves only when the file is removed, by setting `nil`, and written again. In `.iCloud` and `.iCloudDrive` each
    /// device's copy is its own file, so there it is when this device first had the file, and a restore from backup can
    /// reset it anywhere. Keep a date that must travel with the value in the value itself.
    public var created: Date? {
        var url: URL = file.savedURL
        // A URL remembers what it read, which a write since has changed.
        url.removeAllCachedResourceValues()
        return try? url.resourceValues(forKeys: [.creationDateKey]).creationDate
    }

    /// When the file last changed on disk, or `nil` before anything is stored. A view that reads it updates once a new
    /// value reaches the disk, shortly after it is set, and when the file changes there.
    public var modified: Date? {
        var url: URL = file.savedURL
        // A URL remembers what it read, which a write since has changed.
        url.removeAllCachedResourceValues()
        return try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    /// A binding to the value, for controls such as `TextField` and `Toggle`.
    public var projectedValue: Binding<Value> {
        Binding(get: { wrappedValue }, set: { wrappedValue = $0 })
    }
}

fileprivate extension FileManager.Location {

    /// The shared file at the path inside the location, watched for changes on disk only where another process or iCloud can make them, and in iCloud kept on the device until iCloud is available.
    func file(_ path: String) -> FileManager.CachedFile {
        let url: URL = FileManager.default.url(for: self).appending(path: path)
        switch self {
        case .app, .caches, .temp:
            return FileManager.default.cachedFile(at: url)
        case .documents, .group:
            return FileManager.default.cachedFile(at: url, watched: true)
        case .iCloud, .iCloudDrive:
            let local: URL = FileManager.default.localFolder(for: self).appending(path: path)
            guard url != local else { return FileManager.default.cachedFile(at: local) }
            return FileManager.default.cachedFile(at: url, watched: true, ubiquitous: true, moving: local)
        }
    }
}

fileprivate extension String {

    /// A Boolean value indicating whether the path's last name has an extension.
    var hasPathExtension: Bool {
        split(separator: "/").last?.contains(".") == true
    }

    /// Why the path can't name a file inside its location, or `nil` when it can: a relative path of names, none empty or starting with ".".
    var pathViolation: String? {
        guard !hasPrefix("/"), split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }) else { return "The FileStorage path \"\(self)\" must be relative, without empty components or ones starting with \".\"." }
        return nil
    }

    /// The path as given when its last name has an extension, or with the default extension added when it has none.
    func withPathExtension(_ defaultExtension: String) -> String {
        hasPathExtension ? self : "\(self).\(defaultExtension)"
    }
}

/// Values decoded from stored files, remembered by the data they came from so reading unchanged data again skips the decoder, and dropped when memory runs low.
fileprivate enum DecodedValues {

    /// A decoded value, boxed so `NSCache` can hold it.
    private final class Box {
        let value: Any
        init(_ value: Any) { self.value = value }
    }

    /// The decoded values, keyed by the data they came from. `NSCache` is thread-safe.
    nonisolated(unsafe) private static let cache: NSCache<NSData, Box> = NSCache()

    /// The value the decoder makes from the data, taken from the cache when the same data was decoded as the same type before.
    static func decode<V>(_ data: Data, with decoder: (Data) throws -> V) -> V? {
        if let decoded: Box = cache.object(forKey: data as NSData), let value: V = decoded.value as? V { return value }
        guard let value: V = try? decoder(data) else { return nil }
        cache.setObject(Box(value), forKey: data as NSData)
        return value
    }
}
