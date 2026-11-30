import Foundation
import Testing
import UIKit
@testable import ReaderUI

@Suite struct VoiceOverPagingTests {
    // MARK: Direction

    @Test(arguments: [
        (UIAccessibilityScrollDirection.left, PageTurn.forward),
        (.down, .forward),
        (.next, .forward),
        (.right, .backward),
        (.up, .backward),
        (.previous, .backward),
    ])
    func mapsDirectionToTurn(direction: UIAccessibilityScrollDirection, turn: PageTurn) {
        #expect(VoiceOverPaging.turn(for: direction) == turn)
    }

    @Test func onlyNextAndPreviousAreContinuousReading() {
        #expect(VoiceOverPaging.isContinuousReading(.next))
        #expect(VoiceOverPaging.isContinuousReading(.previous))
        for direction: UIAccessibilityScrollDirection in [.left, .right, .up, .down] {
            #expect(!VoiceOverPaging.isContinuousReading(direction))
        }
    }

    // MARK: One screen

    /// A 3,000-point chapter in an 800-point view with 34-point insets: 732 points of text show.
    private func chapter(at offset: CGFloat) -> VoiceOverPaging.ScrollGeometry {
        .init(offset: offset, viewportHeight: 800, contentHeight: 3000, insetTop: 34, insetBottom: 34)
    }

    @Test func forwardMovesOneScreen() {
        #expect(VoiceOverPaging.screenOffset(chapter(at: -34), turn: .forward) == 698)
    }

    @Test func backwardMovesOneScreen() {
        #expect(VoiceOverPaging.screenOffset(chapter(at: 1430), turn: .backward) == 698)
    }

    @Test func lastScreenStopsAtTheEndOfTheChapter() {
        // The bottom is 3000 - 800 + 34 = 2234.
        #expect(VoiceOverPaging.screenOffset(chapter(at: 2000), turn: .forward) == 2234)
    }

    @Test func firstScreenStopsAtTheStartOfTheChapter() {
        #expect(VoiceOverPaging.screenOffset(chapter(at: 300), turn: .backward) == -34)
    }

    @Test func chapterEdgesReturnNil() {
        #expect(VoiceOverPaging.screenOffset(chapter(at: 2234), turn: .forward) == nil)
        #expect(VoiceOverPaging.screenOffset(chapter(at: 2233.5), turn: .forward) == nil)
        #expect(VoiceOverPaging.screenOffset(chapter(at: -34), turn: .backward) == nil)
    }

    @Test func shortChapterHasNoScreenToScroll() {
        let short = VoiceOverPaging.ScrollGeometry(offset: -34, viewportHeight: 800, contentHeight: 400, insetTop: 34, insetBottom: 34)
        #expect(VoiceOverPaging.screenOffset(short, turn: .forward) == nil)
        #expect(VoiceOverPaging.screenOffset(short, turn: .backward) == nil)
    }

    // MARK: Book edges

    @Test func bookEdges() {
        #expect(VoiceOverPaging.isBookEdge(turn: .forward, chapterIndex: 4, chapterCount: 5))
        #expect(!VoiceOverPaging.isBookEdge(turn: .forward, chapterIndex: 3, chapterCount: 5))
        #expect(VoiceOverPaging.isBookEdge(turn: .backward, chapterIndex: 0, chapterCount: 5))
        #expect(!VoiceOverPaging.isBookEdge(turn: .backward, chapterIndex: 1, chapterCount: 5))
        #expect(VoiceOverPaging.isBookEdge(turn: .forward, chapterIndex: 0, chapterCount: 1))
    }

    @Test func unknownChapterIsNotAnEdge() {
        #expect(!VoiceOverPaging.isBookEdge(turn: .forward, chapterIndex: nil, chapterCount: 5))
        #expect(!VoiceOverPaging.isBookEdge(turn: .backward, chapterIndex: nil, chapterCount: 5))
    }

    // MARK: Announcement

    private let english = Locale(identifier: "en_US")

    @Test func announcesPageOfTotal() {
        let text = VoiceOverPaging.announcement(position: 12, total: 240, totalProgression: 0.05, locale: english)
        #expect(text == "Page 12 of 240")
    }

    @Test func announcesPercentageWhenPagesAreUnknown() {
        let text = VoiceOverPaging.announcement(position: 12, total: nil, totalProgression: 0.43, locale: english)
        #expect(text == "43% through the book")
    }

    @Test func announcesPercentageWhenPositionIsOutOfRange() {
        #expect(VoiceOverPaging.announcement(position: 0, total: 10, totalProgression: 0, locale: english) == "0% through the book")
        #expect(VoiceOverPaging.announcement(position: 11, total: 10, totalProgression: 1, locale: english) == "100% through the book")
    }

    @Test func announcesNothingWhenNothingIsKnown() {
        #expect(VoiceOverPaging.announcement(position: nil, total: nil, totalProgression: nil, locale: english) == nil)
    }
}
