import Foundation

/// Syncs reading state and shared settings through a configurable folder on the user's storage.
/// Implemented by `SyncEngine`.
///
/// Reads return `nil` when nothing is stored. Saves are last-write-wins per book, by
/// timestamp; implementations may debounce pushes.
public protocol ProgressSyncService: Sendable {
    /// Registers identity for sync envelopes; call on library load or when a key is computed.
    /// Idempotent. Identities without a computed key are ignored.
    func register(_ identities: [BookIdentity]) async throws

    /// Keys with synced data matching this identity, excluding its own key. Match by nonempty
    /// Nextcloud file ID, then EPUB identifier, then file name; sort best match first, then
    /// newest progress (missing progress last). Ties may use key order for determinism.
    /// The App relinks automatically only when the top candidate is `.nextcloudFileID` or
    /// `.epubIdentifier`, no other candidate has that same match level, and `newKey` (identity.key)
    /// has no synced data: no local or remote progress, marker, removal, metadata, or sessions
    /// (check `hasSyncedData(for:)`). Otherwise the App asks, showing each candidate's file name
    /// and position: "Continue from 42% (Earlier edition.epub)?" The user can pick one or none.
    func relinkCandidates(for identity: BookIdentity) async throws -> [RelinkCandidate]

    /// True if the key has local or remote progress, a marker or removal, metadata, or sessions.
    /// Identity registration alone does not count as synced data.
    func hasSyncedData(for bookKey: BookKey) async throws -> Bool

    /// Copies previousKey's synced data forward without changing or deleting its files.
    /// New-key progress, markers (including removals), and metadata use last write wins;
    /// equal timestamps keep the new key's value. Sessions include the previous key's history
    /// without duplicates. Returned values belong to newKey. Idempotent, durable across restarts,
    /// and synced to other devices; implementations choose how to persist the relationship.
    func relink(_ newKey: BookKey, continuing previousKey: BookKey) async throws

    /// This device's cached resume position, including an initial restore or an accepted remote position.
    func progress(for bookKey: BookKey) async throws -> ReadingProgress?
    /// Saves locally and queues a push. An accepted remote position can be re-saved here with a fresh timestamp.
    func save(_ progress: ReadingProgress) async throws

    /// Refreshes synced state on launch. Remote progress can seed books without a local resume position.
    func pullOnLaunch() async throws

    /// Runs the launch refresh on demand. Concurrent launch refresh requests share
    /// or serialize their work. Defaults to no work for services without retry support.
    func retryLaunchPull() async throws

    /// Snapshot of the last finished launch refresh, including its server outcome and
    /// local issue paths. Defaults to `.notRun` with no finish date or diagnostics.
    func lastLaunchPull() async -> LaunchPullStatus

    /// Server existence as of the last completed launch pull. `.unknown` means callers
    /// must not treat absence as final. Defaults to `.unknown`.
    func remoteState(ofSharedFile name: SharedSyncFile) async -> RemoteFileState

    /// Refreshes one book before opening it. Prompts when a position from another device is newer and further ahead.
    /// A missing remote device ID counts as another device. An ID equal to the local device ID counts as this device.
    /// A prompt leaves the local position in place until the user accepts. With no local position, restores
    /// the remote position and returns nil.
    ///
    /// A newer position at or behind the local position leaves the local position in place and returns nil.
    /// The next local save wins by timestamp. Declining and closing without saving can show the prompt again
    /// on the next open. Persisting a decline is deferred beyond phase 2.
    func pullOnOpen(for bookKey: BookKey) async throws -> ReadingProgress?

    /// Requests a push of pending changes on pause, background, or close. The service owns debouncing and offline retries.
    func flush() async throws

    func library() async throws -> SyncedLibrary?
    /// Guards against replacing a file with a newer schema, including when flushing queued writes.
    func save(_ library: SyncedLibrary) async throws

    func settings() async throws -> SyncedReaderSettings?
    /// Guards against replacing a file with a newer schema. The app only uses these preferences when typography sync is on.
    func save(_ settings: SyncedReaderSettings) async throws

    /// Atomically checks and updates the local resume position and queues the import for upload.
    /// Returns false for an unapproved overwrite. Throws for an entry that could not be saved.
    func applyImport(_ selection: ImportSelection) async throws -> Bool

    func marker(for bookKey: BookKey) async throws -> StopMarker?
    func save(_ marker: StopMarker) async throws
    func removeMarker(for bookKey: BookKey) async throws

    func metadataOverride(for bookKey: BookKey) async throws -> MetadataOverride?
    func save(_ override: MetadataOverride) async throws

    /// All devices' sessions for a book.
    func sessions(for bookKey: BookKey) async throws -> [ReadingSession]
    /// Appends to this device's session file for the book.
    func append(_ session: ReadingSession) async throws

    func collections() async throws -> [BookCollection]
    func save(_ collections: [BookCollection]) async throws
}

/// A previous book key with matching identity and its latest known reading position.
public struct RelinkCandidate: Hashable, Sendable {
    /// Match strength; larger values are safer matches.
    public enum Match: Int, Comparable, Sendable {
        case fileName = 0, epubIdentifier = 1, nextcloudFileID = 2

        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public var previousKey: BookKey
    /// The previous key's registered file name, for candidate confirmation.
    public var fileName: String
    public var match: Match
    /// The previous key's latest position, for a "Continue from 42%?" prompt.
    public var progress: ReadingProgress?

    public init(previousKey: BookKey, fileName: String, match: Match, progress: ReadingProgress? = nil) {
        self.previousKey = previousKey
        self.fileName = fileName
        self.match = match
        self.progress = progress
    }
}

public extension ProgressSyncService {
    func retryLaunchPull() async throws {}

    func lastLaunchPull() async -> LaunchPullStatus {
        LaunchPullStatus(outcome: .notRun)
    }

    func remoteState(ofSharedFile name: SharedSyncFile) async -> RemoteFileState {
        .unknown
    }
}
