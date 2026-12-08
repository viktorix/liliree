import Foundation

/// Reading progress from another app, before it is matched to a book.
public struct ImportedProgress: Hashable, Sendable, Identifiable {
    /// File name of the book as recorded in the source app.
    public var fileName: String
    /// Progress through the whole book, 0...1.
    public var percent: Double
    /// A locator, when the source has enough detail. Otherwise apply stores an unresolved total-progression locator.
    public var locator: BookLocator?
    public var updatedAt: Date?
    /// The book's path relative to the user's WebDAV root, when recorded by the source.
    public var serverPath: String?

    public init(
        fileName: String, percent: Double, locator: BookLocator? = nil, updatedAt: Date? = nil,
        serverPath: String? = nil
    ) {
        self.fileName = fileName
        self.percent = percent
        self.locator = locator
        self.updatedAt = updatedAt
        self.serverPath = serverPath
    }

    public var id: String { fileName }
}

/// What an import would do. Shown to the user before applying.
public struct ImportPreview: Sendable {
    /// A file matched to one local book, with its conflict state at preview time.
    public struct Match: Sendable, Identifiable {
        public var book: Book
        public var imported: ImportedProgress
        /// The app's own progress for this book is newer. Never overwrite it without asking.
        public var localIsNewer: Bool

        public init(book: Book, imported: ImportedProgress, localIsNewer: Bool) {
            self.book = book
            self.imported = imported
            self.localIsNewer = localIsNewer
        }

        public var id: UUID { book.id }
    }

    /// Display name of the app that supplied the imported progress.
    public let sourceName: String
    public var matches: [Match]
    /// Positions for book files on the user's storage that aren't in the library.
    /// Importers leave out positions with no known file.
    public var unmatched: [ImportedProgress]
    /// Number of source positions that couldn't be read after a retry.
    public var unreadable: Int
    /// When the source's main data was saved, such as the Moon+ backup's modification date.
    public var sourceDate: Date?

    public init(
        sourceName: String, matches: [Match], unmatched: [ImportedProgress], unreadable: Int = 0,
        sourceDate: Date? = nil
    ) {
        self.sourceName = sourceName
        self.matches = matches
        self.unmatched = unmatched
        self.unreadable = unreadable
        self.sourceDate = sourceDate
    }
}

/// One selected preview entry and its explicit permission to overwrite newer local progress.
public struct ImportSelection: Sendable {
    public let match: ImportPreview.Match
    /// The display name from the import preview.
    public let sourceName: String
    public let overwriteNewerLocal: Bool

    public init(match: ImportPreview.Match, sourceName: String, overwriteNewerLocal: Bool = false) {
        self.match = match
        self.sourceName = sourceName
        self.overwriteNewerLocal = overwriteNewerLocal
    }

    /// Builds a write attributed to the applying device ID and the import source name.
    /// Pass the latest known remote position so the new timestamp wins even under clock skew.
    public func progressForApply(
        device: DeviceIdentity,
        local: ReadingProgress?,
        remote: ReadingProgress? = nil,
        at applyTime: Date = .now
    ) throws -> ReadingProgress? {
        let imported = match.imported
        let localIsNewer = local.map { current in imported.updatedAt.map { current.updatedAt > $0 } ?? true } ?? false
        if !overwriteNewerLocal && (match.localIsNewer || localIsNewer) { return nil }

        guard let bookKey = match.book.key else { throw ProgressImportError.missingBookKey }
        guard (0 ... 1).contains(imported.percent) else { throw ProgressImportError.invalidProgress }
        let updatedAt = [local?.updatedAt, remote?.updatedAt].compactMap { $0 }.reduce(applyTime) { timestamp, previous in
            // Leave room for codecs whose timestamps are rounded to whole seconds.
            max(timestamp, previous.addingTimeInterval(1))
        }
        let locator = imported.locator ?? BookLocator(totalProgression: imported.percent)
        return ReadingProgress(
            bookKey: bookKey,
            locator: locator,
            percent: imported.percent,
            positionIndex: locator.locations.position,
            updatedAt: updatedAt,
            deviceName: sourceName,
            deviceID: device.id
        )
    }
}

/// A failure applying an individual import entry.
public enum ProgressImportError: Equatable, Sendable, LocalizedError {
    case missingBookKey
    case invalidProgress

    public var errorDescription: String? {
        switch self {
        case .missingBookKey:
            String(localized: "Download this book before importing its reading position.", bundle: .module)
        case .invalidProgress:
            String(localized: "This book's imported reading position is invalid.", bundle: .module)
        }
    }
}

/// The outcome for one selected preview entry, in the same order as the input selections.
public struct ImportApplyResult: Equatable, Sendable, Identifiable {
    /// A skipped entry had newer local progress without explicit permission to overwrite.
    public enum Outcome: Equatable, Sendable {
        case applied
        case skipped
        case failed(message: String)
    }

    public let bookID: UUID
    public let outcome: Outcome
    public var id: UUID { bookID }

    public init(bookID: UUID, outcome: Outcome) {
        self.bookID = bookID
        self.outcome = outcome
    }
}

/// Imports progress from another reader app. Implemented by `MoonImport`.
public protocol ProgressImporter: Sendable {
    /// Looks for the other app's sync folder on the user's storage. `nil` if not found;
    /// the user then picks it.
    func locateSourceFolder() async throws -> String?

    /// Reads the folder and matches its entries to library books. Doesn't change anything.
    func preview(
        folder: String,
        library: [Book],
        localProgress: [BookKey: ReadingProgress]
    ) async throws -> ImportPreview

    /// Applies the selected entries through the sync service, preserving any newer local progress
    /// unless explicitly approved for that entry. Unselected entries are omitted.
    func apply(_ selections: [ImportSelection]) async -> [ImportApplyResult]
}
