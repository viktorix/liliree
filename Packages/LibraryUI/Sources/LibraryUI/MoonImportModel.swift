import Core
import Foundation
import Observation

/// Settings → Library → "Import from Moon+ Reader": finds Moon+'s sync folder, previews what
/// would change, and applies only the rows the user selected. Nothing changes before Import.
@MainActor
@Observable
public final class MoonImportModel {
    /// Where Moon+'s sync folder is.
    public enum Folder: Equatable {
        /// Still looking, or looking failed (see `errorMessage`).
        case unknown
        /// The importer didn't find it. The user picks it.
        case notFound
        case found(String)
    }

    /// A preview row's section.
    public enum Section: Equatable, CaseIterable {
        /// Has a key and no newer Liliree position. Selected by default.
        case ready
        /// Liliree has its own position, possibly newer. Not selected by default; selecting
        /// one replaces the Liliree position.
        case alreadyRead
        /// Not downloaded yet, so it has no key. Can't be selected.
        case needsDownload
    }

    /// The outcome of Import, mapped back to the books.
    public struct Results: Equatable {
        public struct Failure: Equatable, Identifiable {
            public var id: UUID
            public var title: String
            public var message: String
        }

        public var imported: Int
        public var skipped: Int
        public var failures: [Failure]
    }

    /// The library operations the screen uses: `LibraryStore` in the app, fakes in tests.
    struct Library {
        var books: @MainActor () -> [Book]
        /// The library folders.
        var folders: @MainActor () -> [String]
        /// Why a folder can't be added, in plain words, or `nil` if it can.
        var canAddFolder: @MainActor (String) -> String?
        /// Adds a library folder and returns once its books are listed.
        var addFolder: @MainActor (String) async -> Void
        /// Downloads a book through the library's usual download path.
        var download: @MainActor (Book) async throws -> Void
        /// A download's progress, 0...1, while it runs.
        var downloadProgress: @MainActor (Book.ID) -> Double?

        /// Only reads `books`. Adding folders and downloading do nothing.
        static func readOnly(_ books: @escaping @MainActor () -> [Book]) -> Library {
            Library(
                books: books, folders: { [] }, canAddFolder: { _ in nil }, addFolder: { _ in },
                download: { _ in }, downloadProgress: { _ in nil }
            )
        }

        @MainActor
        static func store(_ store: LibraryStore) -> Library {
            Library(
                books: { store.books },
                folders: { store.folders },
                canAddFolder: { path in
                    store.canAddFolder(path).map {
                        $0.errorDescription ?? String(localized: "This folder can't be added to the library.", bundle: .module)
                    }
                },
                addFolder: { path in
                    // A refresh already running lists the folders it started with, and
                    // `addFolder` doesn't start another one. Wait for it, then list again.
                    let wasRefreshing = store.isRefreshing
                    await store.addFolder(path)
                    if wasRefreshing {
                        while store.isRefreshing { try? await Task.sleep(for: .milliseconds(100)) }
                        await store.refresh()
                    }
                },
                download: { book in _ = try await store.prepareForReading(book) },
                downloadProgress: { store.downloadProgress[$0] }
            )
        }
    }

    /// What the screen says first, above the sections.
    public enum Intro: Equatable {
        /// Some rows can be selected: "Choose the books to import, then tap Import."
        case chooseBooks
        /// Nothing matched, but Moon+'s books are on the server in folders that can be added.
        case addFolder
        /// No position matches a book on the server.
        case nothingFound
    }

    /// A "Download All" row's state.
    public enum DownloadState: Equatable {
        case waiting
        case downloading
        case failed(String)
    }

    public private(set) var folder: Folder = .unknown
    public private(set) var preview: ImportPreview?
    /// Liliree's own positions at preview time, for "Liliree 58%".
    public private(set) var localProgress: [BookKey: ReadingProgress] = [:]
    public private(set) var isLoading = false
    /// Why the last locate or preview failed. A preview already on screen stays.
    public private(set) var errorMessage: String?
    public private(set) var selected: Set<UUID> = []
    public private(set) var isApplying = false
    public private(set) var results: Results?
    /// The server folder being added to the library.
    public private(set) var addingFolder: String?
    /// Why the last folder couldn't be added.
    public private(set) var folderError: String?
    public private(set) var isDownloadingAll = false
    /// Rows in "Download All", by book ID. Failures stay until the next Download All.
    public private(set) var downloads: [Book.ID: DownloadState] = [:]

    /// Made on first use and kept, so a model SwiftUI builds and drops costs nothing.
    @ObservationIgnored private let makeImporter: () -> any ProgressImporter
    @ObservationIgnored private var madeImporter: (any ProgressImporter)?
    private let library: Library
    private let sync: any ProgressSyncService
    private var loadTask: Task<Void, Never>?
    private var flushTask: Task<Void, Never>?

    /// `makeImporter` runs once, the first time the model needs the importer (`start()`,
    /// `choose(folder:)` or `apply()`), not here: the init does no I/O.
    public convenience init(
        makeImporter: @escaping () -> any ProgressImporter, library: LibraryStore, sync: any ProgressSyncService
    ) {
        self.init(makeImporter: makeImporter, library: .store(library), sync: sync)
    }

    public convenience init(importer: any ProgressImporter, library: LibraryStore, sync: any ProgressSyncService) {
        self.init(makeImporter: { importer }, library: library, sync: sync)
    }

    convenience init(importer: any ProgressImporter, books: @escaping @MainActor () -> [Book], sync: any ProgressSyncService) {
        self.init(makeImporter: { importer }, library: .readOnly(books), sync: sync)
    }

    convenience init(importer: any ProgressImporter, library: Library, sync: any ProgressSyncService) {
        self.init(makeImporter: { importer }, library: library, sync: sync)
    }

    convenience init(makeImporter: @escaping () -> any ProgressImporter, books: @escaping @MainActor () -> [Book], sync: any ProgressSyncService) {
        self.init(makeImporter: makeImporter, library: .readOnly(books), sync: sync)
    }

    init(makeImporter: @escaping () -> any ProgressImporter, library: Library, sync: any ProgressSyncService) {
        self.makeImporter = makeImporter
        self.library = library
        self.sync = sync
    }

    private var importer: any ProgressImporter {
        if let madeImporter { return madeImporter }
        let importer = makeImporter()
        madeImporter = importer
        return importer
    }

    // MARK: Loading

    /// Locates the folder, then previews it. Runs once; Try Again uses `retry()`.
    public func start() {
        guard case .unknown = folder, loadTask == nil, preview == nil else { return }
        load(folder: nil)
    }

    /// The user picked a folder. A preview of another folder is cleared.
    public func choose(folder path: String) {
        if folder != .found(path) {
            preview = nil
            selected = []
        }
        folder = .found(path)
        load(folder: path)
    }

    /// Try Again after an error: previews the known folder again, or locates it again.
    public func retry() {
        if case .found = folder {
            reload()
        } else {
            load(folder: nil)
        }
    }

    /// Reads the library again and previews the same folder. Rows that were selectable keep
    /// their selection; new ones, and ones that just became selectable, get the default.
    public func reload() {
        guard case let .found(path) = folder else { return }
        load(folder: path)
    }

    /// Leaving the screen stops a locate or preview in progress.
    public func cancel() {
        loadTask?.cancel()
        loadTask = nil
        isLoading = false
    }

    /// Waits for the current locate or preview, for tests.
    func waitForLoad() async {
        await loadTask?.value
    }

    /// Waits for the upload Import started, for tests.
    func waitForFlush() async {
        await flushTask?.value
    }

    private func load(folder path: String?) {
        _ = importer
        loadTask?.cancel()
        isLoading = true
        errorMessage = nil
        loadTask = Task { [weak self] in
            await self?.run(folder: path)
        }
    }

    private func run(folder path: String?) async {
        do {
            var path = path
            if path == nil {
                path = try await importer.locateSourceFolder()
                try Task.checkCancellation()
                folder = path.map(Folder.found) ?? .notFound
            }
            guard let path else {
                finishLoading()
                return
            }
            let books = library.books()
            var local: [BookKey: ReadingProgress] = [:]
            for key in Set(books.compactMap(\.key)) {
                try Task.checkCancellation()
                if let progress = try await sync.progress(for: key) { local[key] = progress }
            }
            let preview = try await importer.preview(folder: path, library: books, localProgress: local)
            try Task.checkCancellation()
            guard folder == .found(path) else { return } // Another folder was chosen meanwhile.
            // Rows that could be selected before keep their choice.
            let kept = Set((self.preview?.matches ?? []).filter { section(of: $0) != .needsDownload }.map(\.id))
            let previous = selected
            self.localProgress = local
            self.preview = preview
            selected = Set(preview.matches.filter { match in
                kept.contains(match.id) ? previous.contains(match.id) : section(of: match) == .ready
            }.map(\.id))
            finishLoading()
        } catch is CancellationError {
            // Left the screen or started another load; that one owns the state.
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            finishLoading()
        }
    }

    private func finishLoading() {
        isLoading = false
        loadTask = nil
    }

    // MARK: Rows and selection

    /// The matches in `section`, in preview order.
    public func rows(in section: Section) -> [ImportPreview.Match] {
        (preview?.matches ?? []).filter { self.section(of: $0) == section }
    }

    public func section(of match: ImportPreview.Match) -> Section {
        if match.book.key == nil { return .needsDownload }
        return match.localIsNewer ? .alreadyRead : .ready
    }

    /// Liliree's own position for a matched book, if it has one.
    public func localPercent(of match: ImportPreview.Match) -> Double? {
        match.book.key.flatMap { localProgress[$0]?.percent }
    }

    public func canSelect(_ match: ImportPreview.Match) -> Bool {
        section(of: match) != .needsDownload && !isApplying && results == nil
    }

    public func isSelected(_ match: ImportPreview.Match) -> Bool {
        selected.contains(match.id)
    }

    public func toggle(_ match: ImportPreview.Match) {
        guard canSelect(match) else { return }
        if selected.remove(match.id) == nil { selected.insert(match.id) }
    }

    private var selectedMatches: [ImportPreview.Match] {
        (preview?.matches ?? []).filter { selected.contains($0.id) && section(of: $0) != .needsDownload }
    }

    /// For "Import (N)".
    public var selectedCount: Int { selectedMatches.count }

    public var canImport: Bool { selectedCount > 0 && !isApplying && results == nil && !isBusy }

    /// Adding a folder, downloading or loading. Import waits, so a reload can't change the rows
    /// under it.
    public var isBusy: Bool { addingFolder != nil || isDownloadingAll || isLoading }

    // MARK: Texts

    /// The first line above the sections, or `nil` when the sections speak for themselves
    /// (only "Download to import" rows).
    public var intro: Intro? {
        guard let preview else { return nil }
        if !rows(in: .ready).isEmpty || !rows(in: .alreadyRead).isEmpty { return .chooseBooks }
        guard preview.matches.isEmpty else { return nil }
        if preview.unmatched.isEmpty { return .nothingFound }
        return serverFolders.isEmpty ? nil : .addFolder
    }

    /// Where the positions come from, under the folder row.
    public var sourceLine: String? {
        guard let preview else { return nil }
        guard let date = preview.sourceDate else {
            return String(localized: "Couldn't use a Moon+ backup. Using recent positions only.", bundle: .module)
        }
        let day = date.formatted(date: .abbreviated, time: .omitted)
        return String(localized: "From your Moon+ backup of \(day). For the latest positions, back up in Moon+ first.", bundle: .module)
    }

    /// "N Moon+ positions couldn't be read.", or `nil` when all were read.
    public var unreadableNotice: String? {
        guard let count = preview?.unreadable, count > 0 else { return nil }
        // Inflection is applied only when the text is made as an attributed string.
        let text = AttributedString(localized: "^[\(count) Moon+ positions](inflect: true) couldn't be read.", bundle: .module)
        return String(text.characters)
    }

    // MARK: Server books

    /// Positions for books on the server that aren't in the library.
    public var serverRows: [ImportedProgress] { preview?.unmatched ?? [] }

    /// The folders of `serverRows`, without duplicates, sorted, and without folders the library
    /// already lists (a book there just hasn't been listed yet; a reload finds it).
    public var serverFolders: [String] {
        let libraryFolders = library.folders().map(LibraryStore.normalize)
        let parents = Set(serverRows.compactMap { $0.serverPath.map(Self.parentFolder) })
        return parents
            .filter { folder in
                !libraryFolders.contains { $0 == folder || LibraryStore.path(folder, isInside: $0) }
            }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    static func parentFolder(of path: String) -> String {
        LibraryStore.normalize(LibraryStore.normalize(path).split(separator: "/").dropLast().joined(separator: "/"))
    }

    /// Adds a server folder to the library, waits for its books to be listed, then previews
    /// again. A folder the library refuses sets `folderError` and changes nothing.
    public func addFolder(_ path: String) async {
        guard addingFolder == nil, !isApplying, results == nil else { return }
        folderError = nil
        if let reason = library.canAddFolder(path) {
            folderError = reason
            return
        }
        addingFolder = path
        defer { addingFolder = nil }
        await library.addFolder(path)
        reload()
        await waitForLoad()
    }

    // MARK: Downloads

    /// Downloads every "Download to import" book, a few at a time, then previews again once,
    /// so the downloaded books move to "Ready to import". A failed download stays on its row and
    /// doesn't stop the others.
    public func downloadAll() async {
        let books = rows(in: .needsDownload).map(\.book)
        guard !books.isEmpty, !isDownloadingAll, !isApplying, results == nil else { return }
        isDownloadingAll = true
        defer { isDownloadingAll = false }
        downloads = Dictionary(books.map { ($0.id, .waiting) }, uniquingKeysWith: { first, _ in first })

        let download = library.download
        await withTaskGroup(of: (Book.ID, String?).self) { group in
            var pending = books[...]
            var running = 0
            while true {
                while running < Self.downloadConcurrency, let book = pending.popFirst() {
                    downloads[book.id] = .downloading
                    running += 1
                    group.addTask {
                        do {
                            try await download(book)
                            return (book.id, nil)
                        } catch {
                            return (book.id, (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                        }
                    }
                }
                guard let (id, failure) = await group.next() else { break }
                running -= 1
                downloads[id] = failure.map(DownloadState.failed)
            }
        }
        reload()
        await waitForLoad()
    }

    /// Downloads run this many at a time.
    static let downloadConcurrency = 3

    /// A "Download to import" row's download state, while Download All runs or after it failed.
    public func downloadState(of match: ImportPreview.Match) -> DownloadState? {
        downloads[match.book.id]
    }

    /// The library's progress for a downloading row.
    public func downloadProgress(of match: ImportPreview.Match) -> Double? {
        library.downloadProgress(match.book.id)
    }

    /// Selected rows that would replace a Liliree position. Import asks first when this isn't 0.
    public var overwriteCount: Int {
        selectedMatches.count(where: { section(of: $0) == .alreadyRead })
    }

    public var needsConfirmation: Bool { overwriteCount > 0 }

    /// "Replace your Liliree position in N books?", the title of the confirmation Import asks.
    public var overwriteQuestion: String {
        // Inflection is applied only when the text is made as an attributed string.
        let text = AttributedString(localized: "Replace your Liliree position in ^[\(overwriteCount) books](inflect: true)?", bundle: .module)
        return String(text.characters)
    }

    /// One selection per selected row. Only "Already read in Liliree" rows may overwrite.
    public var selections: [ImportSelection] {
        guard let preview else { return [] }
        return selectedMatches.map {
            ImportSelection(match: $0, sourceName: preview.sourceName, overwriteNewerLocal: section(of: $0) == .alreadyRead)
        }
    }

    // MARK: Import

    /// Applies the selected rows once. Confirm first when `needsConfirmation`.
    public func apply() async {
        guard canImport, let preview else { return }
        isApplying = true
        let selections = selections
        let outcomes = await importer.apply(selections)
        let titles = Dictionary(preview.matches.map { ($0.id, $0.book.title) }, uniquingKeysWith: { first, _ in first })
        var imported = 0
        var skipped = 0
        var failures: [Results.Failure] = []
        for result in outcomes {
            switch result.outcome {
            case .applied: imported += 1
            case .skipped: skipped += 1
            case let .failed(message):
                failures.append(.init(id: result.bookID, title: titles[result.bookID] ?? "", message: message))
            }
        }
        results = Results(imported: imported, skipped: skipped, failures: failures)
        isApplying = false
        if imported > 0 {
            // Uploads now rather than at the next background or book close. The results don't
            // wait for it, and an error is fine: applied positions are queued durably and retried.
            let sync = sync
            flushTask = Task { try? await sync.flush() }
        }
    }
}
