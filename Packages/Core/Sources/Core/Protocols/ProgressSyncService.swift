import Foundation

/// Syncs per-book state through the sync folder (`/.liliree/` on the user's storage).
/// Implemented by `SyncEngine`.
///
/// Reads return `nil` when nothing is stored. Saves are last-write-wins per book, by
/// timestamp; implementations may debounce pushes.
public protocol ProgressSyncService: Sendable {
    func progress(for bookKey: BookKey) async throws -> ReadingProgress?
    func save(_ progress: ReadingProgress) async throws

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
