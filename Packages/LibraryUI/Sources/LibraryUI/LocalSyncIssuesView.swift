import Core
import CoreMocks
import SwiftUI

/// Settings → Sync → "Some sync data couldn't be saved on this iPhone.": which books and
/// files, in plain words, and Try Again. Nothing is offered for deleting or resetting: the
/// engine keeps the affected files as they are.
public struct LocalSyncIssuesView: View {
    private let items: [LocalSyncIssues.Item]
    private let isRetrying: Bool
    private let retry: () -> Void

    /// - Parameters:
    ///   - items: From `LocalSyncIssues.items(for:books:)`.
    ///   - isRetrying: Try Again is running; the button waits.
    public init(items: [LocalSyncIssues.Item], isRetrying: Bool, retry: @escaping () -> Void) {
        self.items = items
        self.isRetrying = isRetrying
        self.retry = retry
    }

    public var body: some View {
        List {
            if items.isEmpty {
                Section {
                    Text("All sync data is saved.", bundle: .module)
                }
            } else {
                Section {
                    ForEach(items, id: \.self) { item in
                        Text(item.title)
                    }
                } footer: {
                    Text("Liliree tries again each time it opens. Nothing is deleted.", bundle: .module)
                }
                Section {
                    Button(action: retry) {
                        HStack {
                            Text("Try Again", bundle: .module)
                            if isRetrying {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isRetrying)
                }
            }
        }
        .navigationTitle(Text("Sync Data", bundle: .module))
        .navigationBarTitleDisplayMode(.inline)
    }
}

#Preview {
    NavigationStack {
        LocalSyncIssuesView(
            items: [.book(SampleBooks.downloaded[0].title), .bookData, .syncSettings],
            isRetrying: false
        ) {}
    }
}
