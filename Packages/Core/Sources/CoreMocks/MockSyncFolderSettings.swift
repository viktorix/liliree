import Core

/// Stores the preview's local sync configuration in memory. The default mock server has an encrypted "/Private" folder.
public actor MockSyncFolderSettings {
    private let storage: any CloudFileService
    public private(set) var configuration: SyncConfiguration

    public init(
        configuration: SyncConfiguration = .init(),
        storage: any CloudFileService = MockCloudFileService()
    ) {
        self.configuration = configuration
        self.storage = storage
    }

    public func setSyncTypography(_ enabled: Bool) {
        configuration.syncTypography = enabled
    }

    public func setFolderPath(_ path: String) async throws {
        var candidate = try SyncConfiguration(folderPath: path)
        try await candidate.validateFolder(using: storage)
        candidate.syncTypography = configuration.syncTypography
        configuration = candidate
    }
}
