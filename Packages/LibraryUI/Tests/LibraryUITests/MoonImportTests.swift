import Core
import CoreMocks
import Foundation
import Synchronization
import Testing
@testable import LibraryUI

/// The Moon+ import screen's logic: sections, default selection, what Import sends, and results.
@MainActor
@Suite struct MoonImportTests {
    static let folder = "/Apps/.Moon+/Cache"
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    let fresh = Book(key: BookKey(rawValue: "aa"), source: .init(provider: .nextcloud, path: "/Books/Fresh.epub"), format: .epub, title: "Fresh")
    let read = Book(key: BookKey(rawValue: "bb"), source: .init(provider: .nextcloud, path: "/Books/Read.epub"), format: .epub, title: "Read")
    let older = Book(key: BookKey(rawValue: "cc"), source: .init(provider: .nextcloud, path: "/Books/Older.epub"), format: .epub, title: "Older")
    let remote = Book(source: .init(provider: .nextcloud, path: "/Books/Remote.epub"), format: .epub, title: "Remote")

    var entries: [ImportedProgress] {
        [
            ImportedProgress(fileName: "Fresh.epub", percent: 0.42, updatedAt: Self.now),
            ImportedProgress(fileName: "Read.epub", percent: 0.3, updatedAt: Self.now.addingTimeInterval(-3_600)),
            ImportedProgress(fileName: "Older.epub", percent: 0.7, updatedAt: Self.now),
            ImportedProgress(fileName: "Remote.epub", percent: 0.5),
            ImportedProgress(fileName: "Missing.epub", percent: 0.1),
        ]
    }

    func progress(_ book: Book, _ percent: Double, at date: Date) -> ReadingProgress {
        ReadingProgress(bookKey: book.key!, locator: BookLocator(totalProgression: percent), percent: percent, updatedAt: date, deviceName: "iPhone")
    }

    /// Liliree is newer for "Read" and older for "Older".
    func sync() -> MockProgressSyncService {
        MockProgressSyncService(localProgress: [
            read.key!: progress(read, 0.58, at: Self.now),
            older.key!: progress(older, 0.2, at: Self.now.addingTimeInterval(-86_400)),
        ])
    }

    func model(importer: (any ProgressImporter)? = nil, sync: MockProgressSyncService? = nil) -> (MoonImportModel, MockProgressSyncService) {
        let sync = sync ?? self.sync()
        let importer = importer ?? MockProgressImporter(sourceFolder: Self.folder, entries: entries, sync: sync)
        let books = [fresh, read, older, remote]
        return (MoonImportModel(importer: importer, books: { books }, sync: sync), sync)
    }

    func loaded(importer: (any ProgressImporter)? = nil) async -> (MoonImportModel, MockProgressSyncService) {
        let (model, sync) = model(importer: importer)
        model.start()
        await model.waitForLoad()
        return (model, sync)
    }

    func loaded(entries: [ImportedProgress], library: FakeLibrary) async -> MoonImportModel {
        await loaded(importer: MockProgressImporter(sourceFolder: Self.folder, entries: entries, sync: sync()), library: library)
    }

    func loaded(importer: any ProgressImporter, library: FakeLibrary) async -> MoonImportModel {
        let model = MoonImportModel(importer: importer, library: library.operations, sync: sync())
        model.start()
        await model.waitForLoad()
        return model
    }

    /// The book once downloaded: it has a key.
    static func withKey(_ book: Book) -> Book {
        var book = book
        book.key = BookKey(rawValue: "key-\(book.title)")
        return book
    }

    func match(_ book: Book, in model: MoonImportModel) -> ImportPreview.Match {
        model.preview!.matches.first { $0.book.id == book.id }!
    }

    // MARK: Finding the folder

    @Test func foundFolderLoadsThePreview() async {
        let (model, _) = await loaded()
        #expect(model.folder == .found(Self.folder))
        #expect(!model.isLoading)
        #expect(model.errorMessage == nil)
        #expect(model.preview?.unmatched.map(\.fileName) == ["Missing.epub"])
        #expect(model.localPercent(of: match(read, in: model)) == 0.58)
        #expect(model.localPercent(of: match(fresh, in: model)) == nil)
    }

    @Test func missingFolderAsksForOneAndAChosenFolderPreviews() async {
        let sync = sync()
        let (model, _) = model(importer: MockProgressImporter(sourceFolder: nil, entries: entries, sync: sync), sync: sync)
        model.start()
        await model.waitForLoad()
        #expect(model.folder == .notFound)
        #expect(model.preview == nil)

        model.choose(folder: "/Picked/.Moon+")
        await model.waitForLoad()
        #expect(model.folder == .found("/Picked/.Moon+"))
        #expect(model.preview != nil)
    }

    @Test func anErrorKeepsThePreviewOnScreenAndTryAgainRecovers() async {
        let importer = FlakyImporter(base: MockProgressImporter(sourceFolder: Self.folder, entries: entries, sync: sync()))
        let (model, _) = await loaded(importer: importer)
        #expect(model.preview != nil)

        importer.fails.withLock { $0 = true }
        model.retry()
        await model.waitForLoad()
        #expect(model.errorMessage == CloudError.offline.errorDescription)
        #expect(model.preview != nil)

        importer.fails.withLock { $0 = false }
        model.retry()
        await model.waitForLoad()
        #expect(model.errorMessage == nil)
        #expect(model.preview != nil)
    }

    @Test func cancellingStopsTheLoad() async {
        let importer = FlakyImporter(base: MockProgressImporter(sourceFolder: Self.folder, entries: entries, sync: sync()), delay: .seconds(5))
        let (model, _) = model(importer: importer)
        model.start()
        model.cancel()
        await model.waitForLoad()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(!model.isLoading)
        #expect(model.preview == nil)
        #expect(model.errorMessage == nil)
    }

    // MARK: Sections and selection

    @Test func sectionsAndDefaultSelection() async {
        let (model, _) = await loaded()
        #expect(model.rows(in: .ready).map(\.book.id) == [fresh.id, older.id])
        #expect(model.rows(in: .alreadyRead).map(\.book.id) == [read.id])
        #expect(model.rows(in: .needsDownload).map(\.book.id) == [remote.id])
        #expect(model.selected == [fresh.id, older.id])
        #expect(model.selectedCount == 2)
        #expect(model.canImport)
    }

    @Test func booksWithoutAKeyCantBeSelected() async {
        let (model, _) = await loaded()
        let remoteMatch = match(remote, in: model)
        #expect(!model.canSelect(remoteMatch))
        model.toggle(remoteMatch)
        #expect(!model.isSelected(remoteMatch))
        #expect(model.selections.allSatisfy { $0.match.book.key != nil })
    }

    @Test func importIsDisabledWithNothingSelected() async {
        let (model, _) = await loaded()
        model.toggle(match(fresh, in: model))
        model.toggle(match(older, in: model))
        #expect(model.selectedCount == 0)
        #expect(!model.canImport)
    }

    @Test func overwriteOnlyForChosenAlreadyReadRows() async {
        let (model, _) = await loaded()
        #expect(model.selections.allSatisfy { !$0.overwriteNewerLocal })

        model.toggle(match(read, in: model))
        let overwriting = model.selections.filter(\.overwriteNewerLocal).map(\.match.book.id)
        #expect(overwriting == [read.id])
        #expect(model.selections.count == 3)
        #expect(model.selections.allSatisfy { $0.sourceName == "Moon+ Reader" })
    }

    @Test func confirmationOnlyWhenAnOverwriteIsSelected() async {
        let (model, _) = await loaded()
        #expect(!model.needsConfirmation)
        model.toggle(match(read, in: model))
        #expect(model.needsConfirmation)
        #expect(model.overwriteCount == 1)
        model.toggle(match(fresh, in: model))
        model.toggle(match(older, in: model))
        #expect(model.needsConfirmation)
        model.toggle(match(read, in: model))
        #expect(!model.needsConfirmation)
    }

    @Test func overwriteQuestionIsInflected() async {
        let (model, _) = await loaded()
        model.toggle(match(read, in: model))
        #expect(model.overwriteQuestion == "Replace your Liliree position in 1 book?")

        // Liliree is newer for both "Read" and "Older".
        let sync = MockProgressSyncService(localProgress: [
            read.key!: progress(read, 0.58, at: Self.now),
            older.key!: progress(older, 0.9, at: Self.now.addingTimeInterval(3_600)),
        ])
        let (both, _) = self.model(importer: MockProgressImporter(sourceFolder: Self.folder, entries: entries, sync: sync), sync: sync)
        both.start()
        await both.waitForLoad()
        both.toggle(match(read, in: both))
        both.toggle(match(older, in: both))
        #expect(both.overwriteCount == 2)
        #expect(both.overwriteQuestion == "Replace your Liliree position in 2 books?")
    }

    @Test func noReturnedStringKeepsInflectionMarkup() async {
        let importer = MockProgressImporter(sourceFolder: Self.folder, entries: entries, unreadable: 1, sync: sync())
        let (model, _) = await loaded(importer: importer)
        model.toggle(match(read, in: model))
        let strings = [model.overwriteQuestion, model.unreadableNotice, model.sourceLine].compactMap { $0 }
        #expect(strings.count == 3)
        for string in strings {
            #expect(!string.contains("^["))
            #expect(!string.contains("inflect"))
        }
    }

    // MARK: Import

    @Test func applyWritesSelectedRowsAndKeepsNewerLocal() async throws {
        let (model, sync) = await loaded()
        await model.apply()
        #expect(model.results == .init(imported: 2, skipped: 0, failures: []))
        #expect(try await sync.progress(for: fresh.key!)?.percent == 0.42)
        #expect(try await sync.progress(for: older.key!)?.percent == 0.7)
        #expect(try await sync.progress(for: read.key!)?.percent == 0.58)
        #expect(!model.canImport)
    }

    @Test func applyReplacesAChosenAlreadyReadRow() async throws {
        let (model, sync) = await loaded()
        model.toggle(match(read, in: model))
        await model.apply()
        #expect(model.results?.imported == 3)
        #expect(try await sync.progress(for: read.key!)?.percent == 0.3)
    }

    @Test func importUploadsOnceOnlyWhenSomethingWasApplied() async {
        let inner = sync()
        let recording = RecordingSync(inner)
        let books = [fresh, read, older, remote]
        let applied = MoonImportModel(
            importer: MockProgressImporter(sourceFolder: Self.folder, entries: entries, sync: inner),
            books: { books }, sync: recording
        )
        applied.start()
        await applied.waitForLoad()
        #expect(await recording.flushes == 0)
        await applied.apply()
        await applied.waitForFlush()
        #expect(applied.results?.imported == 2)
        #expect(await recording.flushes == 1)

        let skippedInner = sync()
        let skippedRecording = RecordingSync(skippedInner)
        let skipped = MoonImportModel(
            importer: FlakyImporter(
                base: MockProgressImporter(sourceFolder: Self.folder, entries: entries, sync: skippedInner),
                outcomes: { _ in .failed(message: "Couldn't save.") }
            ),
            books: { books }, sync: skippedRecording
        )
        skipped.start()
        await skipped.waitForLoad()
        await skipped.apply()
        await skipped.waitForFlush()
        #expect(skipped.results?.imported == 0)
        #expect(await skippedRecording.flushes == 0)
    }

    @Test func applyRunsOnce() async {
        let importer = FlakyImporter(base: MockProgressImporter(sourceFolder: Self.folder, entries: entries, sync: sync()))
        let (model, _) = await loaded(importer: importer)
        let first = Task { await model.apply() }
        let second = Task { await model.apply() }
        await first.value
        await second.value
        #expect(importer.applyCount.withLock { $0 } == 1)
    }

    @Test func resultsMapBackToTheRightBooks() async {
        let importer = FlakyImporter(
            base: MockProgressImporter(sourceFolder: Self.folder, entries: entries, sync: sync()),
            outcomes: { selection in
                selection.match.book.title == "Older" ? .failed(message: "Couldn't save.") : nil
            }
        )
        let (model, _) = await loaded(importer: importer)
        await model.apply()
        #expect(model.results == .init(
            imported: 1,
            skipped: 0,
            failures: [.init(id: older.id, title: "Older", message: "Couldn't save.")]
        ))
    }

    @Test func skippedResultsAreCounted() async {
        let importer = FlakyImporter(
            base: MockProgressImporter(sourceFolder: Self.folder, entries: entries, sync: sync()),
            outcomes: { _ in .skipped }
        )
        let (model, _) = await loaded(importer: importer)
        await model.apply()
        #expect(model.results == .init(imported: 0, skipped: 2, failures: []))
    }

    // MARK: Making the importer

    /// A factory for the mock importer that counts its calls.
    func countingFactory(sync: MockProgressSyncService) -> ImporterFactory {
        ImporterFactory(MockProgressImporter(sourceFolder: Self.folder, entries: entries, sync: sync))
    }

    @Test func anUnstartedModelDoesntMakeTheImporter() {
        let factory = countingFactory(sync: sync())
        let books = [fresh, read, older, remote]
        _ = MoonImportModel(makeImporter: factory.make, books: { books }, sync: sync())
        #expect(factory.calls == 0)
    }

    @Test func startThenApplyMakesTheImporterOnce() async {
        let sync = sync()
        let factory = countingFactory(sync: sync)
        let books = [fresh, read, older, remote]
        let model = MoonImportModel(makeImporter: factory.make, books: { books }, sync: sync)
        model.start()
        #expect(factory.calls == 1)
        await model.waitForLoad()
        await model.apply()
        #expect(model.results?.imported == 2)
        #expect(factory.calls == 1)
    }

    @Test func choosingAFolderAfterStartDoesntMakeAnotherImporter() async {
        let sync = sync()
        let factory = countingFactory(sync: sync)
        let books = [fresh, read, older, remote]
        let model = MoonImportModel(makeImporter: factory.make, books: { books }, sync: sync)
        model.start()
        await model.waitForLoad()
        model.choose(folder: "/Picked/.Moon+")
        await model.waitForLoad()
        #expect(model.folder == .found("/Picked/.Moon+"))
        #expect(factory.calls == 1)
    }

    // MARK: Server books, folders and downloads

    @Test func serverFoldersDedupeSortAndSkipLibraryFolders() async {
        let entries = [
            ImportedProgress(fileName: "B.epub", percent: 0.1, serverPath: "/Zeta/B.epub"),
            ImportedProgress(fileName: "A.epub", percent: 0.2, serverPath: "/Apps/Books/A.epub"),
            ImportedProgress(fileName: "C.epub", percent: 0.3, serverPath: "/Apps/Books/C.epub"),
            ImportedProgress(fileName: "D.epub", percent: 0.4, serverPath: "/Books/Sub/D.epub"),
            ImportedProgress(fileName: "E.epub", percent: 0.5, serverPath: "/Listed/E.epub"),
            ImportedProgress(fileName: "F.epub", percent: 0.6, serverPath: "Top.epub"),
            ImportedProgress(fileName: "G.epub", percent: 0.7),
        ]
        let library = FakeLibrary(folders: ["/Books", "/Listed"])
        let model = await loaded(entries: entries, library: library)
        #expect(model.serverRows.count == 7)
        // "/Books/Sub" is inside a library folder and "/Listed" is one.
        #expect(model.serverFolders == ["/", "/Apps/Books", "/Zeta"])
    }

    @Test func addingAFolderAddsItAndReloads() async {
        let library = FakeLibrary(folders: ["/Books"])
        let entries = [ImportedProgress(fileName: "Remote.epub", percent: 0.5, serverPath: "/Apps/Books/Remote.epub")]
        let model = await loaded(entries: entries, library: library)
        #expect(model.intro == .addFolder)
        #expect(model.serverFolders == ["/Apps/Books"])

        library.onAddFolder = { [remote] in library.books = [remote] }
        await model.addFolder("/Apps/Books")
        #expect(library.added == ["/Apps/Books"])
        #expect(model.addingFolder == nil)
        #expect(model.folderError == nil)
        #expect(model.serverRows.isEmpty)
        #expect(model.serverFolders.isEmpty)
        #expect(model.rows(in: .needsDownload).map(\.book.id) == [remote.id])
    }

    @Test func aRefusedFolderSetsTheErrorWithoutReloading() async {
        let library = FakeLibrary(folders: [])
        library.refusal = "Choose a folder that isn't your sync folder or inside it."
        let entries = [ImportedProgress(fileName: "Remote.epub", percent: 0.5, serverPath: "/Sync/Remote.epub")]
        let importer = FlakyImporter(base: MockProgressImporter(sourceFolder: Self.folder, entries: entries, sync: sync()))
        let model = await loaded(importer: importer, library: library)
        #expect(importer.previewCount.withLock { $0 } == 1)

        await model.addFolder("/Sync")
        #expect(model.folderError == "Choose a folder that isn't your sync folder or inside it.")
        #expect(library.added.isEmpty)
        #expect(importer.previewCount.withLock { $0 } == 1)
        #expect(model.addingFolder == nil)
    }

    /// Three books to download: "Remote" plus two more.
    var downloadBooks: [Book] {
        [remote] + ["Second", "Third"].map {
            Book(source: .init(provider: .nextcloud, path: "/Books/\($0).epub"), format: .epub, title: $0)
        }
    }

    @Test func downloadAllReloadsOnceWhenAllFinish() async {
        let books = downloadBooks
        let library = FakeLibrary(books: books)
        library.onDownload = { book in library.books = library.books.map { $0.id == book.id ? Self.withKey($0) : $0 } }
        let entries = books.map { ImportedProgress(fileName: $0.fileName, percent: 0.5, updatedAt: Self.now) }
        let importer = FlakyImporter(base: MockProgressImporter(sourceFolder: Self.folder, entries: entries, sync: sync()))
        let model = await loaded(importer: importer, library: library)
        #expect(model.rows(in: .needsDownload).count == 3)
        #expect(model.intro == nil)

        await model.downloadAll()
        #expect(Set(library.downloaded) == Set(books.map(\.id)))
        #expect(importer.previewCount.withLock { $0 } == 2)
        #expect(!model.isDownloadingAll)
        #expect(model.rows(in: .needsDownload).isEmpty)
        // Downloaded books are ready, and selected.
        #expect(model.rows(in: .ready).count == 3)
        #expect(model.selected == Set(books.map(\.id)))
        #expect(model.downloads.isEmpty)
    }

    @Test func aFailedDownloadDoesntStopTheOthers() async {
        let books = downloadBooks
        let library = FakeLibrary(books: books)
        library.onDownload = { book in
            if book.id == books[0].id { throw LibraryError.downloadFailed(.offline) }
            library.books = library.books.map { $0.id == book.id ? Self.withKey($0) : $0 }
        }
        let entries = books.map { ImportedProgress(fileName: $0.fileName, percent: 0.5, updatedAt: Self.now) }
        let model = await loaded(entries: entries, library: library)

        await model.downloadAll()
        #expect(Set(library.downloaded) == Set(books.map(\.id)))
        #expect(model.rows(in: .needsDownload).map(\.book.id) == [books[0].id])
        #expect(model.downloadState(of: model.rows(in: .needsDownload)[0]) == .failed(LibraryError.downloadFailed(.offline).errorDescription!))
        #expect(model.rows(in: .ready).count == 2)
    }

    @Test func downloadAllRunsAFewAtATime() async {
        let books = (1 ... 7).map {
            Book(source: .init(provider: .nextcloud, path: "/Books/Book \($0).epub"), format: .epub, title: "Book \($0)")
        }
        let library = FakeLibrary(books: books)
        var running = 0
        var most = 0
        library.onDownload = { _ in
            running += 1
            most = max(most, running)
            try await Task.sleep(for: .milliseconds(10))
            running -= 1
        }
        let entries = books.map { ImportedProgress(fileName: $0.fileName, percent: 0.5) }
        let model = await loaded(entries: entries, library: library)
        await model.downloadAll()
        #expect(library.downloaded.count == 7)
        #expect(most == MoonImportModel.downloadConcurrency)
    }

    @Test func reloadKeepsTheSelectionOfRowsThatStillExist() async {
        let added = Book(key: BookKey(rawValue: "dd"), source: .init(provider: .nextcloud, path: "/Books/Added.epub"), format: .epub, title: "Added")
        let importer = SwitchingImporter(
            first: MockProgressImporter(sourceFolder: Self.folder, entries: entries, sync: sync()),
            then: MockProgressImporter(
                sourceFolder: Self.folder,
                entries: entries + [ImportedProgress(fileName: "Added.epub", percent: 0.2, updatedAt: Self.now)],
                sync: sync()
            )
        )
        let library = FakeLibrary(books: [fresh, read, older, remote])
        let model = await loaded(importer: importer, library: library)
        #expect(model.selected == [fresh.id, older.id])
        model.toggle(match(fresh, in: model)) // Off
        model.toggle(match(read, in: model)) // On

        // "Older" leaves the library and "Added" arrives.
        library.books = [fresh, read, remote, added]
        importer.switched.withLock { $0 = true }
        model.reload()
        await model.waitForLoad()
        // Fresh stays off, Read stays on, Added gets the default.
        #expect(model.selected == [read.id, added.id])
    }

    // MARK: Intro and notices

    @Test func introForEachCase() async {
        // Selectable rows.
        #expect(await loaded().0.intro == .chooseBooks)
        // Only rows to download.
        let remoteOnly = [ImportedProgress(fileName: "Remote.epub", percent: 0.5)]
        #expect(await loaded(entries: remoteOnly, library: FakeLibrary(books: [remote])).intro == nil)
        // No matches, books on the server in a folder that can be added.
        let onServer = [ImportedProgress(fileName: "X.epub", percent: 0.5, serverPath: "/Apps/Books/X.epub")]
        #expect(await loaded(entries: onServer, library: FakeLibrary()).intro == .addFolder)
        // Nothing at all.
        #expect(await loaded(entries: [], library: FakeLibrary(books: [fresh])).intro == .nothingFound)
    }

    @Test func unreadableNoticeAndTryAgain() async {
        let base = MockProgressImporter(sourceFolder: Self.folder, entries: entries, unreadable: 3, sync: sync())
        let importer = FlakyImporter(base: base)
        let (model, _) = await loaded(importer: importer)
        #expect(model.unreadableNotice == "3 Moon+ positions couldn't be read.")
        // Shown alongside the sections.
        #expect(!model.rows(in: .ready).isEmpty)

        model.reload()
        await model.waitForLoad()
        #expect(importer.previewCount.withLock { $0 } == 2)

        let (none, _) = await loaded()
        #expect(none.unreadableNotice == nil)
    }

    @Test func sourceLineNamesTheBackupDateOrSaysNoneWasUsed() async {
        let date = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 21))!
        let withBackup = MockProgressImporter(sourceFolder: Self.folder, entries: entries, sourceDate: date, sync: sync())
        let (backup, _) = await loaded(importer: withBackup)
        let day = date.formatted(date: .abbreviated, time: .omitted)
        #expect(backup.sourceLine == "From your Moon+ backup of \(day). For the latest positions, back up in Moon+ first.")

        let (noBackup, _) = await loaded()
        #expect(noBackup.sourceLine == "Couldn't use a Moon+ backup. Using recent positions only.")
    }

    // MARK: Folder picker

    @Test func moonFolderShowsOnlyForTheSourcePicker() async throws {
        let cloud = MockCloudFileService(includeSampleLibrary: false)
        await cloud.addFolder("/Apps/.Moon+")
        await cloud.addFolder("/Apps/.moon+copy")
        await cloud.addFolder("/Apps/.liliree")
        await cloud.addFolder("/Apps/Books")
        let directory = LibraryDirectory(root: .temporaryDirectory.appending(path: "MoonImportTests-\(UUID().uuidString)"))
        let store = LibraryStore(cloud: cloud, directory: directory) { _, _ in nil }

        let source = try await store.subfolders(of: "/Apps", showingMoonFolder: true).map(\.name)
        #expect(source == [".Moon+", "Books"])
        let library = try await store.subfolders(of: "/Apps").map(\.name)
        #expect(library == ["Books"])
        #expect(LibraryStore.isMoonFolder(".MOON+"))
        #expect(!LibraryStore.isMoonFolder(".Moon+Backup"))
    }
}

/// Hands out an importer and counts how often it was asked.
final class ImporterFactory {
    let importer: any ProgressImporter
    private(set) var calls = 0

    init(_ importer: any ProgressImporter) { self.importer = importer }

    var make: () -> any ProgressImporter {
        { [self] in
            calls += 1
            return importer
        }
    }
}

/// Wraps the mock importer: can fail or wait in preview, counts applies, and can replace outcomes.
private final class FlakyImporter: ProgressImporter {
    let base: MockProgressImporter
    let delay: Duration
    let outcomes: @Sendable (ImportSelection) -> ImportApplyResult.Outcome?
    let fails = Mutex(false)
    let applyCount = Mutex(0)
    let previewCount = Mutex(0)

    init(base: MockProgressImporter, delay: Duration = .zero, outcomes: @escaping @Sendable (ImportSelection) -> ImportApplyResult.Outcome? = { _ in nil }) {
        self.base = base
        self.delay = delay
        self.outcomes = outcomes
    }

    func locateSourceFolder() async throws -> String? { try await base.locateSourceFolder() }

    func preview(folder: String, library: [Book], localProgress: [BookKey: ReadingProgress]) async throws -> ImportPreview {
        previewCount.withLock { $0 += 1 }
        if delay > .zero { try await Task.sleep(for: delay) }
        if fails.withLock({ $0 }) { throw CloudError.offline }
        return try await base.preview(folder: folder, library: library, localProgress: localProgress)
    }

    func apply(_ selections: [ImportSelection]) async -> [ImportApplyResult] {
        applyCount.withLock { $0 += 1 }
        var results: [ImportApplyResult] = []
        for selection in selections {
            if let outcome = outcomes(selection) {
                results.append(.init(bookID: selection.match.id, outcome: outcome))
            } else {
                results += await base.apply([selection])
            }
        }
        return results
    }
}

/// A library the model can add folders to and download from, recording what it was asked.
@MainActor
final class FakeLibrary {
    var books: [Book]
    var folders: [String]
    var refusal: String?
    var onAddFolder: () -> Void = {}
    var onDownload: (Book) async throws -> Void = { _ in }
    private(set) var added: [String] = []
    private(set) var downloaded: [Book.ID] = []

    init(books: [Book] = [], folders: [String] = []) {
        self.books = books
        self.folders = folders
    }

    var operations: MoonImportModel.Library {
        MoonImportModel.Library(
            books: { self.books },
            folders: { self.folders },
            canAddFolder: { _ in self.refusal },
            addFolder: { path in
                self.added.append(path)
                self.folders.append(path)
                self.onAddFolder()
            },
            download: { book in
                self.downloaded.append(book.id)
                try await self.onDownload(book)
            },
            downloadProgress: { _ in nil }
        )
    }
}

/// Previews with one importer, then with another once `switched` is set.
private final class SwitchingImporter: ProgressImporter {
    let first: MockProgressImporter
    let then: MockProgressImporter
    let switched = Mutex(false)

    init(first: MockProgressImporter, then: MockProgressImporter) {
        self.first = first
        self.then = then
    }

    func locateSourceFolder() async throws -> String? { try await first.locateSourceFolder() }

    func preview(folder: String, library: [Book], localProgress: [BookKey: ReadingProgress]) async throws -> ImportPreview {
        try await (switched.withLock { $0 } ? then : first).preview(folder: folder, library: library, localProgress: localProgress)
    }

    func apply(_ selections: [ImportSelection]) async -> [ImportApplyResult] { await first.apply(selections) }
}
