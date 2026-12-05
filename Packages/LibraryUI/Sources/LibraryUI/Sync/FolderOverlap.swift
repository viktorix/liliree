import Foundation

/// Keeps the sync folder and library folders apart.
///
/// A library folder can't **be** the sync folder or sit **inside** it: books would sit among
/// the sync data (`progress/`, `stats/`, …), and desktop clients syncing that folder would carry
/// both. A library folder that **contains** the sync folder is fine, including Home (`/`) with
/// the default `/.liliree`: the library scan never walks into the sync folder.
public enum FolderOverlap {
    /// `true` if the library folder is the sync folder or inside it. Compared by path
    /// component, so `/Sync2` isn't inside `/Sync`.
    public static func conflicts(libraryFolder: String, syncFolder: String) -> Bool {
        isInside(libraryFolder, syncFolder)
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

/// A library folder that is the sync folder or inside it, from either side.
public enum FolderOverlapError: Error, Equatable, LocalizedError {
    /// A sync folder that is a library folder or contains one.
    case syncFolderOverlapsLibrary(String)
    /// A library folder that is the sync folder or is inside it.
    case libraryFolderOverlapsSyncFolder(String)

    public var errorDescription: String? {
        switch self {
        case .syncFolderOverlapsLibrary:
            String(localized: "Choose a folder that isn't a library folder and doesn't contain one.", bundle: .module)
        case .libraryFolderOverlapsSyncFolder:
            String(localized: "Choose a folder that isn't your sync folder or inside it.", bundle: .module)
        }
    }
}
