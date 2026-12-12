import Core
import Foundation
import Synchronization
import Observation
import UIKit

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
///
/// The device ID is read lazily. iOS can launch the app before the iPhone's first unlock after
/// a restart, when the Keychain can't be read yet. Until the ID is readable, no engine runs:
/// `service` holds every call until one does, and nothing is saved under a stand-in ID. Call
/// `retryDevice()` when protected data becomes available and when the app becomes active.
@MainActor
@Observable
public final class SyncController {
    /// What the screens talk to.
    @ObservationIgnored public let service = SyncServiceProxy()
    /// This device, once its ID has been read.
    public private(set) var device: DeviceIdentity?

    /// Why sync can't run, for Settings. Saves still stay on this device when possible.
    public private(set) var unavailableReason: String?
    /// A newer app wrote the sync files; uploads wait until Liliree is updated.
    public private(set) var needsUpdate = false
    /// The last sync problem other than being offline, for a status line in Settings.
    public private(set) var lastError: String?
    /// This device's sync configuration for the signed-in account, while its engine runs.
    /// `nil` while signed out or when the account's engine couldn't start.
    public private(set) var configuration: SyncConfiguration?
    /// Synced library folders not used on this device because they overlap its sync folder.
    public private(set) var skippedFolders: [String] = []
    /// This device's library folders that are its sync folder or inside it, set up before that
    /// was refused. Kept, but shown in Settings so the user can fix it.
    public private(set) var conflictingFolders: [String] = []
    /// Counts launch pulls finished by an account's engine, and retries of one that completed.
    /// Watch it to apply synced state (library folders, typography, pending re-links) after each one.
    public private(set) var accountPulls = 0
    /// Local sync files the account's engine couldn't save or read in its last launch pull (or
    /// retry), relative to its local store. Empty while signed out or with a stand-in engine.
    /// For Settings: see `LocalSyncIssues` for plain words.
    public private(set) var localIssuePaths: [String] = []

    /// Lines for Settings, most important first.
    public var statusLines: [String] {
        var lines: [String] = []
        if let unavailableReason { lines.append(unavailableReason) }
        if needsUpdate { lines.append(String(localized: "Update Liliree to keep syncing.", bundle: .module)) }
        if let lastError { lines.append(lastError) }
        for folder in conflictingFolders {
            lines.append(String(localized: "The library folder \(folder) is your sync folder or inside it. Choose a different sync folder, or remove that library folder.", bundle: .module))
        }
        for folder in skippedFolders {
            lines.append(String(localized: "The library folder \(folder) isn't used on this device because it's the sync folder or inside it.", bundle: .module))
        }
        return lines
    }

    @ObservationIgnored private let deviceStore: any DeviceIDStore
    @ObservationIgnored private let deviceName: String
    @ObservationIgnored private let protectedDataAvailable: @MainActor () -> Bool
    @ObservationIgnored private var deviceWaiters: [CheckedContinuation<DeviceIdentity, Never>] = []
    /// The latest `setAccount` request, applied once the device ID is readable.
    @ObservationIgnored private var requested: (account: CloudAccount?, books: [Book])?
    @ObservationIgnored private let directory: SyncDirectory
    @ObservationIgnored private let makeEngine: SyncEngineFactory
    @ObservationIgnored private let storage: SyncStorageFactory
    @ObservationIgnored private let background: any BackgroundExecution

    private struct AccountEngine {
        let account: CloudAccount
        var configuration: SyncConfiguration
        let engine: any ProgressSyncService
    }

    /// The account the app is set to, once `setAccount` has run.
    @ObservationIgnored private var target: CloudAccount??
    @ObservationIgnored private var accountEngine: AccountEngine?
    @ObservationIgnored private var localEngine: (any ProgressSyncService)?
    @ObservationIgnored private var current: (any ProgressSyncService)?
    @ObservationIgnored private var transition: Task<Void, Never>?
    @ObservationIgnored private(set) var launchPull: Task<Void, Never>?
    /// The retry of the launch pull in flight, if any. Later requests join it.
    @ObservationIgnored private(set) var launchPullRetry: Task<Bool, Never>?
    /// When the last automatic retry (foreground or network) started.
    @ObservationIgnored private var lastAutomaticRetry: ContinuousClock.Instant?
    /// The app has been active once: the next activation is a return to the foreground.
    @ObservationIgnored private var hasBeenActive = false
    @ObservationIgnored private let now: @MainActor () -> ContinuousClock.Instant

    /// At most one automatic retry of the launch pull this often.
    public static let automaticRetryInterval: Duration = .seconds(30)

    /// - Parameters:
    ///   - protectedDataAvailable: Whether the Keychain can be read. The ID is never read
    ///     while this is false.
    ///   - now: The clock for spacing automatic retries of the launch pull.
    public init(
        deviceStore: any DeviceIDStore,
        deviceName: String,
        protectedDataAvailable: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable },
        directory: SyncDirectory = .default,
        makeEngine: @escaping SyncEngineFactory,
        storage: @escaping SyncStorageFactory,
        background: any BackgroundExecution = UIKitBackgroundExecution(),
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.deviceStore = deviceStore
        self.now = now
        self.deviceName = deviceName
        self.protectedDataAvailable = protectedDataAvailable
        self.directory = directory
        self.makeEngine = makeEngine
        self.storage = storage
        self.background = background
    }

    // MARK: Device

    /// This device, waiting until its ID can be read. Saves are stamped with it, never a stand-in.
    public func waitForDevice() async -> DeviceIdentity {
        if let device { return device }
        return await withCheckedContinuation { deviceWaiters.append($0) }
    }

    /// Tries again to read the device ID and start sync. Call when protected data becomes
    /// available and when the app becomes active.
    public func retryDevice() async {
        guard device == nil, let requested else { return }
        await setAccount(requested.account, books: requested.books)
    }

    /// The device, reading its ID if it can be read now. A locked Keychain isn't a failure;
    /// only a real Keychain error, with protected data available, is shown in Settings.
    private func readDevice() -> DeviceIdentity? {
        if let device { return device }
        guard protectedDataAvailable() else { return nil }
        do {
            let identity = try DeviceIdentity.current(store: deviceStore, name: deviceName)
            device = identity
            unavailableReason = nil
            let waiting = deviceWaiters
            deviceWaiters = []
            waiting.forEach { $0.resume(returning: identity) }
            return identity
        } catch DeviceIDError.notYetAvailable {
            return nil
        } catch {
            unavailableReason = Self.unavailable((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            return nil
        }
    }

    // MARK: Account

    /// Switches sync to the account (or to signed out). Call at launch and whenever the account
    /// changes. Calls run one at a time; repeating the current account does nothing.
    ///
    /// The old engine is flushed before it's dropped. Signing in copies saves made while signed
    /// out into the account. Signing out keeps the account's newer positions for `books` that
    /// stay on this device.
    public func setAccount(_ account: CloudAccount?, books: [Book]) async {
        requested = (account, books)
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
        // Without the device ID no engine can start. `service` stays suspended, so calls wait
        // for the engine instead of failing; `retryDevice()` comes back here.
        guard let device = readDevice() else { return }
        target = .some(account)

        await service.suspend()
        if let current { await flush(current) }

        let keyLog = directory.signedOutKeyLog(device: device)
        let keys = books.compactMap(\.key) + SyncServiceProxy.loggedKeys(at: keyLog).map(BookKey.init(rawValue:))
        let leaving = accountEngine
        accountEngine = nil
        configuration = nil
        localIssuePaths = []
        skippedFolders = []
        conflictingFolders = []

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
                let created = try await createAccountEngine(account, configuration: directory.configuration(for: account), device: device)
                accountEngine = created
                configuration = created.configuration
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

    private func createAccountEngine(_ account: CloudAccount, configuration: SyncConfiguration, device: DeviceIdentity) async throws -> AccountEngine {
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
        // Offline pulls return normally; the cached state is still the best answer to apply.
        // Whether it's current is the engine's to say (`isCacheCurrent`).
        guard isAccountEngine(engine) else { return }
        let status = await engine.lastLaunchPull()
        guard isAccountEngine(engine) else { return }
        localIssuePaths = status.localIssuePaths
        accountPulls += 1
    }

    // MARK: Retrying the launch pull

    /// The app became active. The first time is the launch, which already pulls; after that,
    /// a return to the foreground retries a launch pull that didn't complete.
    public func sceneBecameActive() {
        guard hasBeenActive else {
            hasBeenActive = true
            return
        }
        retryLaunchPullAutomatically()
    }

    /// The network came back: retries a launch pull that didn't complete.
    public func networkBecameAvailable() {
        retryLaunchPullAutomatically()
    }

    /// "Try Again" for local sync issues: runs the launch pull again even after a completed one,
    /// since the engine retries the local files that failed first. Waits for it. Not limited
    /// like automatic retries.
    public func retryLocalIssues() async {
        _ = await startRetry(evenIfCompleted: true, allowed: { true })?.value
    }

    /// At most one automatic retry every `automaticRetryInterval`, counted from when it starts.
    private func retryLaunchPullAutomatically() {
        _ = startRetry { [self] in
            if let lastAutomaticRetry, now() - lastAutomaticRetry < Self.automaticRetryInterval { return false }
            lastAutomaticRetry = now()
            return true
        }
    }

    /// The user needs the server's state now (turning on Sync Typography): retries a launch pull
    /// that didn't complete and waits up to `timeout` for it. Not limited like automatic retries.
    /// Returns once the retry finished or the time is up; the retry itself carries on.
    public func retryLaunchPull(waitingUpTo timeout: Duration) async {
        guard let retry = startRetry(allowed: { true }) else { return }
        // Whichever ends first: the retry or the limit. Cancelling the loser (or the caller's
        // task) ends only the wait, never the retry.
        await withTaskGroup(of: Void.self) { group in
            group.addTask { try? await Task.sleep(for: timeout) }
            group.addTask { await Self.waitForCompletion(of: retry) }
            await group.next()
            group.cancelAll()
        }
    }

    /// Returns when `task` finishes or the calling task is cancelled, whichever comes first.
    /// Awaiting `task.value` alone would ignore cancellation; `task` itself isn't cancelled.
    nonisolated private static func waitForCompletion(of task: Task<Bool, Never>) async {
        let resumer = ResumeOnce()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                resumer.set(continuation)
                Task {
                    _ = await task.value
                    resumer.resume()
                }
            }
        } onCancel: {
            resumer.resume()
        }
    }

    /// Starts a retry, or joins the one in flight. Only the account's engine retries, and only
    /// when its last launch pull isn't `.completed` (unless `evenIfCompleted`): never signed
    /// out, and never for the signed-out engine standing in for an account. `allowed` is asked
    /// once that's decided.
    ///
    /// A retry that completes on the engine that's still the account's counts as a launch pull
    /// (`accountPulls`), so the same steps run after it. Anything else applies nothing: the sync
    /// folder or account changed meanwhile (the new engine has its own pull), or it didn't complete.
    /// Errors go to the status line like the launch pull's, never to an alert.
    private func startRetry(
        evenIfCompleted: Bool = false,
        allowed: @escaping @MainActor () -> Bool
    ) -> Task<Bool, Never>? {
        if let launchPullRetry { return launchPullRetry }
        guard let engine = accountEngine?.engine, current as AnyObject === engine as AnyObject else { return nil }
        let task = Task { @MainActor [self] in
            defer { launchPullRetry = nil }
            let needed = evenIfCompleted ? true : await engine.lastLaunchPull().outcome != .completed
            guard needed, isAccountEngine(engine), allowed() else { return false }
            do {
                try await engine.retryLaunchPull()
            } catch {
                record(error)
            }
            guard isAccountEngine(engine) else { return false }
            let status = await engine.lastLaunchPull()
            guard isAccountEngine(engine) else { return false }
            // Local issues come with every outcome; the rest only with a completed one.
            localIssuePaths = status.localIssuePaths
            guard status.outcome == .completed else { return false }
            accountPulls += 1
            return true
        }
        launchPullRetry = task
        return task
    }

    private func isAccountEngine(_ engine: any ProgressSyncService) -> Bool {
        guard let accountEngine else { return false }
        return accountEngine.engine as AnyObject === engine as AnyObject && current as AnyObject === engine as AnyObject
    }

    /// Whether the current engine's cache reflects the server. For an account's engine: its last
    /// launch pull `.completed` (every listing and read reached the server); `.offline`,
    /// `.incomplete` and `.notRun` aren't current. Signed out, the signed-out engine never
    /// pulls, so its local data is all there is: always current. Not when it only stands in for
    /// an account whose engine couldn't start. `false` while no engine runs.
    public func isCacheCurrent() async -> Bool {
        guard let current else { return false }
        if let accountEngine, accountEngine.engine as AnyObject === current as AnyObject {
            return await accountEngine.engine.lastLaunchPull().outcome == .completed
        }
        guard case .some(.none) = target else { return false }
        return localEngine.map { $0 as AnyObject === current as AnyObject } ?? false
    }

    /// Waits up to `timeout` for the cache to be current (see `isCacheCurrent`).
    public func waitForCurrentCache(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !(await isCacheCurrent()) {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    /// Where new keys wait for a re-link check: per account and sync folder, or the signed-out
    /// store's own list. Waits up to `timeout` for an engine; `nil` if none starts.
    public func relinkPendingFile(timeout: Duration) async -> URL? {
        guard await Self.wait(timeout: timeout, until: { self.current != nil }), let device else { return nil }
        if let accountEngine, accountEngine.engine as AnyObject === current as AnyObject {
            return directory.relinkPendingFile(account: accountEngine.account, folderPath: accountEngine.configuration.folderPath)
        }
        return directory.signedOutRelinkPendingFile(device: device)
    }

    private static func wait(timeout: Duration, until condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    // MARK: Shared settings

    /// Applies the synced library folder list after a launch pull. The first time on this
    /// device and account, its folders are merged with the synced ones (see `LibraryFolderSync`).
    public func applyLibraryFolders(to library: LibraryStore) async {
        // One engine throughout: the one that says whether library.json is there is the one
        // the list is saved to.
        guard let accountEngine else { return }
        let engine = accountEngine.engine
        let account = accountEngine.account
        let folder = accountEngine.configuration.folderPath
        let joined = directory.hasJoinedFolderSync(account, folderPath: folder)
        let outcome = await LibraryFolderSync.afterLaunch(
            library: library, sync: engine, joined: joined, syncFolder: folder
        ) { await Self.remoteState(of: .library, from: engine) }
        // The sync folder or account changed meanwhile: this result belongs to the old folder.
        // Don't mark it joined, or show its skips; the new engine's pull applies its own list.
        guard self.accountEngine?.engine as AnyObject === engine as AnyObject else { return }
        // Not saved: the next launch merges again, which only adds folders.
        if outcome.joined, !joined { try? directory.markJoinedFolderSync(account, folderPath: folder) }
        skippedFolders = outcome.skipped
        conflictingFolders = library.folders.filter { FolderOverlap.conflicts(libraryFolder: $0, syncFolder: folder) }
    }

    /// Saves folders the user edited, while signed in. Signed out there's no folder list to sync.
    public func saveEditedFolders(_ folders: [String]) async {
        guard let accountEngine else { return }
        let engine = accountEngine.engine
        conflictingFolders = folders.filter { FolderOverlap.conflicts(libraryFolder: $0, syncFolder: accountEngine.configuration.folderPath) }
        await LibraryFolderSync.saveEdited(folders, to: engine)
    }

    /// Whether a shared sync file is on the server, as the account's engine saw it in its last
    /// completed launch pull (or wrote it since). `.unknown` while signed out, before a completed
    /// pull, or after a failed write: callers then leave both sides alone.
    public func remoteState(of file: SharedSyncFile) async -> RemoteFileState {
        guard let engine = accountEngine?.engine else { return .unknown }
        return await Self.remoteState(of: file, from: engine)
    }

    /// Both answers from the same engine, read once. "Absent" decides to publish over whatever
    /// another device has: it counts only with a completed pull.
    private static func remoteState(of file: SharedSyncFile, from engine: any ProgressSyncService) async -> RemoteFileState {
        let state = await engine.remoteState(ofSharedFile: file)
        if state == .absent, await engine.lastLaunchPull().outcome != .completed { return .unknown }
        return state
    }

    public func savedConfiguration(for account: CloudAccount) -> SyncConfiguration {
        directory.configuration(for: account)
    }

    /// Save before publishing the account so its first engine opens the chosen folder.
    func saveConfigurationBeforeSignIn(_ configuration: SyncConfiguration, for account: CloudAccount) throws {
        try directory.prepare()
        try directory.save(configuration, for: account)
    }

    /// Turns typography sync on or off for this device and account. Stored on this device only.
    public func setSyncTypography(_ enabled: Bool) throws {
        guard var accountEngine else { return }
        accountEngine.configuration.syncTypography = enabled
        try directory.save(accountEngine.configuration, for: accountEngine.account)
        self.accountEngine = accountEngine
        configuration = accountEngine.configuration
    }

    /// Checks a folder for syncing: a valid path (not `/`), not end-to-end encrypted or inside
    /// such a folder, and not a library folder or containing one. Returns the configuration to use.
    public func validateSyncFolder(_ path: String, libraryFolders: [String]) async throws -> SyncConfiguration {
        guard let accountEngine else { throw CloudError.unauthorized }
        let candidate = try SyncConfiguration(folderPath: path, syncTypography: accountEngine.configuration.syncTypography)
        if let reason = Self.syncFolderProblem(candidate.folderPath, libraryFolders: libraryFolders) { throw reason }
        try await candidate.validateFolder(using: storage(accountEngine.account, candidate))
        return candidate
    }

    /// Moves sync to another folder on the same account. The current engine uploads what's
    /// pending first; then a new engine starts for the new folder, with its own local store.
    /// Nothing is copied between folders; the old folder's data stays where it is. If the new
    /// engine can't start, sync stays on the old folder and this throws.
    public func changeSyncFolder(to path: String, libraryFolders: [String]) async throws {
        let candidate = try await validateSyncFolder(path, libraryFolders: libraryFolders)
        let previous = transition
        let result = Task { @MainActor () -> Result<Void, any Error> in
            await previous?.value
            return await self.switchFolder(to: candidate)
        }
        transition = Task { _ = await result.value }
        try await result.value.get()
    }

    /// Why a folder can't be the sync folder because of the library folders, or `nil`: it can't
    /// be a library folder or contain one. Inside a library folder is fine; the scan skips it.
    public static func syncFolderProblem(_ path: String, libraryFolders: [String]) -> FolderOverlapError? {
        libraryFolders.contains { FolderOverlap.conflicts(libraryFolder: $0, syncFolder: path) } ? .syncFolderOverlapsLibrary(path) : nil
    }

    private func switchFolder(to candidate: SyncConfiguration) async -> Result<Void, any Error> {
        guard let old = accountEngine, let device, candidate.folderPath != old.configuration.folderPath else { return .success(()) }
        await service.suspend()
        await flush(old.engine)
        do {
            let created = try await createAccountEngine(old.account, configuration: candidate, device: device)
            try directory.save(candidate, for: old.account)
            accountEngine = created
            configuration = candidate
            localIssuePaths = []
            current = created.engine
            await service.use(created.engine)
            launchPull = Task { await self.pullOnLaunch(created.engine) }
            return .success(())
        } catch {
            await service.use(old.engine)
            return .failure(error)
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

/// Resumes a continuation exactly once, whether `resume()` comes before or after `set(_:)`.
private final class ResumeOnce: Sendable {
    private enum State {
        case waiting(CheckedContinuation<Void, Never>?)
        case resumed
    }

    private let state = Mutex(State.waiting(nil))

    func set(_ continuation: CheckedContinuation<Void, Never>) {
        let resumeNow = state.withLock { state -> Bool in
            guard case .waiting = state else { return true }
            state = .waiting(continuation)
            return false
        }
        if resumeNow { continuation.resume() }
    }

    func resume() {
        let continuation = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard case let .waiting(continuation) = state else { return nil }
            state = .resumed
            return continuation
        }
        continuation?.resume()
    }
}
