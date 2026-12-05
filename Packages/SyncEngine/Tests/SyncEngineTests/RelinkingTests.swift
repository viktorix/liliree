import Core
import Foundation
import Testing
@testable import SyncEngine

struct RelinkingTests {
    @Test func registeredIdentityPersistsAndFillsEveryWrittenBookEnvelope() async throws {
        let f = try Fixture(); defer { f.clean() }
        let identity = BookIdentity(key: .init(rawValue: "book"), nextcloudFileID: "42", epubIdentifier: "isbn", fileName: "Earlier.epub")
        try await f.engine("a").register([identity, .init(key: nil, fileName: "Ignored")])
        let a = try f.engine("a")
        try await a.save(position())
        try await a.save(StopMarker(bookKey: .init(rawValue: "book"), locator: .init(totalProgression: 0), createdAt: .now))
        try await a.save(MetadataOverride(bookKey: .init(rawValue: "book"), title: "Title", updatedAt: .now))
        try await a.append(session("a"))
        try await a.relink(.init(rawValue: "book"), continuing: .init(rawValue: "old"))
        try await a.pushPending()
        for path in ["progress/book", "markers/book", "metadata/book", "stats/book/a", "links/book"] {
            let bytes = try await f.mock.readFile(at: "/.liliree/\(path).json")
            let json = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let fields = try #require(json["identity"] as? [String: Any])
            #expect(fields["fileName"] as? String == "Earlier.epub")
            #expect(fields["nextcloudFileID"] as? String == "42")
        }
    }

    @Test func candidatesUseRemoteIdentitiesRankAndSortByLatestProgress() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        let identities: [BookIdentity] = [
            .init(key: .init(rawValue: "id"), nextcloudFileID: "42", fileName: "Old.epub"),
            .init(key: .init(rawValue: "epubolder"), epubIdentifier: "isbn", fileName: "Older.epub"),
            .init(key: .init(rawValue: "epubnewer"), epubIdentifier: "isbn", fileName: "Newer.epub"),
            .init(key: .init(rawValue: "name"), fileName: "Book.epub")
        ]
        try await a.register(identities)
        for (index, identity) in identities.enumerated() {
            try await a.save(position(key: identity.key!.rawValue, time: Double(20 + index)))
        }
        try await a.pushPending()
        let b = try f.engine("b")
        try await b.pullOnLaunch()
        let query = BookIdentity(key: .init(rawValue: "new"), nextcloudFileID: "42", epubIdentifier: "isbn", fileName: "Book.epub")
        let reads = await f.storage.reads.count, lists = await f.storage.lists.count
        let candidates = try await b.relinkCandidates(for: query)
        #expect(candidates.map(\.previousKey.rawValue) == ["id", "epubnewer", "epubolder", "name"])
        #expect(candidates.map(\.match) == [.nextcloudFileID, .epubIdentifier, .epubIdentifier, .fileName])
        #expect(candidates.first?.fileName == "Old.epub")
        #expect(await f.storage.reads.count == reads)
        #expect(await f.storage.lists.count == lists)
    }

    @Test func relinkCopiesForwardPreservesOriginalAndSessionsReachBothDevices() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        let old = BookKey(rawValue: "book"), new = BookKey(rawValue: "new")
        try await a.save(position(time: 30))
        try await a.save(StopMarker(bookKey: old, locator: .init(totalProgression: 0.5), createdAt: Date(timeIntervalSince1970: 30)))
        try await a.save(MetadataOverride(bookKey: old, title: "Old title", updatedAt: Date(timeIntervalSince1970: 30)))
        try await a.append(session("a"))
        try await a.pushPending()
        let paths = ["progress/book", "markers/book", "metadata/book", "stats/book/a"]
        var originals: [String: Data] = [:]
        for path in paths { originals[path] = try await f.mock.readFile(at: "/.liliree/\(path).json") }
        var recent = session("a", start: 50); recent.bookKey = new
        try await a.append(recent)
        try await a.relink(new, continuing: old)
        #expect(try await a.progress(for: new)?.updatedAt == Date(timeIntervalSince1970: 30))
        #expect(try await a.marker(for: new)?.bookKey == new)
        #expect(try await a.metadataOverride(for: new)?.title == "Old title")
        #expect(try await a.sessions(for: new).count == 2)
        #expect(try await a.sessions(for: new).allSatisfy { $0.bookKey == new })
        let pending = await a.records["new"]?.pending
        let linkPending = await a.shared.links?["new"]?.pending
        try await a.relink(new, continuing: old)
        #expect(await a.records["new"]?.pending == pending)
        #expect(await a.shared.links?["new"]?.pending == linkPending)
        try await a.pushPending()
        for path in paths { #expect(try await f.mock.readFile(at: "/.liliree/\(path).json") == originals[path]) }
        let restarted = try f.engine("a")
        #expect(try await restarted.sessions(for: new).count == 2)
        let b = try f.engine("b")
        try await b.pullOnLaunch()
        #expect(try await b.sessions(for: new).count == 2)
        #expect(try await b.progress(for: new)?.percent == 0.5)
        await f.storage.resetCounts()
        try await b.relink(new, continuing: old)
        try await b.pushPending()
        #expect(await f.storage.writes.isEmpty)
    }

    @Test func newerDestinationAndRemovalWinAndLinksHandleCycles() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        let old = BookKey(rawValue: "book"), new = BookKey(rawValue: "new")
        try await a.save(position(time: 20))
        try await a.save(position(key: "new", percent: 0.9, time: 30))
        try await a.removeMarker(for: old)
        let removed = await a.shared.markers["book"]?.value?.value.removedAt
        try await a.relink(new, continuing: old)
        #expect(try await a.progress(for: new)?.percent == 0.9)
        #expect(await a.shared.markers["new"]?.value?.value.removedAt == removed)
        try await a.relink(old, continuing: new)
        #expect(await a.linkedKeys("book") == ["book", "new"])
        try await a.pushPending()
    }

    @Test(arguments: ["progress", "marker", "removal", "metadata", "sessions"])
    func hasDataForEveryKindLocallyAndOnServer(_ kind: String) async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a"), key = BookKey(rawValue: "book")
        switch kind {
        case "progress": try await a.save(position())
        case "marker": try await a.save(StopMarker(bookKey: key, locator: .init(totalProgression: 0), createdAt: .now))
        case "removal": try await a.removeMarker(for: key)
        case "metadata": try await a.save(MetadataOverride(bookKey: key, title: "Title", updatedAt: .now))
        default: try await a.append(session("a"))
        }
        #expect(try await a.hasSyncedData(for: key))
        try await a.pushPending()
        let b = try f.engine("b")
        try await b.pullOnLaunch()
        #expect(try await b.hasSyncedData(for: key))
    }

    @Test func emptyRegisteredKeyIsEmptyAfterCompleteLaunchAndUnknownIsConservative() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a"), key = BookKey(rawValue: "empty")
        try await a.register([.init(key: key, fileName: "Empty.epub")])
        #expect(try await a.hasSyncedData(for: key))
        try await a.pullOnLaunch()
        #expect(try await !a.hasSyncedData(for: key))
        await f.mock.addFolder("/.liliree/stats")
        try await a.pullOnLaunch()
        #expect(try await !a.hasSyncedData(for: key))
        #expect(try await a.sessions(for: key).isEmpty)
        #expect(try await !a.hasSyncedData(for: key))
        await f.mock.setFailure(.offline)
        try await a.pullOnLaunch()
        #expect(try await a.hasSyncedData(for: key))
    }

    @Test func racingLinksMergeAsSetUnion() async throws {
        let f = try Fixture(); defer { f.clean() }
        let a = try f.engine("a")
        try await a.relink(.init(rawValue: "new"), continuing: .init(rawValue: "one"))
        let remote = SyncEnvelope(value: BookLinks(previousKeys: [.init(rawValue: "two")]))
        await f.mock.changeFileBeforeNextWrite(at: "/.liliree/links/new.json", to: try SyncJSON.encode(remote))
        try await a.pushPending()
        let result = try SyncJSON.decode(SyncEnvelope<BookLinks>.self, from: await f.mock.readFile(at: "/.liliree/links/new.json"))
        #expect(result.value.previousKeys.map(\.rawValue) == ["one", "two"])
    }
}
