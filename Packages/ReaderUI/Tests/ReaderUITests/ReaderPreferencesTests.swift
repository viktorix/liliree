import Core
import CoreMocks
import Foundation
import ReadiumNavigator
import Testing
@testable import ReaderUI

@MainActor
@Suite struct ReaderPreferencesTests {
    @Test func mapsToEPUBPreferences() {
        var preferences = ReaderPreferences()
        preferences.font = .newYork
        preferences.lineSpacing = .relaxed
        preferences.margins = .compact
        let epub = preferences.epubPreferences(mode: .scroll, dark: true)
        #expect(epub.fontFamily?.rawValue == "ui-serif")
        #expect(epub.lineHeight == 1.8)
        #expect(epub.pageMargins == 0.6)
        #expect(epub.publisherStyles == false)
        #expect(epub.scroll == true)
        #expect(epub.theme == .dark)
        #expect(preferences.epubPreferences(mode: .paged, dark: false).scroll == false)
    }

    @Test func mapsToPDFPreferences() {
        let preferences = ReaderPreferences()
        #expect(preferences.pdfPreferences(mode: .scroll, dark: false).scroll == true)
        #expect(preferences.pdfPreferences(mode: .paged, dark: false).backgroundColor == nil)
        #expect(preferences.pdfPreferences(mode: .paged, dark: true).backgroundColor != nil)
    }

    @Test func themeResolvesAgainstSystem() {
        var preferences = ReaderPreferences()
        #expect(preferences.isDark(systemIsDark: true))
        #expect(!preferences.isDark(systemIsDark: false))
        preferences.theme = .light
        #expect(!preferences.isDark(systemIsDark: true))
        preferences.theme = .dark
        #expect(preferences.isDark(systemIsDark: false))
    }

    @Test func fontSizeStepsStayInRange() {
        var preferences = ReaderPreferences()
        for _ in 0 ..< 3 { preferences.adjustFontSize(by: 1) }
        #expect(preferences.fontSize == 1.3)
        for _ in 0 ..< 100 { preferences.adjustFontSize(by: -1) }
        #expect(preferences.fontSize == ReaderPreferences.fontSizeRange.lowerBound)
        #expect(!preferences.canDecreaseFontSize)
    }

    @Test func oneFontSizeStepChangesSizeByExactlyOneStep() {
        var preferences = ReaderPreferences()
        preferences.adjustFontSize(by: 1)
        #expect(preferences.fontSize == 1.1)
        preferences.adjustFontSize(by: -1)
        #expect(preferences.fontSize == 1.0)

        // Every size on the grid moves by exactly one step, with no floating-point drift.
        let lower = Int((ReaderPreferences.fontSizeRange.lowerBound * 10).rounded())
        let upper = Int((ReaderPreferences.fontSizeRange.upperBound * 10).rounded())
        for tenths in lower ..< upper {
            preferences.fontSize = Double(tenths) / 10
            #expect(preferences.canIncreaseFontSize)
            preferences.adjustFontSize(by: 1)
            #expect(preferences.fontSize == Double(tenths + 1) / 10)
        }
    }

    @Test func fontSizeLimitsHold() {
        var preferences = ReaderPreferences()
        preferences.fontSize = ReaderPreferences.fontSizeRange.upperBound
        #expect(!preferences.canIncreaseFontSize)
        #expect(preferences.canDecreaseFontSize)
        preferences.adjustFontSize(by: 1)
        #expect(preferences.fontSize == ReaderPreferences.fontSizeRange.upperBound)

        preferences.fontSize = ReaderPreferences.fontSizeRange.lowerBound
        #expect(!preferences.canDecreaseFontSize)
        #expect(preferences.canIncreaseFontSize)
        preferences.adjustFontSize(by: -1)
        #expect(preferences.fontSize == ReaderPreferences.fontSizeRange.lowerBound)
    }

    @Test func settingsPersistInUserDefaults() throws {
        let defaults = try #require(UserDefaults(suiteName: "ReaderPreferencesTests-\(UUID().uuidString)"))
        let settings = ReaderSettings(defaults: defaults)
        settings.preferences.defaultReadingMode = .scroll
        settings.preferences.font = .georgia
        let restored = ReaderSettings(defaults: defaults)
        #expect(restored.preferences.defaultReadingMode == .scroll)
        #expect(restored.preferences.font == .georgia)
    }

    @Test func inspectsEPUB() async throws {
        let details = try #require(await PublicationInspector().inspect(fileAt: SampleBooks.epubURL))
        #expect(details.title == "A Small Sample Book")
        #expect(details.author == "Liliree Contributors")
        #expect(details.identifier == SampleBooks.epubIdentifier)
    }

    @Test func inspectsPDFWithFirstPageAsCover() async throws {
        let details = try #require(await PublicationInspector().inspect(fileAt: SampleBooks.pdfURL))
        #expect(details.title == "A Small Sample PDF")
        #expect(details.coverJPEG != nil)
    }

    @Test func readerViewBuilds() throws {
        let book = try #require(SampleBooks.downloaded.first)
        _ = ReaderView(book: book, settings: ReaderSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!), sync: MockProgressSyncService(), device: { DeviceIdentity(id: "sample-iphone", name: "iPhone") }).body
    }
}
