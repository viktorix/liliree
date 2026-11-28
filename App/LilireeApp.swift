import Core
import CoreMocks
import LibraryUI
import ReaderUI
import SwiftUI

@main
struct LilireeApp: App {
    @State private var library: LibraryStore
    @State private var readerSettings = ReaderSettings()
    private let sync: any ProgressSyncService

    init() {
        // Phase 1 UI runs against the Core mocks. Swap in CloudClient and SyncEngine here
        // once they land.
        let cloud = MockCloudFileService()
        sync = MockProgressSyncService()
        _library = State(initialValue: LibraryStore(cloud: cloud) { url, _ in
            await PublicationInspector().inspect(fileAt: url).map {
                BookDetails(title: $0.title, author: $0.author, epubIdentifier: $0.identifier, coverImageData: $0.coverJPEG)
            }
        })
    }

    var body: some Scene {
        WindowGroup {
            RootView(library: library, readerSettings: readerSettings, sync: sync)
        }
    }
}

/// Composition root: the library, the reader, settings, and files opened from other apps.
struct RootView: View {
    let library: LibraryStore
    let readerSettings: ReaderSettings
    let sync: any ProgressSyncService

    @State private var path: [Book] = []
    @State private var showingSettings = false
    @State private var importError: String?

    var body: some View {
        NavigationStack(path: $path) {
            LibraryView(store: library) { book in
                path = [book]
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") { showingSettings = true }
                }
            }
            .navigationDestination(for: Book.self) { book in
                ReaderView(book: book, settings: readerSettings, sync: sync)
            }
        }
        .sheet(isPresented: $showingSettings) {
            SettingsView(library: library, readerSettings: readerSettings)
        }
        .onOpenURL(perform: open)
        .alert(
            "Can't Open File",
            isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } }),
            presenting: importError
        ) { _ in
            Button("OK") {}
        } message: { message in
            Text(message)
        }
        #if DEBUG
        .task(handleLaunchArguments)
        #endif
    }

    /// A file shared to the app ("Open in Liliree", Files "Open With") is copied into the
    /// library under "On This Device" and opened.
    private func open(_ url: URL) {
        guard url.isFileURL else { return }
        Task {
            do {
                let book = try await library.importFile(at: url)
                showingSettings = false
                path = [book]
            } catch {
                importError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    #if DEBUG
    /// Launch arguments for screenshots in automation:
    /// - `-LilireeOpenSample epub|pdf` opens a bundled sample book.
    /// - `-LilireeLibraryFolder /Books` adds a library folder (the mock server has `/Books`).
    /// - `-LilireeImportSample epub|pdf` imports a sample as if opened from another app.
    private func handleLaunchArguments() async {
        let defaults = UserDefaults.standard
        if let folder = defaults.string(forKey: "LilireeLibraryFolder") {
            await library.addFolder(folder)
        }
        if let format = defaults.string(forKey: "LilireeImportSample").flatMap(BookFormat.init(rawValue:)) {
            open(format == .epub ? SampleBooks.epubURL : SampleBooks.pdfURL)
        }
        if let format = defaults.string(forKey: "LilireeOpenSample").flatMap(BookFormat.init(rawValue:)),
           let book = SampleBooks.downloaded.first(where: { $0.format == format }) {
            path = [book]
        }
    }
    #endif
}

struct SettingsView: View {
    let library: LibraryStore
    @Bindable var readerSettings: ReaderSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Library") {
                    NavigationLink {
                        LibraryFoldersView(store: library)
                    } label: {
                        LabeledContent("Library Folders", value: library.folders.count, format: .number)
                    }
                }
                Section {
                    Picker("Reading Mode", selection: $readerSettings.preferences.defaultReadingMode) {
                        ForEach(ReadingMode.allCases, id: \.self) { mode in
                            Text(mode.name).tag(mode)
                        }
                    }
                } header: {
                    Text("Reading")
                } footer: {
                    Text("Used for books without their own reading mode.")
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
