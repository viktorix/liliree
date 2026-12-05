import Foundation

/// The shared `settings.json` file. Raw values and defaults match ReaderUI's local preferences.
/// Last write wins by `updatedAt`; a missing timestamp is older than every date.
public struct SyncedReaderSettings: VersionedSyncFile, Hashable {
    /// The reader's typeface.
    public enum Font: String, Codable, Sendable, CaseIterable {
        case system, newYork, georgia, iowan
    }

    /// The reader's color scheme.
    public enum Theme: String, Codable, Sendable, CaseIterable {
        case system, light, dark
    }

    /// The presets for line spacing and page margins.
    public enum Spacing: String, Codable, Sendable, CaseIterable {
        case compact, normal, relaxed
    }

    public static let supportedSchemaVersion = 1
    public static let fontSizeRange: ClosedRange<Double> = 0.7 ... 2.5

    /// When the preferences were last saved; nil for undated files.
    public var updatedAt: Date?

    public let schemaVersion: Int
    public var font: Font
    public var fontSize: Double {
        didSet { fontSize = Self.normalizedFontSize(fontSize) }
    }
    public var lineSpacing: Spacing
    public var margins: Spacing
    public var theme: Theme
    public var defaultReadingMode: ReadingMode

    public init(
        font: Font = .system,
        fontSize: Double = 1,
        lineSpacing: Spacing = .normal,
        margins: Spacing = .normal,
        theme: Theme = .system,
        defaultReadingMode: ReadingMode = .paged,
        updatedAt: Date? = nil
    ) {
        self.updatedAt = updatedAt
        schemaVersion = Self.supportedSchemaVersion
        self.font = font
        self.fontSize = Self.normalizedFontSize(fontSize)
        self.lineSpacing = lineSpacing
        self.margins = margins
        self.theme = theme
        self.defaultReadingMode = defaultReadingMode
    }

    /// Last write wins; nil timestamps tie, and dated values always beat undated ones.
    public func isNewer(than other: SyncedReaderSettings?) -> Bool {
        guard let other else { return true }
        guard let updatedAt else { return false }
        guard let previous = other.updatedAt else { return true }
        return updatedAt > previous
    }

    private enum CodingKeys: CodingKey {
        case updatedAt, schemaVersion, font, fontSize, lineSpacing, margins, theme, defaultReadingMode
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        updatedAt = try values.decodeIfPresent(Date.self, forKey: .updatedAt)
        schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
        font = try values.decodeIfPresent(String.self, forKey: .font).flatMap(Font.init(rawValue:)) ?? .system
        fontSize = Self.normalizedFontSize(try values.decodeIfPresent(Double.self, forKey: .fontSize) ?? 1)
        lineSpacing = try values.decodeIfPresent(String.self, forKey: .lineSpacing).flatMap(Spacing.init(rawValue:)) ?? .normal
        margins = try values.decodeIfPresent(String.self, forKey: .margins).flatMap(Spacing.init(rawValue:)) ?? .normal
        theme = try values.decodeIfPresent(String.self, forKey: .theme).flatMap(Theme.init(rawValue:)) ?? .system
        defaultReadingMode = try values.decodeIfPresent(String.self, forKey: .defaultReadingMode)
            .flatMap(ReadingMode.init(rawValue:)) ?? .paged
    }

    private static func normalizedFontSize(_ size: Double) -> Double {
        guard size.isFinite else { return 1 }
        return min(max(size, fontSizeRange.lowerBound), fontSizeRange.upperBound)
    }
}
