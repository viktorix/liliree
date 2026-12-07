import Core
import CoreMocks
import Foundation
import Testing
@testable import SyncEngine

struct EngineTests {
    @Test func saveFlushRestoresOnAnotherDevice() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        let b = try fixture.engine("b")
        let progress = position()
        try await a.save(progress)
        #expect(await fixture.storage.reads.isEmpty)
        #expect(try await a.progress(for: progress.bookKey)?.deviceID == "a")
        try await a.flush()
        try await b.pullOnLaunch()
        #expect(try await b.progress(for: progress.bookKey)?.percent == progress.percent)
        let bytes = try await fixture.mock.readFile(at: path("book"))
        let json = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(json["identity"] is NSNull)
        #expect(json["schemaVersion"] as? Int == 1)
        #expect(String(decoding: bytes, as: UTF8.self).contains(".125Z"))
    }

    @Test func lastWriteWinsBothDirectionsAndPreservesLocalForPrompt() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        let b = try fixture.engine("b")
        try await a.save(position(percent: 0.7, time: 30))
        try await a.flush()
        try await b.save(position(percent: 0.3, time: 20))
        try await b.flush()
        #expect(try await remote(fixture).percent == 0.7)
        #expect(try await b.progress(for: BookKey(rawValue: "book"))?.percent == 0.3)
        #expect(try await b.pullOnOpen(for: BookKey(rawValue: "book"))?.percent == 0.7)
        try await b.save(position(percent: 0.4, time: 40)) // Newer wins even when behind.
        try await b.flush()
        #expect(try await remote(fixture).percent == 0.4)
        try await a.save(position(percent: 0.8, time: 50))
        try await a.flush()
        #expect(try await remote(fixture).percent == 0.8)
    }

    @Test(arguments: [
        OpenCase(id: "other", time: 30, percent: 0.8, prompt: true),
        OpenCase(id: nil, time: 30, percent: 0.8, prompt: true),
        OpenCase(id: "a", time: 30, percent: 0.8, prompt: false),
        OpenCase(id: "other", time: 10, percent: 0.8, prompt: false),
        OpenCase(id: "other", time: 20, percent: 0.8, prompt: false),
        OpenCase(id: "other", time: 30, percent: 0.4, prompt: false),
        OpenCase(id: "other", time: 30, percent: 0.5, prompt: false),
    ])
    func openRules(_ test: OpenCase) async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        try await engine.save(position(percent: 0.5, time: 20))
        try await fixture.put(position(percent: test.percent, time: test.time, device: test.id))
        let prompt = try await engine.pullOnOpen(for: BookKey(rawValue: "book"))
        #expect((prompt != nil) == test.prompt)
        #expect(try await engine.progress(for: BookKey(rawValue: "book"))?.percent == 0.5)
        #expect(await fixture.storage.reads.count == 1)
        if test.prompt {
            #expect(try await engine.pullOnOpen(for: BookKey(rawValue: "book")) != nil)
        }
    }

    @Test func openRestoresOrHandlesMissingFile() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let engine = try fixture.engine("a")
        #expect(try await engine.pullOnOpen(for: BookKey(rawValue: "book")) == nil)
        try await fixture.put(position())
        #expect(try await engine.pullOnOpen(for: BookKey(rawValue: "book")) == nil)
        #expect(try await engine.progress(for: BookKey(rawValue: "book")) == position())
        try await fixture.mock.deleteItem(at: path("book"))
        #expect(try await engine.pullOnOpen(for: BookKey(rawValue: "book")) == nil)
        #expect(try await engine.progress(for: BookKey(rawValue: "book")) == position())
    }

    @Test func durableQueueAndOfflineRetry() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        await fixture.mock.setFailure(.offline)
        do {
            let engine = try fixture.engine("a")
            try await engine.save(position())
            try await engine.flush()
        }
        let restarted = try fixture.engine("a")
        #expect(try await restarted.progress(for: BookKey(rawValue: "book")) != nil)
        await fixture.mock.setFailure(nil)
        try await restarted.flush()
        #expect(try await remote(fixture).deviceID == "a")
        await fixture.storage.resetCounts()
        try await restarted.flush()
        #expect(await fixture.storage.reads.isEmpty)
    }

    @Test func launchFingerprintsSurviveRestartAndReadOnlyChanges() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        for key in ["one", "two", "three"] { try await fixture.put(position(key: key)) }
        do { try await fixture.engine("a").pullOnLaunch() }
        #expect(await fixture.storage.progressLists.count == 1)
        #expect(await fixture.storage.progressReads.count == 3)
        await fixture.storage.resetCounts()
        let restarted = try fixture.engine("a")
        try await restarted.pullOnLaunch()
        #expect(await fixture.storage.progressLists.count == 1)
        #expect(await fixture.storage.progressReads.isEmpty)
        try await fixture.put(position(key: "two", time: 40))
        await fixture.storage.resetCounts()
        try await restarted.pullOnLaunch()
        #expect(await fixture.storage.progressReads == [path("two")])
    }

    @Test func missingProgressFolderIsEmpty() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        try await fixture.engine("a").pullOnLaunch()
        #expect(await fixture.storage.progressReads.isEmpty)
    }

    @Test func modifiedDateFallbackAndMissingValidators() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        await fixture.storage.setListingMode(.modifiedDateOnly)
        try await fixture.put(position())
        let a = try fixture.engine("a")
        try await a.pullOnLaunch()
        await fixture.storage.resetCounts()
        try await fixture.engine("a").pullOnLaunch()
        #expect(await fixture.storage.progressReads.isEmpty)
        await fixture.storage.setListingMode(.noValidators)
        try await a.pullOnLaunch()
        #expect(await fixture.storage.progressReads.count == 1)
        try await a.pullOnLaunch()
        #expect(await fixture.storage.progressReads.count == 2)
    }

    @Test func futureSchemaGuardWorksEvenWithUnreadablePayload() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        try await a.save(position())
        await fixture.mock.addFile(path("book"), data: Data(#"{"schemaVersion":2,"value":{"newFormat":true}}"#.utf8))
        await #expect(throws: SyncSchemaError.newerSchema(found: 2, supported: 1)) { try await a.flush() }
        #expect(await fixture.storage.writes.isEmpty)
    }

    @Test func equalTimestampDoesNotOverwrite() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        try await fixture.put(position(percent: 0.8, time: 20))
        let a = try fixture.engine("a")
        try await a.save(position(percent: 0.4, time: 20))
        try await a.flush()
        #expect(await fixture.storage.writes.isEmpty)
    }

    @Test(arguments: [1, 2]) func approvedImportUsesCachedRemoteTimestampAndWins(schema: Int) async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        let b = try fixture.engine("b")
        let future = position(percent: 0.9, time: 9_000_000_000, device: "b")
        var envelope = SyncEnvelope(value: future)
        envelope.schemaVersion = schema
        await fixture.mock.addFile(path("book"), data: try SyncJSON.encode(envelope))
        try await a.pullOnLaunch()
        let book = Book(key: future.bookKey, source: .init(provider: .local, path: "book.epub"), format: .epub, title: "Book")
        let match = ImportPreview.Match(book: book, imported: .init(fileName: "book.epub", percent: 0.2, updatedAt: Date(timeIntervalSince1970: 1)), localIsNewer: false)
        #expect(try await !a.applyImport(.init(match: match, sourceName: "Moon+")))
        #expect(try await a.applyImport(.init(match: match, sourceName: "Moon+", overwriteNewerLocal: true)))
        #expect(try await a.progress(for: future.bookKey)?.percent == 0.2)
        if schema == 2 {
            await #expect(throws: SyncSchemaError.newerSchema(found: 2, supported: 1)) { try await a.flush() }
            #expect(await a.records["book"]?.pending != nil)
            try await fixture.put(future)
        }
        try await a.flush()
        try await b.pullOnLaunch()
        let result = try #require(await b.progress(for: future.bookKey))
        #expect(result.percent == 0.2)
        #expect(result.updatedAt > future.updatedAt)
        #expect(result.deviceID == "a")
        #expect(result.deviceName == "Moon+")
    }

    @Test func futureSchemaReadsAllowsLocalAndRefusesQueuedWrites() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        try await a.save(position(time: 40))
        var envelope = SyncEnvelope(value: position(time: 30))
        envelope.schemaVersion = 2
        let bytes = try SyncJSON.encode(envelope)
        await fixture.mock.addFile(path("book"), data: bytes)
        await #expect(throws: SyncSchemaError.newerSchema(found: 2, supported: 1)) { try await a.flush() }
        #expect(await fixture.storage.writes.isEmpty)
        try await a.pullOnLaunch()
        try await a.save(position(percent: 0.8, time: 50))
        #expect(try await a.progress(for: BookKey(rawValue: "book"))?.percent == 0.8)
        await #expect(throws: SyncSchemaError.newerSchema(found: 2, supported: 1)) { try await a.flush() }
        #expect(await a.records["book"]?.pending != nil)
        let b = try fixture.engine("b")
        try await b.pullOnLaunch()
        #expect(try await b.progress(for: BookKey(rawValue: "book"))?.percent == 0.5)
        #expect(try await fixture.mock.readFile(at: path("book")) == bytes)
    }

    @Test func queuedProgressUploadsAfterRemoteSchemaBecomesSupported() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        var envelope = SyncEnvelope(value: position(time: 30))
        envelope.schemaVersion = 2
        await fixture.mock.addFile(path("book"), data: try SyncJSON.encode(envelope))
        try await a.pullOnLaunch()
        try await a.save(position(percent: 0.8, time: 50))
        await #expect(throws: SyncSchemaError.newerSchema(found: 2, supported: 1)) { try await a.flush() }
        #expect(await a.records["book"]?.pending != nil)
        try await fixture.put(position(time: 30))
        let restarted = try fixture.engine("a")
        try await restarted.flush()
        #expect(try await remote(fixture).percent == 0.8)
        #expect(await restarted.records["book"]?.pending == nil)
    }

    @Test func offlinePullsPreserveLocalAndCachedRemote() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        try await fixture.put(position(time: 30, device: "b"))
        try await a.pullOnLaunch()
        try await a.save(position(percent: 0.2, time: 20))
        let sharedBefore = try SyncJSON.encode(await a.shared)
        let before = try SyncJSON.encode(await a.records["book"])
        await fixture.mock.setFailure(.offline)
        #expect(try await a.pullOnOpen(for: BookKey(rawValue: "book")) == nil)
        #expect(try await a.progress(for: BookKey(rawValue: "book"))?.percent == 0.2)
        #expect(try SyncJSON.encode(await a.records["book"]) == before)
        try await a.pullOnLaunch()
        #expect(try SyncJSON.encode(await a.shared) == sharedBefore)
        #expect(try SyncJSON.encode(await a.records["book"]) == before)
    }

    @Test func serverFailureRetainsQueueAndConcurrentFlushesCoalesce() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        try await a.save(position())
        await fixture.mock.setFailure(.server(statusCode: 500))
        await #expect(throws: CloudError.server(statusCode: 500)) { try await a.flush() }
        await fixture.mock.setFailure(nil)
        await fixture.storage.resetCounts()
        async let first: Void = a.flush()
        async let second: Void = a.flush()
        try await first
        try await second
        #expect(await fixture.storage.writes.count == 1)
        #expect(await fixture.storage.reads.count == 1)
    }

    @Test func saveDuringUploadStaysQueued() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        try await a.save(position(time: 20))
        await fixture.storage.pauseNextWrite()
        let flush = Task { try await a.flush() }
        await fixture.storage.waitForPausedWrite()
        try await a.save(position(percent: 0.8, time: 30))
        await fixture.storage.resumeWrite()
        try await flush.value
        #expect(try await remote(fixture).percent == 0.8)
        #expect(await fixture.storage.writes.count == 2)
    }

    @Test func customScopeAndUnsafeKeys() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let directory = fixture.directory.appendingPathComponent("custom")
        let configuration = try SyncConfiguration(folderPath: "/Apps/Reader")
        let engine = try SyncEngine(storage: fixture.storage, configuration: configuration, device: .init(id: "a", name: "Phone"), localDirectory: directory)
        try await engine.save(position())
        try await engine.flush()
        #expect(await fixture.storage.writes == ["/Apps/Reader/progress/book.json"])
        #expect(throws: SyncEngineError.localDirectoryScopeMismatch) {
            try SyncEngine(storage: fixture.storage, configuration: .init(), device: .init(id: "a", name: "Phone"), localDirectory: directory)
        }
        await #expect(throws: SyncEngineError.invalidFileComponent("../book")) { try await engine.save(position(key: "../book")) }
    }
}

struct OpenCase: Sendable {
    let id: String?
    let time: TimeInterval
    let percent: Double
    let prompt: Bool
}

func position(key: String = "book", percent: Double = 0.5, time: TimeInterval = 1_700_000_000.125, device: String? = nil) -> ReadingProgress {
    .init(bookKey: BookKey(rawValue: key), locator: .init(totalProgression: percent), percent: percent,
          updatedAt: Date(timeIntervalSince1970: time), deviceName: "Test device", deviceID: device)
}

func path(_ key: String) -> String { "/.liliree/progress/\(key).json" }

func remote(_ fixture: Fixture) async throws -> ReadingProgress {
    try SyncJSON.decode(SyncEnvelope<ReadingProgress>.self, from: await fixture.mock.readFile(at: path("book"))).value
}

struct Fixture: Sendable {
    let directory: URL
    let mock: MockCloudFileService
    let storage: RecordingStorage

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        mock = MockCloudFileService(includeSampleLibrary: false)
        storage = RecordingStorage(mock)
    }
    func engine(_ id: String) throws -> SyncEngine {
        try SyncEngine(storage: storage, configuration: .init(), device: .init(id: id, name: id), localDirectory: directory.appendingPathComponent(id))
    }
    func put(_ progress: ReadingProgress) async throws {
        await mock.addFile(path(progress.bookKey.rawValue), data: try SyncJSON.encode(SyncEnvelope(value: progress)))
    }
    func clean() { try? FileManager.default.removeItem(at: directory) }
}

/// Instrument Core's real mock without changing Core or reimplementing its storage.
actor RecordingStorage: CloudFileService {
    enum ListingMode { case normal, modifiedDateOnly, noValidators, emptyETag }
    let mock: MockCloudFileService
    var reads: [String] = []
    var lists: [String] = []
    var writes: [String] = []
    var progressReads: [String] { reads.filter { $0.contains("/progress/") } }
    var progressLists: [String] { lists.filter { $0.hasSuffix("/progress") } }
    // One-shot failures let a connection drop and recover inside a single launch.
    enum Operation: Hashable, Sendable { case list, read, write }
    private var failures: [Operation: [String: CloudError]] = [:]
    func failNext(_ operation: Operation, at path: String, with error: CloudError) {
        failures[operation, default: [:]][path] = error
    }
    private func checkFailure(_ operation: Operation, at path: String) throws {
        if let error = failures[operation]?.removeValue(forKey: path) { throw error }
    }
    private var shouldPause = false
    private var paused: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?
    private var pauseReadPath: String?
    private var pausedRead: CheckedContinuation<Void, Never>?
    private var readObserver: CheckedContinuation<Void, Never>?
    func pauseNextRead(at path: String) { pauseReadPath = path }
    func waitForPausedRead() async {
        if pausedRead != nil { return }
        await withCheckedContinuation { readObserver = $0 }
    }
    func resumeRead() { pausedRead?.resume(); pausedRead = nil }
    private var listingDateOffset: TimeInterval = 0
    func advanceListingDates() { listingDateOffset += 60 }
    private var listingMode = ListingMode.normal
    init(_ mock: MockCloudFileService) { self.mock = mock }
    func resetCounts() { reads = []; lists = []; writes = [] }
    func setListingMode(_ mode: ListingMode) { listingMode = mode }
    func pauseNextWrite() { shouldPause = true }
    func waitForPausedWrite() async {
        if paused != nil { return }
        await withCheckedContinuation { observer = $0 }
    }
    func resumeWrite() { paused?.resume(); paused = nil }
    func listFolder(at path: String) async throws -> [CloudItem] {
        lists.append(path)
        try checkFailure(.list, at: path)
        return try await mock.listFolder(at: path).map { item in
            var item = item
            item.modifiedAt = item.modifiedAt?.addingTimeInterval(listingDateOffset)
            if listingMode != .normal { item.etag = nil }
            if listingMode == .noValidators || listingMode == .emptyETag { item.modifiedAt = nil }
            if listingMode == .emptyETag { item.etag = "" }
            return item
        }
    }
    func readFile(at path: String) async throws -> Data {
        reads.append(path)
        try checkFailure(.read, at: path)
        let bytes = try await mock.readFile(at: path)
        if pauseReadPath == path {
            pauseReadPath = nil
            await withCheckedContinuation { continuation in
                pausedRead = continuation
                readObserver?.resume()
                readObserver = nil
            }
        }
        return bytes
    }
    var conditions: [WriteCondition] = []
    var writeFailure: CloudError?
    var omitEtags = false
    func setWriteFailure(_ error: CloudError?) { writeFailure = error }
    func setOmitEtags() { omitEtags = true }
    func readVersionedFile(at path: String) async throws -> VersionedData {
        reads.append(path)
        try checkFailure(.read, at: path)
        var value = try await mock.readVersionedFile(at: path)
        if omitEtags { value.etag = nil }
        if pauseReadPath == path {
            pauseReadPath = nil
            await withCheckedContinuation { continuation in
                pausedRead = continuation
                readObserver?.resume()
                readObserver = nil
            }
        }
        return value
    }
    func writeFile(_ data: Data, to path: String, condition: WriteCondition) async throws -> String? {
        conditions.append(condition)
        try checkFailure(.write, at: path)
        if let writeFailure { throw writeFailure }
        writes.append(path)
        if shouldPause {
            shouldPause = false
            await withCheckedContinuation { continuation in
                paused = continuation
                observer?.resume()
                observer = nil
            }
        }
        let etag = try await mock.writeFile(data, to: path, condition: condition)
        return omitEtags ? nil : etag
    }
    func writeFile(_ data: Data, to path: String) async throws {
        writes.append(path)
        if shouldPause {
            shouldPause = false
            await withCheckedContinuation { continuation in
                paused = continuation
                observer?.resume()
                observer = nil
            }
        }
        try await mock.writeFile(data, to: path)
    }
    func download(_ path: String, to destination: URL, progress: (@Sendable (Double) -> Void)?) async throws {
        try await mock.download(path, to: destination, progress: progress)
    }
    func deleteItem(at path: String) async throws { try await mock.deleteItem(at: path) }
}
