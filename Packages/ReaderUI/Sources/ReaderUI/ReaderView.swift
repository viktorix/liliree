import Core
import ReadiumNavigator
import ReadiumShared
import SwiftUI
import UIKit

/// The reader screen: content only. Tap the center to show or hide controls.
///
/// - Paged mode: tap or swipe the edges to turn pages.
/// - Scroll mode: scroll vertically. Edge taps do nothing; a tap anywhere shows controls.
///
/// Reopens the book where the reader left off, and saves progress on every page turn.
public struct ReaderView: View {
    private let book: Book
    private let settings: ReaderSettings
    private let sync: any ProgressSyncService

    @State private var state: LoadState = .loading
    @State private var controlsVisible = true
    @State private var showingSettings = false
    /// Per-book reading mode. `nil` means "Use default".
    @State private var modeOverride: ReadingMode?
    @State private var override: MetadataOverride?
    @Environment(\.colorScheme) private var systemColorScheme

    private enum LoadState {
        case loading
        case loaded(Publication, initialLocation: Locator?)
        case failed(String)
    }

    public init(book: Book, settings: ReaderSettings, sync: any ProgressSyncService) {
        self.book = book
        self.settings = settings
        self.sync = sync
    }

    private var preferences: ReaderPreferences { settings.preferences }
    private var mode: ReadingMode { modeOverride ?? preferences.defaultReadingMode }
    private var isDark: Bool { preferences.isDark(systemIsDark: systemColorScheme == .dark) }

    public var body: some View {
        content
            .navigationTitle(book.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(controlsVisible ? .visible : .hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button(String(localized: "Reading Settings", bundle: .module), systemImage: "textformat.size") {
                        showingSettings = true
                    }
                    .accessibilityIdentifier("reader.settings")
                }
            }
            .statusBarHidden(!controlsVisible)
            .persistentSystemOverlays(controlsVisible ? .automatic : .hidden)
            .animation(.default, value: controlsVisible)
            .preferredColorScheme(preferredColorScheme)
            .sheet(isPresented: $showingSettings) {
                ReaderSettingsSheet(
                    settings: settings,
                    format: book.format,
                    modeOverride: Binding(get: { modeOverride }, set: { setModeOverride($0) })
                )
            }
            .task(id: book.id) { await load() }
    }

    private var preferredColorScheme: ColorScheme? {
        switch preferences.theme {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    @ViewBuilder
    private var content: some View {
        switch state {
        case .loading:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .loaded(publication, initialLocation):
            NavigatorView(
                publication: publication,
                format: book.format,
                initialLocation: initialLocation,
                epubPreferences: preferences.epubPreferences(mode: mode, dark: isDark),
                pdfPreferences: preferences.pdfPreferences(mode: mode, dark: isDark),
                onCenterTap: { controlsVisible.toggle() },
                onLocationChange: { locator in
                    if controlsVisible, !showingSettings { controlsVisible = false }
                    saveProgress(locator)
                }
            )
            .ignoresSafeArea()
            .accessibilityIdentifier("reader.content")
        case let .failed(message):
            ContentUnavailableView(
                String(localized: "Can't Open Book", bundle: .module),
                systemImage: "book.closed",
                description: Text(message)
            )
        }
    }

    // MARK: State

    private func load() async {
        // Synced state is best effort: offline or missing state just opens at the start.
        async let progress = try? book.key.asyncFlatMap { try await sync.progress(for: $0) }
        async let storedOverride = try? book.key.asyncFlatMap { try await sync.metadataOverride(for: $0) }
        do {
            let publication = try await PublicationLoader().open(book)
            override = await storedOverride ?? nil
            modeOverride = override?.readingMode
            let initialLocation = try (await progress ?? nil).flatMap { try Locator($0.locator) }
            state = .loaded(publication, initialLocation: initialLocation)
            controlsVisible = false
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func saveProgress(_ locator: Locator) {
        guard let key = book.key, let bookLocator = try? BookLocator(locator) else { return }
        let progress = ReadingProgress(
            bookKey: key,
            locator: bookLocator,
            percent: locator.locations.totalProgression ?? 0,
            positionIndex: locator.locations.position,
            updatedAt: .now,
            deviceName: UIDevice.current.name
        )
        Task { try? await sync.save(progress) }
    }

    /// The per-book mode is stored in the book's metadata override, so it follows the book
    /// across devices.
    private func setModeOverride(_ mode: ReadingMode?) {
        modeOverride = mode
        guard let key = book.key else { return }
        var updated = override ?? MetadataOverride(bookKey: key, updatedAt: .now)
        updated.readingMode = mode
        updated.updatedAt = .now
        override = updated
        Task { try? await sync.save(updated) }
    }
}

private extension Optional {
    func asyncFlatMap<U>(_ transform: (Wrapped) async throws -> U?) async rethrows -> U? {
        guard let self else { return nil }
        return try await transform(self)
    }
}

/// Hosts Readium's EPUB or PDF navigator. In paged mode, edge taps and swipes turn pages;
/// other taps call `onCenterTap`.
struct NavigatorView: UIViewControllerRepresentable {
    let publication: Publication
    let format: BookFormat
    let initialLocation: Locator?
    let epubPreferences: EPUBPreferences
    let pdfPreferences: PDFPreferences
    let onCenterTap: () -> Void
    let onLocationChange: (Locator) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> UIViewController {
        let coordinator = context.coordinator
        coordinator.parent = self
        do {
            switch format {
            case .epub:
                let navigator = try EPUBNavigatorViewController(
                    publication: publication,
                    initialLocation: initialLocation,
                    config: .init(preferences: epubPreferences)
                )
                navigator.delegate = coordinator
                coordinator.bind(.epub(navigator))
                return navigator
            case .pdf:
                let navigator = try PDFNavigatorViewController(
                    publication: publication,
                    initialLocation: initialLocation,
                    config: .init(preferences: pdfPreferences),
                    delegate: coordinator
                )
                coordinator.bind(.pdf(navigator))
                return navigator
            }
        } catch {
            return UIHostingController(rootView: ContentUnavailableView(
                String(localized: "Can't Open Book", bundle: .module),
                systemImage: "book.closed",
                description: Text(error.localizedDescription)
            ))
        }
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        context.coordinator.parent = self
        context.coordinator.submit(epub: epubPreferences, pdf: pdfPreferences)
    }

    @MainActor
    final class Coordinator: EPUBNavigatorDelegate, PDFNavigatorDelegate {
        enum Navigator {
            case epub(EPUBNavigatorViewController)
            case pdf(PDFNavigatorViewController)

            var visual: any VisualNavigator {
                switch self {
                case let .epub(navigator): navigator
                case let .pdf(navigator): navigator
                }
            }
        }

        var parent: NavigatorView?
        private var navigator: Navigator?
        private var edgeTaps: DirectionalNavigationAdapter?
        private var submittedEPUB: EPUBPreferences?
        private var submittedPDF: PDFPreferences?

        func bind(_ navigator: Navigator) {
            self.navigator = navigator
            submittedEPUB = parent?.epubPreferences
            submittedPDF = parent?.pdfPreferences
            // Edge taps and swipes turn pages. It ignores taps while scrolling, so in scroll
            // mode every tap reaches the observer below. Observers run in order.
            let adapter = DirectionalNavigationAdapter()
            adapter.bind(to: navigator.visual)
            edgeTaps = adapter
            _ = navigator.visual.addObserver(.tap { [weak self] _ in
                self?.parent?.onCenterTap()
                return true
            })
        }

        func submit(epub: EPUBPreferences, pdf: PDFPreferences) {
            switch navigator {
            case let .epub(navigator) where epub != submittedEPUB:
                submittedEPUB = epub
                navigator.submitPreferences(epub)
            case let .pdf(navigator) where pdf != submittedPDF:
                submittedPDF = pdf
                navigator.submitPreferences(pdf)
            default:
                break
            }
        }

        // MARK: NavigatorDelegate

        func navigator(_ navigator: any ReadiumNavigator.Navigator, locationDidChange locator: Locator) {
            parent?.onLocationChange(locator)
        }

        func navigator(_ navigator: any ReadiumNavigator.Navigator, presentError error: NavigatorError) {}
    }
}
