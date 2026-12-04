import Core
import CoreMocks
import Foundation
import Testing

@Suite struct SyncSafetyTests {
    @Test func conditionalWritesProtectVersionsAndCreation() async throws {
        let storage = MockCloudFileService(includeSampleLibrary: false)
        let path = "/sync/test.json"
        let first = Data("first".utf8), second = Data("second".utf8)
        let etag = try #require(try await storage.writeFile(first, to: path, condition: .ifAbsent))
        let read = try await storage.readVersionedFile(at: path)
        #expect(read == VersionedData(data: first, etag: etag))
        let next = try #require(try await storage.writeFile(second, to: path, condition: .ifMatch(etag)))
        #expect(next != etag)
        await #expect(throws: CloudError.preconditionFailed(path: path)) {
            try await storage.writeFile(first, to: path, condition: .ifMatch(etag))
        }
        await #expect(throws: CloudError.preconditionFailed(path: path)) {
            try await storage.writeFile(first, to: path, condition: .ifAbsent)
        }
        #expect(try await storage.readFile(at: path) == second)
        await storage.changeFileBeforeNextWrite(at: path, to: first)
        await #expect(throws: CloudError.preconditionFailed(path: path)) {
            try await storage.writeFile(second, to: path, condition: .ifMatch(next))
        }
        #expect(try await storage.readFile(at: path) == first)
        try await storage.deleteItem(at: path)
        await #expect(throws: CloudError.preconditionFailed(path: path)) {
            try await storage.writeFile(second, to: path, condition: .ifMatch(next))
        }
        _ = try await storage.writeFile(first, to: path, condition: .ifAbsent)
        try await storage.writeFile(first, to: path)
        #expect(try await storage.readVersionedFile(at: path).etag != next)
        let listed = try #require(try await storage.listFolder(at: "/sync").first)
        #expect(try await storage.readVersionedFile(at: path).etag == listed.etag)
    }

    @Test func legacyProviderNeverSilentlyDropsProtection() async throws {
        let storage = LegacyStorage()
        let bytes = Data("value".utf8)
        #expect(try await storage.writeFile(bytes, to: "/file", condition: .always) == nil)
        #expect(try await storage.readVersionedFile(at: "/file") == VersionedData(data: bytes))
        for condition in [WriteCondition.ifAbsent, .ifMatch("etag")] {
            await #expect(throws: CloudError.conditionalWriteUnsupported) {
                try await storage.writeFile(Data(), to: "/file", condition: condition)
            }
        }
        #expect(await storage.writes == 1)
        #expect(try await storage.readFile(at: "/file") == bytes)
    }

    @Test func timestampsRoundTripAndMissingDatesSortOldest() throws {
        let date = Date(timeIntervalSinceReferenceDate: -1_000_000_000)
        let library = SyncedLibrary(folders: ["/Books"], updatedAt: date)
        let settings = SyncedReaderSettings(theme: .dark, updatedAt: date)
        #expect(try JSONDecoder().decode(SyncedLibrary.self, from: JSONEncoder().encode(library)) == library)
        #expect(try JSONDecoder().decode(SyncedReaderSettings.self, from: JSONEncoder().encode(settings)) == settings)
        let undatedLibrary = try JSONDecoder().decode(SyncedLibrary.self, from: Data(#"{"schemaVersion":1,"folders":[]}"#.utf8))
        let undatedSettings = try JSONDecoder().decode(SyncedReaderSettings.self, from: Data(#"{"schemaVersion":1}"#.utf8))
        #expect(undatedLibrary.updatedAt == nil)
        #expect(undatedSettings.updatedAt == nil)
        #expect(library.schemaVersion == 1 && settings.schemaVersion == 1)
        #expect(library.isNewer(than: undatedLibrary))
        #expect(settings.isNewer(than: undatedSettings))
        #expect(!undatedLibrary.isNewer(than: library))
        #expect(!undatedSettings.isNewer(than: settings))
        #expect(!undatedLibrary.isNewer(than: undatedLibrary))
        #expect(!undatedSettings.isNewer(than: undatedSettings))
        #expect(!library.isNewer(than: library))
        #expect(!settings.isNewer(than: settings))
    }

    @Test func candidateStrengthThenRecencyWithNoSelfOrEmptyMatches() async throws {
        let target = BookIdentity(key: key("new"), nextcloudFileID: "id", epubIdentifier: "isbn", fileName: "Book.epub")
        let identities = [target,
            BookIdentity(key: key("file-id"), nextcloudFileID: "id", fileName: "renamed.epub"),
            BookIdentity(key: key("epub-old"), epubIdentifier: "isbn", fileName: "Other.epub"),
            BookIdentity(key: key("epub-new"), epubIdentifier: "isbn", fileName: "Other.epub"),
            BookIdentity(key: key("name"), fileName: "Book.epub"),
            BookIdentity(key: key("no-data"), epubIdentifier: "isbn", fileName: "Book.epub"),
            BookIdentity(key: nil, fileName: "Book.epub")]
        let sync = MockProgressSyncService(localProgress: [
            key("new"): progress("new", 100), key("file-id"): progress("file-id", 1),
            key("epub-old"): progress("epub-old", 2), key("name"): progress("name", 50)
        ], remoteProgress: [key("epub-new"): progress("epub-new", 3)], identities: identities)
        try await sync.register(identities)
        try await sync.register(identities)
        let candidates = try await sync.relinkCandidates(for: target)
        #expect(candidates.map(\.previousKey) == [key("file-id"), key("epub-new"), key("epub-old"), key("name")])
        #expect(candidates.map(\.match) == [.nextcloudFileID, .epubIdentifier, .epubIdentifier, .fileName])
        #expect(candidates.map(\.fileName) == ["renamed.epub", "Other.epub", "Other.epub", "Book.epub"])
        #expect(candidates[1].progress?.updatedAt == progress("epub-new", 3).updatedAt)
        try await sync.register([.init(key: key("empty"), nextcloudFileID: "", epubIdentifier: "", fileName: "")])
        try await sync.save(progress("empty", 200))
        #expect(try await sync.relinkCandidates(for: .init(key: nil, nextcloudFileID: "", epubIdentifier: "", fileName: "")).isEmpty)
    }

    @Test func relinkCopiesNewerDataAndSessionsWithoutChangingPreviousKey() async throws {
        let sync = MockProgressSyncService(localProgress: [key("old"): progress("old", 20), key("new"): progress("new", 10)])
        let oldMarker = StopMarker(bookKey: key("old"), locator: .init(totalProgression: 0.4), createdAt: Date(timeIntervalSinceReferenceDate: 20))
        let oldMetadata = MetadataOverride(bookKey: key("old"), title: "Old title", updatedAt: Date(timeIntervalSinceReferenceDate: 20))
        let newMetadata = MetadataOverride(bookKey: key("new"), title: "New title", updatedAt: Date(timeIntervalSinceReferenceDate: 30))
        let session = ReadingSession(bookKey: key("old"), deviceID: "tablet", startedAt: .now, activeDuration: 60,
                                     pagesRead: 2, startLocator: .init(totalProgression: 0.1), endLocator: .init(totalProgression: 0.2))
        try await sync.save(oldMarker)
        try await sync.save(oldMetadata)
        try await sync.save(newMetadata)
        try await sync.append(session)
        try await sync.relink(key("new"), continuing: key("old"))
        try await sync.relink(key("new"), continuing: key("old"))
        try await sync.flush()
        var copiedProgress = progress("old", 20)
        copiedProgress.bookKey = key("new")
        #expect(try await sync.progress(for: key("new")) == copiedProgress)
        #expect(try await sync.marker(for: key("new"))?.bookKey == key("new"))
        #expect(try await sync.metadataOverride(for: key("new")) == newMetadata)
        var copiedSession = session
        copiedSession.bookKey = key("new")
        #expect(try await sync.sessions(for: key("new")) == [copiedSession])
        #expect(try await sync.progress(for: key("old")) == progress("old", 20))
        #expect(try await sync.marker(for: key("old")) == oldMarker)
        #expect(try await sync.metadataOverride(for: key("old")) == oldMetadata)
        #expect(try await sync.sessions(for: key("old")) == [session])
        try await sync.removeMarker(for: key("new"))
        try await sync.relink(key("new"), continuing: key("old"))
        #expect(try await sync.marker(for: key("new")) == nil)
        try await sync.removeMarker(for: key("old"))
        try await sync.relink(key("third"), continuing: key("old"))
        #expect(try await sync.marker(for: key("third")) == nil)
        #expect(try await sync.metadataOverride(for: key("third"))?.title == oldMetadata.title)
        try await sync.relink(key("old"), continuing: key("old"))
        #expect(try await sync.sessions(for: key("old")) == [session])
    }

    @Test func relinkKeepsNewerDestinationAndPreviewOffersBothFlows() async throws {
        let sync = MockProgressSyncService(localProgress: [key("old"): progress("old", 1), key("new"): progress("new", 2)])
        try await sync.relink(key("new"), continuing: key("old"))
        #expect(try await sync.progress(for: key("new")) == progress("new", 2))
        let book = try #require(SampleBooks.downloaded.first)
        let preview = MockProgressSyncService.relinkPreview()
        let candidates = try await preview.relinkCandidates(for: book.identity)
        #expect(candidates.map(\.match) == [.epubIdentifier, .fileName])
        #expect(candidates.map(\.fileName) == ["Earlier edition.epub", book.fileName])
        #expect(try await !preview.hasSyncedData(for: #require(book.key)))
    }

    @Test func hasSyncedDataDetectsEveryKindAndExcludesIdentityOnly() async throws {
        let sync: any ProgressSyncService = MockProgressSyncService(
            localProgress: [key("local"): progress("local", 1)],
            remoteProgress: [key("remote"): progress("remote", 2)]
        )
        #expect(try await !sync.hasSyncedData(for: key("empty")))
        try await sync.register([.init(key: key("identity-only"), fileName: "Book.epub")])
        #expect(try await !sync.hasSyncedData(for: key("identity-only")))
        try await sync.save(StopMarker(bookKey: key("marker"), locator: .init(totalProgression: 0.4), createdAt: .now))
        try await sync.removeMarker(for: key("removal"))
        #expect(try await sync.marker(for: key("removal")) == nil)
        try await sync.save(MetadataOverride(bookKey: key("metadata"), title: "Title", updatedAt: .now))
        try await sync.append(ReadingSession(bookKey: key("sessions"), deviceID: "phone", startedAt: .now,
                                            activeDuration: 60, pagesRead: 2,
                                            startLocator: .init(totalProgression: 0.1), endLocator: .init(totalProgression: 0.2)))
        for value in ["local", "remote", "marker", "removal", "metadata", "sessions"] {
            #expect(try await sync.hasSyncedData(for: key(value)))
        }
    }

    @Test func ambiguousRelinkPreviewOffersTwoEPUBMatchesWithFileNames() async throws {
        let book = try #require(SampleBooks.downloaded.first)
        let preview = MockProgressSyncService.ambiguousRelinkPreview()
        let candidates = try await preview.relinkCandidates(for: book.identity)
        #expect(candidates.map(\.match) == [.epubIdentifier, .epubIdentifier])
        #expect(candidates.map(\.fileName) == ["Earlier edition.epub", book.fileName])
        #expect(candidates.map { $0.progress?.percent } == [0.42, 0.2])
        #expect(try await !preview.hasSyncedData(for: #require(book.key)))
    }

    private func key(_ value: String) -> BookKey { BookKey(rawValue: value) }
    private func progress(_ value: String, _ time: TimeInterval) -> ReadingProgress {
        .init(bookKey: key(value), locator: .init(totalProgression: 0.42), percent: 0.42,
              updatedAt: Date(timeIntervalSinceReferenceDate: time), deviceName: "Phone")
    }
}

private actor LegacyStorage: CloudFileService {
    private var data = Data()
    private(set) var writes = 0
    func readFile(at path: String) async throws -> Data { data }
    func writeFile(_ data: Data, to path: String) async throws { self.data = data; writes += 1 }
    func listFolder(at path: String) async throws -> [CloudItem] { [] }
    func download(_ path: String, to destination: URL, progress: (@Sendable (Double) -> Void)?) async throws {}
    func deleteItem(at path: String) async throws {}
}
