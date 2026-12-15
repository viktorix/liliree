import Core
import Foundation
import Synchronization
import NextcloudKit
import os
import Testing
@testable import CloudClient

@Test func validatesAndNormalizesServerAddress() throws {
    let server = try NextcloudSupport.normalizeServer(try #require(URL(string: "https://Cloud.Example:443/nextcloud///")))
    #expect(server.absoluteString == "https://cloud.example/nextcloud")
    for address in ["http://cloud.example", "https://user@cloud.example", "https://cloud.example/?q=x", "file:///tmp"] {
        let url = try #require(URL(string: address))
        #expect(throws: CloudError.invalidServerURL) { try NextcloudSupport.normalizeServer(url) }
    }
}

@Test func buildsWebDAVPathsWithoutTreatingFileNamesAsURLSyntax() throws {
    let root = DAVRoot(server: try #require(URL(string: "https://cloud.example:8443/my%20cloud")), userID: "reader@example.com")
    let book = try DAVPath("/Books/Résumé + 50% #1?.EPUB")
    let address = try #require(root.sdkURL(book).encodedToUrl)
    let url = try address.asURL()

    #expect(url.host() == "cloud.example")
    #expect(url.port == 8443)
    #expect(url.path(percentEncoded: false) == "/my cloud/remote.php/dav/files/reader@example.com/Books/Résumé + 50% #1?.EPUB")
    #expect(url.query() == nil)
    #expect(url.fragment() == nil)
    #expect(book.parent.value == "/Books")
}

@Test func rejectsInvalidPathsAndLimitsMutationsToSyncJSON() throws {
    for path in ["", "Books/a.epub", "/Books/../other", "/Books//a.epub", "/./file", "/folder/", "/folder\\file", "/letter\n"] {
        #expect(throws: CloudError.notFound(path: path)) { try DAVPath(path) }
    }

    let syncFolder = try DAVPath(SyncConfiguration.defaultFolderPath)
    let state = try DAVPath("/.liliree/stats/book/device.json")
    #expect(state.isSyncJSON(in: syncFolder))
    #expect(state.parent.ancestors.map(\.value) == ["/.liliree", "/.liliree/stats", "/.liliree/stats/book"])
    #expect(try !DAVPath("/Books/book.epub").isSyncJSON(in: syncFolder))
    #expect(try !DAVPath("/.liliree/book.pdf").isSyncJSON(in: syncFolder))
}

@Test func customSyncFolderAllowsJSONAccess() async throws {
    let configuration = try SyncConfiguration(folderPath: "/Library/My Sync/")
    let parent = configuration.folderPath + "/progress"
    let path = parent + "/book.json"
    let cloud = try syncFolderClient(configuration) { folder in
        if folder.value == parent { throw SyncFolderProbe.reachedParent }
        return [CloudItem(path: folder.value, isFolder: true)]
    }

    await #expect(throws: SyncFolderProbe.reachedParent) { try await cloud.readFile(at: path) }
    await #expect(throws: SyncFolderProbe.reachedParent) { try await cloud.writeFile(Data(), to: path) }
}

@Test func syncJSONRejectsPathsOutsideConfiguredFolder() async throws {
    let configuration = try SyncConfiguration(folderPath: "/Library/My Sync")
    let cloud = try syncFolderClient(configuration) { _ in throw SyncFolderProbe.reachedParent }

    for path in ["/.liliree/settings.json", "/Library/My Sync Backup/settings.json", "/Library/My Sync/file.epub",
                 "/Library/My Sync/../settings.json", "/Library/My Sync"] {
        let error = CloudError.notFound(path: path)
        await #expect(throws: error) { try await cloud.readFile(at: path) }
        await #expect(throws: error) { try await cloud.readVersionedFile(at: path) }
        await #expect(throws: error) { try await cloud.writeFile(Data(), to: path, condition: .ifMatch("etag")) }
        await #expect(throws: error) { try await cloud.writeFile(Data(), to: path, condition: .ifAbsent) }
        await #expect(throws: error) { try await cloud.writeFile(Data(), to: path) }
        await #expect(throws: error) { try await cloud.deleteItem(at: path) }
    }
}

@Test(arguments: ["/Private", "/Private/Liliree"])
func syncJSONRejectsEncryptedFolderAndAncestors(encryptedPath: String) async throws {
    let configuration = try SyncConfiguration(folderPath: "/Private/Liliree")
    let cloud = try syncFolderClient(configuration) { folder in
        [CloudItem(path: folder.value, isFolder: true, isEndToEndEncrypted: folder.value == encryptedPath)]
    }
    let path = configuration.folderPath + "/progress/book.json"
    let error = CloudError.endToEndEncrypted(path: encryptedPath)

    await #expect(throws: error) { try await cloud.readFile(at: path) }
    await #expect(throws: error) { try await cloud.writeFile(Data(), to: path) }
    await #expect(throws: error) { try await cloud.deleteItem(at: path) }
}

@Test func repeatedReadsSkipCheckedFolders() async throws {
    let storage = SyncFolderStorage()
    let cloud = try cachedSyncFolderClient(storage)
    let path = "/.liliree/progress/book.json"

    _ = try await cloud.readFile(at: path)
    #expect(await storage.folderChecks == ["/.liliree", "/.liliree/progress"])
    _ = try await cloud.readFile(at: path)
    #expect(await storage.folderChecks == ["/.liliree", "/.liliree/progress"])
}

@Test func readsInDifferentSubfoldersReuseTheSyncFolderCheck() async throws {
    let storage = SyncFolderStorage()
    let cloud = try cachedSyncFolderClient(storage)

    _ = try await cloud.readFile(at: "/.liliree/progress/book.json")
    _ = try await cloud.readFile(at: "/.liliree/markers/book.json")
    #expect(await storage.folderChecks == ["/.liliree", "/.liliree/progress", "/.liliree/markers"])
}

@Test func missingSyncFileKeepsFolderChecks() async throws {
    let storage = SyncFolderStorage()
    let cloud = try cachedSyncFolderClient(storage)
    let missingProgress = "/.liliree/progress/a.json"
    let existingProgress = "/.liliree/progress/b.json"
    let missingMarker = "/.liliree/markers/c.json"
    await storage.markFileMissing(missingProgress)
    await storage.markFileMissing(missingMarker)

    await #expect(throws: CloudError.notFound(path: missingProgress)) {
        try await cloud.readFile(at: missingProgress)
    }
    #expect(await storage.folderChecks == ["/.liliree", "/.liliree/progress"])

    _ = try await cloud.readFile(at: existingProgress)
    #expect(await storage.folderChecks == ["/.liliree", "/.liliree/progress"])

    await #expect(throws: CloudError.notFound(path: missingMarker)) {
        try await cloud.readFile(at: missingMarker)
    }
    #expect(await storage.folderChecks == ["/.liliree", "/.liliree/progress", "/.liliree/markers"])
}

@Test func missingFolderClearsAllFolderChecks() async throws {
    let markers = "/.liliree/markers"
    let storage = SyncFolderStorage(missingFolders: [markers])
    let cloud = try cachedSyncFolderClient(storage)
    let progress = "/.liliree/progress/book.json"

    _ = try await cloud.readFile(at: progress)
    await #expect(throws: CloudError.notFound(path: markers)) {
        try await cloud.readFile(at: markers + "/book.json")
    }
    _ = try await cloud.readFile(at: progress)
    #expect(await storage.folderChecks == [
        "/.liliree", "/.liliree/progress", markers, "/.liliree", "/.liliree/progress",
    ])
}

@Test func encryptedFolderIsCheckedAgainAfterEachEncryptionError() async throws {
    let storage = SyncFolderStorage()
    let cloud = try cachedSyncFolderClient(storage)
    let folder = "/.liliree/progress"
    let path = folder + "/book.json"

    _ = try await cloud.readFile(at: path)
    await storage.encryptFolder(folder)
    let error = CloudError.endToEndEncrypted(path: folder)
    await #expect(throws: error) { try await cloud.readFile(at: path) }
    #expect(await storage.folderChecks == ["/.liliree", folder])

    await #expect(throws: error) { try await cloud.readFile(at: path) }
    #expect(await storage.folderChecks == ["/.liliree", folder, "/.liliree", folder])
    await #expect(throws: error) { try await cloud.readFile(at: path) }
    #expect(await storage.folderChecks == ["/.liliree", folder, "/.liliree", folder, "/.liliree", folder])
    #expect(await storage.fileReads == [path, path])
}

@Test func createdFoldersAreCachedForTheNextWrite() async throws {
    let progressFolder = "/.liliree/progress"
    let storage = SyncFolderStorage(missingFolders: ["/.liliree", progressFolder])
    let cloud = try cachedSyncFolderClient(storage)
    let data = Data("{}".utf8)

    try await cloud.writeFile(data, to: progressFolder + "/first.json")
    try await cloud.writeFile(data, to: progressFolder + "/second.json")
    #expect(await storage.folderChecks == ["/.liliree", progressFolder])
    #expect(await storage.createdFolders == ["/.liliree", progressFolder])
    #expect(await storage.fileWrites == [progressFolder + "/first.json", progressFolder + "/second.json"])
}

@Test(arguments: [404, 409])
func writeRecreatesFolderDeletedAfterCaching(statusCode: Int) async throws {
    let progress = "/.liliree/progress"
    let path = progress + "/book.json"
    let storage = SyncFolderStorage(missingParentStatus: statusCode)
    let cloud = try cachedSyncFolderClient(storage)

    _ = try await cloud.readFile(at: path)
    await storage.removeFolder(progress)
    await #expect(throws: CloudError.notFound(path: path)) { try await cloud.readFile(at: path) }
    #expect(await storage.folderChecks == ["/.liliree", progress])

    try await cloud.writeFile(Data("{}".utf8), to: path)
    #expect(await storage.folderChecks == ["/.liliree", progress, "/.liliree", progress])
    #expect(await storage.createdFolders == [progress])
    #expect(await storage.fileWrites == [path, path])
}

@Test func writeRetriesOnlyOnce() async throws {
    let progress = "/.liliree/progress"
    let path = progress + "/book.json"
    let storage = SyncFolderStorage(forcedWriteStatus: 409)
    let cloud = try cachedSyncFolderClient(storage)

    await #expect(throws: CloudError.server(statusCode: 409)) {
        try await cloud.writeFile(Data("{}".utf8), to: path)
    }
    #expect(await storage.fileWrites == [path, path])
    #expect(await storage.folderChecks == ["/.liliree", progress, "/.liliree", progress])
    _ = try await cloud.readFile(at: path)
    #expect(await storage.folderChecks == ["/.liliree", progress, "/.liliree", progress, "/.liliree", progress])
}

private actor SyncFolderStorage {
    private var missingFolders: Set<String>
    private var missingFiles: Set<String> = []
    private var encryptedFolder: String?
    private let missingParentStatus: Int
    private let forcedWriteStatus: Int?
    private let readHeaders: [String: String]
    private let writeHeaders: [String: String]
    private let successWriteStatus: Int
    private var writeResponses: [(status: Int, headers: [String: String])]
    private(set) var readRequests: [[String: String]] = []
    private(set) var writeRequests: [[String: String]] = []
    private(set) var writtenData: [Data] = []

    private(set) var folderChecks: [String] = []
    private(set) var createdFolders: [String] = []
    private(set) var fileReads: [String] = []
    private(set) var fileWrites: [String] = []

    init(
        missingFolders: Set<String> = [], missingParentStatus: Int = 409, forcedWriteStatus: Int? = nil,
        readHeaders: [String: String] = [:], writeHeaders: [String: String] = [:], successWriteStatus: Int = 204,
        writeResponses: [(status: Int, headers: [String: String])] = []
    ) {
        self.missingFolders = missingFolders
        self.missingParentStatus = missingParentStatus
        self.forcedWriteStatus = forcedWriteStatus
        self.readHeaders = readHeaders
        self.writeHeaders = writeHeaders
        self.successWriteStatus = successWriteStatus
        self.writeResponses = writeResponses
    }

    func folderItems(_ folder: DAVPath) -> [CloudItem] {
        folderChecks.append(folder.value)
        guard !missingFolders.contains(folder.value) else { return [] }
        return [CloudItem(path: folder.value, isFolder: true, isEndToEndEncrypted: encryptedFolder == folder.value)]
    }

    func markFileMissing(_ path: String) {
        missingFiles.insert(path)
    }

    func removeFolder(_ folder: String) {
        missingFolders.insert(folder)
    }

    func encryptFolder(_ folder: String) {
        encryptedFolder = folder
    }

    func read(_ path: DAVPath) throws -> Data {
        fileReads.append(path.value)
        if missingFiles.contains(path.value) || missingFolders.contains(path.parent.value) {
            throw CloudError.notFound(path: path.value)
        }
        if let encryptedFolder, path.value.hasPrefix(encryptedFolder + "/") {
            throw CloudError.endToEndEncrypted(path: encryptedFolder)
        }
        return Data("{}".utf8)
    }

    func readResponse(_ path: DAVPath, options: NKRequestOptions) throws -> CloudClient.SyncFileResponse {
        readRequests.append(options.customHeader ?? [:])
        return CloudClient.SyncFileResponse(data: try read(path), response: try response(status: 200, headers: readHeaders))
    }

    func write(_ data: Data, path: DAVPath, options: NKRequestOptions) throws -> CloudClient.SyncFileResponse {
        fileWrites.append(path.value)
        writeRequests.append(options.customHeader ?? [:])
        writtenData.append(data)
        let status: Int
        let headers: [String: String]
        if writeResponses.isEmpty {
            status = forcedWriteStatus ?? (missingFolders.contains(path.parent.value) ? missingParentStatus : successWriteStatus)
            headers = writeHeaders
        } else {
            (status, headers) = writeResponses.removeFirst()
        }
        return CloudClient.SyncFileResponse(
            response: try response(status: status, headers: headers),
            error: (200..<300).contains(status) ? .success : NKError(errorCode: status)
        )
    }

    private func response(status: Int, headers: [String: String]) throws -> HTTPURLResponse {
        try #require(HTTPURLResponse(
            url: URL(string: "https://cloud.example/remote.php/dav/files/reader/.liliree/settings.json")!,
            statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers
        ))
    }

    func createFolder(_ folder: DAVPath) {
        createdFolders.append(folder.value)
        missingFolders.remove(folder.value)
    }
}

private func cachedSyncFolderClient(
    _ storage: SyncFolderStorage,
    sleepBeforeRestamp: @escaping @Sendable (Duration) async throws -> Void = { _ in
        Issue.record("Unexpected re-stamp wait")
    }
) throws -> CloudClient {
    let transport = CloudClient.SyncFileTransport(
        read: { try await storage.readResponse($0, options: $1) },
        write: { try await storage.write($0, path: $1, options: $2) },
        createFolder: { await storage.createFolder($0) }
    )
    return try syncFolderClient(.init(), syncFileTransport: transport, sleepBeforeRestamp: sleepBeforeRestamp) {
        await storage.folderItems($0)
    }
}

private enum SyncFolderProbe: Error {
    case reachedParent
}

private func syncFolderClient(
    _ configuration: SyncConfiguration,
    syncFileTransport: CloudClient.SyncFileTransport? = nil,
    sleepBeforeRestamp: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
    folderItems: @escaping @Sendable (DAVPath) async throws -> [CloudItem]
) throws -> CloudClient {
    let account = CloudAccount(
        provider: .nextcloud, serverURL: try #require(URL(string: "https://cloud.example")),
        loginName: UUID().uuidString
    )
    let credentials = TestCredentialStore()
    credentials.save(NextcloudCredential(userID: "reader", appPassword: "test-password"), for: account)
    return try CloudClient(
        account: account, syncConfiguration: configuration, credentials: credentials,
        folderItems: folderItems, syncFileTransport: syncFileTransport, sleepBeforeRestamp: sleepBeforeRestamp
    )
}

@Test func mapsWebDAVEntriesAndRejectsEncryptedFolders() throws {
    let root = DAVRoot(server: try #require(URL(string: "https://cloud.example/nc")), userID: "abc123")
    let davRoot = "/nc/remote.php/dav/files/abc123"
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let book = NKFile(
        date: date, etag: "book-etag", fileId: "42", fileName: "Book #1.PDF",
        path: davRoot + "/Library/", size: 1234
    )
    #expect(root.item(book, rootSentinel: "root") == CloudItem(
        path: "/Library/Book #1.PDF", isFolder: false, fileID: "42", size: 1234, modifiedAt: date, etag: "book-etag"
    ))
    #expect(root.item(book, rootSentinel: "root")?.bookFormat == .pdf)
    var outsideRoot = book
    outsideRoot.path = davRoot + "-elsewhere/"
    #expect(root.item(outsideRoot, rootSentinel: "root") == nil)

    let folder = NKFile(directory: true, e2eEncrypted: true, fileName: "Private", path: davRoot + "/")
    let item = try #require(root.item(folder, rootSentinel: "root"))
    #expect(item.path == "/Private")
    #expect(item.isEndToEndEncrypted)
    #expect(throws: CloudError.endToEndEncrypted(path: "/Private")) {
        try CloudClient.requireFolder(at: DAVPath("/Private"), in: [item])
    }
    try CloudClient.requireFolder(at: DAVPath("/Library"), in: [CloudItem(path: "/Library", isFolder: true), item])
}

@Test func recognizesTheWebDAVRootSentinel() throws {
    let root = DAVRoot(server: try #require(URL(string: "https://cloud.example")), userID: "reader")
    let entry = NKFile(directory: true, fileName: ".__NC_ROOT__", path: "/remote.php/dav/files/")
    #expect(root.item(entry, rootSentinel: ".__NC_ROOT__")?.path == "/")
}

@Test func translatesStorageErrors() {
    #expect(throws: CloudError.offline) {
        try NextcloudSupport.check(NKError(errorCode: NSURLErrorNotConnectedToInternet))
    }
    #expect(throws: CloudError.unauthorized) {
        try NextcloudSupport.check(NKError(errorCode: 401))
    }
    #expect(throws: CloudError.notFound(path: "/Library")) {
        try NextcloudSupport.check(NKError(errorCode: 404), path: "/Library")
    }
    #expect(throws: CancellationError.self) {
        try NextcloudSupport.check(NKError.cancelled)
    }
}

@Test func rejectsInsecureLoginAndPollEndpoints() async throws {
    let https = try #require(URL(string: "https://cloud.example"))
    let http = try #require(URL(string: "http://cloud.example/login/v2/poll"))
    let service: any CloudLoginService = NextcloudLoginService(credentials: TestCredentialStore())
    await #expect(throws: CloudError.invalidServerURL) { try await service.beginLogin(serverURL: http) }
    let flow = LoginFlow(serverURL: https, loginURL: https, pollEndpoint: http, pollToken: "token")
    await #expect(throws: CloudError.invalidServerURL) { try await service.completeLogin(flow) }
}

// The standalone Swift package runner has no Keychain entitlement.
struct TestCredentialStore: NextcloudCredentialStore {
    private let accounts = OSAllocatedUnfairLock(initialState: [CloudAccount: NextcloudCredential]())

    func load(_ account: CloudAccount) -> NextcloudCredential? {
        accounts.withLock { $0[account] }
    }

    func loadDeviceOnly(_ account: CloudAccount) -> NextcloudCredential? { load(account) }

    func save(_ credential: NextcloudCredential, for account: CloudAccount) {
        accounts.withLock { $0[account] = credential }
    }

    func remove(_ account: CloudAccount) {
        accounts.withLock { $0[account] = nil }
    }
}

@Test(arguments: [201, 204])
func ifMatchSendsQuotedETagAndReturnsNewETag(status: Int) async throws {
    let storage = SyncFolderStorage(
        readHeaders: ["ETag": "\"old-version\"", "OC-ETag": "\"other-version\""],
        writeHeaders: ["eTAG": "\"new-version\"", "OC-ETag": "fallback"], successWriteStatus: status
    )
    let cloud = try cachedSyncFolderClient(storage)
    let path = "/.liliree/progress/book.json"
    let read = try await cloud.readVersionedFile(at: path)
    #expect(read.data == Data("{}".utf8))
    #expect(read.etag == "\"old-version\"")
    #expect(await storage.readRequests == [["Accept-Encoding": "identity"]])
    let etag = try #require(read.etag)
    let data = Data("{\"percent\":50}".utf8)
    let result = try await cloud.writeFile(data, to: path, condition: .ifMatch(etag))
    #expect(result == "\"new-version\"")
    #expect(await storage.writeRequests == [["If-Match": etag]])
    #expect(await storage.writtenData == [data])
    #expect(await storage.createdFolders.isEmpty)
}

@Test(arguments: [0, 1, 2])
func restampsUpdateWithUnchangedETag(unchangedRestamps: Int) async throws {
    let oldETag = #""old-version""#
    let newETag = #""new-version""#
    let path = "/.liliree/progress/book.json"
    let data = Data(#"{"percent":50}"#.utf8)
    let unchanged = (204, ["ETag": oldETag])
    var responses = Array(repeating: unchanged, count: 1 + unchangedRestamps)
    if unchangedRestamps < 2 {
        responses.append((204, ["OC-ETag": newETag]))
    }
    let storage = SyncFolderStorage(writeResponses: responses)
    let waits = Mutex<[Duration]>([])
    let cloud = try cachedSyncFolderClient(storage) { duration in
        #expect(duration >= .milliseconds(1100))
        let waitCount = waits.withLock { durations in
            durations.append(duration)
            return durations.count
        }
        #expect(await storage.fileWrites == Array(repeating: path, count: waitCount))
    }

    let result = try await cloud.writeFile(data, to: path, condition: .ifMatch(oldETag))

    #expect(result == (unchangedRestamps == 2 ? nil : newETag))
    #expect(waits.withLock { $0.count } == responses.count - 1)
    #expect(await storage.fileWrites == Array(repeating: path, count: responses.count))
    #expect(await storage.writtenData == Array(repeating: data, count: responses.count))
    #expect(await storage.writeRequests == Array(repeating: ["If-Match": oldETag], count: responses.count))
}

@Test(arguments: [412, 500])
func restampPropagatesWriteFailure(status: Int) async throws {
    let etag = #""old-version""#
    let path = "/.liliree/progress/book.json"
    let storage = SyncFolderStorage(writeResponses: [(204, ["ETag": etag]), (status, [:])])
    let cloud = try cachedSyncFolderClient(storage) { _ in }
    let error: CloudError = status == 412 ? .preconditionFailed(path: path) : .server(statusCode: status)

    await #expect(throws: error) {
        try await cloud.writeFile(Data(), to: path, condition: .ifMatch(etag))
    }
    #expect(await storage.writeRequests == [["If-Match": etag], ["If-Match": etag]])
}

@Test(arguments: [WriteCondition.always, .ifAbsent])
func writesWithoutIfMatchDoNotRestamp(condition: WriteCondition) async throws {
    let etag = #""version""#
    let path = "/.liliree/progress/book.json"
    let storage = SyncFolderStorage(writeHeaders: ["ETag": etag], successWriteStatus: 201)
    let cloud = try cachedSyncFolderClient(storage)

    let result = try await cloud.writeFile(Data(), to: path, condition: condition)

    #expect(result == etag)
    #expect(await storage.writeRequests == [condition == .ifAbsent ? ["If-None-Match": "*"] : [:]])
}

@Test func cancellingRestampWaitDoesNotSendAnotherPut() async throws {
    let etag = #""version""#
    let path = "/.liliree/progress/book.json"
    let storage = SyncFolderStorage(writeHeaders: ["ETag": etag])
    let (waitStarted, signal) = AsyncStream<Void>.makeStream()
    let cloud = try cachedSyncFolderClient(storage) { _ in
        signal.yield(())
        try await Task.sleep(for: .seconds(600))
    }
    let write = Task {
        defer { signal.finish() }
        return try await cloud.writeFile(Data(), to: path, condition: .ifMatch(etag))
    }
    defer { write.cancel() }
    var waits = waitStarted.makeAsyncIterator()
    let started = await waits.next() != nil
    write.cancel()
    #expect(started)
    await #expect(throws: CancellationError.self) { try await write.value }
    #expect(await storage.fileWrites == [path])
}

@Test(arguments: [WriteCondition.always, .ifMatch("\"stale\""), .ifAbsent])
func preconditionFailureKeepsFolderCache(condition: WriteCondition) async throws {
    let storage = SyncFolderStorage(forcedWriteStatus: 412)
    let cloud = try cachedSyncFolderClient(storage)
    let path = "/.liliree/progress/book.json"
    _ = try await cloud.readVersionedFile(at: path)
    await #expect(throws: CloudError.preconditionFailed(path: path)) {
        try await cloud.writeFile(Data(), to: path, condition: condition)
    }
    _ = try await cloud.readFile(at: path)
    #expect(await storage.folderChecks == ["/.liliree", "/.liliree/progress"])
    #expect(await storage.fileWrites == [path])
    #expect(await storage.createdFolders.isEmpty)
    let headers: [String: String] = switch condition {
    case .always: [:]
    case .ifMatch(let etag): ["If-Match": etag]
    case .ifAbsent: ["If-None-Match": "*"]
    }
    #expect(await storage.writeRequests == [headers])
}

@Test(arguments: [404, 409])
func ifMatchMissingCachedParentFailsWithoutRecreation(status: Int) async throws {
    let storage = SyncFolderStorage(missingParentStatus: status)
    let cloud = try cachedSyncFolderClient(storage)
    let folder = "/.liliree/progress"
    let path = folder + "/book.json"
    _ = try await cloud.readFile(at: path)
    await storage.removeFolder(folder)
    await #expect(throws: CloudError.preconditionFailed(path: path)) {
        try await cloud.writeFile(Data(), to: path, condition: .ifMatch("old"))
    }
    #expect(await storage.createdFolders.isEmpty)
    #expect(await storage.fileWrites == [path])
    await #expect(throws: CloudError.notFound(path: folder)) { try await cloud.readFile(at: path) }
    #expect(await storage.folderChecks == ["/.liliree", folder, "/.liliree", folder])
}

@Test func ifMatchMissingUncachedParentFailsWithoutUploadOrRecreation() async throws {
    let folder = "/.liliree/progress"
    let path = folder + "/book.json"
    let storage = SyncFolderStorage(missingFolders: [folder])
    let cloud = try cachedSyncFolderClient(storage)
    await #expect(throws: CloudError.preconditionFailed(path: path)) {
        try await cloud.writeFile(Data(), to: path, condition: .ifMatch("old"))
    }
    #expect(await storage.createdFolders.isEmpty)
    #expect(await storage.fileWrites.isEmpty)
}

@Test(arguments: [404, 409])
func ifAbsentRecreatesMissingParentAndRetainsCondition(status: Int) async throws {
    let folder = "/.liliree/progress"
    let path = folder + "/book.json"
    let storage = SyncFolderStorage(missingParentStatus: status)
    let cloud = try cachedSyncFolderClient(storage)
    _ = try await cloud.readFile(at: path)
    await storage.removeFolder(folder)
    let result = try await cloud.writeFile(Data(), to: path, condition: .ifAbsent)
    #expect(result == nil)
    #expect(await storage.createdFolders == [folder])
    #expect(await storage.writeRequests == [["If-None-Match": "*"], ["If-None-Match": "*"]])
}

@Test func ifAbsentRetriesOnlyOnce() async throws {
    let path = "/.liliree/progress/book.json"
    let storage = SyncFolderStorage(forcedWriteStatus: 409)
    let cloud = try cachedSyncFolderClient(storage)
    await #expect(throws: CloudError.server(statusCode: 409)) {
        try await cloud.writeFile(Data(), to: path, condition: .ifAbsent)
    }
    #expect(await storage.fileWrites == [path, path])
}

@Test func versionedReadDoesNotGuessAnETag() async throws {
    let storage = SyncFolderStorage(readHeaders: ["OC-ETag": "not-a-get-etag"])
    let cloud = try cachedSyncFolderClient(storage)
    let result = try await cloud.readVersionedFile(at: "/.liliree/settings.json")
    #expect(result == VersionedData(data: Data("{}".utf8)))
}

@Test(arguments: [#"W/"version""#, #""version-gzip""#, #""version-br""#])
func versionedReadFallsBackToStrongOCETag(etag: String) async throws {
    let storage = SyncFolderStorage(readHeaders: ["ETag": etag, "oc-etag": #""file-version""#])
    let cloud = try cachedSyncFolderClient(storage)
    let result = try await cloud.readVersionedFile(at: "/.liliree/settings.json")
    #expect(result == VersionedData(data: Data("{}".utf8), etag: #""file-version""#))
}

@Test(
    arguments: [#"W/"version""#, #""version-gzip""#, #""version-br""#],
    [nil, #"W/"file-version""#, #""file-version-gzip""#, #""file-version-br""#, "unquoted", #""one", "two""#] as [String?]
)
func versionedReadOmitsUnusableETags(etag: String, ocETag: String?) async throws {
    var headers = ["ETag": etag]
    headers["OC-ETag"] = ocETag
    let cloud = try cachedSyncFolderClient(SyncFolderStorage(readHeaders: headers))
    let result = try await cloud.readVersionedFile(at: "/.liliree/settings.json")
    #expect(result == VersionedData(data: Data("{}".utf8)))
}

@Test func putFallsBackToOCETag() async throws {
    let storage = SyncFolderStorage(writeHeaders: ["oc-etag": "\"fallback\""])
    let cloud = try cachedSyncFolderClient(storage)
    let etag = try await cloud.writeFile(Data(), to: "/.liliree/settings.json", condition: .always)
    #expect(etag == "\"fallback\"")
    #expect(await storage.writeRequests == [[:]])
}
