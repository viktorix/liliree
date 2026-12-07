import Core
import Foundation
import Testing
@testable import SyncEngine

struct AppendixTests {
    private let book = BookKey(rawValue: "book")
    private let revised = BookKey(rawValue: "revised")

    @Test func partialLaunchKeepsSuccessfulReadsAcrossRestart() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        try await fixture.put(position(device: "b"))
        let localPosition = position(key: "offline-book", percent: 0.7)
        try await engine.save(localPosition)
        let library = SyncedLibrary(folders: ["/Books"])
        await fixture.mock.addFile("/.liliree/library.json", data: try SyncJSON.encode(library))
        await fixture.storage.failNext(.list, at: "/.liliree/metadata", with: .offline)

        try await engine.pullOnLaunch()

        #expect(await engine.lastLaunchPull().outcome == .offline)
        #expect(await engine.remoteState(ofSharedFile: .library) == .unknown)
        let restarted = try fixture.engine("a")
        #expect(try await restarted.progress(for: book) == position(device: "b"))
        #expect(try await restarted.progress(for: localPosition.bookKey)?.percent == localPosition.percent)
        #expect(await restarted.records["offline-book"]?.pending != nil)
        #expect(await restarted.library()?.folders == library.folders)
    }

    @Test(.timeLimit(.minutes(1))) func firstFlushStartsTheCoalescingWindow() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let debounce = ControlledDebounce()
        let engine = try SyncEngine(storage: fixture.storage, configuration: .init(), device: .init(id: "a", name: "a"),
                                    localDirectory: fixture.directory.appendingPathComponent("a"),
                                    quarantineMoveFailures: [], waitForFlushDebounce: { await debounce.wait(for: $0) })
        try await engine.save(position())

        let first = Task { try await engine.flush() }
        await debounce.waitUntilStarted()
        #expect(await debounce.durations == [.seconds(2)])
        #expect(await fixture.storage.writes.isEmpty)

        let (joining, signal) = AsyncStream<Void>.makeStream()
        let second = Task { try await joinFlush(on: engine, signal: signal) }
        for await _ in joining { break }
        await debounce.release()
        try await first.value
        try await second.value

        #expect(await debounce.durations == [SyncEngine.flushDebounce])
        #expect(await fixture.storage.reads == [path("book")])
        #expect(await fixture.storage.writes == [path("book")])
    }

    private func joinFlush(on engine: isolated SyncEngine, signal: AsyncStream<Void>.Continuation) async throws {
        // Signal from the engine's actor so it enters flush before any released push can run.
        signal.yield(())
        signal.finish()
        try await engine.flush()
    }

    @Test func flushWritesEachKindInOrder() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        await fixture.storage.failNext(.write, at: "/.liliree/devices/a.json", with: .offline)
        await #expect(throws: CloudError.offline) { try await engine.heartbeat() }
        try await engine.save(position())
        try await engine.save(SyncedLibrary(folders: ["/Books"]))
        try await engine.save(SyncedReaderSettings(theme: .dark))
        try await engine.save([BookCollection(name: "Shelf", updatedAt: .now)])
        try await engine.save(StopMarker(bookKey: book, locator: .init(totalProgression: 0.5), createdAt: .now))
        try await engine.save(MetadataOverride(bookKey: book, title: "Sample", updatedAt: .now))
        try await engine.append(session("a"))
        let previous = BookKey(rawValue: "previous")
        try await engine.relink(revised, continuing: previous)

        try await engine.flush()

        let order = ["progress/book.json", "devices/a.json", "library.json", "settings.json",
                     "collections.json", "markers/book.json", "metadata/book.json", "stats/book/a.json",
                     "links/revised.json"]
        #expect(await fixture.storage.writes == order.map { "/.liliree/" + $0 })
    }

    @Test func failedUploadLeavesOnlyFailedItemQueued() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        try await engine.save(position(key: "a-fails"))
        try await engine.save(position(key: "b-succeeds"))
        try await engine.save(SyncedReaderSettings(theme: .dark))
        await fixture.storage.failNext(.write, at: path("a-fails"), with: .server(statusCode: 500))

        await #expect(throws: CloudError.server(statusCode: 500)) { try await engine.flush() }

        #expect(await fixture.storage.writes == [path("b-succeeds"), "/.liliree/settings.json"])
        let restarted = try fixture.engine("a")
        #expect(await restarted.records["a-fails"]?.pending != nil)
        #expect(await restarted.records["b-succeeds"]?.pending == nil)
        #expect(await restarted.shared.settings.pending == nil)
    }

    @Test func equalMarkerAndMetadataTimestampsKeepServer() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        let time = Date(timeIntervalSince1970: 500)
        let marker = StopMarker(bookKey: book, locator: .init(totalProgression: 0.7), createdAt: time)
        let metadata = MetadataOverride(bookKey: book, title: "Server title", updatedAt: time)
        let markerPath = "/.liliree/markers/book.json"
        let metadataPath = "/.liliree/metadata/book.json"
        await fixture.mock.addFile(markerPath, data: try SyncJSON.encode(SyncEnvelope(value: MarkerState(marker: marker))))
        await fixture.mock.addFile(metadataPath, data: try SyncJSON.encode(SyncEnvelope(value: metadata)))
        try await engine.save(StopMarker(bookKey: book, locator: .init(totalProgression: 0.2), createdAt: time))
        try await engine.save(MetadataOverride(bookKey: book, title: "Local title", updatedAt: time))

        try await engine.pushPending()

        #expect(await fixture.storage.writes.isEmpty)
        #expect(try await engine.marker(for: book) == marker)
        #expect(try await engine.metadataOverride(for: book) == metadata)
    }

    @Test func removalAdvancesMarkerByOnePersistedMillisecond() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        let future = Date(timeIntervalSince1970: 4_000_000_000)
        try await engine.save(StopMarker(bookKey: book, locator: .init(totalProgression: 0.5), createdAt: future))
        try await engine.removeMarker(for: book)

        let restarted = try fixture.engine("a")
        let removal = await restarted.shared.markers["book"]?.value?.value
        #expect(removal?.marker == nil)
        #expect(removal?.removedAt == future.addingTimeInterval(0.001))
        try await restarted.pushPending()
        let data = try await fixture.mock.readFile(at: "/.liliree/markers/book.json")
        #expect(try SyncJSON.decode(SyncEnvelope<MarkerState>.self, from: data).value.removedAt == removal?.removedAt)
    }

    @Test func equalHeartbeatTimestampUsesLocalDeviceName() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        let time = Date(timeIntervalSince1970: 500)
        let path = "/.liliree/devices/a.json"
        await fixture.mock.addFile(path, data: try SyncJSON.encode(SyncedDevice(identity: .init(id: "a", name: "Old name"), lastSeen: time)))

        try await engine.heartbeat(at: time)

        let bytes = try await fixture.mock.readFile(at: path)
        #expect(try SyncJSON.decode(SyncedDevice.self, from: bytes) == SyncedDevice(identity: .init(id: "a", name: "a"), lastSeen: time))
        #expect(await fixture.storage.writes == [path])
    }

    @Test func equalRelinkTimestampsKeepDestinationValues() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        let time = Date(timeIntervalSince1970: 500)
        for (key, percent, title) in [(book, 0.8, "Source"), (revised, 0.2, "Destination")] {
            try await engine.save(position(key: key.rawValue, percent: percent, time: time.timeIntervalSince1970))
            try await engine.save(StopMarker(bookKey: key, locator: .init(totalProgression: percent), createdAt: time))
            try await engine.save(MetadataOverride(bookKey: key, title: title, updatedAt: time))
        }

        try await engine.relink(revised, continuing: book)

        #expect(try await engine.progress(for: revised)?.percent == 0.2)
        #expect(try await engine.marker(for: revised)?.locator.locations.totalProgression == 0.2)
        #expect(try await engine.metadataOverride(for: revised)?.title == "Destination")
    }

    @Test func queuedLinkCannotOverwriteFutureSchema() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        let linkPath = "/.liliree/links/revised.json"
        let bytes = Data(#"{"schemaVersion":2,"value":{"unrecognized":true}}"#.utf8)
        await fixture.mock.addFile(linkPath, data: bytes)
        try await engine.relink(revised, continuing: book)

        await #expect(throws: SyncSchemaError.newerSchema(found: 2, supported: 1)) { try await engine.pushPending() }

        #expect(try await fixture.mock.readFile(at: linkPath) == bytes)
        #expect(await !fixture.storage.writes.contains(linkPath))
        let restarted = try fixture.engine("a")
        #expect(await restarted.shared.links?["revised"]?.pending != nil)
    }

    @Test func offlineLaunchStillReconcilesCachedLink() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        try await engine.relink(revised, continuing: book)
        try await engine.save(position())
        #expect(try await engine.progress(for: revised) == nil)
        await fixture.mock.setFailure(.offline)

        try await engine.pullOnLaunch()

        #expect(await engine.lastLaunchPull().outcome == .offline)
        #expect(try await engine.progress(for: revised)?.percent == position().percent)
        #expect(try await engine.progress(for: book)?.percent == position().percent)
    }

    @Test func corruptScopeRefusesReuseWithoutChangingBytes() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        _ = try fixture.engine("a")
        let scope = fixture.directory.appendingPathComponent("a/scope.json")
        let bytes = Data("damaged scope".utf8)
        try bytes.write(to: scope)
        #expect(throws: (any Error).self) { try fixture.engine("a") }
        #expect(try Data(contentsOf: scope) == bytes)
    }

    @Test func restartRebuildsQuarantineRefillRequests() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let original = try fixture.engine("a")
        try await original.append(session("a"))
        try await original.pushPending()
        try Data("damaged stats".utf8).write(to: fixture.directory.appendingPathComponent("a/stats/book.json"))

        let recovered = try fixture.engine("a")
        try await recovered.pullOnLaunch()
        let archives = await recovered.unreadableLocalFiles()
        #expect(archives.count == 1)
        #expect(await recovered.cachedSessions("book").count == 1)
        let statsFolder = "/.liliree/stats/book"
        let statsFile = statsFolder + "/a.json"
        await fixture.storage.resetCounts()
        try await recovered.pullOnLaunch()
        #expect(await fixture.storage.lists.filter { $0 == statsFolder }.isEmpty)
        #expect(await fixture.storage.reads.filter { $0 == statsFile }.isEmpty)

        let restarted = try fixture.engine("a")
        await fixture.storage.resetCounts()
        try await restarted.pullOnLaunch()
        #expect(await fixture.storage.lists.filter { $0 == statsFolder }.count == 1)
        #expect(await fixture.storage.reads.filter { $0 == statsFile }.count == 1)
        #expect(await restarted.unreadableLocalFiles() == archives)
        #expect(await restarted.cachedSessions("book").count == 1)
    }

    @Test func quarantineCollisionPreservesAllArchiveBytes() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let directory = fixture.directory.appendingPathComponent("a")
        let original = directory.appendingPathComponent("progress/book.json")
        let archives = directory.appendingPathComponent("quarantine/progress")
        try FileManager.default.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archives, withIntermediateDirectories: true)
        let oldBytes = Data("earlier unreadable bytes".utf8)
        let newBytes = Data("later unreadable bytes".utf8)
        try newBytes.write(to: original)
        let start = Date(timeIntervalSince1970: 2_000)
        let collision = start.addingTimeInterval(0.5)
        let end = start.addingTimeInterval(1)
        for offset in 0..<1_000 {
            let timestamp = SyncJSON.dateString(start.addingTimeInterval(Double(offset) / 1_000))
            try oldBytes.write(to: archives.appendingPathComponent("book." + timestamp + ".json"))
        }
        let moved = try LocalQuarantine.move("progress/book.json", directory: directory, failMoves: [], now: collision)
        #expect(moved == "quarantine/progress/book." + SyncJSON.dateString(end) + ".json")
        #expect(try Data(contentsOf: directory.appendingPathComponent(moved)) == newBytes)
        let earlier = try FileManager.default.contentsOfDirectory(at: archives, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent != URL(fileURLWithPath: moved).lastPathComponent }
        #expect(earlier.count == 1_000)
        for archive in earlier {
            try #require(Data(contentsOf: archive) == oldBytes)
        }
    }

    @Test func stableETagWinsOverChangedModifiedDate() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        try await fixture.put(position())
        try await engine.pullOnLaunch()
        await fixture.storage.advanceListingDates()
        await fixture.storage.resetCounts()

        try await engine.pullOnLaunch()

        #expect(await fixture.storage.progressLists == ["/.liliree/progress"])
        #expect(await fixture.storage.progressReads.isEmpty)
    }

    @Test func progressAndRelinkLeaveBookBytesIntact() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let bookPath = "/Books/Sample.epub"
        let originalBytes = Data("sample book bytes".utf8)
        await fixture.mock.addFile(bookPath, data: originalBytes)
        let engine = try fixture.engine("a")
        try await engine.save(position())
        try await engine.relink(revised, continuing: book)

        try await engine.flush()
        try await engine.pullOnLaunch()

        #expect(try await fixture.mock.readFile(at: bookPath) == originalBytes)
        #expect(await fixture.storage.writes.allSatisfy { $0.hasPrefix("/.liliree/") && $0.hasSuffix(".json") })
    }

    @Test func importedProgressCanPromptOnAnotherEngine() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let importer = try fixture.engine("a")
        let reader = try fixture.engine("b")
        try await reader.save(position(percent: 0.2, time: 9))
        let libraryBook = Book(key: book, source: .init(provider: .local, path: "book.epub"), format: .epub, title: "Book")
        let match = ImportPreview.Match(book: libraryBook, imported: .init(fileName: "book.epub", percent: 0.8,
            updatedAt: Date(timeIntervalSince1970: 10)), localIsNewer: false)
        #expect(try await importer.applyImport(.init(match: match, sourceName: "Moon+")))
        try await importer.pushPending()

        let prompt = try await reader.pullOnOpen(for: book)

        #expect(prompt?.percent == 0.8)
        #expect(prompt?.deviceID == "a")
        #expect(try await reader.progress(for: book)?.percent == 0.2)
    }
}

private actor ControlledDebounce {
    private(set) var durations: [Duration] = []
    private var started: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var released = false

    func wait(for duration: Duration) async {
        durations.append(duration)
        started?.resume()
        started = nil
        if !released { await withCheckedContinuation { waiters.append($0) } }
    }

    func waitUntilStarted() async {
        if durations.isEmpty { await withCheckedContinuation { started = $0 } }
    }

    func release() {
        released = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}
