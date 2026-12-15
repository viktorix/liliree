import Core
import Darwin
import Foundation
import NextcloudKit
import OSLog

/// An account-bound implementation of the Core file service. Persist the CloudAccount
/// separately from this client so it can be restored using the Keychain on launch.
public actor CloudClient: CloudFileService {
    private static let logger = Logger(subsystem: "com.liliree.reader", category: "CloudClient")
    private let account: CloudAccount
    private let kit: NextcloudKit
    private let credentials: any NextcloudCredentialStore
    private let coverTransport: CoverTransport?
    private let folderItems: (@Sendable (DAVPath) async throws -> [CloudItem])?
    private let syncFileTransport: SyncFileTransport?
    private let sleepBeforeRestamp: @Sendable (Duration) async throws -> Void
    private let syncFolder: DAVPath
    private let sessionID = UUID().uuidString
    private var checkedFolders: Set<DAVPath> = []
    private var folderCacheGeneration = 0

    /// Overrides sync-file transfers and folder creation in tests.
    struct SyncFileTransport: Sendable {
        var read: @Sendable (DAVPath, NKRequestOptions) async throws -> SyncFileResponse
        var write: @Sendable (Data, DAVPath, NKRequestOptions) async throws -> SyncFileResponse
        var createFolder: @Sendable (DAVPath) async throws -> Void
    }

    struct SyncFileResponse: Sendable {
        var data = Data()
        var response: HTTPURLResponse?
        var error: NKError = .success
    }

    /// Uses the device's sync configuration to scope JSON file access for this account.
    public init(account: CloudAccount, syncConfiguration: SyncConfiguration = .init()) throws {
        try self.init(account: account, syncConfiguration: syncConfiguration, credentials: NextcloudKeychain())
    }

    init(
        account: CloudAccount,
        syncConfiguration: SyncConfiguration = .init(),
        credentials: any NextcloudCredentialStore,
        coverTransport: CoverTransport? = nil,
        folderItems: (@Sendable (DAVPath) async throws -> [CloudItem])? = nil,
        syncFileTransport: SyncFileTransport? = nil,
        sleepBeforeRestamp: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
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
        self.syncFileTransport = syncFileTransport
        self.sleepBeforeRestamp = sleepBeforeRestamp
        syncFolder = try DAVPath(syncConfiguration.folderPath)
        kit = NextcloudSupport.makeKit()
    }

    deinit {
        kit.nkCommonInstance.nksessions.remove(account: sessionID)
    }

    public func listFolder(at path: String) async throws -> [CloudItem] {
        let path = try DAVPath(path)
        return try await withSyncFolderCacheInvalidation(onFailureAt: path) {
            let root = try authenticatedSession().root
            let items = try await properties(at: path, root: root, depth: "1", folderURL: true)
            try Self.requireFolder(at: path, in: items)

            // Core exposes the underlying folder, so the picker and sync engine can also see
            // folders, hidden paths, and non-book files. Use CloudItem.bookFormat for the library.
            return items.filter { $0.path != path.value && (try? DAVPath($0.path).parent) == path }
        }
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

    @discardableResult
    private func download(
        _ path: DAVPath,
        root: DAVRoot,
        to destination: URL,
        progress: (@Sendable (Double) -> Void)?,
        options: NKRequestOptions = NKRequestOptions()
    ) async throws -> HTTPURLResponse? {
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
                options: options,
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
        return result.response?.response
    }

    public func readFile(at path: String) async throws -> Data {
        try await readVersionedFile(at: path).data
    }

    public func readVersionedFile(at path: String) async throws -> VersionedData {
        let path = try syncJSONPath(path)
        let root = try authenticatedSession().root
        let folders = path.parent.ancestors
        for folder in folders {
            try await requireFolder(at: folder, root: root)
        }
        do {
            // A compressed representation can have an ETag that does not match the file.
            let options = NKRequestOptions(customHeader: ["Accept-Encoding": "identity"])
            if let syncFileTransport {
                let result = try await syncFileTransport.read(path, options)
                try NextcloudSupport.check(result.error, path: path.value)
                return VersionedData(data: result.data, etag: Self.syncFileETag(from: result.response))
            }
            let folder = try makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appending(path: "download")
            let response = try await download(path, root: root, to: file, progress: nil, options: options)
            return VersionedData(data: try Data(contentsOf: file), etag: Self.syncFileETag(from: response))
        } catch CloudError.endToEndEncrypted(let folder) {
            // An explicit encryption error can identify an ancestor even during a file transfer.
            if folders.contains(where: { $0.value == folder }) { clearFolderCache() }
            throw CloudError.endToEndEncrypted(path: folder)
        }
    }

    private static func syncFileETag(from response: HTTPURLResponse?) -> String? {
        guard let response else { return nil }
        for header in ["ETag", "OC-ETag"] {
            guard let tag = response.value(forHTTPHeaderField: header),
                  tag.utf8.count >= 2, tag.utf8.first == 0x22, tag.utf8.last == 0x22,
                  !tag.hasSuffix("-gzip\""), !tag.hasSuffix("-br\"") else { continue }
            // The quoted opaque tag permits visible ASCII except quotes, and bytes above ASCII.
            if tag.utf8.dropFirst().dropLast().allSatisfy({ $0 == 0x21 || (0x23...0x7E).contains($0) || $0 >= 0x80 }) {
                return tag
            }
        }
        return nil
    }

    public func writeFile(_ data: Data, to path: String) async throws {
        _ = try await writeFile(data, to: path, condition: .always)
    }

    public func writeFile(_ data: Data, to path: String, condition: WriteCondition) async throws -> String? {
        let path = try syncJSONPath(path)
        let root = try authenticatedSession().root
        let folders = path.parent.ancestors
        let canCreateParents: Bool
        let headers: [String: String]
        switch condition {
        case .always:
            canCreateParents = true
            headers = [:]
        case .ifMatch(let etag):
            canCreateParents = false
            headers = ["If-Match": etag]
        case .ifAbsent:
            canCreateParents = true
            headers = ["If-None-Match": "*"]
        }
        var retriedMissingParent = false
        var restampAttempts = 0
        while true {
            do {
                for folder in folders {
                    try await requireFolder(at: folder, root: root, createIfMissing: canCreateParents)
                }
            } catch CloudError.notFound where !canCreateParents {
                throw CloudError.preconditionFailed(path: path.value)
            }

            let result = try await uploadSyncFile(data, at: path, root: root, headers: headers)
            try Task.checkCancellation()
            let status = result.response?.statusCode ?? result.error.errorCode
            if status == 412 { throw CloudError.preconditionFailed(path: path.value) }
            // PUT can report a missing parent as 409 Conflict or 404 Not Found.
            if status == 409 || status == 404 {
                clearFolderCache()
                guard canCreateParents else { throw CloudError.preconditionFailed(path: path.value) }
                if !retriedMissingParent {
                    retriedMissingParent = true
                    continue
                }
            }
            try NextcloudSupport.check(result.error, path: path.value)
            let etag = result.response?.value(forHTTPHeaderField: "ETag")
                ?? result.response?.value(forHTTPHeaderField: "OC-ETag")
            guard let matchedETag = headers["If-Match"], etag == matchedETag else { return etag }
            guard restampAttempts < 2 else { return nil }

            // Nextcloud #63994 can reuse the ETag until the server's next whole second.
            try await sleepBeforeRestamp(.milliseconds(1100))
            try Task.checkCancellation()
            restampAttempts += 1
            Self.logger.debug("Update kept its ETag; re-stamping (attempt \(restampAttempts, privacy: .public))")
        }
    }

    private func uploadSyncFile(
        _ data: Data, at path: DAVPath, root: DAVRoot, headers: [String: String]
    ) async throws -> SyncFileResponse {
        let options = NKRequestOptions(customHeader: headers)
        if let syncFileTransport {
            return try await syncFileTransport.write(data, path, options)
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
                options: options,
                taskHandler: task
            )
        }
        return SyncFileResponse(response: result.response?.response, error: result.error)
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

    private func requireFolder(at path: DAVPath, root: DAVRoot, createIfMissing: Bool = false) async throws {
        guard !checkedFolders.contains(path) else { return }
        let generation = folderCacheGeneration
        try await withSyncFolderCacheInvalidation(onFailureAt: path) {
            do {
                try await checkFolder(at: path, root: root)
            } catch CloudError.notFound where createIfMissing {
                try await createSyncFolder(at: path, root: root)
            }
        }
        // An in-flight lookup must not repopulate the cache after an error clears it.
        if generation == folderCacheGeneration { checkedFolders.insert(path) }
    }

    private func checkFolder(at path: DAVPath, root: DAVRoot) async throws {
        let items = if let folderItems {
            try await folderItems(path)
        } else {
            try await properties(at: path, root: root, depth: "0", folderURL: true)
        }
        try Self.requireFolder(at: path, in: items)
    }

    private func createSyncFolder(at path: DAVPath, root: DAVRoot) async throws {
        if let syncFileTransport {
            try await syncFileTransport.createFolder(path)
            return
        }
        let result = try await nextcloudRequest { [kit, sessionID] task in
            await kit.createFolderAsync(serverUrlFileName: root.sdkURL(path), account: sessionID, taskHandler: task)
        }
        // Another writer may create the folder between PROPFIND and MKCOL.
        if result.responseData?.response?.statusCode == 405 {
            try await checkFolder(at: path, root: root)
        } else {
            try NextcloudSupport.check(result.error, path: path.value)
        }
    }

    private func withSyncFolderCacheInvalidation<Value: Sendable>(
        onFailureAt path: DAVPath,
        _ operation: () async throws -> Value
    ) async throws -> Value {
        do {
            return try await operation()
        } catch let error as CloudError {
            switch error {
            case .notFound, .endToEndEncrypted:
                if path.isAtOrUnder(syncFolder) || syncFolder.isAtOrUnder(path) {
                    clearFolderCache()
                }
            default:
                break
            }
            throw error
        }
    }

    private func clearFolderCache() {
        checkedFolders.removeAll()
        folderCacheGeneration += 1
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
