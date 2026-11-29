import Core
import Foundation
import NextcloudKit

/// Supplies the browser URL and completes Login Flow v2 after the app presents it.
public actor NextcloudLoginService: CloudLoginService {
    private let kit = NextcloudSupport.makeKit()
    private let credentials: any NextcloudCredentialStore

    public init() {
        self.init(credentials: NextcloudKeychain())
    }

    init(credentials: any NextcloudCredentialStore) {
        self.credentials = credentials
    }

    public func beginLogin(serverURL: URL) async throws -> LoginFlow {
        let server = try NextcloudSupport.normalizeServer(serverURL)
        let result: (endpoint: URL, login: URL, token: String)
        do {
            result = try await nextcloudRequest { [kit] task in
                try await kit.getLoginFlowV2(
                    serverUrl: NextcloudSupport.sdkBaseURL(server),
                    options: NKRequestOptions(customUserAgent: NextcloudSupport.userAgent),
                    taskHandler: task
                )
            }
        } catch let error as NKError {
            try NextcloudSupport.check(error)
            throw CloudError.server(statusCode: error.errorCode)
        }

        try Task.checkCancellation()
        _ = try NextcloudSupport.normalizeServer(result.endpoint)
        try Self.validateBrowserURL(result.login)
        return LoginFlow(serverURL: server, loginURL: result.login, pollEndpoint: result.endpoint, pollToken: result.token)
    }

    public func completeLogin(_ flow: LoginFlow) async throws -> CloudAccount {
        _ = try NextcloudSupport.normalizeServer(flow.pollEndpoint)
        guard !flow.pollToken.isEmpty,
              let token = flow.pollToken.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
            throw CloudError.invalidServerURL
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(20 * 60))

        while clock.now < deadline {
            let result = try await nextcloudRequest { [kit] task in
                await kit.getLoginFlowV2PollAsync(
                    token: token,
                    endpoint: flow.pollEndpoint.absoluteString,
                    options: NKRequestOptions(customUserAgent: NextcloudSupport.userAgent),
                    taskHandler: task
                )
            }
            try Task.checkCancellation()
            // Nextcloud returns 404 until the user grants access.
            if result.responseData?.response?.statusCode == 404 {
                try await clock.sleep(until: min(deadline, clock.now.advanced(by: .seconds(2))))
                continue
            }
            try NextcloudSupport.check(result.error)
            guard let server = result.server.flatMap({ URL(string: $0) }),
                  let loginName = result.loginName, !loginName.isEmpty,
                  let password = result.appPassword, !password.isEmpty else {
                throw CloudError.server(statusCode: 200)
            }
            let account = CloudAccount(provider: .nextcloud, serverURL: try NextcloudSupport.normalizeServer(server), loginName: loginName)
            try await saveCredential(password, for: account)
            return account
        }
        throw CloudError.server(statusCode: 408)
    }

    public func signOut(_ account: CloudAccount) async throws {
        guard account.provider == .nextcloud else { throw CloudError.unauthorized }
        let server = try NextcloudSupport.normalizeServer(account.serverURL)
        let account = CloudAccount(provider: .nextcloud, serverURL: server, loginName: account.loginName)
        try credentials.remove(account)
    }

    private func saveCredential(_ appPassword: String, for account: CloudAccount) async throws {
        // A user may sign in with an email address or alias. WebDAV uses the actual user ID.
        let id = UUID().uuidString
        NextcloudSupport.installSession(
            in: kit, id: id, account: account,
            credential: NextcloudCredential(userID: account.loginName, appPassword: appPassword)
        )
        defer { kit.nkCommonInstance.nksessions.remove(account: id) }
        let profile: (userID: String?, error: NKError) = try await nextcloudRequest { [kit] task in
            await withCheckedContinuation { continuation in
                kit.getUserProfile(account: id, taskHandler: task) { _, profile, _, error in
                    continuation.resume(returning: (profile?.userId, error))
                }
            }
        }
        try NextcloudSupport.check(profile.error)
        guard let userID = profile.userID, DAVPath.isValidComponent(userID) else {
            throw CloudError.server(statusCode: 200)
        }
        try credentials.save(NextcloudCredential(userID: userID, appPassword: appPassword), for: account)
    }

    private static func validateBrowserURL(_ url: URL) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else {
            throw CloudError.invalidServerURL
        }
    }
}
