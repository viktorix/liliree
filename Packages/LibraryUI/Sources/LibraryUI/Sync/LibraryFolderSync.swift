import Core
import Foundation

/// Keeps the library folder list in `library.json`.
///
/// **Joining.** The first time a device syncs its folder list for an account, nothing it set
/// up is lost because another device synced first:
/// - the server has a list: this device uses the union of both, and saves it so the other
///   devices get this device's folders too;
/// - the server is known to have none: this device publishes its own list;
/// - the server can't be checked (offline): nothing happens, and the device joins later.
///
/// **After joining**, the synced list wins, including removals. The engine has already weighed
/// this device's pending changes against the server's, so `library()` is the answer. Removing
/// a folder deletes this device's downloaded copies of its books; the server keeps the books.
///
/// User edits are saved; applying a synced list is never saved back. A synced folder that is
/// this device's sync folder or inside it is skipped on this device.
@MainActor
public enum LibraryFolderSync {
    public struct Outcome: Equatable, Sendable {
        /// This device has now applied or published a synced list.
        public var joined: Bool
        /// Synced folders not used on this device because they're its sync folder or inside it.
        public var skipped: [String]
    }

    /// Applies the synced folder list after `pullOnLaunch`.
    ///
    /// - Parameters:
    ///   - joined: Whether this device already joined folder-list sync for the account and sync folder.
    ///   - syncFolder: This device's sync folder. Synced folders that are it or inside it are skipped.
    ///   - serverHasLibrary: Whether the sync folder has `library.json`; `nil` if unknown.
    public static func afterLaunch(
        library: LibraryStore,
        sync: any ProgressSyncService,
        joined: Bool,
        syncFolder: String?,
        serverHasLibrary: () async -> Bool?
    ) async -> Outcome {
        let synced: SyncedLibrary?
        do {
            synced = try await sync.library()
        } catch {
            return Outcome(joined: joined, skipped: [])
        }
        let local = library.folders

        guard let synced else {
            if joined { return Outcome(joined: true, skipped: []) }
            // Publishing a list stamped now could replace another device's list that this
            // device couldn't read. Only when the server is known to have none.
            guard await serverHasLibrary() == false else { return Outcome(joined: false, skipped: []) }
            if !local.isEmpty { try? await sync.save(SyncedLibrary(folders: local)) }
            return Outcome(joined: true, skipped: [])
        }

        let incoming = Set(synced.folders.map(LibraryStore.normalize))
        // This device's own folders are never skipped: they were set up here.
        let skipped = incoming.filter { folder in
            !local.contains(folder) && syncFolder.map { FolderOverlap.conflicts(libraryFolder: folder, syncFolder: $0) } == true
        }.sorted()

        if joined {
            await library.applySyncedFolders(Array(incoming.subtracting(skipped)))
            return Outcome(joined: true, skipped: skipped)
        }

        // First sync on this device: keep its folders and add the synced ones.
        let union = incoming.union(local)
        await library.applySyncedFolders(Array(union.subtracting(skipped)))
        if union != incoming {
            // Includes skipped folders: they belong to the other devices.
            try? await sync.save(SyncedLibrary(folders: union.sorted()))
        }
        return Outcome(joined: true, skipped: skipped)
    }

    /// Saves folders the user edited.
    public static func saveEdited(_ folders: [String], to sync: any ProgressSyncService) async {
        // A failed local save is reported by the engine at flush; the folder list on this device
        // is already updated.
        try? await sync.save(SyncedLibrary(folders: folders))
    }
}
