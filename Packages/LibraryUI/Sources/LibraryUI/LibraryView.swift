import Core
import CoreMocks
import SwiftUI

/// The library. Phase 0 placeholder: a plain list of books.
/// Phase 1 replaces it with the cover grid, folders, search and pull to refresh.
public struct LibraryView: View {
    private let books: [Book]
    private let onOpen: (Book) -> Void

    public init(books: [Book], onOpen: @escaping (Book) -> Void) {
        self.books = books
        self.onOpen = onOpen
    }

    public var body: some View {
        List(books) { book in
            Button { onOpen(book) } label: {
                BookRow(book: book)
            }
            .tint(.primary)
        }
        .overlay {
            if books.isEmpty {
                ContentUnavailableView(
                    String(localized: "No Books", bundle: .module),
                    systemImage: "books.vertical",
                    description: Text("Books in your library folders appear here.", bundle: .module)
                )
            }
        }
        .navigationTitle(String(localized: "Library", bundle: .module))
    }
}

struct BookRow: View {
    let book: Book

    var body: some View {
        Label {
            VStack(alignment: .leading) {
                Text(book.title)
                if let author = book.author {
                    Text(author)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        } icon: {
            Image(systemName: book.format == .pdf ? "doc.richtext" : "book.closed")
        }
        .accessibilityElement(children: .combine)
    }
}

#Preview {
    NavigationStack {
        LibraryView(books: SampleBooks.downloaded) { _ in }
    }
}
