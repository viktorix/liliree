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
        let sources = try await readPositions(in: folder)
        let booksByName = Dictionary(grouping: library) { MoonBackup.normalized($0.fileName) }
        var preview = ImportPreview(sourceName: sourceName, matches: [], unmatched: [])
        var skipped = sources.skipped
        for entry in sources.entries {
            try Task.checkCancellation()
            var imported = ImportedProgress(fileName: entry.fileName, percent: entry.position.percent, updatedAt: entry.updatedAt)
            guard BookFormat(fileName: entry.fileName) != nil,
                  let books = booksByName[MoonBackup.normalized(entry.fileName)], books.count == 1,
                  let book = books.first else {
                preview.unmatched.append(imported)
                continue
            }
            guard entry.position.format == book.format else {
                skipped += 1
                continue
            }

            imported.locator = entry.position.locator(
                localFileURL: book.localFileURL, useEPUBChapterOffsets: MoonImport.useEPUBChapterOffsets
            )
            let local = book.key.flatMap { localProgress[$0] }
            let localIsNewer = local.map { current in imported.updatedAt.map { current.updatedAt > $0 } ?? true } ?? false
            preview.matches.append(.init(book: book, imported: imported, localIsNewer: localIsNewer))
        }
        Self.logger.info("Skipped \(skipped, privacy: .public) Moon+ position entries.")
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
    }

    func readPositions(in folder: String) async throws -> (entries: [Entry], skipped: Int) {
        let selected = folder == "/" ? "/" : folder.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        let name = (selected as NSString).lastPathComponent
        let isSubfolder = name == "Cache" || name == "Backup"
        let root = isSubfolder ? (selected as NSString).deletingLastPathComponent : selected
        let children = try await listIfPresent(root).filter(Self.isSourceSubfolder)
        guard !children.isEmpty, !isSubfolder || children.contains(where: { $0.name == name }) else {
            throw FolderError.invalidMoonFolder
        }

        var entries: [String: Entry] = [:]
        var skipped = 0
        var skippedCacheNames = Set<String>()
        if let cache = children.first(where: { $0.name == "Cache" }) {
            let files = try await listIfPresent(cache.path)
                .filter { !$0.isFolder && $0.name.lowercased().hasSuffix(".po") }
            let cached = try await readCache(files)
            for (file, position) in zip(files, cached) {
                let fileName = String(file.name.dropLast(3))
                let key = MoonBackup.normalized(fileName)
                guard !fileName.isEmpty, let position else {
                    skipped += 1
                    skippedCacheNames.insert(key)
                    continue
                }
                if let previous = entries[key] {
                    skipped += 1
                    skippedCacheNames.insert(key)
                    guard Self.isNewer(file.modifiedAt, than: previous.updatedAt) else { continue }
                }
                entries[key] = Entry(fileName: fileName, position: position, updatedAt: file.modifiedAt)
            }
        }

        let backup = children.first { $0.name == "Backup" }
        if backup == nil { Self.logger.debug("No Moon+ backup folder. Continuing with cache positions.") }
        if let backup, let source = try await readNewestBackup(in: backup.path) {
            let byName = Dictionary(grouping: source.positions.filter { !$0.key.lowercased().hasSuffix(".pdfpdf") }) {
                MoonBackup.normalized(($0.key as NSString).lastPathComponent)
            }
            for (name, records) in byName {
                guard !skippedCacheNames.contains(name) else { continue }
                guard let first = records.first, !name.isEmpty,
                      let position = MoonReadingPosition(first.position),
                      records.dropFirst().allSatisfy({ MoonReadingPosition($0.position) == position }) else {
                    skipped += records.count
                    continue
                }
                if let cache = entries[name],
                   cache.position == position || !Self.isNewer(source.modifiedAt, than: cache.updatedAt) { continue }
                entries[name] = Entry(fileName: (first.key as NSString).lastPathComponent,
                                      position: position, updatedAt: nil)
            }
        }
        return (entries.sorted { $0.key < $1.key }.map(\.value), skipped)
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

    private func readCache(_ files: [CloudItem]) async throws -> [MoonReadingPosition?] {
        var positions = Array<MoonReadingPosition?>(repeating: nil, count: files.count)
        try await withThrowingTaskGroup(of: (Int, MoonReadingPosition?).self) { group in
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

    private func readCacheFile(_ file: CloudItem) async throws -> MoonReadingPosition? {
        guard file.size.map({ $0 <= Self.cacheSizeLimit }) ?? true else { return nil }
        let data: Data
        do {
            data = try await cloud.readFile(at: file.path)
        } catch CloudError.offline {
            throw CloudError.offline
        } catch let error as CancellationError {
            throw error
        } catch {
            return nil
        }
        guard data.count <= Self.cacheSizeLimit,
              let contents = String(data: data, encoding: .utf8),
              let delimiter = contents.firstIndex(of: "*") else { return nil }
        return MoonReadingPosition(.preference(String(contents[contents.index(after: delimiter)...])))
    }

    private func readNewestBackup(in folder: String) async throws -> (positions: [MoonBackup.SavedPosition], modifiedAt: Date?)? {
        do {
            let files = try await listIfPresent(folder)
                .filter { !$0.isFolder && $0.name.lowercased().hasSuffix(".mrpro") }
                .sorted { $0.path < $1.path }
            guard let newest = files.max(by: { Self.isNewer($1.modifiedAt, than: $0.modifiedAt) }) else {
                Self.logger.debug("No Moon+ backup file. Continuing with cache positions.")
                return nil
            }
            if let size = newest.size, size > MoonImport.backupSizeLimit {
                throw MoonBackupError.archiveTooLarge
            }
            let temporaryFile = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mrpro")
            defer { try? FileManager.default.removeItem(at: temporaryFile) }
            try await cloud.download(newest.path, to: temporaryFile)
            let backup = try MoonImport.openBackup(at: temporaryFile, positionsOnly: true)
            return (backup.savedPositions, newest.modifiedAt)
        } catch CloudError.offline {
            throw CloudError.offline
        } catch let error as CancellationError {
            throw error
        } catch {
            Self.logger.error("Couldn't read the newest Moon+ backup. Continuing with cache positions.")
            return nil
        }
    }
}
