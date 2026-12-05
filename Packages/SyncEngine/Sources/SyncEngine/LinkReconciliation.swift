import Core
import Foundation

/// Synchronous cache reconciliation shared by actor initialization and runtime.
/// Each copy commits its queue revision in the same atomic per-book file as its value.
enum LinkReconciliation {
    enum Copy {
        case progress(ReadingProgress), marker(BookKey, MarkerState), metadata(MetadataOverride)
    }

    static func cachedIdentity(_ key: String, records: [String: ProgressRecord], shared: SharedState) -> BookIdentity? {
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

    static func latestProgress(_ key: String, records: [String: ProgressRecord]) -> ReadingProgress? {
        let record = records[key]
        guard let remote = record?.remote?.value else { return record?.local }
        return remote.isNewer(than: record?.local) ? remote : record?.local
    }

    static func linkedKeys(_ key: String, shared: SharedState) -> Set<String> {
        var visited = Set<String>(), remaining = [key]
        while let next = remaining.popLast() {
            guard visited.insert(next).inserted else { continue }
            remaining += shared.links?[next]?.value?.value.previousKeys.map(\.rawValue) ?? []
        }
        return visited
    }

    // Storage/validation failures are recorded per link. Only the test crash hook throws.
    static func reconcile(records: inout [String: ProgressRecord], shared: inout SharedState, issues: inout LocalFileIssues,
                          directory: URL, device: DeviceIdentity, interruptAfterProgress: Bool = false) throws {
        // Include every ancestor so chains settle in one pass, independent of key order.
        // Reading the initial snapshot also makes cycles deterministic.
        var plans: [(String, [Copy])] = []
        issues.failedLinks = []
        issues.failedCopies = []
        for key in (shared.links ?? [:]).keys.sorted() {
            let linkPath = "links/\(key).json"
            var copies: [Copy] = []
            do {
                try SyncEngine.validateFileComponent(key)
                guard !issues.blocks(linkPath), !issues.blocksReconciliation(key) else { throw SyncEngineError.unreadableLocalFile(linkPath) }
                let destination = BookKey(rawValue: key)
                var progress = latestProgress(key, records: records)
                var marker = shared.markers[key]?.value?.value
                var metadata = shared.metadata[key]?.value?.value
                var copyProgress = false, copyMarker = false, copyMetadata = false
                for previous in linkedKeys(key, shared: shared).sorted() where previous != key {
                    try SyncEngine.validateFileComponent(previous)
                    guard !issues.blocksReconciliation(previous) else { throw SyncEngineError.unreadableLocalFile(linkPath) }
                    if let candidate = latestProgress(previous, records: records), candidate.isNewer(than: progress) {
                        progress = candidate; copyProgress = true
                    }
                    if let candidate = shared.markers[previous]?.value?.value,
                       marker == nil || candidate.updatedAt > marker!.updatedAt {
                        marker = candidate; copyMarker = true
                    }
                    if let candidate = shared.metadata[previous]?.value?.value,
                       metadata == nil || candidate.updatedAt > metadata!.updatedAt {
                        metadata = candidate; copyMetadata = true
                    }
                }
                if copyProgress, var progress { progress.bookKey = destination; copies.append(.progress(progress)) }
                if copyMarker, var marker { marker.marker?.bookKey = destination; copies.append(.marker(destination, marker)) }
                if copyMetadata, var metadata { metadata.bookKey = destination; copies.append(.metadata(metadata)) }
                plans.append((key, copies))
            } catch { issues.failedLinks.insert(linkPath) }
        }
        for (key, copies) in plans {
            var copyPath = "links/\(key).json"
            do {
                for copy in copies {
                    switch copy {
                    case .progress(var value):
                        let key = value.bookKey.rawValue
                        if value.deviceID == nil { value.deviceID = device.id }
                        var record = records[key] ?? ProgressRecord()
                        record.local = value
                        record.pending = UUID()
                        copyPath = "progress/\(key).json"
                        try SyncJSON.encode(record).write(to: directory.appendingPathComponent(copyPath), options: .atomic)
                        records[key] = record
                        if interruptAfterProgress { throw RelinkInterruption.afterProgress }
                    case .marker(let bookKey, let value):
                        let key = bookKey.rawValue
                        var record = shared.markers[key] ?? .init()
                        var envelope = SyncEnvelope(value: value)
                        envelope.identity = shared.identities?[key] ?? cachedIdentity(key, records: records, shared: shared)
                        record.value = envelope
                        record.pending = UUID()
                        copyPath = "markers/\(key).json"
                        try SyncJSON.encode(record).write(to: directory.appendingPathComponent(copyPath), options: .atomic)
                        shared.markers[key] = record
                    case .metadata(let value):
                        let key = value.bookKey.rawValue
                        var record = shared.metadata[key] ?? .init()
                        var envelope = SyncEnvelope(value: value)
                        envelope.identity = shared.identities?[key] ?? cachedIdentity(key, records: records, shared: shared)
                        record.value = envelope
                        record.pending = UUID()
                        copyPath = "metadata/\(key).json"
                        try SyncJSON.encode(record).write(to: directory.appendingPathComponent(copyPath), options: .atomic)
                        shared.metadata[key] = record
                    }
                }
            } catch let interruption as RelinkInterruption { throw interruption }
            catch {
                issues.failedLinks.insert("links/\(key).json")
                issues.failedCopies.insert(copyPath)
            }
        }
    }
}

/// Internal fault injection: thrown only when a test requests a crash boundary.
enum RelinkInterruption: Error { case afterLink, afterProgress }
