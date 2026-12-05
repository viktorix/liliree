import Core
import Foundation
import Observation

/// Re-linking: a book whose file changed (a new key) can continue its earlier reading position.
///
/// When a book gets a new key, it's checked against books with synced data:
/// - **Automatically** continued only when the best match is a Nextcloud file ID or EPUB
///   identifier, no other match is at that level, and the new key has no synced data yet.
/// - **Otherwise, with matches, the user is asked**: "Continue from 42% (Earlier edition.epub)?"
///   with one row per match and "Start Fresh". A book with no matches is never asked about.
/// - Errors count as "has data": ask, never continue automatically.
///
/// The question appears when the book is opened, before it opens: the reader can't open at,
/// or save, a position for the new key until it's answered. A save would make the new key look
/// like it has data and change the outcome. Unanswered checks are kept on this device, so the
/// question comes back at the next open.
@MainActor
@Observable
public final class RelinkCoordinator {
    /// The question for a book being opened.
    public struct Question: Identifiable, Sendable {
        public let book: Book
        /// Best match first. Empty when the earlier books couldn't be looked up.
        public let candidates: [RelinkCandidate]

        public var id: Book.ID { book.id }
        /// The earlier books couldn't be looked up; the user can try again or start fresh.
        public var couldNotCheck: Bool { candidates.isEmpty }
    }

    enum Outcome: Equatable {
        /// Nothing to ask: continued automatically, or no matches.
        case settled
        case ask([RelinkCandidate])
        /// The matches couldn't be looked up.
        case couldNotCheck
    }

    /// The open question, if a book being opened needs an answer.
    public var question: Question?

    @ObservationIgnored private let sync: any ProgressSyncService
    @ObservationIgnored private let file: URL
    /// New keys still waiting for a check or an answer.
    @ObservationIgnored private var pending: Set<String>
    @ObservationIgnored private var checks: [String: Task<Outcome, Never>] = [:]

    /// - Parameter file: Where unanswered checks are kept on this device.
    public init(sync: any ProgressSyncService, file: URL) {
        self.sync = sync
        self.file = file
        pending = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) } ?? []
    }

    // MARK: Identities

    /// Registers every book with a key: on library load, and again whenever a key is computed.
    /// Idempotent.
    public func register(_ books: [Book]) async {
        let identities = books.compactMap(Self.identity(of:))
        guard !identities.isEmpty else { return }
        try? await sync.register(identities)
    }

    static func identity(of book: Book) -> BookIdentity? {
        guard let key = book.key else { return nil }
        return BookIdentity(key: key, nextcloudFileID: book.nextcloudFileID, epubIdentifier: book.epubIdentifier, fileName: book.fileName)
    }

    // MARK: New keys

    /// A book got a new key. It's registered and checked now; if it needs the user, the
    /// question waits until the book is opened.
    public func keyComputed(for book: Book) {
        guard let key = book.key?.rawValue else { return }
        pending.insert(key)
        save()
        _ = check(book)
    }

    /// Call before opening a book. `true`: open it now. `false`: `question` is set, and the
    /// book opens after `answer(_:)`.
    public func prepareToOpen(_ book: Book) async -> Bool {
        guard let key = book.key?.rawValue, pending.contains(key) else { return true }
        switch await check(book).value {
        case .settled:
            return true
        case let .ask(candidates):
            question = Question(book: book, candidates: candidates)
            return false
        case .couldNotCheck:
            question = Question(book: book, candidates: [])
            return false
        }
    }

    /// The user's answer. `nil` is "Start Fresh": nothing is called. A candidate continues it.
    /// Returns the book to open, or `nil` if it can't open yet (the relink failed; the question
    /// stays).
    public func answer(_ candidate: RelinkCandidate?) async -> Book? {
        guard let question, let key = question.book.key else { return nil }
        if let candidate {
            do {
                try await sync.relink(key, continuing: candidate.previousKey)
            } catch {
                return nil
            }
        }
        settle(key.rawValue)
        self.question = nil
        return question.book
    }

    /// "Try Again" after the matches couldn't be looked up.
    public func retry() async -> Bool {
        guard let book = question?.book else { return true }
        question = nil
        return await prepareToOpen(book)
    }

    /// Closes the question without an answer. The book doesn't open, and the question comes
    /// back next time.
    public func dismiss() {
        question = nil
    }

    // MARK: Checking

    /// One check per key at a time, so an automatic relink can't race a second check that
    /// would then see the copied data and ask.
    private func check(_ book: Book) -> Task<Outcome, Never> {
        let key = book.key?.rawValue ?? ""
        if let running = checks[key] { return running }
        let sync = sync
        let task = Task { @MainActor in
            await self.register([book])
            let outcome = await Self.evaluate(book, sync: sync)
            if outcome == .settled { self.settle(key) }
            self.checks[key] = nil
            return outcome
        }
        checks[key] = task
        return task
    }

    /// The rule. Continues automatically only for a unique strong match into an empty key.
    static func evaluate(_ book: Book, sync: any ProgressSyncService) async -> Outcome {
        guard let identity = identity(of: book), let key = book.key else { return .settled }
        let candidates: [RelinkCandidate]
        do {
            candidates = try await sync.relinkCandidates(for: identity)
        } catch {
            return .couldNotCheck
        }
        guard let top = candidates.first else { return .settled }
        let strong = top.match == .nextcloudFileID || top.match == .epubIdentifier
        let unique = candidates.filter { $0.match == top.match }.count == 1
        // An error counts as "has data".
        let hasData = (try? await sync.hasSyncedData(for: key)) ?? true
        guard strong, unique, !hasData else { return .ask(candidates) }
        do {
            try await sync.relink(key, continuing: top.previousKey)
            return .settled
        } catch {
            return .ask(candidates)
        }
    }

    private func settle(_ key: String) {
        pending.remove(key)
        save()
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(pending).write(to: file, options: .atomic)
        } catch {
            // Not saved: an unanswered question may not come back after a restart.
        }
    }
}

extension RelinkCandidate {
    /// "Continue from 42% (Earlier edition.epub)", or without a percent when there's no position.
    public var continueText: String {
        if let percent = progress?.percent {
            let formatted = percent.formatted(.percent.precision(.fractionLength(0)))
            return String(localized: "Continue from \(formatted) (\(fileName))", bundle: .module)
        }
        return String(localized: "Continue from \(fileName)", bundle: .module)
    }
}
