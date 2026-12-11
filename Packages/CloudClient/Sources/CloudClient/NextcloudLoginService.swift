import Core
import Foundation
import NextcloudKit

/// Completes Login Flow v2 and verifies credentials already available on this device.
public actor NextcloudLoginService: CloudLoginService {
    typealias PollResponse = (server: String?, loginName: String?, appPassword: String?, statusCode: Int?, error: NKError)
    typealias ProfileResponse = (userID: String?, statusCode: Int?, error: NKError)

    private let kit = NextcloudSupport.makeKit()
    private let credentials: any NextcloudCredentialStore
    private let pollOverride: (@Sendable () async throws -> PollResponse)?
    private let profileOverride: (@Sendable (CloudAccount, NextcloudCredential) async throws -> ProfileResponse)?

    public init() {
        self.init(credentials: NextcloudKeychain())
    }

    init(
        credentials: any NextcloudCredentialStore,
        poll: (@Sendable () async throws -> PollResponse)? = nil,
        profile: (@Sendable (CloudAccount, NextcloudCredential) async throws -> ProfileResponse)? = nil
    ) {
        self.credentials = credentials
        pollOverride = poll
        profileOverride = profile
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
        guard let credential = try credentials.load(account) else { return nil }

        let profile = try await userProfile(for: account, credential: credential)
        try Task.checkCancellation()
        let status = profile.statusCode ?? profile.error.errorCode
        if status == 401 || status == 403 { return nil }
        if (200..<300).contains(status), [401, 403].contains(profile.error.errorCode) { return nil }
        // NextcloudKit also classifies HTTP 502 as unreachable. Preserve HTTP server errors.
        if profile.statusCode == nil, profile.error.kind == .serverUnreachable || status == NSURLErrorTimedOut {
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
        try credentials.remove(account)
    }

    private static func nextcloudAccount(serverURL: URL, loginName: String) throws -> CloudAccount {
        CloudAccount(provider: .nextcloud, serverURL: try NextcloudSupport.normalizeServer(serverURL), loginName: loginName)
    }

    private func pollLogin(token: String, endpoint: URL) async throws -> PollResponse {
        if let pollOverride { return try await pollOverride() }
        return try await nextcloudRequest { [kit] task in
            let result = await kit.getLoginFlowV2PollAsync(
                token: token,
                endpoint: endpoint.absoluteString,
                options: NKRequestOptions(customUserAgent: NextcloudSupport.userAgent),
                taskHandler: task
            )
            return (result.server, result.loginName, result.appPassword, result.responseData?.response?.statusCode, result.error)
        }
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
