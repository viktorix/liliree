import Core
import Foundation
import OSLog

public struct MoonProgressImporter: ProgressImporter {
    private static let logger = Logger(subsystem: "com.liliree.reader", category: "MoonImport")
    private static let cacheSizeLimit = 4 * 1024
    private static let concurrentCacheReads = 4

    private let cloud: any CloudFileService
    private let sync: any ProgressSyncService
    private let rootCandidates: [String]

    public let sourceName = "Moon+ Reader"

    public init(
        cloud: any CloudFileService,
        sync: any ProgressSyncService,
        rootCandidates: [String] = ["/Apps/Books/.Moon+"]
    ) {
        self.cloud = cloud
        self.sync = sync
        self.rootCandidates = rootCandidates
    }

    public func locateSourceFolder() async throws -> String? {
        for candidate in rootCandidates {
            let contents = try await listIfPresent(candidate)
            if contents.contains(where: Self.isSourceSubfolder) { return candidate }
        }
        return nil
    }

    public func preview(
        folder: String,
        library: [Book],
        localProgress: [BookKey: ReadingProgress]
    ) async throws -> ImportPreview {
        let booksByPath = Dictionary(grouping: library.filter { $0.source.provider == .nextcloud }) {
            $0.source.path.precomposedStringWithCanonicalMapping
        }
        let sources = try await readPositions(in: folder, libraryPaths: Set(booksByPath.keys))
        let booksByName = Dictionary(grouping: library) { MoonBackup.normalized($0.fileName) }
        var preview = ImportPreview(sourceName: sourceName, matches: [], unmatched: [],
                                    unreadable: sources.unreadable, sourceDate: sources.sourceDate)
        var filesByFolder: [String: Set<String>] = [:]
        var unsupported = 0
        var formatMismatch = 0
        var unknownPath = 0
        var missingFile = 0
        for entry in sources.entries {
            try Task.checkCancellation()
            guard BookFormat(fileName: entry.fileName) != nil else {
                unsupported += 1
                continue
            }
            let path = entry.serverPath?.precomposedStringWithCanonicalMapping
            let pathMatches = path.flatMap { booksByPath[$0] }
            let candidates = pathMatches ?? booksByName[MoonBackup.normalized(entry.fileName)] ?? []
            var imported = ImportedProgress(fileName: entry.fileName, percent: entry.position.percent,
                                            updatedAt: entry.updatedAt, serverPath: entry.serverPath)
            guard candidates.count == 1, let book = candidates.first else {
                guard let path, let serverPath = entry.serverPath else {
                    unknownPath += 1
                    continue
                }
                guard BookFormat(fileName: path) != nil else {
                    unsupported += 1
                    continue
                }
                let parent = (serverPath as NSString).deletingLastPathComponent
                if filesByFolder[parent] == nil {
                    let listing = try await listIfPresent(parent)
                    filesByFolder[parent] = Set(listing.lazy.filter { !$0.isFolder }.map {
                        $0.path.precomposedStringWithCanonicalMapping
                    })
                }
                guard filesByFolder[parent]?.contains(path) == true else {
                    missingFile += 1
                    continue
                }
                preview.unmatched.append(imported)
                continue
            }
            guard entry.position.format == book.format else {
                formatMismatch += 1
                continue
            }

            imported.locator = entry.position.locator(
                localFileURL: book.localFileURL, useEPUBChapterOffsets: MoonImport.useEPUBChapterOffsets
            )
            let local = book.key.flatMap { localProgress[$0] }
            let localIsNewer = local.map { current in imported.updatedAt.map { current.updatedAt > $0 } ?? true } ?? false
            preview.matches.append(.init(book: book, imported: imported, localIsNewer: localIsNewer))
        }
        try Task.checkCancellation()
        Self.logger.info("Moon+ positions left out of preview: \(unknownPath, privacy: .public) without a known server path or unique library match, \(missingFile, privacy: .public) missing server files, \(unsupported, privacy: .public) unsupported formats, \(formatMismatch, privacy: .public) format mismatches.")
        return preview
    }

    public func apply(_ selections: [ImportSelection]) async -> [ImportApplyResult] {
        var results: [ImportApplyResult] = []
        for selection in selections {
            let outcome: ImportApplyResult.Outcome
            do {
                outcome = try await sync.applyImport(selection) ? .applied : .skipped
            } catch {
                outcome = .failed(message: error.localizedDescription)
            }
            results.append(.init(bookID: selection.match.id, outcome: outcome))
        }
        return results
    }

    struct Entry: Sendable {
        let fileName: String
        let position: MoonReadingPosition
        let updatedAt: Date?
        let row: MoonBackup.Book?
        var serverPath: String? { row?.serverPath }
    }

    struct Positions {
        let entries: [Entry]
        let sourceDate: Date?
        let unreadable: Int
        let skipped: Int
    }

    func readPositions(in folder: String, libraryPaths: Set<String> = []) async throws -> Positions {
        let selected = folder == "/" ? "/" : folder.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        let name = (selected as NSString).lastPathComponent
        let isSubfolder = name == "Cache" || name == "Backup"
        let root = isSubfolder ? (selected as NSString).deletingLastPathComponent : selected
        let children = try await listIfPresent(root).filter(Self.isSourceSubfolder)
        guard !children.isEmpty, !isSubfolder || children.contains(where: { $0.name == name }) else {
            throw FolderError.invalidMoonFolder
        }

        let source: (backup: MoonBackup, modifiedAt: Date?)?
        if let backupFolder = children.first(where: { $0.name == "Backup" }) {
            source = try await readNewestBackup(in: backupFolder.path)
        } else {
            Self.logger.info("No Moon+ backup folder. Continuing with cache positions.")
            source = nil
        }
        let catalog = source?.backup.books ?? []
        let rowsByPath = Dictionary(grouping: catalog) { MoonBackup.normalized($0.positionPath ?? $0.path) }
        let rowsByName = Dictionary(grouping: catalog) { MoonBackup.normalized($0.fileName) }
        var byName: [String: [Entry]] = [:]
        var withoutRow = 0
        var invalidBackup = 0
        for saved in source?.backup.savedPositions ?? [] {
            try Task.checkCancellation()
            let key = MoonBackup.normalized(saved.key)
            guard !key.hasSuffix(".pdfpdf") else { continue }
            guard let rows = rowsByPath[key], rows.count == 1, let row = rows.first else {
                withoutRow += 1
                continue
            }
            guard let position = MoonReadingPosition(saved.position) else {
                invalidBackup += 1
                continue
            }
            byName[MoonBackup.normalized(row.fileName), default: []].append(
                Entry(fileName: row.fileName, position: position, updatedAt: nil, row: row)
            )
        }

        var invalidCache = 0
        var duplicateCache = 0
        var unreadable = 0
        if let cache = children.first(where: { $0.name == "Cache" }) {
            let listed = try await listIfPresent(cache.path)
                .filter { !$0.isFolder && $0.name.lowercased().hasSuffix(".po") }
            let groups = Dictionary(grouping: listed) { MoonBackup.normalized(String($0.name.dropLast(3))) }
            let files = groups.values.compactMap { group in
                if group.count == 1 { return group.first }
                duplicateCache += group.count
                return nil
            }
            let cached = try await readCache(files)
            for (file, result) in zip(files, cached) {
                let fileName = String(file.name.dropLast(3))
                let key = MoonBackup.normalized(fileName)
                if case .unreadable = result {
                    unreadable += 1
                    continue
                }
                guard !key.isEmpty, case let .position(position) = result else {
                    invalidCache += 1
                    continue
                }
                let rows = rowsByName[key] ?? []
                let serverRows = rows.filter { $0.serverPath != nil }
                let preferredRows = serverRows.isEmpty ? rows : serverRows
                let row = preferredRows.count == 1 ? preferredRows.first : nil
                let overlay = Entry(fileName: fileName, position: position, updatedAt: file.modifiedAt, row: row)
                guard let base = byName[key] else {
                    byName[key] = [overlay]
                    continue
                }
                // A cache filename that identifies several catalog rows can't replace a known position.
                guard let row else { continue }
                let otherRows = base.filter { $0.row?.path.utf8.elementsEqual(row.path.utf8) != true }
                if otherRows.count == base.count || Self.isNewer(file.modifiedAt, than: source?.modifiedAt) {
                    byName[key] = otherRows + [overlay]
                }
            }
        }

        var ambiguous = 0
        let entries = byName.keys.sorted().compactMap { key -> Entry? in
            guard let entries = byName[key] else { return nil }
            let withServerPath = entries.filter { $0.serverPath != nil }
            let inLibrary = withServerPath.filter {
                $0.serverPath.map { libraryPaths.contains($0.precomposedStringWithCanonicalMapping) } == true
            }
            let preferred = inLibrary.isEmpty ? (withServerPath.isEmpty ? entries : withServerPath) : inLibrary
            guard let first = preferred.first else { return nil }
            if preferred.count == 1 { return first }
            guard preferred.allSatisfy({ $0.position == first.position }) else {
                ambiguous += preferred.count
                return nil
            }
            if preferred.allSatisfy({ $0.serverPath == first.serverPath }) { return first }
            return Entry(fileName: first.fileName, position: first.position, updatedAt: first.updatedAt, row: nil)
        }
        Self.logger.info("Moon+ source entries left out: \(withoutRow, privacy: .public) without a unique catalog row, \(invalidBackup, privacy: .public) invalid backup values, \(ambiguous, privacy: .public) ambiguous positions, \(invalidCache, privacy: .public) invalid cache entries, \(duplicateCache, privacy: .public) duplicate cache entries, \(unreadable, privacy: .public) unreadable cache files.")
        return Positions(entries: entries, sourceDate: source?.modifiedAt, unreadable: unreadable,
                         skipped: withoutRow + invalidBackup + ambiguous + invalidCache + duplicateCache + unreadable)
    }

    private enum FolderError: LocalizedError {
        case invalidMoonFolder

        var errorDescription: String? { "This folder doesn't look like a Moon+ Reader folder" }
    }

    private func listIfPresent(_ path: String) async throws -> [CloudItem] {
        do {
            return try await cloud.listFolder(at: path)
        } catch CloudError.notFound {
            return []
        }
    }

    private static func isSourceSubfolder(_ item: CloudItem) -> Bool {
        item.isFolder && (item.name == "Cache" || item.name == "Backup")
    }

    private static func isNewer(_ date: Date?, than previous: Date?) -> Bool {
        guard let date else { return false }
        return previous.map { date > $0 } ?? true
    }

    private enum CacheRead: Sendable {
        case position(MoonReadingPosition)
        case invalid
        case unreadable
    }

    private func readCache(_ files: [CloudItem]) async throws -> [CacheRead] {
        var positions = Array(repeating: CacheRead.invalid, count: files.count)
        try await withThrowingTaskGroup(of: (Int, CacheRead).self) { group in
            var next = files.indices.makeIterator()
            for _ in 0..<Self.concurrentCacheReads {
                guard let index = next.next() else { break }
                group.addTask { (index, try await readCacheFile(files[index])) }
            }
            for try await (index, position) in group {
                positions[index] = position
                if let nextIndex = next.next() {
                    _ = group.addTaskUnlessCancelled { (nextIndex, try await readCacheFile(files[nextIndex])) }
                }
            }
        }
        try Task.checkCancellation()
        return positions
    }

    private func readCacheFile(_ file: CloudItem) async throws -> CacheRead {
        guard file.size.map({ $0 <= Self.cacheSizeLimit }) ?? true else { return .invalid }
        for attempt in 1...2 {
            try Task.checkCancellation()
            do {
                let data = try await cloud.readFile(at: file.path)
                guard data.count <= Self.cacheSizeLimit,
                      let contents = String(data: data, encoding: .utf8),
                      let delimiter = contents.firstIndex(of: "*"),
                      let position = MoonReadingPosition(.preference(String(contents[contents.index(after: delimiter)...])))
                else { return .invalid }
                return .position(position)
            } catch CloudError.offline {
                throw CloudError.offline
            } catch let error as CancellationError {
                throw error
            } catch {
                try Task.checkCancellation()
                if attempt == 2 { return .unreadable }
            }
        }
        return .unreadable
    }

    private func readNewestBackup(in folder: String) async throws -> (backup: MoonBackup, modifiedAt: Date?)? {
        do {
            let files = try await listIfPresent(folder)
                .filter { !$0.isFolder && $0.name.lowercased().hasSuffix(".mrpro") }
                .sorted { $0.path < $1.path }
            guard let newest = files.max(by: { Self.isNewer($1.modifiedAt, than: $0.modifiedAt) }) else {
                Self.logger.info("No Moon+ backup file. Continuing with cache positions.")
                return nil
            }
            if let size = newest.size, size > MoonImport.backupSizeLimit {
                throw MoonBackupError.archiveTooLarge
            }
            let temporaryFile = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mrpro")
            defer { try? FileManager.default.removeItem(at: temporaryFile) }
            try await cloud.download(newest.path, to: temporaryFile)
            try Task.checkCancellation()
            let backup = try MoonImport.openBackup(at: temporaryFile, includeAnnotations: false)
            return (backup, newest.modifiedAt)
        } catch CloudError.offline {
            throw CloudError.offline
        } catch let error as CancellationError {
            throw error
        } catch {
            try Task.checkCancellation()
            Self.logger.info("Couldn't read the newest Moon+ backup. Continuing with cache positions.")
            return nil
        }
    }
}
