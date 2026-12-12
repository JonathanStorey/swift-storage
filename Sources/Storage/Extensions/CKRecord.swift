import CloudKit
import Foundation
import Versioning

extension CKRecord.ID {
    /// The ID of the record that holds the value of `type` whose identifier is `id`, in `zoneID`, named
    /// `<type>:<id as JSON>` with sorted keys, since record names are unique across every record type in a zone.
    convenience init(type: CKRecord.RecordType, id: some Encodable, zoneID: CKRecordZone.ID) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = String(decoding: try encoder.encode(id), as: UTF8.self)
        self.init(recordName: "\(type):\(json)", zoneID: zoneID)
    }

}

extension CKRecord {
    private static let reservedFieldNames: Set<String> = [
        "creationDate", "creatorUserRecordID", "lastModifiedUserRecordID", "modificationDate", "modifiedByDevice",
        "parent", "recordChangeTag", "recordID", "recordName", "recordType", "share",
    ]

    static func accepts(fieldName: String) -> Bool {
        accepts(name: fieldName) && !reservedFieldNames.contains(fieldName)
    }

    /// Whether `name` follows CloudKit's rule for field names: an ASCII letter, then ASCII letters, digits and
    /// underscores, at most 255 in all. Record types keep to it too, since Apple documents no rule for them.
    static func accepts(name: String) -> Bool {
        guard let first = name.first, first.isASCII, first.isLetter, name.utf8.count <= 255 else { return false }
        return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }
}

extension CKRecord.ID {
    /// Whether CloudKit accepts `name` as a record name: ASCII, from 1 to 255 characters, and not starting with an
    /// underscore.
    static func accepts(name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && name.allSatisfy(\.isASCII) && !name.hasPrefix("_")
    }
}

extension CKRecordZone.ID {
    /// Whether CloudKit accepts `name` as a zone name: ASCII, from 1 to 255 characters.
    static func accepts(name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && name.allSatisfy(\.isASCII)
    }
}
