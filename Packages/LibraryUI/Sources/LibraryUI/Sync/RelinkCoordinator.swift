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
/// Matches come from the engine's cache. **"No matches" is final only when that cache is
/// current** (the account engine finished a launch pull online this session; the signed-out
/// engine's local data is always final). Until then the key stays pending: opening waits a
/// little for the pull, then opens without asking, and pending keys are checked again after
/// the next pull. If the user read meanwhile, the new key has data, so the next open asks.
///
/// The question appears when the book is opened, before it opens: the reader can't open at,
/// or save, a position for the new key until it's answered. Pending keys are kept per account
/// and sync folder, so a key is never checked against another account's data.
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
        /// Nothing more to do: continued automatically, or no matches in a current cache.
        case settled
        case ask([RelinkCandidate])
        /// The matches couldn't be looked up.
        case couldNotCheck
        /// No matches yet, but the cache isn't current: check again later.
        case notYet
    }

    /// The open question, if a book being opened needs an answer.
    public var question: Question?
    /// Why the last answer didn't go through, shown in the question.
    public private(set) var message: String?
    /// An answer is being applied; the question's buttons wait.
    public private(set) var isAnswering = false

    /// How long opening waits for the launch pull (and for an engine), like `pullOnOpen`.
    public static let openTimeout: Duration = .seconds(3)

    @ObservationIgnored private let sync: any ProgressSyncService
    @ObservationIgnored private let cacheIsCurrent: @MainActor (Duration) async -> Bool
    @ObservationIgnored private let pendingFile: @MainActor (Duration) async -> URL?
    @ObservationIgnored private let legacyFile: URL?
    @ObservationIgnored private var checks: [String: Task<Outcome, Never>] = [:]
    /// New keys being filed and first checked. Opening waits for these, so it can't miss a key.
    @ObservationIgnored private var arrivals: [String: Task<Void, Never>] = [:]

    /// - Parameters:
    ///   - cacheIsCurrent: Waits up to the given time for the sync cache to be current; `false` if it isn't.
    ///   - pendingFile: Where pending keys are kept for the current account and sync folder (or
    ///     signed out). Waits up to the given time for an engine; `nil` if none runs.
    ///   - legacyFile: A single list from an earlier build, moved into the first list used.
    public init(
        sync: any ProgressSyncService,
        cacheIsCurrent: @escaping @MainActor (Duration) async -> Bool,
        pendingFile: @escaping @MainActor (Duration) async -> URL?,
        legacyFile: URL? = nil
    ) {
        self.sync = sync
        self.cacheIsCurrent = cacheIsCurrent
        self.pendingFile = pendingFile
        self.legacyFile = legacyFile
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

    /// A book got a new key. It's kept pending and checked now; if it needs the user, the
    /// question waits until the book is opened.
    public func keyComputed(for book: Book) {
        guard let key = book.key?.rawValue else { return }
        arrivals[key] = Task { @MainActor in
            defer { arrivals[key] = nil }
            // Before the first unlock no engine runs yet: wait for one.
            guard let file = await pendingFile(.seconds(3600)) else { return }
            update(file) { $0.insert(key) }
            _ = await check(book, file: file, current: await cacheIsCurrent(.zero)).value
        }
    }

    /// Call before opening a book. `true`: open it now. `false`: `question` is set, and the
    /// book opens after `answer(_:)`.
    public func prepareToOpen(_ book: Book) async -> Bool {
        message = nil
        guard let key = book.key?.rawValue else { return true }
        // A new key being filed, or a check already running (from the download), finishes first.
        if let arrival = arrivals[key] { await arrival.value }
        guard let file = await pendingFile(Self.openTimeout) else { return true }
        if let running = checks[key] { _ = await running.value }
        guard pending(file).contains(key) else { return true }
        let current = await cacheIsCurrent(Self.openTimeout)
        switch await check(book, file: file, current: current).value {
        case .settled, .notYet:
            // Not yet: the pull hasn't finished. Open without asking; the key stays pending.
            return true
        case let .ask(candidates):
            question = Question(book: book, candidates: candidates)
            return false
        case .couldNotCheck:
            question = Question(book: book, candidates: [])
            return false
        }
    }

    /// After a launch pull: checks pending keys again, for the books in `books`. Keys now
    /// without matches settle; a unique strong match into a still-empty key continues
    /// automatically; anything else waits for the question at the next open.
    public func recheckPending(in books: [Book]) async {
        guard let file = await pendingFile(.zero) else { return }
        let current = await cacheIsCurrent(.zero)
        let keys = pending(file)
        for book in books {
            guard let key = book.key?.rawValue, keys.contains(key), checks[key] == nil else { continue }
            _ = await check(book, file: file, current: current).value
        }
    }

    /// The user's answer. `nil` is "Start Fresh": nothing is called. A candidate continues it.
    /// Returns the book to open, or `nil` if it can't open yet: the relink failed, `message`
    /// says so, and the question stays.
    public func answer(_ candidate: RelinkCandidate?) async -> Book? {
        guard let question, let key = question.book.key else { return nil }
        isAnswering = true
        defer { isAnswering = false }
        message = nil
        if let candidate {
            do {
                try await sync.relink(key, continuing: candidate.previousKey)
            } catch {
                message = String(localized: "Couldn't continue from that copy. Try again, or start fresh.", bundle: .module)
                return nil
            }
        }
        if let file = await pendingFile(Self.openTimeout) { update(file) { $0.remove(key.rawValue) } }
        self.question = nil
        return question.book
    }

    /// "Try Again" after the matches couldn't be looked up.
    public func retry() async -> Bool {
        guard let book = question?.book else { return true }
        isAnswering = true
        defer { isAnswering = false }
        question = nil
        return await prepareToOpen(book)
    }

    /// Closes the question without an answer. The book doesn't open, and the question comes
    /// back next time.
    public func dismiss() {
        question = nil
        message = nil
    }

    // MARK: Checking

    /// One check per key at a time, so an automatic relink can't race a second check that
    /// would then see the copied data and ask.
    private func check(_ book: Book, file: URL, current: Bool) -> Task<Outcome, Never> {
        let key = book.key?.rawValue ?? ""
        if let running = checks[key] { return running }
        let sync = sync
        let task = Task { @MainActor in
            await self.register([book])
            let outcome = await Self.evaluate(book, sync: sync, cacheIsCurrent: current)
            if outcome == .settled { self.update(file) { $0.remove(key) } }
            self.checks[key] = nil
            return outcome
        }
        checks[key] = task
        return task
    }

    /// The rule. Continues automatically only for a unique strong match into an empty key.
    /// "No matches" settles only with a current cache.
    static func evaluate(_ book: Book, sync: any ProgressSyncService, cacheIsCurrent: Bool) async -> Outcome {
        guard let identity = identity(of: book), let key = book.key else { return .settled }
        let candidates: [RelinkCandidate]
        do {
            candidates = try await sync.relinkCandidates(for: identity)
        } catch {
            return .couldNotCheck
        }
        guard let top = candidates.first else { return cacheIsCurrent ? .settled : .notYet }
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

    // MARK: Pending keys

    private func pending(_ file: URL) -> Set<String> {
        migrateLegacy(into: file)
        return (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) } ?? []
    }

    private func update(_ file: URL, _ change: (inout Set<String>) -> Void) {
        var keys = pending(file)
        change(&keys)
        write(keys, to: file)
    }

    private func write(_ keys: Set<String>, to file: URL) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(keys).write(to: file, options: .atomic)
        } catch {
            // Not saved: an unanswered question may not come back after a restart.
        }
    }

    /// An earlier build kept one list for the device. Its keys move to the first list used
    /// (the account and sync folder in use), then it's removed.
    private func migrateLegacy(into file: URL) {
        guard let legacyFile, file != legacyFile, let data = try? Data(contentsOf: legacyFile) else { return }
        let old = (try? JSONDecoder().decode(Set<String>.self, from: data)) ?? []
        let existing = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) } ?? []
        write(existing.union(old), to: file)
        try? FileManager.default.removeItem(at: legacyFile)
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
