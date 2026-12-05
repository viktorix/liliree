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
        try await a.pullOnLaunch()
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
        #expect(try await a.sessions(for: key).count == 1) // Missing remote data is not a deletion.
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

    @Test func newerLibraryAndSettingsReadCompatibleFieldsAndRefuseUploads() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        await fixture.mock.addFile("/.liliree/library.json", data: Data(#"{"schemaVersion":2,"folders":["/Future"],"devices":[],"newField":true}"#.utf8))
        await fixture.mock.addFile("/.liliree/settings.json", data: Data(#"{"schemaVersion":2,"font":"future-font","theme":"dark"}"#.utf8))
        try await a.pullOnLaunch()
        #expect(await a.library()?.folders == ["/Future"])
        #expect(await a.settings()?.theme == .dark)
        #expect(await a.settings()?.font == .system)
        try await a.save(SyncedLibrary())
        try await a.save(SyncedReaderSettings())
        await #expect(throws: SyncSchemaError.newerSchema(found: 2, supported: 1)) { try await a.flush() }
        #expect(await fixture.storage.writes == ["/.liliree/devices/a.json"])
    }

    @Test func settingsWriteOnlyOnSaveRegardlessOfTypographyToggle() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a") // syncTypography defaults false.
        try await a.pullOnLaunch()
        #expect(await fixture.storage.writes.allSatisfy { $0.hasSuffix("devices/a.json") })
        let settings = SyncedReaderSettings(font: .georgia, fontSize: 1.2, theme: .dark)
        try await a.save(settings)
        try await a.flush()
        let bytes = try await fixture.mock.readFile(at: "/.liliree/settings.json")
        #expect(try SyncJSON.decode(SyncedReaderSettings.self, from: bytes).theme == settings.theme)
        await fixture.storage.resetCounts()
        let b = try fixture.engine("b")
        try await b.pullOnLaunch()
        #expect(await b.settings()?.theme == settings.theme)
        #expect(await fixture.storage.writes == ["/.liliree/devices/b.json"])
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

    @Test(arguments: ["markers", "metadata", "stats", "collections"])
    func futureSchemaSavesLocallyThenUploadsAfterRecovery(_ kind: String) async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        let key = BookKey(rawValue: "book")
        let marker = StopMarker(bookKey: key, locator: .init(totalProgression: 0), createdAt: .now)
        let metadata = MetadataOverride(bookKey: key, title: "Local", updatedAt: .now)
        let collection = BookCollection(name: "Local", updatedAt: .now)
        let suffix: String
        let supported: Data
        switch kind {
        case "markers":
            suffix = "markers/book.json"
            supported = try SyncJSON.encode(SyncEnvelope(value: MarkerState(marker: StopMarker(bookKey: key, locator: .init(totalProgression: 0), createdAt: .distantPast))))
        case "metadata":
            suffix = "metadata/book.json"
            supported = try SyncJSON.encode(SyncEnvelope(value: MetadataOverride(bookKey: key, title: "Old", updatedAt: .distantPast)))
        case "stats":
            suffix = "stats/book/a.json"
            supported = try SyncJSON.encode(SyncEnvelope(value: [ReadingSession]()))
        default:
            suffix = "collections.json"
            supported = try SyncJSON.encode(SyncEnvelope(value: CollectionList(collections: [], updatedAt: .distantPast)))
        }
        var json = try #require(JSONSerialization.jsonObject(with: supported) as? [String: Any])
        json["schemaVersion"] = 2
        await fixture.mock.addFile("/.liliree/" + suffix, data: try JSONSerialization.data(withJSONObject: json))
        try await a.pullOnLaunch()
        if kind == "stats" { _ = try await a.sessions(for: key) }
        switch kind {
        case "markers":
            try await a.save(marker)
            #expect(try await a.marker(for: key) == marker)
        case "metadata":
            try await a.save(metadata)
            #expect(try await a.metadataOverride(for: key) == metadata)
        case "stats":
            try await a.append(session("a"))
            #expect(try await a.sessions(for: key).count == 1)
        default:
            try await a.save([collection])
            #expect(await a.collections() == [collection])
        }
        await #expect(throws: SyncSchemaError.newerSchema(found: 2, supported: 1)) { try await a.flush() }
        let state = await a.shared
        switch kind {
        case "markers": #expect(state.markers["book"]?.pending != nil)
        case "metadata": #expect(state.metadata["book"]?.pending != nil)
        case "stats": #expect(state.stats["book/a"]?.pending != nil)
        default: #expect(state.collections.pending != nil)
        }
        await fixture.mock.addFile("/.liliree/" + suffix, data: supported)
        let restarted = try fixture.engine("a")
        await fixture.storage.resetCounts()
        try await restarted.flush()
        #expect(await fixture.storage.writes.contains("/.liliree/" + suffix))
    }

    @Test func collectionDeletionAndBookRemovalUseSaveTime() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a"), b = try fixture.engine("b")
        let older = BookCollection(name: "Older", updatedAt: Date(timeIntervalSince1970: 10))
        var newer = BookCollection(name: "Newer", bookKeys: [.init(rawValue: "book")], updatedAt: Date(timeIntervalSince1970: 20))
        try await a.save([older, newer])
        try await a.flush()
        try await b.pullOnLaunch()
        try await a.save([newer])
        try await a.flush()
        try await b.pullOnLaunch()
        try await b.pullOnLaunch()
        #expect(await b.collections() == [newer])
        newer.bookKeys = []
        try await a.save([newer])
        try await a.flush()
        try await b.pullOnLaunch()
        #expect(await b.collections() == [newer])
    }

    @Test func rapidCollectionSavesAdvancePersistedMilliseconds() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        var previous = Date.distantPast
        for _ in 0..<20 {
            try await a.save([BookCollection]())
            let decoded = try SyncJSON.decode(SharedState.self, from: Data(contentsOf: fixture.directory.appendingPathComponent("a/shared.json")))
            let timestamp = try #require(decoded.collections.value?.value.updatedAt)
            #expect(timestamp > previous)
            previous = timestamp
        }
    }

    @Test func appendOnlyRewritesItsBookFile() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a")
        var other = session("a")
        other.bookKey = .init(rawValue: "other")
        try await a.append(other)
        let file = fixture.directory.appendingPathComponent("a/stats/other.json")
        let sentinel = Date(timeIntervalSince1970: 100)
        try FileManager.default.setAttributes([.modificationDate: sentinel], ofItemAtPath: file.path)
        try await a.append(session("a"))
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date == sentinel)
        let header = try SyncJSON.encode(await a.shared)
        #expect(!String(decoding: header, as: UTF8.self).contains("activeDuration"))
        let restarted = try fixture.engine("a")
        await fixture.mock.setFailure(.offline)
        #expect(try await restarted.sessions(for: other.bookKey).count == 1)
        #expect(try await restarted.sessions(for: .init(rawValue: "book")).count == 1)
    }

    @Test func launchCountsIncludeHeartbeatAndSharedFiles() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        await fixture.mock.addFile("/.liliree/library.json", data: try SyncJSON.encode(SyncedLibrary(folders: ["/Books"])))
        await fixture.mock.addFile("/.liliree/settings.json", data: try SyncJSON.encode(SyncedReaderSettings()))
        await fixture.mock.addFile("/.liliree/collections.json", data: try SyncJSON.encode(SyncEnvelope(value: CollectionList(collections: [], updatedAt: .distantPast))))
        for key in ["one", "two", "three"] { try await fixture.put(position(key: key)) }
        await fixture.mock.addFile("/.liliree/markers/one.json", data: try SyncJSON.encode(SyncEnvelope(value: MarkerState(marker: StopMarker(bookKey: .init(rawValue: "one"), locator: .init(totalProgression: 0), createdAt: .now)))))
        await fixture.mock.addFile("/.liliree/metadata/two.json", data: try SyncJSON.encode(SyncEnvelope(value: MetadataOverride(bookKey: .init(rawValue: "two"), title: "Title", updatedAt: .now))))
        await fixture.mock.addFile("/.liliree/links/one.json", data: try SyncJSON.encode(SyncEnvelope(value: BookLinks(previousKeys: [.init(rawValue: "old")]))))
        do { try await fixture.engine("a").pullOnLaunch() }
        #expect(await fixture.storage.lists.count == 6) // progress, root, devices, markers, metadata
        #expect(await fixture.storage.reads.count == 10) // progress x3, shared x3, marker, metadata, own device
        #expect(await fixture.storage.writes.count == 1) // own device heartbeat
        await fixture.storage.resetCounts()
        try await fixture.engine("a").pullOnLaunch()
        #expect(await fixture.storage.lists.count == 6)
        #expect(await fixture.storage.reads.isEmpty)
        #expect(await fixture.storage.writes.isEmpty)
    }
}

func session(_ device: String, start: TimeInterval = 20, pages: Int = 5) -> ReadingSession {
    .init(bookKey: BookKey(rawValue: "book"), deviceID: device, startedAt: Date(timeIntervalSince1970: start),
          activeDuration: 60, pagesRead: pages, startLocator: .init(totalProgression: 0.1), endLocator: .init(totalProgression: 0.2))
}
