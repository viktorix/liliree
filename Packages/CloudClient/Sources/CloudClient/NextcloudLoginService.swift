import Core
import Foundation
import NextcloudKit

/// Completes Login Flow v2 and verifies credentials already available on this device.
public actor NextcloudLoginService: CloudLoginService {
    typealias StartResponse = (endpoint: URL, login: URL, token: String)
    typealias PollResponse = (server: String?, loginName: String?, appPassword: String?, statusCode: Int?, error: NKError)
    typealias ProfileResponse = (userID: String?, statusCode: Int?, error: NKError)
    typealias RevokeResponse = (statusCode: Int?, error: NKError)

    private let kit = NextcloudSupport.makeKit()
    private let credentials: any NextcloudCredentialStore
    private let startOverride: (@Sendable (String, NKRequestOptions) async throws -> StartResponse)?
    private let pollOverride: (@Sendable (String, URL, NKRequestOptions) async throws -> PollResponse)?
    private let revokeOverride: (@Sendable (CloudAccount, NextcloudCredential) async throws -> RevokeResponse)?
    private let profileOverride: (@Sendable (CloudAccount, NextcloudCredential) async throws -> ProfileResponse)?

    public init() {
        self.init(credentials: NextcloudKeychain())
    }

    init(
        credentials: any NextcloudCredentialStore,
        start: (@Sendable (String, NKRequestOptions) async throws -> StartResponse)? = nil,
        poll: (@Sendable (String, URL, NKRequestOptions) async throws -> PollResponse)? = nil,
        revoke: (@Sendable (CloudAccount, NextcloudCredential) async throws -> RevokeResponse)? = nil,
        profile: (@Sendable (CloudAccount, NextcloudCredential) async throws -> ProfileResponse)? = nil
    ) {
        self.credentials = credentials
        startOverride = start
        pollOverride = poll
        revokeOverride = revoke
        profileOverride = profile
    }

    public func beginLogin(serverURL: URL) async throws -> LoginFlow {
        let server = try NextcloudSupport.normalizeServer(serverURL)
        let result: StartResponse
        do {
            result = try await startLogin(server: server)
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
            let result = try await pollLogin(token: token, endpoint: flow.pollEndpoint)
            try Task.checkCancellation()
            // Nextcloud returns 404 until the user grants access.
            if result.statusCode == 404 {
                try await clock.sleep(until: min(deadline, clock.now.advanced(by: .seconds(2))))
                continue
            }
            try NextcloudSupport.check(result.error)
            guard let server = result.server.flatMap({ URL(string: $0) }),
                  let loginName = result.loginName, !loginName.isEmpty,
                  let password = result.appPassword, !password.isEmpty else {
                throw CloudError.server(statusCode: 200)
            }
            let account = try Self.nextcloudAccount(serverURL: server, loginName: loginName)
            try await saveCredential(password, for: account)
            return account
        }
        throw CloudError.server(statusCode: 408)
    }

    public func restoreSignIn(provider: BookSource.Provider, serverURL: URL, loginName: String) async throws -> CloudAccount? {
        guard provider == .nextcloud, !loginName.isEmpty else { return nil }
        try Task.checkCancellation()
        let account = try Self.nextcloudAccount(serverURL: serverURL, loginName: loginName)
        guard let credential = try credentials.loadDeviceOnly(account) else { return nil }

        let profile = try await userProfile(for: account, credential: credential)
        try Task.checkCancellation()
        let status = profile.statusCode ?? profile.error.errorCode
        if status == 401 || status == 403 { return nil }
        if (200..<300).contains(status), [401, 403].contains(profile.error.errorCode) { return nil }
        // NextcloudKit also classifies HTTP 502 as unreachable. Preserve HTTP server errors.
        if NextcloudSupport.isUnreachable(profile.error, httpStatus: profile.statusCode) {
            throw CloudError.offline
        }
        try NextcloudSupport.check(profile.error)
        guard let userID = profile.userID, DAVPath.isValidComponent(userID) else {
            throw CloudError.server(statusCode: profile.statusCode ?? 200)
        }
        return account
    }

    public func signOut(_ account: CloudAccount) async throws {
        guard account.provider == .nextcloud else { throw CloudError.unauthorized }
        let account = try Self.nextcloudAccount(serverURL: account.serverURL, loginName: account.loginName)

        let revokeError: (any Error)?
        do {
            guard let credential = try credentials.load(account) else { return }
            let response = try await revokeAppPassword(for: account, credential: credential)
            try Self.checkRevocation(response)
            revokeError = nil
        } catch {
            revokeError = error
        }
        try credentials.remove(account)
        if let revokeError { throw revokeError }
    }

    private static func nextcloudAccount(serverURL: URL, loginName: String) throws -> CloudAccount {
        CloudAccount(provider: .nextcloud, serverURL: try NextcloudSupport.normalizeServer(serverURL), loginName: loginName)
    }

    private func startLogin(server: URL) async throws -> StartResponse {
        let options = NKRequestOptions(customUserAgent: await NextcloudSupport.loginUserAgent)
        let serverURL = NextcloudSupport.sdkBaseURL(server)
        if let startOverride { return try await startOverride(serverURL, options) }
        return try await nextcloudRequest { [kit] task in
            try await kit.getLoginFlowV2(serverUrl: serverURL, options: options, taskHandler: task)
        }
    }

    private func pollLogin(token: String, endpoint: URL) async throws -> PollResponse {
        let options = NKRequestOptions(customUserAgent: await NextcloudSupport.loginUserAgent)
        if let pollOverride { return try await pollOverride(token, endpoint, options) }
        return try await nextcloudRequest { [kit] task in
            let result = await kit.getLoginFlowV2PollAsync(
                token: token,
                endpoint: endpoint.absoluteString,
                options: options,
                taskHandler: task
            )
            return (result.server, result.loginName, result.appPassword, result.responseData?.response?.statusCode, result.error)
        }
    }

    private func revokeAppPassword(for account: CloudAccount, credential: NextcloudCredential) async throws -> RevokeResponse {
        if let revokeOverride { return try await revokeOverride(account, credential) }
        let id = UUID().uuidString
        NextcloudSupport.installSession(in: kit, id: id, account: account, credential: credential)
        defer { kit.nkCommonInstance.nksessions.remove(account: id) }
        return try await nextcloudRequest { [kit] task in
            let result = await kit.deleteAppPasswordAsync(
                serverUrl: NextcloudSupport.sdkBaseURL(account.serverURL),
                username: account.loginName,
                password: credential.appPassword,
                userAgent: NextcloudSupport.userAgent,
                account: id,
                taskHandler: task
            )
            return (result.responseData?.response?.statusCode, result.error)
        }
    }

    private static func checkRevocation(_ response: RevokeResponse) throws {
        let status = response.statusCode ?? response.error.errorCode
        if status == 401 || status == 403 { return }
        if NextcloudSupport.isUnreachable(response.error, httpStatus: response.statusCode) {
            throw CloudError.offline
        }
        try NextcloudSupport.check(response.error)
    }

    private func saveCredential(_ appPassword: String, for account: CloudAccount) async throws {
        // A user may sign in with an email address or alias. WebDAV uses the actual user ID.
        let credential = NextcloudCredential(userID: account.loginName, appPassword: appPassword)
        let profile = try await userProfile(for: account, credential: credential)
        try NextcloudSupport.check(profile.error)
        guard let userID = profile.userID, DAVPath.isValidComponent(userID) else {
            throw CloudError.server(statusCode: 200)
        }
        try credentials.save(NextcloudCredential(userID: userID, appPassword: appPassword), for: account)
    }

    private func userProfile(for account: CloudAccount, credential: NextcloudCredential) async throws -> ProfileResponse {
        if let profileOverride { return try await profileOverride(account, credential) }
        let id = UUID().uuidString
        NextcloudSupport.installSession(in: kit, id: id, account: account, credential: credential)
        defer { kit.nkCommonInstance.nksessions.remove(account: id) }
        return try await nextcloudRequest { [kit] task in
            await withCheckedContinuation { continuation in
                kit.getUserProfile(account: id, taskHandler: task) { _, profile, response, error in
                    continuation.resume(returning: (profile?.userId, response?.response?.statusCode, error))
                }
            }
        }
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
