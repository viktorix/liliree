import Core
import Foundation
import Testing
@testable import SyncEngine

struct LibraryRestoreTests {
    @Test func libraryRestoreDoesNotOverwriteNewerRemote() async throws {
        let (fixture, a, b) = try await queuedRestores()
        defer { fixture.clean() }
        try await b.save(SyncedLibrary(folders: ["/Original", "/New"]))
        try await b.flush()
        await fixture.storage.resetCounts()
        try await a.flush()
        #expect(try await remoteLibrary(fixture).folders == ["/Original", "/New"])
        #expect(await a.library()?.folders == ["/Original", "/New"])
        #expect(await fixture.storage.writes.isEmpty)
        #expect(await a.shared.library.pending == nil)
        #expect(await a.shared.libraryRestoreOnly == false)
        #expect(await a.shared.fingerprints["/.liliree/library.json"] == nil)
    }

    @Test func libraryRestoreWritesWhenStillMissing() async throws {
        let (fixture, a, _) = try await queuedRestores()
        defer { fixture.clean() }
        await fixture.storage.resetCounts()
        try await a.flush()
        #expect(try await remoteLibrary(fixture).folders == ["/Original"])
        #expect(await fixture.storage.writes == ["/.liliree/library.json"])
        #expect(await a.shared.library.pending == nil)
        #expect(await a.shared.libraryRestoreOnly == false)
    }

    @Test func librarySaveAfterRestoreStillOverwrites() async throws {
        let (fixture, a, b) = try await queuedRestores()
        defer { fixture.clean() }
        try await a.save(SyncedLibrary(folders: ["/A"]))
        #expect(await a.shared.libraryRestoreOnly == false)
        // Repeated launch while missing must not relabel an explicit save.
        try await a.pullOnLaunch()
        #expect(await a.shared.libraryRestoreOnly == false)
        try await b.save(SyncedLibrary(folders: ["/B"]))
        try await b.flush()
        try await a.flush()
        #expect(try await remoteLibrary(fixture).folders == ["/A"])
        #expect(await a.library()?.folders == ["/A"])
    }

    @Test func libraryRestoreFlagSurvivesRestart() async throws {
        let (fixture, _, b) = try await queuedRestores()
        defer { fixture.clean() }
        let restarted = try fixture.engine("a")
        #expect(await restarted.shared.libraryRestoreOnly == true)
        try await b.save(SyncedLibrary(folders: ["/B"]))
        try await b.flush()
        await fixture.storage.resetCounts()
        try await restarted.flush()
        #expect(try await remoteLibrary(fixture).folders == ["/B"])
        #expect(await restarted.library()?.folders == ["/B"])
        #expect(await fixture.storage.writes.isEmpty)
        #expect(await restarted.shared.libraryRestoreOnly == false)
    }

    @Test func libraryRestoreAdoptsFutureSchemaAndLegacyDevicesWithoutWriting() async throws {
        let (fixture, a, _) = try await queuedRestores()
        defer { fixture.clean() }
        let legacy = SyncedDevice(identity: .init(id: "legacy", name: "Legacy"),
            lastSeen: Date(timeIntervalSince1970: 20))
        let remote = SyncedLibrary(folders: ["/Future"], devices: [legacy])
        var json = try #require(JSONSerialization.jsonObject(with: SyncJSON.encode(remote)) as? [String: Any])
        json["schemaVersion"] = 2
        let bytes = try JSONSerialization.data(withJSONObject: json)
        await fixture.mock.addFile("/.liliree/library.json", data: bytes)
        await fixture.storage.resetCounts()
        try await a.flush()
        #expect(await a.library()?.folders == ["/Future"])
        #expect(await a.library()?.devices.contains(legacy) == true)
        #expect(await a.shared.library.remoteSchemaVersion == 2)
        #expect(await fixture.storage.writes.isEmpty)
        #expect(try await fixture.mock.readFile(at: "/.liliree/library.json") == bytes)
    }

    @Test func librarySaveDuringRestoreReadKeepsItsOwnRevision() async throws {
        let (fixture, a, b) = try await queuedRestores()
        defer { fixture.clean() }
        try await b.save(SyncedLibrary(folders: ["/B"]))
        try await b.flush()
        await fixture.storage.pauseNextRead(at: "/.liliree/library.json")
        let flush = Task { try await a.flush() }
        await fixture.storage.waitForPausedRead()
        try await a.save(SyncedLibrary(folders: ["/A"]))
        await fixture.storage.resumeRead()
        try await flush.value
        #expect(try await remoteLibrary(fixture).folders == ["/A"])
        #expect(await a.library()?.folders == ["/A"])
        #expect(await a.shared.library.pending == nil)
    }

    @Test func libraryRestoreStateDecodesCachesWithoutFlag() async throws {
        let (fixture, a, _) = try await queuedRestores()
        defer { fixture.clean() }
        var json = try #require(JSONSerialization.jsonObject(with: SyncJSON.encode(await a.shared)) as? [String: Any])
        json.removeValue(forKey: "libraryRestoreOnly")
        let old = try SyncJSON.decode(SharedState.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.libraryRestoreOnly == nil)
        #expect(old.library.value?.folders == ["/Original"])
    }
}

private func queuedRestores() async throws -> (Fixture, SyncEngine, SyncEngine) {
    let fixture = try Fixture()
    let a = try fixture.engine("a"), b = try fixture.engine("b")
    try await a.save(SyncedLibrary(folders: ["/Original"]))
    try await a.flush()
    try await b.pullOnLaunch()
    try await fixture.mock.deleteItem(at: "/.liliree/library.json")
    try await a.pullOnLaunch()
    try await b.pullOnLaunch()
    #expect(await a.shared.libraryRestoreOnly == true)
    #expect(await b.shared.libraryRestoreOnly == true)
    return (fixture, a, b)
}

private func remoteLibrary(_ fixture: Fixture) async throws -> SyncedLibrary {
    try SyncJSON.decode(SyncedLibrary.self, from: await fixture.mock.readFile(at: "/.liliree/library.json"))
}
