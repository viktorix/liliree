import Core
import CoreMocks
import Foundation
import Testing
@testable import LibraryUI

private let account = CloudAccount(provider: .nextcloud, serverURL: URL(string: "https://cloud.example.com")!, loginName: "reader")
private let deviceID = "0F8B1C4E-2D7A-4E59-9B3C-6A1D2E3F4A5B"

@MainActor
private final class NoBackground: BackgroundExecution {
    func begin(_ name: String, expiration: @escaping @MainActor () -> Void) -> Int { 1 }
    func end(_ id: Int) {}
}

/// Settings → Sync shows local sync issues from the account engine's last launch pull, in plain
/// words, with Try Again.
@MainActor
@Suite struct LocalSyncIssuesTests {
    let root = URL.temporaryDirectory.appending(path: "LocalSyncIssuesTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let issues = ["progress/abc.json", "shared.json"]

    func controller(
        makeEngine: @escaping SyncEngineFactory,
        storage: @escaping SyncStorageFactory = { _, _ in MockCloudFileService(includeSampleLibrary: false) }
    ) -> SyncController {
        SyncController(
            deviceStore: InMemoryDeviceIDStore(id: deviceID),
            deviceName: "iPhone",
            protectedDataAvailable: { true },
            directory: SyncDirectory(root: root),
            makeEngine: makeEngine,
            storage: storage,
            background: NoBackground()
        )
    }

    /// The Core mock, its launch pull completed with `issues`; a retry completes with `retry`'s paths.
    func engine(_ outcome: LaunchPullStatus.Outcome = .completed, retry: LaunchPullStatus? = nil) async -> RetryEngine {
        let mock = MockProgressSyncService(launchPullStatus: .init(outcome: outcome, finishedAt: .now, localIssuePaths: issues))
        await mock.setRetryLaunchPullStatus(retry)
        return RetryEngine(mock)
    }

    func signedIn(_ controller: SyncController) async {
        await controller.setAccount(account, books: [])
        await controller.launchPull?.value
    }

    // MARK: The row

    @Test func theRowShowsWithIssuesAndHidesWhenTheyClear() async throws {
        let engine = await engine(retry: .init(outcome: .completed, finishedAt: .now))
        let controller = controller(makeEngine: { _, _, _, _ in engine })
        #expect(controller.localIssuePaths.isEmpty)
        await signedIn(controller)
        #expect(controller.localIssuePaths == issues)

        await controller.retryLocalIssues()
        #expect(controller.localIssuePaths.isEmpty)
    }

    @Test func noIssuesNoRow() async throws {
        let mock = MockProgressSyncService(launchPullStatus: .init(outcome: .completed, finishedAt: .now))
        let controller = controller(makeEngine: { _, _, _, _ in mock })
        await signedIn(controller)
        #expect(controller.localIssuePaths.isEmpty)
    }

    @Test func signingOutHidesTheRow() async throws {
        let engine = await engine()
        let controller = controller(makeEngine: { _, _, _, _ in engine })
        await signedIn(controller)
        #expect(!controller.localIssuePaths.isEmpty)
        await controller.setAccount(nil, books: [])
        await controller.launchPull?.value
        #expect(controller.localIssuePaths.isEmpty)
    }

    @Test func aStandInEngineShowsNoRow() async throws {
        struct NoPassword: Error {}
        let engine = await engine()
        let controller = controller(makeEngine: { _, _, _, _ in engine }, storage: { _, _ in throw NoPassword() })
        await controller.setAccount(account, books: [])
        await controller.launchPull?.value
        #expect(controller.configuration == nil)
        #expect(controller.localIssuePaths.isEmpty)
    }

    @Test func aNewSyncFolderStartsWithoutTheOldFoldersIssues() async throws {
        let old = await engine()
        let new = RetryEngine(MockProgressSyncService(launchPullStatus: .init(outcome: .completed, finishedAt: .now)))
        let engines = [old, new]
        let made = Counter()
        let controller = controller(makeEngine: { _, _, _, _ in engines[made.next()] })
        await signedIn(controller)
        #expect(controller.localIssuePaths == issues)
        try await controller.changeSyncFolder(to: "/Sync", libraryFolders: [])
        await controller.launchPull?.value
        #expect(controller.localIssuePaths.isEmpty)
    }

    // MARK: Try Again

    @Test func tryAgainRetriesEvenAfterACompletedPull() async throws {
        let engine = await engine(retry: .init(outcome: .completed, finishedAt: .now))
        let controller = controller(makeEngine: { _, _, _, _ in engine })
        await signedIn(controller)
        let pulls = controller.accountPulls
        await controller.retryLocalIssues()
        #expect(await engine.retries == 1)
        // It completed: the after-pull steps run again (a lookup that failed may work now).
        #expect(controller.accountPulls == pulls + 1)
    }

    @Test func tryAgainThatStaysOfflineUpdatesTheIssuesButSettlesNothing() async throws {
        let engine = await engine(.offline, retry: .init(outcome: .offline, finishedAt: .now, localIssuePaths: ["links/abc.json"]))
        let controller = controller(makeEngine: { _, _, _, _ in engine })
        await signedIn(controller)
        let pulls = controller.accountPulls
        await controller.retryLocalIssues()
        #expect(await engine.retries == 1)
        #expect(controller.localIssuePaths == ["links/abc.json"])
        #expect(controller.accountPulls == pulls)
    }

    @Test func tryAgainSignedOutDoesNothing() async throws {
        let engine = await engine()
        let controller = controller(makeEngine: { _, _, _, _ in engine })
        await controller.setAccount(nil, books: [])
        await controller.retryLocalIssues()
        #expect(await engine.retries == 0)
    }

    // MARK: Plain words

    func book(_ title: String, key: String?) -> Book {
        Book(key: key.map(BookKey.init(rawValue:)), source: .init(provider: .nextcloud, path: "/Books/\(title).epub"), format: .epub, title: title)
    }

    @Test func booksInTheLibraryShowByTitle() {
        let books = [book("Moby-Dick", key: "aaa"), book("Emma", key: "bbb"), book("Not Downloaded", key: nil)]
        let items = LocalSyncIssues.items(
            for: ["progress/aaa.json", "markers/aaa.json", "stats/bbb.json", "links/aaa.json"], books: books)
        #expect(items == [.book("Emma"), .book("Moby-Dick")])
    }

    @Test func otherPathsFallBackToGenericWords() {
        let books = [book("Emma", key: "bbb")]
        let items = LocalSyncIssues.items(
            for: ["shared.json", "metadata/zzz.json", "identities/yyy.json", "progress/bbb.json", "something-new.json"], books: books)
        #expect(items == [.book("Emma"), .bookData, .syncSettings])
        #expect(items.map(\.title) == ["Emma", "Book data", "Sync settings"])
    }

    @Test func noPathOrKeyEverShows() {
        let key = String(repeating: "c", count: 64)
        let paths = ["progress/\(key).json", "shared.json", "quarantine/root/shared.2026.json"]
        for title in LocalSyncIssues.items(for: paths, books: []).map(\.title) {
            #expect(!title.contains("/"))
            #expect(!title.contains(".json"))
            #expect(!title.contains(key))
        }
    }

    @Test func theSummaryIsPlain() {
        #expect(LocalSyncIssues.summary.hasPrefix("Some sync data couldn't be saved on this "))
    }

    // MARK: Network

    @Test func startingTheNetworkWatcherTwiceIsHarmless() {
        let watcher = NetworkWatcher {}
        watcher.start()
        watcher.start()
        #expect(watcher.isStarted)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { defer { value += 1 }; return value } }
}
