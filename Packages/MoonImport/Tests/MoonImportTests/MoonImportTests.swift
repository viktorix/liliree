import Core
import Foundation
import Testing
@testable import MoonImport

struct MoonImportTests {
    private func fixture(_ name: String) throws -> URL {
        try #require(Bundle.module.url(forResource: name, withExtension: "mrpro", subdirectory: "Fixtures"))
    }

    @Test func readsCatalogFromNumberedDatabaseTag() throws {
        let url = try fixture("invented")
        let original = try Data(contentsOf: url)
        let backup = try MoonImport.openBackup(at: url)
        #expect(backup.books.map(\.fileName) == ["Mallow & Stars.epub", "Paper Telescope.pdf", "Shared.epub", "Loose Leaf.epub", "shared.epub"])
        let book = try #require(backup.books.first)
        #expect(book.path == "/Android/Books/Mallow & Stars.epub")
        #expect(book.title == "Mallow Observatory")
        #expect(book.author == "Ada Quill")
        #expect(book.size == nil)
        #expect(backup.books[1].author == "Éva Lumen")
        #expect(backup.books[2].author == nil)
        #expect(backup.books[3].title == "Loose Leaf")
        #expect(backup.books.allSatisfy { $0.serverPath == nil }) // The old catalog has no downloadUrl column.
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func parsesBookmarksHighlightsAndNotesWithRawCoordinates() throws {
        let backup = try MoonImport.openBackup(at: fixture("invented"))
        let first = try #require(backup.books.first)
        #expect(first.annotations.count == 2)
        let bookmark = try #require(first.annotations.first)
        #expect(bookmark.bookmark == "Watch the third window")
        #expect(bookmark.highlightedText == nil)
        #expect(bookmark.note == nil)
        #expect(bookmark.position == .annotation(chapter: 2, splitIndex: 0, offset: 314))
        let highlight = try #require(first.annotations.last)
        #expect(highlight.bookmark == nil)
        #expect(highlight.highlightedText == "The lantern blinked.")
        #expect(highlight.note == "Plot the next orbit")
        #expect(highlight.highlightLength == 18)
        #expect(highlight.highlightColor == -16_711_936)
        #expect(highlight.timestamp == 1_890_000_000_456)
        #expect(highlight.underline && !highlight.strikethrough)
        #expect(backup.books[3].annotations.first?.strikethrough == true)
        #expect(MoonImport.convertPosition(highlight.position) == nil)
    }

    @Test func positionsRemainIndependentOfTheCatalog() throws {
        let backup = try MoonImport.openBackup(at: fixture("invented"))
        #expect(backup.savedPositions == [
            .init(key: "/android/books/mallow & stars.epub", position: .preference("3.14#8:21@3*5")),
            .init(key: "/android/books/paper telescope.pdf", position: .preference("17:8.5%")),
            .init(key: "/android/books/paper telescope.pdfpdf", position: .preference("mode=1&offset=42")),
        ])
        #expect(MoonImport.convertPosition(backup.savedPositions[0].position) == nil)
        #expect(MoonImport.convertPosition(backup.savedPositions[1].position) == BookLocator(
            href: "publication.pdf", type: "application/pdf",
            locations: .init(totalProgression: 0.085, position: 18)
        ))
        #expect(MoonImport.convertPosition(backup.savedPositions[2].position) == nil)
    }

    @Test func matchingRequiresUniqueFullFileNameOnBothSides() throws {
        let backup = try MoonImport.openBackup(at: fixture("invented"))
        let exact = BookIdentity(key: .init(rawValue: "matched"), fileName: "MALLOW & STARS.EPUB")
        let pdf = BookIdentity(key: nil, fileName: "Paper Telescope.pdf")
        let secondPDF = BookIdentity(key: .init(rawValue: "other"), fileName: "paper telescope.PDF")
        let ambiguousSource = BookIdentity(key: .init(rawValue: "shared"), fileName: "SHARED.epub")
        let sameStem = BookIdentity(key: .init(rawValue: "different-format"), fileName: "Loose Leaf.pdf")
        #expect(backup.matches(to: [exact, pdf, secondPDF, ambiguousSource, sameStem]) == [
            .matched(exact), .ambiguous([pdf, secondPDF]), .ambiguous([ambiguousSource]),
            .noMatch, .ambiguous([ambiguousSource]),
        ])
    }

    @Test func rejectsMissingDatabaseEntry() throws {
        let url = try fixture("missing-catalog")
        #expect(throws: MoonBackupError.missingCatalog) { try MoonImport.openBackup(at: url) }
    }

    @Test func rejectsTruncatedOrCorruptedArchive() throws {
        let original = try Data(contentsOf: fixture("invented"))
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "damaged.mrpro")
        try original.dropLast().write(to: url)
        #expect(throws: MoonBackupError.invalidArchive) { try MoonImport.openBackup(at: url) }

        var modified = original
        let xml = Data("3.14#8:21@3*5".utf8)
        let range = try #require(modified.range(of: xml))
        modified[range.lowerBound] = 0x39
        try modified.write(to: url)
        #expect(throws: MoonBackupError.invalidArchive) { try MoonImport.openBackup(at: url) }
    }
}
