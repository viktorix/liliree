import Foundation
import UIKit

/// A page turn asked for by VoiceOver.
enum PageTurn: Equatable {
    case forward
    case backward
}

/// The decisions behind VoiceOver page turns, kept free of UIKit views so they can be tested.
///
/// Readium switches EPUBs to scroll mode while VoiceOver runs, because its paginated layout
/// breaks the screen reader. A "page" is then one screen of the chapter. Moving past the last
/// screen goes into the next chapter, and before the first screen into the previous one.
enum VoiceOverPaging {
    /// Maps a VoiceOver scroll to a page turn.
    ///
    /// A three-finger swipe left reveals what comes next, so it turns forward. Up and down come
    /// from three-finger swipes at a chapter's edge. `next` and `previous` come from read all
    /// reaching the end of the content.
    static func turn(for direction: UIAccessibilityScrollDirection) -> PageTurn? {
        switch direction {
        case .left, .down, .next: .forward
        case .right, .up, .previous: .backward
        @unknown default: nil
        }
    }

    /// Whether the scroll comes from read all (two-finger swipe down) reaching the end of the
    /// content, rather than from a three-finger swipe.
    static func isContinuousReading(_ direction: UIAccessibilityScrollDirection) -> Bool {
        direction == .next || direction == .previous
    }

    /// A vertical scroll position within one chapter.
    struct ScrollGeometry: Equatable {
        /// `contentOffset.y`.
        var offset: CGFloat
        /// `bounds.height`.
        var viewportHeight: CGFloat
        /// `contentSize.height`.
        var contentHeight: CGFloat
        /// `adjustedContentInset.top` and `.bottom`.
        var insetTop: CGFloat = 0
        var insetBottom: CGFloat = 0

        var minOffset: CGFloat { -insetTop }
        var maxOffset: CGFloat { max(minOffset, contentHeight - viewportHeight + insetBottom) }
        /// One screen of text: the visible height inside the insets.
        var pageHeight: CGFloat { max(1, viewportHeight - insetTop - insetBottom) }
    }

    /// The offset one screen forward or back, or `nil` at the chapter's edge.
    ///
    /// The last screen stops at the end of the chapter instead of scrolling past it.
    static func screenOffset(_ geometry: ScrollGeometry, turn: PageTurn) -> CGFloat? {
        // A point of slack, so a rounded offset still counts as the edge.
        let slack: CGFloat = 1
        switch turn {
        case .forward:
            guard geometry.offset < geometry.maxOffset - slack else { return nil }
            return min(geometry.offset + geometry.pageHeight, geometry.maxOffset)
        case .backward:
            guard geometry.offset > geometry.minOffset + slack else { return nil }
            return max(geometry.offset - geometry.pageHeight, geometry.minOffset)
        }
    }

    /// Whether a turn would leave the book: forward from the last chapter or back from the
    /// first. `chapterIndex` is the position of the current resource in the reading order.
    static func isBookEdge(turn: PageTurn, chapterIndex: Int?, chapterCount: Int) -> Bool {
        guard let chapterIndex else { return false }
        switch turn {
        case .forward: return chapterIndex >= chapterCount - 1
        case .backward: return chapterIndex <= 0
        }
    }

    /// What VoiceOver says after a page turn: "Page 12 of 240", or the percentage read when
    /// the pages aren't known yet. `nil` when neither is known.
    static func announcement(
        position: Int?,
        total: Int?,
        totalProgression: Double?,
        locale: Locale = .current
    ) -> String? {
        if let position, let total, total > 0, (1 ... total).contains(position) {
            return String(localized: "Page \(position) of \(total)", bundle: .module, locale: locale)
        }
        if let totalProgression {
            let percent = min(max(totalProgression, 0), 1)
                .formatted(.percent.precision(.fractionLength(0)).locale(locale))
            return String(localized: "\(percent) through the book", bundle: .module, locale: locale)
        }
        return nil
    }

    /// Focuses the first block of text that shows on screen, so VoiceOver starts reading at the
    /// top of the new page. It returns `true` when it found one.
    ///
    /// Blocks without a `tabindex` get a temporary one, removed when they lose focus.
    static let focusTopOfPageScript = """
    (function () {
      var blocks = document.querySelectorAll(
        'p, h1, h2, h3, h4, h5, h6, li, blockquote, pre, figcaption, dt, dd, th, td, img'
      );
      for (var i = 0; i < blocks.length; i++) {
        var el = blocks[i];
        var r = el.getBoundingClientRect();
        if (r.height > 0 && r.bottom > 1 && r.top < window.innerHeight) {
          if (!el.hasAttribute('tabindex')) {
            el.setAttribute('tabindex', '-1');
            el.addEventListener('blur', function () { this.removeAttribute('tabindex'); }, { once: true });
          }
          el.focus({ preventScroll: true });
          return true;
        }
      }
      return false;
    })();
    """
}
