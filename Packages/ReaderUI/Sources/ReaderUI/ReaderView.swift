import Core
import ReadiumNavigator
@preconcurrency import ReadiumShared
import SwiftUI
import UIKit

/// The reader screen: content only. Tap the center to show or hide controls.
///
/// - Paged mode: tap or swipe the edges to turn pages.
/// - Scroll mode: scroll vertically. Edge taps do nothing; a tap anywhere shows controls.
///
/// Reopens the book where the reader left off, and saves progress on every page turn. If
/// another device is further ahead, offers to go there.
public struct ReaderView: View {
    private let book: Book
    private let settings: ReaderSettings
    private let sync: any ProgressSyncService
    private let device: DeviceProvider

    @State private var state: LoadState = .loading
    @State private var controlsVisible = true
    @State private var showingSettings = false
    /// Per-book reading mode. `nil` means "Use default".
    @State private var modeOverride: ReadingMode?
    @State private var override: MetadataOverride?
    @State private var position: ReadingPosition?
    /// Another device's position, offered with "Go there?".
    @State private var offer: ReadingProgress?
    @State private var saveGate = ProgressSaveGate()
    @State private var navigation: NavigationRequest?
    @Environment(\.colorScheme) private var systemColorScheme

    private enum LoadState {
        case loading
        case loaded(Publication, initialLocation: Locator?)
        case failed(String)
    }

    /// - Parameter device: This device, waiting until it's known. Saves are stamped with it.
    public init(book: Book, settings: ReaderSettings, sync: any ProgressSyncService, device: @escaping DeviceProvider) {
        self.book = book
        self.settings = settings
        self.sync = sync
        self.device = device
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
            .overlay(alignment: .bottom) {
                if let offer, case .loaded = state {
                    ResumePromptView(message: ResumePrompt.message(for: offer), goThere: goThere, stay: { self.offer = nil })
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.default, value: offer)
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
                navigation: navigation,
                epubPreferences: preferences.epubPreferences(mode: mode, dark: isDark),
                pdfPreferences: preferences.pdfPreferences(mode: mode, dark: isDark),
                onCenterTap: { controlsVisible.toggle() },
                onLocationChange: locationChanged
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
        let position = book.key.map { ReadingPosition(key: $0, device: device, sync: sync) }
        self.position = position
        saveGate = ProgressSaveGate()
        // The server check runs while the book file opens; the start position is chosen after both.
        async let opening = position?.open()
        async let storedOverride = position?.metadataOverride()
        do {
            let publication = try await PublicationLoader().open(book)
            let (stored, lateOverride) = await storedOverride ?? (nil, nil)
            override = stored
            modeOverride = override?.readingMode
            if let lateOverride { Task { await applyLate(lateOverride) } }
            let opened = await opening
            // A position that can't be resolved opens at the start. Nothing is saved over it
            // until the reader turns a page (see `ProgressSaveGate`).
            var initialLocation: Locator?
            if let start = opened?.start { initialLocation = await publication.resolve(start.locator) }
            saveGate = ProgressSaveGate(openedAt: .now, start: initialLocation.flatMap { try? BookLocator($0) })
            state = .loaded(publication, initialLocation: initialLocation)
            controlsVisible = false
            offer = opened?.offer
            if let opened, let lateStart = opened.lateStart {
                // Sync was still starting. Go to the saved position if the reader hasn't moved;
                // otherwise offer it, so a page turn from the start can't hide it.
                if let saved = await lateStart.value, saved != opened.offer {
                    if !saveGate.hasMoved, let target = await publication.resolve(saved.locator) {
                        if let core = try? BookLocator(target) { saveGate.reopen(at: core) }
                        navigation = NavigationRequest(locator: target) { _ in }
                    } else if offer == nil {
                        offer = saved
                    }
                }
            }
            if let opened, let position, let latePull = opened.latePull {
                let pulled = await latePull.value
                if offer == nil, let late = await position.offer(afterLatePull: pulled, openedAt: opened.start) {
                    offer = late
                }
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func locationChanged(_ locator: Locator) {
        if controlsVisible, !showingSettings { controlsVisible = false }
        guard let position, let bookLocator = try? BookLocator(locator), saveGate.shouldSave(bookLocator) else { return }
        // Turning the page answers the prompt with "Stay".
        offer = nil
        position.save(bookLocator)
    }

    /// A metadata override that arrived after the book opened, unless the reader changed it meanwhile.
    private func applyLate(_ read: Task<MetadataOverride?, Never>) async {
        guard let late = await read.value, override == nil else { return }
        override = late
        modeOverride = late.readingMode
    }

    /// Navigates to the offered position, then saves it as this device's newest position.
    private func goThere() {
        guard let offer, let position, case let .loaded(publication, _) = state else { return }
        self.offer = nil
        Task {
            // An offered position that can't be found in this file leaves the reader where it is.
            guard let target = await publication.resolve(offer.locator) else { return }
            navigation = NavigationRequest(locator: target) { moved in
                guard moved, let saved = try? BookLocator(target) else { return }
                position.accept(offer, at: saved)
            }
        }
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

/// A request to move the navigator, made once per request.
struct NavigationRequest {
    let id = UUID()
    let locator: Locator
    /// Called with whether the navigator moved.
    let completion: @MainActor (Bool) -> Void
}

/// Hosts Readium's EPUB or PDF navigator. In paged mode, edge taps and swipes turn pages;
/// other taps call `onCenterTap`.
struct NavigatorView: UIViewControllerRepresentable {
    let publication: Publication
    let format: BookFormat
    let initialLocation: Locator?
    let navigation: NavigationRequest?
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
        if let navigation { context.coordinator.navigate(navigation) }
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
        private var handledNavigation: UUID?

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

        func navigate(_ request: NavigationRequest) {
            guard request.id != handledNavigation, let navigator else { return }
            handledNavigation = request.id
            Task {
                // Through the concrete navigators, which are main-actor view controllers.
                let moved = switch navigator {
                case let .epub(epub): await epub.go(to: request.locator, options: NavigatorGoOptions(animated: false))
                case let .pdf(pdf): await pdf.go(to: request.locator, options: NavigatorGoOptions(animated: false))
                }
                request.completion(moved)
            }
        }

        // MARK: NavigatorDelegate

        func navigator(_ navigator: any ReadiumNavigator.Navigator, locationDidChange locator: Locator) {
            parent?.onLocationChange(locator)
        }

        func navigator(_ navigator: any ReadiumNavigator.Navigator, presentError error: NavigatorError) {}
    }
}
