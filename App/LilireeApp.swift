import CloudClient
import Core
import CoreMocks
import LibraryUI
import ReaderUI
import SwiftUI

@main
struct LilireeApp: App {
    @State private var accounts: AccountStore
    @State private var library: LibraryStore
    @State private var readerSettings = ReaderSettings()
    private let backend: Backend
    private let login: any CloudLoginService
    /// SyncEngine isn't built yet: progress is saved on this device only, as before.
    private let sync: any ProgressSyncService = MockProgressSyncService()

    init() {
        #if DEBUG
        // `-LilireeUseMocks YES` runs against the Core mocks, for screenshots and automation.
        backend = UserDefaults.standard.bool(forKey: "LilireeUseMocks") ? .mock(MockCloudFileService()) : .nextcloud
        #else
        backend = .nextcloud
        #endif
        login = backend.login
        let accounts = AccountStore()
        let library = Self.makeLibrary(cloud: backend.cloud(for: accounts.account))
        if accounts.account == nil, case .nextcloud = backend {
            // Server books left from an earlier sign-in (or the mock era) can't be reached.
            library.removeServerLibrary()
        }
        _accounts = State(initialValue: accounts)
        _library = State(initialValue: library)
    }

    var body: some Scene {
        WindowGroup {
            RootView(
                library: library, accounts: accounts, login: login,
                readerSettings: readerSettings, sync: sync, mockCloud: backend.mockCloud
            )
                .onChange(of: accounts.account) { _, account in
                    // Signed in or out: the library talks to the new account (or none).
                    library = Self.makeLibrary(cloud: backend.cloud(for: account))
                }
        }
    }

    private static func makeLibrary(cloud: any CloudFileService) -> LibraryStore {
        LibraryStore(cloud: cloud) { url, _ in
            await PublicationInspector().inspect(fileAt: url).map {
                BookDetails(title: $0.title, author: $0.author, epubIdentifier: $0.identifier, coverImageData: $0.coverJPEG)
            }
        }
    }
}

/// Where the app's storage services come from.
enum Backend {
    /// CloudClient: Nextcloud via NextcloudKit, app password in the Keychain.
    case nextcloud
    /// The Core mocks (DEBUG only).
    case mock(MockCloudFileService)

    var mockCloud: MockCloudFileService? {
        if case let .mock(cloud) = self { cloud } else { nil }
    }

    var login: any CloudLoginService {
        switch self {
        case .nextcloud: NextcloudLoginService()
        case .mock: MockCloudLoginService(approvalDelay: .seconds(3))
        }
    }

    func cloud(for account: CloudAccount?) -> any CloudFileService {
        switch self {
        case let .mock(cloud):
            return cloud
        case .nextcloud:
            guard let account, let client = try? CloudClient(account: account) else { return SignedOutFileService() }
            return client
        }
    }
}

/// Storage while signed out. There are no library folders then, so this is rarely called.
struct SignedOutFileService: CloudFileService {
    func listFolder(at path: String) async throws -> [CloudItem] { throw CloudError.unauthorized }
    func download(_ path: String, to destination: URL, progress: (@Sendable (Double) -> Void)?) async throws { throw CloudError.unauthorized }
    func readFile(at path: String) async throws -> Data { throw CloudError.unauthorized }
    func writeFile(_ data: Data, to path: String) async throws { throw CloudError.unauthorized }
    func deleteItem(at path: String) async throws { throw CloudError.unauthorized }
}

/// Composition root: the library, the reader, settings, and files opened from other apps.
struct RootView: View {
    let library: LibraryStore
    let accounts: AccountStore
    let login: any CloudLoginService
    let readerSettings: ReaderSettings
    let sync: any ProgressSyncService
    let mockCloud: MockCloudFileService?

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
    /// - With `-LilireeUseMocks YES`: `-LilireeMockBooks 1500` adds that many books with covers to the mock server's
    ///   `/Books`, and `-LilireeMockLatency 0.3` delays every mock call (seconds), to check
    ///   that the grid stays smooth while covers load.
    private func handleLaunchArguments() async {
        let defaults = UserDefaults.standard
        showingSignIn = defaults.bool(forKey: "LilireeShowSignIn")
        showingSettings = defaults.bool(forKey: "LilireeShowSettings")
        if let mockCloud {
            let latency = defaults.double(forKey: "LilireeMockLatency")
            if latency > 0 { await mockCloud.setLatency(.milliseconds(Int(latency * 1000))) }
            let count = defaults.integer(forKey: "LilireeMockBooks")
            for index in 0..<count {
                let path = String(format: "/Books/Generated/Book %04d.epub", index + 1)
                await mockCloud.addFile(path, data: Data("Book \(index)".utf8))
                await mockCloud.setCover(index.isMultiple(of: 2) ? SampleBooks.epubCoverPNG : SampleBooks.pdfCoverPNG, for: path)
            }
            if count > 0 {
                // The library's launch refresh may already be running without these books.
                while library.isRefreshing { try? await Task.sleep(for: .milliseconds(100)) }
                await library.refresh()
            }
        }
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
