import Core
import Foundation
import Security
import Testing
@testable import CloudClient

@Test func keychainWritesUseSynchronizableItems() throws {
    let account = try sampleAccount()
    let keychain = NextcloudKeychain()
    let data = Data([1, 2, 3])

    let add = keychain.addQuery(for: account, data: data)
    #expect(add[kSecAttrSynchronizable as String] as? Bool == true)
    #expect(add[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlock as String)
    #expect(add[kSecValueData as String] as? Data == data)

    let update = keychain.updateQuery(for: account)
    #expect(update[kSecAttrSynchronizable as String] as? Bool == true)
    #expect(update[kSecAttrAccessible as String] == nil)
}

@Test func keychainReadsAndDeletesMatchBothKindsOfItem() throws {
    let account = try sampleAccount()
    let keychain = NextcloudKeychain()
    let load = keychain.loadQuery(for: account)
    let remove = keychain.removeQuery(for: account)

    for query in [load, remove] {
        #expect(query[kSecAttrSynchronizable as String] as? String == kSecAttrSynchronizableAny as String)
        #expect(query[kSecAttrAccount as String] as? String == "https://cloud.example\nreader")
        #expect(query[kSecAttrService as String] as? String == "com.liliree.reader.nextcloud")
        #expect(query[kSecAttrAccessible as String] == nil)
    }
    #expect(load[kSecReturnData as String] as? Bool == true)
    #expect(load[kSecReturnAttributes as String] as? Bool == true)
    #expect(load[kSecMatchLimit as String] as? String == kSecMatchLimitAll as String)
    #expect(remove[kSecReturnData as String] == nil)
    #expect(remove[kSecMatchLimit as String] == nil)
}

private func sampleAccount() throws -> CloudAccount {
    CloudAccount(provider: .nextcloud, serverURL: try #require(URL(string: "https://cloud.example")), loginName: "reader")
}
