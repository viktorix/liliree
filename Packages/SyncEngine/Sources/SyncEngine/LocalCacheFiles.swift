import Core
import Foundation

/// Relative paths are retained only in memory; unreadable bytes stay at their original path.
struct LocalFileIssues {
    var unreadable: Set<String> = []
    var failedLinks: Set<String> = []
    var failedCopies: Set<String> = []

    var paths: [String] { unreadable.union(failedLinks).union(failedCopies).sorted() }
    func blocks(_ path: String) -> Bool { unreadable.contains(path) }
    func blocksLink(_ key: String) -> Bool { blocks("links/\(key).json") || failedLinks.contains("links/\(key).json") }
    func uncertain(_ key: String) -> Bool {
        paths.contains { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent == key }
    }
}

enum LocalCacheFiles {
    static func load(_ path: String, directory: URL, records: inout [String: ProgressRecord], shared: inout SharedState) throws {
        let url = directory.appendingPathComponent(path)
        let key = url.deletingPathExtension().lastPathComponent
        try SyncEngine.validateFileComponent(key)
        let bytes = try Data(contentsOf: url)
        switch path.split(separator: "/").first {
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
}

extension SyncEngine {
    /// Relative paths of quarantined cache files or links/copies skipped by reconciliation.
    public func unreadableLocalFiles() -> [String] { localIssues.paths }

    func requireWritableLocalFile(_ path: String) throws {
        guard !localIssues.blocks(path) else { throw SyncEngineError.unreadableLocalFile(path) }
    }

    func reloadUnreadableLocalFiles() {
        for path in localIssues.unreadable.sorted() {
            do {
                try LocalCacheFiles.load(path, directory: localDirectory, records: &records, shared: &shared)
                localIssues.unreadable.remove(path)
            } catch { /* Keep the original bytes and uncertainty until the file is readable. */ }
        }
    }
}
