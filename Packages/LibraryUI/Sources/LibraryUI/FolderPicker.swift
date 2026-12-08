import Core
import CoreMocks
import SwiftUI

/// Browse the user's storage and choose a library folder. End-to-end encrypted folders
/// are shown but can't be opened or chosen.
public struct FolderPicker: View {
    /// What the chosen folder is for.
    public enum Purpose {
        /// Adds a library folder.
        case library
        /// Chooses the folder sync uses. The storage root can't be chosen.
        case sync(current: String, choose: @MainActor (String) -> Void)
        /// Chooses the folder another reader app syncs to. Moon+ Reader's hidden `.Moon+`
        /// folder is listed; the importer decides whether the chosen folder is valid.
        case sourceFolder(choose: @MainActor (String) -> Void)
    }

    private let store: LibraryStore
    private let purpose: Purpose
    @Binding private var isPresented: Bool
    @State private var path: [String] = []

    public init(store: LibraryStore, purpose: Purpose = .library, isPresented: Binding<Bool>) {
        self.store = store
        self.purpose = purpose
        _isPresented = isPresented
    }

    public var body: some View {
        NavigationStack(path: $path) {
            FolderList(store: store, purpose: purpose, folder: "/", isPresented: $isPresented)
                .navigationDestination(for: String.self) { folder in
                    FolderList(store: store, purpose: purpose, folder: folder, isPresented: $isPresented)
                }
        }
    }
}

private struct FolderList: View {
    let store: LibraryStore
    let purpose: FolderPicker.Purpose
    let folder: String
    @Binding var isPresented: Bool

    @State private var state: LoadState = .loading

    private enum LoadState {
        case loading
        case loaded([CloudItem])
        case failed(String)
    }

    var body: some View {
        content
            .navigationTitle(folder == "/" ? String(localized: "Choose Folder", bundle: .module) : (folder as NSString).lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel", bundle: .module)) { isPresented = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Choose", bundle: .module)) {
                        isPresented = false
                        switch purpose {
                        case .library: Task { await store.addFolder(folder) }
                        case let .sync(_, choose): choose(folder)
                        case let .sourceFolder(choose): choose(folder)
                        }
                    }
                    .disabled(!canChoose)
                }
            }
            .task { await load() }
    }

    @ViewBuilder
    private var content: some View {
        switch state {
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .failed(message):
            ContentUnavailableView(
                String(localized: "Can't Show Folder", bundle: .module),
                systemImage: "folder.badge.questionmark",
                description: Text(message)
            )
        case let .loaded(folders):
            List {
                Section {
                    ForEach(folders) { item in
                        if item.isEndToEndEncrypted {
                            Label {
                                VStack(alignment: .leading) {
                                    Text(item.name)
                                    Text("End-to-end encrypted folders aren't supported yet.", bundle: .module)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: "lock.fill")
                            }
                            .foregroundStyle(.secondary)
                            .accessibilityElement(children: .combine)
                        } else if let reason = blockedReason(inside: item.path) {
                            // Every folder in here overlaps: no point opening it.
                            Label {
                                VStack(alignment: .leading) {
                                    Text(item.name)
                                    Text(reason)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: "folder")
                            }
                            .foregroundStyle(.secondary)
                            .accessibilityElement(children: .combine)
                        } else {
                            NavigationLink(value: item.path) {
                                Label(item.name, systemImage: "folder")
                            }
                        }
                    }
                } footer: {
                    footer
                }
            }
            .overlay {
                if folders.isEmpty {
                    ContentUnavailableView(String(localized: "No Subfolders", bundle: .module), systemImage: "folder")
                }
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        switch purpose {
        case .library:
            if store.folders.contains(folder) {
                Text("This folder is already in your library.", bundle: .module)
            } else if let reason = store.canAddFolder(folder)?.errorDescription {
                Text(reason)
            } else {
                Text("Books in this folder and its subfolders will appear in your library.", bundle: .module)
            }
        case let .sync(current, _):
            if folder == "/" {
                Text("Choose a folder for Liliree's sync data. It can't be the top level of your storage.", bundle: .module)
            } else if folder == current {
                Text("Sync already uses this folder.", bundle: .module)
            } else if let reason = SyncController.syncFolderProblem(folder, libraryFolders: store.folders)?.errorDescription {
                Text(reason)
            } else {
                Text("Liliree keeps your reading positions and settings in this folder.", bundle: .module)
            }
        case .sourceFolder:
            Text("Choose the folder Moon+ Reader syncs to. It's usually named .Moon+.", bundle: .module)
        }
    }

    private var canChoose: Bool {
        guard case .loaded = state else { return false }
        switch purpose {
        case .library:
            return !store.folders.contains(folder) && store.canAddFolder(folder) == nil
        case let .sync(current, _):
            return folder != "/" && folder != current
                && SyncController.syncFolderProblem(folder, libraryFolders: store.folders) == nil
        case .sourceFolder:
            return true
        }
    }

    /// Why no folder at or inside `path` can be chosen, or `nil` if some can.
    private func blockedReason(inside path: String) -> String? {
        switch purpose {
        case .library:
            guard let syncFolder = store.syncFolder(), FolderOverlap.isInside(path, syncFolder) else { return nil }
            return FolderOverlapError.libraryFolderOverlapsSyncFolder(path).errorDescription
        case .sync, .sourceFolder:
            // A sync folder may be inside a library folder, so some folder in here can always be chosen.
            return nil
        }
    }

    private func load() async {
        do {
            let showingMoonFolder = if case .sourceFolder = purpose { true } else { false }
            state = .loaded(try await store.subfolders(of: folder, showingMoonFolder: showingMoonFolder))
        } catch {
            state = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }
}

/// The library folders, for Settings. Swipe to remove one.
public struct LibraryFoldersView: View {
    private let store: LibraryStore
    @State private var choosingFolder = false

    public init(store: LibraryStore) {
        self.store = store
    }

    public var body: some View {
        List {
            Section {
                ForEach(store.folders, id: \.self) { folder in
                    VStack(alignment: .leading) {
                        Label(folder == "/" ? String(localized: "Home", bundle: .module) : (folder as NSString).lastPathComponent, systemImage: "folder")
                        if let error = store.folderErrors[folder] {
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityHint(folder)
                }
                .onDelete { offsets in
                    offsets.map { store.folders[$0] }.forEach(store.removeFolder)
                }
                Button(String(localized: "Add Folder", bundle: .module), systemImage: "plus") { choosingFolder = true }
            } footer: {
                Text("Books in these folders and their subfolders appear in your library. Removing a folder removes its books from this device, not from your server.", bundle: .module)
            }
        }
        .navigationTitle(String(localized: "Library Folders", bundle: .module))
        .sheet(isPresented: $choosingFolder) {
            FolderPicker(store: store, isPresented: $choosingFolder)
        }
    }
}

#Preview("Folder picker") {
    FolderPicker(store: .preview, isPresented: .constant(true))
}
