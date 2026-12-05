import Foundation

/// Whether two storage folders are the same, or one is inside the other.
///
/// The sync folder and library folders must stay apart. Otherwise the sync data
/// (`progress/`, `stats/`, …) would sit among your books, be walked by the library scan, and
/// travel with desktop clients that sync the book folder.
public enum FolderOverlap {
    /// Compares by path component, so `/Books2` isn't inside `/Books`. `/` contains every folder.
    public static func overlaps(_ a: String, _ b: String) -> Bool {
        let first = components(a)
        let second = components(b)
        let shorter = min(first.count, second.count)
        return Array(first.prefix(shorter)) == Array(second.prefix(shorter))
    }

    /// `true` if `path` is `folder` or inside it.
    public static func isInside(_ path: String, _ folder: String) -> Bool {
        let inner = components(path)
        let outer = components(folder)
        return inner.count >= outer.count && Array(inner.prefix(outer.count)) == outer
    }

    private static func components(_ path: String) -> [Substring] {
        path.split(separator: "/", omittingEmptySubsequences: true)
    }
}

/// A folder that overlaps the sync folder or a library folder.
public enum FolderOverlapError: Error, Equatable, LocalizedError {
    /// A sync folder that is, contains or is inside a library folder.
    case syncFolderOverlapsLibrary(String)
    /// A library folder that is, contains or is inside the sync folder.
    case libraryFolderOverlapsSyncFolder(String)

    public var errorDescription: String? {
        switch self {
        case .syncFolderOverlapsLibrary:
            String(localized: "Choose a folder outside your library folders.", bundle: .module)
        case .libraryFolderOverlapsSyncFolder:
            String(localized: "Choose a folder outside your sync folder.", bundle: .module)
        }
    }
}
