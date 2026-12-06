import Core
import Foundation

extension SyncEngine {
    /// Three conditional attempts, each based on a fresh read and decision.
    func retryConflicts(_ operation: () async throws -> Void) async throws {
        for attempt in 0..<3 {
            do { try await operation(); return }
            catch CloudError.preconditionFailed where attempt < 2 { continue }
        }
    }

    func readVersionIfPresent(_ path: String) async throws -> VersionedData? {
        do { return try await storage.readVersionedFile(at: path) }
        catch CloudError.notFound { return nil }
    }

    func writeConditionally(_ bytes: Data, to path: String, version: VersionedData?) async throws -> FileFingerprint? {
        let condition: WriteCondition
        if let version {
            if let etag = version.etag, !etag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                condition = .ifMatch(etag)
            } else {
                // Persist evidence that this provider cannot protect existing files.
                var next = shared
                var paths = next.unprotectedWrites ?? []
                if !paths.contains(path) { paths.append(path); paths.sort() }
                next.unprotectedWrites = paths
                try persistShared(next)
                condition = .always
            }
        } else { condition = .ifAbsent }
        let file = sharedFile(at: path)
        if let file {
            setRemoteState(.unknown, for: file)
            activeRootWrites[file, default: 0] += 1
        }
        defer {
            if let file {
                activeRootWrites[file, default: 0] -= 1
                remoteStateRevisions[file] = UUID()
            }
        }
        let etag = try await storage.writeFile(bytes, to: path, condition: condition)
        if let file { setRemoteState(.present, for: file) }
        return FileFingerprint(etag: etag)
    }

    func envelope<T>(_ value: T, key: String) -> SyncEnvelope<T> {
        var result = SyncEnvelope(value: value)
        result.identity = shared.identities?[key] ?? cachedIdentity(key)
        return result
    }
}
