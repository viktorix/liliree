import Core
import Foundation

/// The sync service the screens use. Forwards to the current engine.
///
/// Engines are created off the main thread and replaced when the account changes. While no
/// engine is ready, calls wait for one instead of failing, so a page turn during start-up is
/// still saved.
public actor SyncServiceProxy: ProgressSyncService {
    private var current: (any ProgressSyncService)?
    private var waiters: [CheckedContinuation<any ProgressSyncService, Never>] = []
    /// While signed out: books saved to, so signing in can copy them all, even books no
    /// longer in the library.
    private var keyLog: URL?
    private var loggedKeys: Set<String> = []

    public init(_ service: (any ProgressSyncService)? = nil) {
        current = service
    }

    /// Makes later calls wait for the next `use(_:)`. Calls already forwarded finish on the old service.
    func suspend() {
        current = nil
    }

    func use(_ service: any ProgressSyncService, loggingKeysTo keyLog: URL? = nil) {
        self.keyLog = keyLog
        loggedKeys = keyLog.map(Self.loggedKeys(at:)) ?? []
        current = service
        let waiting = waiters
        waiters = []
        waiting.forEach { $0.resume(returning: service) }
    }

    var service: any ProgressSyncService {
        get async {
            if let current { return current }
            return await withCheckedContinuation { waiters.append($0) }
        }
    }

    static func loggedKeys(at url: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode(Set<String>.self, from: data)) ?? []
    }

    private func log(_ key: BookKey) {
        guard let keyLog, loggedKeys.insert(key.rawValue).inserted else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try? encoder.encode(loggedKeys).write(to: keyLog, options: .atomic)
    }

    // MARK: ProgressSyncService

    public func register(_ identities: [BookIdentity]) async throws { try await service.register(identities) }
    public func relinkCandidates(for identity: BookIdentity) async throws -> [RelinkCandidate] { try await service.relinkCandidates(for: identity) }
    public func hasSyncedData(for bookKey: BookKey) async throws -> Bool { try await service.hasSyncedData(for: bookKey) }
    public func relink(_ newKey: BookKey, continuing previousKey: BookKey) async throws { try await service.relink(newKey, continuing: previousKey) }
    public func progress(for bookKey: BookKey) async throws -> ReadingProgress? { try await service.progress(for: bookKey) }
    public func save(_ progress: ReadingProgress) async throws { log(progress.bookKey); try await service.save(progress) }
    public func pullOnLaunch() async throws { try await service.pullOnLaunch() }
    /// Retries on the current engine; does nothing while none runs or it's being replaced. Doesn't wait.
    public func retryLaunchPull() async throws {
        guard let current else { return }
        try await current.retryLaunchPull()
    }
    /// What the current engine knows; `.notRun` while none runs or it's being replaced. Doesn't wait.
    public func lastLaunchPull() async -> LaunchPullStatus {
        guard let current else { return LaunchPullStatus(outcome: .notRun) }
        return await current.lastLaunchPull()
    }
    /// What the current engine knows; `.unknown` while none runs or it's being replaced. Doesn't wait.
    public func remoteState(ofSharedFile name: SharedSyncFile) async -> RemoteFileState {
        guard let current else { return .unknown }
        return await current.remoteState(ofSharedFile: name)
    }
    public func pullOnOpen(for bookKey: BookKey) async throws -> ReadingProgress? { try await service.pullOnOpen(for: bookKey) }
    public func flush() async throws { try await service.flush() }
    public func library() async throws -> SyncedLibrary? { try await service.library() }
    public func save(_ library: SyncedLibrary) async throws { try await service.save(library) }
    public func settings() async throws -> SyncedReaderSettings? { try await service.settings() }
    public func save(_ settings: SyncedReaderSettings) async throws { try await service.save(settings) }
    public func applyImport(_ selection: ImportSelection) async throws -> Bool { try await service.applyImport(selection) }
    public func marker(for bookKey: BookKey) async throws -> StopMarker? { try await service.marker(for: bookKey) }
    public func save(_ marker: StopMarker) async throws { log(marker.bookKey); try await service.save(marker) }
    public func removeMarker(for bookKey: BookKey) async throws { try await service.removeMarker(for: bookKey) }
    public func metadataOverride(for bookKey: BookKey) async throws -> MetadataOverride? { try await service.metadataOverride(for: bookKey) }
    public func save(_ override: MetadataOverride) async throws { log(override.bookKey); try await service.save(override) }
    public func sessions(for bookKey: BookKey) async throws -> [ReadingSession] { try await service.sessions(for: bookKey) }
    public func append(_ session: ReadingSession) async throws { log(session.bookKey); try await service.append(session) }
    public func collections() async throws -> [BookCollection] { try await service.collections() }
    public func save(_ collections: [BookCollection]) async throws { try await service.save(collections) }
}

/// Stands in when no engine could be created (the device ID couldn't be read).
/// Reads find nothing and saves fail, so nothing pretends to be saved. Its launch pull status,
/// remote file states and retry are Core's defaults: `.notRun`, `.unknown` and no work.
struct UnavailableSyncService: ProgressSyncService {
    struct Unavailable: Error {}

    func register(_ identities: [BookIdentity]) async throws { throw Unavailable() }
    func relinkCandidates(for identity: BookIdentity) async throws -> [RelinkCandidate] { [] }
    func hasSyncedData(for bookKey: BookKey) async throws -> Bool { throw Unavailable() }
    func relink(_ newKey: BookKey, continuing previousKey: BookKey) async throws { throw Unavailable() }
    func progress(for bookKey: BookKey) async throws -> ReadingProgress? { nil }
    func save(_ progress: ReadingProgress) async throws { throw Unavailable() }
    func pullOnLaunch() async throws {}
    func pullOnOpen(for bookKey: BookKey) async throws -> ReadingProgress? { nil }
    func flush() async throws {}
    func library() async throws -> SyncedLibrary? { nil }
    func save(_ library: SyncedLibrary) async throws { throw Unavailable() }
    func settings() async throws -> SyncedReaderSettings? { nil }
    func save(_ settings: SyncedReaderSettings) async throws { throw Unavailable() }
    func applyImport(_ selection: ImportSelection) async throws -> Bool { throw Unavailable() }
    func marker(for bookKey: BookKey) async throws -> StopMarker? { nil }
    func save(_ marker: StopMarker) async throws { throw Unavailable() }
    func removeMarker(for bookKey: BookKey) async throws { throw Unavailable() }
    func metadataOverride(for bookKey: BookKey) async throws -> MetadataOverride? { nil }
    func save(_ override: MetadataOverride) async throws { throw Unavailable() }
    func sessions(for bookKey: BookKey) async throws -> [ReadingSession] { [] }
    func append(_ session: ReadingSession) async throws { throw Unavailable() }
    func collections() async throws -> [BookCollection] { [] }
    func save(_ collections: [BookCollection]) async throws { throw Unavailable() }
}
