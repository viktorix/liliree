import Core
import CoreMocks
import Testing
@testable import CloudClient

@Test func packageLinksAgainstCore() {
    #expect(BookFormat(fileName: "a.epub") == .epub)
}
