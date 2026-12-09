import Core
import CoreMocks
import Foundation
import SyncEngine
import Testing
@testable import LibraryUI

private let account = CloudAccount(provider: .nextcloud, serverURL: URL(string: "https://cloud.example.com")!, loginName: "reader")
private let deviceID = "0F8B1C4E-2D7A-4E59-9B3C-6A1D2E3F4A5B"

@MainActor
private final class NoBackground: BackgroundExecution {
    func begin(_ name: String, expiration: @escaping @MainActor () -> Void) -> Int { 1 }
    func end(_ id: Int) {}
}

/// A clock the tests move by hand.
@MainActor
final class TestClock {
    var now = ContinuousClock.now
    func advance(by duration: Duration) { now += duration }
}

/// Retrying a launch pull that didn't complete: when the App retries, and what a retry may
/// settle or publish. The steps after a completed retry are the App's after-pull steps
/// (`afterPull`), run when `accountPulls` changes.
@MainActor
@Suite struct LaunchPullRetryTests {
    let root = URL.temporaryDirectory.appending(path: "LaunchPullRetryTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let book = SampleBooks.downloaded[0]
    let clock = TestClock()

    func controller(
        makeEngine: @escaping SyncEngineFactory,
        storage: @escaping SyncStorageFactory = { _, _ in MockCloudFileService(includeSampleLibrary: false) }
    ) -> SyncController {
        let clock = clock
        return SyncController(
            deviceStore: InMemoryDeviceIDStore(id: deviceID),
            deviceName: "iPhone",
            protectedDataAvailable: { true },
            directory: SyncDirectory(root: root),
            makeEngine: makeEngine,
            storage: storage,
            background: NoBackground(),
            now: { clock.now }
        )
    }

    /// A controller whose every engine is `engine`.
    func controller(engine: RetryEngine) -> SyncController {
        controller(makeEngine: { _, _, _, _ in engine })
    }

    /// The Core mock, offline at launch, with no library.json once a pull completes.
    func offlineEngine(retry: LaunchPullStatus? = nil, relinkError: Bool = false) async -> RetryEngine {
        let mock = MockProgressSyncService(
            launchPullStatus: .init(outcome: .offline, finishedAt: .now),
            remoteFileStates: [.library: .absent, .settings: .absent]
        )
        await mock.setRetryLaunchPullStatus(retry)
        return RetryEngine(mock, relinkError: relinkError)
    }

    func signedIn(_ controller: SyncController) async {
        await controller.setAccount(account, books: [])
        await controller.launchPull?.value
    }

    func library() async -> LibraryStore {
        let library = LibraryStore(cloud: MockCloudFileService(), directory: LibraryDirectory(root: root.appending(path: "library"))) { _, _ in nil }
        await library.addFolder("/Books")
        return library
    }

    func relink(_ controller: SyncController) -> RelinkCoordinator {
        RelinkCoordinator(
            sync: controller.service,
            cacheIsCurrent: { await controller.waitForCurrentCache(timeout: $0) },
            pendingFile: { await controller.relinkPendingFile(timeout: $0) }
        )
    }

    /// The App's steps after a launch pull, minus typography (ReaderUI's).
    func afterPull(_ controller: SyncController, library: LibraryStore, relink: RelinkCoordinator) async {
        await controller.applyLibraryFolders(to: library)
        await relink.register(library.books)
        await relink.recheckPending(in: [book])
    }

    func isPending(_ controller: SyncController) async throws -> Bool {
        let file = try #require(await controller.relinkPendingFile(timeout: .zero))
        let pending = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) } ?? []
        return pending.contains(book.key!.rawValue)
    }

    /// A new key with no matches, opened before the pull completed: it opens, and stays pending.
    func pendingKey(_ controller: SyncController, _ relink: RelinkCoordinator) async throws {
        relink.keyComputed(for: book)
        #expect(await relink.prepareToOpen(book))
        #expect(try await isPending(controller))
    }

    /// Back in the foreground (the first activation is the launch). Returns the retry, if one started.
    func foreground(_ controller: SyncController) async -> Bool? {
        controller.sceneBecameActive()
        controller.sceneBecameActive()
        return await controller.launchPullRetry?.value
    }

    // MARK: What a retry settles

    @Test func aForegroundRetryThatCompletesPublishesAndSettles() async throws {
        let engine = await offlineEngine(retry: .init(outcome: .completed, finishedAt: .now))
        let controller = controller(engine: engine)
        await signedIn(controller)
        let relink = relink(controller)
        let library = await library()
        try await pendingKey(controller, relink)
        await afterPull(controller, library: library, relink: relink)
        #expect(try await engine.library() == nil)

        let pulls = controller.accountPulls
        #expect(await foreground(controller) == true)
        #expect(await engine.retries == 1)
        // A completed retry counts as a launch pull, so the App runs its after-pull steps.
        #expect(controller.accountPulls == pulls + 1)
        await afterPull(controller, library: library, relink: relink)
        #expect(try await engine.library()?.folders == ["/Books"])
        #expect(SyncDirectory(root: root).hasJoinedFolderSync(account, folderPath: "/.liliree"))
        #expect(try await isPending(controller) == false)
    }

    @Test func aRetryThatStaysOfflineSettlesNothingAndPublishesNothing() async throws {
        let engine = await offlineEngine()
        let controller = controller(engine: engine)
        await signedIn(controller)
        let relink = relink(controller)
        let library = await library()
        try await pendingKey(controller, relink)

        let pulls = controller.accountPulls
        #expect(await foreground(controller) == false)
        #expect(await engine.retries == 1)
        #expect(controller.accountPulls == pulls)
        // Even if the App ran its steps anyway.
        await afterPull(controller, library: library, relink: relink)
        #expect(try await engine.library() == nil)
        #expect(!SyncDirectory(root: root).hasJoinedFolderSync(account, folderPath: "/.liliree"))
        #expect(try await isPending(controller))
        #expect(controller.statusLines.isEmpty)
    }

    @Test func aCompletedRetryWithLocalIssuesKeepsAKeyItCouldntCheckPending() async throws {
        let engine = await offlineEngine(
            retry: .init(outcome: .completed, finishedAt: .now, localIssuePaths: ["progress/abc.json"]),
            relinkError: true
        )
        let controller = controller(engine: engine)
        await signedIn(controller)
        let relink = relink(controller)
        let library = await library()
        relink.keyComputed(for: book)

        #expect(await foreground(controller) == true)
        await afterPull(controller, library: library, relink: relink)
        #expect(try await isPending(controller))
        // The next open asks, with Try Again.
        #expect(await relink.prepareToOpen(book) == false)
        #expect(relink.question?.couldNotCheck == true)
    }

    // MARK: When the App retries

    @Test func noRetryAfterACompletedPull() async throws {
        let mock = MockProgressSyncService(launchPullStatus: .init(outcome: .completed, finishedAt: .now))
        let engine = RetryEngine(mock)
        let controller = controller(engine: engine)
        await signedIn(controller)
        #expect(await foreground(controller) == false)
        controller.networkBecameAvailable()
        _ = await controller.launchPullRetry?.value
        await controller.retryLaunchPull(waitingUpTo: .seconds(1))
        #expect(await engine.retries == 0)
    }

    @Test func noRetrySignedOut() async throws {
        let engine = await offlineEngine(retry: .init(outcome: .completed))
        let controller = controller(engine: engine)
        await controller.setAccount(nil, books: [])
        controller.sceneBecameActive()
        controller.sceneBecameActive()
        controller.networkBecameAvailable()
        #expect(controller.launchPullRetry == nil)
        await controller.retryLaunchPull(waitingUpTo: .seconds(1))
        #expect(await engine.retries == 0)
    }

    @Test func noRetryForTheSignedOutEngineStandingInForAnAccount() async throws {
        struct NoPassword: Error {}
        let engine = await offlineEngine(retry: .init(outcome: .completed))
        let controller = controller(makeEngine: { _, _, _, _ in engine }, storage: { _, _ in throw NoPassword() })
        await controller.setAccount(account, books: [])
        #expect(controller.configuration == nil)
        controller.sceneBecameActive()
        controller.sceneBecameActive()
        controller.networkBecameAvailable()
        #expect(controller.launchPullRetry == nil)
        await controller.retryLaunchPull(waitingUpTo: .seconds(1))
        #expect(await engine.retries == 0)
    }

    @Test func automaticRetriesAreAtMostOneEvery30Seconds() async throws {
        let engine = await offlineEngine()
        let controller = controller(engine: engine)
        await signedIn(controller)
        _ = await foreground(controller)
        clock.advance(by: .seconds(29))
        controller.sceneBecameActive()
        _ = await controller.launchPullRetry?.value
        controller.networkBecameAvailable()
        _ = await controller.launchPullRetry?.value
        #expect(await engine.retries == 1)

        clock.advance(by: .seconds(1))
        controller.networkBecameAvailable()
        _ = await controller.launchPullRetry?.value
        #expect(await engine.retries == 2)
    }

    @Test func turningOnTypographyRetriesEvenRightAfterAnAutomaticRetry() async throws {
        let engine = await offlineEngine()
        let controller = controller(engine: engine)
        await signedIn(controller)
        _ = await foreground(controller)
        await controller.retryLaunchPull(waitingUpTo: .seconds(3))
        #expect(await engine.retries == 2)
        // And it doesn't count: the next automatic retry still waits for the first one's 30 seconds.
        clock.advance(by: .seconds(30))
        controller.sceneBecameActive()
        _ = await controller.launchPullRetry?.value
        #expect(await engine.retries == 3)
    }

    @Test func oneRetryInFlightAndLaterRequestsJoinIt() async throws {
        let engine = await offlineEngine(retry: .init(outcome: .completed, finishedAt: .now))
        await engine.hold()
        let controller = controller(engine: engine)
        await signedIn(controller)
        controller.sceneBecameActive()
        controller.sceneBecameActive()
        let first = try #require(controller.launchPullRetry)
        await engine.waitUntilRetryStarts()
        clock.advance(by: .seconds(60))
        controller.networkBecameAvailable()
        #expect(controller.launchPullRetry == first)
        let typography = Task { await controller.retryLaunchPull(waitingUpTo: .seconds(10)) }
        await engine.open()
        #expect(await first.value)
        await typography.value
        #expect(await engine.retries == 1)
    }

    /// The engine is held, so returning at all means the limit ended the wait.
    @Test(.timeLimit(.minutes(1))) func theTypographyWaitEndsAfterItsLimit() async throws {
        let engine = await offlineEngine(retry: .init(outcome: .completed, finishedAt: .now))
        await engine.hold()
        let controller = controller(engine: engine)
        await signedIn(controller)
        await controller.retryLaunchPull(waitingUpTo: .milliseconds(300))
        #expect(await controller.remoteState(of: .settings) == .unknown)
        // The retry carries on, and its result still applies.
        let pulls = controller.accountPulls
        await engine.open()
        _ = await controller.launchPullRetry?.value
        #expect(controller.accountPulls == pulls + 1)
        #expect(await controller.remoteState(of: .settings) == .absent)
    }

    /// The limit is longer than the test's time limit, so passing means the wait ended when the
    /// retry finished, not at the limit.
    @Test(.timeLimit(.minutes(1))) func theTypographyWaitEndsWhenTheRetryFinishes() async throws {
        let engine = await offlineEngine(retry: .init(outcome: .completed, finishedAt: .now))
        await engine.hold()
        let controller = controller(engine: engine)
        await signedIn(controller)
        let pulls = controller.accountPulls
        let wait = Task { await controller.retryLaunchPull(waitingUpTo: .seconds(600)) }
        await engine.waitUntilRetryStarts()
        await engine.open()
        await wait.value
        #expect(controller.accountPulls == pulls + 1)
        #expect(controller.launchPullRetry == nil)
    }

    /// Cancelling the caller ends the wait at once, and the retry carries on.
    @Test(.timeLimit(.minutes(1))) func cancellingTheTypographyWaitLeavesTheRetryRunning() async throws {
        let engine = await offlineEngine(retry: .init(outcome: .completed, finishedAt: .now))
        await engine.hold()
        let controller = controller(engine: engine)
        await signedIn(controller)
        let pulls = controller.accountPulls
        let wait = Task { await controller.retryLaunchPull(waitingUpTo: .seconds(600)) }
        await engine.waitUntilRetryStarts()
        let retry = try #require(controller.launchPullRetry)
        wait.cancel()
        await wait.value
        #expect(controller.accountPulls == pulls)
        await engine.open()
        #expect(await retry.value)
        #expect(controller.accountPulls == pulls + 1)
    }

    @Test func aSyncFolderChangeDuringARetryAppliesNothingFromTheOldEngine() async throws {
        let old = await offlineEngine(retry: .init(outcome: .completed, finishedAt: .now))
        await old.hold()
        let new = await offlineEngine()
        let engines = EngineQueue([old, new])
        let controller = controller(makeEngine: { _, _, _, _ in engines.next() })
        await signedIn(controller)
        let library = await library()

        controller.sceneBecameActive()
        controller.sceneBecameActive()
        let retry = try #require(controller.launchPullRetry)
        await old.waitUntilRetryStarts()
        try await controller.changeSyncFolder(to: "/Sync", libraryFolders: library.folders)
        await controller.launchPull?.value
        let pulls = controller.accountPulls
        await old.open()

        // The old engine completed, but it isn't the account's engine any more.
        #expect(await retry.value == false)
        #expect(controller.accountPulls == pulls)
        await controller.applyLibraryFolders(to: library)
        #expect(try await old.library() == nil)
        #expect(try await new.library() == nil)
        #expect(!SyncDirectory(root: root).hasJoinedFolderSync(account, folderPath: "/.liliree"))
        #expect(!SyncDirectory(root: root).hasJoinedFolderSync(account, folderPath: "/Sync"))
    }

    // MARK: Network

    @Test func onlyAPathThatBecomesSatisfiedIsAReconnection() {
        // The first path is the starting point; repeated satisfied updates don't count.
        var changes = PathChanges()
        let reconnections = [true, true, false, true, true].map { changes.update(satisfied: $0) }
        #expect(reconnections == [false, false, false, true, false])

        var offlineAtLaunch = PathChanges()
        let atLaunch = [false, true].map { offlineAtLaunch.update(satisfied: $0) }
        #expect(atLaunch == [false, true])
    }

    // MARK: Proxy

    @Test func theProxyForwardsRetriesAndDoesntWaitWithoutAnEngine() async throws {
        let proxy = SyncServiceProxy()
        try await proxy.retryLaunchPull()  // No engine: returns at once.
        let engine = await offlineEngine(retry: .init(outcome: .completed))
        await proxy.use(engine)
        try await proxy.retryLaunchPull()
        #expect(await engine.retries == 1)
        #expect(await proxy.lastLaunchPull().outcome == .completed)
        await proxy.suspend()
        try await proxy.retryLaunchPull()
        #expect(await engine.retries == 1)
        try await UnavailableSyncService().retryLaunchPull()
    }

    // MARK: Real engine

    @Test func anOfflineLaunchOnTheRealEnginePublishesAfterTheServerComesBack() async throws {
        let cloud = MockCloudFileService(includeSampleLibrary: false)
        await cloud.setFailure(.offline)
        let controller = controller(makeEngine: { storage, configuration, device, directory in
            try SyncEngine(storage: storage, configuration: configuration, device: device, localDirectory: directory)
        }, storage: { _, _ in cloud })
        await signedIn(controller)
        #expect(await controller.service.lastLaunchPull().outcome == .offline)
        let library = await library()

        await cloud.setFailure(nil)
        let pulls = controller.accountPulls
        controller.networkBecameAvailable()
        #expect(await controller.launchPullRetry?.value == true)
        #expect(controller.accountPulls == pulls + 1)
        #expect(await controller.service.lastLaunchPull().outcome == .completed)
        await controller.applyLibraryFolders(to: library)
        #expect(try await controller.service.library()?.folders == ["/Books"])
    }
}

/// Hands out engines in order, one per engine the controller creates.
private final class EngineQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var engines: [any ProgressSyncService]
    init(_ engines: [any ProgressSyncService]) { self.engines = engines }
    func next() -> any ProgressSyncService { lock.withLock { engines.removeFirst() } }
}

/// Forwards to a Core mock. Counts retries, can hold them until opened, and can fail
/// candidate lookups (as the engine does while a local issue could hide a match).
actor RetryEngine: ProgressSyncService {
    struct LocalIssue: Error {}

    let inner: MockProgressSyncService
    private let relinkError: Bool
    private var held = false
    private var heldRetries: [CheckedContinuation<Void, Never>] = []
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var retries = 0

    init(_ inner: MockProgressSyncService, relinkError: Bool = false) {
        self.inner = inner
        self.relinkError = relinkError
    }

    func hold() { held = true }

    func open() {
        held = false
        heldRetries.forEach { $0.resume() }
        heldRetries = []
    }

    func waitUntilRetryStarts() async {
        if retries > 0 { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func retryLaunchPull() async throws {
        retries += 1
        startWaiters.forEach { $0.resume() }
        startWaiters = []
        if held { await withCheckedContinuation { heldRetries.append($0) } }
        try await inner.retryLaunchPull()
    }

    func relinkCandidates(for identity: BookIdentity) async throws -> [RelinkCandidate] {
        if relinkError { throw LocalIssue() }
        return try await inner.relinkCandidates(for: identity)
    }

    func lastLaunchPull() async -> LaunchPullStatus { await inner.lastLaunchPull() }
    func remoteState(ofSharedFile name: SharedSyncFile) async -> RemoteFileState { await inner.remoteState(ofSharedFile: name) }
    func register(_ identities: [BookIdentity]) async throws { try await inner.register(identities) }
    func hasSyncedData(for bookKey: BookKey) async throws -> Bool { try await inner.hasSyncedData(for: bookKey) }
    func relink(_ newKey: BookKey, continuing previousKey: BookKey) async throws { try await inner.relink(newKey, continuing: previousKey) }
    func progress(for bookKey: BookKey) async throws -> ReadingProgress? { try await inner.progress(for: bookKey) }
    func save(_ progress: ReadingProgress) async throws { try await inner.save(progress) }
    func pullOnLaunch() async throws { try await inner.pullOnLaunch() }
    func pullOnOpen(for bookKey: BookKey) async throws -> ReadingProgress? { try await inner.pullOnOpen(for: bookKey) }
    func flush() async throws { try await inner.flush() }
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
