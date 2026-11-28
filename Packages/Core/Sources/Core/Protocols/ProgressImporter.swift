import Foundation

/// Reading progress read from another app (Moon+ Reader), before it's matched to a book.
public struct ImportedProgress: Hashable, Sendable, Identifiable {
    /// File name of the book in the other app. Moon+ matches by file name.
    public var fileName: String
    /// Progress through the whole book, 0...1.
    public var percent: Double
    /// A locator, when the source has enough detail to build one. Otherwise use `percent`.
    public var locator: BookLocator?
    public var updatedAt: Date?

    public init(fileName: String, percent: Double, locator: BookLocator? = nil, updatedAt: Date? = nil) {
        self.fileName = fileName
        self.percent = percent
        self.locator = locator
        self.updatedAt = updatedAt
    }

    public var id: String { fileName }
}

/// What an import would do. Shown to the user before applying.
public struct ImportPreview: Sendable {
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

    public var matches: [Match]
    public var unmatched: [ImportedProgress]

    public init(matches: [Match], unmatched: [ImportedProgress]) {
        self.matches = matches
        self.unmatched = unmatched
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
}
