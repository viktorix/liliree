import Core
import Foundation

/// Approves every login after an optional delay.
public actor MockCloudLoginService: CloudLoginService {
    public var approvalDelay: Duration
    public var failure: CloudError?
    public private(set) var signedOut: [CloudAccount] = []

    public init(approvalDelay: Duration = .zero, failure: CloudError? = nil) {
        self.approvalDelay = approvalDelay
        self.failure = failure
    }

    public func beginLogin(serverURL: URL) async throws -> LoginFlow {
        if let failure { throw failure }
        guard serverURL.scheme == "https" || serverURL.scheme == "http", serverURL.host() != nil else {
            throw CloudError.invalidServerURL
        }
        return LoginFlow(
            serverURL: serverURL,
            loginURL: serverURL.appending(path: "index.php/login/v2/flow/mock"),
            pollEndpoint: serverURL.appending(path: "index.php/login/v2/poll"),
            pollToken: "mock-token"
        )
    }

    public func completeLogin(_ flow: LoginFlow) async throws -> CloudAccount {
        if approvalDelay > .zero { try await Task.sleep(for: approvalDelay) }
        try Task.checkCancellation()
        if let failure { throw failure }
        return CloudAccount(provider: .nextcloud, serverURL: flow.serverURL, loginName: "reader")
    }

    public func signOut(_ account: CloudAccount) async throws {
        signedOut.append(account)
    }
}

/// Keeps synced state in memory. Last write wins by timestamp, like the real sync folder.
public actor MockProgressSyncService: ProgressSyncService {
    private var progressByKey: [BookKey: ReadingProgress] = [:]
    private var markers: [BookKey: StopMarker] = [:]
    private var overrides: [BookKey: MetadataOverride] = [:]
    private var sessionsByKey: [BookKey: [ReadingSession]] = [:]
    private var storedCollections: [BookCollection] = []

    public var failure: CloudError?

    public init() {}

    public func setFailure(_ failure: CloudError?) { self.failure = failure }

    public func progress(for bookKey: BookKey) async throws -> ReadingProgress? {
        try check()
        return progressByKey[bookKey]
    }

    public func save(_ progress: ReadingProgress) async throws {
        try check()
        if progress.isNewer(than: progressByKey[progress.bookKey]) {
            progressByKey[progress.bookKey] = progress
        }
    }

    public func marker(for bookKey: BookKey) async throws -> StopMarker? {
        try check()
        return markers[bookKey]
    }

    public func save(_ marker: StopMarker) async throws {
        try check()
        markers[marker.bookKey] = marker
    }

    public func removeMarker(for bookKey: BookKey) async throws {
        try check()
        markers[bookKey] = nil
    }

    public func metadataOverride(for bookKey: BookKey) async throws -> MetadataOverride? {
        try check()
        return overrides[bookKey]
    }

    public func save(_ override: MetadataOverride) async throws {
        try check()
        if let existing = overrides[override.bookKey], existing.updatedAt > override.updatedAt { return }
        overrides[override.bookKey] = override
    }

    public func sessions(for bookKey: BookKey) async throws -> [ReadingSession] {
        try check()
        return sessionsByKey[bookKey, default: []]
    }

    public func append(_ session: ReadingSession) async throws {
        try check()
        sessionsByKey[session.bookKey, default: []].append(session)
    }

    public func collections() async throws -> [BookCollection] {
        try check()
        return storedCollections
    }

    public func save(_ collections: [BookCollection]) async throws {
        try check()
        storedCollections = collections
    }

    private func check() throws {
        if let failure { throw failure }
    }
}

/// Returns a fixed list of imported entries and matches them to books by file name.
public struct MockProgressImporter: ProgressImporter {
    public var sourceFolder: String?
    public var entries: [ImportedProgress]

    public init(
        sourceFolder: String? = "/Apps/Books/.Moon+/Cache",
        entries: [ImportedProgress] = [
            ImportedProgress(fileName: "A Small Sample Book.epub", percent: 0.42, updatedAt: .now.addingTimeInterval(-86_400)),
            ImportedProgress(fileName: "Some Book Not In The Library.epub", percent: 0.1),
        ]
    ) {
        self.sourceFolder = sourceFolder
        self.entries = entries
    }

    public func locateSourceFolder() async throws -> String? { sourceFolder }

    public func preview(folder: String, library: [Book], localProgress: [BookKey: ReadingProgress]) async throws -> ImportPreview {
        var matches: [ImportPreview.Match] = []
        var unmatched: [ImportedProgress] = []
        for entry in entries {
            guard let book = library.first(where: { $0.fileName == entry.fileName }) else {
                unmatched.append(entry)
                continue
            }
            let local = book.key.flatMap { localProgress[$0] }
            let localIsNewer = local.map { local in entry.updatedAt.map { local.updatedAt > $0 } ?? true } ?? false
            matches.append(.init(book: book, imported: entry, localIsNewer: localIsNewer))
        }
        return ImportPreview(matches: matches, unmatched: unmatched)
    }
}
