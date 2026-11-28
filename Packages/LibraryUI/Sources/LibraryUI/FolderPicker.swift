import Core
import CoreMocks
import SwiftUI

/// Browse the user's storage and choose a library folder. End-to-end encrypted folders
/// are shown but can't be opened or chosen.
public struct FolderPicker: View {
    private let store: LibraryStore
    @Binding private var isPresented: Bool
    @State private var path: [String] = []

    public init(store: LibraryStore, isPresented: Binding<Bool>) {
        self.store = store
        _isPresented = isPresented
    }

    public var body: some View {
        NavigationStack(path: $path) {
            FolderList(store: store, folder: "/", isPresented: $isPresented)
                .navigationDestination(for: String.self) { folder in
                    FolderList(store: store, folder: folder, isPresented: $isPresented)
                }
        }
    }
}

private struct FolderList: View {
    let store: LibraryStore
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
                        Task { await store.addFolder(folder) }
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
                        } else {
                            NavigationLink(value: item.path) {
                                Label(item.name, systemImage: "folder")
                            }
                        }
                    }
                } footer: {
                    if store.folders.contains(folder) {
                        Text("This folder is already in your library.", bundle: .module)
                    } else {
                        Text("Books in this folder and its subfolders will appear in your library.", bundle: .module)
                    }
                }
            }
            .overlay {
                if folders.isEmpty {
                    ContentUnavailableView(String(localized: "No Subfolders", bundle: .module), systemImage: "folder")
                }
            }
        }
    }

    private var canChoose: Bool {
        guard case .loaded = state else { return false }
        return !store.folders.contains(folder)
    }

    private func load() async {
        do {
            state = .loaded(try await store.subfolders(of: folder))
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
