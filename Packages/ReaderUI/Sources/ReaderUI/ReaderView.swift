import Core
import ReadiumNavigator
import ReadiumShared
import SwiftUI

/// The reader screen: content only. Tap the center to show or hide controls.
///
/// Phase 0: opens EPUB and PDF with Readium. Controls, typography and progress come in phase 1.
public struct ReaderView: View {
    private let book: Book

    @State private var state: LoadState = .loading
    @State private var controlsVisible = true

    private enum LoadState {
        case loading
        case loaded(Publication)
        case failed(String)
    }

    public init(book: Book) {
        self.book = book
    }

    public var body: some View {
        content
            .navigationTitle(book.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(controlsVisible ? .visible : .hidden, for: .navigationBar)
            .statusBarHidden(!controlsVisible)
            .animation(.default, value: controlsVisible)
            .task(id: book.id) { await load() }
    }

    @ViewBuilder
    private var content: some View {
        switch state {
        case .loading:
            ProgressView()
        case let .loaded(publication):
            NavigatorView(publication: publication, format: book.format) {
                controlsVisible.toggle()
            }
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

    private func load() async {
        do {
            state = .loaded(try await PublicationLoader().open(book))
            controlsVisible = false
        } catch {
            state = .failed(error.localizedDescription)
        }
    }
}

/// Hosts Readium's EPUB or PDF navigator. Edge taps turn pages; center taps call `onCenterTap`.
struct NavigatorView: UIViewControllerRepresentable {
    let publication: Publication
    let format: BookFormat
    let onCenterTap: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> UIViewController {
        do {
            let navigator: VisualNavigator & UIViewController = switch format {
            case .epub: try EPUBNavigatorViewController(publication: publication, initialLocation: nil)
            case .pdf: try PDFNavigatorViewController(publication: publication, initialLocation: nil)
            }
            context.coordinator.bind(navigator, onCenterTap: { onCenterTap() })
            return navigator
        } catch {
            return UIHostingController(rootView: ContentUnavailableView(
                String(localized: "Can't Open Book", bundle: .module),
                systemImage: "book.closed",
                description: Text(error.localizedDescription)
            ))
        }
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        context.coordinator.onCenterTap = onCenterTap
    }

    @MainActor
    final class Coordinator {
        var onCenterTap: () -> Void = {}
        private var edgeTaps: DirectionalNavigationAdapter?

        func bind(_ navigator: VisualNavigator, onCenterTap: @escaping () -> Void) {
            self.onCenterTap = onCenterTap
            // Edge taps and swipes turn pages. Observers run in order, so this goes first.
            let adapter = DirectionalNavigationAdapter()
            adapter.bind(to: navigator)
            edgeTaps = adapter
            _ = navigator.addObserver(.tap { [weak self] _ in
                self?.onCenterTap()
                return true
            })
        }
    }
}
