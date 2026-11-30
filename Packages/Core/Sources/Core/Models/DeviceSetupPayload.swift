import Foundation

/// The QR handoff for pre-filling sign-in on a new device. Contains only account coordinates and the sync folder path.
public struct DeviceSetupPayload: Hashable, Codable, Sendable {
    public static let supportedSchemaVersion = 1

    public let schemaVersion: Int
    public let provider: BookSource.Provider
    public let serverURL: URL
    public let loginName: String
    public let syncFolderPath: String

    public init(account: CloudAccount, configuration: SyncConfiguration = .init()) throws {
        try self.init(
            schemaVersion: Self.supportedSchemaVersion,
            provider: account.provider,
            serverURL: account.serverURL,
            loginName: account.loginName,
            syncFolderPath: configuration.folderPath
        )
    }

    private init(schemaVersion: Int, provider: BookSource.Provider, serverURL: URL, loginName: String, syncFolderPath: String) throws {
        guard let components = URLComponents(url: serverURL, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else {
            throw CloudError.invalidServerURL
        }

        self.schemaVersion = schemaVersion
        self.provider = provider
        self.serverURL = serverURL
        self.loginName = loginName
        self.syncFolderPath = try SyncConfiguration(folderPath: syncFolderPath).folderPath
    }

    private enum CodingKeys: CodingKey {
        case schemaVersion, provider, serverURL, loginName, syncFolderPath
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let version = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
        guard version <= Self.supportedSchemaVersion else {
            throw SyncSchemaError.newerSetupSchema(found: version, supported: Self.supportedSchemaVersion)
        }
        try self.init(
            schemaVersion: version,
            provider: values.decode(BookSource.Provider.self, forKey: .provider),
            serverURL: values.decode(URL.self, forKey: .serverURL),
            loginName: values.decode(String.self, forKey: .loginName),
            syncFolderPath: values.decodeIfPresent(String.self, forKey: .syncFolderPath) ?? SyncConfiguration.defaultFolderPath
        )
    }
}
