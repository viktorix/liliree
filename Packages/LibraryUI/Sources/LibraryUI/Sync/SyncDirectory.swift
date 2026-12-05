import Core
import CryptoKit
import Foundation

/// Where SyncEngine keeps its local stores on this device.
///
/// ```
/// <root>/local/<deviceID>/                              Signed out: saves stay on this device
/// <root>/local/<deviceID>.saved-keys.json               Books saved to while signed out
/// <root>/local/<deviceID>.relink-pending.json           New keys waiting for a re-link check, signed out
/// <root>/<account>/configuration.json                   This device's sync folder and typography toggle
/// <root>/<account>/<folder>/<deviceID>/                 The account's engine store
/// <root>/<account>/<folder>/folder-sync.json            Whether this device joined that folder's library list
/// <root>/<account>/<folder>/relink-pending.json         New keys waiting for a re-link check or answer
/// <root>/<account>/<folder>/<deviceID>.copied-from-local.json   What was copied in from the signed-out store
/// ```
///
/// `<account>` and `<folder>` are SHA-256 hex hashes, so no server address, login name or
/// folder name appears in a path. The device ID in the path means a store restored from a
/// backup onto another device is never used: that device has a different ID.
///
/// The root is excluded from backup. The server holds the synced data, and a restored store
/// would carry another installation's queue.
public struct SyncDirectory: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// `Application Support/Sync`.
    public static var `default`: SyncDirectory {
        SyncDirectory(root: URL.applicationSupportDirectory.appending(path: "Sync", directoryHint: .isDirectory))
    }

    /// The signed-out store.
    public func localOnlyStore(device: DeviceIdentity) -> URL {
        root.appending(path: "local", directoryHint: .isDirectory)
            .appending(path: Self.safeComponent(device.id), directoryHint: .isDirectory)
    }

    /// Books saved to while signed out, so signing in copies them even if they left the library.
    func signedOutKeyLog(device: DeviceIdentity) -> URL {
        root.appending(path: "local", directoryHint: .isDirectory)
            .appending(path: Self.safeComponent(device.id) + ".saved-keys.json")
    }

    /// New keys waiting for a re-link check, for an account and sync folder. Keys are only ever
    /// checked against the data they were computed for.
    public func relinkPendingFile(account: CloudAccount, folderPath: String) -> URL {
        folderDirectory(account: account, folderPath: folderPath).appending(path: "relink-pending.json")
    }

    /// New keys waiting for a re-link check while signed out.
    public func signedOutRelinkPendingFile(device: DeviceIdentity) -> URL {
        root.appending(path: "local", directoryHint: .isDirectory)
            .appending(path: Self.safeComponent(device.id) + ".relink-pending.json")
    }

    /// The store for an account, sync folder and device.
    public func store(account: CloudAccount, folderPath: String, device: DeviceIdentity) -> URL {
        folderDirectory(account: account, folderPath: folderPath)
            .appending(path: Self.safeComponent(device.id), directoryHint: .isDirectory)
    }

    func copyRecord(account: CloudAccount, folderPath: String, device: DeviceIdentity) -> URL {
        folderDirectory(account: account, folderPath: folderPath)
            .appending(path: Self.safeComponent(device.id) + ".copied-from-local.json")
    }

    func configurationFile(account: CloudAccount) -> URL {
        accountDirectory(account).appending(path: "configuration.json")
    }

    private func accountDirectory(_ account: CloudAccount) -> URL {
        root.appending(path: Self.accountHash(account), directoryHint: .isDirectory)
    }

    private func folderDirectory(account: CloudAccount, folderPath: String) -> URL {
        accountDirectory(account).appending(path: Self.hash(folderPath), directoryHint: .isDirectory)
    }

    /// Creates the root and excludes it from backup. Call before creating an engine.
    public func prepare() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var root = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
    }

    /// The account's hash: its provider, server address and login name.
    static func accountHash(_ account: CloudAccount) -> String {
        hash([account.provider.rawValue, account.serverURL.absoluteString, account.loginName].joined(separator: "\n"))
    }

    static func hash(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Device IDs are UUIDs we generate. Anything else is hashed rather than trusted in a path.
    static func safeComponent(_ id: String) -> String {
        UUID(uuidString: id) != nil ? id : hash(id)
    }

    // MARK: Configuration

    /// This device's sync configuration for the account. The default (`/.liliree`, typography
    /// sync off) until the user changes it.
    public func configuration(for account: CloudAccount) -> SyncConfiguration {
        let file = configurationFile(account: account)
        guard let data = try? Data(contentsOf: file) else { return SyncConfiguration() }
        // An unreadable file keeps the default rather than guessing a folder.
        return (try? JSONDecoder().decode(SyncConfiguration.self, from: data)) ?? SyncConfiguration()
    }

    // MARK: Folder-list sync

    private struct FolderSyncState: Codable {
        var joined: Bool
    }

    /// Whether this device has joined folder-list sync for the account and sync folder: it has
    /// applied or published that folder's `library.json` at least once. Until then, its own
    /// folders are merged in rather than replaced. Each sync folder has its own list, so
    /// changing the sync folder starts not-joined there.
    public func hasJoinedFolderSync(_ account: CloudAccount, folderPath: String) -> Bool {
        migrateAccountFolderSyncFlag(account)
        let file = folderSyncFile(account: account, folderPath: folderPath)
        guard let data = try? Data(contentsOf: file) else { return false }
        return (try? JSONDecoder().decode(FolderSyncState.self, from: data))?.joined ?? false
    }

    public func markJoinedFolderSync(_ account: CloudAccount, folderPath: String) throws {
        let file = folderSyncFile(account: account, folderPath: folderPath)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(FolderSyncState(joined: true)).write(to: file, options: .atomic)
    }

    private func folderSyncFile(account: CloudAccount, folderPath: String) -> URL {
        folderDirectory(account: account, folderPath: folderPath).appending(path: "folder-sync.json")
    }

    /// An earlier build kept one flag per account (`<account>/folder-sync.json`). It counts as
    /// joined for the sync folder configured at the time; other folders start not-joined.
    private func migrateAccountFolderSyncFlag(_ account: CloudAccount) {
        let legacy = accountDirectory(account).appending(path: "folder-sync.json")
        guard let data = try? Data(contentsOf: legacy) else { return }
        if (try? JSONDecoder().decode(FolderSyncState.self, from: data))?.joined == true {
            // Kept if this fails, so the next read tries again.
            guard (try? markJoinedFolderSync(account, folderPath: configuration(for: account).folderPath)) != nil else { return }
        }
        try? FileManager.default.removeItem(at: legacy)
    }

    public func save(_ configuration: SyncConfiguration, for account: CloudAccount) throws {
        let file = configurationFile(account: account)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(configuration).write(to: file, options: .atomic)
    }
}
