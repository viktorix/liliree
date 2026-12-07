import Core
import Foundation

/// Local-first sync through any Core storage provider.
///
/// Create a new engine when the account or configured sync folder changes. Give each
/// account/folder/device its own `localDirectory` in Application Support; do not share
/// that directory between live engines. Initialization loads the durable local cache.
/// Call `pullOnLaunch` on launch, `pullOnOpen` before opening a book, and `flush` on
/// pause, background, and close. Saves do no networking. Offline flushes and pulls return normally;
/// pulls preserve cached state and flushes leave work queued. Other failures are thrown.
public actor SyncEngine: ProgressSyncService {
    let storage: any CloudFileService
    let configuration: SyncConfiguration
    let device: DeviceIdentity
    let localDirectory: URL
    var records: [String: ProgressRecord]
    var rootGenerations: [String: UUID] = [:]
    var knownBookFolders = Set<String>()
    var knownStatsBooks = Set<String>()
    var statsBooksWithFiles = Set<String>()
    var relinkInterruption: RelinkInterruption?
    var statsMayExist: Bool?
    var localIssues = LocalFileIssues()
    var quarantineMoveFailures: Set<String>
    var invalidRemoteLinkKeys = Set<String>()
    var shared: SharedState
    var launchPullStatus = LaunchPullStatus(outcome: .notRun)
    var remoteFileStates: [SharedSyncFile: RemoteFileState] = [:]
    var remoteStateRevisions: [SharedSyncFile: UUID] = [:]
    var activeRootWrites: [SharedSyncFile: Int] = [:]
    private var launchPullTask: Task<Void, any Error>?
    private var activeBookPulls = 0
    private var bookPullsFinished: CheckedContinuation<Void, Never>?
    private let waitForFlushDebounce: @Sendable (Duration) async throws -> Void
    private var flushTask: Task<Void, any Error>?

    /// Flush callers within this two-second window share one awaited push. This is a
    /// bounded coalescing window: repeated calls do not postpone the upload indefinitely.
    public static let flushDebounce: Duration = .seconds(2)

    public init(storage: any CloudFileService, configuration: SyncConfiguration,
                device: DeviceIdentity, localDirectory: URL) throws {
        try self.init(storage: storage, configuration: configuration, device: device,
                      localDirectory: localDirectory, quarantineMoveFailures: [])
    }

    // Internal dependencies let tests control disk failures and the debounce wait.
    init(storage: any CloudFileService, configuration: SyncConfiguration,
         device: DeviceIdentity, localDirectory: URL, quarantineMoveFailures: Set<String>,
         waitForFlushDebounce: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) throws {
        self.waitForFlushDebounce = waitForFlushDebounce
        self.quarantineMoveFailures = quarantineMoveFailures
        self.storage = storage
        self.configuration = configuration
        self.device = device
        self.localDirectory = localDirectory
        try FileManager.default.createDirectory(at: localDirectory, withIntermediateDirectories: true)
        let scopeURL = localDirectory.appendingPathComponent("scope.json")
        let scope = LocalScope(folder: configuration.folderPath, deviceID: device.id)
        if FileManager.default.fileExists(atPath: scopeURL.path) {
            guard try SyncJSON.decode(LocalScope.self, from: Data(contentsOf: scopeURL)) == scope else {
                throw SyncEngineError.localDirectoryScopeMismatch
            }
        } else {
            try SyncJSON.encode(scope).write(to: scopeURL, options: .atomic)
        }
        records = [:]
        localIssues.quarantined = LocalQuarantine.existingPaths(in: localDirectory)
        localIssues.needsRefill = Set(localIssues.quarantined.compactMap(LocalQuarantine.originalPath))
        shared = SharedState()
        let sharedURL = localDirectory.appendingPathComponent("shared.json")
        if FileManager.default.fileExists(atPath: sharedURL.path) {
            do { try LocalCacheFiles.load("shared.json", directory: localDirectory, records: &records, shared: &shared) }
            catch {
                LocalQuarantine.recover("shared.json", directory: localDirectory, folder: configuration.folderPath,
                    failMoves: quarantineMoveFailures, records: &records, shared: &shared, issues: &localIssues)
            }
        }
        // Eagerly load durable per-book records, including pending queue revisions.
        for kind in ["progress", "markers", "metadata", "stats", "identities", "links"] {
            let directory = localDirectory.appendingPathComponent(kind, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where url.pathExtension == "json" {
                let path = kind + "/" + url.lastPathComponent
                do { try LocalCacheFiles.load(path, directory: localDirectory, records: &records, shared: &shared) }
                catch {
                    LocalQuarantine.recover(path, directory: localDirectory, folder: configuration.folderPath,
                        failMoves: quarantineMoveFailures, records: &records, shared: &shared, issues: &localIssues)
                }
            }
        }
        for path in localIssues.needsRefill {
            LocalQuarantine.clearFingerprint(path, folder: configuration.folderPath, records: &records, shared: &shared)
        }
        try LinkReconciliation.reconcile(records: &records, shared: &shared, issues: &localIssues,
                                         directory: localDirectory, device: device)
    }

    public func progress(for bookKey: BookKey) throws -> ReadingProgress? {
        try validateComponent(bookKey.rawValue)
        return records[bookKey.rawValue]?.local
    }

    public func save(_ progress: ReadingProgress) throws {
        try validateComponent(progress.bookKey.rawValue)
        var progress = progress
        if progress.deviceID == nil { progress.deviceID = device.id }
        var record = records[progress.bookKey.rawValue] ?? ProgressRecord()
        record.local = progress
        record.pending = UUID()
        try persist(record, for: progress.bookKey.rawValue)
    }

    public func applyImport(_ selection: ImportSelection) throws -> Bool {
        guard let key = selection.match.book.key else { throw ProgressImportError.missingBookKey }
        let record = records[key.rawValue]
        guard let progress = try selection.progressForApply(
            device: device, local: record?.local, remote: record?.remote?.value, at: .now
        ) else { return false }
        // No suspension between checking the selection and durably saving it.
        try save(progress)
        return true
    }

    public func flush() async throws {
        if let flushTask { return try await flushTask.value }
        let task = Task {
            defer { flushTask = nil }
            try await waitForFlushDebounce(Self.flushDebounce)
            try await self.pushPending()
        }
        flushTask = task
        try await task.value
    }

    func pushPending() async throws {
        var firstError: (any Error)?
        do { try await pushProgressPending() } catch { firstError = error }
        do { try await pushSharedPending() } catch { if firstError == nil { firstError = error } }
        if let firstError { throw firstError }
    }

    private func pushProgressPending() async throws {
        var firstError: (any Error)?
        // Re-snapshot after each pass, including saves made during an upload.
        while true {
            let pending = records.filter { $0.value.pending != nil && !localIssues.blocks("progress/\($0.key).json") }
            guard !pending.isEmpty else { break }
            for (key, record) in pending.sorted(by: { $0.key < $1.key }) {
                do { try await pushProgress(key, snapshot: record) }
                catch CloudError.offline {
                    if let firstError { throw firstError }
                    return
                }
                catch { if firstError == nil { firstError = error } }
            }
            if firstError != nil { break }
        }
        if let firstError { throw firstError }
    }

    private func pushProgress(_ key: String, snapshot: ProgressRecord) async throws {
        try await retryConflicts { try await self.pushProgressAttempt(key, snapshot: snapshot) }
    }

    private func pushProgressAttempt(_ key: String, snapshot: ProgressRecord) async throws {
        guard let local = snapshot.local, let revision = snapshot.pending else { return }
        let path = remotePath("progress/\(key).json")
        let version = try await readVersionIfPresent(path)
        let bytes = version?.data
        var fingerprint = version.flatMap { FileFingerprint(etag: $0.etag) }
        let candidate = envelope(local, key: key)
        // Guard the header before decoding the payload, including unknown future fields.
        let encoded = try candidate.encodedForWrite(replacing: bytes, using: SyncJSON.encoder())
        let remote = try bytes.map { try SyncJSON.decode(SyncEnvelope<ReadingProgress>.self, from: $0) }
        if let remote { try validateProgress(remote.value, key: key) }
        let winner: SyncEnvelope<ReadingProgress>
        if local.isNewer(than: remote?.value) {
            fingerprint = try await writeConditionally(encoded, to: path, version: version)
            winner = candidate
        } else {
            winner = remote!
        }
        // Never clear a save made during either network request.
        var current = records[key] ?? ProgressRecord()
        current.remote = winner
        current.fingerprint = fingerprint
        if current.pending == revision { current.pending = nil }
        try persist(current, for: key)
    }

    public func pullOnLaunch() async throws {
        try await retryLaunchPull()
    }

    public func retryLaunchPull() async throws {
        if let launchPullTask { return try await launchPullTask.value }
        let task = Task {
            defer { launchPullTask = nil }
            if activeBookPulls > 0 {
                await withCheckedContinuation { bookPullsFinished = $0 }
            }
            try await performLaunchPull()
        }
        launchPullTask = task
        try await task.value
    }

    private func performLaunchPull() async throws {
        let attempt = LaunchPullAttempt()
        reloadUnreadableLocalFiles()
        knownBookFolders = []
        knownStatsBooks = []
        statsBooksWithFiles = []
        statsMayExist = nil
        var firstError: (any Error)?
        var offline = false
        var sharedPullCompleted = false
        do { try await pullProgressOnLaunch(attempt) }
        catch CloudError.offline { attempt.record(CloudError.offline); offline = true }
        catch { attempt.record(error); firstError = error }
        if !offline {
            do { try await pullSharedOnLaunch(attempt); sharedPullCompleted = true }
            catch CloudError.offline { attempt.record(CloudError.offline) }
            catch { attempt.record(error); if firstError == nil { firstError = error } }
        }
        do { try await refillQuarantinedBookData(attempt) } catch { attempt.record(error); if firstError == nil { firstError = error } }
        localIssues.launchPersistenceFailures = attempt.localIssuePaths
        do { try reconcileLinks() } catch { if firstError == nil { firstError = error } }
        completeLocalRefills(sharedPullCompleted: sharedPullCompleted)
        attempt.localIssuePaths.formUnion(localIssues.activePaths)
        if attempt.outcome == .completed {
            for (file, state) in attempt.rootStates
            where remoteStateRevisions[file] == attempt.rootRevisions[file]
                && activeRootWrites[file, default: 0] == 0 {
                remoteFileStates[file] = state
            }
        }
        launchPullStatus = LaunchPullStatus(outcome: attempt.outcome, finishedAt: .now,
                                            localIssuePaths: attempt.localIssuePaths.sorted())
        if let firstError { throw firstError }
    }

    private func pullProgressOnLaunch(_ attempt: LaunchPullAttempt) async throws {
        let items: [CloudItem]
        do { items = try await storage.listFolder(at: remotePath("progress")) }
        catch CloudError.notFound {
            for (key, var record) in records {
                record.remote = nil
                record.fingerprint = nil
                try LaunchPullAttempt.cache("progress/\(key).json", on: attempt) { try persist(record, for: key) }
            }
            knownBookFolders.insert("progress")
            return
        }
        var firstError: (any Error)?
        let paths = Set(items.map(\.path))
        for (key, var record) in records where !paths.contains(remotePath("progress/\(key).json")) {
            record.remote = nil
            record.fingerprint = nil
            try LaunchPullAttempt.cache("progress/\(key).json", on: attempt) { try persist(record, for: key) }
        }
        for item in items where !item.isFolder && item.name.hasSuffix(".json") {
            let key = String(item.name.dropLast(5))
            do {
                try validateComponent(key)
                guard item.path == remotePath("progress/\(key).json"),
                      !localIssues.blocks("progress/\(key).json") else { continue }
                let fingerprint = FileFingerprint(item)
                if fingerprint.isUsable, records[key]?.fingerprint == fingerprint { continue }
                guard let bytes = try await readIfPresent(item.path) else { continue }
                let remote = try SyncJSON.decode(SyncEnvelope<ReadingProgress>.self, from: bytes)
                try validateProgress(remote.value, key: key)
                var record = records[key] ?? ProgressRecord()
                record.remote = remote
                record.fingerprint = fingerprint
                if record.local == nil { record.local = remote.value }
                try LaunchPullAttempt.cache("progress/\(key).json", on: attempt) { try persist(record, for: key) }
            } catch CloudError.offline {
                attempt.record(CloudError.offline)
                if let firstError { throw firstError }
                throw CloudError.offline
            }
            catch { attempt.record(error); if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
        knownBookFolders.insert("progress")
    }

    public func pullOnOpen(for bookKey: BookKey) async throws -> ReadingProgress? {
        let key = bookKey.rawValue
        try validateComponent(key)
        while let launchPullTask { _ = try? await launchPullTask.value }
        try Task.checkCancellation()
        if localIssues.blocks("progress/\(key).json") { return nil }
        activeBookPulls += 1
        defer {
            activeBookPulls -= 1
            if activeBookPulls == 0 {
                bookPullsFinished?.resume()
                bookPullsFinished = nil
            }
        }
        let bytes: Data?
        do { bytes = try await readIfPresent(remotePath("progress/\(key).json")) }
        catch CloudError.offline { return nil }
        let remote = try bytes.map { try SyncJSON.decode(SyncEnvelope<ReadingProgress>.self, from: $0) }
        if let remote { try validateProgress(remote.value, key: key) }
        var record = records[key] ?? ProgressRecord()
        record.remote = remote
        record.fingerprint = nil
        let local = record.local
        if local == nil { record.local = remote?.value }
        try persist(record, for: key)
        guard let local, let position = remote?.value,
              position.deviceID != device.id,
              position.updatedAt > local.updatedAt,
              position.percent > local.percent else { return nil }
        return position
    }

    func remotePath(_ suffix: String) -> String { configuration.folderPath + "/" + suffix }

    func readIfPresent(_ path: String) async throws -> Data? {
        do { return try await storage.readFile(at: path) }
        catch CloudError.notFound { return nil }
    }

    func persist(_ record: ProgressRecord, for key: String) throws {
        try requireWritableLocalFile("progress/\(key).json")
        let url = localDirectory.appendingPathComponent("progress/\(key).json")
        try SyncJSON.encode(record).write(to: url, options: .atomic)
        records[key] = record
    }

    func validateComponent(_ component: String) throws { try Self.validateFileComponent(component) }

    nonisolated static func validateFileComponent(_ component: String) throws {
        guard !component.isEmpty, component != ".", component != "..",
              component.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "-_".unicodeScalars.contains($0) })
        else { throw SyncEngineError.invalidFileComponent(component) }
    }

    private func validateProgress(_ progress: ReadingProgress, key: String) throws {
        guard progress.bookKey.rawValue == key else { throw SyncEngineError.mismatchedBookKey }
    }
}

public enum SyncEngineError: Error, Equatable, Sendable {
    case unreadableLocalFile(String)
    case localDirectoryScopeMismatch
    case invalidFileComponent(String)
    case mismatchedBookKey
    case mismatchedDeviceID
    case foreignDeviceSession
}
