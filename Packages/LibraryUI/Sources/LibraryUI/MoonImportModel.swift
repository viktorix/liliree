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

    /// Made on first use and kept, so a model SwiftUI builds and drops costs nothing.
    @ObservationIgnored private let makeImporter: () -> any ProgressImporter
    @ObservationIgnored private var madeImporter: (any ProgressImporter)?
    private let books: @MainActor () -> [Book]
    private let sync: any ProgressSyncService
    private var loadTask: Task<Void, Never>?
    private var flushTask: Task<Void, Never>?

    /// `makeImporter` runs once, the first time the model needs the importer (`start()`,
    /// `choose(folder:)` or `apply()`), not here: the init does no I/O.
    public convenience init(
        makeImporter: @escaping () -> any ProgressImporter, library: LibraryStore, sync: any ProgressSyncService
    ) {
        self.init(makeImporter: makeImporter, books: { library.books }, sync: sync)
    }

    public convenience init(importer: any ProgressImporter, library: LibraryStore, sync: any ProgressSyncService) {
        self.init(makeImporter: { importer }, library: library, sync: sync)
    }

    convenience init(importer: any ProgressImporter, books: @escaping @MainActor () -> [Book], sync: any ProgressSyncService) {
        self.init(makeImporter: { importer }, books: books, sync: sync)
    }

    init(makeImporter: @escaping () -> any ProgressImporter, books: @escaping @MainActor () -> [Book], sync: any ProgressSyncService) {
        self.makeImporter = makeImporter
        self.books = books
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
        if case let .found(path) = folder {
            load(folder: path)
        } else {
            load(folder: nil)
        }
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
            let library = books()
            var local: [BookKey: ReadingProgress] = [:]
            for key in Set(library.compactMap(\.key)) {
                try Task.checkCancellation()
                if let progress = try await sync.progress(for: key) { local[key] = progress }
            }
            let preview = try await importer.preview(folder: path, library: library, localProgress: local)
            try Task.checkCancellation()
            guard folder == .found(path) else { return } // Another folder was chosen meanwhile.
            self.localProgress = local
            self.preview = preview
            selected = Set(rows(in: .ready).map(\.id))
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

    public var canImport: Bool { selectedCount > 0 && !isApplying && results == nil }

    /// Selected rows that would replace a Liliree position. Import asks first when this isn't 0.
    public var overwriteCount: Int {
        selectedMatches.count(where: { section(of: $0) == .alreadyRead })
    }

    public var needsConfirmation: Bool { overwriteCount > 0 }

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
