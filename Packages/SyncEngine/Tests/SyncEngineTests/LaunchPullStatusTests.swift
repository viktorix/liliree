import Core
import Foundation
import Testing
@testable import SyncEngine

struct LaunchPullStatusTests {
    struct Step: Sendable {
        let operation: RecordingStorage.Operation
        let suffix: String
    }

    static let steps: [Step] = [
        .init(operation: .list, suffix: "progress"),
        .init(operation: .read, suffix: "progress/book.json"),
        .init(operation: .list, suffix: ""),
        .init(operation: .read, suffix: "library.json"),
        .init(operation: .read, suffix: "settings.json"),
        .init(operation: .read, suffix: "collections.json"),
        .init(operation: .read, suffix: "devices/a.json"),
        .init(operation: .write, suffix: "devices/a.json"),
        .init(operation: .list, suffix: "devices"),
        .init(operation: .read, suffix: "devices/b.json"),
        .init(operation: .list, suffix: "markers"),
        .init(operation: .read, suffix: "markers/book.json"),
        .init(operation: .list, suffix: "metadata"),
        .init(operation: .read, suffix: "metadata/book.json"),
        .init(operation: .list, suffix: "links"),
        .init(operation: .read, suffix: "links/book.json")
    ]

    @Test(arguments: steps)
    func offlineInAnyLaunchStepIsRecordedEvenAfterRecovery(_ step: Step) async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        try await seed(fixture)
        let engine = try fixture.engine("a")
        let path = step.suffix.isEmpty ? "/.liliree" : "/.liliree/" + step.suffix
        await fixture.storage.failNext(step.operation, at: path, with: .offline)
        let startedAt = Date.now
        try await engine.pullOnLaunch()
        let status = await engine.lastLaunchPull()
        #expect(status.outcome == .offline)
        #expect(try #require(status.finishedAt) >= startedAt)
        #expect(try #require(status.finishedAt) <= Date.now)
        for file in [SharedSyncFile.library, .settings, .collections] {
            #expect(await engine.remoteState(ofSharedFile: file) == .unknown)
        }
        // The one-shot failure has gone away; this pull alone establishes current state.
        let service: any ProgressSyncService = engine
        try await service.retryLaunchPull()
        #expect(await service.lastLaunchPull().outcome == .completed)
        #expect(await service.remoteState(ofSharedFile: .library) == .present)
    }

    @Test(arguments: steps)
    func serverErrorInAnyLaunchStepIsIncomplete(_ step: Step) async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        try await seed(fixture)
        let engine = try fixture.engine("a")
        let path = step.suffix.isEmpty ? "/.liliree" : "/.liliree/" + step.suffix
        await fixture.storage.failNext(step.operation, at: path, with: .server(statusCode: 500))
        // Link failures remain isolated, as before. Status must still record them.
        do { try await engine.pullOnLaunch() } catch {
            #expect(error as? CloudError == .server(statusCode: 500))
        }
        #expect(await engine.lastLaunchPull().outcome == .incomplete)
        #expect(await engine.lastLaunchPull().finishedAt != nil)
        #expect(await engine.remoteState(ofSharedFile: .library) == .unknown)
    }

    @Test func laterOfflineTakesPrecedenceOverEarlierError() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        try await seed(fixture)
        let engine = try fixture.engine("a")
        await fixture.storage.failNext(.read, at: "/.liliree/library.json", with: .server(statusCode: 500))
        await fixture.storage.failNext(.list, at: "/.liliree/links", with: .offline)
        await #expect(throws: CloudError.server(statusCode: 500)) { try await engine.pullOnLaunch() }
        #expect(await engine.lastLaunchPull().outcome == .offline)
        #expect(await fixture.storage.lists.last == "/.liliree/links")
    }

    @Test func unreadableLinkIsIncompleteAndRetried() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        await fixture.mock.addFile("/.liliree/links/book.json", data: Data("unreadable".utf8))
        let engine = try fixture.engine("a")
        try await engine.pullOnLaunch()
        #expect(await engine.lastLaunchPull().outcome == .incomplete)
        try await engine.pullOnLaunch()
        #expect(await engine.lastLaunchPull().outcome == .incomplete)
        #expect(await fixture.storage.reads.filter { $0 == "/.liliree/links/book.json" }.count == 2)
    }

    @Test func completedPullPublishesListingAndThrottleAlsoCompletes() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        // Cached/local data does not prove server presence.
        try await engine.save(SyncedLibrary(folders: ["/Local"]))
        await fixture.mock.addFile("/.liliree/settings.json", data: try SyncJSON.encode(SyncedReaderSettings()))
        #expect(await engine.lastLaunchPull() == LaunchPullStatus(outcome: .notRun))
        #expect(await engine.remoteState(ofSharedFile: .library) == .unknown)
        try await engine.pullOnLaunch()
        #expect(await engine.lastLaunchPull().outcome == .completed)
        #expect(await engine.remoteState(ofSharedFile: .library) == .absent)
        #expect(await engine.remoteState(ofSharedFile: .settings) == .present)
        #expect(await engine.remoteState(ofSharedFile: .collections) == .absent)
        let service: any ProgressSyncService = engine
        #expect(await service.lastLaunchPull().outcome == .completed)
        #expect(await service.remoteState(ofSharedFile: .settings) == .present)
        await fixture.storage.resetCounts()
        try await engine.pullOnLaunch()
        #expect(await engine.lastLaunchPull().outcome == .completed)
        #expect(await fixture.storage.writes.isEmpty)
        #expect(await fixture.storage.reads.isEmpty)
        let restarted = try fixture.engine("a")
        #expect(await restarted.lastLaunchPull() == LaunchPullStatus(outcome: .notRun))
        for file in [SharedSyncFile.library, .settings, .collections] {
            #expect(await restarted.remoteState(ofSharedFile: file) == .unknown)
        }
    }

    @Test func failedPullDoesNotPublishItsPartialRootListing() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        try await engine.pullOnLaunch()
        #expect(await engine.remoteState(ofSharedFile: .library) == .absent)
        await fixture.mock.addFile("/.liliree/library.json", data: try SyncJSON.encode(SyncedLibrary()))
        await fixture.storage.failNext(.list, at: "/.liliree/links", with: .offline)
        try await engine.pullOnLaunch()
        #expect(await engine.lastLaunchPull().outcome == .offline)
        // State remains explicitly dated by the last completed pull; callers must check the outcome.
        #expect(await engine.remoteState(ofSharedFile: .library) == .absent)
        try await engine.pullOnLaunch()
        #expect(await engine.remoteState(ofSharedFile: .library) == .present)
    }

    @Test(arguments: [SharedSyncFile.library, .settings, .collections])
    func ownSuccessfulAndFailedWritesUpdateOnlyTheirFile(_ file: SharedSyncFile) async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        try await engine.pullOnLaunch()
        try await save(file, on: engine)
        await fixture.storage.setWriteFailure(.offline)
        try await engine.flush()
        #expect(await engine.remoteState(ofSharedFile: file) == .unknown)
        for other in [SharedSyncFile.library, .settings, .collections] where other != file {
            #expect(await engine.remoteState(ofSharedFile: other) == .absent)
        }
        await fixture.storage.setWriteFailure(nil)
        try await engine.flush()
        #expect(await engine.remoteState(ofSharedFile: file) == .present)
        // A failure before the PUT also invalidates previous presence.
        try await save(file, on: engine)
        await fixture.storage.failNext(.read, at: "/.liliree/" + SyncEngine.sharedFileNames[file]!, with: .offline)
        try await engine.flush()
        #expect(await engine.remoteState(ofSharedFile: file) == .unknown)
        try await engine.pullOnLaunch()
        #expect(await engine.remoteState(ofSharedFile: file) == .present)
    }

    @Test func writeBeforeAnyPullDoesNotInventCompletedStatus() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        try await save(.library, on: engine)
        try await engine.flush()
        #expect(await engine.remoteState(ofSharedFile: .library) == .present)
        #expect(await engine.lastLaunchPull() == LaunchPullStatus(outcome: .notRun))
    }

    @Test(arguments: [false, true])
    func writeDuringPullCannotBeReplacedByEarlierAbsentListing(writeFinishesFirst: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        try await seed(fixture)
        try await fixture.mock.deleteItem(at: "/.liliree/library.json")
        let engine = try fixture.engine("a")
        await fixture.storage.pauseNextRead(at: "/.liliree/links/book.json")
        let launch = Task { try await engine.retryLaunchPull() }
        await fixture.storage.waitForPausedRead()
        try await save(.library, on: engine)
        await fixture.storage.pauseNextWrite()
        let flush = Task { try await engine.flush() }
        await fixture.storage.waitForPausedWrite()
        #expect(await engine.remoteState(ofSharedFile: .library) == .unknown)
        if writeFinishesFirst {
            await fixture.storage.resumeWrite()
            try await flush.value
        }
        await fixture.storage.resumeRead()
        try await launch.value
        #expect(await engine.lastLaunchPull().outcome == .completed)
        #expect(await engine.remoteState(ofSharedFile: .library) == (writeFinishesFirst ? .present : .unknown))
        if !writeFinishesFirst {
            await fixture.storage.resumeWrite()
            try await flush.value
        }
        #expect(await engine.remoteState(ofSharedFile: .library) == .present)
    }

    @Test(arguments: [RecordingStorage.Operation.list, .read])
    func offlineDuringQuarantineRefillIsRecorded(_ operation: RecordingStorage.Operation) async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let original = try fixture.engine("a")
        try await original.append(session("a"))
        try await original.pushPending()
        try Data("unreadable".utf8).write(to: fixture.directory.appendingPathComponent("a/stats/book.json"))
        let engine = try fixture.engine("a")
        let path = operation == .list ? "/.liliree/stats/book" : "/.liliree/stats/book/a.json"
        await fixture.storage.failNext(operation, at: path, with: .offline)
        try await engine.pullOnLaunch()
        #expect(await engine.lastLaunchPull().outcome == .offline)
        #expect(await engine.remoteState(ofSharedFile: .library) == .unknown)
        try await engine.pullOnLaunch()
        #expect(await engine.lastLaunchPull().outcome == .completed)
    }

    @Test func repeatingBlockedLocalFileDoesNotBlockServerCompletion() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        _ = try fixture.engine("a")
        let localPath = "progress/book.json"
        let bytes = Data("unreadable".utf8)
        let directory = fixture.directory.appendingPathComponent("a")
        try bytes.write(to: directory.appendingPathComponent(localPath))
        await fixture.mock.addFile("/.liliree/settings.json", data: try SyncJSON.encode(SyncedReaderSettings()))
        let engine = try SyncEngine(storage: fixture.storage, configuration: .init(), device: .init(id: "a", name: "a"),
            localDirectory: directory, quarantineMoveFailures: [localPath])

        for _ in 0..<2 {
            try await engine.retryLaunchPull()
            let status = await engine.lastLaunchPull()
            #expect(status.outcome == .completed)
            #expect(status.localIssuePaths == [localPath])
            #expect(await engine.remoteState(ofSharedFile: .library) == .absent)
            #expect(await engine.remoteState(ofSharedFile: .settings) == .present)
            #expect(try await engine.hasSyncedData(for: .init(rawValue: "book")))
            #expect(try Data(contentsOf: directory.appendingPathComponent(localPath)) == bytes)
        }

        await fixture.storage.failNext(.list, at: "/.liliree/links", with: .offline)
        try await engine.retryLaunchPull()
        #expect(await engine.lastLaunchPull().outcome == .offline)
        #expect(await engine.lastLaunchPull().localIssuePaths == [localPath])
        await engine.setQuarantineMoveFailures([])
        try await engine.retryLaunchPull()
        #expect(await engine.lastLaunchPull().outcome == .completed)
        #expect(await engine.lastLaunchPull().localIssuePaths.isEmpty)
        #expect(await engine.unreadableLocalFiles().contains { $0.hasPrefix("quarantine/progress/book.") })
        #expect(try await engine.relinkCandidates(for: .init(key: .init(rawValue: "new"), fileName: "New.epub")).isEmpty)
    }

    @Test func failedCandidateCacheWriteRefusesLookupUntilRetry() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        let blockedPath = "progress/earlier.json"
        let obstruction = fixture.directory.appendingPathComponent("a/" + blockedPath)
        try FileManager.default.createDirectory(at: obstruction, withIntermediateDirectories: false)
        let earlier = position(key: "earlier", percent: 0.6, device: "other-device")
        var envelope = SyncEnvelope(value: earlier)
        envelope.identity = BookIdentity(key: earlier.bookKey, nextcloudFileID: "sample-id", fileName: "Earlier.epub")
        await fixture.mock.addFile(path("earlier"), data: try SyncJSON.encode(envelope))
        let updated = BookIdentity(key: .init(rawValue: "updated"), nextcloudFileID: "sample-id", fileName: "Updated.epub")

        try await engine.pullOnLaunch()

        #expect(await engine.lastLaunchPull().outcome == .completed)
        #expect(await engine.lastLaunchPull().localIssuePaths == [blockedPath])
        #expect(try await engine.progress(for: earlier.bookKey) == nil)
        await #expect(throws: SyncEngineError.unreadableLocalFile(blockedPath)) {
            try await engine.relinkCandidates(for: updated)
        }

        try FileManager.default.removeItem(at: obstruction)
        try await engine.retryLaunchPull()

        #expect(await engine.lastLaunchPull().outcome == .completed)
        #expect(await engine.lastLaunchPull().localIssuePaths.isEmpty)
        #expect(try await engine.relinkCandidates(for: updated) == [
            .init(previousKey: earlier.bookKey, fileName: "Earlier.epub", match: .nextcloudFileID, progress: earlier)
        ])
    }

    @Test func blockedCopyAndCacheWriteReportRelativePaths() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        let directory = fixture.directory.appendingPathComponent("a")
        for name in ["incoming", "destination"] {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("progress/\(name).json"),
                                                    withIntermediateDirectories: true)
        }
        try await engine.save(position())
        try await engine.relink(.init(rawValue: "destination"), continuing: .init(rawValue: "book"))
        try await fixture.put(position(key: "incoming"))

        try await engine.retryLaunchPull()

        #expect(await engine.lastLaunchPull().outcome == .completed)
        #expect(await engine.lastLaunchPull().localIssuePaths == ["links/destination.json", "progress/destination.json", "progress/incoming.json"])
        #expect(try await engine.hasSyncedData(for: .init(rawValue: "incoming")))
        #expect(try await engine.hasSyncedData(for: .init(rawValue: "destination")))
        #expect(await engine.remoteState(ofSharedFile: .library) == .absent)
    }

    @Test func rootCacheWriteFailureLeavesItsStateUnknown() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        let shared = fixture.directory.appendingPathComponent("a/shared.json")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        await fixture.mock.addFile("/.liliree/settings.json", data: try SyncJSON.encode(SyncedReaderSettings(theme: .dark)))
        try await fixture.put(position())

        try await engine.retryLaunchPull()
        #expect(await engine.lastLaunchPull().outcome == .completed)
        #expect(await engine.lastLaunchPull().localIssuePaths == ["shared.json"])
        #expect(await engine.remoteState(ofSharedFile: .settings) == .unknown)
        #expect(try await engine.progress(for: .init(rawValue: "book")) != nil)
        #expect(await fixture.storage.writes.isEmpty)
        await #expect(throws: SyncEngineError.unreadableLocalFile("shared.json")) {
            try await engine.relinkCandidates(for: .init(key: .init(rawValue: "new"), fileName: "New.epub"))
        }

        try FileManager.default.removeItem(at: shared)
        try await engine.retryLaunchPull()
        #expect(await engine.lastLaunchPull().localIssuePaths.isEmpty)
        #expect(await engine.remoteState(ofSharedFile: .settings) == .present)
        #expect(await engine.settings()?.theme == .dark)
    }

    @Test func retryJoinsAnInFlightLaunch() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        try await fixture.put(position())
        await fixture.storage.pauseNextRead(at: path("book"))
        let launch = Task { try await engine.pullOnLaunch() }
        await fixture.storage.waitForPausedRead()
        let retry = Task { try await engine.retryLaunchPull() }
        // Let the second caller reach the engine while the first read is suspended.
        try await Task.sleep(for: .milliseconds(50))
        #expect(await fixture.storage.progressLists == ["/.liliree/progress"])
        #expect(await engine.lastLaunchPull().outcome == .notRun)
        await fixture.storage.resumeRead()
        try await launch.value
        try await retry.value
        #expect(await fixture.storage.progressLists == ["/.liliree/progress"])
        #expect(await engine.lastLaunchPull().outcome == .completed)
    }

    @Test func retryWaitsForAnInFlightBookPull() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        try await fixture.put(position())
        await fixture.storage.pauseNextRead(at: path("book"))
        let open = Task { try await engine.pullOnOpen(for: .init(rawValue: "book")) }
        await fixture.storage.waitForPausedRead()
        let retry = Task { try await engine.retryLaunchPull() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await fixture.storage.progressLists.isEmpty)
        await fixture.storage.resumeRead()
        #expect(try await open.value == nil)
        try await retry.value
        #expect(await fixture.storage.progressLists == ["/.liliree/progress"])
        #expect(await engine.lastLaunchPull().outcome == .completed)
    }

    @Test func retryDuringWritePreflightKeepsRootUnknownUntilWriteFinishes() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        try await engine.pullOnLaunch()
        try await save(.library, on: engine)
        let libraryPath = "/.liliree/library.json"
        await fixture.mock.addFile(libraryPath,
                                   data: try SyncJSON.encode(SyncedLibrary(folders: ["/Earlier"])))
        await fixture.storage.pauseNextRead(at: libraryPath)
        let push = Task { try await engine.flush() }
        await fixture.storage.waitForPausedRead()
        try await fixture.mock.deleteItem(at: libraryPath)

        try await engine.retryLaunchPull()
        #expect(await engine.lastLaunchPull().outcome == .completed)
        #expect(await engine.remoteState(ofSharedFile: .library) == .unknown)
        await fixture.storage.resumeRead()
        try await push.value
        #expect(await engine.remoteState(ofSharedFile: .library) == .present)
    }

    private func save(_ file: SharedSyncFile, on engine: SyncEngine) async throws {
        switch file {
        case .library: try await engine.save(SyncedLibrary(folders: ["/Books"]))
        case .settings: try await engine.save(SyncedReaderSettings(theme: .dark))
        case .collections: try await engine.save([BookCollection]())
        }
    }

    private func seed(_ fixture: Fixture) async throws {
        try await fixture.put(position())
        let files: [String: Data] = [
            "library.json": try SyncJSON.encode(SyncedLibrary(folders: ["/Books"])),
            "settings.json": try SyncJSON.encode(SyncedReaderSettings()),
            "collections.json": try SyncJSON.encode(SyncEnvelope(value: CollectionList(collections: [], updatedAt: .distantPast))),
            "devices/b.json": try SyncJSON.encode(SyncedDevice(identity: .init(id: "b", name: "b"), lastSeen: .now)),
            "markers/book.json": try SyncJSON.encode(SyncEnvelope(value: MarkerState(removedAt: .now))),
            "metadata/book.json": try SyncJSON.encode(SyncEnvelope(value: MetadataOverride(bookKey: .init(rawValue: "book"), updatedAt: .now))),
            "links/book.json": try SyncJSON.encode(SyncEnvelope(value: BookLinks(previousKeys: [])))
        ]
        for (name, data) in files { await fixture.mock.addFile("/.liliree/" + name, data: data) }
    }
}
