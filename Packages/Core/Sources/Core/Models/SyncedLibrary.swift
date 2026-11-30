/// The shared `library.json` file. Folder paths are relative to the storage root and start with "/".
public struct SyncedLibrary: VersionedSyncFile, Hashable {
    public static let supportedSchemaVersion = 1

    public let schemaVersion: Int
    public var folders: [String]
    public var devices: [SyncedDevice]

    public init(folders: [String] = [], devices: [SyncedDevice] = []) {
        schemaVersion = Self.supportedSchemaVersion
        self.folders = folders
        self.devices = devices
    }

    private enum CodingKeys: CodingKey {
        case schemaVersion, folders, devices
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
        folders = try values.decodeIfPresent([String].self, forKey: .folders) ?? []
        devices = try values.decodeIfPresent([SyncedDevice].self, forKey: .devices) ?? []
    }
}
