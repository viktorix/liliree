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
                    .disabled(model.isApplying)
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
        if preview.matches.isEmpty {
            Section {
                Text("No books in your library match Moon+ Reader's reading positions.", bundle: .module)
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
            } header: {
                Text("Download to import", bundle: .module)
            } footer: {
                Text("Download these books, then import again.", bundle: .module)
            }
        }
        if !preview.unmatched.isEmpty {
            Section {
                DisclosureGroup {
                    ForEach(preview.unmatched) { entry in
                        Text(entry.fileName)
                            .foregroundStyle(.secondary)
                    }
                } label: {
                    LabeledContent {
                        Text(preview.unmatched.count, format: .number)
                    } label: {
                        Text("Not in your library", bundle: .module)
                    }
                }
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

/// Mock data for previews: the samples plus the mock's invented file names.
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
        ImportedProgress(fileName: "Some Book Not In The Library.epub", percent: 0.1),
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

#Preview("Found, all sections") {
    let sync = MoonImportPreviewData.sync()
    MoonImportPreviewData.view(MockProgressImporter(entries: MoonImportPreviewData.allSections, sync: sync), sync: sync)
}

#Preview("Not found") {
    let sync = MockProgressSyncService()
    MoonImportPreviewData.view(MockProgressImporter(sourceFolder: nil, sync: sync), sync: sync)
}

#Preview("Nothing matched") {
    let sync = MockProgressSyncService()
    let entries = [ImportedProgress(fileName: "Some Book Not In The Library.epub", percent: 0.1)]
    MoonImportPreviewData.view(MockProgressImporter(entries: entries, sync: sync), sync: sync)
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
