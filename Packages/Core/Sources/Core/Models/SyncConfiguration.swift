import Foundation

/// Local configuration supplied to SyncEngine at creation, before it reads the server.
public struct SyncConfiguration: Hashable, Codable, Sendable {
    /// A root-relative storage path in CloudFileService form, without a trailing slash except for "/".
    public let folderPath: String
    public var syncTypography: Bool

    public static let defaultFolderPath = "/.liliree"

    public init(syncTypography: Bool = false) {
        folderPath = Self.defaultFolderPath
        self.syncTypography = syncTypography
    }

    /// Validates path syntax. Call `validateFolder(using:)` before using this path on storage.
    public init(folderPath: String, syncTypography: Bool = false) throws {
        let path = folderPath == "/" || !folderPath.hasSuffix("/") ? folderPath : String(folderPath.dropLast())
        let components = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard folderPath == "/" || (
            path.hasPrefix("/") && !components.isEmpty && components.allSatisfy { component in
                !component.isEmpty && component != "." && component != ".." && !component.contains("\\")
                    && component.rangeOfCharacter(from: .controlCharacters) == nil
            }
        ) else {
            throw SyncFolderError.invalidPath(path: folderPath)
        }

        self.folderPath = path
        self.syncTypography = syncTypography
    }

    /// Checks existing ancestors and the folder itself. A missing suffix can be created when syncing.
    public func validateFolder(using storage: any CloudFileService) async throws {
        var parent = "/"
        if folderPath == parent {
            _ = try await storage.listFolder(at: parent)
            return
        }
        for component in folderPath.split(separator: "/") {
            let path = parent == "/" ? "/" + component : parent + "/" + component
            let children = try await storage.listFolder(at: parent)
            guard let child = children.first(where: { $0.path == path }) else { return }
            guard child.isFolder else { throw SyncFolderError.invalidPath(path: folderPath) }
            guard !child.isEndToEndEncrypted else { throw CloudError.endToEndEncrypted(path: path) }
            parent = path
        }
    }

    private enum CodingKeys: CodingKey {
        case folderPath, syncTypography
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            folderPath: values.decode(String.self, forKey: .folderPath),
            syncTypography: values.decodeIfPresent(Bool.self, forKey: .syncTypography) ?? false
        )
    }
}

/// Explains why the chosen sync folder path can't be used.
public enum SyncFolderError: Equatable, Sendable, LocalizedError {
    case invalidPath(path: String)

    public var errorDescription: String? {
        String(localized: "Choose a valid folder on your server for syncing.", bundle: .module)
    }
}
