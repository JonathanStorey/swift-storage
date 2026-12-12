public import CloudKit
public import Foundation
public import Versioning

/// Decodes a CloudKit record as the JSON object `CKRecordEncoder` wrote it from, the way `JSONDecoder` decodes a value
/// from JSON.
///
/// Each field reads in its natural form: `Int64` and `Double` as numbers, `String` as a string, `Bytes` as base64
/// text, Date/Time as seconds since 2001-01-01, so both date strategies read the same, `Asset` as its file's URL, which
/// an `@Asset` reads and a database copies into its own folder, and a list element by element. A reference or a
/// location has no JSON, so it is not read.
/// The `json` field's entries are added for every key without a field, since a field wins. A field in
/// `encryptedValues` reads the same, whichever version encrypted it.
///
/// The schema settles what a field cannot say for itself: an `Int64` `0` or `1` under `boolean` reads as `false` or
/// `true`, and a `String` under `number(format: .decimal)` reads as its exact number. Nothing else is checked against
/// the schema, so a field of another type, such as another version's, is read as it is. System fields are not read.
public struct CKRecordDecoder: Sendable {
    public init() {}

    /// The JSON object `record`'s fields hold, with sorted keys, so equal records decode to equal bytes.
    ///
    /// - Throws: `DecodingError.dataCorrupted` when the record's `json` field is not a JSON object.
    public func decode(_ record: CKRecord, schema: JSONSchema) throws -> Data {
        var object: [String: JSONRepresentation] = [:]
        if let field = record.object(forKey: "json") {
            guard let text = field as? String,
                  case .object(let pairs)? = try? JSONDecoder().decode(JSONRepresentation.self, from: Data(text.utf8))
            else {
                throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: "The record's json field is not a JSON object."))
            }
            for (key, value) in pairs { object[key] = value }
        }
        let properties = schema.properties ?? [:]
        let encrypted = record.encryptedValues, encryptedKeys = Set(encrypted.allKeys())
        for key in record.allKeys() where key != "json" && !encryptedKeys.contains(key) {
            if let field = record.object(forKey: key), let value = json(field, as: properties[key]) { object[key] = value }
        }
        for key in encryptedKeys where key != "json" {
            if let field = encrypted.object(forKey: key), let value = json(field, as: properties[key]) { object[key] = value }
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(JSONRepresentation.object(object.map { (key: $0.key, value: $0.value) }))
    }
}

extension CKRecordDecoder {
    /// The value of `type` that `record` holds.
    ///
    /// - Throws: `DecodingError.typeMismatch` when the record's type is not `T`'s name, and whatever `JSONDecoder`
    ///   throws.
    public func decode<T: Codable>(_ type: T.Type, from record: CKRecord) throws -> T {
        let schema = try JSONSchema(for: T.self)
        guard record.recordType == schema.title else {
            throw DecodingError.typeMismatch(T.self, DecodingError.Context(codingPath: [], debugDescription: "The record is a \(record.recordType), not a \(T.self)."))
        }
        return try JSONDecoder().decode(T.self, from: decode(record, schema: schema))
    }
}

private extension CKRecordDecoder {
    /// The JSON for `field` under `schema`, or `nil` when it has none, such as a reference or a location.
    func json(_ field: any CKRecordValue, as schema: JSONSchema?) -> JSONRepresentation? {
        let schema = schema?.unwrapped
        guard let list = field as? NSArray else { return scalar(field, as: schema) }
        let items = schema?.items
        let elements = list.compactMap { ($0 as? any CKRecordValue).flatMap { scalar($0, as: items) } }
        return elements.count == list.count ? .array(elements) : nil
    }

    /// The JSON for a single `field` under `schema`, or `nil` when it has none.
    func scalar(_ field: any CKRecordValue, as schema: JSONSchema?) -> JSONRepresentation? {
        switch field {
        case let asset as CKAsset:
            return asset.fileURL.map { .string($0.absoluteString) }
        case let date as Date:
            return try? JSONRepresentation(date.timeIntervalSinceReferenceDate)
        case let data as Data:
            return .string(data.base64EncodedString())
        case let text as String:
            // Kept as text, since parsing it as a number would round it.
            if case .number(.some(.decimal))? = schema, text.wholeMatch(of: /-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?/) != nil {
                return .number(text)
            }
            return .string(text)
        case let number as NSNumber:
            if CFNumberIsFloatType(number as CFNumber) { return try? JSONRepresentation(number.doubleValue) }
            if case .boolean? = schema, number.int64Value == 0 || number.int64Value == 1 { return .bool(number.int64Value == 1) }
            return .number(String(number.int64Value))
        default:
            return nil
        }
    }
}

extension JSONSchema {
    /// The schema without an optional wrapper or annotations.
    var unwrapped: JSONSchema {
        switch self {
        case .optional(let wrapped), .annotated(let wrapped, _): wrapped.unwrapped
        default: self
        }
    }

    /// The schema of a list's elements, without an optional wrapper, or `nil` when it is not a list.
    var items: JSONSchema? {
        switch unwrapped {
        case .array(let items), .set(let items): items.unwrapped
        default: nil
        }
    }
}
