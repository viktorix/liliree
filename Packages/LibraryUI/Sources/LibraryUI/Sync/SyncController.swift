import Core
import Foundation
import Observation

/// Creates a sync engine. Supplied by the App, so LibraryUI doesn't depend on SyncEngine.
/// Called off the main thread: an engine reads its whole local store when it starts.
public typealias SyncEngineFactory = @Sendable (
    _ storage: any CloudFileService,
    _ configuration: SyncConfiguration,
    _ device: DeviceIdentity,
    _ localDirectory: URL
) throws -> any ProgressSyncService

/// The account's storage for sync JSON, scoped to its sync folder.
public typealias SyncStorageFactory = @Sendable (CloudAccount, SyncConfiguration) throws -> any CloudFileService

/// Runs sync for the app: one engine per signed-in account, sync folder and device, or a
/// signed-out engine that keeps saves on this device.
///
/// Screens use `service`, which always forwards to the current engine. Problems are shown as
/// plain status lines in Settings, never as alerts. Being offline isn't a problem.
@MainActor
@Observable
public final class SyncController {
    /// What the screens talk to.
    @ObservationIgnored public let service = SyncServiceProxy()
    /// This device, or `nil` if its ID couldn't be read.
    @ObservationIgnored public let device: DeviceIdentity?

    /// Why sync can't run, for Settings. Saves still stay on this device when possible.
    public private(set) var unavailableReason: String?
    /// A newer app wrote the sync files; uploads wait until Liliree is updated.
    public private(set) var needsUpdate = false
    /// The last sync problem other than being offline, for a status line in Settings.
    public private(set) var lastError: String?

    /// Lines for Settings, most important first.
    public var statusLines: [String] {
        var lines: [String] = []
        if let unavailableReason { lines.append(unavailableReason) }
        if needsUpdate { lines.append(String(localized: "Update Liliree to keep syncing.", bundle: .module)) }
        if let lastError { lines.append(lastError) }
        return lines
    }

    @ObservationIgnored private let deviceError: (any Error)?
    @ObservationIgnored private let directory: SyncDirectory
    @ObservationIgnored private let makeEngine: SyncEngineFactory
    @ObservationIgnored private let storage: SyncStorageFactory
    @ObservationIgnored private let background: any BackgroundExecution

    private struct AccountEngine {
        let account: CloudAccount
        let configuration: SyncConfiguration
        let engine: any ProgressSyncService
    }

    /// The account the app is set to, once `setAccount` has run.
    @ObservationIgnored private var target: CloudAccount??
    @ObservationIgnored private var accountEngine: AccountEngine?
    @ObservationIgnored private var localEngine: (any ProgressSyncService)?
    @ObservationIgnored private var current: (any ProgressSyncService)?
    @ObservationIgnored private var transition: Task<Void, Never>?
    @ObservationIgnored private(set) var launchPull: Task<Void, Never>?

    public init(
        device: Result<DeviceIdentity, any Error>,
        directory: SyncDirectory = .default,
        makeEngine: @escaping SyncEngineFactory,
        storage: @escaping SyncStorageFactory,
        background: any BackgroundExecution = UIKitBackgroundExecution()
    ) {
        switch device {
        case let .success(identity):
            self.device = identity
            deviceError = nil
        case let .failure(error):
            self.device = nil
            deviceError = error
        }
        self.directory = directory
        self.makeEngine = makeEngine
        self.storage = storage
        self.background = background
    }

    // MARK: Account

    /// Switches sync to the account (or to signed out). Call at launch and whenever the account
    /// changes. Calls run one at a time; repeating the current account does nothing.
    ///
    /// The old engine is flushed before it's dropped. Signing in copies saves made while signed
    /// out into the account. Signing out keeps the account's newer positions for `books` that
    /// stay on this device.
    public func setAccount(_ account: CloudAccount?, books: [Book]) async {
        let previous = transition
        let task = Task { @MainActor in
            await previous?.value
            await self.apply(account, books: books)
        }
        transition = task
        await task.value
    }

    private func apply(_ account: CloudAccount?, books: [Book]) async {
        if let target, target == account { return }
        target = .some(account)

        guard let device else {
            let reason = deviceError.map { ($0 as? LocalizedError)?.errorDescription ?? $0.localizedDescription } ?? ""
            unavailableReason = Self.unavailable(reason)
            await service.use(UnavailableSyncService())
            return
        }

        await service.suspend()
        if let current { await flush(current) }

        let keyLog = directory.signedOutKeyLog(device: device)
        let keys = books.compactMap(\.key) + SyncServiceProxy.loggedKeys(at: keyLog).map(BookKey.init(rawValue:))
        let leaving = accountEngine
        accountEngine = nil

        if account == nil, let leaving {
            // Books on This Device stay readable while signed out: give them the account's newer state.
            let localKeys = books.filter { $0.source.provider == .local }.compactMap(\.key)
            if let local = await signedOutEngine(device: device) {
                await LocalStoreTransfer.seed(
                    local, from: leaving.engine, keys: localKeys,
                    recordURL: directory.copyRecord(account: leaving.account, folderPath: leaving.configuration.folderPath, device: device)
                )
            }
        }

        var next: (any ProgressSyncService)?
        unavailableReason = nil
        if let account {
            do {
                let created = try await createAccountEngine(account, device: device)
                accountEngine = created
                next = created.engine
                if FileManager.default.fileExists(atPath: directory.localOnlyStore(device: device).path),
                   let local = await signedOutEngine(device: device) {
                    await LocalStoreTransfer.copyForward(
                        from: local, to: created.engine, keys: keys, device: device,
                        recordURL: directory.copyRecord(account: account, folderPath: created.configuration.folderPath, device: device)
                    )
                }
            } catch {
                // Not silent, and not a store that forgets: keep saving on this device and retry next launch.
                unavailableReason = Self.unavailable((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
        if next == nil { next = await signedOutEngine(device: device) }

        guard let next else {
            await service.use(UnavailableSyncService())
            return
        }
        current = next
        // While signed out, remember which books were saved to.
        await service.use(next, loggingKeysTo: accountEngine == nil ? keyLog : nil)
        launchPull = Task { await self.pullOnLaunch(next) }
    }

    private func createAccountEngine(_ account: CloudAccount, device: DeviceIdentity) async throws -> AccountEngine {
        let configuration = directory.configuration(for: account)
        let store = directory.store(account: account, folderPath: configuration.folderPath, device: device)
        let directory = directory
        let storage = storage
        let makeEngine = makeEngine
        let engine = try await Task.detached(priority: .userInitiated) {
            try directory.prepare()
            return try makeEngine(try storage(account, configuration), configuration, device, store)
        }.value
        return AccountEngine(account: account, configuration: configuration, engine: engine)
    }

    /// The signed-out engine, created once. `nil` (with a Settings message) if it can't start.
    private func signedOutEngine(device: DeviceIdentity) async -> (any ProgressSyncService)? {
        if let localEngine { return localEngine }
        let store = directory.localOnlyStore(device: device)
        let directory = directory
        let makeEngine = makeEngine
        do {
            let engine = try await Task.detached(priority: .userInitiated) {
                try directory.prepare()
                return try makeEngine(OfflineFileService(), SyncConfiguration(), device, store)
            }.value
            localEngine = engine
            return engine
        } catch {
            unavailableReason = Self.unavailable((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            return nil
        }
    }

    private static func unavailable(_ reason: String) -> String {
        String(localized: "Sync isn't available: \(reason)", bundle: .module)
    }

    // MARK: Lifecycle

    private func pullOnLaunch(_ engine: any ProgressSyncService) async {
        do {
            try await engine.pullOnLaunch()
        } catch {
            record(error)
        }
    }

    /// Uploads pending changes. Offline keeps them queued, quietly.
    public func flush() async {
        if let current { await flush(current) }
    }

    private func flush(_ engine: any ProgressSyncService) async {
        do {
            try await engine.flush()
            lastError = nil
            needsUpdate = false
        } catch {
            record(error)
        }
    }

    /// Flushes inside a background task, for closing a book and leaving the app. The task ends
    /// when the flush returns or when the system's time runs out, whichever comes first.
    public func flushInBackground() {
        let task = BackgroundTask(background)
        task.begin()
        Task { @MainActor in
            await self.flush()
            task.end()
        }
    }

    /// Ends its background task exactly once.
    @MainActor
    private final class BackgroundTask {
        private let background: any BackgroundExecution
        private var id: Int?
        private var ended = false

        init(_ background: any BackgroundExecution) {
            self.background = background
        }

        func begin() {
            id = background.begin("Sync") { [weak self] in self?.end() }
        }

        func end() {
            guard !ended, let id else { return }
            ended = true
            background.end(id)
        }
    }

    private func record(_ error: any Error) {
        switch error {
        case CloudError.offline, is CancellationError:
            break
        case is SyncSchemaError:
            needsUpdate = true
        default:
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            lastError = String(localized: "Last sync didn't finish: \(message)", bundle: .module)
        }
    }
}
