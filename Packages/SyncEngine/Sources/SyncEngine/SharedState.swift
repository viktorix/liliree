import Core
import Foundation

extension SyncEngine {
    public func library() -> SyncedLibrary? {
        guard var value = shared.library.value else {
            guard !(shared.deviceFiles ?? [:]).isEmpty else { return nil }
            return SyncedLibrary(devices: assembledDevices())
        }
        value.devices = assembledDevices()
        return value
    }

    private func assembledDevices() -> [SyncedDevice] {
        var devices = shared.legacyDevices ?? [:]
        for entry in shared.library.value?.devices ?? [] {
            if devices[entry.id] == nil || entry.lastSeen > devices[entry.id]!.lastSeen {
                devices[entry.id] = entry
            }
        }
        for entry in (shared.deviceFiles ?? [:]).values {
            if devices[entry.id] == nil || entry.lastSeen >= devices[entry.id]!.lastSeen {
                devices[entry.id] = entry
            }
        }
        return devices.values.sorted { $0.id < $1.id }
    }

    public func save(_ library: SyncedLibrary) throws {
        var next = shared
        // The device list supplied by the caller is never authoritative for other devices.
        var value = library
        value.devices = shared.library.value?.devices ?? []
        value.updatedAt = max(.now, (shared.library.value?.updatedAt ?? .distantPast).addingTimeInterval(0.001))
        next.library.value = try SyncJSON.decode(SyncedLibrary.self, from: SyncJSON.encode(value))
        next.library.pending = UUID()
        next.libraryRestoreOnly = false
        next.libraryFoldersPending = true
        try persistShared(next)
        rootGenerations["library.json"] = UUID()
    }

    public func settings() -> SyncedReaderSettings? { shared.settings.value }

    public func save(_ settings: SyncedReaderSettings) throws {
        var next = shared
        var value = settings
        value.updatedAt = max(.now, (shared.settings.value?.updatedAt ?? .distantPast).addingTimeInterval(0.001))
        next.settings.value = try SyncJSON.decode(SyncedReaderSettings.self, from: SyncJSON.encode(value))
        next.settings.pending = UUID()
        try persistShared(next)
        rootGenerations["settings.json"] = UUID()
    }

    public func collections() -> [BookCollection] { shared.collections.value?.value.collections ?? [] }

    /// Whole-file last-write-wins by save time. Concurrent offline edits lose one list.
    public func save(_ collections: [BookCollection]) throws {
        let timestamp = max(.now, (shared.collections.value?.value.updatedAt ?? .distantPast).addingTimeInterval(0.001))
        let persistedTimestamp = try SyncJSON.decode(Date.self, from: SyncJSON.encode(timestamp))
        let envelope = SyncEnvelope(value: CollectionList(collections: collections, updatedAt: persistedTimestamp))
        var next = shared
        next.collections.value = envelope
        next.collections.pending = UUID()
        try persistShared(next)
        rootGenerations["collections.json"] = UUID()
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

    func queueMarker(_ value: MarkerState, key: BookKey) throws {
        try validateComponent(key.rawValue)
        var next = shared
        var record = next.markers[key.rawValue] ?? .init()
        let envelope = envelope(value, key: key.rawValue)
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
        let envelope = envelope(override, key: key)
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
        let envelope = envelope(sessions, key: session.bookKey.rawValue)
        record.value = envelope
        record.pending = UUID()
        next.stats[key] = record
        try persistShared(next, bookFile: "stats/" + session.bookKey.rawValue)
    }

    /// Lists and reads every device's file fresh. Missing folders mean no remote
    /// sessions. Offline returns the cached sessions plus this device's queued ones.
    public func sessions(for bookKey: BookKey) async throws -> [ReadingSession] {
        var result = Set<ReadingSession>()
        for key in linkedKeys(bookKey.rawValue).sorted() {
            for var session in try await sessionsForSingleKey(BookKey(rawValue: key)) {
                session.bookKey = bookKey
                result.insert(session)
            }
        }
        return result.sorted { $0.startedAt < $1.startedAt }
    }

    func sessionsForSingleKey(_ bookKey: BookKey, launchAttempt: LaunchPullAttempt? = nil) async throws -> [ReadingSession] {
        let book = bookKey.rawValue
        try validateComponent(book)
        if localIssues.blocks("stats/\(book).json") { return cachedSessions(book) }
        do {
            let files: [CloudItem]
            do { files = try await storage.listFolder(at: remotePath("stats/\(book)")) }
            catch CloudError.notFound {
                knownStatsBooks.insert(book)
                return cachedSessions(book)
            }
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
                record.remoteIdentity = envelope.identity
                if record.pending == nil { record.value = envelope }
                else {
                    record.value = SyncEnvelope(value: mergedSessions(envelope.value, record.value?.value ?? []))
                }
                next.stats[key] = record
                try LaunchPullAttempt.cache("stats/\(book).json", on: launchAttempt) {
                    try persistShared(next, bookFile: "stats/" + book)
                }
            }
            knownStatsBooks.insert(book)
        } catch CloudError.offline {
            launchAttempt?.record(CloudError.offline)
            return cachedSessions(book)
        }
        return cachedSessions(book)
    }

    func cachedSessions(_ book: String) -> [ReadingSession] {
        shared.stats.filter { $0.key.hasPrefix(book + "/") }.values
            .flatMap { $0.value?.value ?? [] }
            .sorted { $0.startedAt < $1.startedAt }
    }

    func persistShared(_ next: SharedState, bookFile: String? = nil) throws {
        if let bookFile {
            try requireWritableLocalFile(bookFile + ".json")
            let parts = bookFile.split(separator: "/")
            let kind = String(parts[0]), key = String(parts[1])
            try validateComponent(key)
            let bytes: Data
            switch kind {
            case "markers": bytes = try SyncJSON.encode(next.markers[key])
            case "metadata": bytes = try SyncJSON.encode(next.metadata[key])
            case "links": bytes = try SyncJSON.encode(next.links?[key])
            default:
                bytes = try SyncJSON.encode(next.stats.filter { $0.key.hasPrefix(key + "/") })
            }
            try bytes.write(to: localDirectory.appendingPathComponent(bookFile + ".json"), options: .atomic)
        }
        let bytes = try SyncJSON.encode(next)
        if bytes != (try SyncJSON.encode(shared)) {
            try requireWritableLocalFile("shared.json")
            try bytes.write(to: localDirectory.appendingPathComponent("shared.json"), options: .atomic)
        }
        shared = next
    }

    // Time is injectable internally for deterministic throttle tests.
    func heartbeat(at now: Date = .now, launchAttempt: LaunchPullAttempt? = nil) async throws {
        try await retryConflicts { try await self.heartbeatAttempt(at: now, launchAttempt: launchAttempt) }
    }

    private func heartbeatAttempt(at now: Date, launchAttempt: LaunchPullAttempt?) async throws {
        try validateComponent(device.id)
        let previous = shared.deviceFiles?[device.id]
        guard shared.pendingHeartbeat != nil || previous == nil || previous!.name != device.name
                || now.timeIntervalSince(previous!.lastSeen) > 24 * 60 * 60 else { return }
        let value = shared.pendingHeartbeat ?? SyncedDevice(identity: device, lastSeen: now)
        let staged = try LaunchPullAttempt.cache("shared.json", on: launchAttempt) {
            if shared.pendingHeartbeat == nil {
                var next = shared
                next.pendingHeartbeat = value
                try persistShared(next)
            }
        }
        let path = remotePath("devices/\(device.id).json")
        let version = try await readVersionIfPresent(path)
        let remote = try version.map { try SyncJSON.decode(SyncedDevice.self, from: $0.data) }
        if let remote, remote.id != device.id { throw SyncEngineError.mismatchedDeviceID }
        guard staged else { return }
        let winner = remote.map { $0.lastSeen > value.lastSeen ? $0 : value } ?? value
        let fingerprint: FileFingerprint?
        do {
            fingerprint = try await writeConditionally(SyncJSON.encode(winner), to: path, version: version,
                                                       launchAttempt: launchAttempt)
        } catch SyncEngineError.unreadableLocalFile where launchAttempt != nil {
            return
        }
        var next = shared
        if next.deviceFiles == nil { next.deviceFiles = [:] }
        next.deviceFiles?[device.id] = winner
        next.lastSeen = winner.lastSeen
        if next.pendingHeartbeat == value { next.pendingHeartbeat = nil }
        next.fingerprints[path] = fingerprint
        try LaunchPullAttempt.cache("shared.json", on: launchAttempt) { try persistShared(next) }
    }

    func pullSharedOnLaunch(_ attempt: LaunchPullAttempt) async throws {
        attempt.rootRevisions = remoteStateRevisions
        let root: [CloudItem]
        do { root = try await storage.listFolder(at: configuration.folderPath) }
        catch CloudError.notFound { root = [] }
        for (file, name) in Self.sharedFileNames {
            attempt.rootStates[file] = root.contains { !$0.isFolder && $0.path == remotePath(name) } ? .present : .absent
        }
        statsMayExist = root.contains { $0.isFolder && $0.path == remotePath("stats") }
        var firstError: (any Error)?
        for name in ["library.json", "settings.json", "collections.json"] {
            do { try await refreshRootFile(name, listing: root, attempt: attempt) }
            catch { attempt.record(error); if firstError == nil { firstError = error } }
        }
        // Write before listing devices so this launch can cache the new fingerprint.
        do { try await heartbeat(launchAttempt: attempt) } catch { attempt.record(error); if firstError == nil { firstError = error } }
        do { try await refreshDevices(attempt) } catch { attempt.record(error); if firstError == nil { firstError = error } }
        for kind in ["markers", "metadata"] {
            do { try await refreshPerBook(kind, attempt: attempt) } catch { attempt.record(error); if firstError == nil { firstError = error } }
        }
        do { try await refreshLinks(attempt) } catch { attempt.record(error); if firstError == nil { firstError = error } }
        if let firstError { throw firstError }
    }

    private func refreshRootFile(_ name: String, listing: [CloudItem], attempt: LaunchPullAttempt) async throws {
        let path = remotePath(name)
        let matches = listing.filter { !$0.isFolder && $0.path == path }
        let fingerprint = matches.count == 1 ? matches.first.map(FileFingerprint.init) : nil
        if let fingerprint, fingerprint.isUsable, shared.fingerprints[path] == fingerprint { return }
        // Missing remote files are not deletion requests. Keep local data and
        // restore library/collections on flush without changing their timestamps.
        let generation = rootGenerations[name]
        let bytes = matches.isEmpty ? nil : try await readIfPresent(path)
        // A local save/upload during the read invalidates this result, including
        // a save that has already flushed by the time the read resumes.
        guard generation == rootGenerations[name],
              let file = sharedFile(at: path), activeRootWrites[file, default: 0] == 0 else { return }
        var next = shared
        guard let bytes else {
            if name == "library.json", next.library.value != nil {
                if next.library.pending == nil {
                    next.library.pending = UUID()
                    next.libraryRestoreOnly = true
                    next.libraryFoldersPending = true
                }
            } else if name == "collections.json", next.collections.value != nil {
                next.collections.pending = next.collections.pending ?? UUID()
            }
            // Settings stay local, with no new pending upload: only an App save
            // may opt them in. Preserve any upload already explicitly queued.
            next.fingerprints[path] = nil
            try cacheRootFile(next, at: path, attempt: attempt)
            return
        }
        switch name {
        case "library.json":
            let value = try SyncJSON.decode(SyncedLibrary.self, from: bytes)
            for entry in value.devices {
                if next.legacyDevices == nil { next.legacyDevices = [:] }
                if next.legacyDevices?[entry.id] == nil || entry.lastSeen > next.legacyDevices![entry.id]!.lastSeen {
                    next.legacyDevices?[entry.id] = entry
                }
            }
            next.library.remoteSchemaVersion = value.schemaVersion
            if next.library.pending == nil || next.libraryRestoreOnly == true || !next.library.value!.isNewer(than: value) {
                next.library.value = value; next.library.pending = nil
                next.libraryRestoreOnly = false; next.libraryFoldersPending = false
            }
        case "settings.json":
            let value = try SyncJSON.decode(SyncedReaderSettings.self, from: bytes)
            next.settings.remoteSchemaVersion = value.schemaVersion
            if next.settings.pending == nil || !next.settings.value!.isNewer(than: value) {
                next.settings.value = value; next.settings.pending = nil
            }
        default:
            let value = try SyncJSON.decode(SyncEnvelope<CollectionList>.self, from: bytes)
            next.collections.remoteSchemaVersion = value.schemaVersion
            if next.collections.pending == nil { next.collections.value = value }
        }
        next.fingerprints[path] = fingerprint
        try cacheRootFile(next, at: path, attempt: attempt)
    }

    private func cacheRootFile(_ next: SharedState, at path: String, attempt: LaunchPullAttempt) throws {
        let cached = try LaunchPullAttempt.cache("shared.json", on: attempt) { try persistShared(next) }
        if !cached, let file = sharedFile(at: path) { attempt.rootStates[file] = .unknown }
    }

    private func refreshDevices(_ attempt: LaunchPullAttempt) async throws {
        let files: [CloudItem]
        do { files = try await storage.listFolder(at: remotePath("devices")) }
        catch CloudError.notFound { files = [] }
        let paths = Set(files.filter { !$0.isFolder }.map(\.path))
        var next = shared
        for id in (next.deviceFiles ?? [:]).keys where !paths.contains(remotePath("devices/\(id).json")) {
            next.deviceFiles?[id] = nil
            next.fingerprints[remotePath("devices/\(id).json")] = nil
        }
        try LaunchPullAttempt.cache("shared.json", on: attempt) { try persistShared(next) }
        var firstError: (any Error)?
        for file in files where !file.isFolder && file.name.hasSuffix(".json") {
            do {
                let id = String(file.name.dropLast(5))
                try validateComponent(id)
                guard file.path == remotePath("devices/\(id).json") else { continue }
                let fingerprint = FileFingerprint(file)
                if fingerprint.isUsable, shared.fingerprints[file.path] == fingerprint,
                   shared.deviceFiles?[id] != nil { continue }
                guard let bytes = try await readIfPresent(file.path) else { continue }
                let value = try SyncJSON.decode(SyncedDevice.self, from: bytes)
                guard value.id == id else { throw SyncEngineError.mismatchedDeviceID }
                var next = shared
                if next.deviceFiles == nil { next.deviceFiles = [:] }
                next.deviceFiles?[id] = value
                next.fingerprints[file.path] = fingerprint
                try LaunchPullAttempt.cache("shared.json", on: attempt) { try persistShared(next) }
            } catch { attempt.record(error); if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
    }

    private func refreshPerBook(_ kind: String, attempt: LaunchPullAttempt) async throws {
        let files: [CloudItem]
        do { files = try await storage.listFolder(at: remotePath(kind)) }
        catch CloudError.notFound { knownBookFolders.insert(kind); return }
        var firstError: (any Error)?
        for file in files where !file.isFolder && file.name.hasSuffix(".json") {
            do {
                let key = String(file.name.dropLast(5))
                try validateComponent(key)
                guard file.path == remotePath("\(kind)/\(key).json"),
                      !localIssues.blocks("\(kind)/\(key).json") else { continue }
                let fingerprint = FileFingerprint(file)
                if fingerprint.isUsable, shared.fingerprints[file.path] == fingerprint { continue }
                guard let bytes = try await readIfPresent(file.path) else { continue }
                var next = shared
                if kind == "markers" {
                    let remote = try SyncJSON.decode(SyncEnvelope<MarkerState>.self, from: bytes)
                    try validateMarker(remote.value, key: key)
                    var record = next.markers[key] ?? .init()
                    record.remoteSchemaVersion = remote.schemaVersion
                    record.remoteIdentity = remote.identity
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
                    record.remoteIdentity = remote.identity
                    if record.value == nil || remote.value.updatedAt >= record.value!.value.updatedAt {
                        record.value = remote
                        record.pending = nil
                    }
                    next.metadata[key] = record
                }
                next.fingerprints[file.path] = fingerprint
                try LaunchPullAttempt.cache("\(kind)/\(key).json", on: attempt) {
                    try persistShared(next, bookFile: kind + "/" + key)
                }
            } catch { attempt.record(error); if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
        knownBookFolders.insert(kind)
    }

    func pushSharedPending() async throws {
        var firstError: (any Error)?
        while true {
            let snapshot = shared
            var operations: [SharedOperation] = []
            if snapshot.pendingHeartbeat != nil { operations.append(.heartbeat) }
            if snapshot.library.pending != nil { operations.append(.library) }
            if snapshot.settings.pending != nil { operations.append(.settings) }
            if snapshot.collections.pending != nil { operations.append(.collections) }
            operations += snapshot.markers.filter { $0.value.pending != nil && !localIssues.blocks("markers/\($0.key).json") }.keys.sorted().map { .marker($0) }
            operations += snapshot.metadata.filter { $0.value.pending != nil && !localIssues.blocks("metadata/\($0.key).json") }.keys.sorted().map { .metadata($0) }
            operations += snapshot.stats.filter { $0.value.pending != nil && !localIssues.blocks("stats/\($0.key.split(separator: "/")[0]).json") }.keys.sorted().map { .stats($0) }
            operations += (snapshot.links ?? [:]).filter { $0.value.pending != nil && !localIssues.blocksLink($0.key) && !invalidRemoteLinkKeys.contains($0.key) }.keys.sorted().map { .links($0) }
            guard !operations.isEmpty else { break }
            for operation in operations {
                do {
                    switch operation {
                    case .heartbeat: try await heartbeat()
                    case .library: try await pushLibrary()
                    case .settings: try await pushSettings()
                    case .collections: try await pushCollections()
                    case .marker(let key): try await pushMarker(key)
                    case .metadata(let key): try await pushMetadata(key)
                    case .stats(let key): try await pushStats(key)
                    case .links(let key): try await pushLinks(key)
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

    private func pushRoot(_ file: SharedSyncFile, _ operation: () async throws -> Void) async throws {
        setRemoteState(.unknown, for: file)
        rootGenerations[Self.sharedFileNames[file]!] = UUID()
        activeRootWrites[file, default: 0] += 1
        defer {
            activeRootWrites[file, default: 0] -= 1
            remoteStateRevisions[file] = UUID()
        }
        do { try await retryConflicts(operation) }
        catch { setRemoteState(.unknown, for: file); throw error }
    }

    private func pushLibrary() async throws {
        try await pushRoot(.library) { try await self.pushLibraryAttempt() }
    }

    private func pushLibraryAttempt() async throws {
        let snapshot = shared
        guard let revision = snapshot.library.pending else { return }
        let path = remotePath("library.json")
        let version = try await readVersionIfPresent(path)
        let bytes = version?.data
        var fingerprint = version.flatMap { FileFingerprint(etag: $0.etag) }
        if snapshot.libraryRestoreOnly != true, let candidate = snapshot.library.value {
            _ = try candidate.encodedForWrite(replacing: bytes, using: SyncJSON.encoder())
        }
        let remote = try bytes.map { try SyncJSON.decode(SyncedLibrary.self, from: $0) }
        // A real save made during the read must be handled with a fresh snapshot.
        guard shared.library.pending == revision else { return }
        let value: SyncedLibrary
        let legacy: [SyncedDevice]
        if let bytes, snapshot.libraryRestoreOnly == true || !snapshot.library.value!.isNewer(than: remote) {
            // Another device restored/edited it first. Read compatible future
            // schemas too: adopting a server value never replaces its file.
            value = try SyncJSON.decode(SyncedLibrary.self, from: bytes)
            legacy = value.devices
        } else {
            var candidate = snapshot.library.value ?? SyncedLibrary()
            candidate.devices = []
            let encoded = try candidate.encodedForWrite(replacing: bytes, using: SyncJSON.encoder())
            legacy = try bytes.map { try SyncJSON.decode(SyncedLibrary.self, from: $0).devices } ?? []
            fingerprint = try await writeConditionally(encoded, to: path, version: version)
            value = candidate
        }
        var next = shared
        for entry in legacy {
            if next.legacyDevices == nil { next.legacyDevices = [:] }
            if next.legacyDevices?[entry.id] == nil || entry.lastSeen > next.legacyDevices![entry.id]!.lastSeen {
                next.legacyDevices?[entry.id] = entry
            }
        }
        rootGenerations["library.json"] = UUID()
        next.fingerprints[path] = fingerprint
        next.library.remoteSchemaVersion = value.schemaVersion
        if next.library.pending == revision {
            var cached = value
            cached.devices = shared.library.value?.devices ?? []
            next.library.value = cached
            next.library.pending = nil
            next.libraryRestoreOnly = false
            next.libraryFoldersPending = false
        }
        try persistShared(next)
    }

    private func pushSettings() async throws {
        try await pushRoot(.settings) { try await self.pushSettingsAttempt() }
    }

    private func pushSettingsAttempt() async throws {
        let snapshot = shared.settings
        guard let value = snapshot.value, let revision = snapshot.pending else { return }
        let path = remotePath("settings.json")
        let version = try await readVersionIfPresent(path)
        let bytes = version?.data
        var fingerprint = version.flatMap { FileFingerprint(etag: $0.etag) }
        let encoded = try value.encodedForWrite(replacing: bytes, using: SyncJSON.encoder())
        let remote = try bytes.map { try SyncJSON.decode(SyncedReaderSettings.self, from: $0) }
        let winner: SyncedReaderSettings
        if value.isNewer(than: remote) {
            fingerprint = try await writeConditionally(encoded, to: path, version: version)
            winner = value
        } else { winner = remote! }
        var next = shared
        rootGenerations["settings.json"] = UUID()
        next.fingerprints[path] = fingerprint
        next.settings.remoteSchemaVersion = winner.schemaVersion
        if next.settings.pending == revision { next.settings.value = winner; next.settings.pending = nil }
        try persistShared(next)
    }

    private func pushCollections() async throws {
        try await pushRoot(.collections) { try await self.pushCollectionsAttempt() }
    }

    private func pushCollectionsAttempt() async throws {
        let snapshot = shared.collections
        guard let value = snapshot.value, let revision = snapshot.pending else { return }
        let path = remotePath("collections.json")
        let version = try await readVersionIfPresent(path)
        let bytes = version?.data
        var fingerprint = version.flatMap { FileFingerprint(etag: $0.etag) }
        let encoded = try value.encodedForWrite(replacing: bytes, using: SyncJSON.encoder())
        let remote = try bytes.map { try SyncJSON.decode(SyncEnvelope<CollectionList>.self, from: $0) }
        let winner: SyncEnvelope<CollectionList>
        if remote == nil || value.value.updatedAt > remote!.value.updatedAt {
            fingerprint = try await writeConditionally(encoded, to: path, version: version)
            winner = value
        } else { winner = remote! }
        var next = shared
        rootGenerations["collections.json"] = UUID()
        next.fingerprints[path] = fingerprint
        next.collections.remoteSchemaVersion = winner.schemaVersion
        if next.collections.pending == revision { next.collections.value = winner; next.collections.pending = nil }
        try persistShared(next)
    }

    private func pushMarker(_ key: String) async throws {
        try await retryConflicts { try await self.pushMarkerAttempt(key) }
    }

    private func pushMarkerAttempt(_ key: String) async throws {
        guard let snapshot = shared.markers[key], let cached = snapshot.value, let revision = snapshot.pending else { return }
        let value = envelope(cached.value, key: key)
        let path = remotePath("markers/\(key).json")
        let version = try await readVersionIfPresent(path)
        let bytes = version?.data
        var fingerprint = version.flatMap { FileFingerprint(etag: $0.etag) }
        let encoded = try value.encodedForWrite(replacing: bytes, using: SyncJSON.encoder())
        let remote = try bytes.map { try SyncJSON.decode(SyncEnvelope<MarkerState>.self, from: $0) }
        if let remote { try validateMarker(remote.value, key: key) }
        let winner: SyncEnvelope<MarkerState>
        if remote == nil || value.value.updatedAt > remote!.value.updatedAt {
            fingerprint = try await writeConditionally(encoded, to: path, version: version)
            winner = value
        } else { winner = remote! }
        var next = shared
        next.markers[key]?.remoteSchemaVersion = winner.schemaVersion
        if next.markers[key]?.pending == revision { next.markers[key]?.value = winner; next.markers[key]?.pending = nil }
        next.fingerprints[path] = fingerprint
        try persistShared(next, bookFile: "markers/" + key)
    }

    private func pushMetadata(_ key: String) async throws {
        try await retryConflicts { try await self.pushMetadataAttempt(key) }
    }

    private func pushMetadataAttempt(_ key: String) async throws {
        guard let snapshot = shared.metadata[key], let cached = snapshot.value, let revision = snapshot.pending else { return }
        let value = envelope(cached.value, key: key)
        let path = remotePath("metadata/\(key).json")
        let version = try await readVersionIfPresent(path)
        let bytes = version?.data
        var fingerprint = version.flatMap { FileFingerprint(etag: $0.etag) }
        let encoded = try value.encodedForWrite(replacing: bytes, using: SyncJSON.encoder())
        let remote = try bytes.map { try SyncJSON.decode(SyncEnvelope<MetadataOverride>.self, from: $0) }
        if let remote, remote.value.bookKey.rawValue != key { throw SyncEngineError.mismatchedBookKey }
        let winner: SyncEnvelope<MetadataOverride>
        if remote == nil || value.value.updatedAt > remote!.value.updatedAt {
            fingerprint = try await writeConditionally(encoded, to: path, version: version)
            winner = value
        } else { winner = remote! }
        var next = shared
        next.metadata[key]?.remoteSchemaVersion = winner.schemaVersion
        if next.metadata[key]?.pending == revision { next.metadata[key]?.value = winner; next.metadata[key]?.pending = nil }
        next.fingerprints[path] = fingerprint
        try persistShared(next, bookFile: "metadata/" + key)
    }

    private func pushStats(_ key: String) async throws {
        try await retryConflicts { try await self.pushStatsAttempt(key) }
    }

    private func pushStatsAttempt(_ key: String) async throws {
        let parts = key.split(separator: "/")
        guard parts.count == 2, parts[1] == device.id else { throw SyncEngineError.foreignDeviceSession }
        guard let snapshot = shared.stats[key], let value = snapshot.value, let revision = snapshot.pending else { return }
        let path = remotePath("stats/\(key).json")
        let version = try await readVersionIfPresent(path)
        let bytes = version?.data
        var fingerprint = version.flatMap { FileFingerprint(etag: $0.etag) }
        _ = try value.encodedForWrite(replacing: bytes, using: SyncJSON.encoder())
        let remote = try bytes.map { try SyncJSON.decode(SyncEnvelope<[ReadingSession]>.self, from: $0) }
        if let remote, !remote.value.allSatisfy({ $0.bookKey.rawValue == parts[0] && $0.deviceID == device.id }) {
            throw SyncEngineError.foreignDeviceSession
        }
        let merged = envelope(mergedSessions(remote?.value ?? [], value.value), key: String(parts[0]))
        let encoded = try merged.encodedForWrite(replacing: bytes, using: SyncJSON.encoder())
        fingerprint = try await writeConditionally(encoded, to: path, version: version)
        var next = shared
        next.stats[key]?.remoteSchemaVersion = merged.schemaVersion
        if next.stats[key]?.pending == revision { next.stats[key]?.value = merged; next.stats[key]?.pending = nil }
        next.fingerprints[path] = fingerprint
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
    case heartbeat, library, settings, collections, marker(String), metadata(String), stats(String), links(String)
}
