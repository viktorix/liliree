import Core
import CoreMocks
import Foundation
import Testing

@Suite struct LaunchPullStatusTests {
    @Test func legacyConformerDefaultsToNotRunAndUnknown() async throws {
        let sync: any ProgressSyncService = LegacyProgressSyncService()
        try await sync.retryLaunchPull()
        #expect(await sync.lastLaunchPull() == LaunchPullStatus(outcome: .notRun))
        for file in [SharedSyncFile.library, .settings, .collections] {
            #expect(await sync.remoteState(ofSharedFile: file) == .unknown)
        }
    }

    @Test func mockDefaultsToNotRunAndUnknown() async {
        let sync: any ProgressSyncService = MockProgressSyncService()
        #expect(await sync.lastLaunchPull() == LaunchPullStatus(outcome: .notRun))
        for file in [SharedSyncFile.library, .settings, .collections] {
            #expect(await sync.remoteState(ofSharedFile: file) == .unknown)
        }
    }

    @Test func mockRetryAndLocalIssuesAreIndependentlySettable() async throws {
        let original = LaunchPullStatus(outcome: .offline, finishedAt: .distantPast)
        let mock = MockProgressSyncService(launchPullStatus: original, remoteFileStates: [.settings: .present])
        let sync: any ProgressSyncService = mock
        let paths = ["links/book.json"]
        await mock.setLaunchPullLocalIssuePaths(paths)
        #expect(await sync.lastLaunchPull().outcome == .offline)
        #expect(await sync.lastLaunchPull().localIssuePaths == paths)
        #expect(await sync.remoteState(ofSharedFile: .settings) == .present)

        let completed = LaunchPullStatus(outcome: .completed, finishedAt: .now, localIssuePaths: paths)
        await mock.setRetryLaunchPullStatus(completed)
        #expect(await sync.lastLaunchPull().outcome == .offline)
        try await sync.retryLaunchPull()
        #expect(await sync.lastLaunchPull() == completed)
        #expect(await sync.remoteState(ofSharedFile: .settings) == .present)

        await mock.setLaunchPullLocalIssuePaths([])
        #expect(await sync.lastLaunchPull() == LaunchPullStatus(outcome: .completed, finishedAt: completed.finishedAt))
    }

    @Test func mockStatusAndEachFileAreIndependentlySettable() async throws {
        let finishedAt = Date(timeIntervalSinceReferenceDate: 123)
        let completed = LaunchPullStatus(outcome: .completed, finishedAt: finishedAt)
        let mock = MockProgressSyncService(
            launchPullStatus: completed,
            remoteFileStates: [.library: .absent, .settings: .present]
        )
        let sync: any ProgressSyncService = mock
        #expect(await sync.lastLaunchPull() == completed)
        #expect(await sync.remoteState(ofSharedFile: .library) == .absent)
        #expect(await sync.remoteState(ofSharedFile: .settings) == .present)
        #expect(await sync.remoteState(ofSharedFile: .collections) == .unknown)

        let incomplete = LaunchPullStatus(outcome: .incomplete, finishedAt: finishedAt.addingTimeInterval(1))
        await mock.setLastLaunchPull(incomplete)
        #expect(await sync.remoteState(ofSharedFile: .library) == .absent)
        await mock.setRemoteState(.present, ofSharedFile: .library)
        await mock.setRemoteState(.absent, ofSharedFile: .collections)
        await mock.setRemoteState(.unknown, ofSharedFile: .settings)
        #expect(await sync.lastLaunchPull() == incomplete)
        #expect(await sync.remoteState(ofSharedFile: .library) == .present)
        #expect(await sync.remoteState(ofSharedFile: .settings) == .unknown)
        #expect(await sync.remoteState(ofSharedFile: .collections) == .absent)

        // Cached values, pulls and saves must not override the configured answers.
        try await mock.pullOnLaunch()
        try await mock.save(SyncedLibrary(folders: ["/Books"]))
        try await mock.save(SyncedReaderSettings(theme: .dark))
        try await mock.save([BookCollection]())
        await mock.setFailure(.offline)
        #expect(await sync.lastLaunchPull() == incomplete)
        #expect(await sync.remoteState(ofSharedFile: .library) == .present)
        #expect(await sync.remoteState(ofSharedFile: .settings) == .unknown)
        #expect(await sync.remoteState(ofSharedFile: .collections) == .absent)

        let offline = LaunchPullStatus(outcome: .offline, finishedAt: finishedAt.addingTimeInterval(2))
        await mock.setLastLaunchPull(offline)
        #expect(await sync.lastLaunchPull() == offline)
        #expect(await sync.remoteState(ofSharedFile: .library) == .present)
    }
}

/// Deliberately omits the new requirements to exercise protocol defaults through an existential.
private struct LegacyProgressSyncService: ProgressSyncService {
    func register(_ identities: [BookIdentity]) async throws {}
    func relinkCandidates(for identity: BookIdentity) async throws -> [RelinkCandidate] { [] }
    func hasSyncedData(for bookKey: BookKey) async throws -> Bool { false }
    func relink(_ newKey: BookKey, continuing previousKey: BookKey) async throws {}
    func progress(for bookKey: BookKey) async throws -> ReadingProgress? { nil }
    func save(_ progress: ReadingProgress) async throws {}
    func pullOnLaunch() async throws {}
    func pullOnOpen(for bookKey: BookKey) async throws -> ReadingProgress? { nil }
    func flush() async throws {}
    func library() async throws -> SyncedLibrary? { nil }
    func save(_ library: SyncedLibrary) async throws {}
    func settings() async throws -> SyncedReaderSettings? { nil }
    func save(_ settings: SyncedReaderSettings) async throws {}
    func applyImport(_ selection: ImportSelection) async throws -> Bool { false }
    func marker(for bookKey: BookKey) async throws -> StopMarker? { nil }
    func save(_ marker: StopMarker) async throws {}
    func removeMarker(for bookKey: BookKey) async throws {}
    func metadataOverride(for bookKey: BookKey) async throws -> MetadataOverride? { nil }
    func save(_ override: MetadataOverride) async throws {}
    func sessions(for bookKey: BookKey) async throws -> [ReadingSession] { [] }
    func append(_ session: ReadingSession) async throws {}
    func collections() async throws -> [BookCollection] { [] }
    func save(_ collections: [BookCollection]) async throws {}
}
