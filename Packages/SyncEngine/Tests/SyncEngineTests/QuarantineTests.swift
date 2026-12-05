import Core
import Foundation
import Testing
@testable import SyncEngine

struct QuarantineTests {
    private let key = BookKey(rawValue: "book")

    private func corrupt(_ f: Fixture, path: String) throws -> Data {
        let bytes = Data("unreadable \(path) \u{0} original bytes".utf8)
        try bytes.write(to: f.directory.appendingPathComponent("a/" + path), options: .atomic)
        return bytes
    }

    private func preserved(_ f: Fixture, engine: SyncEngine, prefix: String, bytes: Data) async throws -> String {
        let path = try #require(await engine.unreadableLocalFiles().first { $0.hasPrefix("quarantine/" + prefix + ".") })
        #expect(try Data(contentsOf: f.directory.appendingPathComponent("a/" + path)) == bytes)
        #expect(path.hasSuffix("Z.json"))
        return path
    }

    @Test func corruptProgressFileIsQuarantinedAndSavesContinue() async throws {
        let f = try Fixture(); defer { f.clean() }
        let original = try f.engine("a")
        try await original.save(position(time: 20))
        try await original.pushPending()
        let bytes = try corrupt(f, path: "progress/book.json")
        let a = try f.engine("a")
        let archive = try await preserved(f, engine: a, prefix: "progress/book", bytes: bytes)
        #expect(try await a.progress(for: key) == nil)
        try await a.save(position(percent: 0.9, time: 30))
        #expect(try await a.progress(for: key)?.percent == 0.9)
        await f.storage.resetCounts()
        try await a.pullOnLaunch()
        #expect(await f.storage.progressReads == [path("book")])
        #expect(await a.records["book"]?.remote?.value.updatedAt == Date(timeIntervalSince1970: 20))
        #expect(try await a.progress(for: key)?.percent == 0.9)
        try await a.pushPending()
        #expect(try await remote(f).percent == 0.9)
        #expect(try Data(contentsOf: f.directory.appendingPathComponent("a/" + archive)) == bytes)
    }

    @Test func corruptStatsFileIsQuarantinedAndAppendContinues() async throws {
        let f = try Fixture(); defer { f.clean() }
        let original = try f.engine("a")
        try await original.append(session("a", start: 10))
        try await original.pushPending()
        let bytes = try corrupt(f, path: "stats/book.json")
        let a = try f.engine("a")
        _ = try await preserved(f, engine: a, prefix: "stats/book", bytes: bytes)
        try await a.append(session("a", start: 20))
        #expect(await a.cachedSessions("book").count == 1)
        try await a.pullOnLaunch()
        #expect(await a.cachedSessions("book").count == 2)
        try await a.pushPending()
        let data = try await f.mock.readFile(at: "/.liliree/stats/book/a.json")
        let merged = try SyncJSON.decode(SyncEnvelope<[ReadingSession]>.self, from: data)
        #expect(merged.value.count == 2)
    }

    @Test func corruptMarkerFileIsQuarantinedAndHasSyncedDataStaysTrue() async throws {
        let f = try Fixture(); defer { f.clean() }
        let original = try f.engine("a")
        let marker = StopMarker(bookKey: key, locator: .init(totalProgression: 0.5), createdAt: Date(timeIntervalSince1970: 30))
        try await original.save(marker)
        try await original.pushPending()
        let bytes = try corrupt(f, path: "markers/book.json")
        let a = try f.engine("a")
        _ = try await preserved(f, engine: a, prefix: "markers/book", bytes: bytes)
        #expect(try await a.marker(for: key) == nil)
        #expect(try await a.hasSyncedData(for: key))
        await f.mock.setFailure(.offline)
        try await a.pullOnLaunch()
        #expect(await a.localIssues.needsRefill.contains("markers/book.json"))
        #expect(try await a.hasSyncedData(for: key))
        await f.mock.setFailure(nil)
        try await a.pullOnLaunch()
        #expect(try await a.marker(for: key) == marker)
        #expect(await !a.localIssues.needsRefill.contains("markers/book.json"))
        #expect(await f.storage.reads.contains("/.liliree/markers/book.json"))
    }

    @Test func corruptSharedJSONIsQuarantinedAndRefilledOnLaunch() async throws {
        let f = try Fixture(); defer { f.clean() }
        let original = try f.engine("a")
        try await original.save(SyncedLibrary(folders: ["/Books"]))
        try await original.save(SyncedReaderSettings(theme: .dark))
        try await original.save([BookCollection(name: "Shelf", updatedAt: .now)])
        try await original.pushPending()
        try await original.heartbeat()
        let bytes = try corrupt(f, path: "shared.json")
        let a = try f.engine("a")
        _ = try await preserved(f, engine: a, prefix: "root/shared", bytes: bytes)
        #expect(await a.library() == nil)
        #expect(await a.settings() == nil)
        #expect(await a.collections().isEmpty)
        try await a.save(position())
        try await a.pullOnLaunch()
        #expect(await a.library()?.folders == ["/Books"])
        #expect(await a.library()?.devices.map(\.id) == ["a"])
        #expect(await a.settings()?.theme == .dark)
        #expect(await a.collections().first?.name == "Shelf")
        #expect(await !a.localIssues.needsRefill.contains("shared.json"))
    }

    @Test func quarantineMoveFailureFallsBackToBlockingThatFileOnly() async throws {
        let f = try Fixture(); defer { f.clean() }
        _ = try f.engine("a")
        let bytes = try corrupt(f, path: "progress/book.json")
        let a = try SyncEngine(storage: f.storage, configuration: .init(), device: .init(id: "a", name: "a"),
            localDirectory: f.directory.appendingPathComponent("a"), quarantineMoveFailures: ["progress/book.json"])
        #expect(await a.unreadableLocalFiles() == ["progress/book.json"])
        #expect(try Data(contentsOf: f.directory.appendingPathComponent("a/progress/book.json")) == bytes)
        await #expect(throws: SyncEngineError.unreadableLocalFile("progress/book.json")) { try await a.save(position()) }
        try await a.save(position(key: "another"))
        #expect(try await a.progress(for: .init(rawValue: "another")) != nil)
        #expect(try await a.hasSyncedData(for: key))
        await a.setQuarantineMoveFailures([])
        try await a.pullOnLaunch()
        _ = try await preserved(f, engine: a, prefix: "progress/book", bytes: bytes)
        try await a.save(position())
        #expect(try await a.progress(for: key) != nil)
    }

    @Test func unreadableLocalFilesSurvivesRestart() async throws {
        let f = try Fixture(); defer { f.clean() }
        _ = try f.engine("a")
        let bytes = try corrupt(f, path: "metadata/book.json")
        let a = try f.engine("a")
        let archive = try await preserved(f, engine: a, prefix: "metadata/book", bytes: bytes)
        try await a.save(MetadataOverride(bookKey: key, title: "Fresh", updatedAt: .now))
        let restarted = try f.engine("a")
        #expect(await restarted.unreadableLocalFiles().contains(archive))
        #expect(try await restarted.metadataOverride(for: key)?.title == "Fresh")
        #expect(try Data(contentsOf: f.directory.appendingPathComponent("a/" + archive)) == bytes)
    }

    @Test func quarantinedEmptyBookBecomesKnownEmptyAfterLaunch() async throws {
        let f = try Fixture(); defer { f.clean() }
        _ = try f.engine("a")
        _ = try corrupt(f, path: "markers/book.json")
        let a = try f.engine("a")
        #expect(try await a.hasSyncedData(for: key))
        try await a.pullOnLaunch()
        #expect(try await !a.hasSyncedData(for: key))
        #expect(await !a.unreadableLocalFiles().isEmpty)
    }

    @Test func quarantinedIdentityRefillsFromRemoteEnvelope() async throws {
        let f = try Fixture(); defer { f.clean() }
        let original = try f.engine("a")
        let identity = BookIdentity(key: key, nextcloudFileID: "42", fileName: "Book.epub")
        try await original.register([identity])
        try await original.save(position())
        try await original.pushPending()
        _ = try corrupt(f, path: "identities/book.json")
        let a = try f.engine("a")
        #expect(await a.shared.identities?["book"] == nil)
        try await a.pullOnLaunch()
        #expect(await a.shared.identities?["book"] == identity)
        #expect(await f.storage.progressReads.contains(path("book")))
    }
}
