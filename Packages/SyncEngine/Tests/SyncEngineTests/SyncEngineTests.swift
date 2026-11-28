import Core
import CoreMocks
import Testing
@testable import SyncEngine

@Test func packageLinksAgainstCore() {
    #expect(BookFormat(fileName: "a.epub") == .epub)
}
