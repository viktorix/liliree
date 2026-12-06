import Core
import CoreMocks
import SwiftUI

/// Asked before a book opens when it has a new file (a first download or a changed file) and
/// earlier reading of another copy may continue:
/// one row per earlier book ("Continue from 42% (Earlier edition.epub)") and "Start Fresh".
/// Cancel leaves the book closed; the question comes back next time.
public struct RelinkQuestionView: View {
    private let question: RelinkCoordinator.Question
    private let message: String?
    private let isWorking: Bool
    private let answer: (RelinkCandidate?) -> Void
    private let retry: () -> Void
    private let cancel: () -> Void

    /// - Parameters:
    ///   - message: Why the last answer didn't go through. The buttons work again.
    ///   - isWorking: An answer is being applied; the buttons wait.
    public init(
        question: RelinkCoordinator.Question,
        message: String? = nil,
        isWorking: Bool = false,
        answer: @escaping (RelinkCandidate?) -> Void,
        retry: @escaping () -> Void,
        cancel: @escaping () -> Void
    ) {
        self.question = question
        self.message = message
        self.isWorking = isWorking
        self.answer = answer
        self.retry = retry
        self.cancel = cancel
    }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    if question.couldNotCheck {
                        Button(String(localized: "Try Again", bundle: .module)) {
                            retry()
                        }
                    } else {
                        ForEach(question.candidates, id: \.previousKey) { candidate in
                            Button(candidate.continueText) {
                                answer(candidate)
                            }
                            .accessibilityIdentifier("relink.candidate")
                        }
                    }
                } header: {
                    Text(question.book.title)
                } footer: {
                    if let message {
                        Text(message)
                    } else if question.couldNotCheck {
                        Text("Liliree couldn't look up where you were in an earlier copy of this book.", bundle: .module)
                    } else {
                        Text("You've read another copy of this book. Continue from where you were, or start from the beginning.", bundle: .module)
                    }
                }
                Section {
                    Button(String(localized: "Start Fresh", bundle: .module)) {
                        answer(nil)
                    }
                    .accessibilityIdentifier("relink.startFresh")
                }
            }
            .disabled(isWorking)
            .navigationTitle(String(localized: "Continue Reading?", bundle: .module))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel", bundle: .module), action: cancel)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

#Preview {
    let book = SampleBooks.downloaded[0]
    RelinkQuestionView(
        question: .init(book: book, candidates: [
            .init(previousKey: BookKey(rawValue: "a"), fileName: "Earlier edition.epub", match: .epubIdentifier,
                  progress: .init(bookKey: BookKey(rawValue: "a"), locator: .init(totalProgression: 0.42), percent: 0.42, updatedAt: .now, deviceName: "iPad")),
            .init(previousKey: BookKey(rawValue: "b"), fileName: book.fileName, match: .fileName),
        ]),
        answer: { _ in }, retry: {}, cancel: {}
    )
}
