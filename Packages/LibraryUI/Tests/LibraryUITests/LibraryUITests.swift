import Core
import CoreMocks
import Testing
@testable import LibraryUI

@MainActor
@Test func libraryBuildsWithSampleBooks() {
    _ = LibraryView(books: SampleBooks.downloaded) { _ in }.body
}
