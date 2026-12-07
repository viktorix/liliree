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

/// Whether a re-link key, a library folder list and a typography first-enable are settled by
/// the engine's own launch pull status, not by the App asking the server.
@MainActor
@Suite struct LaunchPullStatusTests {
    let root = URL.temporaryDirectory.appending(path: "LaunchPullStatusTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let book = SampleBooks.downloaded[0]

    /// A controller whose account engine is the Core mock, reporting what it's set to.
    func controller(engine: MockProgressSyncService) -> SyncController {
        SyncController(
            deviceStore: InMemoryDeviceIDStore(id: deviceID),
            deviceName: "iPhone",
            protectedDataAvailable: { true },
            directory: SyncDirectory(root: root),
            makeEngine: { _, _, _, _ in engine },
            storage: { _, _ in MockCloudFileService(includeSampleLibrary: false) },
            background: NoBackground()
        )
    }

    /// A controller on the real engine over a mock server.
    func controller(cloud: MockCloudFileService) -> SyncController {
        SyncController(
            deviceStore: InMemoryDeviceIDStore(id: deviceID),
            deviceName: "iPhone",
            protectedDataAvailable: { true },
            directory: SyncDirectory(root: root),
            makeEngine: { storage, configuration, device, directory in
                try SyncEngine(storage: storage, configuration: configuration, device: device, localDirectory: directory)
            },
            storage: { _, _ in cloud },
            background: NoBackground()
        )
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

    /// A new key with no matches, then opening the book. Returns the key's pending state after.
    func newKeyWithNoMatchesStaysPending(_ controller: SyncController) async throws -> Bool {
        let relink = relink(controller)
        relink.keyComputed(for: book)
        #expect(await relink.prepareToOpen(book))
        let file = try #require(await controller.relinkPendingFile(timeout: .zero))
        let pending = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) } ?? []
        return pending.contains(book.key!.rawValue)
    }

    func engine(_ outcome: LaunchPullStatus.Outcome, library state: RemoteFileState) -> MockProgressSyncService {
        MockProgressSyncService(
            launchPullStatus: .init(outcome: outcome, finishedAt: .now),
            remoteFileStates: [.library: state, .settings: state]
        )
    }

    // MARK: Engine-reported status

    @Test(arguments: [LaunchPullStatus.Outcome.offline, .incomplete, .notRun])
    func aPullThatDidntCompleteSettlesNothingAndPublishesNothing(_ outcome: LaunchPullStatus.Outcome) async throws {
        // Even if the engine said "absent", absence isn't final without a completed pull.
        for state in [RemoteFileState.unknown, .absent] {
            let engine = engine(outcome, library: state)
            let controller = controller(engine: engine)
            await controller.setAccount(account, books: [])
            #expect(await controller.isCacheCurrent() == false)
            #expect(await controller.remoteState(of: .library) == .unknown)
            #expect(try await newKeyWithNoMatchesStaysPending(controller))

            let library = await library()
            await controller.applyLibraryFolders(to: library)
            #expect(try await engine.library() == nil)
            #expect(!SyncDirectory(root: root).hasJoinedFolderSync(account, folderPath: "/.liliree"))
            #expect(library.folders == ["/Books"])
        }
    }

    @Test func aCompletedPullWithNoLibraryFilePublishes() async throws {
        let engine = engine(.completed, library: .absent)
        let controller = controller(engine: engine)
        await controller.setAccount(account, books: [])
        #expect(await controller.isCacheCurrent())
        let library = await library()
        await controller.applyLibraryFolders(to: library)
        #expect(try await engine.library()?.folders == ["/Books"])
        #expect(SyncDirectory(root: root).hasJoinedFolderSync(account, folderPath: "/.liliree"))
    }

    @Test func aCompletedPullSettlesNoMatches() async throws {
        let controller = controller(engine: engine(.completed, library: .absent))
        await controller.setAccount(account, books: [])
        #expect(try await newKeyWithNoMatchesStaysPending(controller) == false)
    }

    @Test func aCompletedPullWithALibraryFileItCouldntReadWaits() async throws {
        let engine = engine(.completed, library: .present)
        let controller = controller(engine: engine)
        await controller.setAccount(account, books: [])
        await controller.applyLibraryFolders(to: await library())
        #expect(try await engine.library() == nil)
        #expect(!SyncDirectory(root: root).hasJoinedFolderSync(account, folderPath: "/.liliree"))
    }

    @Test func signedOutResultsAreFinalWithoutAPull() async throws {
        let controller = controller(engine: engine(.notRun, library: .unknown))
        await controller.setAccount(nil, books: [])
        #expect(await controller.isCacheCurrent())
        #expect(await controller.remoteState(of: .library) == .unknown)
    }

    // MARK: Proxy

    @Test func theProxyForwardsAndDoesntWaitWithoutAnEngine() async throws {
        let proxy = SyncServiceProxy()
        // No engine: answers at once, "don't know".
        #expect(await proxy.lastLaunchPull() == LaunchPullStatus(outcome: .notRun))
        #expect(await proxy.remoteState(ofSharedFile: .settings) == .unknown)
        let finished = Date(timeIntervalSince1970: 1_000)
        let engine = MockProgressSyncService(
            launchPullStatus: .init(outcome: .completed, finishedAt: finished), remoteFileStates: [.settings: .present])
        await proxy.use(engine)
        #expect(await proxy.lastLaunchPull() == LaunchPullStatus(outcome: .completed, finishedAt: finished))
        #expect(await proxy.remoteState(ofSharedFile: .settings) == .present)
        #expect(await proxy.remoteState(ofSharedFile: .collections) == .unknown)
        // Being replaced: "don't know" again.
        await proxy.suspend()
        #expect(await proxy.lastLaunchPull() == LaunchPullStatus(outcome: .notRun))
        #expect(await proxy.remoteState(ofSharedFile: .settings) == .unknown)
    }

    // MARK: One engine throughout

    @Test func aSyncFolderChangeDuringFolderSyncDoesntMixEngines() async throws {
        let completed = LaunchPullStatus(outcome: .completed, finishedAt: .now)
        // The old folder's engine: no library.json. The new one has one, so asking it would wait.
        let old = GatedEngine(MockProgressSyncService(launchPullStatus: completed, remoteFileStates: [.library: .absent]), gated: true)
        let new = GatedEngine(MockProgressSyncService(launchPullStatus: completed, remoteFileStates: [.library: .present]), gated: false)
        let engines = EngineQueue([old, new])
        let controller = SyncController(
            deviceStore: InMemoryDeviceIDStore(id: deviceID),
            deviceName: "iPhone",
            protectedDataAvailable: { true },
            directory: SyncDirectory(root: root),
            makeEngine: { _, _, _, _ in engines.next() },
            storage: { _, _ in MockCloudFileService(includeSampleLibrary: false) },
            background: NoBackground()
        )
        await controller.setAccount(account, books: [])
        let library = await library()

        let applying = Task { await controller.applyLibraryFolders(to: library) }
        // The folder sync has asked the old engine for its list and is waiting there.
        await old.waitUntilLibraryIsRequested()
        try await controller.changeSyncFolder(to: "/Sync", libraryFolders: library.folders)
        await old.open()
        await applying.value

        // The old engine both answered and received the list; the new one was never asked.
        #expect(await old.remoteStateRequests == [.library])
        #expect(await new.remoteStateRequests.isEmpty)
        #expect(try await old.library()?.folders == ["/Books"])
        #expect(try await new.library() == nil)
        // And the old folder isn't marked joined from a result that arrived after the change.
        #expect(!SyncDirectory(root: root).hasJoinedFolderSync(account, folderPath: "/.liliree"))
        #expect(!SyncDirectory(root: root).hasJoinedFolderSync(account, folderPath: "/Sync"))
    }

    // MARK: Real engine

    @Test func anOfflinePullOnTheRealEngineSettlesNothingAndPublishesNothing() async throws {
        let cloud = MockCloudFileService(includeSampleLibrary: false)
        await cloud.setFailure(.offline)
        let controller = controller(cloud: cloud)
        await controller.setAccount(account, books: [])
        await controller.launchPull?.value
        #expect(await controller.service.lastLaunchPull().outcome == .offline)
        // Back online, but the pull didn't complete: still not current until the next pull.
        await cloud.setFailure(nil)
        #expect(await controller.isCacheCurrent() == false)
        #expect(try await newKeyWithNoMatchesStaysPending(controller))
        let library = await library()
        await controller.applyLibraryFolders(to: library)
        #expect(try await controller.service.library() == nil)
    }

    @Test func aServerErrorDuringThePullOnTheRealEngineIsIncomplete() async throws {
        let cloud = MockCloudFileService(includeSampleLibrary: false)
        await cloud.setFailure(.server(statusCode: 500))
        let controller = controller(cloud: cloud)
        await controller.setAccount(account, books: [])
        await controller.launchPull?.value
        #expect(await controller.service.lastLaunchPull().outcome == .incomplete)
        await cloud.setFailure(nil)
        #expect(await controller.isCacheCurrent() == false)
        #expect(await controller.remoteState(of: .library) == .unknown)
        #expect(try await newKeyWithNoMatchesStaysPending(controller))
        let library = await library()
        await controller.applyLibraryFolders(to: library)
        #expect(try await controller.service.library() == nil)
    }

    @Test func aCompletedPullOnTheRealEnginePublishes() async throws {
        let controller = controller(cloud: MockCloudFileService(includeSampleLibrary: false))
        await controller.setAccount(account, books: [])
        await controller.launchPull?.value
        #expect(await controller.service.lastLaunchPull().outcome == .completed)
        #expect(await controller.remoteState(of: .library) == .absent)
        let library = await library()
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

/// Forwards to a Core mock. Records `remoteState` requests, and can hold `library()` until opened.
private actor GatedEngine: ProgressSyncService {
    let inner: MockProgressSyncService
    private var gated: Bool
    private var held: [CheckedContinuation<Void, Never>] = []
    private var requestWaiters: [CheckedContinuation<Void, Never>] = []
    private var libraryRequested = false
    private(set) var remoteStateRequests: [SharedSyncFile] = []

    init(_ inner: MockProgressSyncService, gated: Bool) {
        self.inner = inner
        self.gated = gated
    }

    func waitUntilLibraryIsRequested() async {
        if libraryRequested { return }
        await withCheckedContinuation { requestWaiters.append($0) }
    }

    func open() {
        gated = false
        held.forEach { $0.resume() }
        held = []
    }

    func library() async throws -> SyncedLibrary? {
        libraryRequested = true
        requestWaiters.forEach { $0.resume() }
        requestWaiters = []
        if gated { await withCheckedContinuation { held.append($0) } }
        return try await inner.library()
    }

    func lastLaunchPull() async -> LaunchPullStatus { await inner.lastLaunchPull() }
    func remoteState(ofSharedFile name: SharedSyncFile) async -> RemoteFileState {
        remoteStateRequests.append(name)
        return await inner.remoteState(ofSharedFile: name)
    }

    func register(_ identities: [BookIdentity]) async throws { try await inner.register(identities) }
    func relinkCandidates(for identity: BookIdentity) async throws -> [RelinkCandidate] { try await inner.relinkCandidates(for: identity) }
    func hasSyncedData(for bookKey: BookKey) async throws -> Bool { try await inner.hasSyncedData(for: bookKey) }
    func relink(_ newKey: BookKey, continuing previousKey: BookKey) async throws { try await inner.relink(newKey, continuing: previousKey) }
    func progress(for bookKey: BookKey) async throws -> ReadingProgress? { try await inner.progress(for: bookKey) }
    func save(_ progress: ReadingProgress) async throws { try await inner.save(progress) }
    func pullOnLaunch() async throws { try await inner.pullOnLaunch() }
    func pullOnOpen(for bookKey: BookKey) async throws -> ReadingProgress? { try await inner.pullOnOpen(for: bookKey) }
    func flush() async throws { try await inner.flush() }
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
