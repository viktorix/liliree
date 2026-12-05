import Core
import Foundation
import Testing
@testable import SyncEngine

struct MissingFilesTests {
    @Test func missingLibraryFileKeepsLocalFoldersAndRestoresRemote() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        try await a.save(SyncedLibrary(folders: ["/Books"]))
        try await a.flush()
        try await a.pullOnLaunch()
        try await fixture.mock.deleteItem(at: "/.liliree/library.json")
        try await a.pullOnLaunch()
        #expect(await a.library()?.folders == ["/Books"])
        #expect(await a.shared.library.pending != nil)
        #expect(await a.shared.fingerprints["/.liliree/library.json"] == nil)
        let restarted = try fixture.engine("a")
        try await restarted.flush()
        let restored = try SyncJSON.decode(SyncedLibrary.self,
            from: await fixture.mock.readFile(at: "/.liliree/library.json"))
        #expect(restored.folders == ["/Books"])
    }

    @Test func missingCollectionsFileKeepsLocalListAndRestoresRemote() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a"), b = try fixture.engine("b")
        let list = [BookCollection(name: "Original", updatedAt: .distantPast)]
        try await a.save(list)
        try await a.flush()
        try await b.pullOnLaunch()
        let localTimestamp = try #require(await a.shared.collections.value?.value.updatedAt)
        let timestamp = try SyncJSON.decode(SyncEnvelope<CollectionList>.self,
            from: await fixture.mock.readFile(at: "/.liliree/collections.json")).value.updatedAt
        try await fixture.mock.deleteItem(at: "/.liliree/collections.json")
        try await a.pullOnLaunch()
        #expect(await a.collections() == list)
        #expect(await a.shared.collections.value?.value.updatedAt == localTimestamp)
        try await a.flush()
        var restored = try SyncJSON.decode(SyncEnvelope<CollectionList>.self,
            from: await fixture.mock.readFile(at: "/.liliree/collections.json"))
        #expect(restored.value.collections == list)
        #expect(restored.value.updatedAt == timestamp)
        // A restoration must still lose to a newer list published by B.
        try await fixture.mock.deleteItem(at: "/.liliree/collections.json")
        try await a.pullOnLaunch()
        let newer = [BookCollection(name: "Newer", updatedAt: .distantPast)]
        try await b.save(newer)
        try await b.flush()
        try await a.flush()
        restored = try SyncJSON.decode(SyncEnvelope<CollectionList>.self,
            from: await fixture.mock.readFile(at: "/.liliree/collections.json"))
        #expect(restored.value.collections == newer)
        #expect(restored.value.updatedAt > timestamp)
    }

    @Test func missingSettingsFileKeepsLocalSettingsWithoutUpload() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        let settings = SyncedReaderSettings(theme: .dark)
        try await a.save(settings)
        try await a.flush()
        try await a.pullOnLaunch()
        try await fixture.mock.deleteItem(at: "/.liliree/settings.json")
        await fixture.storage.resetCounts()
        try await a.pullOnLaunch()
        #expect(await a.settings()?.theme == settings.theme)
        #expect(await a.shared.settings.pending == nil)
        #expect(await a.shared.fingerprints["/.liliree/settings.json"] == nil)
        try await fixture.engine("a").flush()
        #expect(await fixture.storage.writes.isEmpty)
    }

    @Test func missingPerBookFilesKeepLocalMarkersMetadataAndProgress() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        let key = BookKey(rawValue: "book"), removedKey = BookKey(rawValue: "removed")
        let marker = StopMarker(bookKey: key, locator: .init(totalProgression: 0.4),
            createdAt: Date(timeIntervalSince1970: 20))
        let metadata = MetadataOverride(bookKey: key, title: "Local",
            updatedAt: Date(timeIntervalSince1970: 20))
        try await a.save(marker)
        try await a.removeMarker(for: removedKey)
        try await a.save(metadata)
        try await a.save(position())
        try await a.flush()
        let tombstone = try SyncJSON.encode(await a.shared.markers["removed"])
        try await fixture.mock.deleteItem(at: "/.liliree/markers/book.json")
        try await fixture.mock.deleteItem(at: "/.liliree/markers/removed.json")
        try await fixture.mock.deleteItem(at: "/.liliree/metadata/book.json")
        try await fixture.mock.deleteItem(at: "/.liliree/progress/book.json")
        try await a.pullOnLaunch()
        let restarted = try fixture.engine("a")
        #expect(try await restarted.marker(for: key) == marker)
        #expect(try SyncJSON.encode(await restarted.shared.markers["removed"]) == tombstone)
        #expect(try await restarted.metadataOverride(for: key) == metadata)
        #expect(try await restarted.progress(for: key)?.percent == position().percent)
        #expect(await restarted.records["book"]?.remote == nil)
        #expect(await restarted.records["book"]?.fingerprint == nil)
        // Entire directories missing must preserve the same local records too.
        try await fixture.mock.deleteItem(at: "/.liliree/markers")
        try await fixture.mock.deleteItem(at: "/.liliree/metadata")
        try await fixture.mock.deleteItem(at: "/.liliree/progress")
        try await restarted.pullOnLaunch()
        #expect(try await restarted.marker(for: key) == marker)
        #expect(try SyncJSON.encode(await restarted.shared.markers["removed"]) == tombstone)
        #expect(try await restarted.metadataOverride(for: key) == metadata)
        #expect(try await restarted.progress(for: key)?.percent == position().percent)
    }

    @Test func missingOwnDeviceFileIsRestoredOnNextLaunch() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        try await a.pullOnLaunch()
        try await fixture.mock.deleteItem(at: "/.liliree/devices/a.json")
        try await a.pullOnLaunch() // Listing notices the missing entry after heartbeat.
        #expect(await a.shared.deviceFiles?["a"] == nil)
        await fixture.storage.resetCounts()
        try await fixture.engine("a").pullOnLaunch()
        #expect(await fixture.storage.writes == ["/.liliree/devices/a.json"])
    }

    @Test func unreadableRootFilesPreserveLocalData() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        let list = [BookCollection(name: "Original", updatedAt: .distantPast)]
        let settings = SyncedReaderSettings(theme: .dark)
        try await a.save(SyncedLibrary(folders: ["/Books"]))
        try await a.save(settings)
        try await a.save(list)
        try await a.flush()
        for name in ["library", "settings", "collections"] {
            await fixture.mock.addFile("/.liliree/" + name + ".json", data: Data("invalid JSON".utf8))
        }
        await #expect(throws: (any Error).self) { try await a.pullOnLaunch() }
        #expect(await a.library()?.folders == ["/Books"])
        #expect(await a.settings()?.theme == settings.theme)
        #expect(await a.collections() == list)
    }

    @Test func missingOrUnreadableStatsKeepCachedSessions() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a"), b = try fixture.engine("b")
        try await a.append(session("a"))
        try await a.flush()
        #expect(try await b.sessions(for: .init(rawValue: "book")).count == 1)
        try await fixture.mock.deleteItem(at: "/.liliree/stats/book/a.json")
        #expect(try await b.sessions(for: .init(rawValue: "book")).count == 1)
        await fixture.mock.addFile("/.liliree/stats/book/a.json", data: Data("invalid JSON".utf8))
        await #expect(throws: (any Error).self) { _ = try await b.sessions(for: .init(rawValue: "book")) }
        await fixture.mock.setFailure(.offline)
        #expect(try await fixture.engine("b").sessions(for: .init(rawValue: "book")).count == 1)
    }
}
