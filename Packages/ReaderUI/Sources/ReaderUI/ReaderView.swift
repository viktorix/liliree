import Core
import ReadiumNavigator
import ReadiumShared
import SwiftUI
import UIKit
import WebKit

/// The reader screen: content only. Tap the center to show or hide controls.
///
/// - Paged mode: tap or swipe the edges to turn pages.
/// - Scroll mode: scroll vertically. Edge taps do nothing; a tap anywhere shows controls.
///
/// Reopens the book where the reader left off, and saves progress on every page turn.
///
/// While VoiceOver runs, the controls stay on screen, because a tap only moves VoiceOver's
/// focus. A three-finger swipe left or right turns one page (see `VoiceOverPaging`).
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
    /// The latest location, so the navigator reopens there when it's rebuilt.
    @State private var lastLocation: Locator?
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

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
    /// VoiceOver users can't tap the page to bring the controls back, so they stay.
    private var showsControls: Bool { controlsVisible || voiceOverEnabled }

    public var body: some View {
        content
            .navigationTitle(book.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(showsControls ? .visible : .hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button(String(localized: "Reading Settings", bundle: .module), systemImage: "textformat.size") {
                        showingSettings = true
                    }
                    .accessibilityIdentifier("reader.settings")
                }
            }
            .statusBarHidden(!showsControls)
            .persistentSystemOverlays(showsControls ? .automatic : .hidden)
            .animation(.default, value: showsControls)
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
                initialLocation: lastLocation ?? initialLocation,
                voiceOver: voiceOverEnabled,
                epubPreferences: preferences.epubPreferences(mode: mode, dark: isDark),
                pdfPreferences: preferences.pdfPreferences(mode: mode, dark: isDark),
                onCenterTap: { controlsVisible.toggle() },
                onLocationChange: { locator in
                    if controlsVisible, !showingSettings { controlsVisible = false }
                    lastLocation = locator
                    saveProgress(locator)
                }
            )
            // The navigator is set up differently for VoiceOver, so it's rebuilt, at the
            // current location, when VoiceOver turns on or off.
            .id(voiceOverEnabled)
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
/// other taps call `onCenterTap`. While VoiceOver runs, three-finger swipes turn one page.
struct NavigatorView: UIViewControllerRepresentable {
    let publication: Publication
    let format: BookFormat
    let initialLocation: Locator?
    /// Whether VoiceOver was running when the navigator was made.
    let voiceOver: Bool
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
                    // Readium shows EPUBs in scroll mode while VoiceOver runs. Its horizontal
                    // chapter scroll view would then take three-finger swipes and move a whole
                    // chapter. With VoiceOver off, this changes nothing.
                    config: .init(preferences: epubPreferences, disablePageTurnsWhileScrolling: voiceOver)
                )
                navigator.delegate = coordinator
                coordinator.bind(.epub(navigator))
                return navigator
            case .pdf:
                let navigator = try ReaderPDFNavigatorViewController(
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
            case pdf(ReaderPDFNavigatorViewController)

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
            bindVoiceOver(navigator)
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

        // MARK: VoiceOver page turns

        /// Positions in the publication, for "Page X of Y". `nil` until they're loaded.
        private var positionCount: Int?
        /// Resumes the turn waiting for its new location.
        private var locationWaiter: (id: Int, continuation: CheckedContinuation<Void, Never>)?
        private var nextWaiterID = 0
        private var turnTask: Task<Void, Never>?

        private func bindVoiceOver(_ navigator: Navigator) {
            switch navigator {
            case let .epub(epub):
                epub.accessibilityScrollHandler = { [weak self] in self?.accessibilityScroll($0) }
            case let .pdf(pdf):
                pdf.accessibilityScrollHandler = { [weak self] in self?.accessibilityScroll($0) }
                // Lets read all carry on to the next page, as Readium does for EPUBs.
                pdf.view.accessibilityTraits.insert(.causesPageTurn)
            }
            // Readium's `Publication` isn't `Sendable`, but reading its positions is safe:
            // Readium loads them once and caches them.
            nonisolated(unsafe) let publication = navigator.visual.publication
            Task { [weak self] in
                let count = try? await publication.positions().get().count
                self?.positionCount = count
            }
        }

        /// Handles a VoiceOver scroll, or returns `nil` to leave it to Readium.
        private func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool? {
            guard
                UIAccessibility.isVoiceOverRunning,
                let navigator,
                let turn = VoiceOverPaging.turn(for: direction)
            else { return nil }

            switch navigator {
            case let .epub(epub):
                // Readium moves read all into the next chapter.
                guard !VoiceOverPaging.isContinuousReading(direction) else { return nil }
                return turnEPUB(epub, turn)
            case let .pdf(pdf):
                return turnPDF(pdf, turn)
            }
        }

        /// Scrolls the chapter by one screen, or crosses into the next or previous chapter at
        /// its edge. Returns `false` at the start and end of the book.
        private func turnEPUB(_ epub: EPUBNavigatorViewController, _ turn: PageTurn) -> Bool {
            if
                epub.publication.metadata.layout != .fixed,
                let scrollView = Self.visibleChapterScrollView(in: epub.view),
                // A paginated chapter is wider than the screen; Readium turns its pages.
                scrollView.contentSize.width <= scrollView.bounds.width + 1
            {
                let insets = scrollView.adjustedContentInset
                let geometry = VoiceOverPaging.ScrollGeometry(
                    offset: scrollView.contentOffset.y,
                    viewportHeight: scrollView.bounds.height,
                    contentHeight: scrollView.contentSize.height,
                    insetTop: insets.top,
                    insetBottom: insets.bottom
                )
                if let target = VoiceOverPaging.screenOffset(geometry, turn: turn) {
                    scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: target), animated: false)
                    finishTurn(focusingTopOf: epub, move: nil)
                    return true
                }
            }

            let chapterIndex = epub.currentLocation.flatMap { epub.publication.readingOrder.firstIndexWithHREF($0.href) }
            guard !VoiceOverPaging.isBookEdge(
                turn: turn,
                chapterIndex: chapterIndex,
                chapterCount: epub.publication.readingOrder.count
            ) else { return false }

            finishTurn(focusingTopOf: epub) {
                let options = NavigatorGoOptions(animated: false)
                return switch turn {
                case .forward: await epub.goForward(options: options)
                case .backward: await epub.goBackward(options: options)
                }
            }
            return true
        }

        /// Turns one PDF page. PDFKit handles most swipes itself; this covers the ones it passes
        /// on, such as left and right in scroll mode.
        private func turnPDF(_ pdf: ReaderPDFNavigatorViewController, _ turn: PageTurn) -> Bool {
            if let pdfView = pdf.pdfView, pdf.publication.readingOrder.count <= 1 {
                let canMove = turn == .forward ? pdfView.canGoToNextPage : pdfView.canGoToPreviousPage
                guard canMove else { return false }
            }
            finishTurn(focusingTopOf: nil) {
                let options = NavigatorGoOptions(animated: false)
                return switch turn {
                case .forward: await pdf.goForward(options: options)
                case .backward: await pdf.goBackward(options: options)
                }
            }
            return true
        }

        /// Runs `move` (if any), waits for the new location, then moves VoiceOver to the top of
        /// the page and says the page number.
        private func finishTurn(
            focusingTopOf epub: EPUBNavigatorViewController?,
            move: (@MainActor () async -> Bool)?
        ) {
            turnTask?.cancel()
            turnTask = Task { [weak self] in
                guard let self else { return }
                let waiting = Task { await self.nextLocationChange() }
                if let move, !(await move()) {
                    waiting.cancel()
                    return
                }
                await waiting.value
                guard !Task.isCancelled, let navigator = self.navigator else { return }
                if let epub {
                    _ = await epub.evaluateJavaScript(VoiceOverPaging.focusTopOfPageScript)
                }
                let locator = navigator.visual.currentLocation
                let text = VoiceOverPaging.announcement(
                    position: locator?.locations.position,
                    total: self.positionCount,
                    totalProgression: locator?.locations.totalProgression
                )
                UIAccessibility.post(notification: .pageScrolled, argument: text)
            }
        }

        /// Waits for the navigator's next location, or one second, whichever comes first.
        private func nextLocationChange() async {
            nextWaiterID += 1
            let id = nextWaiterID
            await withCheckedContinuation { continuation in
                locationWaiter?.continuation.resume()
                locationWaiter = (id, continuation)
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(1))
                    self?.resumeLocationWaiter(id: id)
                }
            }
        }

        private func resumeLocationWaiter(id: Int? = nil) {
            guard let waiter = locationWaiter, id == nil || waiter.id == id else { return }
            locationWaiter = nil
            waiter.continuation.resume()
        }

        /// The scroll view of the chapter on screen. Readium keeps the chapters around it loaded
        /// off screen, each in its own web view.
        private static func visibleChapterScrollView(in root: UIView) -> UIScrollView? {
            var best: (scrollView: UIScrollView, area: CGFloat)?
            var stack = [root]
            while let view = stack.popLast() {
                if let webView = view as? WKWebView {
                    let visible = webView.convert(webView.bounds, to: root).intersection(root.bounds)
                    let area = visible.isNull ? 0 : visible.width * visible.height
                    if area > (best?.area ?? 0) { best = (webView.scrollView, area) }
                    continue
                }
                stack.append(contentsOf: view.subviews)
            }
            return best?.scrollView
        }

        // MARK: NavigatorDelegate

        func navigator(_ navigator: any ReadiumNavigator.Navigator, locationDidChange locator: Locator) {
            parent?.onLocationChange(locator)
            resumeLocationWaiter()
        }

        func navigator(_ navigator: any ReadiumNavigator.Navigator, presentError error: NavigatorError) {}
    }
}
