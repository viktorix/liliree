import Core
import Foundation
import Security

/// Where this installation's device ID is kept.
///
/// The ID must stay with this device. A copy on a second device would break the sync rule
/// that each device writes only its own `devices/` and `stats/` files.
public protocol DeviceIDStore: Sendable {
    /// The stored ID, or `nil` if there is none yet.
    func load() throws -> String?
    func save(_ id: String) throws
}

/// The device ID in the Keychain, readable after first unlock and never synchronized.
///
/// Not `UserDefaults` or Application Support: those come back from an iCloud or iTunes backup
/// restored onto a new iPhone. "ThisDeviceOnly" Keychain items don't move to another device.
public struct KeychainDeviceIDStore: DeviceIDStore {
    private let service: String
    private let account = "device-id"

    public init(service: String = "com.liliree.reader.device") {
        self.service = service
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    public func load() throws -> String? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, let id = String(data: data, encoding: .utf8), !id.isEmpty else { return nil }
            return id
        case errSecItemNotFound:
            return nil
        default:
            throw DeviceIDError(status)
        }
    }

    public func save(_ id: String) throws {
        var item = query
        item[kSecValueData as String] = Data(id.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let update: [String: Any] = [
                kSecValueData as String: Data(id.utf8),
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        }
        guard status == errSecSuccess else { throw DeviceIDError(status) }
    }
}

/// An in-memory store, for tests and previews.
public final class InMemoryDeviceIDStore: DeviceIDStore, @unchecked Sendable {
    private let lock = NSLock()
    private var id: String?

    public init(id: String? = nil) {
        self.id = id
    }

    public func load() throws -> String? { lock.withLock { id } }
    public func save(_ id: String) throws { lock.withLock { self.id = id } }
}

public enum DeviceIDError: Error, Equatable, LocalizedError {
    /// The Keychain is locked: the iPhone hasn't been unlocked since it restarted. Not a
    /// failure; the ID can be read after the first unlock.
    case notYetAvailable
    case keychain(OSStatus)

    init(_ status: OSStatus) {
        self = status == errSecInteractionNotAllowed ? .notYetAvailable : .keychain(status)
    }

    public var errorDescription: String? {
        switch self {
        case .notYetAvailable:
            String(localized: "Unlock your iPhone to start syncing.", bundle: .module)
        case .keychain:
            String(localized: "This device's sync ID couldn't be read. Liliree tries again when you return to the app.", bundle: .module)
        }
    }
}

extension DeviceIdentity {
    /// This device: the stored ID, or a new UUID saved for every later launch.
    ///
    /// Throws if the ID can't be read or saved: `DeviceIDError.notYetAvailable` before the
    /// first unlock. Never returns a temporary ID: a different ID at the next launch would hide
    /// this device's saved positions behind a new local store.
    public static func current(store: any DeviceIDStore, name: String) throws -> DeviceIdentity {
        if let id = try store.load(), !id.isEmpty {
            return DeviceIdentity(id: id, name: name)
        }
        let id = UUID().uuidString
        try store.save(id)
        return DeviceIdentity(id: id, name: name)
    }
}
