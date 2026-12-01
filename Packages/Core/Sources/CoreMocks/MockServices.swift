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
    private var remoteProgressByKey: [BookKey: ReadingProgress] = [:]
    private var storedLibrary: SyncedLibrary?
    private var storedSettings: SyncedReaderSettings?
    private let device: DeviceIdentity
    private var markers: [BookKey: StopMarker] = [:]
    private var overrides: [BookKey: MetadataOverride] = [:]
    private var sessionsByKey: [BookKey: [ReadingSession]] = [:]
    private var storedCollections: [BookCollection] = []

    public var failure: CloudError?

    public init(
        device: DeviceIdentity = DeviceIdentity(id: "sample-iphone", name: "iPhone"),
        localProgress: [BookKey: ReadingProgress] = [:],
        remoteProgress: [BookKey: ReadingProgress] = [:],
        library: SyncedLibrary? = nil,
        settings: SyncedReaderSettings? = nil
    ) {
        self.device = device
        progressByKey = localProgress
        remoteProgressByKey = remoteProgress
        storedLibrary = library
        storedSettings = settings
    }

    /// A synced library, custom typography, and an iPad ahead on the sample EPUB.
    public static func phase2Preview() -> MockProgressSyncService {
        let phone = DeviceIdentity(id: "sample-iphone", name: "iPhone")
        let tablet = DeviceIdentity(id: "sample-ipad", name: "Viktor's iPad")
        let now = Date.now
        guard let key = SampleBooks.downloaded.first?.key else {
            preconditionFailure("Missing sample EPUB key")
        }
        let local = ReadingProgress(
            bookKey: key,
            locator: .init(href: "OEBPS/chapter1.xhtml", type: "application/xhtml+xml", locations: .init(totalProgression: 0.2, position: 2)),
            percent: 0.2, positionIndex: 2, updatedAt: now.addingTimeInterval(-60), deviceName: phone.name, deviceID: phone.id
        )
        let remote = ReadingProgress(
            bookKey: key,
            locator: .init(href: "OEBPS/chapter2.xhtml", type: "application/xhtml+xml", locations: .init(totalProgression: 0.75, position: 7)),
            percent: 0.75, positionIndex: 7, updatedAt: now, deviceName: tablet.name, deviceID: tablet.id
        )
        return MockProgressSyncService(
            device: phone, localProgress: [key: local], remoteProgress: [key: remote],
            library: .init(folders: ["/Books"], devices: [.init(identity: phone, lastSeen: now), .init(identity: tablet, lastSeen: now)]),
            settings: .init(font: .georgia, fontSize: 1.2, lineSpacing: .relaxed, theme: .dark, defaultReadingMode: .scroll)
        )
    }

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

    public func pullOnLaunch() async throws {
        try check()
        for (key, remote) in remoteProgressByKey where progressByKey[key] == nil {
            progressByKey[key] = remote
        }
    }

    public func pullOnOpen(for bookKey: BookKey) async throws -> ReadingProgress? {
        try check()
        guard let remote = remoteProgressByKey[bookKey] else { return nil }
        guard let local = progressByKey[bookKey] else {
            progressByKey[bookKey] = remote
            return nil
        }
        guard remote.deviceID != device.id,
              remote.isNewer(than: local), remote.percent > local.percent else { return nil }
        return remote
    }

    public func flush() async throws {
        try check()
        for (key, local) in progressByKey where local.isNewer(than: remoteProgressByKey[key]) {
            remoteProgressByKey[key] = local
        }
    }

    public func library() async throws -> SyncedLibrary? {
        try check()
        return storedLibrary
    }

    public func save(_ library: SyncedLibrary) async throws {
        try check()
        try library.validateWrite(replacingSchemaVersion: storedLibrary?.schemaVersion)
        storedLibrary = library
    }

    public func settings() async throws -> SyncedReaderSettings? {
        try check()
        return storedSettings
    }

    public func save(_ settings: SyncedReaderSettings) async throws {
        try check()
        try settings.validateWrite(replacingSchemaVersion: storedSettings?.schemaVersion)
        storedSettings = settings
    }

    public func applyImport(_ selection: ImportSelection) async throws -> Bool {
        try check()
        let key = selection.match.book.key
        guard let progress = try selection.progressForApply(
            device: device,
            local: key.flatMap { progressByKey[$0] },
            remote: key.flatMap { remoteProgressByKey[$0] }
        ) else { return false }
        progressByKey[progress.bookKey] = progress
        return true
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

/// Previews sample imports by file name and applies selected entries through the injected sync service.
public struct MockProgressImporter: ProgressImporter {
    public var sourceFolder: String?
    public var entries: [ImportedProgress]
    private let sync: any ProgressSyncService

    public init(
        sourceFolder: String? = "/Apps/Books/.Moon+/Cache",
        entries: [ImportedProgress] = [
            ImportedProgress(fileName: "A Small Sample Book.epub", percent: 0.42, updatedAt: .now.addingTimeInterval(-86_400)),
            ImportedProgress(fileName: "Some Book Not In The Library.epub", percent: 0.1),
        ],
        sync: any ProgressSyncService = MockProgressSyncService()
    ) {
        self.sourceFolder = sourceFolder
        self.entries = entries
        self.sync = sync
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
        return ImportPreview(sourceName: "Moon+ Reader", matches: matches, unmatched: unmatched)
    }

    public func apply(_ selections: [ImportSelection]) async -> [ImportApplyResult] {
        var results: [ImportApplyResult] = []
        for selection in selections {
            let outcome: ImportApplyResult.Outcome
            do {
                outcome = try await sync.applyImport(selection) ? .applied : .skipped
            } catch {
                outcome = .failed(message: error.localizedDescription)
            }
            results.append(.init(bookID: selection.match.id, outcome: outcome))
        }
        return results
    }
}
