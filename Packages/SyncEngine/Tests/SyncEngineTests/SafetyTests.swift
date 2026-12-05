import Core
import Foundation
import Testing
@testable import SyncEngine

struct SafetyTests {
    @Test(arguments: [false, true]) func progressRaceRereadsAndKeepsNewerPosition(existing: Bool) async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a"), b = try f.engine("b")
        try await a.save(position(time: 20))
        try await b.save(position(percent: 0.9, time: 30))
        try await b.pushPending()
        let newer = try await f.mock.readFile(at: path("book"))
        try await f.mock.deleteItem(at: path("book"))
        if existing { try await f.put(position(time: 10)) }
        await f.mock.changeFileBeforeNextWrite(at: path("book"), to: newer)
        try await a.pushPending()
        #expect(try await remote(f).percent == 0.9)
        #expect(await a.records["book"]?.pending == nil)
        let condition = try #require(await f.storage.conditions.last)
        if existing { if case .ifMatch = condition {} else { Issue.record("Expected If-Match") } }
        else { #expect(condition == .ifAbsent) } // retry adopts without writing
        #expect(await f.storage.progressReads.count == 3)
    }

    @Test(arguments: ["collections", "library", "settings"], [false, true])
    func sharedRaceAdoptsNewerWinner(_ kind: String, existing: Bool) async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a"), b = try f.engine("b")
        if kind == "collections" {
            try await a.save([BookCollection(name: "A", updatedAt: .now)])
            try await b.save([BookCollection(name: "B", updatedAt: .now)])
        } else if kind == "library" {
            try await a.save(SyncedLibrary(folders: ["/A"]))
            try await b.save(SyncedLibrary(folders: ["/B"]))
        } else {
            try await a.save(SyncedReaderSettings(theme: .light))
            try await b.save(SyncedReaderSettings(theme: .dark))
        }
        try await b.pushPending()
        let path = "/.liliree/\(kind).json"
        let newer = try await f.mock.readFile(at: path)
        try await f.mock.deleteItem(at: path)
        if existing {
            let older: Data
            if kind == "library" { older = try SyncJSON.encode(SyncedLibrary(folders: ["/Old"])) }
            else if kind == "settings" { older = try SyncJSON.encode(SyncedReaderSettings()) }
            else { older = try SyncJSON.encode(SyncEnvelope(value: CollectionList(collections: [], updatedAt: .distantPast))) }
            await f.mock.addFile(path, data: older)
        }
        await f.mock.changeFileBeforeNextWrite(at: path, to: newer)
        try await a.pushPending()
        #expect(try await f.mock.readFile(at: path) == newer)
        if kind == "collections" { #expect(await a.collections().first?.name == "B") }
        if kind == "library" { #expect(await a.library()?.folders == ["/B"]) }
        if kind == "settings" { #expect(await a.settings()?.theme == .dark) }
    }

    @Test func threeConflictsRetainDurableQueueAndUnsupportedNeverWrites() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        try await a.save(position())
        await f.storage.setWriteFailure(.preconditionFailed(path: path("book")))
        await #expect(throws: CloudError.preconditionFailed(path: path("book"))) { try await a.pushPending() }
        #expect(await f.storage.conditions.count == 3)
        #expect(await f.storage.progressReads.count == 3)
        #expect(try await f.engine("a").records["book"]?.pending != nil)
        await f.storage.setWriteFailure(.conditionalWriteUnsupported)
        await #expect(throws: CloudError.conditionalWriteUnsupported) { try await a.pushPending() }
        #expect(await f.storage.writes.isEmpty)
        #expect(await f.storage.conditions.allSatisfy { $0 == .ifAbsent })
    }

    @Test func restoreRaceUsesIfAbsentAndAdoptsAppearedFile() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        try await a.save(SyncedLibrary(folders: ["/A"]))
        try await a.pushPending()
        try await f.mock.deleteItem(at: "/.liliree/library.json")
        try await a.pullOnLaunch()
        let server = try SyncJSON.encode(SyncedLibrary(folders: ["/Appeared"]))
        await f.mock.changeFileBeforeNextWrite(at: "/.liliree/library.json", to: server)
        try await a.pushPending()
        #expect(await a.library()?.folders == ["/Appeared"])
        #expect(await f.storage.conditions.last == .ifAbsent)
        #expect(await a.shared.library.pending == nil)
    }

    @Test func returnedEtagsAvoidReadsAfterRestart() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        try await a.save(position())
        try await a.save(SyncedLibrary(folders: ["/Books"]))
        try await a.save(SyncedReaderSettings(theme: .dark))
        try await a.save([BookCollection(name: "Shelf", updatedAt: .now)])
        try await a.save(StopMarker(bookKey: .init(rawValue: "book"), locator: .init(totalProgression: 0), createdAt: .now))
        try await a.save(MetadataOverride(bookKey: .init(rawValue: "book"), title: "Title", updatedAt: .now))
        try await a.pushPending()
        try await a.heartbeat()
        await f.storage.resetCounts()
        try await f.engine("a").pullOnLaunch()
        #expect(await f.storage.reads.isEmpty)
    }

    @Test(arguments: ["newer", "older", "missing"])
    func settingsLaunchUsesNilOldestTimestamps(_ variant: String) async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        try await a.save(SyncedReaderSettings(theme: .light))
        let saved = try #require(await a.settings()?.updatedAt)
        let date = variant == "missing" ? nil : saved.addingTimeInterval(variant == "newer" ? 10 : -10)
        await f.mock.addFile("/.liliree/settings.json", data: try SyncJSON.encode(SyncedReaderSettings(theme: .dark, updatedAt: date)))
        try await a.pullOnLaunch()
        #expect(await a.settings()?.theme == (variant == "newer" ? .dark : .light))
        #expect((await a.shared.settings.pending == nil) == (variant == "newer"))
        try await a.pushPending()
        #expect(await a.settings()?.theme == (variant == "newer" ? .dark : .light))
    }

    @Test func savesAdvanceLibraryAndSettingsByAtLeastMillisecond() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        for _ in 0..<2 {
            let library = await a.library()?.updatedAt
            let settings = await a.settings()?.updatedAt
            try await a.save(SyncedLibrary())
            try await a.save(SyncedReaderSettings())
            if let library { #expect(await a.library()!.updatedAt!.timeIntervalSince(library) >= 0.00099) }
            if let settings { #expect(await a.settings()!.updatedAt!.timeIntervalSince(settings) >= 0.00099) }
        }
    }

    @Test func missingEtagsAreRecordedAndNoWriteEtagClearsFingerprint() async throws {
        let f = try Fixture(); defer { f.clean() }
        try await f.put(position(time: 10))
        await f.storage.setOmitEtags()
        let a = try f.engine("a")
        try await a.save(position(time: 20))
        try await a.pushPending()
        #expect(await f.storage.conditions == [.always])
        #expect(await a.shared.unprotectedWrites == [path("book")])
        #expect(await a.records["book"]?.fingerprint == nil)
    }
    @Test func sameDeviceStatsRaceMergesBothEnginesSessions() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        let duplicate = try SyncEngine(storage: f.storage, configuration: .init(), device: .init(id: "a", name: "a"),
            localDirectory: f.directory.appendingPathComponent("duplicate"))
        try await a.append(session("a", start: 10))
        try await duplicate.append(session("a", start: 20))
        try await duplicate.pushPending()
        let path = "/.liliree/stats/book/a.json"
        let concurrent = try await f.mock.readFile(at: path)
        try await f.mock.deleteItem(at: path)
        await f.mock.changeFileBeforeNextWrite(at: path, to: concurrent)
        try await a.pushPending()
        #expect(try await a.sessions(for: .init(rawValue: "book")).count == 2)
        #expect(await f.storage.conditions.count == 3)
    }

    @Test func heartbeatConflictRetainsDurableQueueForFlushAndProtectsNewerDevice() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a"), path = "/.liliree/devices/a.json"
        await f.storage.setWriteFailure(.preconditionFailed(path: path))
        await #expect(throws: CloudError.preconditionFailed(path: path)) { try await a.heartbeat() }
        #expect(await f.storage.conditions.count == 3)
        #expect(await a.shared.pendingHeartbeat != nil)
        let restarted = try f.engine("a")
        #expect(await restarted.shared.pendingHeartbeat != nil)
        await f.storage.setWriteFailure(nil)
        let newer = SyncedDevice(identity: .init(id: "a", name: "Other engine"), lastSeen: .now.addingTimeInterval(100))
        await f.mock.changeFileBeforeNextWrite(at: path, to: try SyncJSON.encode(newer))
        try await restarted.pushPending()
        #expect(await restarted.shared.pendingHeartbeat == nil)
        let result = try SyncJSON.decode(SyncedDevice.self, from: await f.mock.readFile(at: path))
        #expect(result.name == "Other engine")
        #expect(await f.storage.conditions.last != .always)
    }

    @Test(arguments: ["markers", "metadata"])
    func perBookRaceKeepsNewerValue(_ kind: String) async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a"), key = BookKey(rawValue: "book")
        let path = "/.liliree/\(kind)/book.json"
        let newer: Data
        if kind == "markers" {
            try await a.save(StopMarker(bookKey: key, locator: .init(totalProgression: 0.2), createdAt: Date(timeIntervalSince1970: 10)))
            newer = try SyncJSON.encode(SyncEnvelope(value: MarkerState(removedAt: Date(timeIntervalSince1970: 20))))
        } else {
            try await a.save(MetadataOverride(bookKey: key, title: "Older", updatedAt: Date(timeIntervalSince1970: 10)))
            newer = try SyncJSON.encode(SyncEnvelope(value: MetadataOverride(bookKey: key, title: "Newer", updatedAt: Date(timeIntervalSince1970: 20))))
        }
        await f.mock.changeFileBeforeNextWrite(at: path, to: newer)
        try await a.pushPending()
        #expect(try await f.mock.readFile(at: path) == newer)
        if kind == "markers" { #expect(try await a.marker(for: key) == nil) }
        else { #expect(try await a.metadataOverride(for: key)?.title == "Newer") }
    }

    @Test(arguments: ["library", "settings", "collections"])
    func equalPersistedSaveTimestampsKeepServer(_ kind: String) async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        let data: Data
        if kind == "library" {
            try await a.save(SyncedLibrary(folders: ["/Local"]))
            let value = try #require(await a.library())
            data = try SyncJSON.encode(SyncedLibrary(folders: ["/Server"], updatedAt: value.updatedAt))
        } else if kind == "settings" {
            try await a.save(SyncedReaderSettings(theme: .light))
            let value = try #require(await a.settings())
            data = try SyncJSON.encode(SyncedReaderSettings(theme: .dark, updatedAt: value.updatedAt))
        } else {
            try await a.save([BookCollection(name: "Local", updatedAt: .now)])
            let date = try #require(await a.shared.collections.value?.value.updatedAt)
            data = try SyncJSON.encode(SyncEnvelope(value: CollectionList(collections: [], updatedAt: date)))
        }
        let path = "/.liliree/\(kind).json"
        await f.mock.addFile(path, data: data)
        try await a.pushPending()
        #expect(await f.storage.writes.isEmpty)
        #expect(try await f.mock.readFile(at: path) == data)
    }

}
