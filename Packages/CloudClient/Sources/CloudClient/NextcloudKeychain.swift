import Core
import Foundation
import Security
import os

struct NextcloudCredential: Codable, Sendable {
    let userID: String
    let appPassword: String
}

protocol NextcloudCredentialStore: Sendable {
    func load(_ account: CloudAccount) throws -> NextcloudCredential?
    func loadDeviceOnly(_ account: CloudAccount) throws -> NextcloudCredential?
    func save(_ credential: NextcloudCredential, for account: CloudAccount) throws
    func remove(_ account: CloudAccount) throws
}

struct NextcloudKeychain: NextcloudCredentialStore {
    struct Operations: Sendable {
        var copy: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>) -> OSStatus = { SecItemCopyMatching($0, $1) }
        var add: @Sendable (CFDictionary) -> OSStatus = { SecItemAdd($0, nil) }
        var update: @Sendable (CFDictionary, CFDictionary) -> OSStatus = { SecItemUpdate($0, $1) }
        var delete: @Sendable (CFDictionary) -> OSStatus = { SecItemDelete($0) }
    }

    // Keep credential reads and their dependent writes together across Keychain clients.
    private static let lock = OSAllocatedUnfairLock()
    private let operations: Operations

    init(operations: Operations = Operations()) {
        self.operations = operations
    }

    func load(_ account: CloudAccount) throws -> NextcloudCredential? {
        try Self.lock.withLock {
            let items = try loadItems(for: account, synchronizable: kSecAttrSynchronizableAny)
            let local = items.first { !Self.isSynchronizable($0) }
            let synced = items.first(where: Self.isSynchronizable)
            guard let item = local ?? synced else { return nil }
            let credential = try decode(item)
            if local == nil {
                try saveDeviceOnly(credential, for: account)
            }
            if canRemoveSyncedItem(synced, local: local) {
                // The local copy is usable even if deleting the legacy item needs another try.
                _ = operations.delete(query(for: account, synchronizable: true) as CFDictionary)
            }
            return credential
        }
    }

    func loadDeviceOnly(_ account: CloudAccount) throws -> NextcloudCredential? {
        let items = try loadItems(for: account, synchronizable: false)
        return try items.first.map(decode)
    }

    private func loadItems(for account: CloudAccount, synchronizable: Any) throws -> [[String: Any]] {
        var result: CFTypeRef?
        let status = operations.copy(loadQuery(for: account, synchronizable: synchronizable) as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        try check(status)
        guard let items = result as? [[String: Any]] else { throw KeychainError(status: errSecDecode) }
        return items
    }

    private static func isSynchronizable(_ item: [String: Any]) -> Bool {
        item[kSecAttrSynchronizable as String] as? Bool == true
    }

    private func decode(_ item: [String: Any]) throws -> NextcloudCredential {
        guard let data = item[kSecValueData as String] as? Data else { throw KeychainError(status: errSecDecode) }
        return try JSONDecoder().decode(NextcloudCredential.self, from: data)
    }

    private func canRemoveSyncedItem(_ synced: [String: Any]?, local: [String: Any]?) -> Bool {
        guard let synced else { return false }
        guard let local else { return true }
        guard let localPassword = (try? decode(local))?.appPassword else { return false }
        return (try? decode(synced))?.appPassword == localPassword
    }

    func save(_ credential: NextcloudCredential, for account: CloudAccount) throws {
        try Self.lock.withLock { try saveDeviceOnly(credential, for: account) }
    }

    private func saveDeviceOnly(_ credential: NextcloudCredential, for account: CloudAccount) throws {
        let data = try JSONEncoder().encode(credential)
        let status = operations.add(addQuery(for: account, data: data) as CFDictionary)
        if status == errSecDuplicateItem {
            try check(operations.update(updateQuery(for: account) as CFDictionary, itemAttributes(data: data) as CFDictionary))
        } else {
            try check(status)
        }
    }

    func remove(_ account: CloudAccount) throws {
        try Self.lock.withLock {
            let items = try loadItems(for: account, synchronizable: kSecAttrSynchronizableAny)
            let local = items.first { !Self.isSynchronizable($0) }
            let synced = items.first(where: Self.isSynchronizable)
            let includingSynced = canRemoveSyncedItem(synced, local: local)
            let status = operations.delete(removeQuery(for: account, includingSynced: includingSynced) as CFDictionary)
            if status != errSecItemNotFound { try check(status) }
        }
    }

    private func loadQuery(for account: CloudAccount, synchronizable: Any) -> [String: Any] {
        var query = query(for: account, synchronizable: synchronizable)
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        return query
    }

    func addQuery(for account: CloudAccount, data: Data) -> [String: Any] {
        updateQuery(for: account).merging(itemAttributes(data: data)) { _, attribute in attribute }
    }

    private func itemAttributes(data: Data) -> [String: Any] {
        [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
    }

    func updateQuery(for account: CloudAccount) -> [String: Any] {
        query(for: account, synchronizable: false)
    }

    func removeQuery(for account: CloudAccount, includingSynced: Bool) -> [String: Any] {
        query(for: account, synchronizable: includingSynced ? kSecAttrSynchronizableAny : false)
    }

    private func query(for account: CloudAccount, synchronizable: Any) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.liliree.reader.nextcloud",
            kSecAttrAccount as String: account.serverURL.absoluteString + "\n" + account.loginName,
            kSecAttrSynchronizable as String: synchronizable,
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        return query
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    private struct KeychainError: LocalizedError {
        let status: OSStatus
        var errorDescription: String? { "Liliree couldn't access your Nextcloud sign-in in the Keychain." }
    }
}
