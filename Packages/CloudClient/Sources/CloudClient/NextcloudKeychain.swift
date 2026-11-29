import Core
import Foundation
import Security

struct NextcloudCredential: Codable, Sendable {
    let userID: String
    let appPassword: String
}

protocol NextcloudCredentialStore: Sendable {
    func load(_ account: CloudAccount) throws -> NextcloudCredential?
    func save(_ credential: NextcloudCredential, for account: CloudAccount) throws
    func remove(_ account: CloudAccount) throws
}

struct NextcloudKeychain: NextcloudCredentialStore {
    func load(_ account: CloudAccount) throws -> NextcloudCredential? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(loadQuery(for: account) as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let items = result as? [[String: Any]],
              let item = items.first(where: { $0[kSecAttrSynchronizable as String] as? Bool == true }) ?? items.first,
              let data = item[kSecValueData as String] as? Data else { throw KeychainError(status: errSecDecode) }
        return try JSONDecoder().decode(NextcloudCredential.self, from: data)
    }

    func save(_ credential: NextcloudCredential, for account: CloudAccount) throws {
        let data = try JSONEncoder().encode(credential)
        let status = SecItemAdd(addQuery(for: account, data: data) as CFDictionary, nil)
        if status == errSecDuplicateItem {
            try check(SecItemUpdate(updateQuery(for: account) as CFDictionary, [kSecValueData as String: data] as CFDictionary))
        } else {
            try check(status)
        }
    }

    func remove(_ account: CloudAccount) throws {
        let status = SecItemDelete(removeQuery(for: account) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    func loadQuery(for account: CloudAccount) -> [String: Any] {
        var query = removeQuery(for: account)
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        return query
    }

    func addQuery(for account: CloudAccount, data: Data) -> [String: Any] {
        var query = updateQuery(for: account)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return query
    }

    func updateQuery(for account: CloudAccount) -> [String: Any] {
        query(for: account, synchronizable: true)
    }

    func removeQuery(for account: CloudAccount) -> [String: Any] {
        query(for: account, synchronizable: kSecAttrSynchronizableAny)
    }

    private func query(for account: CloudAccount, synchronizable: Any) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.liliree.reader.nextcloud",
            kSecAttrAccount as String: account.serverURL.absoluteString + "\n" + account.loginName,
            kSecAttrSynchronizable as String: synchronizable,
        ]
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    private struct KeychainError: LocalizedError {
        let status: OSStatus
        var errorDescription: String? { "Liliree couldn't access your Nextcloud sign-in in the Keychain." }
    }
}
