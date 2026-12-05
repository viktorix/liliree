import Core
import Foundation

/// Keeps the library folder list in `library.json`.
///
/// - After a launch pull, the synced list wins. The engine has already weighed this device's
///   pending changes against the server's, so `library()` is the answer.
/// - When the user adds or removes a folder, the new list is saved.
/// - Applying the synced list never saves it back.
@MainActor
public enum LibraryFolderSync {
    /// Applies the synced folder list after `pullOnLaunch`.
    ///
    /// With nothing synced yet, this device's folders are published, but only when the server
    /// is known to have no `library.json` (`serverHasLibrary` returns `false`). If that can't be
    /// told, for example offline, nothing is saved: a save stamped now could replace another
    /// device's list that this device just couldn't read.
    public static func afterLaunch(
        library: LibraryStore,
        sync: any ProgressSyncService,
        serverHasLibrary: () async -> Bool?
    ) async {
        let synced: SyncedLibrary?
        do {
            synced = try await sync.library()
        } catch {
            return
        }
        if let synced {
            await library.applySyncedFolders(synced.folders)
            return
        }
        guard !library.folders.isEmpty, await serverHasLibrary() == false else { return }
        try? await sync.save(SyncedLibrary(folders: library.folders))
    }

    /// Saves folders the user edited.
    public static func saveEdited(_ folders: [String], to sync: any ProgressSyncService) async {
        // A failed local save is reported by the engine at flush; the folder list on this device
        // is already updated.
        try? await sync.save(SyncedLibrary(folders: folders))
    }
}
