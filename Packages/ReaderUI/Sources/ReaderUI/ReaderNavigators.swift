import ObjectiveC
import ReadiumNavigator
import UIKit

/// Lets the reader handle VoiceOver scrolls before Readium's navigators do.
///
/// VoiceOver sends `accessibilityScroll(_:)` up the view hierarchy from the focused text, and
/// the navigator gets it before the reader's own views. A handler answers with `true` (moved),
/// `false` (can't move, so VoiceOver plays its boundary sound), or `nil` to leave the scroll
/// to Readium.
typealias AccessibilityScrollHandler = (UIAccessibilityScrollDirection) -> Bool?

/// Readium's PDF navigator, with VoiceOver scrolls that PDFKit passes on handed to the reader.
final class ReaderPDFNavigatorViewController: PDFNavigatorViewController {
    var accessibilityScrollHandler: AccessibilityScrollHandler?

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        accessibilityScrollHandler?(direction) ?? super.accessibilityScroll(direction)
    }
}

/// The EPUB navigator can't be subclassed outside Readium: its designated initializer is
/// private. So its own `accessibilityScroll(_:)` is exchanged, once, for one that asks
/// `accessibilityScrollHandler` first and otherwise runs Readium's. Without a handler, it
/// behaves exactly as before.
extension EPUBNavigatorViewController {
    var accessibilityScrollHandler: AccessibilityScrollHandler? {
        get { (objc_getAssociatedObject(self, &handlerKey) as? HandlerBox)?.handler }
        set {
            Self.installAccessibilityScrollHook()
            objc_setAssociatedObject(self, &handlerKey, newValue.map(HandlerBox.init), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }

    private static func installAccessibilityScrollHook() {
        guard !hookInstalled else { return }
        hookInstalled = true
        let cls: AnyClass = EPUBNavigatorViewController.self
        guard
            let original = class_getInstanceMethod(cls, #selector(accessibilityScroll(_:))),
            let replacement = class_getInstanceMethod(cls, #selector(liliree_accessibilityScroll(_:)))
        else { return }
        // Adds the method to this class first if only UIKit's inherited one exists, so the
        // exchange never touches `UIViewController`.
        if class_addMethod(cls, #selector(accessibilityScroll(_:)), method_getImplementation(replacement), method_getTypeEncoding(replacement)) {
            class_replaceMethod(cls, #selector(liliree_accessibilityScroll(_:)), method_getImplementation(original), method_getTypeEncoding(original))
        } else {
            method_exchangeImplementations(original, replacement)
        }
    }

    /// After the exchange, calling this runs Readium's original implementation.
    @objc private func liliree_accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        if let handled = accessibilityScrollHandler?(direction) { return handled }
        return liliree_accessibilityScroll(direction)
    }
}

@MainActor private var hookInstalled = false
nonisolated(unsafe) private var handlerKey: UInt8 = 0

private final class HandlerBox {
    let handler: AccessibilityScrollHandler
    init(_ handler: @escaping AccessibilityScrollHandler) { self.handler = handler }
}
