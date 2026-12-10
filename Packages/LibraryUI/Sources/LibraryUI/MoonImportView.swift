import Core
import CoreMocks
import SwiftUI

/// Settings → Library → "Import from Moon+ Reader". One screen: the Moon+ folder, a preview of
/// matched books in sections, Import, then the results.
///
/// Each visit starts over with a new model. SwiftUI keeps a pushed view's state when the same
/// link is opened again, which would show the last visit's preview or results.
public struct MoonImportView: View {
    private let makeImporter: () -> any ProgressImporter
    private let library: LibraryStore
    private let sync: any ProgressSyncService
    @State private var visit = UUID()

    /// `makeImporter` runs once per visit, when the screen starts loading (see `MoonImportModel`).
    public init(makeImporter: @escaping () -> any ProgressImporter, library: LibraryStore, sync: any ProgressSyncService) {
        self.makeImporter = makeImporter
        self.library = library
        self.sync = sync
    }

    public init(importer: any ProgressImporter, library: LibraryStore, sync: any ProgressSyncService) {
        self.init(makeImporter: { importer }, library: library, sync: sync)
    }

    public var body: some View {
        MoonImportScreen(model: MoonImportModel(makeImporter: makeImporter, library: library, sync: sync), store: library)
            .id(visit)
            .onDisappear { visit = UUID() }
    }
}

private struct MoonImportScreen: View {
    @State private var model: MoonImportModel
    private let store: LibraryStore
    @State private var choosingFolder = false
    @State private var confirmingOverwrite = false
    @Environment(\.dismiss) private var dismiss

    /// Only the first model for a visit is kept. Later ones are dropped before they make an
    /// importer, so rebuilding one costs nothing.
    init(model: MoonImportModel, store: LibraryStore) {
        _model = State(initialValue: model)
        self.store = store
    }

    var body: some View {
        List {
            if let results = model.results {
                ResultsSections(results: results)
            } else {
                unreadableSection
                folderSection
                statusSection
                if let preview = model.preview {
                    previewSections(preview)
                }
            }
        }
        .navigationTitle(Text("Moon+ Reader", bundle: .module))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(model.isApplying)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if model.results != nil {
                    Button(String(localized: "Done", bundle: .module)) { dismiss() }
                } else if model.preview != nil {
                    Button(String(localized: "Import (\(model.selectedCount))", bundle: .module), action: importTapped)
                        .disabled(!model.canImport)
                }
            }
        }
        .task { model.start() }
        .onDisappear { model.cancel() }
        .sheet(isPresented: $choosingFolder) {
            FolderPicker(store: store, purpose: .sourceFolder { model.choose(folder: $0) }, isPresented: $choosingFolder)
        }
        .confirmationDialog(
            Text("Replace your Liliree position in ^[\(model.overwriteCount) books](inflect: true)?", bundle: .module),
            isPresented: $confirmingOverwrite,
            titleVisibility: .visible
        ) {
            Button(String(localized: "Replace", bundle: .module), role: .destructive) { Task { await model.apply() } }
            Button(String(localized: "Cancel", bundle: .module), role: .cancel) {}
        }
    }

    private func importTapped() {
        if model.needsConfirmation {
            confirmingOverwrite = true
        } else {
            Task { await model.apply() }
        }
    }

    // MARK: Folder and status

    @ViewBuilder
    private var folderSection: some View {
        switch model.folder {
        case .unknown:
            EmptyView()
        case .notFound:
            Section {
                Text("Couldn't find Moon+ Reader's sync folder.", bundle: .module)
                Button(String(localized: "Choose Folder…", bundle: .module)) { choosingFolder = true }
                    .disabled(model.isApplying)
            }
        case let .found(path):
            Section {
                VStack(alignment: .leading) {
                    Text("Moon+ folder", bundle: .module)
                    Text(path)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                Button(String(localized: "Change…", bundle: .module)) { choosingFolder = true }
                    .disabled(model.isApplying || model.isBusy)
            } footer: {
                if let line = model.sourceLine {
                    Text(line)
                }
            }
        }
    }

    /// Shown first, alongside the sections, so a partial read isn't missed.
    @ViewBuilder
    private var unreadableSection: some View {
        if let notice = model.unreadableNotice {
            Section {
                Text(notice)
                Button(String(localized: "Try Again", bundle: .module)) { model.reload() }
                    .disabled(model.isBusy)
            }
        }
    }

    @ViewBuilder
    private var statusSection: some View {
        if model.isLoading {
            Section {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }
        } else if let message = model.errorMessage {
            Section {
                Text(message)
                Button(String(localized: "Try Again", bundle: .module)) { model.retry() }
            }
        }
    }

    // MARK: Preview

    @ViewBuilder
    private func previewSections(_ preview: ImportPreview) -> some View {
        if let intro = model.intro {
            Section {
                Text(Self.text(intro))
            }
        }
        let ready = model.rows(in: .ready)
        if !ready.isEmpty {
            Section {
                ForEach(ready) { row($0) }
            } header: {
                Text("Ready to import", bundle: .module)
            }
        }
        let alreadyRead = model.rows(in: .alreadyRead)
        if !alreadyRead.isEmpty {
            Section {
                ForEach(alreadyRead) { row($0) }
            } header: {
                Text("Already read in Liliree", bundle: .module)
            } footer: {
                Text("Selecting a book replaces its Liliree position.", bundle: .module)
            }
        }
        let needsDownload = model.rows(in: .needsDownload)
        if !needsDownload.isEmpty {
            Section {
                ForEach(needsDownload) { row($0) }
                Button {
                    Task { await model.downloadAll() }
                } label: {
                    HStack {
                        Text("Download All (\(needsDownload.count))", bundle: .module)
                        Spacer()
                        if model.isDownloadingAll { ProgressView() }
                    }
                }
                .disabled(model.isBusy || model.isApplying)
            } header: {
                Text("Download to import", bundle: .module)
            } footer: {
                Text("Download these books, then import again.", bundle: .module)
            }
        }
        if !model.serverRows.isEmpty {
            serverSection
        }
    }

    private static func text(_ intro: MoonImportModel.Intro) -> String {
        switch intro {
        case .chooseBooks:
            String(localized: "Choose the books to import, then tap Import.", bundle: .module)
        case .addFolder:
            String(localized: "Your Moon+ books aren't in your Liliree library yet. Add their folder below.", bundle: .module)
        case .nothingFound:
            String(localized: "No Moon+ reading positions match books on your server.", bundle: .module)
        }
    }

    /// Books on the server that aren't in the library, and a button per folder to add them.
    private var serverSection: some View {
        let folders = model.serverFolders
        return Section {
            ForEach(Array(model.serverRows.enumerated()), id: \.offset) { _, entry in
                VStack(alignment: .leading) {
                    Text(entry.fileName)
                    Text("Moon+ \(Self.percent(entry.percent))", bundle: .module)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            ForEach(folders, id: \.self) { folder in
                Button {
                    Task { await model.addFolder(folder) }
                } label: {
                    HStack {
                        Text("Add “\(folder)” to Library", bundle: .module)
                        Spacer()
                        if model.addingFolder == folder { ProgressView() }
                    }
                }
                .disabled(model.isBusy || model.isApplying)
            }
            if let error = model.folderError {
                Text(error)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("On your server, not in your library", bundle: .module)
        } footer: {
            if !folders.isEmpty {
                Text("Add the folder to import these positions.", bundle: .module)
            }
        }
    }

    private func row(_ match: ImportPreview.Match) -> some View {
        let selectable = model.canSelect(match)
        let selected = model.isSelected(match)
        return Button {
            model.toggle(match)
        } label: {
            HStack {
                VStack(alignment: .leading) {
                    // Color, not .primary: inside a Button, .primary is relative to the tint.
                    Text(match.book.title)
                        .foregroundStyle(model.section(of: match) == .needsDownload ? Color.secondary : Color.primary)
                    Text(percents(match))
                        .font(.subheadline)
                        .foregroundStyle(Color.secondary)
                    downloadStatus(match)
                }
                Spacer()
                if selected && model.section(of: match) != .needsDownload {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                        .fontWeight(.semibold)
                }
            }
        }
        .disabled(!selectable)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected && selectable ? .isSelected : [])
    }

    /// Progress or a failure, for a row in Download All.
    @ViewBuilder
    private func downloadStatus(_ match: ImportPreview.Match) -> some View {
        switch model.downloadState(of: match) {
        case .waiting:
            Text("Waiting", bundle: .module)
                .font(.subheadline)
                .foregroundStyle(Color.secondary)
        case .downloading:
            ProgressView(value: model.downloadProgress(of: match) ?? 0)
                .accessibilityLabel(Text("Downloading", bundle: .module))
        case let .failed(message):
            Text(message)
                .font(.subheadline)
                .foregroundStyle(Color.secondary)
        case nil:
            EmptyView()
        }
    }

    private func percents(_ match: ImportPreview.Match) -> String {
        let moon = Self.percent(match.imported.percent)
        if let local = model.localPercent(of: match) {
            return String(localized: "Moon+ \(moon) · Liliree \(Self.percent(local))", bundle: .module)
        }
        return String(localized: "Moon+ \(moon)", bundle: .module)
    }

    private static func percent(_ value: Double) -> String {
        value.formatted(.percent.precision(.fractionLength(0)))
    }
}

/// What Import did: counts, then the books that failed and why.
private struct ResultsSections: View {
    let results: MoonImportModel.Results

    var body: some View {
        Section {
            LabeledContent {
                Text(results.imported, format: .number)
            } label: {
                Text("Imported", bundle: .module)
            }
            LabeledContent {
                Text(results.skipped, format: .number)
            } label: {
                Text("Skipped", bundle: .module)
            }
            LabeledContent {
                Text(results.failures.count, format: .number)
            } label: {
                Text("Failed", bundle: .module)
            }
        } footer: {
            if results.skipped > 0 {
                Text("Skipped books already have a position in Liliree.", bundle: .module)
            }
        }
        if !results.failures.isEmpty {
            Section {
                ForEach(results.failures) { failure in
                    VStack(alignment: .leading) {
                        Text(failure.title)
                        Text(failure.message)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            } header: {
                Text("Couldn't import", bundle: .module)
            }
        }
    }
}

// MARK: - Previews

/// Mock data for previews: the samples plus invented file names.
@MainActor
private enum MoonImportPreviewData {
    static let epub = SampleBooks.downloaded[0]
    static let pdf = SampleBooks.downloaded[1]
    /// On the server, not downloaded yet: no key.
    static let earlierEdition = Book(
        source: BookSource(provider: .nextcloud, path: "/Books/Earlier edition.epub"),
        format: .epub,
        title: "Earlier edition"
    )

    static let allSections: [ImportedProgress] = [
        ImportedProgress(fileName: pdf.fileName, percent: 0.3, updatedAt: .now.addingTimeInterval(-3_600)),
        ImportedProgress(fileName: epub.fileName, percent: 0.42, updatedAt: .now.addingTimeInterval(-86_400)),
        ImportedProgress(fileName: earlierEdition.fileName, percent: 0.6),
        ImportedProgress(fileName: "Some Book Not In The Library.epub", percent: 0.1,
                         serverPath: "/Apps/Books/Some Book Not In The Library.epub"),
    ]

    /// Liliree is at 58% in the sample EPUB, newer than Moon+.
    static func sync() -> MockProgressSyncService {
        guard let key = epub.key else { return MockProgressSyncService() }
        let local = ReadingProgress(
            bookKey: key,
            locator: BookLocator(totalProgression: 0.58),
            percent: 0.58,
            updatedAt: .now,
            deviceName: "iPhone"
        )
        return MockProgressSyncService(localProgress: [key: local])
    }

    static func view(_ importer: any ProgressImporter, sync: any ProgressSyncService) -> some View {
        let model = MoonImportModel(importer: importer, books: { [epub, pdf, earlierEdition] }, sync: sync)
        return NavigationStack { MoonImportScreen(model: model, store: .preview) }
    }
}

/// Fails the first selected book, to show a failure in the results.
private struct FailingFirstImporter: ProgressImporter {
    let base: MockProgressImporter

    func locateSourceFolder() async throws -> String? { try await base.locateSourceFolder() }

    func preview(folder: String, library: [Book], localProgress: [BookKey: ReadingProgress]) async throws -> ImportPreview {
        try await base.preview(folder: folder, library: library, localProgress: localProgress)
    }

    func apply(_ selections: [ImportSelection]) async -> [ImportApplyResult] {
        var results = await base.apply(Array(selections.dropFirst()))
        if let first = selections.first {
            results.insert(.init(bookID: first.match.id, outcome: .failed(message: "The server couldn't be reached.")), at: 0)
        }
        return results
    }
}

#if DEBUG
/// Import screen states that need a library behind them, for previews and for screenshots in
/// the simulator (`-LilireeMoonImportDemo server|downloading|nothing`). Invented names only.
public struct MoonImportDemoView: View {
    public enum Scenario: String, CaseIterable, Sendable {
        /// Nothing matched; Moon+'s books are in two server folders that aren't library folders.
        /// Two positions couldn't be read, and the positions come from a backup.
        case server
        /// Download All running: downloading, waiting and failed rows.
        case downloading
        /// No position matches a book on the server, and no backup was used.
        case nothing
    }

    @State private var model: MoonImportModel
    private let scenario: Scenario

    public init(_ scenario: Scenario) {
        self.scenario = scenario
        _model = State(initialValue: Self.model(scenario))
    }

    public var body: some View {
        NavigationStack {
            MoonImportScreen(model: model, store: .preview)
        }
        .task {
            guard scenario == .downloading else { return }
            model.start()
            await model.waitForLoad()
            await model.downloadAll()
        }
    }

    /// A server book in `folder`, not downloaded.
    private static func serverBook(_ name: String, in folder: String) -> Book {
        let path = "\(folder)/\(name)"
        return Book(
            source: BookSource(provider: .nextcloud, path: path),
            format: name.hasSuffix(".pdf") ? .pdf : .epub,
            title: LibraryStore.title(fromFileName: name)
        )
    }

    private static func model(_ scenario: Scenario) -> MoonImportModel {
        let sync = MockProgressSyncService()
        let folder = "/Apps/Books/.Moon+"
        switch scenario {
        case .server:
            let entries = [
                ("Sample Novel.epub", 0.42, "/Apps/Books"),
                ("Another Sample Novel.epub", 0.88, "/Apps/Books"),
                ("Sample Essays.pdf", 0.15, "/Documents/Reading"),
            ].map { name, percent, folder in
                ImportedProgress(fileName: name, percent: percent, serverPath: "\(folder)/\(name)")
            }
            let backup = DateComponents(calendar: .current, year: 2026, month: 12, day: 3, hour: 21).date
            let importer = MockProgressImporter(sourceFolder: folder, entries: entries, unreadable: 2, sourceDate: backup, sync: sync)
            var library = MoonImportModel.Library.readOnly { [] }
            library.folders = { ["/Books"] }
            return MoonImportModel(importer: importer, library: library, sync: sync)
        case .downloading:
            let books = ["Sample Novel.epub", "Another Sample Novel.epub", "Sample Essays.pdf", "Sample Stories.epub", "Sample Poems.epub"]
                .map { serverBook($0, in: "/Apps/Books") }
            let entries = books.enumerated().map { index, book in
                ImportedProgress(fileName: book.fileName, percent: [0.42, 0.88, 0.15, 0.6, 0.05][index], serverPath: book.source.path)
            }
            let progress = [books[0].id: 0.65, books[1].id: 0.2, books[3].id: 0.05]
            var library = MoonImportModel.Library.readOnly { books }
            library.folders = { ["/Apps/Books"] }
            library.downloadProgress = { progress[$0] }
            library.download = { book in
                if book.id == books[2].id { throw LibraryError.downloadFailed(.offline) }
                try await Task.sleep(for: .seconds(3_600))
            }
            let importer = MockProgressImporter(sourceFolder: folder, entries: entries, sourceDate: .now, sync: sync)
            return MoonImportModel(importer: importer, library: library, sync: sync)
        case .nothing:
            let importer = MockProgressImporter(sourceFolder: folder, entries: [], sync: sync)
            return MoonImportModel(importer: importer, library: .readOnly { [] }, sync: sync)
        }
    }
}

#Preview("On your server") {
    MoonImportDemoView(.server)
}

#Preview("Download All") {
    MoonImportDemoView(.downloading)
}

#Preview("Nothing at all") {
    MoonImportDemoView(.nothing)
}
#endif

#Preview("Found, all sections") {
    let sync = MoonImportPreviewData.sync()
    MoonImportPreviewData.view(
        MockProgressImporter(entries: MoonImportPreviewData.allSections, sourceDate: .now.addingTimeInterval(-86_400), sync: sync),
        sync: sync
    )
}

#Preview("Not found") {
    let sync = MockProgressSyncService()
    MoonImportPreviewData.view(MockProgressImporter(sourceFolder: nil, sync: sync), sync: sync)
}

#Preview("Results, one failure") {
    @Previewable @State var model: MoonImportModel = {
        let sync = MoonImportPreviewData.sync()
        let importer = FailingFirstImporter(base: MockProgressImporter(entries: MoonImportPreviewData.allSections, sync: sync))
        return MoonImportModel(
            importer: importer,
            books: { [MoonImportPreviewData.epub, MoonImportPreviewData.pdf, MoonImportPreviewData.earlierEdition] },
            sync: sync
        )
    }()
    NavigationStack {
        MoonImportScreen(model: model, store: .preview)
    }
    .task {
        model.start()
        await model.waitForLoad()
        // The sample EPUB too, so one imports and one fails.
        if let epub = model.rows(in: .alreadyRead).first { model.toggle(epub) }
        await model.apply()
    }
}
