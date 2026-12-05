import Core
import Foundation
import Testing
@testable import SyncEngine

struct LaunchStateTests {
    @Test func sharedFingerprintsReadChangesAndPersistAfterUploads() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        try await seedRoot(fixture)
        let a = try fixture.engine("a")
        try await a.pullOnLaunch()
        await fixture.storage.resetCounts()
        try await fixture.engine("a").pullOnLaunch()
        #expect(await fixture.storage.reads.isEmpty)
        #expect(await fixture.storage.writes.isEmpty)
        let settings = SyncedReaderSettings(theme: .dark)
        await fixture.mock.addFile("/.liliree/settings.json", data: try SyncJSON.encode(settings))
        try await a.pullOnLaunch()
        #expect(await fixture.storage.reads == ["/.liliree/settings.json"])
        #expect(await a.settings() == settings)
        try await a.save([BookCollection(name: "New", updatedAt: .now)])
        try await a.flush()
        await fixture.storage.resetCounts()
        try await a.pullOnLaunch()
        #expect(await fixture.storage.reads.isEmpty)
        await fixture.storage.resetCounts()
        try await a.pullOnLaunch()
        #expect(await fixture.storage.reads.isEmpty)
    }

    @Test func unusableSharedValidatorsAlwaysReadAndPendingSavesSurvive() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        try await seedRoot(fixture)
        let a = try fixture.engine("a")
        try await a.pullOnLaunch()
        await fixture.storage.setListingMode(.noValidators)
        for _ in 0..<2 {
            await fixture.storage.resetCounts()
            try await a.pullOnLaunch()
            let rootReads = await fixture.storage.reads.filter {
                ["/.liliree/library.json", "/.liliree/settings.json", "/.liliree/collections.json"].contains($0)
            }
            #expect(rootReads.count == 3)
        }
        let localSettings = SyncedReaderSettings(theme: .dark)
        let localCollections = [BookCollection(name: "Pending", updatedAt: .now)]
        try await a.save(localSettings)
        try await a.save(localCollections)
        await fixture.mock.addFile("/.liliree/settings.json", data: try SyncJSON.encode(SyncedReaderSettings(theme: .light)))
        await fixture.mock.addFile("/.liliree/collections.json", data: try SyncJSON.encode(SyncEnvelope(value:
            CollectionList(collections: [BookCollection(name: "Remote", updatedAt: .now)], updatedAt: .now.addingTimeInterval(100)))))
        try await a.pullOnLaunch()
        #expect(await a.settings()?.theme == localSettings.theme)
        #expect(await a.collections() == localCollections)
        #expect(await a.shared.settings.pending != nil)
        #expect(await a.shared.collections.pending != nil)
    }

    @Test func concurrentLaunchesWriteIndependentDeviceFiles() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let a = try fixture.engine("a"), b = try fixture.engine("b")
        async let first: Void = a.pullOnLaunch()
        async let second: Void = b.pullOnLaunch()
        try await first
        try await second
        #expect(Set(await fixture.storage.writes) == ["/.liliree/devices/a.json", "/.liliree/devices/b.json"])
        try await a.pullOnLaunch()
        try await b.pullOnLaunch()
        #expect(Set(await a.library()?.devices.map(\.id) ?? []) == ["a", "b"])
        #expect(Set(await b.library()?.devices.map(\.id) ?? []) == ["a", "b"])
    }

    @Test func heartbeatThrottlesAcrossRestartAndRefreshesName() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let a = try fixture.engine("a")
        try await a.heartbeat(at: now)
        let restarted = try fixture.engine("a")
        try await restarted.heartbeat(at: now.addingTimeInterval(24 * 60 * 60))
        #expect(await fixture.storage.writes.count == 1)
        try await restarted.heartbeat(at: now.addingTimeInterval(24 * 60 * 60 + 1))
        #expect(await fixture.storage.writes.count == 2)
        let renamed = try SyncEngine(storage: fixture.storage, configuration: .init(),
            device: .init(id: "a", name: "Renamed"),
            localDirectory: fixture.directory.appendingPathComponent("a"))
        try await renamed.heartbeat(at: now.addingTimeInterval(24 * 60 * 60 + 2))
        #expect(await fixture.storage.writes.count == 3)
        #expect(await fixture.storage.reads.count == 3) // Each published heartbeat reads its version.
        let entry = try SyncJSON.decode(SyncedDevice.self,
            from: await fixture.mock.readFile(at: "/.liliree/devices/a.json"))
        #expect(entry.name == "Renamed")
    }

    @Test func legacyDevicesSurviveFolderSavesAndNewerDeviceFilesWin() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let legacy = SyncedDevice(identity: .init(id: "old", name: "Legacy"), lastSeen: Date(timeIntervalSince1970: 10))
        let newer = SyncedDevice(identity: .init(id: "old", name: "Updated"), lastSeen: Date(timeIntervalSince1970: 20))
        await fixture.mock.addFile("/.liliree/library.json",
            data: try SyncJSON.encode(SyncedLibrary(folders: ["/Books"], devices: [legacy])))
        let a = try fixture.engine("a")
        try await a.pullOnLaunch()
        #expect(await a.library()?.devices.contains(legacy) == true)
        let learned = SyncedDevice(identity: .init(id: "old", name: "Learned"),
            lastSeen: Date(timeIntervalSince1970: 15))
        await fixture.mock.addFile("/.liliree/library.json",
            data: try SyncJSON.encode(SyncedLibrary(folders: ["/Books"], devices: [learned])))
        try await a.pullOnLaunch()
        await fixture.mock.addFile("/.liliree/library.json",
            data: try SyncJSON.encode(SyncedLibrary(folders: ["/Books"], devices: [legacy])))
        try await a.pullOnLaunch()
        #expect(await a.library()?.devices.contains(learned) == true)
        await fixture.mock.addFile("/.liliree/devices/old.json", data: try SyncJSON.encode(newer))
        try await a.pullOnLaunch()
        #expect(await a.library()?.devices.contains(newer) == true)
        #expect(await a.library()?.devices.contains(legacy) == false)
        try await a.save(SyncedLibrary(folders: ["/New"]))
        try await a.flush()
        let library = try SyncJSON.decode(SyncedLibrary.self,
            from: await fixture.mock.readFile(at: "/.liliree/library.json"))
        #expect(library.devices.isEmpty)
        try await a.pullOnLaunch()
        #expect(await a.library()?.devices.contains(newer) == true)
        // An upload's read-before-write must also retain legacy entries even
        // if this device has not pulled the library yet.
        await fixture.mock.addFile("/.liliree/library.json",
            data: try SyncJSON.encode(SyncedLibrary(folders: ["/Books"], devices: [legacy])))
        let b = try fixture.engine("b")
        try await b.save(SyncedLibrary(folders: ["/Other"]))
        try await b.flush()
        #expect(await b.library()?.devices.contains(legacy) == true)
    }

    @Test func saveAndFlushDuringLaunchReadCannotRestoreOldSettings() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        try await seedRoot(fixture)
        let a = try fixture.engine("a")
        try await a.pullOnLaunch()
        await fixture.mock.addFile("/.liliree/settings.json",
            data: try SyncJSON.encode(SyncedReaderSettings(theme: .dark)))
        await fixture.storage.pauseNextRead(at: "/.liliree/settings.json")
        let launch = Task { try await a.pullOnLaunch() }
        await fixture.storage.waitForPausedRead()
        let local = SyncedReaderSettings(theme: .light)
        try await a.save(local)
        try await a.flush()
        await fixture.storage.resumeRead()
        try await launch.value
        #expect(await a.settings()?.theme == local.theme)
        #expect(await a.shared.fingerprints["/.liliree/settings.json"] != nil)
        try await a.pullOnLaunch()
        #expect(await a.settings()?.theme == local.theme)
    }

    @Test func fallbackFingerprintKeepsSubmillisecondPrecision() {
        let first = CloudItem(path: "/settings.json", isFolder: false,
            modifiedAt: Date(timeIntervalSince1970: 1_800_000_000.1231))
        var second = first
        second.modifiedAt = Date(timeIntervalSince1970: 1_800_000_000.1232)
        #expect(FileFingerprint(first) != FileFingerprint(second))
    }

    @Test func emptyEtagsDoNotSkipSharedReads() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        try await seedRoot(fixture)
        await fixture.storage.setListingMode(.emptyETag)
        let a = try fixture.engine("a")
        try await a.pullOnLaunch()
        await fixture.storage.resetCounts()
        try await a.pullOnLaunch()
        #expect(await fixture.storage.reads.contains("/.liliree/settings.json"))
    }
}

private func seedRoot(_ fixture: Fixture) async throws {
    await fixture.mock.addFile("/.liliree/library.json", data: try SyncJSON.encode(SyncedLibrary(folders: ["/Books"])))
    await fixture.mock.addFile("/.liliree/settings.json", data: try SyncJSON.encode(SyncedReaderSettings()))
    await fixture.mock.addFile("/.liliree/collections.json", data: try SyncJSON.encode(SyncEnvelope(value:
        CollectionList(collections: [], updatedAt: .distantPast))))
}
