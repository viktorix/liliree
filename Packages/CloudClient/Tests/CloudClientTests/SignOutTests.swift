import Core
import Foundation
import NextcloudKit
import Testing
@testable import CloudClient

struct SignOutTests {
    private let account = CloudAccount(
        provider: .nextcloud, serverURL: URL(string: "https://cloud.example/nextcloud")!, loginName: "reader-alias"
    )
    private let credential = NextcloudCredential(userID: "reader", appPassword: "test-password")
    private let credentials = TestCredentialStore()

    @Test func signsOutWithOneRevocationAndRemovesLocalFileAccess() async throws {
        credentials.save(credential, for: account)
        let otherAccount = CloudAccount(provider: .nextcloud, serverURL: account.serverURL, loginName: "another-reader")
        credentials.save(credential, for: otherAccount)
        let request = RevokeRequest(response: (204, .success))
        let login = makeLogin(request)

        try await login.signOut(account)
        #expect(await request.accounts == [account])
        #expect(credentials.load(account) == nil)
        #expect(credentials.load(otherAccount) != nil)

        let files = try CloudClient(account: account, credentials: credentials)
        await #expect(throws: CloudError.unauthorized) { try await files.listFolder(at: "/") }
    }

    @Test(arguments: [401, 403])
    func alreadyRevokedRemovesTheLocalCredential(status: Int) async throws {
        credentials.save(credential, for: account)
        let request = RevokeRequest(response: (status, NKError(errorCode: 997)))

        try await makeLogin(request).signOut(account)

        #expect(await request.accounts == [account])
        #expect(credentials.load(account) == nil)
    }

    @Test(arguments: [NSURLErrorNotConnectedToInternet, NSURLErrorCannotConnectToHost, NSURLErrorTimedOut])
    func unavailableServerStillRemovesTheLocalCredential(code: Int) async {
        credentials.save(credential, for: account)
        let request = RevokeRequest(response: (nil, NKError(errorCode: code)))

        await #expect(throws: CloudError.offline) { try await makeLogin(request).signOut(account) }
        #expect(await request.accounts == [account])
        #expect(credentials.load(account) == nil)
    }

    @Test(arguments: [500, 502])
    func serverFailureStillRemovesTheLocalCredential(status: Int) async {
        credentials.save(credential, for: account)
        let request = RevokeRequest(response: (status, NKError(errorCode: status)))

        await #expect(throws: CloudError.server(statusCode: status)) { try await makeLogin(request).signOut(account) }
        #expect(await request.accounts == [account])
        #expect(credentials.load(account) == nil)
    }

    @Test func cancellationStillRemovesTheLocalCredential() async {
        credentials.save(credential, for: account)
        let login = NextcloudLoginService(credentials: credentials, revoke: { _, _ in throw CancellationError() })

        await #expect(throws: CancellationError.self) { try await login.signOut(account) }
        #expect(credentials.load(account) == nil)
    }

    @Test(arguments: [0, 1])
    func syncedOnlyCredentialIsRevokedOnceAndBothKindsOfItemAreCleared(failedDeletes: Int) async throws {
        let items = try KeychainItems(failedDeletes: failedDeletes)
        let request = RevokeRequest(response: (204, .success))
        let login = NextcloudLoginService(credentials: NextcloudKeychain(operations: items.operations), revoke: { account, sent in
            #expect(sent.appPassword == KeychainItems.legacy.appPassword)
            return await request.send(for: account)
        })

        try await login.signOut(account)

        #expect(await request.accounts == [account])
        #expect(!items.hasLocal && !items.hasSynced)
    }

    @Test func signOutPreservesTheSyncedItemWithADifferentPassword() async throws {
        let items = try KeychainItems(local: credential)
        let request = RevokeRequest(response: (204, .success))
        let login = NextcloudLoginService(credentials: NextcloudKeychain(operations: items.operations), revoke: { account, sent in
            #expect(sent.appPassword == credential.appPassword)
            return await request.send(for: account)
        })

        try await login.signOut(account)

        #expect(await request.accounts == [account])
        #expect(!items.hasLocal)
        #expect(items.hasSynced)
    }

    @Test func missingKeychainItemSkipsRevocation() async throws {
        let items = try KeychainItems(hasSynced: false)
        let request = RevokeRequest(response: (204, .success))
        let login = NextcloudLoginService(credentials: NextcloudKeychain(operations: items.operations), revoke: { account, _ in
            await request.send(for: account)
        })

        try await login.signOut(account)

        #expect(await request.accounts.isEmpty)
        #expect(items.events == [.loadBoth])
    }

    private func makeLogin(_ request: RevokeRequest) -> NextcloudLoginService {
        NextcloudLoginService(credentials: credentials, revoke: { account, sent in
            #expect(sent.appPassword == credential.appPassword)
            #expect(credentials.load(account) != nil)
            return await request.send(for: account)
        })
    }
}

private actor RevokeRequest {
    let response: NextcloudLoginService.RevokeResponse
    private(set) var accounts: [CloudAccount] = []

    init(response: NextcloudLoginService.RevokeResponse) {
        self.response = response
    }

    func send(for account: CloudAccount) -> NextcloudLoginService.RevokeResponse {
        accounts.append(account)
        return response
    }
}
