import Core
import Foundation
import Security
import Testing
import os
@testable import CloudClient

@Test func keychainWritesUseDeviceOnlyItems() throws {
    let account = try sampleAccount()
    let keychain = NextcloudKeychain()
    let data = Data([1, 2, 3])

    let add = keychain.addQuery(for: account, data: data)
    #expect(add[kSecAttrSynchronizable as String] as? Bool == false)
    #expect(add[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    #expect(add[kSecValueData as String] as? Data == data)

    let update = keychain.updateQuery(for: account)
    #expect(update[kSecAttrSynchronizable as String] as? Bool == false)
    #expect(update[kSecAttrAccessible as String] == nil)
}

@Test func keychainRemovalCanTargetOnlyTheDeviceItem() throws {
    let account = try sampleAccount()
    let keychain = NextcloudKeychain()
    let remove = keychain.removeQuery(for: account, includingSynced: false)

    #expect(remove[kSecAttrSynchronizable as String] as? Bool == false)
    #expect(remove[kSecAttrAccount as String] as? String == "https://cloud.example\nreader")
    #expect(remove[kSecAttrService as String] as? String == "com.liliree.reader.nextcloud")
    #expect(remove[kSecAttrAccessible as String] == nil)
    #expect(remove[kSecReturnData as String] == nil)
    #expect(remove[kSecMatchLimit as String] == nil)
}

@Test func keychainLoadSavesALocalCopyBeforeRemovingTheSyncedItem() throws {
    let account = try sampleAccount()
    let items = try KeychainItems()
    let keychain = NextcloudKeychain(operations: items.operations)

    #expect(try keychain.load(account)?.userID == "legacy-reader")
    #expect(items.events == [.loadBoth, .saveLocal, .deleteSynced])
    #expect(items.hasLocal)
    #expect(!items.hasSynced)
    #expect(try keychain.loadDeviceOnly(account)?.userID == "legacy-reader")
}

@Test func keychainLoadKeepsTheLocalItemAndRetriesSyncedDeletionWhenPasswordsMatch() throws {
    let account = try sampleAccount()
    let items = try KeychainItems(failedDeletes: 1)
    let keychain = NextcloudKeychain(operations: items.operations)

    #expect(try keychain.load(account)?.userID == "legacy-reader")
    #expect(items.hasLocal && items.hasSynced)
    try keychain.save(NextcloudCredential(userID: "local-reader", appPassword: KeychainItems.legacy.appPassword), for: account)
    #expect(try keychain.load(account)?.userID == "local-reader")
    #expect(items.events == [.loadBoth, .saveLocal, .deleteSynced, .saveLocal, .updateLocal, .loadBoth, .deleteSynced])
    #expect(items.hasLocal && !items.hasSynced)
}

@Test func keychainLoadKeepsASyncedItemWithADifferentPassword() throws {
    let account = try sampleAccount()
    let local = NextcloudCredential(userID: "local-reader", appPassword: "local-test-password")
    let items = try KeychainItems(local: local)
    let keychain = NextcloudKeychain(operations: items.operations)

    #expect(try keychain.load(account)?.appPassword == local.appPassword)
    #expect(items.events == [.loadBoth])
    #expect(items.hasLocal && items.hasSynced)
}

@Test func keychainLoadLeavesASyncedItemWhenSavingTheLocalCopyFails() throws {
    let account = try sampleAccount()
    let items = try KeychainItems(failedAdds: 1)
    let keychain = NextcloudKeychain(operations: items.operations)

    #expect(throws: (any Error).self) { try keychain.load(account) }
    #expect(items.events == [.loadBoth, .saveLocal])
    #expect(items.hasSynced && !items.hasLocal)
}

@Test func restoreSignInLeavesASyncedOnlyItemUntouched() async throws {
    let account = try sampleAccount()
    let items = try KeychainItems()
    let login = NextcloudLoginService(credentials: NextcloudKeychain(operations: items.operations), profile: { _, _ in
        Issue.record("Restore made a request with a synced app password")
        return ("legacy-reader", 200, .success)
    })

    let restored = try await login.restoreSignIn(provider: account.provider, serverURL: account.serverURL, loginName: account.loginName)

    #expect(restored == nil)
    #expect(items.events == [.loadLocal])
    #expect(items.hasSynced && !items.hasLocal)
}

private func sampleAccount() throws -> CloudAccount {
    CloudAccount(provider: .nextcloud, serverURL: try #require(URL(string: "https://cloud.example")), loginName: "reader")
}

struct KeychainItems: Sendable {
    static let legacy = NextcloudCredential(userID: "legacy-reader", appPassword: "legacy-test-password")

    enum Event: Equatable {
        case loadBoth, loadLocal, saveLocal, updateLocal, deleteLocal, deleteSynced, deleteBoth
    }

    private struct State {
        var local: Data?
        var synced: Data?
        var failedAdds: Int
        var failedDeletes: Int
        var events: [Event] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(local: NextcloudCredential? = nil, hasSynced: Bool = true, failedAdds: Int = 0, failedDeletes: Int = 0) throws {
        let encoder = JSONEncoder()
        state = OSAllocatedUnfairLock(initialState: State(
            local: try local.map(encoder.encode),
            synced: hasSynced ? try encoder.encode(Self.legacy) : nil,
            failedAdds: failedAdds,
            failedDeletes: failedDeletes
        ))
    }

    var events: [Event] { state.withLock { $0.events } }
    var hasLocal: Bool { state.withLock { $0.local != nil } }
    var hasSynced: Bool { state.withLock { $0.synced != nil } }

    var operations: NextcloudKeychain.Operations {
        .init(copy: copy, add: add, update: update, delete: delete)
    }

    private func copy(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>) -> OSStatus {
        let selector = (query as NSDictionary)[kSecAttrSynchronizable as String]
        let both = selector as? String == kSecAttrSynchronizableAny as String
        #expect(both || selector as? Bool == false)
        let matches = state.withLock { state -> [(synchronizable: Bool, data: Data)] in
            state.events.append(both ? .loadBoth : .loadLocal)
            var matches: [(Bool, Data)] = []
            if both, let synced = state.synced {
                matches.append((true, synced))
            }
            if let local = state.local {
                matches.append((false, local))
            }
            return matches
        }
        guard !matches.isEmpty else { return errSecItemNotFound }
        let attributes: [[String: Any]] = matches.map { item in
            [kSecAttrSynchronizable as String: item.synchronizable, kSecValueData as String: item.data]
        }
        result.pointee = attributes as CFArray
        return errSecSuccess
    }

    private func add(_ query: CFDictionary) -> OSStatus {
        let attributes = query as NSDictionary
        #expect(attributes[kSecAttrSynchronizable as String] as? Bool == false)
        #expect(attributes[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        let data = attributes[kSecValueData as String] as? Data
        return state.withLock { state in
            state.events.append(.saveLocal)
            if state.failedAdds > 0 {
                state.failedAdds -= 1
                return errSecInteractionNotAllowed
            }
            guard state.local == nil else { return errSecDuplicateItem }
            state.local = data
            return errSecSuccess
        }
    }

    private func update(_ query: CFDictionary, _ changes: CFDictionary) -> OSStatus {
        let attributes = changes as NSDictionary
        #expect((query as NSDictionary)[kSecAttrSynchronizable as String] as? Bool == false)
        #expect(attributes[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        let data = attributes[kSecValueData as String] as? Data
        return state.withLock { state in
            state.events.append(.updateLocal)
            state.local = data
            return errSecSuccess
        }
    }

    private func delete(_ query: CFDictionary) -> OSStatus {
        let selector = (query as NSDictionary)[kSecAttrSynchronizable as String]
        let both = selector as? String == kSecAttrSynchronizableAny as String
        let synced = selector as? Bool
        #expect(both || synced != nil)
        return state.withLock { state in
            let event: Event = synced == true ? .deleteSynced : .deleteLocal
            state.events.append(both ? .deleteBoth : event)
            if state.failedDeletes > 0 {
                state.failedDeletes -= 1
                return errSecInteractionNotAllowed
            }
            let deleteLocal = both || synced == false
            let deleteSynced = both || synced == true
            guard (deleteLocal && state.local != nil) || (deleteSynced && state.synced != nil) else {
                return errSecItemNotFound
            }
            if deleteLocal { state.local = nil }
            if deleteSynced { state.synced = nil }
            return errSecSuccess
        }
    }
}
