import Core
import CoreMocks
import LibraryUI
import ReaderUI
import SwiftUI

@main
struct LilireeApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}

/// Composition root. Phase 0 wires the UI to the bundled sample books.
/// Phase 1 replaces the samples with `CloudClient` and the real library.
struct RootView: View {
    @State private var path: [Book] = []

    var body: some View {
        NavigationStack(path: $path) {
            LibraryView(books: SampleBooks.downloaded) { book in
                path.append(book)
            }
            .navigationDestination(for: Book.self) { book in
                ReaderView(book: book)
            }
        }
        #if DEBUG
        .onAppear(perform: openSampleFromLaunchArgument)
        #endif
    }

    #if DEBUG
    /// `-LilireeOpenSample epub|pdf` opens a sample book on launch, for screenshots in automation.
    private func openSampleFromLaunchArgument() {
        guard let format = UserDefaults.standard.string(forKey: "LilireeOpenSample").flatMap(BookFormat.init(rawValue:)),
              let book = SampleBooks.downloaded.first(where: { $0.format == format }) else { return }
        path = [book]
    }
    #endif
}
