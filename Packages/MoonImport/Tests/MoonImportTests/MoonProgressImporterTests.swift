import Core
import CoreMocks
import Foundation
import Testing
@testable import MoonImport

struct MoonProgressImporterTests {
    private let root = "/Apps/Books/.Moon+"
    private let earlier = Date(timeIntervalSince1970: 100)
    private let backupDate = Date(timeIntervalSince1970: 200)
    private let later = Date(timeIntervalSince1970: 300)
    private let atlasName = "Café Atlas.epub"
    private let atlasPath = "/Collection/Café Atlas.epub"

    @Test func locatesFirstCandidateWithAMoonFolder() async throws {
        let cloud = RecordingCloud()
        let importer = MoonProgressImporter(cloud: cloud, sync: MockProgressSyncService())
        #expect(try await importer.locateSourceFolder() == nil)
        await cloud.mock.addFolder(root + "/Cache")
        #expect(try await importer.locateSourceFolder() == root)

        await cloud.mock.addFolder("/Other/Backup")
        let custom = MoonProgressImporter(cloud: cloud, sync: MockProgressSyncService(),
                                         rootCandidates: ["/Missing", "/Other", root])
        #expect(try await custom.locateSourceFolder() == "/Other")
        #expect(await cloud.peakReads == 0)
        #expect(await cloud.downloads.isEmpty)

        for failure in [CloudError.offline, .unauthorized] {
            await cloud.mock.setFailure(failure)
            await #expect(throws: failure) { try await importer.locateSourceFolder() }
        }
    }

    @Test func previewsRootAndEitherChild() async throws {
        let cloud = RecordingCloud()
        await cloud.mock.addFolder(root + "/Backup")
        await cache("One.pdf", "7*0:1%", in: cloud)
        let importer = MoonProgressImporter(cloud: cloud, sync: MockProgressSyncService())
        for folder in [root, root + "/Cache", root + "/Backup/"] {
            let preview = try await importer.preview(folder: folder, library: [], localProgress: [:])
            #expect(preview.sourceName == "Moon+ Reader")
            #expect(preview.unmatched.isEmpty)
            #expect(preview.sourceDate == nil)
            let matched = try await importer.preview(folder: folder, library: [book("One.pdf", .pdf)], localProgress: [:])
            #expect(matched.matches.map(\.imported.fileName) == ["One.pdf"])
        }
        await cloud.mock.addFolder("/Other")
        await cloud.mock.addFile("/Other/Cache", data: Data())
        for folder in ["/Other", root + "/Unrelated", "/Missing"] {
            do {
                _ = try await importer.preview(folder: folder, library: [], localProgress: [:])
                Issue.record("Expected an invalid folder error.")
            } catch {
                #expect(error.localizedDescription == "This folder doesn't look like a Moon+ Reader folder")
            }
        }
    }

    @Test func parsesCacheAndIsolatesInvalidEntriesWithAtMostFourReads() async throws {
        let cloud = RecordingCloud()
        await cache("Wonderland.epub", "1234567890123456* 1@0#2:16.5% \r\n", in: cloud)
        await cache("Fixture.pdf", "3* 2:100% \n", in: cloud)
        let invalid = [
            "0:2%", "4*garbage", "3*-1:2%", "1*-1@0#0:2%", "1*0@-1#0:2%", "1*0@0#-1:2%",
            "1*1:100.1%", "1*1:-0.1%", "1*1:nan%", "1*1:1e1%", "1*\(Int.max):20%",
            String(repeating: "9", count: 4096) + "*1:3%",
        ]
        for (index, value) in invalid.enumerated() {
            await cache("Bad\(index).pdf", value, in: cloud)
        }
        await cloud.mock.addFile(root + "/Cache/Encoding.epub.po", data: Data([0xff]))
        await cache("Unreadable.pdf", "3*4:17%", in: cloud)
        await cache("LargerThanListing.pdf", "3*4:17%", in: cloud)
        await cloud.setReadFailure(CloudError.notFound(path: root + "/Cache/Unreadable.pdf.po"), for: "Unreadable.pdf.po")
        await cloud.setOversizedRead("LargerThanListing.pdf.po")
        await cloud.mock.setLatency(.milliseconds(15))
        let importer = MoonProgressImporter(cloud: cloud, sync: MockProgressSyncService())
        let books = [
            book("Wonderland.epub", .epub, localFileURL: try fixture("Wonderland", "epub")),
            book("Fixture.pdf", .pdf, localFileURL: try fixture("Fixture", "pdf")),
        ]
        let preview = try await importer.preview(folder: root, library: books, localProgress: [:])
        #expect(preview.unmatched.isEmpty)
        #expect(preview.matches.map(\.imported.percent) == [1, 0.165])
        #expect(preview.matches.first?.imported.locator == BookLocator(
            href: "publication.pdf", type: "application/pdf", locations: .init(totalProgression: 1, position: 3)
        ))
        #expect(preview.matches.last?.imported.updatedAt == earlier)
        #expect(preview.unreadable == 1)
        #expect(await cloud.peakReads == 4)
        #expect(await cloud.mutations == 0)
    }

    enum CacheFailure: CaseIterable {
        case malformed, oversizedListing, oversizedRead, duplicate, unreadable
    }

    @Test(arguments: CacheFailure.allCases)
    func skippedCacheKeepsBackupPosition(_ failure: CacheFailure) async throws {
        let cloud = RecordingCloud()
        try await backup("latest.mrpro", to: cloud, at: backupDate)
        let name = atlasName.uppercased()
        let valid = "1*1@0#2:25%"
        switch failure {
        case .malformed:
            await cache(name, "1*broken", in: cloud, at: later)
        case .oversizedListing:
            await cache(name, valid + String(repeating: " ", count: 4 * 1024), in: cloud, at: later)
        case .oversizedRead:
            await cache(name, valid, in: cloud, at: later)
            await cloud.setOversizedRead(name + ".po")
        case .duplicate:
            await cache(name, valid, in: cloud, at: later)
            await cache(atlasName, valid, in: cloud, at: later)
        case .unreadable:
            await cache(name, valid, in: cloud, at: later)
            await cloud.setReadFailure(CloudError.server(statusCode: 500), for: name + ".po")
        }

        let importer = MoonProgressImporter(cloud: cloud, sync: MockProgressSyncService())
        let preview = try await importer.preview(folder: root, library: [book(atlasName, .epub)], localProgress: [:])
        #expect(preview.matches.map(\.imported.percent) == [0.22])
        #expect(preview.matches.first?.imported.updatedAt == nil)
        #expect(preview.unreadable == (failure == .unreadable ? 1 : 0))
        if failure == .unreadable { #expect(await cloud.readAttempts[name + ".po"] == 2) }
    }

    @Test func retryUsesCachePositionAfterATransientFailure() async throws {
        let cloud = RecordingCloud()
        try await backup("latest.mrpro", to: cloud, at: backupDate)
        let name = atlasName + ".po"
        try await addOverlay(at: later, to: cloud)
        await cloud.setReadFailure(CloudError.server(statusCode: 503), for: name, times: 1)
        let importer = MoonProgressImporter(cloud: cloud, sync: MockProgressSyncService())
        let preview = try await importer.preview(folder: root, library: [book(atlasName, .epub)], localProgress: [:])
        #expect(preview.matches.map(\.imported.percent) == [0.33])
        #expect(preview.matches.first?.imported.updatedAt == later)
        #expect(preview.unreadable == 0)
        #expect(await cloud.readAttempts[name] == 2)
    }

    @Test func cacheReadGoingOfflineFailsPreview() async throws {
        let cloud = RecordingCloud()
        try await backup("latest.mrpro", to: cloud, at: later)
        await cache("Backup.pdf", "1*2:25%", in: cloud)
        await cache("Other.pdf", "1*3:30%", in: cloud)
        await cloud.setReadFailure(CloudError.offline, for: "Backup.pdf.po")
        let importer = MoonProgressImporter(cloud: cloud, sync: MockProgressSyncService())
        await #expect(throws: CloudError.offline) {
            try await importer.preview(folder: root, library: [], localProgress: [:])
        }
        #expect(await cloud.downloads.map(\.path) == [root + "/Backup/latest.mrpro"])
        #expect(await cloud.readAttempts["Backup.pdf.po"] == 1)
    }

    @Test func cancelledCacheReadFailsPreview() async throws {
        let cloud = RecordingCloud()
        await cache("Backup.pdf", "1*2:25%", in: cloud)
        await cloud.setReadFailure(CancellationError(), for: "Backup.pdf.po")
        let importer = MoonProgressImporter(cloud: cloud, sync: MockProgressSyncService())
        await #expect(throws: CancellationError.self) {
            try await importer.preview(folder: root, library: [], localProgress: [:])
        }
    }

    @Test func emptyCacheUsesBackupAndListsOnlyFilesStillOnTheServerAsUnmatched() async throws {
        let cloud = RecordingCloud()
        try await backup("latest.mrpro", to: cloud, at: backupDate)
        await cloud.mock.addFolder(root + "/Cache")
        await cloud.mock.addFile("/Shelf One/Unlisted #1.pdf", data: Data())
        await cloud.mock.addFile("/Shelf One/Paper.mobi", data: Data())
        await cloud.mock.addFolder("/Shelf One/Removed.pdf")
        let atlas = book(atlasName, .epub, path: "/Collection/Cafe\u{301} Atlas.epub")
        let echo = book("Echo.epub", .epub)
        let pocket = book("Pocket.pdf", .pdf)
        let library = [
            book(atlasName, .epub, path: "/collection/" + atlasName),
            book(atlasName, .epub), atlas, echo, pocket, book("Orphan.epub", .epub),
        ]
        let importer = MoonProgressImporter(cloud: cloud, sync: MockProgressSyncService())
        let preview = try await importer.preview(folder: root, library: library, localProgress: [:])
        #expect(preview.sourceDate == backupDate)
        #expect(preview.matches.map(\.id) == [atlas.id, echo.id, pocket.id])
        #expect(preview.matches.map(\.imported.percent) == [0.22, 0.56, 0.44])
        #expect(preview.matches.map(\.imported.serverPath) == [atlasPath, "/Collection/Echo.epub", nil])
        #expect(preview.matches.allSatisfy { $0.imported.updatedAt == nil })
        #expect(preview.unmatched.map(\.fileName) == ["Unlisted #1.pdf"])
        #expect(preview.unmatched.map(\.serverPath) == ["/Shelf One/Unlisted #1.pdf"])
        #expect(preview.unmatched.map(\.percent) == [0.35])
        #expect(await cloud.listAttempts["/Shelf One"] == 1)
        #expect(await cloud.listAttempts["/Missing"] == 1)
        #expect(await cloud.listAttempts["/Collection"] == nil)
        #expect(await cloud.mutations == 0)

        let sources = try await importer.readPositions(in: root)
        #expect(sources.skipped == 3) // One key without a row and two ambiguous Fork positions.
    }

    @Test func sameNamePositionsPreferTheRowWhoseServerPathIsInTheLibrary() async throws {
        let cloud = RecordingCloud()
        try await backup("latest.mrpro", to: cloud, at: backupDate)
        let fork = book("Fork.epub", .epub, path: "/Two/Fork.epub")
        let importer = MoonProgressImporter(cloud: cloud, sync: MockProgressSyncService())
        let preview = try await importer.preview(folder: root, library: [fork], localProgress: [:])
        #expect(preview.matches.map(\.id) == [fork.id])
        #expect(preview.matches.first?.imported.percent == 0.64)
        #expect(preview.matches.first?.imported.serverPath == "/Two/Fork.epub")
    }

    @Test func onlyPreferredRowsDetermineWhetherPositionsAreAmbiguous() async throws {
        let cloud = RecordingCloud()
        let backup = try Data(contentsOf: fixture("preferred-positions", "mrpro"))
        await cloud.mock.addFile(root + "/Backup/latest.mrpro", data: backup, modifiedAt: backupDate)
        let agreed = book("Lantern.epub", .epub)
        let disputed = book("Compass.epub", .epub)
        let importer = MoonProgressImporter(cloud: cloud, sync: MockProgressSyncService())

        let preview = try await importer.preview(folder: root, library: [agreed, disputed], localProgress: [:])
        #expect(preview.matches.map(\.id) == [agreed.id])
        #expect(preview.matches.map(\.imported.percent) == [0.37])
        #expect(preview.matches.map(\.imported.serverPath) == [agreed.source.path])
        #expect(preview.unmatched.isEmpty)

        let sources = try await importer.readPositions(in: root, libraryPaths: [agreed.source.path, disputed.source.path])
        #expect(sources.skipped == 2)
    }

    @Test func cacheSelectsTheServerRowForASharedName() async throws {
        let cloud = RecordingCloud()
        try await backup("latest.mrpro", to: cloud, at: backupDate)
        await cache("ECHO.EPUB", "1*1@0#2:91%", in: cloud, at: later)
        await cache("Fork.epub", "1*1@0#2:92%", in: cloud, at: later)
        let echo = book("Echo.epub", .epub, path: "/Collection/Echo.epub")
        let fork = book("Fork.epub", .epub, path: "/Two/Fork.epub")
        let importer = MoonProgressImporter(cloud: cloud, sync: MockProgressSyncService())
        let preview = try await importer.preview(folder: root, library: [echo, fork], localProgress: [:])
        #expect(preview.matches.map(\.id) == [echo.id, fork.id])
        #expect(preview.matches.map(\.imported.percent) == [0.91, 0.64])
        #expect(preview.matches.map(\.imported.serverPath) == ["/Collection/Echo.epub", "/Two/Fork.epub"])
    }

    @Test func offlineOrCancellationWhileListingABookFolderFailsPreview() async throws {
        let cloud = RecordingCloud()
        try await backup("latest.mrpro", to: cloud, at: backupDate)
        let importer = MoonProgressImporter(cloud: cloud, sync: MockProgressSyncService())
        let library = [book(atlasName, .epub), book("Echo.epub", .epub)]
        await cloud.setListFailure(CloudError.offline, for: "/Shelf One")
        await #expect(throws: CloudError.offline) {
            try await importer.preview(folder: root, library: library, localProgress: [:])
        }
        await cloud.setListFailure(CancellationError(), for: "/Shelf One")
        await #expect(throws: CancellationError.self) {
            try await importer.preview(folder: root, library: library, localProgress: [:])
        }
    }

    @Test func backupGoingOfflineFailsPreview() async throws {
        let cloud = RecordingCloud()
        try await backup("latest.mrpro", to: cloud, at: backupDate)
        await cache("Other.pdf", "1*3:30%", in: cloud)
        await cloud.setListFailure(CloudError.offline, for: root + "/Backup")
        let importer = MoonProgressImporter(cloud: cloud, sync: MockProgressSyncService())
        await #expect(throws: CloudError.offline) {
            try await importer.preview(folder: root, library: [], localProgress: [:])
        }
    }

    @Test func backupIsTheBaseAndOnlyNewerCacheOverlaysIt() async throws {
        let cloud = RecordingCloud()
        try await backup("a-latest.mrpro", to: cloud, at: backupDate)
        await cloud.mock.addFile(root + "/Backup/z-older.mrpro", data: Data(), modifiedAt: earlier)
        await cache("New Arrival.pdf", "1*1:11%", in: cloud)
        await cache("Unknown Arrival.pdf", "1*1:12%", in: cloud)
        let importer = MoonProgressImporter(cloud: cloud, sync: MockProgressSyncService())
        let atlas = book(atlasName, .epub)
        let arrival = book("New Arrival.pdf", .pdf)
        for (date, percent, updatedAt) in [(earlier, 0.22, nil), (backupDate, 0.22, nil), (later, 0.33, later)] {
            try await addOverlay(at: date, to: cloud)
            let preview = try await importer.preview(folder: root, library: [atlas, arrival], localProgress: [:])
            #expect(preview.sourceDate == backupDate)
            #expect(preview.matches.map(\.id) == [atlas.id, arrival.id])
            #expect(preview.matches.map(\.imported.percent) == [percent, 0.11])
            #expect(preview.matches.first?.imported.updatedAt == updatedAt)
            #expect(preview.matches.first?.imported.serverPath == atlasPath)
            #expect(preview.matches.last?.imported.serverPath == nil)
            #expect(preview.unmatched.isEmpty)
        }
        let downloads = await cloud.downloads
        #expect(downloads.count == 3)
        #expect(downloads.allSatisfy { $0.path == root + "/Backup/a-latest.mrpro" })
        #expect(downloads.allSatisfy { !FileManager.default.fileExists(atPath: $0.destination.path) })
        #expect(await cloud.mutations == 0)
    }

    @Test func cacheSurvivesAbsentOversizedOrCorruptBackup() async throws {
        let cloud = RecordingCloud()
        await cache("CacheBook.pdf", "1*1:11%", in: cloud)
        await cache("Unknown.pdf", "1*1:19%", in: cloud)
        let importer = MoonProgressImporter(cloud: cloud, sync: MockProgressSyncService())
        let library = [book("CacheBook.pdf", .pdf), book("Backup.pdf", .pdf)]
        func checkCacheOnly() async throws {
            let preview = try await importer.preview(folder: root, library: library, localProgress: [:])
            #expect(preview.matches.map(\.imported.fileName) == ["CacheBook.pdf"])
            #expect(preview.unmatched.isEmpty)
            #expect(preview.sourceDate == nil)
        }
        try await checkCacheOnly()

        let backupPath = root + "/Backup/Corrupt.mrpro"
        await cloud.mock.addFile(backupPath, data: Data("not a ZIP".utf8), modifiedAt: later)
        await cloud.setOversizedBackup(true)
        try await checkCacheOnly()
        #expect(await cloud.downloads.isEmpty)

        await cloud.setOversizedBackup(false)
        try await checkCacheOnly()
        let download = try #require(await cloud.downloads.first)
        #expect(!FileManager.default.fileExists(atPath: download.destination.path))

        let missingCatalog = try Data(contentsOf: fixture("progress-only", "mrpro"))
        await cloud.mock.addFile(backupPath, data: missingCatalog, modifiedAt: later)
        try await checkCacheOnly()
    }

    @Test func matchesFullNormalizedNamesAndRejectsBothFormatMismatches() async throws {
        let cloud = RecordingCloud()
        await cache("E\u{301}lan.EPUB", "1*0@0#0:80%", in: cloud)
        await cache("Duplicate.pdf", "1*0:10%", in: cloud)
        await cache("Unsupported.mobi", "1*0@0#0:10%", in: cloud)
        await cache("Unsupported.txt", "1*0@0#0:10%", in: cloud)
        await cache("Mismatch.epub", "1*1:1%", in: cloud)
        await cache("Mismatch.pdf", "1*0@0#0:1%", in: cloud)
        await cache("Same Stem.pdf", "1*0:10%", in: cloud)
        let books = [
            book("ÉLAN.epub", .epub), book("Duplicate.pdf", .pdf), book("duplicate.PDF", .pdf),
            book("Unsupported.mobi", .epub), book("Unsupported.txt", .epub),
            book("Mismatch.epub", .epub), book("Mismatch.pdf", .pdf), book("Same Stem.epub", .epub),
        ]
        let preview = try await MoonProgressImporter(cloud: cloud, sync: MockProgressSyncService())
            .preview(folder: root, library: books, localProgress: [:])
        #expect(preview.matches.map(\.book.id) == [books[0].id])
        #expect(preview.unmatched.isEmpty)
    }

    @Test func backupDateNeverAuthorizesOverwriteAndApplyPreservesOrder() async throws {
        let cloud = RecordingCloud()
        try await backup("latest.mrpro", to: cloud, at: later)
        await cache("NoKey.pdf", "1*0:10%", in: cloud)
        let book = book(atlasName, .epub)
        let noKey = Book(source: .init(provider: .nextcloud, path: "/Books/NoKey.pdf"), format: .pdf, title: "NoKey")
        let key = try #require(book.key)
        let current = ReadingProgress(bookKey: key, locator: .init(totalProgression: 0.9),
                                      percent: 0.9, updatedAt: Date(timeIntervalSince1970: 200), deviceName: "Tablet")
        let sync = MockProgressSyncService(localProgress: [key: current])
        let importer = MoonProgressImporter(cloud: cloud, sync: sync)
        let preview = try await importer.preview(folder: root, library: [book, noKey], localProgress: [key: current])
        let match = try #require(preview.matches.first { $0.id == book.id })
        let missingKey = try #require(preview.matches.first { $0.id == noKey.id })
        #expect(match.imported.updatedAt == nil)
        #expect(match.localIsNewer)
        let unapproved = ImportSelection(match: match, sourceName: preview.sourceName)
        #expect(await importer.apply([unapproved]) == [.init(bookID: book.id, outcome: .skipped)])
        #expect(try await sync.progress(for: key) == current)

        var stalePreview = match
        stalePreview.localIsNewer = false
        #expect(await importer.apply([.init(match: stalePreview, sourceName: preview.sourceName)])
                == [.init(bookID: book.id, outcome: .skipped)])
        let results = await importer.apply([
            unapproved, .init(match: missingKey, sourceName: preview.sourceName),
            .init(match: match, sourceName: preview.sourceName, overwriteNewerLocal: true),
        ])
        #expect(results == [
            .init(bookID: book.id, outcome: .skipped),
            .init(bookID: noKey.id, outcome: .failed(message: ProgressImportError.missingBookKey.localizedDescription)),
            .init(bookID: book.id, outcome: .applied),
        ])
        #expect(try await sync.progress(for: key)?.percent == 0.22)
        #expect(await cloud.mutations == 0)
    }

    @Test func chapterLocatorUsesSpineOrderEncodedHrefAndDecodedText() throws {
        let url = try fixture("Wonderland", "epub")
        let original = try Data(contentsOf: url)
        let chapter = try #require(try EPUBChapter.read(from: url, index: 1))
        #expect(chapter.text == "Curiouser & curiouser! cried Alice.")
        let position = try #require(MoonReadingPosition(.preference("1@0#12:18%")))
        #expect(position.locator(localFileURL: url, useEPUBChapterOffsets: true) == BookLocator(
            href: "EPUB/Text/Chapter%20Two.xhtml", type: "application/xhtml+xml",
            locations: .init(progression: 12.0 / 35.0, totalProgression: 0.18)
        ))
        #expect(chapter.progression(at: 35) == 1)
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func unresolvableEPUBCoordinatesFallBackToPercent() throws {
        let url = try fixture("Wonderland", "epub")
        let nonexistent = url.deletingLastPathComponent().appending(path: "DoesNotExist.epub")
        let cases: [(String, URL?)] = [
            ("9@0#0:4%", url), ("1@0#999:4%", url), ("1@1#0:4%", url),
            ("1@0#0:4%", nil), ("1@0#0:4%", nonexistent), ("1@0#0:4%", try fixture("Fixture", "pdf")),
        ]
        for (raw, localFile) in cases {
            let position = try #require(MoonReadingPosition(.preference(raw)))
            #expect(position.locator(localFileURL: localFile, useEPUBChapterOffsets: true) == .init(totalProgression: 0.04))
        }
    }

    private func book(_ name: String, _ format: BookFormat, path: String? = nil, localFileURL: URL? = nil) -> Book {
        Book(key: .init(rawValue: name), source: .init(provider: .nextcloud, path: path ?? "/Books/" + name),
             format: format, title: name, localFileURL: localFileURL)
    }

    private func fixture(_ name: String, _ ext: String) throws -> URL {
        try #require(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures"))
    }

    private func cache(_ name: String, _ contents: String, in cloud: RecordingCloud, at date: Date? = nil) async {
        await cloud.mock.addFile(root + "/Cache/" + name + ".po", data: Data(contents.utf8), modifiedAt: date ?? earlier)
    }

    private func backup(_ name: String, to cloud: RecordingCloud, at date: Date) async throws {
        let data = try Data(contentsOf: fixture("server-paths", "mrpro"))
        await cloud.mock.addFile(root + "/Backup/" + name, data: data, modifiedAt: date)
    }

    private func addOverlay(at date: Date, to cloud: RecordingCloud) async throws {
        let data = try Data(contentsOf: fixture("overlay", "po"))
        await cloud.mock.addFile(root + "/Cache/" + atlasName + ".po", data: data, modifiedAt: date)
    }
}

private actor RecordingCloud: CloudFileService {
    let mock = MockCloudFileService(includeSampleLibrary: false)
    private(set) var downloads: [(path: String, destination: URL)] = []
    private(set) var mutations = 0
    private(set) var peakReads = 0
    private(set) var listAttempts: [String: Int] = [:]
    private(set) var readAttempts: [String: Int] = [:]
    private var activeReads = 0
    private var oversizedBackup = false
    private var readFailures: [String: (error: any Error, times: Int)] = [:]
    private var listFailures: [String: any Error] = [:]
    private var oversizedRead: String?

    func setOversizedBackup(_ value: Bool) { oversizedBackup = value }

    func setReadFailure(_ error: any Error, for name: String, times: Int = .max) {
        readFailures[name] = (error, times)
    }

    func setListFailure(_ error: any Error, for path: String) { listFailures[path] = error }

    func setOversizedRead(_ name: String) { oversizedRead = name }

    func listFolder(at path: String) async throws -> [CloudItem] {
        listAttempts[path, default: 0] += 1
        if let error = listFailures[path] { throw error }
        let items = try await mock.listFolder(at: path)
        guard oversizedBackup else { return items }
        return items.map { item in
            var item = item
            if item.name.hasSuffix(".mrpro") { item.size = Int64(MoonImport.backupSizeLimit) + 1 }
            return item
        }
    }

    func download(_ path: String, to destination: URL, progress: (@Sendable (Double) -> Void)?) async throws {
        downloads.append((path, destination))
        try await mock.download(path, to: destination, progress: progress)
    }

    func readFile(at path: String) async throws -> Data {
        activeReads += 1
        peakReads = max(peakReads, activeReads)
        defer { activeReads -= 1 }
        let data = try await mock.readFile(at: path)
        let name = (path as NSString).lastPathComponent
        readAttempts[name, default: 0] += 1
        if let failure = readFailures[name], readAttempts[name, default: 0] <= failure.times { throw failure.error }
        if name == oversizedRead { return data + Data(repeating: 0x20, count: 4 * 1024) }
        return data
    }

    func writeFile(_ data: Data, to path: String) async throws {
        try rejectMutation()
    }

    func writeFile(_ data: Data, to path: String, condition: WriteCondition) async throws -> String? {
        try rejectMutation()
    }

    func deleteItem(at path: String) async throws {
        try rejectMutation()
    }

    private func rejectMutation() throws -> Never {
        mutations += 1
        Issue.record("MoonImport attempted to mutate cloud storage.")
        throw CloudError.unauthorized
    }
}
