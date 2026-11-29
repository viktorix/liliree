import Core
import CoreMocks
import Foundation
import Testing
@testable import LibraryUI

@Suite struct RemoteCoversTests {
    let folder = URL.temporaryDirectory.appending(path: "RemoteCoversTests-\(UUID().uuidString)")
    let epub = CloudItem(path: "/Books/A Small Sample Book.epub", isFolder: false, fileID: "101", etag: "a")

    @Test func fetchesOnceAndCachesOnDisk() async throws {
        let cloud = MockCloudFileService()
        let covers = RemoteCovers(cloud: cloud, folder: folder)
        let url = try #require(await covers.cover(for: epub))
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(await covers.cover(for: epub) == url)
        // A new loader (next launch) reads the same cache.
        #expect(await RemoteCovers(cloud: cloud, folder: folder).cover(for: epub) == url)
        #expect(await cloud.coverFetchCount == 1)
    }

    @Test func renamedFileKeepsItsCoverButChangedFileGetsANewOne() async throws {
        let cloud = MockCloudFileService()
        let covers = RemoteCovers(cloud: cloud, folder: folder)
        let original = try #require(await covers.cover(for: epub))

        var moved = epub
        moved.path = "/Books/Elsewhere.epub"
        #expect(await covers.cover(for: moved) == original, "Keyed by file ID, not path")
        #expect(await cloud.coverFetchCount == 1)

        var changed = epub
        changed.etag = "b"
        let updated = try #require(await covers.cover(for: changed))
        #expect(updated != original)
        #expect(await cloud.coverFetchCount == 2)
    }

    @Test func noCoverIsCachedToo() async {
        let cloud = MockCloudFileService()
        await cloud.setCover(nil, for: epub.path)
        let covers = RemoteCovers(cloud: cloud, folder: folder)
        #expect(await covers.cover(for: epub) == nil)
        #expect(await covers.cover(for: epub) == nil)
        #expect(await cloud.coverFetchCount == 1)
    }

    @Test func offlineKeepsPlaceholderAndPausesFetches() async throws {
        let cloud = MockCloudFileService()
        await cloud.setFailure(.offline)
        let covers = RemoteCovers(cloud: cloud, folder: folder, offlinePause: .seconds(60))
        #expect(await covers.cover(for: epub) == nil)
        var other = epub
        other.fileID = "102"
        #expect(await covers.cover(for: other) == nil)
        #expect(await cloud.coverFetchCount == 1, "No fetch while paused")

        await cloud.setFailure(nil)
        let retry = RemoteCovers(cloud: cloud, folder: folder, offlinePause: .zero)
        #expect(await retry.cover(for: epub) != nil, "Offline isn't cached as 'no cover'")
    }

    @Test func limitsConcurrentFetches() async {
        let cloud = SlowCoverService()
        let covers = RemoteCovers(cloud: cloud, folder: folder, maxConcurrentFetches: 4)
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<40 {
                group.addTask {
                    _ = await covers.cover(for: CloudItem(path: "/b\(index).epub", isFolder: false, fileID: "\(index)", etag: "e"))
                }
            }
        }
        #expect(await cloud.fetches == 40)
        #expect(await cloud.maxRunning == 4)
    }

    @Test func cancelledRequestsDontFetch() async throws {
        let cloud = SlowCoverService(delay: .milliseconds(200))
        let covers = RemoteCovers(cloud: cloud, folder: folder, maxConcurrentFetches: 2)
        let tasks = (0..<20).map { index in
            Task { await covers.cover(for: CloudItem(path: "/b\(index).epub", isFolder: false, fileID: "\(index)", etag: "e")) }
        }
        try await Task.sleep(for: .milliseconds(50))
        tasks.forEach { $0.cancel() } // The cells scrolled off-screen.
        for task in tasks { _ = await task.value }
        #expect(await cloud.fetches <= 2, "Only the fetches already running started")

        // Slots were released: a new request still goes through.
        #expect(await covers.cover(for: CloudItem(path: "/new.epub", isFolder: false, fileID: "new", etag: "e")) != nil)
    }

    @Test func pruneDeletesCoversNoLongerInTheLibrary() async throws {
        let cloud = MockCloudFileService()
        let covers = RemoteCovers(cloud: cloud, folder: folder)
        let pdf = CloudItem(path: "/Books/A Small Sample PDF.pdf", isFolder: false, fileID: "102", etag: "a")
        let epubCover = try #require(await covers.cover(for: epub))
        let pdfCover = try #require(await covers.cover(for: pdf))
        await covers.prune(keeping: [pdf])
        #expect(!FileManager.default.fileExists(atPath: epubCover.path))
        #expect(FileManager.default.fileExists(atPath: pdfCover.path))
    }
}

@MainActor
@Suite struct LibraryStoreCoverTests {
    let root = URL.temporaryDirectory.appending(path: "LibraryStoreCoverTests-\(UUID().uuidString)")

    @Test func serverBooksUseRemoteCoversUntilTheirFileHasOne() async throws {
        let store = LibraryStore(cloud: MockCloudFileService(), directory: LibraryDirectory(root: root)) { _, _ in
            BookDetails(coverImageData: Data([0xFF, 0xD8]))
        }
        await store.addFolder("/Books")
        let book = try #require(store.books.first { $0.format == .epub })
        let item = try #require(store.remoteCoverItem(for: book))
        #expect(item.path == book.source.path)
        #expect(item.fileID == "101")
        #expect(item.etag != nil)

        let ready = try await store.prepareForReading(book)
        #expect(store.remoteCoverItem(for: ready) == nil, "The downloaded file's cover replaces it")
    }

    @Test func localBooksDontFetchCovers() async throws {
        let store = LibraryStore(cloud: MockCloudFileService(), directory: LibraryDirectory(root: root)) { _, _ in nil }
        let book = try await store.importFile(at: SampleBooks.epubURL)
        #expect(store.remoteCoverItem(for: book) == nil)
    }
}

/// Returns a tiny cover after a delay and records how many fetches ran at once.
private actor SlowCoverService: CloudFileService {
    let delay: Duration
    private(set) var fetches = 0
    private(set) var maxRunning = 0
    private var running = 0

    init(delay: Duration = .milliseconds(20)) { self.delay = delay }

    func fetchCover(for item: CloudItem, maxPixelSize: Int) async throws -> Data? {
        fetches += 1
        running += 1
        maxRunning = max(maxRunning, running)
        defer { running -= 1 }
        try await Task.sleep(for: delay)
        return Data([0x89, 0x50])
    }

    func listFolder(at path: String) async throws -> [CloudItem] { [] }
    func download(_ path: String, to destination: URL, progress: (@Sendable (Double) -> Void)?) async throws {}
    func readFile(at path: String) async throws -> Data { Data() }
    func writeFile(_ data: Data, to path: String) async throws {}
    func deleteItem(at path: String) async throws {}
}
