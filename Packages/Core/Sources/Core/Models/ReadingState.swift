import Foundation

public enum ReadingMode: String, Codable, Sendable, CaseIterable {
    case paged
    case scroll
}

/// A saved reading position, with optional attribution to a Liliree device.
public struct ReadingProgress: Hashable, Codable, Sendable {
    public var bookKey: BookKey
    public var locator: BookLocator
    /// Progress through the whole book, 0...1.
    public var percent: Double
    /// Position index (EPUB position or PDF page), when known.
    public var positionIndex: Int?
    public var updatedAt: Date
    /// Display name of the writing device or the app that supplied an imported position.
    public var deviceName: String
    /// ID of the device that wrote or imported this position. Legacy files may omit it.
    public var deviceID: String?

    public init(bookKey: BookKey, locator: BookLocator, percent: Double, positionIndex: Int? = nil, updatedAt: Date, deviceName: String, deviceID: String? = nil) {
        self.bookKey = bookKey
        self.locator = locator
        self.percent = percent
        self.positionIndex = positionIndex
        self.updatedAt = updatedAt
        self.deviceName = deviceName
        self.deviceID = deviceID
    }

    /// Last write wins, by timestamp.
    public func isNewer(than other: ReadingProgress?) -> Bool {
        guard let other else { return true }
        return updatedAt > other.updatedAt
    }
}

/// "Mark where I stopped."
public struct StopMarker: Hashable, Codable, Sendable {
    public var bookKey: BookKey
    public var locator: BookLocator
    public var createdAt: Date

    public init(bookKey: BookKey, locator: BookLocator, createdAt: Date) {
        self.bookKey = bookKey
        self.locator = locator
        self.createdAt = createdAt
    }
}

/// User edits to a book's metadata. Never written back into the book file.
public struct MetadataOverride: Hashable, Codable, Sendable {
    public var bookKey: BookKey
    public var title: String?
    public var author: String?
    public var series: String?
    public var seriesIndex: Double?
    /// Path of the custom cover image, relative to the sync folder.
    public var customCoverPath: String?
    /// Per-book reading mode. `nil` means "Use default".
    public var readingMode: ReadingMode?
    public var updatedAt: Date

    public init(
        bookKey: BookKey,
        title: String? = nil,
        author: String? = nil,
        series: String? = nil,
        seriesIndex: Double? = nil,
        customCoverPath: String? = nil,
        readingMode: ReadingMode? = nil,
        updatedAt: Date
    ) {
        self.bookKey = bookKey
        self.title = title
        self.author = author
        self.series = series
        self.seriesIndex = seriesIndex
        self.customCoverPath = customCoverPath
        self.readingMode = readingMode
        self.updatedAt = updatedAt
    }
}

/// A user-made collection of books. Named `BookCollection` to avoid clashing with `Swift.Collection`.
public struct BookCollection: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var bookKeys: [BookKey]
    public var updatedAt: Date

    public init(id: UUID = UUID(), name: String, bookKeys: [BookKey] = [], updatedAt: Date) {
        self.id = id
        self.name = name
        self.bookKeys = bookKeys
        self.updatedAt = updatedAt
    }
}
