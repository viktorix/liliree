import Foundation

/// A signed-in storage account. The app password lives in the Keychain, never here.
public struct CloudAccount: Hashable, Codable, Sendable {
    public var provider: BookSource.Provider
    public var serverURL: URL
    public var loginName: String

    public init(provider: BookSource.Provider, serverURL: URL, loginName: String) {
        self.provider = provider
        self.serverURL = serverURL
        self.loginName = loginName
    }
}

/// A file or folder in a WebDAV listing.
public struct CloudItem: Hashable, Codable, Sendable, Identifiable {
    /// Path relative to the user's WebDAV root, starting with "/". Folders don't end with "/".
    public var path: String
    public var isFolder: Bool
    /// Nextcloud `oc:fileid`, when available.
    public var fileID: String?
    public var size: Int64?
    public var modifiedAt: Date?
    public var etag: String?
    /// Nextcloud `nc:is-encrypted`: the folder is end-to-end encrypted. Not supported yet.
    public var isEndToEndEncrypted: Bool

    public init(
        path: String,
        isFolder: Bool,
        fileID: String? = nil,
        size: Int64? = nil,
        modifiedAt: Date? = nil,
        etag: String? = nil,
        isEndToEndEncrypted: Bool = false
    ) {
        self.path = path
        self.isFolder = isFolder
        self.fileID = fileID
        self.size = size
        self.modifiedAt = modifiedAt
        self.etag = etag
        self.isEndToEndEncrypted = isEndToEndEncrypted
    }

    public var id: String { path }
    public var name: String { (path as NSString).lastPathComponent }
    /// `nil` for folders and files the app doesn't read.
    public var bookFormat: BookFormat? { isFolder ? nil : BookFormat(fileName: name) }
}

/// Bytes read from storage, with the version the server gave them.
public struct VersionedData: Hashable, Sendable {
    public var data: Data
    /// Server etag at read time; nil if the server didn't send one.
    public var etag: String?

    public init(data: Data, etag: String? = nil) {
        self.data = data
        self.etag = etag
    }
}

/// When a write may happen. Conditions must be checked atomically by storage.
public enum WriteCondition: Hashable, Sendable {
    /// Always write.
    case always
    /// Only if the file's current etag equals this one.
    case ifMatch(String)
    /// Only if the file doesn't exist.
    case ifAbsent
}

/// Errors from storage, with plain-language messages. Being offline is a normal state:
/// callers should show cached content, not an alert, for `.offline`.
public enum CloudError: Error, Equatable, Sendable, LocalizedError {
    /// A conflict: retry sync against the latest server version.
    case preconditionFailed(path: String)
    case conditionalWriteUnsupported
    case offline
    case unauthorized
    case notFound(path: String)
    case endToEndEncrypted(path: String)
    case server(statusCode: Int)
    case invalidServerURL

    public var errorDescription: String? {
        switch self {
        case .preconditionFailed:
            String(localized: "This file changed on the server. Syncing again.", bundle: .module)
        case .conditionalWriteUnsupported:
            String(localized: "This storage can't protect against simultaneous edits.", bundle: .module)
        case .offline:
            String(localized: "You're offline. Showing what's on this device.", bundle: .module)
        case .unauthorized:
            String(localized: "Your sign-in expired. Sign in again to keep syncing.", bundle: .module)
        case .notFound:
            String(localized: "This file or folder isn't on the server anymore.", bundle: .module)
        case .endToEndEncrypted:
            String(localized: "This folder is end-to-end encrypted and isn't supported yet.", bundle: .module)
        case .server:
            String(localized: "The server had a problem. Try again later.", bundle: .module)
        case .invalidServerURL:
            String(localized: "That doesn't look like a server address.", bundle: .module)
        }
    }
}

/// File access on the user's storage: listing, downloads, and the small JSON files in the
/// sync folder. Implemented by `CloudClient` (NextcloudKit). Nothing outside `CloudClient`
/// uses NextcloudKit types.
public protocol CloudFileService: Sendable {
    /// Lists the direct children of a folder.
    func listFolder(at path: String) async throws -> [CloudItem]

    /// Downloads a file to `destination`, replacing anything there.
    /// `progress` reports 0...1.
    func download(
        _ path: String,
        to destination: URL,
        progress: (@Sendable (Double) -> Void)?
    ) async throws

    /// Reads a small file (sync JSON) into memory.
    func readFile(at path: String) async throws -> Data

    /// Reads bytes and their server version in the same operation.
    func readVersionedFile(at path: String) async throws -> VersionedData

    /// Writes atomically under the condition, returning the new server etag when available.
    /// A failed condition throws `CloudError.preconditionFailed`; unsupported protection throws
    /// `CloudError.conditionalWriteUnsupported`, never an unconditional fallback.
    func writeFile(_ data: Data, to path: String, condition: WriteCondition) async throws -> String?

    /// Writes a small file (sync JSON), creating missing parent folders.
    /// Sync code should use the conditional overload to protect against simultaneous edits.
    func writeFile(_ data: Data, to path: String) async throws

    func deleteItem(at path: String) async throws

    /// Returns cover image data for a book without downloading the whole file, or `nil` if no
    /// cover is available this way (no server preview, not a book, no cover in the file).
    /// Never throws for "no cover"; throws only for real failures such as `.offline`.
    ///
    /// The image is encoded (JPEG or PNG) and its longest side is at most `maxPixelSize`
    /// pixels, when the source allows. Callers cache the result.
    ///
    /// Has a default implementation that returns `nil`, for providers that can't do this.
    func fetchCover(for item: CloudItem, maxPixelSize: Int) async throws -> Data?
}

extension CloudFileService {
    public func readVersionedFile(at path: String) async throws -> VersionedData {
        VersionedData(data: try await readFile(at: path))
    }

    public func writeFile(_ data: Data, to path: String, condition: WriteCondition) async throws -> String? {
        switch condition {
        case .always:
            try await writeFile(data, to: path)
            return nil
        case .ifMatch, .ifAbsent:
            throw CloudError.conditionalWriteUnsupported
        }
    }

    public func download(_ path: String, to destination: URL) async throws {
        try await download(path, to: destination, progress: nil)
    }

    public func fetchCover(for item: CloudItem, maxPixelSize: Int) async throws -> Data? {
        nil
    }
}

/// Storage account sign-in and sign-out. Implemented by `CloudClient`.
public protocol CloudLoginService: Sendable {
    /// Starts a login. Open `LoginFlow.loginURL` in `ASWebAuthenticationSession`.
    func beginLogin(serverURL: URL) async throws -> LoginFlow

    /// Polls until the user approves the login, then stores the app password in the
    /// Keychain and returns the account. Throws `CancellationError` if the task is cancelled.
    func completeLogin(_ flow: LoginFlow) async throws -> CloudAccount

    /// Checks an app password stored on this device with the server and uses it to sign in,
    /// for example after the app was deleted and reinstalled.
    ///
    /// - Builds the account key the same way `completeLogin` does, so it finds the item sign-in saved.
    /// - Makes at most one network request, and none when there's no stored password.
    /// - Returns `nil` when there's no stored password or the server rejects it (401 or 403).
    ///   The caller then starts Login Flow v2.
    /// - Never deletes or changes the stored item, even when the server rejects it.
    /// - Throws `CloudError.offline` when the server can't be reached. Other failures (5xx, TLS)
    ///   throw too, and don't fall back to Login Flow.
    func restoreSignIn(provider: BookSource.Provider, serverURL: URL, loginName: String) async throws -> CloudAccount?

    /// Signs this device out: revokes this device's app password on the server, then removes it
    /// from this device. Other devices keep their own app passwords.
    ///
    /// - Always removes the local credential, even when revoking fails.
    /// - A 401 or 403 from the revoke counts as already revoked and doesn't throw.
    /// - Throws `CloudError.offline` when the server can't be reached, or another error when the
    ///   revoke fails. The device is still signed out; the caller tells the user to remove this
    ///   device's app password on the server.
    func signOut(_ account: CloudAccount) async throws
}

extension CloudLoginService {
    public func restoreSignIn(provider: BookSource.Provider, serverURL: URL, loginName: String) async throws -> CloudAccount? {
        nil
    }
}

public struct LoginFlow: Hashable, Sendable {
    /// The server address the user entered.
    public var serverURL: URL
    public var loginURL: URL
    public var pollEndpoint: URL
    public var pollToken: String

    public init(serverURL: URL, loginURL: URL, pollEndpoint: URL, pollToken: String) {
        self.serverURL = serverURL
        self.loginURL = loginURL
        self.pollEndpoint = pollEndpoint
        self.pollToken = pollToken
    }
}
