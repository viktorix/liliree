import Core
import CoreMocks
import Foundation
import Testing
@testable import SyncEngine

struct SharedStateTests {
    @Test func libraryUpsertsOnlyThisDeviceAndKeepsFoldersOnLaunch() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        let b = try fixture.engine("b")
        try await a.save(SyncedLibrary(folders: ["/Books"]))
        try await a.flush()
        try await b.pullOnLaunch()
        var library = try #require(await b.library())
        #expect(Set(library.devices.map(\.id)) == ["a", "b"])
        #expect(library.folders == ["/Books"])
        #expect(library.devices.allSatisfy { $0.lastSeen.timeIntervalSinceNow > -60 })
        library.folders = ["/Fiction"]
        library.devices = [SyncedDevice(identity: .init(id: "a", name: "Impersonated"), lastSeen: .distantPast)]
        try await b.save(library)
        try await b.flush()
        try await a.pullOnLaunch()
        let result = try #require(await a.library())
        #expect(result.folders == ["/Fiction"])
        #expect(Set(result.devices.map(\.id)) == ["a", "b"])
        #expect(result.devices.first { $0.id == "a" }?.name == "a")
        #expect(result.devices.first { $0.id == "b" }?.name == "b")
    }

    @Test func markerTombstoneBeatsOfflineMarkerAndNewMarkerCanWin() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        let b = try fixture.engine("b")
        let key = BookKey(rawValue: "book")
        let marker = StopMarker(bookKey: key, locator: .init(totalProgression: 0.5), createdAt: Date(timeIntervalSince1970: 20))
        try await a.save(marker)
        try await a.flush()
        try await b.pullOnLaunch()
        await fixture.mock.setFailure(.offline)
        try await b.save(marker)
        try await b.flush()
        await fixture.mock.setFailure(nil)
        try await a.removeMarker(for: key)
        try await a.flush()
        let path = "/.liliree/markers/book.json"
        let tombstone = try await fixture.mock.readFile(at: path)
        try await b.flush()
        #expect(try await b.marker(for: key) == nil)
        #expect(try await fixture.mock.readFile(at: path) == tombstone)
        let decoded = try SyncJSON.decode(SyncEnvelope<MarkerState>.self, from: tombstone)
        #expect(decoded.value.marker == nil)
        #expect(decoded.value.removedAt != nil)
        let fresh = StopMarker(bookKey: key, locator: marker.locator, createdAt: decoded.value.updatedAt.addingTimeInterval(2))
        try await b.save(fresh)
        try await b.flush()
        try await a.pullOnLaunch()
        #expect(try await a.marker(for: key) == fresh)
    }

    @Test func collectionsReplaceWholeListWithNewestTimestampAndSyncDeletion() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        let b = try fixture.engine("b")
        let older = BookCollection(name: "Old", updatedAt: Date(timeIntervalSince1970: 20))
        let newest = BookCollection(name: "New", updatedAt: Date(timeIntervalSince1970: 40))
        try await a.save([older])
        try await b.save([newest])
        try await b.flush()
        try await a.flush()
        #expect(await a.collections() == [newest])
        let replacement = BookCollection(name: "Replacement", updatedAt: Date(timeIntervalSince1970: 50))
        try await a.save([replacement])
        try await a.flush()
        try await b.pullOnLaunch()
        #expect(await b.collections() == [replacement])
        try await a.save([BookCollection]())
        try await a.flush()
        try await b.pullOnLaunch()
        #expect(await b.collections().isEmpty)
    }

    @Test func statsSumDevicesAndAppendOnlyOwnFileAcrossRestart() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        let b = try fixture.engine("b")
        let first = session("a", start: 20, pages: 5)
        let second = session("b", start: 30, pages: 7)
        try await a.append(first)
        try await b.append(second)
        try await a.flush()
        let aPath = "/.liliree/stats/book/a.json"
        let bPath = "/.liliree/stats/book/b.json"
        let originalA = try await fixture.mock.readFile(at: aPath)
        await fixture.storage.resetCounts()
        try await b.flush()
        #expect(await fixture.storage.writes == [bPath])
        #expect(try await fixture.mock.readFile(at: aPath) == originalA)
        let sessions = try await a.sessions(for: first.bookKey)
        #expect(sessions.count == 2)
        #expect(BookStats(sessions: sessions).pagesRead == 12)
        #expect(BookStats(sessions: sessions).totalReadingTime == 120)
        await #expect(throws: SyncEngineError.foreignDeviceSession) { try await a.append(second) }
        do {
            let restarted = try fixture.engine("a")
            try await restarted.append(session("a", start: 40, pages: 3))
        }
        let restarted = try fixture.engine("a")
        await fixture.storage.resetCounts()
        try await restarted.flush()
        #expect(await fixture.storage.writes == [aPath])
        let result = try await b.sessions(for: first.bookKey)
        #expect(BookStats(sessions: result).pagesRead == 15)
        // Retrying an identical append must not double-count.
        try await restarted.append(first)
        try await restarted.flush()
        #expect(try await restarted.sessions(for: first.bookKey).count == 3)
    }

    @Test func missingStatsAndOfflineCache() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        let key = BookKey(rawValue: "book")
        #expect(try await a.sessions(for: key).isEmpty)
        try await a.append(session("a"))
        #expect(try await a.sessions(for: key).count == 1) // Includes a local pending session.
        try await a.flush()
        await fixture.mock.setFailure(.offline)
        #expect(try await a.sessions(for: key).count == 1)
        await fixture.mock.setFailure(nil)
        try await fixture.mock.deleteItem(at: "/.liliree/stats")
        #expect(try await a.sessions(for: key).isEmpty)
    }

    @Test func fractionalSessionDatesRemainIdempotent() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        let first = session("a", start: 1_700_000_000.123456, pages: 5)
        try await a.append(first)
        try await a.flush()
        try await a.append(first)
        try await a.append(session("a", start: 1_700_000_010.654321, pages: 7))
        try await a.flush()
        #expect(try await a.sessions(for: first.bookKey).count == 2)
        let restarted = try fixture.engine("a")
        try await restarted.append(first)
        try await restarted.flush()
        #expect(try await restarted.sessions(for: first.bookKey).count == 2)
    }

    @Test func sessionAppendedDuringUploadIsNotLost() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        try await a.append(session("a", start: 20))
        await fixture.storage.pauseNextWrite()
        let flush = Task { try await a.flush() }
        await fixture.storage.waitForPausedWrite()
        try await a.append(session("a", start: 30))
        await fixture.storage.resumeWrite()
        try await flush.value
        #expect(try await a.sessions(for: BookKey(rawValue: "book")).count == 2)
        #expect(await fixture.storage.writes.count == 2)
    }

    @Test func newerLibraryAndSettingsReadCompatibleFieldsAndRefuseSaves() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        await fixture.mock.addFile("/.liliree/library.json", data: Data(#"{"schemaVersion":2,"folders":["/Future"],"devices":[],"newField":true}"#.utf8))
        await fixture.mock.addFile("/.liliree/settings.json", data: Data(#"{"schemaVersion":2,"font":"future-font","theme":"dark"}"#.utf8))
        await #expect(throws: SyncSchemaError.newerSchema(found: 2, supported: 1)) { try await a.pullOnLaunch() }
        #expect(await a.library()?.folders == ["/Future"])
        #expect(await a.settings()?.theme == .dark)
        #expect(await a.settings()?.font == .system)
        await #expect(throws: SyncSchemaError.newerSchema(found: 2, supported: 1)) { try await a.save(SyncedLibrary()) }
        await #expect(throws: SyncSchemaError.newerSchema(found: 2, supported: 1)) { try await a.save(SyncedReaderSettings()) }
        #expect(await fixture.storage.writes.isEmpty)
    }

    @Test func settingsWriteOnlyOnSaveRegardlessOfTypographyToggle() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a") // syncTypography defaults false.
        try await a.pullOnLaunch()
        #expect(await fixture.storage.writes.allSatisfy { $0.hasSuffix("library.json") })
        let settings = SyncedReaderSettings(font: .georgia, fontSize: 1.2, theme: .dark)
        try await a.save(settings)
        try await a.flush()
        let bytes = try await fixture.mock.readFile(at: "/.liliree/settings.json")
        #expect(try SyncJSON.decode(SyncedReaderSettings.self, from: bytes) == settings)
        await fixture.storage.resetCounts()
        let b = try fixture.engine("b")
        try await b.pullOnLaunch()
        #expect(await b.settings() == settings)
        #expect(await fixture.storage.writes == ["/.liliree/library.json"])
    }

    @Test func metadataLastWriteWinsAndSharedQueueSurvivesOfflineRestart() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        let key = BookKey(rawValue: "book")
        let newer = MetadataOverride(bookKey: key, title: "New", updatedAt: Date(timeIntervalSince1970: 30))
        let older = MetadataOverride(bookKey: key, title: "Old", updatedAt: Date(timeIntervalSince1970: 20))
        try await a.save(newer)
        try await a.flush()
        await fixture.mock.setFailure(.offline)
        do {
            let b = try fixture.engine("b")
            try await b.save(older)
            try await b.save(SyncedLibrary(folders: ["/Offline"]))
            try await b.save(SyncedReaderSettings(theme: .dark))
            try await b.save([BookCollection(name: "Offline", updatedAt: .now)])
            try await b.save(StopMarker(bookKey: key, locator: .init(totalProgression: 0.2), createdAt: .now))
            try await b.flush()
        }
        await fixture.mock.setFailure(nil)
        let restarted = try fixture.engine("b")
        try await restarted.flush()
        #expect(try await restarted.metadataOverride(for: key) == newer)
        try await a.pullOnLaunch()
        #expect(await a.library()?.folders == ["/Offline"])
        #expect(await a.settings()?.theme == .dark)
        #expect(await a.collections().count == 1)
        #expect(try await a.marker(for: key) != nil)
    }

    @Test(arguments: ["library", "settings", "markers", "metadata", "stats", "collections"])
    func newerSchemaRefusesSharedUploads(_ kind: String) async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        let key = BookKey(rawValue: "book")
        let suffix: String
        switch kind {
        case "library": try await a.save(SyncedLibrary()); suffix = "library.json"
        case "settings": try await a.save(SyncedReaderSettings()); suffix = "settings.json"
        case "markers": try await a.removeMarker(for: key); suffix = "markers/book.json"
        case "metadata": try await a.save(MetadataOverride(bookKey: key, updatedAt: .now)); suffix = "metadata/book.json"
        case "stats": try await a.append(session("a")); suffix = "stats/book/a.json"
        default: try await a.save([BookCollection]()); suffix = "collections.json"
        }
        let bytes = Data(#"{"schemaVersion":2,"newUnknownPayload":true}"#.utf8)
        await fixture.mock.addFile("/.liliree/" + suffix, data: bytes)
        await #expect(throws: SyncSchemaError.newerSchema(found: 2, supported: 1)) { try await a.flush() }
        #expect(try await fixture.mock.readFile(at: "/.liliree/" + suffix) == bytes)
    }

    @Test func launchCountsIncludeHeartbeatAndSharedFiles() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        for key in ["one", "two", "three"] { try await fixture.put(position(key: key)) }
        do { try await fixture.engine("a").pullOnLaunch() }
        #expect(await fixture.storage.lists.count == 3) // progress, markers, metadata
        #expect(await fixture.storage.reads.count == 6) // progress x3, library, settings, collections
        #expect(await fixture.storage.writes.count == 1) // library heartbeat
        await fixture.storage.resetCounts()
        try await fixture.engine("a").pullOnLaunch()
        #expect(await fixture.storage.lists.count == 3)
        #expect(await fixture.storage.reads.count == 3)
        #expect(await fixture.storage.writes.count == 1)
    }
}

func session(_ device: String, start: TimeInterval = 20, pages: Int = 5) -> ReadingSession {
    .init(bookKey: BookKey(rawValue: "book"), deviceID: device, startedAt: Date(timeIntervalSince1970: start),
          activeDuration: 60, pagesRead: pages, startLocator: .init(totalProgression: 0.1), endLocator: .init(totalProgression: 0.2))
}
