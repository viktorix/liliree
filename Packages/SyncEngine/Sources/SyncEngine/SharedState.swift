import Core
import Foundation

extension SyncEngine {
    public func library() -> SyncedLibrary? { shared.library.value }

    public func save(_ library: SyncedLibrary) throws {
        var next = shared
        // The device list supplied by the caller is never authoritative for other devices.
        var value = library
        value.devices = shared.library.value?.devices ?? []
        upsertDevice(in: &value, at: shared.lastSeen ?? .now)
        next.library.value = value
        next.library.pending = UUID()
        next.libraryFoldersPending = true
        try persistShared(next)
    }

    public func settings() -> SyncedReaderSettings? { shared.settings.value }

    public func save(_ settings: SyncedReaderSettings) throws {
        var next = shared
        next.settings.value = settings
        next.settings.pending = UUID()
        try persistShared(next)
    }

    public func collections() -> [BookCollection] { shared.collections.value?.value.collections ?? [] }

    /// Whole-file last-write-wins by save time. Concurrent offline edits lose one list.
    public func save(_ collections: [BookCollection]) throws {
        let timestamp = max(.now, (shared.collections.value?.value.updatedAt ?? .distantPast).addingTimeInterval(0.001))
        let envelope = SyncEnvelope(value: CollectionList(collections: collections, updatedAt: timestamp))
        var next = shared
        next.collections.value = envelope
        next.collections.pending = UUID()
        try persistShared(next)
    }

    public func marker(for bookKey: BookKey) throws -> StopMarker? {
        try validateComponent(bookKey.rawValue)
        return shared.markers[bookKey.rawValue]?.value?.value.marker
    }

    public func save(_ marker: StopMarker) throws {
        try queueMarker(MarkerState(marker: marker), key: marker.bookKey)
    }

    public func removeMarker(for bookKey: BookKey) throws {
        let previous = shared.markers[bookKey.rawValue]?.value?.value.updatedAt ?? .distantPast
        try queueMarker(MarkerState(removedAt: max(.now, previous.addingTimeInterval(0.001))), key: bookKey)
    }

    private func queueMarker(_ value: MarkerState, key: BookKey) throws {
        try validateComponent(key.rawValue)
        var next = shared
        var record = next.markers[key.rawValue] ?? .init()
        let envelope = SyncEnvelope(value: value)
        record.value = envelope
        record.pending = UUID()
        next.markers[key.rawValue] = record
        try persistShared(next, bookFile: "markers/" + key.rawValue)
    }

    public func metadataOverride(for bookKey: BookKey) throws -> MetadataOverride? {
        try validateComponent(bookKey.rawValue)
        return shared.metadata[bookKey.rawValue]?.value?.value
    }

    public func save(_ override: MetadataOverride) throws {
        let key = override.bookKey.rawValue
        try validateComponent(key)
        var next = shared
        var record = next.metadata[key] ?? .init()
        let envelope = SyncEnvelope(value: override)
        record.value = envelope
        record.pending = UUID()
        next.metadata[key] = record
        try persistShared(next, bookFile: "metadata/" + key)
    }

    /// Appends locally and queues only this device's file. Exact duplicate sessions
    /// are idempotent, including an upload retried after process termination.
    public func append(_ session: ReadingSession) throws {
        guard session.deviceID == device.id else { throw SyncEngineError.foreignDeviceSession }
        try validateComponent(session.bookKey.rawValue)
        try validateComponent(device.id)
        // Session equality must use the same date precision on disk and in memory.
        let session = try SyncJSON.decode(ReadingSession.self, from: SyncJSON.encode(session))
        let key = session.bookKey.rawValue + "/" + device.id
        var next = shared
        var record = next.stats[key] ?? .init()
        var sessions = record.value?.value ?? []
        if !sessions.contains(session) { sessions.append(session) }
        let envelope = SyncEnvelope(value: sessions)
        record.value = envelope
        record.pending = UUID()
        next.stats[key] = record
        try persistShared(next, bookFile: "stats/" + session.bookKey.rawValue)
    }

    /// Lists and reads every device's file fresh. Missing folders mean no remote
    /// sessions. Offline returns the cached sessions plus this device's queued ones.
    public func sessions(for bookKey: BookKey) async throws -> [ReadingSession] {
        let book = bookKey.rawValue
        try validateComponent(book)
        do {
            let files: [CloudItem]
            do { files = try await storage.listFolder(at: remotePath("stats/\(book)")) }
            catch CloudError.notFound {
                try pruneSessions(book, keeping: [])
                return cachedSessions(book)
            }
            try pruneSessions(book, keeping: Set(files.map(\.path)))
            for file in files where !file.isFolder && file.name.hasSuffix(".json") {
                let deviceID = String(file.name.dropLast(5))
                try validateComponent(deviceID)
                guard file.path == remotePath("stats/\(book)/\(deviceID).json") else { continue }
                guard let bytes = try await readIfPresent(file.path) else { continue }
                let envelope = try SyncJSON.decode(SyncEnvelope<[ReadingSession]>.self, from: bytes)
                guard envelope.value.allSatisfy({ $0.bookKey == bookKey && $0.deviceID == deviceID }) else {
                    throw SyncEngineError.foreignDeviceSession
                }
                let key = book + "/" + deviceID
                var next = shared
                var record = next.stats[key] ?? .init()
                record.remoteSchemaVersion = envelope.schemaVersion
                if record.pending == nil { record.value = envelope }
                else {
                    record.value = SyncEnvelope(value: mergedSessions(envelope.value, record.value?.value ?? []))
                }
                next.stats[key] = record
                try persistShared(next, bookFile: "stats/" + book)
            }
        } catch CloudError.offline { return cachedSessions(book) }
        return cachedSessions(book)
    }

    private func cachedSessions(_ book: String) -> [ReadingSession] {
        shared.stats.filter { $0.key.hasPrefix(book + "/") }.values
            .flatMap { $0.value?.value ?? [] }
            .sorted { $0.startedAt < $1.startedAt }
    }

    private func pruneSessions(_ book: String, keeping paths: Set<String>) throws {
        var next = shared
        for (key, record) in next.stats where key.hasPrefix(book + "/")
            && record.pending == nil && !paths.contains(remotePath("stats/\(key).json")) {
            next.stats[key] = nil
        }
        try persistShared(next, bookFile: "stats/" + book)
    }

    func persistShared(_ next: SharedState, bookFile: String? = nil) throws {
        if let bookFile {
            let parts = bookFile.split(separator: "/")
            let kind = String(parts[0]), key = String(parts[1])
            try validateComponent(key)
            let bytes: Data
            switch kind {
            case "markers": bytes = try SyncJSON.encode(next.markers[key])
            case "metadata": bytes = try SyncJSON.encode(next.metadata[key])
            default:
                bytes = try SyncJSON.encode(next.stats.filter { $0.key.hasPrefix(key + "/") })
            }
            try bytes.write(to: localDirectory.appendingPathComponent(bookFile + ".json"), options: .atomic)
        }
        let bytes = try SyncJSON.encode(next)
        if bytes != (try SyncJSON.encode(shared)) {
            try bytes.write(to: localDirectory.appendingPathComponent("shared.json"), options: .atomic)
        }
        shared = next
    }

    private func upsertDevice(in library: inout SyncedLibrary, at date: Date) {
        library.devices.removeAll { $0.id == device.id }
        library.devices.append(SyncedDevice(identity: device, lastSeen: date))
    }

    func pullSharedOnLaunch() async throws {
        var next = shared
        next.lastSeen = .now
        next.library.pending = UUID()
        try persistShared(next)
        var firstError: (any Error)?
        do { try await pushLibrary() } catch { firstError = error }
        do {
            if let bytes = try await readIfPresent(remotePath("settings.json")) {
                let settings = try SyncJSON.decode(SyncedReaderSettings.self, from: bytes)
                var next = shared
                next.settings.remoteSchemaVersion = settings.schemaVersion
                if next.settings.pending == nil { next.settings.value = settings }
                try persistShared(next)
            }
        } catch { if firstError == nil { firstError = error } }
        do { try await refreshCollections() } catch { if firstError == nil { firstError = error } }
        for kind in ["markers", "metadata"] {
            do { try await refreshPerBook(kind) } catch { if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
    }

    private func refreshCollections() async throws {
        guard let bytes = try await readIfPresent(remotePath("collections.json")) else { return }
        let remote = try SyncJSON.decode(SyncEnvelope<CollectionList>.self, from: bytes)
        var next = shared
        next.collections.remoteSchemaVersion = remote.schemaVersion
        if next.collections.value == nil || remote.value.updatedAt >= next.collections.value!.value.updatedAt {
            next.collections.value = remote
            next.collections.pending = nil
        }
        try persistShared(next)
    }

    private func refreshPerBook(_ kind: String) async throws {
        let files: [CloudItem]
        do { files = try await storage.listFolder(at: remotePath(kind)) }
        catch CloudError.notFound { return }
        var firstError: (any Error)?
        for file in files where !file.isFolder && file.name.hasSuffix(".json") {
            do {
                let key = String(file.name.dropLast(5))
                try validateComponent(key)
                guard file.path == remotePath("\(kind)/\(key).json") else { continue }
                let fingerprint = FileFingerprint(file)
                if fingerprint.isUsable, shared.fingerprints[file.path] == fingerprint { continue }
                guard let bytes = try await readIfPresent(file.path) else { continue }
                var next = shared
                if kind == "markers" {
                    let remote = try SyncJSON.decode(SyncEnvelope<MarkerState>.self, from: bytes)
                    try validateMarker(remote.value, key: key)
                    var record = next.markers[key] ?? .init()
                    record.remoteSchemaVersion = remote.schemaVersion
                    if record.value == nil || remote.value.updatedAt >= record.value!.value.updatedAt {
                        record.value = remote
                        record.pending = nil
                    }
                    next.markers[key] = record
                } else {
                    let remote = try SyncJSON.decode(SyncEnvelope<MetadataOverride>.self, from: bytes)
                    guard remote.value.bookKey.rawValue == key else { throw SyncEngineError.mismatchedBookKey }
                    var record = next.metadata[key] ?? .init()
                    record.remoteSchemaVersion = remote.schemaVersion
                    if record.value == nil || remote.value.updatedAt >= record.value!.value.updatedAt {
                        record.value = remote
                        record.pending = nil
                    }
                    next.metadata[key] = record
                }
                next.fingerprints[file.path] = fingerprint
                try persistShared(next, bookFile: kind + "/" + key)
            } catch { if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
    }

    func pushSharedPending() async throws {
        var firstError: (any Error)?
        while true {
            let snapshot = shared
            var operations: [SharedOperation] = []
            if snapshot.library.pending != nil { operations.append(.library) }
            if snapshot.settings.pending != nil { operations.append(.settings) }
            if snapshot.collections.pending != nil { operations.append(.collections) }
            operations += snapshot.markers.filter { $0.value.pending != nil }.keys.sorted().map { .marker($0) }
            operations += snapshot.metadata.filter { $0.value.pending != nil }.keys.sorted().map { .metadata($0) }
            operations += snapshot.stats.filter { $0.value.pending != nil }.keys.sorted().map { .stats($0) }
            guard !operations.isEmpty else { break }
            for operation in operations {
                do {
                    switch operation {
                    case .library: try await pushLibrary()
                    case .settings: try await pushSettings()
                    case .collections: try await pushCollections()
                    case .marker(let key): try await pushMarker(key)
                    case .metadata(let key): try await pushMetadata(key)
                    case .stats(let key): try await pushStats(key)
                    }
                } catch CloudError.offline {
                    if let firstError { throw firstError }
                    return
                } catch { if firstError == nil { firstError = error } }
            }
            if firstError != nil { break }
        }
        if let firstError { throw firstError }
    }

    private func pushLibrary() async throws {
        let snapshot = shared
        guard let revision = snapshot.library.pending else { return }
        let bytes = try await readIfPresent(remotePath("library.json"))
        let candidate = snapshot.library.value ?? SyncedLibrary()
        do {
            _ = try candidate.encodedForWrite(replacing: bytes, using: SyncJSON.encoder())
        } catch let error as SyncSchemaError {
            // A heartbeat must not stop a new device from reading compatible fields
            // in a future library, even though the heartbeat itself cannot be written.
            if let bytes, let remote = try? SyncJSON.decode(SyncedLibrary.self, from: bytes) {
                var next = shared
                next.library.remoteSchemaVersion = remote.schemaVersion
                if !next.libraryFoldersPending { next.library.value = remote }
                try persistShared(next)
            }
            throw error
        }
        let remote = try bytes.map { try SyncJSON.decode(SyncedLibrary.self, from: $0) }
        var value = SyncedLibrary(folders: remote?.folders ?? [], devices: remote?.devices ?? [])
        if snapshot.libraryFoldersPending { value.folders = candidate.folders }
        upsertDevice(in: &value, at: snapshot.lastSeen ?? .now)
        let encoded = try value.encodedForWrite(replacing: bytes, using: SyncJSON.encoder())
        try await storage.writeFile(encoded, to: remotePath("library.json"))
        var next = shared
        next.library.remoteSchemaVersion = value.schemaVersion
        if next.library.pending == revision {
            next.library.value = value
            next.library.pending = nil
            next.libraryFoldersPending = false
        }
        try persistShared(next)
    }

    private func pushSettings() async throws {
        let snapshot = shared.settings
        guard let value = snapshot.value, let revision = snapshot.pending else { return }
        let path = remotePath("settings.json")
        let bytes = try await readIfPresent(path)
        let encoded = try value.encodedForWrite(replacing: bytes, using: SyncJSON.encoder())
        try await storage.writeFile(encoded, to: path)
        var next = shared
        next.settings.remoteSchemaVersion = value.schemaVersion
        if next.settings.pending == revision { next.settings.pending = nil }
        try persistShared(next)
    }

    private func pushCollections() async throws {
        let snapshot = shared.collections
        guard let value = snapshot.value, let revision = snapshot.pending else { return }
        let path = remotePath("collections.json")
        let bytes = try await readIfPresent(path)
        let encoded = try value.encodedForWrite(replacing: bytes, using: SyncJSON.encoder())
        let remote = try bytes.map { try SyncJSON.decode(SyncEnvelope<CollectionList>.self, from: $0) }
        let winner: SyncEnvelope<CollectionList>
        if remote == nil || value.value.updatedAt > remote!.value.updatedAt {
            try await storage.writeFile(encoded, to: path)
            winner = value
        } else { winner = remote! }
        var next = shared
        next.collections.remoteSchemaVersion = winner.schemaVersion
        if next.collections.pending == revision { next.collections.value = winner; next.collections.pending = nil }
        try persistShared(next)
    }

    private func pushMarker(_ key: String) async throws {
        guard let snapshot = shared.markers[key], let value = snapshot.value, let revision = snapshot.pending else { return }
        let path = remotePath("markers/\(key).json")
        let bytes = try await readIfPresent(path)
        let encoded = try value.encodedForWrite(replacing: bytes, using: SyncJSON.encoder())
        let remote = try bytes.map { try SyncJSON.decode(SyncEnvelope<MarkerState>.self, from: $0) }
        if let remote { try validateMarker(remote.value, key: key) }
        let winner: SyncEnvelope<MarkerState>
        if remote == nil || value.value.updatedAt > remote!.value.updatedAt {
            try await storage.writeFile(encoded, to: path)
            winner = value
        } else { winner = remote! }
        var next = shared
        next.markers[key]?.remoteSchemaVersion = winner.schemaVersion
        if next.markers[key]?.pending == revision { next.markers[key]?.value = winner; next.markers[key]?.pending = nil }
        next.fingerprints[path] = nil
        try persistShared(next, bookFile: "markers/" + key)
    }

    private func pushMetadata(_ key: String) async throws {
        guard let snapshot = shared.metadata[key], let value = snapshot.value, let revision = snapshot.pending else { return }
        let path = remotePath("metadata/\(key).json")
        let bytes = try await readIfPresent(path)
        let encoded = try value.encodedForWrite(replacing: bytes, using: SyncJSON.encoder())
        let remote = try bytes.map { try SyncJSON.decode(SyncEnvelope<MetadataOverride>.self, from: $0) }
        if let remote, remote.value.bookKey.rawValue != key { throw SyncEngineError.mismatchedBookKey }
        let winner: SyncEnvelope<MetadataOverride>
        if remote == nil || value.value.updatedAt > remote!.value.updatedAt {
            try await storage.writeFile(encoded, to: path)
            winner = value
        } else { winner = remote! }
        var next = shared
        next.metadata[key]?.remoteSchemaVersion = winner.schemaVersion
        if next.metadata[key]?.pending == revision { next.metadata[key]?.value = winner; next.metadata[key]?.pending = nil }
        next.fingerprints[path] = nil
        try persistShared(next, bookFile: "metadata/" + key)
    }

    private func pushStats(_ key: String) async throws {
        let parts = key.split(separator: "/")
        guard parts.count == 2, parts[1] == device.id else { throw SyncEngineError.foreignDeviceSession }
        guard let snapshot = shared.stats[key], let value = snapshot.value, let revision = snapshot.pending else { return }
        let path = remotePath("stats/\(key).json")
        let bytes = try await readIfPresent(path)
        _ = try value.encodedForWrite(replacing: bytes, using: SyncJSON.encoder())
        let remote = try bytes.map { try SyncJSON.decode(SyncEnvelope<[ReadingSession]>.self, from: $0) }
        if let remote, !remote.value.allSatisfy({ $0.bookKey.rawValue == parts[0] && $0.deviceID == device.id }) {
            throw SyncEngineError.foreignDeviceSession
        }
        let merged = SyncEnvelope(value: mergedSessions(remote?.value ?? [], value.value))
        let encoded = try merged.encodedForWrite(replacing: bytes, using: SyncJSON.encoder())
        try await storage.writeFile(encoded, to: path)
        var next = shared
        next.stats[key]?.remoteSchemaVersion = merged.schemaVersion
        if next.stats[key]?.pending == revision { next.stats[key]?.value = merged; next.stats[key]?.pending = nil }
        try persistShared(next, bookFile: "stats/" + String(parts[0]))
    }

    private func mergedSessions(_ remote: [ReadingSession], _ local: [ReadingSession]) -> [ReadingSession] {
        var seen = Set(remote)
        return remote + local.filter { seen.insert($0).inserted }
    }

    private func validateMarker(_ value: MarkerState, key: String) throws {
        guard (value.marker != nil) != (value.removedAt != nil) else { throw SyncEngineError.mismatchedBookKey }
        if let marker = value.marker, marker.bookKey.rawValue != key { throw SyncEngineError.mismatchedBookKey }
    }
}

private enum SharedOperation {
    case library, settings, collections, marker(String), metadata(String), stats(String)
}
