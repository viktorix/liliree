import Core
import CoreMocks
import Testing
@testable import MoonImport

@Test func packageLinksAgainstCore() {
    #expect(BookFormat(fileName: "a.epub") == .epub)
}
