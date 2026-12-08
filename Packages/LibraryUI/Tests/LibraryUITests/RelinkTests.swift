import Core
import CoreMocks
import Foundation
import SyncEngine
import Testing
@testable import LibraryUI

/// Forwards to a Core mock, recording relinks, registrations and flushes, and failing on request.
actor RecordingSync: ProgressSyncService {
    let inner: MockProgressSyncService
    private(set) var relinks: [(new: BookKey, previous: BookKey)] = []
    private(set) var registered: [BookIdentity] = []
    private(set) var flushes = 0
    var hasDataFails = false
    var candidatesFail = false
    var relinkFails = false

    init(_ inner: MockProgressSyncService) { self.inner = inner }

    func failHasData() { hasDataFails = true }
    func failCandidates(_ fail: Bool) { candidatesFail = fail }
    func failRelink(_ fail: Bool) { relinkFails = fail }

    func register(_ identities: [BookIdentity]) async throws {
        registered += identities
        try await inner.register(identities)
    }
    func relinkCandidates(for identity: BookIdentity) async throws -> [RelinkCandidate] {
        if candidatesFail { throw CloudError.server(statusCode: 500) }
        return try await inner.relinkCandidates(for: identity)
    }
    func hasSyncedData(for bookKey: BookKey) async throws -> Bool {
        if hasDataFails { throw CloudError.server(statusCode: 500) }
        return try await inner.hasSyncedData(for: bookKey)
    }
    func relink(_ newKey: BookKey, continuing previousKey: BookKey) async throws {
        if relinkFails { throw CloudError.server(statusCode: 500) }
        relinks.append((newKey, previousKey))
        try await inner.relink(newKey, continuing: previousKey)
    }
    func progress(for bookKey: BookKey) async throws -> ReadingProgress? { try await inner.progress(for: bookKey) }
    func save(_ progress: ReadingProgress) async throws { try await inner.save(progress) }
    func pullOnLaunch() async throws { try await inner.pullOnLaunch() }
    func pullOnOpen(for bookKey: BookKey) async throws -> ReadingProgress? { try await inner.pullOnOpen(for: bookKey) }
    func flush() async throws {
        flushes += 1
        try await inner.flush()
    }
    func library() async throws -> SyncedLibrary? { try await inner.library() }
    func save(_ library: SyncedLibrary) async throws { try await inner.save(library) }
    func settings() async throws -> SyncedReaderSettings? { try await inner.settings() }
    func save(_ settings: SyncedReaderSettings) async throws { try await inner.save(settings) }
    func applyImport(_ selection: ImportSelection) async throws -> Bool { try await inner.applyImport(selection) }
    func marker(for bookKey: BookKey) async throws -> StopMarker? { try await inner.marker(for: bookKey) }
    func save(_ marker: StopMarker) async throws { try await inner.save(marker) }
    func removeMarker(for bookKey: BookKey) async throws { try await inner.removeMarker(for: bookKey) }
    func metadataOverride(for bookKey: BookKey) async throws -> MetadataOverride? { try await inner.metadataOverride(for: bookKey) }
    func save(_ override: MetadataOverride) async throws { try await inner.save(override) }
    func sessions(for bookKey: BookKey) async throws -> [ReadingSession] { try await inner.sessions(for: bookKey) }
    func append(_ session: ReadingSession) async throws { try await inner.append(session) }
    func collections() async throws -> [BookCollection] { try await inner.collections() }
    func save(_ collections: [BookCollection]) async throws { try await inner.save(collections) }
}

/// What the coordinator asks the app: is the sync cache current, and where are pending keys kept.
@MainActor
final class RelinkEnvironment {
    var cacheIsCurrent = true
    var file: URL?
    init(file: URL) { self.file = file }
}

@MainActor
@Suite struct RelinkTests {
    let folder = URL.temporaryDirectory.appending(path: "RelinkTests-\(UUID().uuidString)")
    var file: URL { folder.appending(path: "account-folder/relink-pending.json") }
    let environment: RelinkEnvironment

    init() {
        environment = RelinkEnvironment(file: URL.temporaryDirectory.appending(path: "unused"))
        environment.file = file
    }
    /// The first sample book, as the Core previews know it.
    let book = SampleBooks.downloaded[0]
    var key: BookKey { book.key! }
    let earlierEPUB = BookKey(rawValue: "previous-epub")
    let earlierName = BookKey(rawValue: "previous-name")

    func make(_ inner: MockProgressSyncService, legacyFile: URL? = nil) -> (RelinkCoordinator, RecordingSync) {
        let sync = RecordingSync(inner)
        let environment = environment
        let relink = RelinkCoordinator(
            sync: sync,
            cacheIsCurrent: { _ in environment.cacheIsCurrent },
            pendingFile: { _ in environment.file },
            legacyFile: legacyFile
        )
        return (relink, sync)
    }

    func pendingKeys(_ url: URL? = nil) -> Set<String> {
        (try? Data(contentsOf: url ?? file)).flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) } ?? []
    }

    /// A new key, then opening the book.
    func newKeyThenOpen(_ relink: RelinkCoordinator) async -> Bool {
        relink.keyComputed(for: book)
        return await relink.prepareToOpen(book)
    }

    @Test func singleStrongMatchIntoAnEmptyKeyContinuesAutomatically() async throws {
        let (relink, sync) = make(.relinkPreview())
        #expect(await newKeyThenOpen(relink))
        #expect(relink.question == nil)
        let relinks = await sync.relinks
        #expect(relinks.map(\.previous) == [earlierEPUB])
        // Opens at the copied position.
        #expect(try await sync.progress(for: key)?.percent == 0.42)
        // Settled: opening again asks nothing and relinks nothing more.
        #expect(await relink.prepareToOpen(book))
        #expect(await sync.relinks.count == 1)
    }

    @Test func twoMatchesAtTheSameLevelAsk() async throws {
        let (relink, sync) = make(.ambiguousRelinkPreview())
        #expect(await newKeyThenOpen(relink) == false)
        let question = try #require(relink.question)
        #expect(question.book.id == book.id)
        #expect(Set(question.candidates.map(\.previousKey)) == [earlierEPUB, earlierName])
        #expect(question.candidates.allSatisfy { $0.match == .epubIdentifier })
        #expect(question.candidates.first?.continueText == "Continue from 42% (Earlier edition.epub)")
        #expect(await sync.relinks.isEmpty)
    }

    @Test func aFileNameOnlyMatchAsks() async throws {
        let earlier = BookKey(rawValue: "earlier")
        let inner = MockProgressSyncService(
            localProgress: [earlier: .init(bookKey: earlier, locator: .init(totalProgression: 0.3), percent: 0.3, updatedAt: .now, deviceName: "iPad")],
            identities: [.init(key: earlier, fileName: book.fileName)]
        )
        let (relink, sync) = make(inner)
        #expect(await newKeyThenOpen(relink) == false)
        #expect(relink.question?.candidates.map(\.match) == [.fileName])
        #expect(await sync.relinks.isEmpty)
    }

    @Test func existingDataOnTheNewKeyAsks() async throws {
        let inner = MockProgressSyncService.relinkPreview()
        try await inner.save(ReadingProgress(bookKey: key, locator: .init(totalProgression: 0.1), percent: 0.1, updatedAt: .now, deviceName: "iPhone"))
        let (relink, sync) = make(inner)
        #expect(await newKeyThenOpen(relink) == false)
        #expect(relink.question?.candidates.first?.previousKey == earlierEPUB)
        #expect(await sync.relinks.isEmpty)
    }

    @Test func aHasSyncedDataErrorAsks() async throws {
        let (relink, sync) = make(.relinkPreview())
        await sync.failHasData()
        #expect(await newKeyThenOpen(relink) == false)
        #expect(relink.question?.candidates.isEmpty == false)
        #expect(await sync.relinks.isEmpty)
    }

    @Test func aCandidatesErrorAsksAndCanBeRetried() async throws {
        let (relink, sync) = make(.relinkPreview())
        await sync.failCandidates(true)
        #expect(await newKeyThenOpen(relink) == false)
        #expect(relink.question?.couldNotCheck == true)
        #expect(await sync.relinks.isEmpty)
        // Try Again: the lookup works now and the strong match continues automatically.
        await sync.failCandidates(false)
        #expect(await relink.retry())
        #expect(await sync.relinks.map(\.previous) == [earlierEPUB])
    }

    @Test func startFreshCallsNothing() async throws {
        let (relink, sync) = make(.ambiguousRelinkPreview())
        #expect(await newKeyThenOpen(relink) == false)
        let opened = await relink.answer(nil)
        #expect(opened?.id == book.id)
        #expect(await sync.relinks.isEmpty)
        #expect(try await sync.progress(for: key) == nil)
        #expect(relink.question == nil)
        // Answered: the next open doesn't ask again.
        #expect(await relink.prepareToOpen(book))
    }

    @Test func choosingACandidateRelinksAndOpensAtTheCopiedPosition() async throws {
        let (relink, sync) = make(.ambiguousRelinkPreview())
        #expect(await newKeyThenOpen(relink) == false)
        let candidate = try #require(relink.question?.candidates.first { $0.previousKey == earlierName })
        let opened = await relink.answer(candidate)
        #expect(opened?.id == book.id)
        #expect(await sync.relinks.map(\.previous) == [earlierName])
        #expect(try await sync.progress(for: key)?.percent == 0.2)
        #expect(await relink.prepareToOpen(book))
    }

    @Test func noPositionIsSavedBeforeTheAnswer() async throws {
        let (relink, sync) = make(.ambiguousRelinkPreview())
        #expect(await newKeyThenOpen(relink) == false)
        // Cancel: the book stays closed, nothing is saved for the new key, and it asks again.
        relink.dismiss()
        #expect(try await sync.progress(for: key) == nil)
        #expect(try await sync.hasSyncedData(for: key) == false)
        #expect(await relink.prepareToOpen(book) == false)
        #expect(relink.question != nil)
    }

    @Test func aBookWithNoMatchesIsNeverAsked() async throws {
        let (relink, sync) = make(MockProgressSyncService())
        #expect(await newKeyThenOpen(relink))
        #expect(relink.question == nil)
        #expect(await sync.relinks.isEmpty)
    }

    @Test func anUnansweredQuestionComesBackAfterARestart() async throws {
        let inner = MockProgressSyncService.ambiguousRelinkPreview()
        let (first, _) = make(inner)
        #expect(await newKeyThenOpen(first) == false)
        let (second, _) = make(inner)
        #expect(await second.prepareToOpen(book) == false)
        #expect(second.question?.candidates.count == 2)
    }

    @Test func booksWithoutANewKeyOpenWithoutChecking() async throws {
        let (relink, sync) = make(.ambiguousRelinkPreview())
        #expect(await relink.prepareToOpen(book))
        #expect(await sync.relinks.isEmpty)
    }

    @Test func registersEveryBookWithAKey() async throws {
        let (relink, sync) = make(MockProgressSyncService())
        var unkeyed = book
        unkeyed.key = nil
        await relink.register(SampleBooks.downloaded + [unkeyed])
        let registered = await sync.registered
        #expect(registered.map(\.key) == SampleBooks.downloaded.map(\.key))
        #expect(registered.first == BookIdentity(key: key, nextcloudFileID: "101", epubIdentifier: SampleBooks.epubIdentifier,
                                                  fileName: "A Small Sample Book.epub"))
    }

    // MARK: Before the launch pull

    @Test func noMatchesBeforeTheLaunchPullStaysPending() async throws {
        environment.cacheIsCurrent = false
        let (relink, sync) = make(MockProgressSyncService())
        // Opens without asking, but the key isn't settled.
        #expect(await newKeyThenOpen(relink))
        #expect(relink.question == nil)
        #expect(pendingKeys() == [key.rawValue])
        #expect(await sync.relinks.isEmpty)
        // Once the cache is current, no matches settles.
        environment.cacheIsCurrent = true
        await relink.recheckPending(in: [book])
        #expect(pendingKeys().isEmpty)
    }

    /// The launch pull brings an earlier copy with a position.
    func pullBringsAnEarlierCopy(into inner: MockProgressSyncService) async throws {
        try await inner.register([BookIdentity(key: earlierEPUB, epubIdentifier: book.epubIdentifier, fileName: "Earlier edition.epub")])
        try await inner.save(ReadingProgress(bookKey: earlierEPUB, locator: .init(totalProgression: 0.42), percent: 0.42,
                                             updatedAt: .now, deviceName: "iPad"))
    }

    @Test func pendingKeyIsRecheckedAfterThePullAndAutoContinuesWhenStillEmpty() async throws {
        environment.cacheIsCurrent = false
        let inner = MockProgressSyncService()
        let (relink, sync) = make(inner)
        #expect(await newKeyThenOpen(relink))
        try await pullBringsAnEarlierCopy(into: inner)
        environment.cacheIsCurrent = true

        await relink.recheckPending(in: [book])
        #expect(await sync.relinks.map(\.previous) == [earlierEPUB])
        #expect(try await sync.progress(for: key)?.percent == 0.42)
        #expect(pendingKeys().isEmpty)
        #expect(await relink.prepareToOpen(book))
    }

    @Test func readingBeforeThePullFinishesMakesTheNextOpenAsk() async throws {
        environment.cacheIsCurrent = false
        let inner = MockProgressSyncService()
        let (relink, sync) = make(inner)
        #expect(await newKeyThenOpen(relink))
        // The reader opened fresh and saved a page turn.
        try await sync.save(ReadingProgress(bookKey: key, locator: .init(totalProgression: 0.05), percent: 0.05,
                                            updatedAt: .now, deviceName: "iPhone"))
        try await pullBringsAnEarlierCopy(into: inner)
        environment.cacheIsCurrent = true

        await relink.recheckPending(in: [book])
        // Never automatic now: the new key has data. The next open asks.
        #expect(await sync.relinks.isEmpty)
        #expect(pendingKeys() == [key.rawValue])
        #expect(await relink.prepareToOpen(book) == false)
        #expect(relink.question?.candidates.map(\.previousKey) == [earlierEPUB])
        // Choosing "Start Fresh" keeps where the reader is.
        _ = await relink.answer(nil)
        #expect(try await sync.progress(for: key)?.percent == 0.05)
    }

    @Test func pendingListIsPerAccountAndFolder() async throws {
        let (relink, _) = make(.ambiguousRelinkPreview())
        #expect(await newKeyThenOpen(relink) == false)
        relink.dismiss()
        // Another account or sync folder: this key isn't pending there.
        let other = folder.appending(path: "other-folder/relink-pending.json")
        environment.file = other
        #expect(await relink.prepareToOpen(book))
        #expect(pendingKeys(other).isEmpty)
        // Back to the first: still asks.
        environment.file = file
        #expect(await relink.prepareToOpen(book) == false)
    }

    @Test func anEarlierSingleListMovesToTheFolderInUse() async throws {
        let legacy = folder.appending(path: "Library/relink-pending.json")
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Set([key.rawValue])).write(to: legacy)
        let (relink, _) = make(.ambiguousRelinkPreview(), legacyFile: legacy)
        #expect(await relink.prepareToOpen(book) == false)
        #expect(pendingKeys() == [key.rawValue])
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
    }

    @Test func failedRelinkReenablesTheSheetWithAMessage() async throws {
        let (relink, sync) = make(.ambiguousRelinkPreview())
        #expect(await newKeyThenOpen(relink) == false)
        await sync.failRelink(true)
        let candidate = try #require(relink.question?.candidates.first)
        #expect(await relink.answer(candidate) == nil)
        #expect(relink.question != nil)
        #expect(relink.isAnswering == false)
        #expect(relink.message == "Couldn't continue from that copy. Try again, or start fresh.")
        #expect(pendingKeys() == [key.rawValue])
        // Trying again works.
        await sync.failRelink(false)
        #expect(await relink.answer(candidate)?.id == book.id)
        #expect(relink.message == nil)
    }

    // MARK: With SyncController

    @Test func offlinePullDoesNotSettleNoMatches() async throws {
        let cloud = MockCloudFileService(includeSampleLibrary: false)
        await cloud.setFailure(.offline)
        let controller = makeController(cloud: cloud)
        await controller.setAccount(relinkAccount, books: [])
        await controller.launchPull?.value
        #expect(controller.accountPulls == 1)
        #expect(await controller.isCacheCurrent() == false)
        let relink = RelinkCoordinator(
            sync: controller.service,
            cacheIsCurrent: { await controller.waitForCurrentCache(timeout: $0) },
            pendingFile: { await controller.relinkPendingFile(timeout: $0) }
        )
        #expect(await newKeyThenOpen(relink))
        let pendingFile = try #require(await controller.relinkPendingFile(timeout: .zero))
        #expect(pendingFile == SyncDirectory(root: folder).relinkPendingFile(account: relinkAccount, folderPath: "/.liliree"))
        #expect(pendingKeys(pendingFile) == [key.rawValue])
    }

    @Test func onlinePullMakesTheCacheCurrent() async throws {
        let controller = makeController(cloud: MockCloudFileService(includeSampleLibrary: false))
        await controller.setAccount(relinkAccount, books: [])
        await controller.launchPull?.value
        #expect(await controller.isCacheCurrent())
        #expect(await controller.waitForCurrentCache(timeout: .zero))
    }

    @Test func signedOutNoMatchesSettles() async throws {
        let controller = makeController(cloud: MockCloudFileService(includeSampleLibrary: false))
        await controller.setAccount(nil, books: [])
        #expect(await controller.isCacheCurrent())
        let relink = RelinkCoordinator(
            sync: controller.service,
            cacheIsCurrent: { await controller.waitForCurrentCache(timeout: $0) },
            pendingFile: { await controller.relinkPendingFile(timeout: $0) }
        )
        #expect(await newKeyThenOpen(relink))
        let pendingFile = try #require(await controller.relinkPendingFile(timeout: .zero))
        #expect(pendingFile.lastPathComponent.hasSuffix(".relink-pending.json"))
        #expect(pendingKeys(pendingFile).isEmpty)
    }

    @Test func aFallbackEngineIsNotACurrentCache() async throws {
        struct Broken: Error {}
        let controller = makeController(cloud: MockCloudFileService(includeSampleLibrary: false), storage: { _, _ in throw Broken() })
        await controller.setAccount(relinkAccount, books: [])
        #expect(await controller.isCacheCurrent() == false)
    }

    func makeController(cloud: MockCloudFileService, storage: SyncStorageFactory? = nil) -> SyncController {
        SyncController(
            deviceStore: InMemoryDeviceIDStore(id: "0F8B1C4E-2D7A-4E59-9B3C-6A1D2E3F4A5B"),
            deviceName: "iPhone",
            protectedDataAvailable: { true },
            directory: SyncDirectory(root: folder),
            makeEngine: { storage, configuration, device, directory in
                try SyncEngine(storage: storage, configuration: configuration, device: device, localDirectory: directory)
            },
            storage: storage ?? { _, _ in cloud },
            background: QuietBackground()
        )
    }

    // MARK: Library hook

    @Test func aDownloadReportsItsNewKeyOnce() async throws {
        let root = URL.temporaryDirectory.appending(path: "RelinkTests-\(UUID().uuidString)")
        let store = LibraryStore(cloud: MockCloudFileService(), directory: LibraryDirectory(root: root)) { _, _ in
            BookDetails(title: "Book", epubIdentifier: "urn:x")
        }
        var reported: [Book] = []
        store.onNewKey = { reported.append($0) }
        await store.addFolder("/Books")
        let listed = try #require(store.books.first { $0.fileName == "A Small Sample Book.epub" })
        let ready = try await store.prepareForReading(listed)
        #expect(reported.map(\.key) == [ready.key])
        #expect(reported.first?.epubIdentifier == "urn:x")
        // Identical bytes downloaded again keep the key: nothing to check.
        store.removeDownload(ready)
        _ = try await store.prepareForReading(ready)
        #expect(reported.count == 1)
    }

    @Test func anImportedBookReportsItsKey() async throws {
        let root = URL.temporaryDirectory.appending(path: "RelinkTests-\(UUID().uuidString)")
        let store = LibraryStore(cloud: MockCloudFileService(), directory: LibraryDirectory(root: root)) { _, _ in nil }
        var reported: [Book] = []
        store.onNewKey = { reported.append($0) }
        let imported = try await store.importFile(at: SampleBooks.epubURL)
        #expect(reported.map(\.key) == [imported.key])
    }
}

private let relinkAccount = CloudAccount(provider: .nextcloud, serverURL: URL(string: "https://cloud.example.com")!, loginName: "reader")

@MainActor
private final class QuietBackground: BackgroundExecution {
    func begin(_ name: String, expiration: @escaping @MainActor () -> Void) -> Int { 1 }
    func end(_ id: Int) {}
}
