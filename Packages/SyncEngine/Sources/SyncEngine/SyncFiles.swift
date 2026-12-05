import Core
import Foundation

/// Per-book payload and registered identity. Older envelopes can have no identity.
struct SyncEnvelope<Value: Codable & Sendable>: VersionedSyncFile {
    static var supportedSchemaVersion: Int { 1 }
    var schemaVersion = 1
    var identity: BookIdentity?
    var value: Value

    private enum CodingKeys: CodingKey { case schemaVersion, identity, value }
    init(value: Value) { self.value = value }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(identity, forKey: .identity)
        try container.encode(value, forKey: .value)
    }
}

struct ProgressRecord: Codable, Sendable {
    var local: ReadingProgress?
    var remote: SyncEnvelope<ReadingProgress>?
    var fingerprint: FileFingerprint?
    // Position and queue revision share one atomic file replacement.
    var pending: UUID?
}

struct FileFingerprint: Codable, Equatable, Sendable {
    var etag: String?
    // Retain the full provider timestamp precision across local persistence.
    var modifiedAt: String?
    init(_ item: CloudItem) {
        etag = item.etag.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        modifiedAt = etag == nil ? item.modifiedAt.map { String($0.timeIntervalSinceReferenceDate) } : nil
    }
    init?(etag: String?) {
        guard let etag, !etag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        self.etag = etag
        self.modifiedAt = nil
    }
    var isUsable: Bool { etag != nil || modifiedAt != nil }
}

struct LocalScope: Codable, Equatable {
    var folder: String
    var deviceID: String
}

enum SyncJSON {
    // Write UTC ISO 8601 with milliseconds; accept fractional or whole seconds.
    static func dateString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(dateString(date))
        }
        return encoder
    }
    static func encode<T: Encodable>(_ value: T) throws -> Data { try encoder().encode(value) }
    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: string) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            guard let date = formatter.date(from: string) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO 8601 date")
            }
            return date
        }
        return try decoder.decode(type, from: data)
    }
}
