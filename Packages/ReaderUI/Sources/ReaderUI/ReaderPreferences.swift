import Core
import Foundation
import Observation
import ReadiumNavigator

/// Reader appearance on this device: typography, theme, and the default reading mode.
///
/// Per device for now. Phase 2 adds "Sync typography across devices", which stores these in
/// `settings.json` in the sync folder.
public struct ReaderPreferences: Codable, Equatable, Sendable {
    public enum Font: String, Codable, CaseIterable, Sendable, Identifiable {
        case system
        case newYork
        case georgia
        case iowan

        public var id: Self { self }

        public var name: String {
            switch self {
            case .system: String(localized: "System", bundle: .module)
            case .newYork: "New York"
            case .georgia: "Georgia"
            case .iowan: "Iowan"
            }
        }
    }

    public enum Theme: String, Codable, CaseIterable, Sendable, Identifiable {
        case system
        case light
        case dark

        public var id: Self { self }

        public var name: String {
            switch self {
            case .system: String(localized: "Auto", bundle: .module)
            case .light: String(localized: "Light", bundle: .module)
            case .dark: String(localized: "Dark", bundle: .module)
            }
        }
    }

    public enum Spacing: String, Codable, CaseIterable, Sendable, Identifiable {
        case compact
        case normal
        case relaxed

        public var id: Self { self }
    }

    public var font: Font = .system
    /// Text size as a multiple of the book's size.
    public var fontSize: Double = 1.0
    public var lineSpacing: Spacing = .normal
    public var margins: Spacing = .normal
    public var theme: Theme = .system
    /// Used by books without a per-book override.
    public var defaultReadingMode: ReadingMode = .paged

    public static let fontSizeRange: ClosedRange<Double> = 0.7 ... 2.5
    public static let fontSizeStep = 0.1

    public init() {}

    public var canDecreaseFontSize: Bool { fontSize > Self.fontSizeRange.lowerBound + 0.001 }
    public var canIncreaseFontSize: Bool { fontSize < Self.fontSizeRange.upperBound - 0.001 }

    public mutating func adjustFontSize(by steps: Int) {
        let value = fontSize + Double(steps) * Self.fontSizeStep
        // Round to the step, so repeated taps don't drift.
        fontSize = min(max((value * 10).rounded() / 10, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
    }
}

// MARK: Readium

extension ReaderPreferences.Font {
    var fontFamily: FontFamily {
        switch self {
        // WebKit's generic families for the system fonts: SF and New York.
        case .system: FontFamily(rawValue: "system-ui")
        case .newYork: FontFamily(rawValue: "ui-serif")
        case .georgia: .georgia
        case .iowan: .iowanOldStyle
        }
    }

    /// For showing each font's name in its own typeface.
    var uiFontName: String? {
        switch self {
        case .system, .newYork: nil
        case .georgia: "Georgia"
        case .iowan: "Iowan Old Style"
        }
    }
}

extension ReaderPreferences {
    func isDark(systemIsDark: Bool) -> Bool {
        switch theme {
        case .system: systemIsDark
        case .light: false
        case .dark: true
        }
    }

    var lineHeight: Double {
        switch lineSpacing {
        case .compact: 1.25
        case .normal: 1.5
        case .relaxed: 1.8
        }
    }

    var pageMargins: Double {
        switch margins {
        case .compact: 0.6
        case .normal: 1.0
        case .relaxed: 1.6
        }
    }

    func epubPreferences(mode: ReadingMode, dark: Bool) -> EPUBPreferences {
        EPUBPreferences(
            fontFamily: font.fontFamily,
            fontSize: fontSize,
            lineHeight: lineHeight,
            pageMargins: pageMargins,
            // Our typography replaces the book's own styles, so the settings always apply.
            publisherStyles: false,
            scroll: mode == .scroll,
            theme: dark ? .dark : .light
        )
    }

    func pdfPreferences(mode: ReadingMode, dark: Bool) -> PDFPreferences {
        PDFPreferences(
            backgroundColor: dark ? Color(hex: "#000000") : nil,
            scroll: mode == .scroll
        )
    }
}

// MARK: Store

/// The device's reader preferences, saved in `UserDefaults`.
@MainActor
@Observable
public final class ReaderSettings {
    public var preferences: ReaderPreferences {
        didSet {
            guard preferences != oldValue, let data = try? JSONEncoder().encode(preferences) else { return }
            defaults.set(data, forKey: Self.key)
            if !applyingSynced { onUserChange?(preferences) }
        }
    }

    /// Called when the user changes a preference, so it can be synced. Not called for
    /// preferences that came from sync (`applySynced`).
    @ObservationIgnored public var onUserChange: (@MainActor (ReaderPreferences) -> Void)?
    @ObservationIgnored private var applyingSynced = false

    /// Uses preferences from sync without reporting them as a user change.
    public func applySynced(_ preferences: ReaderPreferences) {
        applyingSynced = true
        defer { applyingSynced = false }
        self.preferences = preferences
    }

    @ObservationIgnored private let defaults: UserDefaults
    private static let key = "readerPreferences"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        preferences = defaults.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode(ReaderPreferences.self, from: $0) }
            ?? ReaderPreferences()
    }
}
