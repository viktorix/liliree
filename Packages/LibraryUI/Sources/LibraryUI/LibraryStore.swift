import Core
import Foundation
import Observation

/// What a downloaded book's file says about itself. Produced by the app's `BookInspector`
/// (Readium, via `ReaderUI`), so `LibraryUI` doesn't depend on Readium.
public struct BookDetails: Sendable, Equatable {
    public var title: String?
    public var author: String?
    public var epubIdentifier: String?
    /// Cover image, JPEG or PNG.
    public var coverImageData: Data?

    public init(title: String? = nil, author: String? = nil, epubIdentifier: String? = nil, coverImageData: Data? = nil) {
        self.title = title
        self.author = author
        self.epubIdentifier = epubIdentifier
        self.coverImageData = coverImageData
    }
}

/// Reads title, author, identifier and cover from a book file on disk. `nil` if unreadable.
public typealias BookInspector = @MainActor (URL, BookFormat) async -> BookDetails?

public enum LibraryError: Error, Equatable, LocalizedError {
    case unsupportedFile
    case fileMissing
    case downloadFailed(CloudError)

    public var errorDescription: String? {
        switch self {
        case .unsupportedFile:
            String(localized: "Liliree reads EPUB and PDF books.", bundle: .module)
        case .fileMissing:
            String(localized: "This book's file isn't on this device anymore.", bundle: .module)
        case .downloadFailed(.offline):
            String(localized: "This book isn't downloaded yet. Connect to the internet to download it.", bundle: .module)
        case let .downloadFailed(error):
            error.errorDescription
        }
    }
}

/// The library on this device: library folders, the books in them, downloads, and books
/// opened from other apps ("On this device").
///
/// The library is a cache of what's on the server. It's saved to disk so it shows instantly
/// and offline; `refresh()` brings it up to date.
@MainActor
@Observable
public final class LibraryStore {
    /// Library folders on the user's storage, paths relative to the WebDAV root.
    public private(set) var folders: [String]
    /// All books, sorted by title.
    public private(set) var books: [Book]
    /// Download progress (0...1) for books being downloaded, by book ID.
    public private(set) var downloadProgress: [Book.ID: Double] = [:]
    /// Plain-language problems listing a library folder, by folder path. Being offline is
    /// a normal state and isn't reported here.
    public private(set) var folderErrors: [String: String] = [:]
    public private(set) var isRefreshing = false

    @ObservationIgnored private let cloud: any CloudFileService
    @ObservationIgnored private let directory: LibraryDirectory
    @ObservationIgnored private let inspector: BookInspector
    @ObservationIgnored private var etags: [Book.ID: String] = [:]
    @ObservationIgnored private var downloads: [Book.ID: Task<Book, any Error>] = [:]
    @ObservationIgnored let remoteCovers: RemoteCovers
    /// Called with the new list when the user adds or removes a folder, so it can be synced.
    /// Not called when the list comes from sync (`applySyncedFolders`).
    @ObservationIgnored public var onFoldersEdited: (@MainActor ([String]) -> Void)?
    /// The sync folder in use, if any. Library folders can't overlap it, and the scan never
    /// walks into it.
    @ObservationIgnored public var syncFolder: @MainActor () -> String? = { nil }
    /// Called when a book gets a key it didn't have: its first download, a changed file, or a
    /// file opened from another app. The book may continue an earlier key (re-linking).
    @ObservationIgnored public var onNewKey: (@MainActor (Book) -> Void)?

    /// Folder listings run this many requests at once.
    private static let listingConcurrency = 6

    public init(cloud: any CloudFileService, directory: LibraryDirectory = .default, inspector: @escaping BookInspector) {
        self.cloud = cloud
        self.directory = directory
        self.inspector = inspector
        remoteCovers = RemoteCovers(cloud: cloud, folder: directory.remoteCovers)
        let snapshot = directory.loadSnapshot()
        folders = snapshot.folders
        books = snapshot.books.map { directory.resolve($0) }
        etags = Dictionary(snapshot.books.compactMap { stored in stored.etag.map { (stored.book.id, $0) } }, uniquingKeysWith: { a, _ in a })
        sortBooks()
    }

    // MARK: Folders

    /// Adds a library folder. Returns `false` if it's already there or it overlaps the sync
    /// folder (see `canAddFolder`).
    @discardableResult
    public func addFolder(_ path: String) async -> Bool {
        let path = Self.normalize(path)
        guard !folders.contains(path), canAddFolder(path) == nil else { return false }
        folders = Self.sorted(folders + [path])
        save()
        onFoldersEdited?(folders)
        await refresh()
        return true
    }

    /// Why a folder can't be a library folder, or `nil` if it can: it can't be the sync folder
    /// or inside it. Containing it is fine; the scan skips the sync folder.
    public func canAddFolder(_ path: String) -> FolderOverlapError? {
        guard let syncFolder = syncFolder(), FolderOverlap.conflicts(libraryFolder: path, syncFolder: syncFolder) else { return nil }
        return .libraryFolderOverlapsSyncFolder(path)
    }

    public func removeFolder(_ path: String) {
        folders.removeAll { $0 == path }
        folderErrors[path] = nil
        dropBooksOutsideFolders()
        save()
        onFoldersEdited?(folders)
    }

    /// Uses the folder list from sync. Books in removed folders leave the library (the server
    /// keeps them); added folders are listed. Doesn't call `onFoldersEdited`, so applying a
    /// synced list never saves it back.
    public func applySyncedFolders(_ synced: [String]) async {
        let updated = Self.sorted(Array(Set(synced.map(Self.normalize))))
        guard updated != folders else { return }
        let added = updated.filter { !folders.contains($0) }
        for folder in folders where !updated.contains(folder) { folderErrors[folder] = nil }
        folders = updated
        dropBooksOutsideFolders()
        save()
        if !added.isEmpty { await refresh() }
    }

    private func dropBooksOutsideFolders() {
        let removed = books.filter { $0.source.provider == .nextcloud && owningFolder(of: $0) == nil }
        guard !removed.isEmpty else { return }
        removed.forEach(deleteFiles(of:))
        books.removeAll { book in removed.contains { $0.id == book.id } }
        pruneRemoteCovers()
    }

    private static func sorted(_ folders: [String]) -> [String] {
        folders.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Forgets the server: removes the library folders, their books and downloads.
    /// Books opened from other apps ("On this device") stay. Used when signing out.
    public func removeServerLibrary() {
        let removed = books.filter { $0.source.provider == .nextcloud }
        removed.forEach(deleteFiles(of:))
        books.removeAll { $0.source.provider == .nextcloud }
        folders = []
        folderErrors = [:]
        save()
    }

    /// Lists a folder's subfolders, for the folder picker. Hidden folders (names starting
    /// with a dot) are left out, except Moon+ Reader's `.Moon+` when `showingMoonFolder`.
    public func subfolders(of path: String, showingMoonFolder: Bool = false) async throws -> [CloudItem] {
        try await cloud.listFolder(at: path)
            .filter { $0.isFolder && (!$0.name.hasPrefix(".") || (showingMoonFolder && Self.isMoonFolder($0.name))) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Moon+ Reader's sync folder name, in any letter case.
    static func isMoonFolder(_ name: String) -> Bool {
        name.caseInsensitiveCompare(".Moon+") == .orderedSame
    }

    /// The library folder a server book was found in. `nil` for local books.
    public func owningFolder(of book: Book) -> String? {
        guard book.source.provider == .nextcloud else { return nil }
        return folders
            .filter { Self.path(book.source.path, isInside: $0) }
            .max { $0.count < $1.count }
    }

    // MARK: Refresh

    /// Lists every library folder (and its subfolders) and updates the library.
    /// Folders that can't be listed keep their books as they were.
    public func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        var listed: [String: CloudItem] = [:]
        var listedFolders: [String] = []
        for folder in folders {
            do {
                for item in try await listBooks(in: folder) { listed[item.path] = item }
                listedFolders.append(folder)
                folderErrors[folder] = nil
            } catch CloudError.offline {
                folderErrors[folder] = nil
            } catch {
                folderErrors[folder] = (error as? LocalizedError)?.errorDescription
                    ?? String(localized: "This folder couldn't be listed.", bundle: .module)
            }
        }
        merge(listed: listed, from: listedFolders)
    }

    private func listBooks(in folder: String) async throws -> [CloudItem] {
        let cloud = cloud
        let syncFolder = syncFolder().map(Self.normalize)
        var books: [CloudItem] = []
        var pending = [folder]
        try await withThrowingTaskGroup(of: [CloudItem].self) { group in
            var running = 0
            while !pending.isEmpty || running > 0 {
                while running < Self.listingConcurrency, let path = pending.popLast() {
                    group.addTask { try await cloud.listFolder(at: path) }
                    running += 1
                }
                guard let items = try await group.next() else { break }
                running -= 1
                for item in items {
                    if item.isFolder {
                        // Skip hidden folders (like the default sync folder), the sync folder
                        // wherever it is, and E2EE subfolders.
                        if !item.name.hasPrefix("."), !item.isEndToEndEncrypted,
                           syncFolder.map({ !FolderOverlap.isInside(item.path, $0) }) ?? true {
                            pending.append(item.path)
                        }
                    } else if item.bookFormat != nil {
                        books.append(item)
                    }
                }
            }
        }
        return books
    }

    private func merge(listed: [String: CloudItem], from listedFolders: [String]) {
        var byFileID: [String: CloudItem] = [:]
        for item in listed.values { if let id = item.fileID { byFileID[id] = item } }
        var seen: Set<String> = []
        var result: [Book] = []

        for var book in books {
            guard book.source.provider == .nextcloud else {
                result.append(book)
                continue
            }
            // Match by file ID first, so moved and renamed files keep their state.
            let item = book.nextcloudFileID.flatMap { byFileID[$0] } ?? listed[book.source.path]
            if let item, !seen.contains(item.path) {
                seen.insert(item.path)
                if book.source.path != item.path, book.title == Self.title(fromFileName: book.fileName) {
                    book.title = Self.title(fromFileName: item.name)
                }
                book.source.path = item.path
                book.nextcloudFileID = item.fileID ?? book.nextcloudFileID
                if let etag = item.etag {
                    if let old = etags[book.id], old != etag, book.isDownloaded {
                        // The file changed on the server: the download is stale.
                        removeLocalFile(of: &book)
                    }
                    etags[book.id] = etag
                }
                result.append(book)
            } else if listedFolders.contains(where: { Self.path(book.source.path, isInside: $0) }) {
                deleteFiles(of: book)
            } else if owningFolder(of: book) != nil {
                result.append(book) // Its folder couldn't be listed. Keep it.
            } else {
                deleteFiles(of: book)
            }
        }

        for item in listed.values where !seen.contains(item.path) {
            guard let format = item.bookFormat else { continue }
            let book = Book(
                source: BookSource(provider: .nextcloud, path: item.path),
                nextcloudFileID: item.fileID,
                format: format,
                title: Self.title(fromFileName: item.name)
            )
            if let etag = item.etag { etags[book.id] = etag }
            result.append(book)
        }

        books = result
        sortBooks()
        save()
        pruneRemoteCovers()
    }

    // MARK: Covers

    /// What to fetch a server cover for, while the book has no cover of its own (it isn't
    /// downloaded, or its file has no cover). `nil` for local books and books with a cover.
    func remoteCoverItem(for book: Book) -> CloudItem? {
        guard book.source.provider == .nextcloud, book.coverURL == nil else { return nil }
        return CloudItem(path: book.source.path, isFolder: false, fileID: book.nextcloudFileID, etag: etags[book.id])
    }

    private func pruneRemoteCovers() {
        let items = books.compactMap(remoteCoverItem(for:))
        let remoteCovers = remoteCovers
        Task.detached(priority: .background) { await remoteCovers.prune(keeping: items) }
    }

    // MARK: Reading

    public func isDownloading(_ book: Book) -> Bool { downloadProgress[book.id] != nil }

    /// Returns the book ready to read, downloading it first if needed.
    public func prepareForReading(_ book: Book) async throws -> Book {
        let book = books.first { $0.id == book.id } ?? book
        if let url = book.localFileURL, FileManager.default.fileExists(atPath: url.path) { return book }
        guard book.source.provider == .nextcloud else { throw LibraryError.fileMissing }
        if let task = downloads[book.id] { return try await task.value }

        let task = Task { try await download(book) }
        downloads[book.id] = task
        defer { downloads[book.id] = nil }
        return try await task.value
    }

    private func download(_ book: Book) async throws -> Book {
        let id = book.id
        downloadProgress[id] = 0
        defer { downloadProgress[id] = nil }

        let destination = directory.downloads.appending(path: id.uuidString).appending(path: book.fileName)
        let temporary = directory.root.appending(path: "Incoming").appending(path: UUID().uuidString)
        do {
            try await cloud.download(book.source.path, to: temporary) { [weak self] fraction in
                Task { @MainActor in
                    if self?.downloadProgress[id] != nil { self?.downloadProgress[id] = fraction }
                }
            }
        } catch let error as CloudError {
            try? FileManager.default.removeItem(at: temporary)
            throw LibraryError.downloadFailed(error)
        }
        try Self.move(temporary, to: destination)
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true // Downloads can be downloaded again.
        var parent = destination.deletingLastPathComponent()
        try? parent.setResourceValues(excluded)

        var ready = book
        ready.localFileURL = destination
        try await describe(&ready)
        update(ready)
        // Identical bytes keep their key; only a new key can continue an earlier one.
        if ready.key != nil, ready.key != book.key { onNewKey?(ready) }
        return ready
    }

    /// Removes the downloaded file. The book stays in the library and downloads again on open.
    public func removeDownload(_ book: Book) {
        guard book.source.provider == .nextcloud, var book = books.first(where: { $0.id == book.id }) else { return }
        removeLocalFile(of: &book)
        update(book)
    }

    // MARK: On this device

    /// Copies a file opened from another app into the library ("On this device").
    /// If the same file is already in the library, returns that book instead.
    public func importFile(at url: URL) async throws -> Book {
        guard let format = BookFormat(fileName: url.lastPathComponent) else { throw LibraryError.unsupportedFile }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }

        let id = UUID()
        let relativePath = "\(id.uuidString)/\(url.lastPathComponent)"
        let destination = directory.local.appending(path: relativePath)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: url, to: destination)
        // Files handed over through the share sheet land in Documents/Inbox. Clean up our copy.
        if directory.isInInbox(url) { try? FileManager.default.removeItem(at: url) }

        let key = try await Self.hash(destination)
        if var existing = books.first(where: { $0.key == key }) {
            if existing.isDownloaded || existing.source.provider == .local {
                try? FileManager.default.removeItem(at: destination.deletingLastPathComponent())
                return existing
            }
            // A server book whose download was removed: use this copy as its download.
            let download = directory.downloads.appending(path: existing.id.uuidString).appending(path: existing.fileName)
            try Self.move(destination, to: download)
            try? FileManager.default.removeItem(at: destination.deletingLastPathComponent())
            existing.localFileURL = download
            update(existing)
            return existing
        }

        var book = Book(
            id: id,
            key: key,
            source: BookSource(provider: .local, path: relativePath),
            format: format,
            title: Self.title(fromFileName: url.lastPathComponent),
            localFileURL: destination
        )
        try await describe(&book)
        books.append(book)
        sortBooks()
        save()
        onNewKey?(book)
        return book
    }

    /// Deletes a book that exists only on this device.
    public func deleteLocalBook(_ book: Book) {
        guard book.source.provider == .local else { return }
        deleteFiles(of: book)
        books.removeAll { $0.id == book.id }
        save()
    }

    // MARK: Helpers

    /// Hashes the file and reads its metadata and cover.
    private func describe(_ book: inout Book) async throws {
        guard let url = book.localFileURL else { return }
        book.key = try await Self.hash(url)
        guard let details = await inspector(url, book.format) else { return }
        if let title = details.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { book.title = title }
        if let author = details.author, !author.isEmpty { book.author = author }
        book.epubIdentifier = details.epubIdentifier ?? book.epubIdentifier
        if let data = details.coverImageData, let key = book.key {
            let cover = directory.covers.appending(path: "\(book.id.uuidString)-\(key.rawValue.prefix(12)).img")
            do {
                try FileManager.default.createDirectory(at: directory.covers, withIntermediateDirectories: true)
                try data.write(to: cover, options: .atomic)
                if let old = book.coverURL, old != cover { try? FileManager.default.removeItem(at: old) }
                book.coverURL = cover
            } catch {
                // No cover is fine: the grid shows a placeholder.
            }
        }
    }

    private static func hash(_ url: URL) async throws -> BookKey {
        try await Task.detached(priority: .userInitiated) { try BookKey(fileAt: url) }.value
    }

    private static func move(_ source: URL, to destination: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: destination.path) { try fileManager.removeItem(at: destination) }
        try fileManager.moveItem(at: source, to: destination)
    }

    private func update(_ book: Book) {
        guard let index = books.firstIndex(where: { $0.id == book.id }) else { return }
        books[index] = book
        sortBooks()
        save()
    }

    private func removeLocalFile(of book: inout Book) {
        if let url = book.localFileURL { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        book.localFileURL = nil
    }

    private func deleteFiles(of book: Book) {
        if let url = book.localFileURL { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        if let url = book.coverURL { try? FileManager.default.removeItem(at: url) }
        etags[book.id] = nil
    }

    private func sortBooks() {
        books.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private func save() {
        directory.save(LibrarySnapshot(
            folders: folders,
            books: books.map { directory.store($0, etag: etags[$0.id]) }
        ))
    }

    static func normalize(_ path: String) -> String {
        "/" + path.split(separator: "/", omittingEmptySubsequences: true).joined(separator: "/")
    }

    static func path(_ path: String, isInside folder: String) -> Bool {
        folder == "/" || path.hasPrefix(folder + "/")
    }

    /// "Moby Dick.epub" → "Moby Dick".
    static func title(fromFileName fileName: String) -> String {
        (fileName as NSString).deletingPathExtension
    }
}
