import Core
import CoreMocks
import LibraryUI
import ReaderUI
import SwiftUI

@main
struct LilireeApp: App {
    @State private var library: LibraryStore
    @State private var accounts = AccountStore()
    @State private var readerSettings = ReaderSettings()
    private let sync: any ProgressSyncService
    private let login: any CloudLoginService = MockCloudLoginService(approvalDelay: .seconds(3))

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
            RootView(library: library, accounts: accounts, login: login, readerSettings: readerSettings, sync: sync)
        }
    }
}

/// Composition root: the library, the reader, settings, and files opened from other apps.
struct RootView: View {
    let library: LibraryStore
    let accounts: AccountStore
    let login: any CloudLoginService
    let readerSettings: ReaderSettings
    let sync: any ProgressSyncService

    @State private var path: [Book] = []
    @State private var showingSettings = false
    @State private var showingSignIn = false
    @State private var importError: String?

    var body: some View {
        NavigationStack(path: $path) {
            LibraryView(store: library, signIn: accounts.account == nil ? { showingSignIn = true } : nil) { book in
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
            SettingsView(library: library, accounts: accounts, login: login, readerSettings: readerSettings)
        }
        .sheet(isPresented: $showingSignIn) {
            SignInView(login: login) { accounts.signedIn($0) }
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
    /// - `-LilireeShowSignIn YES` / `-LilireeShowSettings YES` open those sheets.
    private func handleLaunchArguments() async {
        let defaults = UserDefaults.standard
        showingSignIn = defaults.bool(forKey: "LilireeShowSignIn")
        showingSettings = defaults.bool(forKey: "LilireeShowSettings")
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
    let accounts: AccountStore
    let login: any CloudLoginService
    @Bindable var readerSettings: ReaderSettings
    @Environment(\.dismiss) private var dismiss
    @State private var showingSignIn = false
    @State private var confirmingSignOut = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Account") {
                    if let account = accounts.account {
                        LabeledContent("Server", value: account.serverURL.host() ?? account.serverURL.absoluteString)
                        LabeledContent("User", value: account.loginName)
                        Button("Sign Out", role: .destructive) { confirmingSignOut = true }
                    } else {
                        Button("Sign In…") { showingSignIn = true }
                    }
                }
                if accounts.account != nil {
                    Section("Library") {
                        NavigationLink {
                            LibraryFoldersView(store: library)
                        } label: {
                            LabeledContent("Library Folders", value: library.folders.count, format: .number)
                        }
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
            .sheet(isPresented: $showingSignIn) {
                SignInView(login: login) { accounts.signedIn($0) }
            }
            .confirmationDialog("Sign Out?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
                Button("Sign Out", role: .destructive, action: signOut)
            } message: {
                Text("Books from your server will be removed from this device. Books on This Device stay.")
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    /// Removes the app password from the Keychain and the server's books from this device.
    private func signOut() {
        guard let account = accounts.account else { return }
        library.removeServerLibrary()
        accounts.signedOut()
        Task { try? await login.signOut(account) }
    }
}
