import Foundation

/// A position in a publication, in the shape of a Readium `Locator`
/// (https://readium.org/architecture/models/locators/).
///
/// `Core` doesn't depend on Readium. This type encodes to the same JSON as Readium's
/// `Locator`, so `ReaderUI` converts with `Locator(jsonString:)` / `locator.jsonString`.
/// An empty href and type with only total progression represents a percent-only import.
public struct BookLocator: Hashable, Codable, Sendable {
    public struct Locations: Hashable, Codable, Sendable {
        public var fragments: [String]?
        /// Progression within the resource, 0...1.
        public var progression: Double?
        /// Progression within the whole publication, 0...1.
        public var totalProgression: Double?
        /// 1-based position index in the publication (EPUB position or PDF page).
        public var position: Int?

        public init(fragments: [String]? = nil, progression: Double? = nil, totalProgression: Double? = nil, position: Int? = nil) {
            self.fragments = fragments
            self.progression = progression
            self.totalProgression = totalProgression
            self.position = position
        }
    }

    public struct Text: Hashable, Codable, Sendable {
        public var before: String?
        public var highlight: String?
        public var after: String?

        public init(before: String? = nil, highlight: String? = nil, after: String? = nil) {
            self.before = before
            self.highlight = highlight
            self.after = after
        }
    }

    public var href: String
    /// Media type of the resource, e.g. `application/xhtml+xml`.
    public var type: String
    public var title: String?
    public var locations: Locations
    public var text: Text?

    public init(href: String, type: String, title: String? = nil, locations: Locations = .init(), text: Text? = nil) {
        self.href = href
        self.type = type
        self.title = title
        self.locations = locations
        self.text = text
    }
}

extension BookLocator {
    /// A percent-only import. Resolve with Readium's `publication.locate(progression:)` on open.
    public init(totalProgression: Double) {
        self.init(href: "", type: "", locations: .init(totalProgression: totalProgression))
    }

    /// The progression ReaderUI should resolve before passing the locator to Readium.
    public var unresolvedTotalProgression: Double? {
        guard href.isEmpty, type.isEmpty else { return nil }
        return locations.totalProgression
    }

    public init(jsonString: String) throws {
        self = try JSONDecoder().decode(BookLocator.self, from: Data(jsonString.utf8))
    }

    public func jsonString() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }
}
