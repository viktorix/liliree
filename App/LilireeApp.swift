import CloudClient
import Core
import CoreMocks
import LibraryUI
import MoonImport
import ReaderUI
import SwiftUI
import SyncEngine
import UIKit

@main
struct LilireeApp: App {
    @State private var accounts: AccountStore
    @State private var library: LibraryStore
    @State private var readerSettings: ReaderSettings
    @State private var sync: SyncController
    @State private var typography: TypographySync
    @State private var relink: RelinkCoordinator
    @State private var network: NetworkWatcher
    private let backend: Backend
    private let login: any CloudLoginService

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
        let sync = Self.makeSync(backend: backend)
        let readerSettings = ReaderSettings()
        let typography = TypographySync(
            settings: readerSettings,
            sync: sync.service,
            isEnabled: { sync.configuration?.syncTypography ?? false },
            setEnabled: { try sync.setSyncTypography($0) },
            remoteSettings: { await sync.remoteState(of: .settings) },
            // The same wait as opening a book.
            retryPull: { await sync.retryLaunchPull(waitingUpTo: RelinkCoordinator.openTimeout) }
        )
        readerSettings.onUserChange = { typography.userChanged($0) }
        let relink = RelinkCoordinator(
            sync: sync.service,
            cacheIsCurrent: { await sync.waitForCurrentCache(timeout: $0) },
            pendingFile: { await sync.relinkPendingFile(timeout: $0) },
            legacyFile: LibraryDirectory.default.root.appending(path: "relink-pending.json")
        )
        Self.wire(library, sync: sync, relink: relink)
        _accounts = State(initialValue: accounts)
        _library = State(initialValue: library)
        _sync = State(initialValue: sync)
        _readerSettings = State(initialValue: readerSettings)
        _typography = State(initialValue: typography)
        _relink = State(initialValue: relink)
        _network = State(initialValue: NetworkWatcher { sync.networkBecameAvailable() })
    }

    /// Folders the user adds or removes go to `library.json`; the library stays clear of the
    /// sync folder; a book with a new key is checked for re-linking.
    private static func wire(_ library: LibraryStore, sync: SyncController, relink: RelinkCoordinator) {
        library.onFoldersEdited = { folders in Task { await sync.saveEditedFolders(folders) } }
        library.syncFolder = { sync.configuration?.folderPath }
        library.onNewKey = { relink.keyComputed(for: $0) }
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            // `-LilireeMoonImportDemo server|downloading|nothing` shows a Moon+ import screen state, for screenshots.
            if let demo = UserDefaults.standard.string(forKey: "LilireeMoonImportDemo").flatMap({ MoonImportDemoView.Scenario(rawValue: $0) }) {
                MoonImportDemoView(demo)
            } else {
                root
            }
            #else
            root
            #endif
        }
    }

    private var root: some View {
        RootView(
            library: library, accounts: accounts, login: login,
            readerSettings: readerSettings, sync: sync, typography: typography, relink: relink,
            network: network, mockCloud: backend.mockCloud,
            // Built each time the import screen opens, for the account signed in then. The
            // account's general storage: Moon+'s folder is outside the sync folder.
            moonImporter: { [backend] account in MoonProgressImporter(cloud: backend.cloud(for: account), sync: sync.service) }
        )
            .onChange(of: accounts.account) { _, account in
                // Signed in or out: the library and sync talk to the new account (or none).
                let newLibrary = Self.makeLibrary(cloud: backend.cloud(for: account))
                Self.wire(newLibrary, sync: sync, relink: relink)
                library = newLibrary
                Task {
                    await sync.setAccount(account, books: newLibrary.books)
                    await relink.register(newLibrary.books)
                }
            }
    }

    /// SyncEngine for the signed-in account, or a signed-out engine that keeps saves on this device.
    private static func makeSync(backend: Backend) -> SyncController {
        var directory = SyncDirectory.default
        #if DEBUG
        let mockLocalIssues = backend.mockCloud != nil && UserDefaults.standard.bool(forKey: "LilireeMockLocalIssues")
        if backend.mockCloud != nil {
            // Mock runs keep their sync stores apart from a real account's.
            directory = SyncDirectory(root: URL.temporaryDirectory.appending(path: "LilireeMockSync", directoryHint: .isDirectory))
        }
        #endif
        // The device ID is read later, once the Keychain can be read: iOS can launch the app
        // before the iPhone's first unlock after a restart.
        return SyncController(
            deviceStore: KeychainDeviceIDStore(),
            deviceName: UIDevice.current.name,
            directory: directory,
            makeEngine: { storage, configuration, device, localDirectory in
                #if DEBUG
                if mockLocalIssues { return Self.mockEngineWithLocalIssues() }
                #endif
                return try SyncEngine(storage: storage, configuration: configuration, device: device, localDirectory: localDirectory)
            },
            storage: { account, configuration in try backend.syncStorage(for: account, configuration: configuration) }
        )
    }

    #if DEBUG
    /// `-LilireeMockLocalIssues YES`: a Core mock whose launch pull completed with local issues
    /// for the sample EPUB, a book not in the library, and `shared.json`. Try Again clears them.
    nonisolated private static func mockEngineWithLocalIssues() -> any ProgressSyncService {
        let sample = SampleBooks.downloaded.first { $0.format == .epub }?.key?.rawValue ?? "sample"
        let engine = MockProgressSyncService(
            launchPullStatus: LaunchPullStatus(outcome: .completed, finishedAt: .now, localIssuePaths: [
                "progress/\(sample).json", "markers/\(sample).json", "stats/\(String(repeating: "f", count: 64)).json", "shared.json",
            ]),
            remoteFileStates: [.library: .absent, .settings: .absent]
        )
        Task { await engine.setRetryLaunchPullStatus(LaunchPullStatus(outcome: .completed, finishedAt: .now)) }
        return engine
    }
    #endif

    private static func makeLibrary(cloud: any CloudFileService) -> LibraryStore {
        LibraryStore(cloud: cloud) { url, _ in
            await PublicationInspector().inspect(fileAt: url).map {
                BookDetails(title: $0.title, author: $0.author, epubIdentifier: $0.identifier, coverImageData: $0.coverJPEG)
            }
        }
    }
}

/// Where the app's storage services come from.
enum Backend: Sendable {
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

    /// The account's sync folder storage.
    func syncStorage(for account: CloudAccount, configuration: SyncConfiguration) throws -> any CloudFileService {
        switch self {
        case let .mock(cloud): cloud
        case .nextcloud: try CloudClient(account: account, syncConfiguration: configuration)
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
    let sync: SyncController
    let typography: TypographySync
    let relink: RelinkCoordinator
    let network: NetworkWatcher
    let mockCloud: MockCloudFileService?
    let moonImporter: (CloudAccount) -> any ProgressImporter

    @Environment(\.scenePhase) private var scenePhase
    @State private var path: [Book] = []
    @State private var showingSettings = false
    @State private var showingSignIn = false
    @State private var importError: String?

    var body: some View {
        NavigationStack(path: $path) {
            LibraryView(store: library, signIn: accounts.account == nil ? { showingSignIn = true } : nil) { book in
                openBook(book)
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") { showingSettings = true }
                }
            }
            .navigationDestination(for: Book.self) { book in
                ReaderView(book: book, settings: readerSettings, sync: sync.service) { await sync.waitForDevice() }
            }
        }
        .task {
            // The network coming back retries a launch pull that didn't complete.
            network.start()
            await sync.setAccount(accounts.account, books: library.books)
            await relink.register(library.books)
        }
        .onChange(of: sync.accountPulls) {
            // After each launch pull, and each retry of one that completed: the synced folder list
            // (merged the first time), then typography if it's on, then this library's identities
            // for re-linking, and new keys that couldn't be settled before the pull.
            Task {
                await sync.applyLibraryFolders(to: library)
                await typography.applyAfterLaunch()
                await relink.register(library.books)
                await relink.recheckPending(in: library.books)
            }
        }
        .sheet(item: Binding(get: { relink.question }, set: { if $0 == nil { relink.dismiss() } })) { question in
            RelinkQuestionView(question: question, message: relink.message, isWorking: relink.isAnswering) { candidate in
                Task { if let book = await relink.answer(candidate) { path = [book] } }
            } retry: {
                Task { if await relink.retry() { path = [question.book] } }
            } cancel: {
                relink.dismiss()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .inactive, .background: sync.flushInBackground()
            case .active: Task { await sync.retryDevice() }
            @unknown default: break
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            // Back in the foreground: retries a launch pull that didn't complete. The first
            // activation is the launch, which already pulls.
            if phase == .active { sync.sceneBecameActive() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            // First unlock after a restart: the device ID can be read now.
            Task { await sync.retryDevice() }
        }
        .onChange(of: path) { old, new in
            // Closing a book uploads its position.
            if new.isEmpty, !old.isEmpty { sync.flushInBackground() }
        }
        .sheet(isPresented: $showingSettings) {
            SettingsView(
                library: library, accounts: accounts, login: login, readerSettings: readerSettings,
                sync: sync, typography: typography, moonImporter: moonImporter
            )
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

    /// Opens a book, first asking about re-linking if its file changed. The reader doesn't open
    /// (or save a position) until that's answered.
    private func openBook(_ book: Book) {
        Task {
            if await relink.prepareToOpen(book) { path = [book] }
        }
    }

    /// A file shared to the app ("Open in Liliree", Files "Open With") is copied into the
    /// library under "On This Device" and opened.
    private func open(_ url: URL) {
        guard url.isFileURL else { return }
        Task {
            do {
                let book = try await library.importFile(at: url)
                showingSettings = false
                openBook(book)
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
    /// - With `-LilireeUseMocks YES`: `-LilireeMockSignedIn YES` signs in to the mock server, so sync
    ///   runs SyncEngine over the mock storage. `-LilireeMockRelink YES` adds two earlier copies of the
    ///   sample EPUB and one of the sample PDF (file name only), with reading positions, so a first
    ///   download of either asks "Continue from 42% (Earlier edition.epub)?".
    /// - With `-LilireeUseMocks YES`: `-LilireeMockLocalIssues YES` runs every engine as a Core mock
    ///   whose last launch pull has local issues (Settings → Sync shows them). Add
    ///   `-LilireeImportSample epub` so the sample book is in the library with its key.
    /// - With `-LilireeUseMocks YES`: `-LilireeMockBooks 1500` adds that many books with covers to the mock server's
    ///   `/Books`, and `-LilireeMockLatency 0.3` delays every mock call (seconds), to check
    ///   that the grid stays smooth while covers load.
    /// - With `-LilireeUseMocks YES`: `-LilireeMockMoon YES` adds a Moon+ Reader folder to the mock
    ///   server (`/Apps/Books/.Moon+`) with positions for both samples (EPUB 42%, PDF page 2), an empty
    ///   `Backup` folder, and a cache-only position for "Not In Library.epub", which has no file on the
    ///   server. The importer leaves positions with no file out of the preview, so the import screen
    ///   shows only the two samples. For Settings → "Import from Moon+ Reader".
    /// - `-LilireeMoonImportDemo server|downloading|nothing` shows the Moon+ import screen with invented
    ///   books instead of the app: books on the server but not in the library, Download All running,
    ///   or nothing matched (`MoonImportDemoView`).
    private func handleLaunchArguments() async {
        let defaults = UserDefaults.standard
        showingSignIn = defaults.bool(forKey: "LilireeShowSignIn")
        showingSettings = defaults.bool(forKey: "LilireeShowSettings")
        if mockCloud != nil, defaults.bool(forKey: "LilireeMockSignedIn"), accounts.account == nil {
            accounts.signedIn(CloudAccount(provider: .nextcloud, serverURL: URL(string: "https://cloud.example.com")!, loginName: "mock"))
        }
        if mockCloud != nil, defaults.bool(forKey: "LilireeMockRelink") {
            let earlier: [(String, String?, String, Double)] = [
                ("a", SampleBooks.epubIdentifier, "Earlier edition.epub", 0.42),
                ("b", SampleBooks.epubIdentifier, "Another copy.epub", 0.2),
                ("c", nil, "A Small Sample PDF.pdf", 0.6),
            ]
            for (letter, epubIdentifier, name, percent) in earlier {
                let key = BookKey(rawValue: String(repeating: letter, count: 64))
                try? await sync.service.register([BookIdentity(key: key, epubIdentifier: epubIdentifier, fileName: name)])
                try? await sync.service.save(ReadingProgress(
                    bookKey: key, locator: BookLocator(totalProgression: percent), percent: percent,
                    updatedAt: .now, deviceName: "iPad", deviceID: "mock-ipad"))
            }
        }
        if let mockCloud, defaults.bool(forKey: "LilireeMockMoon") {
            // Moon+ cache files: "<file name>.po" holding "<n>*<position>:<percent>%".
            let moon = "/Apps/Books/.Moon+"
            let positions = [
                ("A Small Sample Book.epub", "1*0@0#0:42.0%"),
                ("A Small Sample PDF.pdf", "1*1:50.0%"),
                ("Not In Library.epub", "1*0@0#0:10.0%"),
            ]
            for (name, position) in positions {
                await mockCloud.addFile("\(moon)/Cache/\(name).po", data: Data(position.utf8))
            }
            await mockCloud.addFolder("\(moon)/Backup")
        }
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
    let sync: SyncController
    let typography: TypographySync
    /// The account's Moon+ importer, made when the import screen opens.
    let moonImporter: (CloudAccount) -> any ProgressImporter
    @Environment(\.dismiss) private var dismiss
    @State private var showingSignIn = false
    @State private var confirmingSignOut = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let account = accounts.account {
                        LabeledContent("Server", value: account.serverURL.host() ?? account.serverURL.absoluteString)
                        LabeledContent("User", value: account.loginName)
                        Button("Sign Out", role: .destructive) { confirmingSignOut = true }
                    } else {
                        Button("Sign In…") { showingSignIn = true }
                    }
                } header: {
                    Text("Account")
                } footer: {
                    // Sync problems, in plain words. Being offline isn't one.
                    if !sync.statusLines.isEmpty {
                        Text(sync.statusLines.joined(separator: "\n"))
                    }
                }
                if let account = accounts.account {
                    Section("Library") {
                        NavigationLink {
                            LibraryFoldersView(store: library)
                        } label: {
                            LabeledContent("Library Folders", value: library.folders.count, format: .number)
                        }
                        NavigationLink("Import from Moon+ Reader") {
                            MoonImportView(makeImporter: { moonImporter(account) }, library: library, sync: sync.service)
                        }
                    }
                    if let configuration = sync.configuration {
                        SyncSettingsSection(configuration: configuration, library: library, sync: sync, typography: typography)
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
    /// Sync uploads what's pending first, while the password still works.
    private func signOut() {
        guard let account = accounts.account else { return }
        library.removeServerLibrary()
        accounts.signedOut()
        let books = library.books
        Task {
            await sync.setAccount(nil, books: books)
            try? await login.signOut(account)
        }
    }
}
