import CloudKit
import Foundation

extension CKRecord {
    /// A record's system fields, such as its ID, type and change tag, archived: what CloudKit needs to update the
    /// record it already has rather than create a new one.
    ///
    /// The bytes are checked when the value is made, so a `SystemFields` always restores a record.
    struct SystemFields: Hashable, Sendable {
        /// The archive, to store.
        let data: Data

        /// The system fields `data` archives, or `nil` when it is not an archived record.
        init?(_ data: Data) {
            guard let coder = Self.unarchiver(data), CKRecord(coder: coder) != nil else { return nil }
            coder.finishDecoding()
            self.data = data
        }

        /// The system fields of `record`.
        init(_ record: CKRecord) {
            let coder = NSKeyedArchiver(requiringSecureCoding: true)
            record.encodeSystemFields(with: coder)
            coder.finishEncoding()
            data = coder.encodedData
        }
    }

    /// The record's system fields.
    var systemFields: SystemFields {
        SystemFields(self)
    }

    /// The record `systemFields` describes, with no fields of its own.
    convenience init(systemFields: SystemFields) {
        // `SystemFields` checked the archive when it was made.
        let coder = SystemFields.unarchiver(systemFields.data)!
        defer { coder.finishDecoding() }
        self.init(coder: coder)!
    }
}

/// Written as its archive alone, and checked when it is read.
extension CKRecord.SystemFields: Codable {
    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let fields = Self(try container.decode(Data.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "The data is not an archived record.")
        }
        self = fields
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(data)
    }
}

private extension CKRecord.SystemFields {
    /// A secure unarchiver for `data`, or `nil` when it is not an archive.
    static func unarchiver(_ data: Data) -> NSKeyedUnarchiver? {
        guard let coder = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        coder.requiresSecureCoding = true
        return coder
    }
}
