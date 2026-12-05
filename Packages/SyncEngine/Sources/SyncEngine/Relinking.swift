import Core
import Foundation

extension SyncEngine {
    public func register(_ identities: [BookIdentity]) async throws {
        for identity in identities {
            guard let key = identity.key?.rawValue else { continue }
            try validateComponent(key)
            guard shared.identities?[key] != identity else { continue }
            try SyncJSON.encode(identity).write(to: localDirectory.appendingPathComponent("identities/\(key).json"), options: .atomic)
            if shared.identities == nil { shared.identities = [:] }
            shared.identities?[key] = identity
        }
    }

    func cachedIdentity(_ key: String) -> BookIdentity? {
        if let identity = shared.markers[key]?.value?.identity { return identity }
        if let identity = shared.metadata[key]?.value?.identity { return identity }
        let stats = shared.stats.sorted(by: { $0.key < $1.key }).filter { $0.key.hasPrefix(key + "/") }
        for entry in stats {
            if let identity = entry.value.value?.identity { return identity }
        }
        if let identity = shared.links?[key]?.value?.identity { return identity }
        if let identity = records[key]?.remote?.identity { return identity }
        if let identity = shared.markers[key]?.remoteIdentity { return identity }
        if let identity = shared.metadata[key]?.remoteIdentity { return identity }
        return stats.compactMap { $0.value.remoteIdentity }.first
    }

    private func latestProgress(_ key: String) -> ReadingProgress? {
        let record = records[key]
        guard let remote = record?.remote?.value else { return record?.local }
        return remote.isNewer(than: record?.local) ? remote : record?.local
    }

    public func relinkCandidates(for identity: BookIdentity) async throws -> [RelinkCandidate] {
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
        return result.sorted {
            if $0.match != $1.match { return $0.match > $1.match }
            let left = $0.progress?.updatedAt, right = $1.progress?.updatedAt
            if left == nil, right != nil { return false }
            if left != nil, right == nil { return true }
            if let left, let right, left != right { return left > right }
            return $0.previousKey.rawValue < $1.previousKey.rawValue
        }
    }

    public func hasSyncedData(for bookKey: BookKey) async throws -> Bool {
        let key = bookKey.rawValue
        try validateComponent(key)
        if records[key]?.local != nil || records[key]?.remote != nil
            || shared.markers[key]?.value != nil || shared.metadata[key]?.value != nil { return true }
        if !linkedKeys(key).allSatisfy({ cachedSessions($0).isEmpty }) { return true }
        // A failed/unattempted listing is uncertainty, never permission to overwrite.
        guard knownBookFolders.isSuperset(of: ["progress", "markers", "metadata", "links"]) else { return true }
        for linked in linkedKeys(key) where !knownStatsBooks.contains(linked) {
            if statsMayExist != false { return true }
        }
        return false
    }

    public func relink(_ newKey: BookKey, continuing previousKey: BookKey) async throws {
        try validateComponent(newKey.rawValue)
        try validateComponent(previousKey.rawValue)
        guard newKey != previousKey else { return }
        let new = newKey.rawValue, old = previousKey.rawValue
        if var progress = latestProgress(old), progress.isNewer(than: latestProgress(new)) {
            progress.bookKey = newKey
            try save(progress)
        }
        if var marker = shared.markers[old]?.value?.value,
           shared.markers[new]?.value == nil || marker.updatedAt > shared.markers[new]!.value!.value.updatedAt {
            marker.marker?.bookKey = newKey
            try queueMarker(marker, key: newKey)
        }
        if var metadata = shared.metadata[old]?.value?.value,
           shared.metadata[new]?.value == nil || metadata.updatedAt > shared.metadata[new]!.value!.value.updatedAt {
            metadata.bookKey = newKey
            try save(metadata)
        }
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
    }

    func linkedKeys(_ key: String) -> Set<String> {
        var visited = Set<String>(), remaining = [key]
        while let next = remaining.popLast() {
            guard visited.insert(next).inserted else { continue }
            remaining += shared.links?[next]?.value?.value.previousKeys.map(\.rawValue) ?? []
        }
        return visited
    }

    func refreshLinks() async throws {
        let files: [CloudItem]
        do { files = try await storage.listFolder(at: remotePath("links")) }
        catch CloudError.notFound { knownBookFolders.insert("links"); return }
        // Only mark complete after all decodes succeed.
        for file in files where !file.isFolder && file.name.hasSuffix(".json") {
            let key = String(file.name.dropLast(5))
            try validateComponent(key)
            guard file.path == remotePath("links/\(key).json") else { continue }
            let fingerprint = FileFingerprint(file)
            if fingerprint.isUsable, shared.fingerprints[file.path] == fingerprint { continue }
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
            try persistShared(next, bookFile: "links/" + key)
        }
        knownBookFolders.insert("links")
    }

    func pushLinks(_ key: String) async throws {
        try await retryConflicts {
            guard let record = self.shared.links?[key], let value = record.value, let revision = record.pending else { return }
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
