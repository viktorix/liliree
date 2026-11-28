import Core
import CoreMocks
import Foundation
@preconcurrency import ReadiumShared
import Testing
@testable import ReaderUI

/// Phase 0 Readium check: an EPUB and a PDF open.
@MainActor
@Suite struct ReadiumTests {
    @Test func opensEPUB() async throws {
        let publication = try await PublicationLoader().open(fileAt: SampleBooks.epubURL)
        #expect(publication.metadata.title == "A Small Sample Book")
        #expect(publication.metadata.identifier == SampleBooks.epubIdentifier)
        #expect(publication.readingOrder.count == 2)
        let positions = try await publication.positions().get()
        #expect(!positions.isEmpty)
    }

    @Test func opensPDF() async throws {
        let publication = try await PublicationLoader().open(fileAt: SampleBooks.pdfURL)
        #expect(publication.metadata.title == "A Small Sample PDF")
        let positions = try await publication.positions().get()
        #expect(positions.count == 3)
    }

    @Test func notDownloadedBookFails() async {
        let book = Book(source: .init(provider: .nextcloud, path: "/x.epub"), format: .epub, title: "x")
        await #expect(throws: ReaderError.self) { try await PublicationLoader().open(book) }
    }

    @Test func locatorRoundTripsThroughCore() async throws {
        let publication = try await PublicationLoader().open(fileAt: SampleBooks.epubURL)
        let readium = try #require(try await publication.positions().get().last)
        let core = try BookLocator(readium)
        #expect(core.locations.position == readium.locations.position)
        let back = try #require(try Locator(core))
        #expect(back == readium)
    }
}
