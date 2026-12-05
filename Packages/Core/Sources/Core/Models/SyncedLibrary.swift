import Foundation

/// The shared `library.json` file. Folder paths are relative to the storage root and start with "/".
/// Last write wins by `updatedAt`; a missing timestamp is older than every date.
public struct SyncedLibrary: VersionedSyncFile, Hashable {
    public static let supportedSchemaVersion = 1

    /// When the folder list was last saved; nil for undated files.
    public var updatedAt: Date?

    public let schemaVersion: Int
    public var folders: [String]
    public var devices: [SyncedDevice]

    public init(folders: [String] = [], devices: [SyncedDevice] = [], updatedAt: Date? = nil) {
        self.updatedAt = updatedAt
        schemaVersion = Self.supportedSchemaVersion
        self.folders = folders
        self.devices = devices
    }

    /// Last write wins; nil timestamps tie, and dated values always beat undated ones.
    public func isNewer(than other: SyncedLibrary?) -> Bool {
        guard let other else { return true }
        guard let updatedAt else { return false }
        guard let previous = other.updatedAt else { return true }
        return updatedAt > previous
    }

    private enum CodingKeys: CodingKey {
        case updatedAt, schemaVersion, folders, devices
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        updatedAt = try values.decodeIfPresent(Date.self, forKey: .updatedAt)
        schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
        folders = try values.decodeIfPresent([String].self, forKey: .folders) ?? []
        devices = try values.decodeIfPresent([SyncedDevice].self, forKey: .devices) ?? []
    }
}
