import Core
import Foundation
import Testing
@testable import SyncEngine

struct RelinkRecoveryTests {
    private let old = BookKey(rawValue: "book")
    private let new = BookKey(rawValue: "new")

    private func seed(_ engine: SyncEngine, time: TimeInterval = 30) async throws {
        try await engine.save(position(time: time))
        try await engine.save(StopMarker(bookKey: old, locator: .init(totalProgression: 0.5), createdAt: Date(timeIntervalSince1970: time)))
        try await engine.save(MetadataOverride(bookKey: old, title: "Earlier edition", updatedAt: Date(timeIntervalSince1970: time)))
        try await engine.append(session("a"))
    }

    private func expectCopied(_ engine: SyncEngine, time: TimeInterval = 30) async throws {
        #expect(try await engine.progress(for: new)?.bookKey == new)
        #expect(try await engine.progress(for: new)?.updatedAt == Date(timeIntervalSince1970: time))
        #expect(try await engine.marker(for: new)?.bookKey == new)
        #expect(try await engine.marker(for: new)?.createdAt == Date(timeIntervalSince1970: time))
        #expect(try await engine.metadataOverride(for: new)?.bookKey == new)
        #expect(try await engine.metadataOverride(for: new)?.updatedAt == Date(timeIntervalSince1970: time))
        #expect(try await engine.sessions(for: new).count == 1)
        #expect(await engine.records["new"]?.pending != nil)
        #expect(await engine.shared.markers["new"]?.pending != nil)
        #expect(await engine.shared.metadata["new"]?.pending != nil)
    }

    @Test func relinkInterruptedAfterLinkCompletesAtInit() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        try await seed(a)
        await a.setRelinkInterruption(.afterLink)
        await #expect(throws: RelinkInterruption.self) { try await a.relink(new, continuing: old) }
        #expect(await a.shared.links?["new"]?.pending != nil)
        #expect(try await a.progress(for: new) == nil)
        #expect(try await a.marker(for: new) == nil)
        #expect(try await a.metadataOverride(for: new) == nil)
        let sourceURLs = ["progress", "markers", "metadata", "stats"].map {
            f.directory.appendingPathComponent("a/\($0)/book.json")
        }
        let originals = try sourceURLs.map { try Data(contentsOf: $0) }
        await f.storage.resetCounts()
        let restarted = try f.engine("a")
        #expect(await f.storage.lists.isEmpty)
        #expect(await f.storage.reads.isEmpty)
        #expect(await f.storage.writes.isEmpty)
        try await expectCopied(restarted)
        #expect(try sourceURLs.map { try Data(contentsOf: $0) } == originals)
    }

    @Test func relinkInterruptedAfterProgressCompletesMarkerAndMetadata() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        try await seed(a)
        await a.setRelinkInterruption(.afterProgress)
        await #expect(throws: RelinkInterruption.self) { try await a.relink(new, continuing: old) }
        #expect(try await a.progress(for: new) != nil)
        #expect(try await a.marker(for: new) == nil)
        #expect(try await a.metadataOverride(for: new) == nil)
        let revision = await a.records["new"]?.pending
        let restarted = try f.engine("a")
        try await expectCopied(restarted)
        #expect(await restarted.records["new"]?.pending == revision)
    }

    @Test func linkLearnedFromOtherDeviceReconcilesOnLaunch() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a"), b = try f.engine("b")
        try await seed(a)
        try await a.relink(new, continuing: old)
        try await a.pushPending()
        // B has newer source values. Downloading A's destination files alone cannot pass.
        try await b.save(position(time: 40))
        try await b.save(StopMarker(bookKey: old, locator: .init(totalProgression: 0.6), createdAt: Date(timeIntervalSince1970: 40)))
        try await b.save(MetadataOverride(bookKey: old, title: "Newer source", updatedAt: Date(timeIntervalSince1970: 40)))
        try await b.pullOnLaunch()
        try await expectCopied(b, time: 40)
        #expect(try await b.metadataOverride(for: new)?.title == "Newer source")
        #expect(await b.shared.links?["new"]?.value?.value.previousKeys == [old])
    }

    @Test func reconcileIsIdempotentAndNeverOverwritesNewer() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        try await seed(a)
        await a.setRelinkInterruption(.afterLink)
        await #expect(throws: RelinkInterruption.self) { try await a.relink(new, continuing: old) }
        await a.setRelinkInterruption(nil)
        try await a.save(position(key: "new", percent: 0.9, time: 50))
        try await a.save(MetadataOverride(bookKey: new, title: "Keep", updatedAt: Date(timeIntervalSince1970: 50)))
        try await a.removeMarker(for: old)
        try await a.reconcileLinks()
        #expect(try await a.progress(for: new)?.percent == 0.9)
        #expect(try await a.metadataOverride(for: new)?.title == "Keep")
        #expect(await a.shared.markers["new"]?.value?.value.removedAt == a.shared.markers["book"]?.value?.value.removedAt)
        let names = ["progress", "markers", "metadata", "links"]
        let paths = names.map { f.directory.appendingPathComponent("a/\($0)/new.json") }
        let before = try paths.map { try Data(contentsOf: $0) }
        try await a.reconcileLinks()
        try await a.reconcileLinks()
        #expect(try paths.map { try Data(contentsOf: $0) } == before)
    }

    @Test func reconciliationSettlesTransitiveLinksAtInit() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        try await seed(a)
        await a.setRelinkInterruption(.afterLink)
        await #expect(throws: RelinkInterruption.self) { try await a.relink(new, continuing: old) }
        await #expect(throws: RelinkInterruption.self) { try await a.relink(.init(rawValue: "first"), continuing: new) }
        let restarted = try f.engine("a")
        #expect(try await restarted.progress(for: .init(rawValue: "first"))?.updatedAt == Date(timeIntervalSince1970: 30))
        #expect(try await restarted.marker(for: .init(rawValue: "first")) != nil)
        #expect(try await restarted.metadataOverride(for: .init(rawValue: "first")) != nil)
    }

    @Test func hasSyncedDataListsUnknownStatsOnDemand() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        await f.mock.addFolder("/.liliree/stats")
        try await a.pullOnLaunch()
        await f.storage.resetCounts()
        #expect(try await !a.hasSyncedData(for: new))
        #expect(await f.storage.lists == ["/.liliree/stats/new"])
        #expect(await a.knownStatsBooks.contains("new"))
        #expect(try await !a.hasSyncedData(for: new))
        #expect(await f.storage.lists.count == 1)
        await f.mock.addFile("/.liliree/stats/book/other.json", data: Data("unknown payload".utf8))
        #expect(try await a.hasSyncedData(for: old))
        #expect(try await a.hasSyncedData(for: old))
        #expect(await f.storage.lists == ["/.liliree/stats/new", "/.liliree/stats/book"])
        #expect(await f.storage.reads.isEmpty)
        #expect(await f.storage.writes.isEmpty)
    }

    @Test func hasSyncedDataOfflineStaysTrue() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        await f.mock.addFolder("/.liliree/stats")
        try await a.pullOnLaunch()
        await f.storage.resetCounts()
        await f.mock.setFailure(.offline)
        #expect(try await a.hasSyncedData(for: new))
        #expect(await f.storage.lists == ["/.liliree/stats/new"])
        #expect(await !a.knownStatsBooks.contains("new"))
        await f.mock.setFailure(nil)
        #expect(try await !a.hasSyncedData(for: new))
    }

    @Test func hasSyncedDataListsEachLinkedStatsFolderOnce() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        await f.mock.addFolder("/.liliree/stats")
        try await a.relink(new, continuing: old)
        try await a.relink(old, continuing: .init(rawValue: "ancestor"))
        try await a.pullOnLaunch()
        await f.storage.resetCounts()
        #expect(try await !a.hasSyncedData(for: new))
        #expect(await f.storage.lists == ["/.liliree/stats/ancestor", "/.liliree/stats/book", "/.liliree/stats/new"])
        #expect(try await !a.hasSyncedData(for: new))
        #expect(await f.storage.lists.count == 3)
        #expect(await f.storage.reads.isEmpty)
    }
}
