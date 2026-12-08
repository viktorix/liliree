import Core
import Foundation
import UIKit

/// Local sync issues in plain words, for Settings. Never shows a path or a book key.
///
/// The engine reports paths inside its local store: `<kind>/<book key>.json` for a book's
/// progress, marker, metadata, stats, identity or link, and `shared.json` for the library
/// folder list, typography and sync bookkeeping.
public enum LocalSyncIssues {
    /// What a row says.
    public enum Item: Hashable, Sendable {
        /// A book in the library, by title.
        case book(String)
        /// A book that isn't in the library on this device (or has no key here yet).
        case bookData
        /// Shared sync files: library folders, typography, bookkeeping.
        case syncSettings

        public var title: String {
            switch self {
            case let .book(title): title
            case .bookData: String(localized: "Book data", bundle: .module)
            case .syncSettings: String(localized: "Sync settings", bundle: .module)
            }
        }
    }

    /// The Settings row: "Some sync data couldn't be saved on this iPhone." (or iPad).
    @MainActor
    public static var summary: String {
        String(localized: "Some sync data couldn't be saved on this \(UIDevice.current.model).", bundle: .module)
    }

    private static let bookFolders: Set<String> = ["progress", "markers", "metadata", "stats", "identities", "links"]

    /// One row per affected book or kind, without repeats: books by title, then "Book data",
    /// then "Sync settings".
    public static func items(for paths: [String], books: [Book]) -> [Item] {
        var titles: [String: String] = [:]
        for book in books {
            if let key = book.key?.rawValue, titles[key] == nil { titles[key] = book.title }
        }
        var found: [String] = []
        var bookData = false
        var syncSettings = false
        for path in paths {
            let parts = path.split(separator: "/", omittingEmptySubsequences: true)
            guard parts.count >= 2, bookFolders.contains(String(parts[0])) else {
                syncSettings = true
                continue
            }
            let key = (String(parts[1]) as NSString).deletingPathExtension
            if let title = titles[key] {
                if !found.contains(title) { found.append(title) }
            } else {
                bookData = true
            }
        }
        var items = found.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map(Item.book)
        if bookData { items.append(.bookData) }
        if syncSettings { items.append(.syncSettings) }
        return items
    }
}
