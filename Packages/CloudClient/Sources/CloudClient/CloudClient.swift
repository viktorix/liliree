import Core
import Darwin
import Foundation
import NextcloudKit

/// An account-bound implementation of the Core file service. Persist the CloudAccount
/// separately from this client so it can be restored using the Keychain on launch.
public actor CloudClient: CloudFileService {
    private let account: CloudAccount
    private let kit: NextcloudKit
    private let credentials: any NextcloudCredentialStore
    private let coverTransport: CoverTransport?
    private let folderItems: (@Sendable (DAVPath) async throws -> [CloudItem])?
    private let syncFolder: DAVPath
    private let sessionID = UUID().uuidString

    /// Uses the device's sync configuration to scope JSON file access for this account.
    public init(account: CloudAccount, syncConfiguration: SyncConfiguration = .init()) throws {
        try self.init(account: account, syncConfiguration: syncConfiguration, credentials: NextcloudKeychain())
    }

    init(
        account: CloudAccount,
        syncConfiguration: SyncConfiguration = .init(),
        credentials: any NextcloudCredentialStore,
        coverTransport: CoverTransport? = nil,
        folderItems: (@Sendable (DAVPath) async throws -> [CloudItem])? = nil
    ) throws {
        guard account.provider == .nextcloud, !account.loginName.isEmpty else {
            throw CloudError.unauthorized
        }
        var account = account
        account.serverURL = try NextcloudSupport.normalizeServer(account.serverURL)
        self.account = account
        self.credentials = credentials
        self.coverTransport = coverTransport
        self.folderItems = folderItems
        syncFolder = try DAVPath(syncConfiguration.folderPath)
        kit = NextcloudSupport.makeKit()
    }

    deinit {
        kit.nkCommonInstance.nksessions.remove(account: sessionID)
    }

    public func listFolder(at path: String) async throws -> [CloudItem] {
        let path = try DAVPath(path)
        let root = try authenticatedSession().root
        let items = try await properties(at: path, root: root, depth: "1", folderURL: true)
        try Self.requireFolder(at: path, in: items)

        // Core exposes the underlying folder, so the picker and sync engine can also see
        // folders, hidden paths, and non-book files. Use CloudItem.bookFormat for the library.
        return items.filter { $0.path != path.value && (try? DAVPath($0.path).parent) == path }
    }

    public func download(
        _ path: String,
        to destination: URL,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        let path = try DAVPath(path)
        let root = try authenticatedSession().root
        try await download(path, root: root, to: destination, progress: progress)
    }

    private func download(
        _ path: DAVPath,
        root: DAVRoot,
        to destination: URL,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        let manager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: parent, create: true)
        defer { try? manager.removeItem(at: staging) }
        let file = staging.appending(path: "download")

        progress?(0)
        let result = try await nextcloudRequest { [kit, sessionID] task in
            await kit.downloadAsync(
                serverUrlFileName: root.sdkURL(path),
                fileNameLocalPath: file.path,
                account: sessionID,
                taskHandler: task,
                progressHandler: { update in
                    let fraction = update.fractionCompleted
                    if (0..<1).contains(fraction) { progress?(fraction) }
                }
            )
        }
        try NextcloudSupport.check(result.nkError, path: path.value)
        // Both paths are on the same volume. A failed or cancelled download leaves the
        // existing file intact, and a successful download becomes visible in one step.
        guard rename(file.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        progress?(1)
    }

    public func readFile(at path: String) async throws -> Data {
        let path = try syncJSONPath(path)
        let root = try authenticatedSession().root
        for folder in path.parent.ancestors {
            try await requireFolder(at: folder, root: root)
        }
        let folder = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "download")
        try await download(path, root: root, to: file, progress: nil)
        return try Data(contentsOf: file)
    }

    public func writeFile(_ data: Data, to path: String) async throws {
        let path = try syncJSONPath(path)
        let root = try authenticatedSession().root
        for folder in path.parent.ancestors {
            do {
                try await requireFolder(at: folder, root: root)
            } catch CloudError.notFound {
                let result = try await nextcloudRequest { [kit, sessionID] task in
                    await kit.createFolderAsync(serverUrlFileName: root.sdkURL(folder), account: sessionID, taskHandler: task)
                }
                // Another writer may create the folder between PROPFIND and MKCOL.
                if result.responseData?.response?.statusCode == 405 {
                    try await requireFolder(at: folder, root: root)
                } else {
                    try NextcloudSupport.check(result.error, path: folder.value)
                }
            }
        }
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let file = temporary.appending(path: "upload")
        try data.write(to: file)
        let result = try await nextcloudRequest { [kit, sessionID] task in
            await kit.uploadAsync(
                serverUrlFileName: root.sdkURL(path),
                fileNameLocalPath: file.path,
                overwrite: true,
                account: sessionID,
                taskHandler: task
            )
        }
        try NextcloudSupport.check(result.error, path: path.value)
    }

    public func deleteItem(at path: String) async throws {
        let path = try syncJSONPath(path)
        let root = try authenticatedSession().root
        for folder in path.parent.ancestors {
            try await requireFolder(at: folder, root: root)
        }
        let items = try await properties(at: path, root: root, depth: "0")
        guard items.contains(where: { $0.path == path.value && !$0.isFolder }) else {
            throw CloudError.notFound(path: path.value)
        }
        let result = try await nextcloudRequest { [kit, sessionID] task in
            await kit.deleteFileOrFolderAsync(serverUrlFileName: root.sdkURL(path), account: sessionID, taskHandler: task)
        }
        try NextcloudSupport.check(result.error, path: path.value)
    }

    public func fetchCover(for item: CloudItem, maxPixelSize: Int) async throws -> Data? {
        try Task.checkCancellation()
        guard maxPixelSize > 0, !item.isEndToEndEncrypted, let format = item.bookFormat else { return nil }
        let path = try DAVPath(item.path)
        let session = try authenticatedSession()
        guard let url = try session.root.sdkURL(path).encodedToUrl?.asURL() else { throw CloudError.notFound(path: item.path) }
        let basicAuth = Data((account.loginName + ":" + session.credential.appPassword).utf8).base64EncodedString()
        let transport = coverTransport ?? CoverTransport(
            preview: { [kit, sessionID] fileID, size, etag in
                let result = try await nextcloudRequest { task in
                    await kit.downloadPreviewAsync(
                        fileId: fileID, width: size, height: size, etag: etag,
                        crop: 1, account: sessionID, taskHandler: task
                    )
                }
                try Task.checkCancellation()
                let status = result.responseData?.response?.statusCode
                if status == 404 { return CoverHTTPResponse(status: 404) }
                // A 2xx preview with no body is also a cover miss.
                if let status, (200..<300).contains(status), result.responseData?.data?.isEmpty != false {
                    return CoverHTTPResponse(status: status)
                }
                try NextcloudSupport.check(result.error, path: path.value)
                return CoverHTTPResponse(status: status ?? 200, data: result.responseData?.data ?? Data())
            },
            range: { request, limit in
                do {
                    return try await CoverTransport.readRange(request, byteLimit: limit)
                } catch let error as URLError {
                    try NextcloudSupport.check(NKError(error: error), path: path.value)
                    throw error
                }
            }
        )
        let cover = RemoteCover(transport: transport, webDAVURL: url, authorization: "Basic " + basicAuth)
        return try await cover.fetch(item: item, format: format, pixelSize: min(maxPixelSize, 4096))
    }

    private func authenticatedSession() throws -> (root: DAVRoot, credential: NextcloudCredential) {
        try Task.checkCancellation()
        guard let credential = try credentials.load(account) else {
            kit.nkCommonInstance.nksessions.remove(account: sessionID)
            throw CloudError.unauthorized
        }
        let session = kit.nkCommonInstance.nksessions.session(forAccount: sessionID)
        if session?.password != credential.appPassword || session?.userId != credential.userID {
            NextcloudSupport.installSession(in: kit, id: sessionID, account: account, credential: credential)
        }
        return (DAVRoot(server: account.serverURL, userID: credential.userID), credential)
    }

    private func properties(at path: DAVPath, root: DAVRoot, depth: String, folderURL: Bool = false) async throws -> [CloudItem] {
        let result = try await nextcloudRequest { [kit, sessionID] task in
            await kit.readFileOrFolderAsync(
                serverUrlFileName: root.sdkURL(path, isFolder: folderURL),
                depth: depth,
                account: sessionID,
                options: NKRequestOptions(createProperties: [.resourcetype, .fileid, .size, .getlastmodified, .getetag, .isencrypted]),
                taskHandler: task
            )
        }
        try NextcloudSupport.check(result.error, path: path.value)
        return (result.files ?? []).compactMap { root.item($0, rootSentinel: kit.nkCommonInstance.rootFileName) }
    }

    private func requireFolder(at path: DAVPath, root: DAVRoot) async throws {
        let items = if let folderItems {
            try await folderItems(path)
        } else {
            try await properties(at: path, root: root, depth: "0", folderURL: true)
        }
        try Self.requireFolder(at: path, in: items)
    }

    static func requireFolder(at path: DAVPath, in items: [CloudItem]) throws {
        guard let folder = items.first(where: { $0.path == path.value && $0.isFolder }) else {
            throw CloudError.notFound(path: path.value)
        }
        if folder.isEndToEndEncrypted {
            throw CloudError.endToEndEncrypted(path: path.value)
        }
    }

    private func syncJSONPath(_ rawPath: String) throws -> DAVPath {
        let path = try DAVPath(rawPath)
        guard path.isSyncJSON(in: syncFolder) else { throw CloudError.notFound(path: rawPath) }
        return path
    }

    private func makeTemporaryDirectory() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return folder
    }
}
