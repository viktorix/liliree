import Core
import LibraryUI
import ReaderUI
import SwiftUI

/// Settings → Sync: typography sync, the sync folder, and local sync issues when there are
/// any. Signed in only.
struct SyncSettingsSection: View {
    let configuration: SyncConfiguration
    let library: LibraryStore
    let sync: SyncController
    let typography: TypographySync

    @State private var choosingFolder = false
    @State private var proposedFolder: String?
    @State private var folderMessage: String?
    @State private var changingFolder = false

    var body: some View {
        Section {
            typographyToggle
            folderButton
            if !sync.localIssuePaths.isEmpty {
                // Quiet, like Apple Books: one row here, no badges or alerts anywhere else.
                NavigationLink {
                    LocalSyncIssuesScreen(library: library, sync: sync)
                } label: {
                    Text(LocalSyncIssues.summary)
                }
            }
        } header: {
            Text("Sync")
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Text("Sync Typography uses the same font, size, spacing, margins, theme and reading mode on your devices that have it turned on.")
                if let message = typography.message { Text(message) }
                if let folderMessage { Text(folderMessage) }
            }
        }
    }

    // Presentations are attached to their rows: on a Section, SwiftUI repeats them on every row.

    private var typographyToggle: some View {
        Toggle("Sync Typography", isOn: Binding(
            get: { configuration.syncTypography || typography.choice != nil },
            set: { on in Task { await typography.setOn(on) } }
        ))
        .disabled(typography.isWorking)
        .confirmationDialog(
            "Use your synced reading settings, or keep this device's?",
            isPresented: Binding(get: { typography.choice != nil }, set: { if !$0 { typography.cancelChoice() } }),
            titleVisibility: .visible
        ) {
            Button("Use Synced Settings") { Task { await typography.choose(useSynced: true) } }
            Button("Keep This Device's") { Task { await typography.choose(useSynced: false) } }
            Button("Cancel", role: .cancel) { typography.cancelChoice() }
        }
    }

    private var folderButton: some View {
        Button {
            folderMessage = nil
            choosingFolder = true
        } label: {
            LabeledContent("Sync Folder", value: configuration.folderPath)
        }
        .disabled(changingFolder)
        .sheet(isPresented: $choosingFolder) {
            FolderPicker(
                store: library,
                purpose: .sync(current: configuration.folderPath) { proposedFolder = $0 },
                isPresented: $choosingFolder
            )
        }
        .confirmationDialog(
            "Change Sync Folder?",
            isPresented: Binding(get: { proposedFolder != nil }, set: { if !$0 { proposedFolder = nil } }),
            titleVisibility: .visible,
            presenting: proposedFolder
        ) { folder in
            Button("Use \(folder)") { change(to: folder) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Sync will use a different folder. Your data in the old folder stays there.")
        }
    }

    private func change(to folder: String) {
        changingFolder = true
        Task {
            defer { changingFolder = false }
            do {
                try await sync.changeSyncFolder(to: folder, libraryFolders: library.folders)
            } catch {
                folderMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }
}

/// The affected books and files for the account's current local sync issues, and Try Again.
private struct LocalSyncIssuesScreen: View {
    let library: LibraryStore
    let sync: SyncController
    @State private var retrying = false

    var body: some View {
        LocalSyncIssuesView(
            items: LocalSyncIssues.items(for: sync.localIssuePaths, books: library.books),
            isRetrying: retrying
        ) {
            retrying = true
            Task {
                await sync.retryLocalIssues()
                retrying = false
            }
        }
    }
}
