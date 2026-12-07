import Core
import Foundation

/// Quarantine history is reconstructed from disk. Only failed moves block the original path.
struct LocalFileIssues {
    var unreadable: Set<String> = []
    var quarantined: Set<String> = []
    var needsRefill: Set<String> = []
    var failedLinks: Set<String> = []
    var failedCopies: Set<String> = []
    var launchPersistenceFailures: Set<String> = []

    var activePaths: Set<String> { unreadable.union(failedLinks).union(failedCopies).union(launchPersistenceFailures) }
    var paths: [String] { quarantined.union(activePaths).sorted() }
    func blocks(_ path: String) -> Bool { unreadable.contains(path) }
    func blocksLink(_ key: String) -> Bool { blocks("links/\(key).json") || failedLinks.contains("links/\(key).json") }
    func uncertain(_ key: String) -> Bool {
        activePaths.contains("shared.json") || needsRefill.contains("shared.json") || needsRefill.contains {
            URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent == key
        } || blocksReconciliation(key)
    }
    func blocksReconciliation(_ key: String) -> Bool {
        activePaths.contains {
            $0 != "shared.json" && URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent == key
        }
    }
}

enum LocalCacheFiles {
    static func load(_ path: String, directory: URL, records: inout [String: ProgressRecord], shared: inout SharedState) throws {
        let url = directory.appendingPathComponent(path)
        let key = url.deletingPathExtension().lastPathComponent
        try SyncEngine.validateFileComponent(key)
        let bytes = try Data(contentsOf: url)
        switch path.split(separator: "/").first {
        case "shared.json":
            var value = try SyncJSON.decode(SharedState.self, from: bytes)
            value.markers = shared.markers; value.metadata = shared.metadata; value.stats = shared.stats
            value.identities = shared.identities; value.links = shared.links
            shared = value
        case "progress":
            let record = try SyncJSON.decode(ProgressRecord.self, from: bytes)
            guard record.local.map({ $0.bookKey.rawValue == key }) ?? true,
                  record.remote.map({ $0.value.bookKey.rawValue == key }) ?? true else { throw SyncEngineError.mismatchedBookKey }
            records[key] = record
        case "markers":
            let record = try SyncJSON.decode(QueuedValue<SyncEnvelope<MarkerState>>.self, from: bytes)
            if let marker = record.value?.value.marker, marker.bookKey.rawValue != key { throw SyncEngineError.mismatchedBookKey }
            shared.markers[key] = record
        case "metadata":
            let record = try SyncJSON.decode(QueuedValue<SyncEnvelope<MetadataOverride>>.self, from: bytes)
            if let value = record.value, value.value.bookKey.rawValue != key { throw SyncEngineError.mismatchedBookKey }
            shared.metadata[key] = record
        case "identities":
            let identity = try SyncJSON.decode(BookIdentity.self, from: bytes)
            guard identity.key?.rawValue == key else { throw SyncEngineError.mismatchedBookKey }
            if shared.identities == nil { shared.identities = [:] }
            shared.identities?[key] = identity
        case "links":
            let record = try SyncJSON.decode(QueuedValue<SyncEnvelope<BookLinks>>.self, from: bytes)
            for previous in record.value?.value.previousKeys ?? [] { try SyncEngine.validateFileComponent(previous.rawValue) }
            if shared.links == nil { shared.links = [:] }
            shared.links?[key] = record
        default:
            let entries = try SyncJSON.decode([String: QueuedValue<SyncEnvelope<[ReadingSession]>>].self, from: bytes)
            for (entry, record) in entries {
                let components = entry.split(separator: "/")
                guard components.count == 2, components[0] == key else { throw SyncEngineError.mismatchedBookKey }
                try SyncEngine.validateFileComponent(String(components[1]))
                guard record.value?.value.allSatisfy({ $0.bookKey.rawValue == key && $0.deviceID == components[1] }) ?? true
                else { throw SyncEngineError.foreignDeviceSession }
            }
            shared.stats.merge(entries) { _, new in new }
        }
    }

    static func clear(_ path: String, records: inout [String: ProgressRecord], shared: inout SharedState) {
        let key = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        switch path.split(separator: "/").first {
        case "progress": records[key] = nil
        case "markers": shared.markers[key] = nil
        case "metadata": shared.metadata[key] = nil
        case "identities": shared.identities?[key] = nil
        case "links": shared.links?[key] = nil
        case "stats": shared.stats = shared.stats.filter { !$0.key.hasPrefix(key + "/") }
        default:
            var empty = SharedState()
            empty.markers = shared.markers; empty.metadata = shared.metadata; empty.stats = shared.stats
            empty.identities = shared.identities; empty.links = shared.links
            shared = empty
        }
    }
}

extension SyncEngine {
    /// Quarantine paths survive restart by listing the quarantine folder. Failed moves/copies
    /// are reported at their original relative path until they recover.
    public func unreadableLocalFiles() -> [String] { localIssues.paths }

    func requireWritableLocalFile(_ path: String) throws {
        guard !localIssues.blocks(path) else { throw SyncEngineError.unreadableLocalFile(path) }
    }

    func reloadUnreadableLocalFiles() {
        for path in localIssues.unreadable.sorted() {
            do {
                try LocalCacheFiles.load(path, directory: localDirectory, records: &records, shared: &shared)
                localIssues.unreadable.remove(path)
                localIssues.needsRefill.insert(path)
            } catch {
                LocalQuarantine.recover(path, directory: localDirectory, folder: configuration.folderPath,
                    failMoves: quarantineMoveFailures, records: &records, shared: &shared, issues: &localIssues)
            }
        }
    }

    func setQuarantineMoveFailures(_ paths: Set<String>) { quarantineMoveFailures = paths }

    func completeLocalRefills(sharedPullCompleted: Bool) {
        for path in localIssues.needsRefill {
            guard !localIssues.blocks(path), !localIssues.launchPersistenceFailures.contains(path),
                  !localIssues.launchPersistenceFailures.contains("shared.json") else { continue }
            let key = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            let completed: Bool
            switch path.split(separator: "/").first {
            case "shared.json": completed = sharedPullCompleted
            case "stats": completed = knownStatsBooks.contains(key)
            case "identities":
                completed = knownBookFolders.isSuperset(of: ["progress", "markers", "metadata", "links"])
                    && !invalidRemoteLinkKeys.contains(key) && (statsMayExist == false || knownStatsBooks.contains(key))
            case "links": completed = knownBookFolders.contains("links") && !invalidRemoteLinkKeys.contains(key)
            case .some(let kind): completed = knownBookFolders.contains(String(kind))
            default: completed = false
            }
            if completed { localIssues.needsRefill.remove(path) }
        }
    }
}

extension SyncEngine {
    func refillQuarantinedBookData(_ attempt: LaunchPullAttempt) async throws {
        let paths = localIssues.needsRefill
        let books = Set(paths.filter { $0.hasPrefix("stats/") || $0.hasPrefix("identities/") }.map {
            URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent
        })
        var firstError: (any Error)?
        for key in books.sorted() where !localIssues.blocks("stats/\(key).json") {
            do { _ = try await sessionsForSingleKey(BookKey(rawValue: key), launchAttempt: attempt) }
            catch { attempt.record(error); if firstError == nil { firstError = error } }
        }
        for path in paths where path.hasPrefix("identities/") && !localIssues.blocks(path) {
            let key = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            if shared.identities?[key] == nil, let identity = cachedIdentity(key) {
                do { try await register([identity]) } catch { attempt.localIssuePaths.insert(path) }
            }
        }
        if let firstError { throw firstError }
    }
}
