import Core
import Foundation
import Testing
@testable import SyncEngine

struct LocalFileSafetyTests {
    private func linkFile(_ f: Fixture, key: String, previous: String = "book") throws -> URL {
        let record = QueuedValue(value: SyncEnvelope(value: BookLinks(previousKeys: [.init(rawValue: previous)])), pending: UUID())
        let url = f.directory.appendingPathComponent("a/links/\(key).json")
        try SyncJSON.encode(record).write(to: url, options: .atomic)
        return url
    }

    @Test func corruptLocalLinkFileDoesNotBlockInit() async throws {
        let f = try Fixture(); defer { f.clean() }
        try await f.engine("a").save(position())
        _ = try linkFile(f, key: "good")
        let badURL = f.directory.appendingPathComponent("a/links/bad.json")
        let garbage = Data("unreadable link".utf8)
        try garbage.write(to: badURL)
        let restarted = try f.engine("a")
        #expect(try await restarted.progress(for: .init(rawValue: "good")) != nil)
        #expect(await restarted.unreadableLocalFiles().contains("links/bad.json"))
        #expect(try await restarted.hasSyncedData(for: .init(rawValue: "bad")))
        await #expect(throws: SyncEngineError.unreadableLocalFile("links/bad.json")) {
            try await restarted.relink(.init(rawValue: "bad"), continuing: .init(rawValue: "book"))
        }
        try await restarted.save(position(key: "unrelated"))
        try await restarted.pullOnLaunch()
        try await restarted.pushPending()
        #expect(try Data(contentsOf: badURL) == garbage)
        #expect(await !f.storage.writes.contains("/.liliree/links/bad.json"))
        #expect(await f.storage.writes.contains(path("unrelated")))
    }

    @Test func invalidKeyInOneLinkSkipsOnlyThatLink() async throws {
        let f = try Fixture(); defer { f.clean() }
        try await f.engine("a").save(position())
        let badURL = try linkFile(f, key: "bad", previous: "../escape")
        let original = try Data(contentsOf: badURL)
        _ = try linkFile(f, key: "good")
        let restarted = try f.engine("a")
        #expect(try await restarted.progress(for: .init(rawValue: "good")) != nil)
        #expect(try await restarted.progress(for: .init(rawValue: "bad")) == nil)
        try await restarted.relink(.init(rawValue: "another"), continuing: .init(rawValue: "book"))
        #expect(try await restarted.progress(for: .init(rawValue: "another")) != nil)
        try await restarted.pushPending()
        #expect(try Data(contentsOf: badURL) == original)
        #expect(await restarted.unreadableLocalFiles().contains("links/bad.json"))
        #expect(await !f.storage.writes.contains("/.liliree/links/bad.json"))
    }

    @Test func failedCopyWriteSkipsLinkAndRetriesNextLaunch() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        try await a.save(position())
        let obstruction = f.directory.appendingPathComponent("a/progress/bad.json")
        try FileManager.default.createDirectory(at: obstruction, withIntermediateDirectories: true)
        try await a.relink(.init(rawValue: "bad"), continuing: .init(rawValue: "book"))
        let linkURL = f.directory.appendingPathComponent("a/links/bad.json")
        let intent = try Data(contentsOf: linkURL)
        try await a.relink(.init(rawValue: "good"), continuing: .init(rawValue: "book"))
        #expect(try await a.progress(for: .init(rawValue: "good")) != nil)
        #expect(await a.unreadableLocalFiles().contains("links/bad.json"))
        #expect(await a.unreadableLocalFiles().contains("progress/bad.json"))
        #expect(try await a.hasSyncedData(for: .init(rawValue: "bad")))
        try await a.pushPending()
        #expect(await !f.storage.writes.contains("/.liliree/links/bad.json"))
        #expect(try Data(contentsOf: linkURL) == intent)
        try FileManager.default.removeItem(at: obstruction)
        try await a.pullOnLaunch()
        #expect(try await a.progress(for: .init(rawValue: "bad")) != nil)
        #expect(await !a.unreadableLocalFiles().contains("links/bad.json"))
        try await a.pushPending()
        #expect(await f.storage.writes.contains("/.liliree/links/bad.json"))
    }

    @Test func unreadableMarkerFileKeepsBookUncertain() async throws {
        try await assertUnreadableCache(kind: "markers")
    }

    @Test(arguments: ["progress", "metadata", "stats", "identities"])
    func unreadablePerBookFilesDoNotBlockInit(kind: String) async throws {
        try await assertUnreadableCache(kind: kind)
    }

    private func assertUnreadableCache(kind: String) async throws {
        let f = try Fixture(); defer { f.clean() }
        _ = try f.engine("a")
        let url = f.directory.appendingPathComponent("a/\(kind)/book.json")
        let bytes = Data("corrupt cache".utf8)
        try bytes.write(to: url)
        let restarted = try f.engine("a")
        // A remote value must not overwrite the unreadable local evidence.
        if kind == "markers" {
            let marker = StopMarker(bookKey: .init(rawValue: "book"), locator: .init(totalProgression: 0.3), createdAt: .now)
            await f.mock.addFile("/.liliree/markers/book.json", data: try SyncJSON.encode(SyncEnvelope(value: MarkerState(marker: marker))))
        }
        try await restarted.pullOnLaunch()
        #expect(try await restarted.hasSyncedData(for: .init(rawValue: "book")))
        #expect(await restarted.unreadableLocalFiles().contains("\(kind)/book.json"))
        try await restarted.save(position(key: "another"))
        try await restarted.pushPending()
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test func invalidRemoteLinkFileIsSkippedAndRereadNextLaunch() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        try await f.put(position())
        let badPath = "/.liliree/links/bad.json"
        await f.mock.addFile(badPath, data: try SyncJSON.encode(SyncEnvelope(value: BookLinks(previousKeys: [.init(rawValue: "../escape")]))))
        await f.mock.addFile("/.liliree/links/good.json", data: try SyncJSON.encode(SyncEnvelope(value: BookLinks(previousKeys: [.init(rawValue: "book")]))))
        try await a.pullOnLaunch()
        #expect(try await a.progress(for: .init(rawValue: "good")) != nil)
        #expect(await a.shared.fingerprints[badPath] == nil)
        #expect(try await a.hasSyncedData(for: .init(rawValue: "bad")))
        await f.storage.resetCounts()
        try await a.pullOnLaunch()
        #expect(await f.storage.reads.contains(badPath))
        #expect(await a.shared.fingerprints[badPath] == nil)
        // A repaired server file recovers without restarting or registering another link.
        await f.mock.addFile(badPath, data: try SyncJSON.encode(SyncEnvelope(value: BookLinks(previousKeys: [.init(rawValue: "book")]))))
        try await a.pullOnLaunch()
        #expect(try await a.progress(for: .init(rawValue: "bad")) != nil)
        #expect(await a.shared.fingerprints[badPath] != nil)
    }

    @Test func relinkStillThrowsWhenItsOwnLinkCannotBeSaved() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        try await a.save(position())
        let obstruction = f.directory.appendingPathComponent("a/links/new.json")
        try FileManager.default.createDirectory(at: obstruction, withIntermediateDirectories: true)
        await #expect(throws: (any Error).self) { try await a.relink(.init(rawValue: "new"), continuing: .init(rawValue: "book")) }
        #expect(try await a.progress(for: .init(rawValue: "new")) == nil)
        #expect(await a.shared.links?["new"] == nil)
    }

    @Test func repairedLocalLinkIsReloadedOnLaunch() async throws {
        let f = try Fixture(); defer { f.clean() }
        try await f.engine("a").save(position())
        let url = f.directory.appendingPathComponent("a/links/new.json")
        try Data("bad link".utf8).write(to: url)
        let a = try f.engine("a")
        #expect(await a.unreadableLocalFiles().contains("links/new.json"))
        _ = try linkFile(f, key: "new")
        try await a.pullOnLaunch()
        #expect(await !a.unreadableLocalFiles().contains("links/new.json"))
        #expect(try await a.progress(for: .init(rawValue: "new")) != nil)
    }
}
