import Core
import Foundation

extension SyncEngine {
    public func register(_ identities: [BookIdentity]) async throws {
        for identity in identities {
            guard let key = identity.key?.rawValue else { continue }
            try validateComponent(key)
            guard shared.identities?[key] != identity else { continue }
            try requireWritableLocalFile("identities/\(key).json")
            try SyncJSON.encode(identity).write(to: localDirectory.appendingPathComponent("identities/\(key).json"), options: .atomic)
            if shared.identities == nil { shared.identities = [:] }
            shared.identities?[key] = identity
        }
    }

    func cachedIdentity(_ key: String) -> BookIdentity? {
        LinkReconciliation.cachedIdentity(key, records: records, shared: shared)
    }

    private func latestProgress(_ key: String) -> ReadingProgress? {
        LinkReconciliation.latestProgress(key, records: records)
    }

    public func relinkCandidates(for identity: BookIdentity) async throws -> [RelinkCandidate] {
        try requireCandidateCache()
        let keys = Set(records.keys).union(shared.markers.keys).union(shared.metadata.keys)
            .union(shared.stats.keys.compactMap { $0.split(separator: "/").first.map(String.init) })
        var result: [RelinkCandidate] = []
        for key in keys.sorted() where key != identity.key?.rawValue {
            let hasData = records[key]?.local != nil || records[key]?.remote != nil
                || shared.markers[key]?.value != nil || shared.metadata[key]?.value != nil || !cachedSessions(key).isEmpty
            guard hasData, let previous = shared.identities?[key] ?? cachedIdentity(key) else { continue }
            let match: RelinkCandidate.Match
            if let id = identity.nextcloudFileID, !id.isEmpty, id == previous.nextcloudFileID { match = .nextcloudFileID }
            else if let id = identity.epubIdentifier, !id.isEmpty, id == previous.epubIdentifier { match = .epubIdentifier }
            else if !identity.fileName.isEmpty, identity.fileName == previous.fileName { match = .fileName }
            else { continue }
            guard try await hasSyncedData(for: BookKey(rawValue: key)) else { continue }
            result.append(.init(previousKey: BookKey(rawValue: key), fileName: previous.fileName, match: match, progress: latestProgress(key)))
        }
        try requireCandidateCache()
        return result.sorted {
            if $0.match != $1.match { return $0.match > $1.match }
            let left = $0.progress?.updatedAt, right = $1.progress?.updatedAt
            if left == nil, right != nil { return false }
            if left != nil, right == nil { return true }
            if let left, let right, left != right { return left > right }
            return $0.previousKey.rawValue < $1.previousKey.rawValue
        }
    }

    private func requireCandidateCache() throws {
        let candidateFolders = ["progress/", "markers/", "metadata/", "stats/", "identities/", "links/"]
        // A failure for an earlier key can hide a stronger match or make a match look unique.
        if let path = localIssues.activePaths.sorted().first(where: { path in
            path == "shared.json" || candidateFolders.contains { path.hasPrefix($0) }
        }) {
            throw SyncEngineError.unreadableLocalFile(path)
        }
    }

    public func hasSyncedData(for bookKey: BookKey) async throws -> Bool {
        let key = bookKey.rawValue
        try validateComponent(key)
        while true {
            let linked = linkedKeys(key)
            if linked.contains(where: { localIssues.uncertain($0) || invalidRemoteLinkKeys.contains($0) }) { return true }
            if records[key]?.local != nil || records[key]?.remote != nil
                || shared.markers[key]?.value != nil || shared.metadata[key]?.value != nil { return true }
            if linked.contains(where: { !cachedSessions($0).isEmpty || statsBooksWithFiles.contains($0) }) { return true }
            // Failed/unattempted state listings remain uncertainty.
            guard knownBookFolders.isSuperset(of: ["progress", "markers", "metadata", "links"]) else { return true }
            guard statsMayExist != false,
                  let unknown = linked.sorted().first(where: { !knownStatsBooks.contains($0) }) else { return false }
            do {
                try validateComponent(unknown)
                let files: [CloudItem]
                do { files = try await storage.listFolder(at: remotePath("stats/\(unknown)")) }
                catch CloudError.notFound { files = [] }
                knownStatsBooks.insert(unknown)
                // Any entry is evidence of data, even if it cannot be decoded by this version.
                if !files.isEmpty { statsBooksWithFiles.insert(unknown) }
            } catch { return true }
            // Recheck current local state and links after suspension, including new saves/links.
        }
    }

    public func relink(_ newKey: BookKey, continuing previousKey: BookKey) async throws {
        try validateComponent(newKey.rawValue)
        try validateComponent(previousKey.rawValue)
        guard newKey != previousKey else { return }
        let new = newKey.rawValue
        try requireWritableLocalFile("links/\(new).json")
        var record = shared.links?[new] ?? .init()
        var previous = record.value?.value.previousKeys ?? []
        if !previous.contains(previousKey) {
            previous.append(previousKey)
            record.value = envelope(BookLinks(previousKeys: previous.sorted { $0.rawValue < $1.rawValue }), key: new)
            record.pending = UUID()
            var next = shared
            if next.links == nil { next.links = [:] }
            next.links?[new] = record
            try persistShared(next, bookFile: "links/" + new)
        }
        if case .afterLink = relinkInterruption { throw RelinkInterruption.afterLink }
        try reconcileLinks()
    }

    func setRelinkInterruption(_ interruption: RelinkInterruption?) { relinkInterruption = interruption }

    func reconcileLinks() throws {
        try LinkReconciliation.reconcile(records: &records, shared: &shared, issues: &localIssues, directory: localDirectory,
                                         device: device, interruptAfterProgress: relinkInterruption == .afterProgress)
    }

    func linkedKeys(_ key: String) -> Set<String> {
        LinkReconciliation.linkedKeys(key, shared: shared)
    }

    func refreshLinks(_ attempt: LaunchPullAttempt) async throws {
        let files: [CloudItem]
        do { files = try await storage.listFolder(at: remotePath("links")) }
        catch CloudError.notFound { knownBookFolders.insert("links"); return }
        for file in files where !file.isFolder && file.name.hasSuffix(".json") {
            let key = String(file.name.dropLast(5))
            do {
                try validateComponent(key)
                guard file.path == remotePath("links/\(key).json"),
                      !localIssues.blocksLink(key) else { continue }
                let fingerprint = FileFingerprint(file)
                if !invalidRemoteLinkKeys.contains(key), fingerprint.isUsable,
                   shared.fingerprints[file.path] == fingerprint { continue }
                guard let bytes = try await readIfPresent(file.path) else { continue }
                let remote = try SyncJSON.decode(SyncEnvelope<BookLinks>.self, from: bytes)
                for previous in remote.value.previousKeys { try validateComponent(previous.rawValue) }
                var next = shared
                if next.links == nil { next.links = [:] }
                var record = next.links?[key] ?? .init()
                let union = Set(record.value?.value.previousKeys ?? []).union(remote.value.previousKeys)
                var merged = remote
                merged.value.previousKeys = union.sorted { $0.rawValue < $1.rawValue }
                record.value = merged
                record.remoteSchemaVersion = remote.schemaVersion
                next.links?[key] = record
                next.fingerprints[file.path] = fingerprint
                let cached = try LaunchPullAttempt.cache("links/\(key).json", on: attempt) {
                    try persistShared(next, bookFile: "links/" + key)
                }
                if cached { invalidRemoteLinkKeys.remove(key) }
            } catch {
                attempt.record(error)
                invalidRemoteLinkKeys.insert(key)
                // Preserve the cached link and bytes; force another read on the next launch.
                shared.fingerprints[file.path] = nil
            }
        }
        knownBookFolders.insert("links")
    }

    func pushLinks(_ key: String) async throws {
        try await retryConflicts {
            guard !self.localIssues.blocksLink(key), !self.invalidRemoteLinkKeys.contains(key),
                  let record = self.shared.links?[key], let value = record.value, let revision = record.pending else { return }
            let path = self.remotePath("links/\(key).json")
            let version = try await self.readVersionIfPresent(path)
            _ = try value.encodedForWrite(replacing: version?.data, using: SyncJSON.encoder())
            let remote = try version.map { try SyncJSON.decode(SyncEnvelope<BookLinks>.self, from: $0.data) }
            for previous in remote?.value.previousKeys ?? [] { try self.validateComponent(previous.rawValue) }
            let keys = Set(value.value.previousKeys).union(remote?.value.previousKeys ?? [])
            let merged = self.envelope(BookLinks(previousKeys: keys.sorted { $0.rawValue < $1.rawValue }), key: key)
            let bytes = try merged.encodedForWrite(replacing: version?.data, using: SyncJSON.encoder())
            let fingerprint = try await self.writeConditionally(bytes, to: path, version: version)
            var next = self.shared
            if next.links?[key]?.pending == revision {
                next.links?[key]?.value = merged; next.links?[key]?.pending = nil
            }
            next.fingerprints[path] = fingerprint
            try self.persistShared(next, bookFile: "links/" + key)
        }
    }
}
