import Core
import CoreMocks
import Foundation
import Testing

@Suite struct RestoreSignInTests {
    private let account = CloudAccount(
        provider: .nextcloud,
        serverURL: URL(string: "https://cloud.example.com/nextcloud")!,
        loginName: "test-reader"
    )

    @Test func legacyConformerReturnsNil() async throws {
        let login: any CloudLoginService = LegacyLoginService()
        #expect(try await login.restoreSignIn(provider: account.provider, serverURL: account.serverURL, loginName: account.loginName) == nil)
    }

    @Test func mockReturnsConfiguredAccount() async throws {
        var restored = account
        restored.serverURL = URL(string: "https://cloud.example.com/nextcloud/")!
        let mock = MockCloudLoginService(restoreSignInResult: .success(restored))
        let login: any CloudLoginService = mock
        #expect(try await login.restoreSignIn(provider: account.provider, serverURL: account.serverURL, loginName: account.loginName) == restored)
        #expect(await mock.restoreSignInCalls == [account])
    }

    @Test func mockReturnsNilByDefault() async throws {
        let mock = MockCloudLoginService()
        let login: any CloudLoginService = mock
        #expect(try await login.restoreSignIn(provider: account.provider, serverURL: account.serverURL, loginName: account.loginName) == nil)
        #expect(await mock.restoreSignInCalls == [account])
    }

    @Test func mockCanBeOffline() async throws {
        let mock = MockCloudLoginService(restoreSignInResult: .failure(.offline))
        let login: any CloudLoginService = mock
        await #expect(throws: CloudError.offline) {
            try await login.restoreSignIn(provider: account.provider, serverURL: account.serverURL, loginName: account.loginName)
        }
        #expect(await mock.restoreSignInCalls == [account])
    }
}

private struct LegacyLoginService: CloudLoginService {
    func beginLogin(serverURL: URL) async throws -> LoginFlow { throw CloudError.invalidServerURL }
    func completeLogin(_ flow: LoginFlow) async throws -> CloudAccount { throw CloudError.invalidServerURL }
    func signOut(_ account: CloudAccount) async throws {}
}
