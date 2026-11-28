import Core
import CoreMocks
import Foundation
import Testing
@testable import LibraryUI

@MainActor
@Suite struct LibraryStoreTests {
    let root = URL.temporaryDirectory.appending(path: "LibraryStoreTests-\(UUID().uuidString)")
    var directory: LibraryDirectory { LibraryDirectory(root: root) }

    func makeStore(cloud: MockCloudFileService = MockCloudFileService(), inspector: BookInspector? = nil) -> LibraryStore {
        LibraryStore(cloud: cloud, directory: directory, inspector: inspector ?? { _, _ in
            BookDetails(title: "Inspected", author: "An Author", epubIdentifier: "urn:x", coverImageData: Data([0xFF, 0xD8]))
        })
    }

    @Test func listsOnlyBooksInLibraryFolders() async {
        let store = makeStore()
        await store.addFolder("/Books")
        #expect(store.folders == ["/Books"])
        #expect(store.books.map(\.fileName) == ["A Small Sample Book.epub", "A Small Sample PDF.pdf"])
        #expect(store.books.map(\.title) == ["A Small Sample Book", "A Small Sample PDF"])
        #expect(store.books.allSatisfy { !$0.isDownloaded && $0.key == nil })
    }

    @Test func listsSubfoldersButSkipsHiddenAndEncryptedOnes() async {
        let cloud = MockCloudFileService()
        await cloud.addFile("/Books/Author/Nested.epub", data: Data("n".utf8))
        await cloud.addFile("/Books/.liliree/progress/x.epub", data: Data("x".utf8))
        await cloud.addFolder("/Books/Secret", isEndToEndEncrypted: true)
        let store = makeStore(cloud: cloud)
        await store.addFolder("/Books")
        #expect(store.books.map(\.source.path).contains("/Books/Author/Nested.epub"))
        #expect(!store.books.contains { $0.source.path.contains(".liliree") })
        #expect(store.folderErrors.isEmpty)
    }

    @Test func encryptedLibraryFolderReportsError() async {
        let store = makeStore()
        await store.addFolder("/Private")
        #expect(store.books.isEmpty)
        #expect(store.folderErrors["/Private"] == CloudError.endToEndEncrypted(path: "/Private").errorDescription)
    }

    @Test func offlineRefreshKeepsLibraryWithoutError() async {
        let cloud = MockCloudFileService()
        let store = makeStore(cloud: cloud)
        await store.addFolder("/Books")
        await cloud.setFailure(.offline)
        await store.refresh()
        #expect(store.books.count == 2)
        #expect(store.folderErrors.isEmpty)
    }

    @Test func downloadOnOpenHashesAndDescribesBook() async throws {
        let store = makeStore()
        await store.addFolder("/Books")
        let book = try #require(store.books.first { $0.format == .epub })
        let ready = try await store.prepareForReading(book)
        #expect(ready.isDownloaded)
        #expect(ready.key == (try BookKey(fileAt: SampleBooks.epubURL)))
        #expect(ready.title == "Inspected")
        #expect(ready.author == "An Author")
        #expect(ready.epubIdentifier == "urn:x")
        #expect(ready.coverURL != nil)
        #expect(store.books.first { $0.id == book.id } == ready)
        #expect(store.downloadProgress.isEmpty)
    }

    @Test func offlineDownloadExplainsWhy() async throws {
        let cloud = MockCloudFileService()
        let store = makeStore(cloud: cloud)
        await store.addFolder("/Books")
        await cloud.setFailure(.offline)
        let book = try #require(store.books.first)
        await #expect(throws: LibraryError.downloadFailed(.offline)) { try await store.prepareForReading(book) }
    }

    @Test func removeDownloadKeepsBook() async throws {
        let store = makeStore()
        await store.addFolder("/Books")
        let ready = try await store.prepareForReading(try #require(store.books.first))
        let file = try #require(ready.localFileURL)
        store.removeDownload(ready)
        let after = try #require(store.books.first { $0.id == ready.id })
        #expect(!after.isDownloaded)
        #expect(after.key == ready.key)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func movedFileKeepsItsStateByFileID() async throws {
        let cloud = MockCloudFileService()
        let store = makeStore(cloud: cloud)
        await store.addFolder("/Books")
        let ready = try await store.prepareForReading(try #require(store.books.first { $0.nextcloudFileID == "101" }))
        let data = try await cloud.readFile(at: "/Books/A Small Sample Book.epub")
        try await cloud.deleteItem(at: "/Books/A Small Sample Book.epub")
        await cloud.addFile("/Books/Renamed/Moved.epub", data: data, fileID: "101")
        await store.refresh()
        let moved = try #require(store.books.first { $0.id == ready.id })
        #expect(moved.source.path == "/Books/Renamed/Moved.epub")
        #expect(moved.key == ready.key)
        #expect(moved.title == "Inspected")
    }

    @Test func fileRemovedFromServerLeavesLibrary() async throws {
        let cloud = MockCloudFileService()
        let store = makeStore(cloud: cloud)
        await store.addFolder("/Books")
        try await cloud.deleteItem(at: "/Books/A Small Sample PDF.pdf")
        await store.refresh()
        #expect(store.books.map(\.fileName) == ["A Small Sample Book.epub"])
    }

    @Test func removingFolderRemovesItsBooks() async {
        let store = makeStore()
        await store.addFolder("/Books")
        store.removeFolder("/Books")
        #expect(store.folders.isEmpty)
        #expect(store.books.isEmpty)
    }

    @Test func libraryIsSavedAndRestored() async throws {
        let store = makeStore()
        await store.addFolder("/Books")
        let ready = try await store.prepareForReading(try #require(store.books.first))
        let restored = makeStore()
        #expect(restored.folders == ["/Books"])
        #expect(restored.books.count == 2)
        let book = try #require(restored.books.first { $0.id == ready.id })
        #expect(book.localFileURL == ready.localFileURL)
        #expect(book.coverURL == ready.coverURL)
        #expect(book.key == ready.key)
    }

    @Test func importsFileOpenedFromAnotherApp() async throws {
        let store = makeStore()
        let book = try await store.importFile(at: SampleBooks.pdfURL)
        #expect(book.source.provider == .local)
        #expect(book.isDownloaded)
        #expect(book.key == (try BookKey(fileAt: SampleBooks.pdfURL)))
        #expect(store.books == [book])
        #expect(FileManager.default.fileExists(atPath: SampleBooks.pdfURL.path), "The original stays put")

        let again = try await store.importFile(at: SampleBooks.pdfURL)
        #expect(again.id == book.id, "Opening the same file twice doesn't duplicate it")
        #expect(store.books.count == 1)

        store.deleteLocalBook(book)
        #expect(store.books.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: try #require(book.localFileURL).path))
    }

    @Test func importReusesServerBookWithSameContents() async throws {
        let store = makeStore()
        await store.addFolder("/Books")
        let ready = try await store.prepareForReading(try #require(store.books.first { $0.format == .pdf }))
        store.removeDownload(ready)
        let imported = try await store.importFile(at: SampleBooks.pdfURL)
        #expect(imported.id == ready.id)
        #expect(imported.isDownloaded)
        #expect(store.books.count == 2)
    }

    @Test func rejectsUnsupportedFiles() async {
        let store = makeStore()
        let url = root.appending(path: "notes.txt")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? Data("x".utf8).write(to: url)
        await #expect(throws: LibraryError.unsupportedFile) { try await store.importFile(at: url) }
    }

    @Test func libraryViewBuilds() {
        _ = LibraryView(store: makeStore()) { _ in }.body
    }
}
