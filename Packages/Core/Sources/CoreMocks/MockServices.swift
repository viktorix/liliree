import Core
import Foundation

/// Approves every login after an optional delay.
public actor MockCloudLoginService: CloudLoginService {
    public var approvalDelay: Duration
    public var failure: CloudError?
    public private(set) var signedOut: [CloudAccount] = []
    public private(set) var restoreSignInCalls: [CloudAccount] = []

    private let restoreSignInResult: Result<CloudAccount?, CloudError>

    public init(
        approvalDelay: Duration = .zero,
        failure: CloudError? = nil,
        restoreSignInResult: Result<CloudAccount?, CloudError> = .success(nil)
    ) {
        self.approvalDelay = approvalDelay
        self.failure = failure
        self.restoreSignInResult = restoreSignInResult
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

    public func restoreSignIn(provider: BookSource.Provider, serverURL: URL, loginName: String) async throws -> CloudAccount? {
        restoreSignInCalls.append(CloudAccount(provider: provider, serverURL: serverURL, loginName: loginName))
        return try restoreSignInResult.get()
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
    private var identitiesByKey: [BookKey: BookIdentity] = [:]
    private var markerRemovals: [BookKey: Date] = [:]
    private var markers: [BookKey: StopMarker] = [:]
    private var overrides: [BookKey: MetadataOverride] = [:]
    private var sessionsByKey: [BookKey: [ReadingSession]] = [:]
    private var storedCollections: [BookCollection] = []
    private var retryLaunchPullStatus: LaunchPullStatus?
    private var launchPullStatus: LaunchPullStatus
    private var remoteFileStates: [SharedSyncFile: RemoteFileState]

    public var failure: CloudError?

    public init(
        device: DeviceIdentity = DeviceIdentity(id: "sample-iphone", name: "iPhone"),
        localProgress: [BookKey: ReadingProgress] = [:],
        remoteProgress: [BookKey: ReadingProgress] = [:],
        library: SyncedLibrary? = nil,
        settings: SyncedReaderSettings? = nil,
        identities: [BookIdentity] = [],
        launchPullStatus: LaunchPullStatus = .init(outcome: .notRun),
        remoteFileStates: [SharedSyncFile: RemoteFileState] = [:]
    ) {
        for identity in identities {
            if let key = identity.key { identitiesByKey[key] = identity }
        }
        self.device = device
        progressByKey = localProgress
        remoteProgressByKey = remoteProgress
        storedLibrary = library
        storedSettings = settings
        self.launchPullStatus = launchPullStatus
        self.remoteFileStates = remoteFileStates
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

    /// A unique EPUB match for the first sample book, plus a weaker file-name candidate.
    public static func relinkPreview() -> MockProgressSyncService {
        makeRelinkPreview(ambiguous: false)
    }

    /// Two EPUB matches for the first sample book, requiring the App to ask which one to use.
    public static func ambiguousRelinkPreview() -> MockProgressSyncService {
        makeRelinkPreview(ambiguous: true)
    }

    private static func makeRelinkPreview(ambiguous: Bool) -> MockProgressSyncService {
        guard let book = SampleBooks.downloaded.first, let key = book.key else {
            preconditionFailure("Missing sample EPUB key")
        }
        let oldEPUB = BookKey(rawValue: "previous-epub")
        let oldName = BookKey(rawValue: "previous-name")
        let now = Date.now
        return MockProgressSyncService(localProgress: [
            oldEPUB: .init(bookKey: oldEPUB, locator: .init(totalProgression: 0.42), percent: 0.42,
                           updatedAt: now, deviceName: "iPad"),
            oldName: .init(bookKey: oldName, locator: .init(totalProgression: 0.2), percent: 0.2,
                           updatedAt: now.addingTimeInterval(-60), deviceName: "iPhone")
        ], identities: [
            .init(key: key, epubIdentifier: book.epubIdentifier, fileName: book.fileName),
            .init(key: oldEPUB, epubIdentifier: book.epubIdentifier, fileName: "Earlier edition.epub"),
            .init(key: oldName, epubIdentifier: ambiguous ? book.epubIdentifier : nil, fileName: book.fileName)
        ])
    }

    public func register(_ identities: [BookIdentity]) async throws {
        try check()
        for identity in identities {
            if let key = identity.key { identitiesByKey[key] = identity }
        }
    }

    private func latestProgress(for key: BookKey) -> ReadingProgress? {
        let local = progressByKey[key]
        if let remote = remoteProgressByKey[key], remote.isNewer(than: local) { return remote }
        return local
    }

    public func relinkCandidates(for identity: BookIdentity) async throws -> [RelinkCandidate] {
        try check()
        return identitiesByKey.compactMap { key, previous -> RelinkCandidate? in
            guard key != identity.key, containsSyncedData(for: key) else { return nil }
            let match: RelinkCandidate.Match
            if let id = identity.nextcloudFileID, !id.isEmpty, id == previous.nextcloudFileID {
                match = .nextcloudFileID
            } else if let id = identity.epubIdentifier, !id.isEmpty, id == previous.epubIdentifier {
                match = .epubIdentifier
            } else if !identity.fileName.isEmpty, identity.fileName == previous.fileName {
                match = .fileName
            } else { return nil }
            return .init(previousKey: key, fileName: previous.fileName, match: match, progress: latestProgress(for: key))
        }.sorted {
            if $0.match != $1.match { return $0.match > $1.match }
            switch ($0.progress?.updatedAt, $1.progress?.updatedAt) {
            case let (lhs?, rhs?) where lhs != rhs: return lhs > rhs
            case (_?, nil): return true
            case (nil, _?): return false
            default: return $0.previousKey.rawValue < $1.previousKey.rawValue
            }
        }
    }

    public func hasSyncedData(for bookKey: BookKey) async throws -> Bool {
        try check()
        return containsSyncedData(for: bookKey)
    }

    private func containsSyncedData(for bookKey: BookKey) -> Bool {
        progressByKey[bookKey] != nil || remoteProgressByKey[bookKey] != nil
            || markers[bookKey] != nil || markerRemovals[bookKey] != nil
            || overrides[bookKey] != nil || !sessionsByKey[bookKey, default: []].isEmpty
    }

    public func relink(_ newKey: BookKey, continuing previousKey: BookKey) async throws {
        try check()
        guard newKey != previousKey else { return }
        let destination = latestProgress(for: newKey)
        if var progress = latestProgress(for: previousKey), progress.isNewer(than: destination) {
            progress.bookKey = newKey
            progressByKey[newKey] = progress
        } else if let destination {
            progressByKey[newKey] = destination
        }
        let oldMarkerDate = markerRemovals[previousKey] ?? markers[previousKey]?.createdAt
        let newMarkerDate = markerRemovals[newKey] ?? markers[newKey]?.createdAt
        if let oldMarkerDate, newMarkerDate.map({ oldMarkerDate > $0 }) ?? true {
            var marker = markers[previousKey]
            marker?.bookKey = newKey
            markers[newKey] = marker
            markerRemovals[newKey] = markerRemovals[previousKey]
        }
        if var override = overrides[previousKey], overrides[newKey].map({ override.updatedAt > $0.updatedAt }) ?? true {
            override.bookKey = newKey
            overrides[newKey] = override
        }
        var seen = Set(sessionsByKey[newKey, default: []])
        for var session in sessionsByKey[previousKey, default: []] {
            session.bookKey = newKey
            if seen.insert(session).inserted { sessionsByKey[newKey, default: []].append(session) }
        }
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

    /// Independently configured; pulls and saves do not infer or change this status.
    public func setLastLaunchPull(_ status: LaunchPullStatus) { launchPullStatus = status }

    /// Independently configured per file; unrelated files and launch status are unchanged.
    public func setRemoteState(_ state: RemoteFileState, ofSharedFile name: SharedSyncFile) {
        remoteFileStates[name] = state
    }

    /// Configure local diagnostics without changing the currently reported server outcome.
    public func setLaunchPullLocalIssuePaths(_ paths: [String]) { launchPullStatus.localIssuePaths = paths }

    /// Status to publish after a successful retry, independently of current status and remote file states.
    public func setRetryLaunchPullStatus(_ status: LaunchPullStatus?) { retryLaunchPullStatus = status }

    public func retryLaunchPull() async throws {
        try await pullOnLaunch()
        if let retryLaunchPullStatus { launchPullStatus = retryLaunchPullStatus }
    }

    public func lastLaunchPull() async -> LaunchPullStatus { launchPullStatus }

    public func remoteState(ofSharedFile name: SharedSyncFile) async -> RemoteFileState {
        remoteFileStates[name, default: .unknown]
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
        let previous = markerRemovals[marker.bookKey] ?? markers[marker.bookKey]?.createdAt
        guard previous.map({ marker.createdAt > $0 }) ?? true else { return }
        markerRemovals[marker.bookKey] = nil
        markers[marker.bookKey] = marker
    }

    public func removeMarker(for bookKey: BookKey) async throws {
        try check()
        let previous = markerRemovals[bookKey] ?? markers[bookKey]?.createdAt
        markerRemovals[bookKey] = max(.now, previous?.addingTimeInterval(0.001) ?? .distantPast)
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
    public var unreadable: Int
    public var sourceDate: Date?
    private let sync: any ProgressSyncService

    public init(
        sourceFolder: String? = "/Apps/Books/.Moon+/Cache",
        entries: [ImportedProgress] = [
            ImportedProgress(fileName: "A Small Sample Book.epub", percent: 0.42, updatedAt: .now.addingTimeInterval(-86_400)),
            ImportedProgress(fileName: "Some Book Not In The Library.epub", percent: 0.1,
                             serverPath: "/More Books/Some Book Not In The Library.epub"),
        ],
        unreadable: Int = 0,
        sourceDate: Date? = nil,
        sync: any ProgressSyncService = MockProgressSyncService()
    ) {
        self.sourceFolder = sourceFolder
        self.entries = entries
        self.unreadable = unreadable
        self.sourceDate = sourceDate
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
        return ImportPreview(sourceName: "Moon+ Reader", matches: matches, unmatched: unmatched,
                             unreadable: unreadable, sourceDate: sourceDate)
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
