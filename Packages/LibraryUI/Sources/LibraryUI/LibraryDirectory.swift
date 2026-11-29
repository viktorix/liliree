import Core
import Foundation

/// Where the library keeps its files on this device.
///
/// ```
/// <root>/library.json   Library folders and books (a cache of the server, plus local books)
/// <root>/Downloads/     Downloaded server books, excluded from backup
/// <root>/Local/         Books opened from other apps. The only copy, so it's backed up
/// <root>/Covers/        Cover images read from downloaded and local books
/// <root>/RemoteCovers/  Covers fetched from the server for books not downloaded yet.
///                       A cache, excluded from backup
/// ```
///
/// Paths are stored relative to the root, because the app's container path can change
/// between installs and updates.
public struct LibraryDirectory: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// `Application Support/Library`.
    public static var `default`: LibraryDirectory {
        LibraryDirectory(root: URL.applicationSupportDirectory.appending(path: "Library", directoryHint: .isDirectory))
    }

    var stateFile: URL { root.appending(path: "library.json") }
    var downloads: URL { root.appending(path: "Downloads", directoryHint: .isDirectory) }
    var local: URL { root.appending(path: "Local", directoryHint: .isDirectory) }
    var covers: URL { root.appending(path: "Covers", directoryHint: .isDirectory) }
    var remoteCovers: URL { root.appending(path: "RemoteCovers", directoryHint: .isDirectory) }

    func isInInbox(_ url: URL) -> Bool {
        let inbox = URL.documentsDirectory.appending(path: "Inbox").standardizedFileURL.path
        return url.standardizedFileURL.path.hasPrefix(inbox + "/")
    }

    // MARK: Snapshot

    func loadSnapshot() -> LibrarySnapshot {
        guard let data = try? Data(contentsOf: stateFile),
              let snapshot = try? JSONDecoder().decode(LibrarySnapshot.self, from: data) else { return LibrarySnapshot() }
        return snapshot
    }

    func save(_ snapshot: LibrarySnapshot) {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(snapshot).write(to: stateFile, options: .atomic)
        } catch {
            // The library is a cache. If it can't be saved, it's rebuilt on the next refresh.
        }
    }

    func store(_ book: Book, etag: String?) -> LibrarySnapshot.StoredBook {
        var stripped = book
        stripped.localFileURL = nil
        stripped.coverURL = nil
        return .init(
            book: stripped,
            localFilePath: book.localFileURL.flatMap(relativePath(of:)),
            coverPath: book.coverURL.flatMap(relativePath(of:)),
            etag: etag
        )
    }

    func resolve(_ stored: LibrarySnapshot.StoredBook) -> Book {
        var book = stored.book
        book.localFileURL = stored.localFilePath
            .map { root.appending(path: $0) }
            .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        book.coverURL = stored.coverPath.map { root.appending(path: $0) }
        return book
    }

    private func relativePath(of url: URL) -> String? {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootPath + "/") else { return nil }
        return String(path.dropFirst(rootPath.count + 1))
    }
}

struct LibrarySnapshot: Codable {
    struct StoredBook: Codable {
        var book: Book
        var localFilePath: String?
        var coverPath: String?
        var etag: String?
    }

    var folders: [String] = []
    var books: [StoredBook] = []
}
