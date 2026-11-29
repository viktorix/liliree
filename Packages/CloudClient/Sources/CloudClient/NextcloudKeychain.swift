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
        var query = query(for: account)
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data else { throw KeychainError(status: errSecDecode) }
        return try JSONDecoder().decode(NextcloudCredential.self, from: data)
    }

    func save(_ credential: NextcloudCredential, for account: CloudAccount) throws {
        let data = try JSONEncoder().encode(credential)
        let query = query(for: account)
        var entry = query
        entry[kSecValueData as String] = data
        entry[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(entry as CFDictionary, nil)
        if status == errSecDuplicateItem {
            try check(SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary))
        } else {
            try check(status)
        }
    }

    func remove(_ account: CloudAccount) throws {
        let status = SecItemDelete(query(for: account) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private func query(for account: CloudAccount) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.liliree.reader.nextcloud",
            kSecAttrAccount as String: account.serverURL.absoluteString + "\n" + account.loginName,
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
