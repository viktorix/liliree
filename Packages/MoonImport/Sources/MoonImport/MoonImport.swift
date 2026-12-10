import Core
import Foundation

/// A read-only view of an Android Moon+ Reader backup.
public struct MoonBackup: Sendable {
    public struct Book: Equatable, Sendable {
        public let path: String
        public var fileName: String { (path as NSString).lastPathComponent }
        /// The book's path relative to the user's WebDAV root, when recorded by Moon+.
        public let serverPath: String?
        /// A position key for a books/tmpbooks row. Note-only records have no key.
        let positionPath: String?
        /// The observed backup catalog has no verified book size field.
        public let size: Int64?
        public let title: String?
        public let author: String?
        public let annotations: [Annotation]
    }

    public struct Annotation: Equatable, Sendable {
        public let position: MoonPosition
        public let bookmark: String?
        public let note: String?
        public let highlightedText: String?
        public let highlightLength: Int64?
        public let highlightColor: Int64?
        public let underline: Bool
        public let strikethrough: Bool
        /// Raw timestamp from the SQLite record.
        public let timestamp: Int64?
    }

    public struct SavedPosition: Equatable, Sendable {
        /// Android preference key. Some keys are normalized paths or carry a format suffix.
        public let key: String
        public let position: MoonPosition
    }

    public enum Match: Equatable, Sendable {
        case matched(BookIdentity)
        case noMatch
        /// Several library entries matched, or multiple source paths share the name.
        case ambiguous([BookIdentity])
    }

    public let books: [Book]
    public let savedPositions: [SavedPosition]

    /// Matches the complete file name using Unicode normalization and case folding.
    /// The result has one entry per catalog book, in the same order as `books`.
    public func matches(to library: [BookIdentity]) -> [Match] {
        let candidates = Dictionary(grouping: library.filter { !$0.fileName.isEmpty }, by: { Self.normalized($0.fileName) })
        let sourceCounts = Dictionary(grouping: books, by: { Self.normalized($0.fileName) })
        return books.map { book in
            let name = Self.normalized(book.fileName)
            guard let matches = candidates[name] else { return .noMatch }
            guard matches.count == 1, sourceCounts[name]?.count == 1 else { return .ambiguous(matches) }
            return .matched(matches[0])
        }
    }

    static func normalized(_ fileName: String) -> String {
        fileName.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }
}

/// Raw values from Moon+, preserved independently of any Readium locator.
public enum MoonPosition: Equatable, Sendable {
    case preference(String)
    case annotation(chapter: Int64?, splitIndex: Int64?, offset: Int64?)
}

public enum MoonBackupError: Error, Equatable {
    case archiveTooLarge
    case invalidArchive
    case invalidManifest
    case missingCatalog
    case invalidCatalog
    case invalidPositions
}

public enum MoonImport {
    static let backupSizeLimit = 64 * 1024 * 1024

    /// Reads a numbered-tag Moon+ backup such as an `.mrpro` export.
    /// The archive and its entries are never extracted to disk.
    public static func openBackup(at url: URL) throws -> MoonBackup {
        try openBackup(at: url, includeAnnotations: true)
    }

    static func openBackup(at url: URL, includeAnnotations: Bool) throws -> MoonBackup {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        guard size <= backupSizeLimit else { throw MoonBackupError.archiveTooLarge }
        let archive = try BackupZIP(file, size: size)
        let manifests = archive.names.filter { name in
            let components = name.split(separator: "/", omittingEmptySubsequences: false)
            return components.count == 2 && components[0].hasSuffix(".moonreaderp") && components[1] == "_names.list"
        }
        guard manifests.count == 1, let manifest = manifests.first,
              let bytes = try archive.read(manifest, limit: 1024 * 1024),
              let names = String(data: bytes, encoding: .utf8) else { throw MoonBackupError.invalidManifest }
        let entries = names.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        let prefix = manifest.dropLast("_names.list".count)

        func member(_ suffix: String, limit: Int) throws -> Data? {
            // Interior blank lines keep their ordinal. Unrelated Android paths are opaque.
            let matches = entries.indices.filter { entries[$0].hasSuffix(suffix) }
            guard matches.count <= 1 else { throw MoonBackupError.invalidManifest }
            guard let index = matches.first else { return nil }
            guard let payload = try archive.read(prefix + "\(index + 1).tag", limit: limit) else {
                throw MoonBackupError.invalidArchive
            }
            return payload
        }

        guard let catalog = try member("/databases/mrbooks.db", limit: backupSizeLimit) else {
            throw MoonBackupError.missingCatalog
        }
        let books = try BackupCatalog.read(catalog, includeAnnotations: includeAnnotations)
        let positions = try member("/shared_prefs/positions10.xml", limit: 16 * 1024 * 1024)
            .map { try BackupPositions.read($0) } ?? []
        return MoonBackup(books: books, savedPositions: positions)
    }

    /// Enable once both private sample EPUBs confirm chapter and text-offset mapping.
    static let useEPUBChapterOffsets = false

    public static func convertPosition(_ position: MoonPosition, for book: Book? = nil) -> BookLocator? {
        guard let parsed = MoonReadingPosition(position),
              book == nil || parsed.format == book?.format else { return nil }
        return parsed.locator(localFileURL: book?.localFileURL, useEPUBChapterOffsets: useEPUBChapterOffsets)
    }
}
