import Core
import CoreMocks
import SwiftUI

/// The library: a cover grid of every book in the library folders, plus books opened from
/// other apps. Search by title and author, pull to refresh, download on open.
public struct LibraryView: View {
    private let store: LibraryStore
    private let onOpen: (Book) -> Void
    private let signIn: (() -> Void)?
    private let scanSetupCode: (() -> Void)?
    private let isRestoringLibrary: Bool

    @State private var searchText = ""
    @State private var choosingFolder = false
    @State private var bookToDelete: Book?
    @State private var errorMessage: String?
    @ScaledMetric(relativeTo: .body) private var minimumCoverWidth: CGFloat = 104

    /// `onOpen` receives the book once it's downloaded and ready to read.
    /// Pass `signIn` while signed out: the empty library then offers to sign in.
    public init(
        store: LibraryStore,
        signIn: (() -> Void)? = nil,
        scanSetupCode: (() -> Void)? = nil,
        isRestoringLibrary: Bool = false,
        onOpen: @escaping (Book) -> Void
    ) {
        self.store = store
        self.signIn = signIn
        self.scanSetupCode = scanSetupCode
        self.isRestoringLibrary = isRestoringLibrary
        self.onOpen = onOpen
    }

    public var body: some View {
        ScrollView {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: minimumCoverWidth, maximum: minimumCoverWidth * 1.6), spacing: 20, alignment: .bottom)],
                alignment: .leading,
                spacing: 28
            ) {
                ForEach(sections) { section in
                    Section {
                        ForEach(section.books) { book in
                            BookCell(
                                book: book,
                                remoteCover: store.remoteCoverItem(for: book).map { (store.remoteCovers, $0) },
                                downloadProgress: store.downloadProgress[book.id]
                            ) {
                                open(book)
                            }
                            .contextMenu { contextMenu(for: book) }
                        }
                    } header: {
                        if sections.count > 1 || section.error != nil {
                            SectionHeader(title: section.title, error: section.error)
                        }
                    }
                }
            }
            .padding(.horizontal)
            .padding(.bottom)
        }
        .overlay { emptyState }
        .navigationTitle(String(localized: "Library", bundle: .module))
        .searchable(text: $searchText, prompt: Text("Title or Author", bundle: .module))
        .refreshable { await store.refresh() }
        .task { await store.refresh() }
        .sheet(isPresented: $choosingFolder) {
            FolderPicker(store: store, isPresented: $choosingFolder)
        }
        .confirmationDialog(
            String(localized: "Delete from This Device?", bundle: .module),
            isPresented: Binding(get: { bookToDelete != nil }, set: { if !$0 { bookToDelete = nil } }),
            titleVisibility: .visible,
            presenting: bookToDelete
        ) { book in
            Button(String(localized: "Delete Book", bundle: .module), role: .destructive) {
                store.deleteLocalBook(book)
            }
        } message: { _ in
            Text("This book is only on this device. Deleting it can't be undone.", bundle: .module)
        }
        .alert(
            String(localized: "Can't Open Book", bundle: .module),
            isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }),
            presenting: errorMessage
        ) { _ in
            Button(String(localized: "OK", bundle: .module)) {}
        } message: { message in
            Text(message)
        }
    }

    // MARK: Content

    private struct LibrarySection: Identifiable {
        var id: String
        var title: String
        var error: String?
        var books: [Book]
    }

    private var filteredBooks: [Book] {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return store.books }
        return store.books.filter {
            $0.title.localizedStandardContains(query) || ($0.author?.localizedStandardContains(query) ?? false)
        }
    }

    private var sections: [LibrarySection] {
        let books = filteredBooks
        var byFolder: [String: [Book]] = [:]
        var local: [Book] = []
        for book in books {
            if book.source.provider == .local {
                local.append(book)
            } else if let folder = store.owningFolder(of: book) {
                byFolder[folder, default: []].append(book)
            }
        }
        var sections = store.folders.compactMap { folder -> LibrarySection? in
            let error = store.folderErrors[folder]
            let books = byFolder[folder] ?? []
            guard !books.isEmpty || error != nil else { return nil }
            let name = folder == "/" ? String(localized: "Home", bundle: .module) : (folder as NSString).lastPathComponent
            return LibrarySection(id: folder, title: name, error: error, books: books)
        }
        if !local.isEmpty {
            sections.append(LibrarySection(id: "local", title: String(localized: "On This Device", bundle: .module), books: local))
        }
        return sections
    }

    @ViewBuilder
    private var emptyState: some View {
        if store.books.isEmpty && store.folderErrors.isEmpty {
            if let signIn {
                ContentUnavailableView {
                    Label(String(localized: "No Books", bundle: .module), systemImage: "books.vertical")
                } description: {
                    Text("Sign in to your Nextcloud server to see your books.", bundle: .module)
                } actions: {
                    Button(String(localized: "Sign In", bundle: .module), action: signIn)
                        .buttonStyle(.borderedProminent)
                    if let scanSetupCode {
                        Button(String(localized: "Scan Setup Code", bundle: .module), action: scanSetupCode)
                            .buttonStyle(.bordered)
                    }
                }
            } else if isRestoringLibrary || store.isRefreshing {
                ProgressView()
            } else if store.folders.isEmpty {
                ContentUnavailableView {
                    Label(String(localized: "No Books", bundle: .module), systemImage: "books.vertical")
                } description: {
                    Text("Choose the folders on your server that hold your books.", bundle: .module)
                } actions: {
                    Button(String(localized: "Choose Folder", bundle: .module)) { choosingFolder = true }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                ContentUnavailableView(
                    String(localized: "No Books", bundle: .module),
                    systemImage: "books.vertical",
                    description: Text("EPUB and PDF files in your library folders appear here.", bundle: .module)
                )
            }
        } else if !searchText.isEmpty && filteredBooks.isEmpty {
            ContentUnavailableView.search(text: searchText)
        }
    }

    @ViewBuilder
    private func contextMenu(for book: Book) -> some View {
        Button(String(localized: "Open", bundle: .module), systemImage: "book") { open(book) }
        if book.source.provider == .nextcloud {
            if book.isDownloaded {
                Button(String(localized: "Remove Download", bundle: .module), systemImage: "icloud.and.arrow.up") {
                    store.removeDownload(book)
                }
            }
        } else {
            Button(String(localized: "Delete from This Device", bundle: .module), systemImage: "trash", role: .destructive) {
                bookToDelete = book
            }
        }
    }

    private func open(_ book: Book) {
        guard !store.isDownloading(book) else { return }
        Task {
            do {
                onOpen(try await store.prepareForReading(book))
            } catch is CancellationError {
            } catch {
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }
}

private struct SectionHeader: View {
    let title: String
    let error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
            if let error {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 8)
    }
}

/// One book in the grid: cover, title, and whether it's downloaded.
struct BookCell: View {
    let book: Book
    var remoteCover: (covers: RemoteCovers, item: CloudItem)?
    let downloadProgress: Double?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                BookCover(book: book, remote: remoteCover)
                    .overlay {
                        if let downloadProgress {
                            DownloadOverlay(progress: downloadProgress)
                        }
                    }
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(book.title)
                        .font(.footnote)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !book.isDownloaded && downloadProgress == nil {
                        Image(systemName: "icloud.and.arrow.down")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                // Keeps covers aligned when titles take one or two lines.
                .frame(minHeight: UIFont.preferredFont(forTextStyle: .footnote).lineHeight * 2, alignment: .top)
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("library.book.\(book.fileName)")
    }

    private var accessibilityLabel: String {
        [book.title, book.author].compactMap(\.self).joined(separator: ", ")
    }

    private var accessibilityValue: String {
        if let downloadProgress {
            return String(localized: "Downloading, \(downloadProgress.formatted(.percent.precision(.fractionLength(0))))", bundle: .module)
        }
        return book.isDownloaded ? "" : String(localized: "Not downloaded", bundle: .module)
    }
}

private struct DownloadOverlay: View {
    let progress: Double

    var body: some View {
        ZStack {
            Rectangle().fill(.black.opacity(0.35))
            Gauge(value: progress) { EmptyView() }
                .gaugeStyle(.accessoryCircularCapacity)
                .tint(.white)
                .scaleEffect(0.7)
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

#Preview {
    NavigationStack {
        LibraryView(store: .preview) { _ in }
    }
}

extension LibraryStore {
    /// A store backed by the mock cloud and a temporary folder, for previews.
    @MainActor static var preview: LibraryStore {
        let directory = LibraryDirectory(root: .temporaryDirectory.appending(path: "LibraryPreview-\(UUID().uuidString)"))
        let store = LibraryStore(cloud: MockCloudFileService(), directory: directory) { _, _ in nil }
        Task { await store.addFolder("/Books") }
        return store
    }
}
