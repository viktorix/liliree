import Core
import Foundation

/// Storage while signed out: every call is offline. A sync engine over it saves and queues
/// on this device and uploads nothing.
public struct OfflineFileService: CloudFileService {
    public init() {}

    public func listFolder(at path: String) async throws -> [CloudItem] { throw CloudError.offline }
    public func download(_ path: String, to destination: URL, progress: (@Sendable (Double) -> Void)?) async throws { throw CloudError.offline }
    public func readFile(at path: String) async throws -> Data { throw CloudError.offline }
    public func readVersionedFile(at path: String) async throws -> VersionedData { throw CloudError.offline }
    public func writeFile(_ data: Data, to path: String, condition: WriteCondition) async throws -> String? { throw CloudError.offline }
    public func writeFile(_ data: Data, to path: String) async throws { throw CloudError.offline }
    public func deleteItem(at path: String) async throws { throw CloudError.offline }
}

/// Moves reading state between the signed-out store and an account's store.
///
/// - **Signing in** (`copyForward`): positions, markers and metadata saved while signed out
///   go into the account's store with their original timestamps, only if newer than what the
///   account has. Sessions are appended; the engine drops exact duplicates. The signed-out
///   store is left as it is.
/// - **Signing out** (`seed`): books that stay on this device get the account's newer
///   positions, so they reopen where you were, and a page turn while signed out can't later
///   replace a position you reached further on.
///
/// A small record per account remembers the newest timestamps already handled. Without it, a
/// marker you removed on another device would come back at every sign-in, because a removal
/// can't be told apart from "no marker" through `ProgressSyncService`.
public enum LocalStoreTransfer {
    struct Record: Codable, Equatable {
        struct Entry: Codable, Equatable {
            var progress: Date?
            var marker: Date?
            var metadata: Date?
        }

        var books: [String: Entry] = [:]
    }

    /// How many items could not be copied. They're retried at the next sign-in or launch.
    public struct Result: Equatable, Sendable {
        public var copied = 0
        public var failed = 0
    }

    /// Signed out → account. Safe to repeat: only newer values that weren't handled before are copied.
    @discardableResult
    public static func copyForward(
        from local: any ProgressSyncService,
        to account: any ProgressSyncService,
        keys: [BookKey],
        device: DeviceIdentity,
        recordURL: URL
    ) async -> Result {
        var record = load(recordURL)
        var result = Result()
        for key in Set(keys).sorted(by: { $0.rawValue < $1.rawValue }) {
            var entry = record.books[key.rawValue] ?? .init()

            if let progress = try? await local.progress(for: key), progress.updatedAt > (entry.progress ?? .distantPast) {
                do {
                    // A failed read skips the book: an unknown value is never treated as empty.
                    let existing = try await account.progress(for: key)
                    if progress.isNewer(than: existing) {
                        try await account.save(progress)
                        result.copied += 1
                    }
                    entry.progress = progress.updatedAt
                } catch {
                    result.failed += 1
                }
            }

            if let marker = try? await local.marker(for: key), marker.createdAt > (entry.marker ?? .distantPast) {
                do {
                    let existing = try await account.marker(for: key)
                    if marker.createdAt > (existing?.createdAt ?? .distantPast) {
                        try await account.save(marker)
                        result.copied += 1
                    }
                    entry.marker = marker.createdAt
                } catch {
                    result.failed += 1
                }
            }

            if let metadata = try? await local.metadataOverride(for: key), metadata.updatedAt > (entry.metadata ?? .distantPast) {
                do {
                    let existing = try await account.metadataOverride(for: key)
                    if metadata.updatedAt > (existing?.updatedAt ?? .distantPast) {
                        try await account.save(metadata)
                        result.copied += 1
                    }
                    entry.metadata = metadata.updatedAt
                } catch {
                    result.failed += 1
                }
            }

            // Only this device's own sessions: the engine refuses anyone else's.
            let sessions = ((try? await local.sessions(for: key)) ?? []).filter { $0.deviceID == device.id }
            for session in sessions {
                do { try await account.append(session) } catch { result.failed += 1 }
            }

            if entry != .init() { record.books[key.rawValue] = entry }
            // Saved per book, so an interruption doesn't repeat finished books.
            save(record, to: recordURL)
        }
        return result
    }

    /// Account → signed out, for books that stay on this device after signing out.
    @discardableResult
    public static func seed(
        _ local: any ProgressSyncService,
        from account: any ProgressSyncService,
        keys: [BookKey],
        recordURL: URL
    ) async -> Result {
        var record = load(recordURL)
        var result = Result()
        for key in Set(keys).sorted(by: { $0.rawValue < $1.rawValue }) {
            var entry = record.books[key.rawValue] ?? .init()

            if let progress = try? await account.progress(for: key) {
                do {
                    let existing = try await local.progress(for: key)
                    if progress.isNewer(than: existing) {
                        try await local.save(progress)
                        result.copied += 1
                    }
                    // The account already has this; don't copy it back at the next sign-in.
                    entry.progress = max(entry.progress ?? .distantPast, progress.updatedAt)
                } catch {
                    result.failed += 1
                }
            }

            if let marker = try? await account.marker(for: key) {
                do {
                    let existing = try await local.marker(for: key)
                    if marker.createdAt > (existing?.createdAt ?? .distantPast) {
                        try await local.save(marker)
                        result.copied += 1
                    }
                    entry.marker = max(entry.marker ?? .distantPast, marker.createdAt)
                } catch {
                    result.failed += 1
                }
            }

            if let metadata = try? await account.metadataOverride(for: key) {
                do {
                    let existing = try await local.metadataOverride(for: key)
                    if metadata.updatedAt > (existing?.updatedAt ?? .distantPast) {
                        try await local.save(metadata)
                        result.copied += 1
                    }
                    entry.metadata = max(entry.metadata ?? .distantPast, metadata.updatedAt)
                } catch {
                    result.failed += 1
                }
            }

            if entry != .init() { record.books[key.rawValue] = entry }
        }
        save(record, to: recordURL)
        return result
    }

    static func load(_ url: URL) -> Record {
        guard let data = try? Data(contentsOf: url) else { return Record() }
        // An unreadable record only means values are compared again; the newer-than rule still holds.
        return (try? JSONDecoder().decode(Record.self, from: data)) ?? Record()
    }

    private static func save(_ record: Record, to url: URL) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(record).write(to: url, options: .atomic)
        } catch {
            // Not saved: the next run compares values again and copies only newer ones.
        }
    }
}
