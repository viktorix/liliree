import Core
import Foundation
import NextcloudKit
import Testing
@testable import CloudClient

struct RestoreSignInTests {
    private let account = CloudAccount(
        provider: .nextcloud, serverURL: URL(string: "https://cloud.example/nextcloud")!, loginName: "reader-alias"
    )
    private let credential = NextcloudCredential(userID: "reader", appPassword: "test-password")
    private let credentials = TestCredentialStore()

    @Test func missingCredentialSkipsTheServer() async throws {
        let profile = ProfileSession()
        let login = NextcloudLoginService(credentials: credentials, profile: { account, credential in
            await profile.request(account, credential)
        })

        #expect(try await restore(using: login) == nil)
        #expect(await profile.accounts.isEmpty)
    }

    @Test func acceptedCredentialRestoresTheAccountWithOneRequest() async throws {
        credentials.save(credential, for: account)
        let profile = ProfileSession()
        let login = NextcloudLoginService(credentials: credentials, profile: { account, credential in
            await profile.request(account, credential)
        })

        #expect(try await restore(using: login) == account)
        #expect(await profile.accounts == [account])
    }

    @Test(arguments: [401, 403])
    func rejectedCredentialIsKept(status: Int) async throws {
        credentials.save(credential, for: account)
        let profile = ProfileSession(statusCode: status, error: NKError(errorCode: 997))
        let login = NextcloudLoginService(credentials: credentials, profile: { account, credential in
            await profile.request(account, credential)
        })

        #expect(try await restore(using: login) == nil)
        #expect(await profile.accounts == [account])
        #expect(credentials.load(account)?.appPassword == credential.appPassword)
    }

    @Test(arguments: [NSURLErrorNotConnectedToInternet, NSURLErrorCannotConnectToHost, NSURLErrorTimedOut])
    func unavailableServerThrowsOffline(code: Int) async throws {
        credentials.save(credential, for: account)
        let profile = ProfileSession(statusCode: nil, error: NKError(errorCode: code))
        let login = NextcloudLoginService(credentials: credentials, profile: { account, credential in
            await profile.request(account, credential)
        })

        await #expect(throws: CloudError.offline) { try await restore(using: login) }
        #expect(await profile.accounts == [account])
    }

    @Test func gatewayErrorUsesTheCloudClientMapping() async throws {
        credentials.save(credential, for: account)
        let profile = ProfileSession(statusCode: 502, error: NKError(errorCode: 502))
        let login = NextcloudLoginService(credentials: credentials, profile: { account, credential in
            await profile.request(account, credential)
        })

        await #expect(throws: CloudError.server(statusCode: 502)) { try await restore(using: login) }
        #expect(await profile.accounts == [account])
    }

    @Test func restoreFindsTheAccountSavedByLoginFlow() async throws {
        let server = try #require(URL(string: "https://CLOUD.Example/nextcloud/"))
        let flow = LoginFlow(serverURL: server, loginURL: server, pollEndpoint: server, pollToken: "test-token")
        let profile = ProfileSession()
        let loginName = account.loginName
        let login = NextcloudLoginService(
            credentials: credentials,
            poll: { (server.absoluteString, loginName, "test-password", 200, .success) }
        ) { account, credential in
            await profile.request(account, credential)
        }

        #expect(try await login.completeLogin(flow) == account)
        #expect(try await login.restoreSignIn(provider: .nextcloud, serverURL: server, loginName: loginName) == account)
        #expect(await profile.accounts == [account, account])
        #expect(await profile.userIDs == [loginName, credential.userID])
    }

    private func restore(using login: any CloudLoginService) async throws -> CloudAccount? {
        try await login.restoreSignIn(provider: account.provider, serverURL: account.serverURL, loginName: account.loginName)
    }
}

private actor ProfileSession {
    private let statusCode: Int?
    private let error: NKError
    private(set) var accounts: [CloudAccount] = []
    private(set) var userIDs: [String] = []

    init(statusCode: Int? = 200, error: NKError = .success) {
        self.statusCode = statusCode
        self.error = error
    }

    func request(_ account: CloudAccount, _ credential: NextcloudCredential) -> NextcloudLoginService.ProfileResponse {
        accounts.append(account)
        userIDs.append(credential.userID)
        return (error.errorCode == 0 ? "reader" : nil, statusCode, error)
    }
}
