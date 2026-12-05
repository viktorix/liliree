import Foundation

/// A sync file that can read compatible fields from newer JSON. Any new persisted field or enum value
/// requires bumping `supportedSchemaVersion` from the first TestFlight build onward. Older apps
/// then refuse to write that file until updated. Pre-release exception: before the first
/// TestFlight build, additive fields keep schema version 1 because no app has shipped.
public protocol VersionedSyncFile: Codable, Sendable {
    static var supportedSchemaVersion: Int { get }
    var schemaVersion: Int { get }
}

extension VersionedSyncFile {
    /// Checks both the candidate and the version of the file it would replace.
    public func validateWrite(replacingSchemaVersion existingVersion: Int?) throws {
        let newestVersion = max(schemaVersion, existingVersion ?? 0)
        guard newestVersion <= Self.supportedSchemaVersion else {
            throw SyncSchemaError.newerSchema(found: newestVersion, supported: Self.supportedSchemaVersion)
        }
    }

    /// Use immediately before an upload with the latest remote bytes, or nil if the file is absent.
    /// Reads only the version from the remote file, including when its other fields can't decode.
    public func encodedForWrite(replacing existing: Data?, using encoder: JSONEncoder = JSONEncoder()) throws -> Data {
        let header = try existing.map { try JSONDecoder().decode(SyncFileHeader.self, from: $0) }
        try validateWrite(replacingSchemaVersion: header?.schemaVersion)
        return try encoder.encode(self)
    }
}

/// Reports when a synced file or setup payload requires a newer app.
public enum SyncSchemaError: Equatable, Sendable, LocalizedError {
    case newerSchema(found: Int, supported: Int)
    case newerSetupSchema(found: Int, supported: Int)

    public var errorDescription: String? {
        switch self {
        case .newerSchema:
            String(localized: "Update Liliree to keep syncing settings.", bundle: .module)
        case .newerSetupSchema:
            String(localized: "Update Liliree to use this device setup code.", bundle: .module)
        }
    }
}

/// The portion of a sync file needed to check compatibility before writing.
private struct SyncFileHeader: Decodable, Sendable {
    let schemaVersion: Int?
}
