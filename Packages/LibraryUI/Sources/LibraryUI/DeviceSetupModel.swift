import Core
import Foundation
import Observation

@MainActor
@Observable
public final class DeviceSetupModel {
    public enum State {
        case idle
        case connecting(server: String)
        case confirmFolder(String)
        case confirmAccount(current: CloudAccount, next: CloudAccount)
        case signIn(SignInModel)
        case message(Message)
        case finished
    }

    public enum Message: Equatable {
        case update
        case unreadable
        case offline
        case alreadySetUp
        case differentLogin(actual: String, expected: String)
        case error(String)

        var text: String {
            switch self {
            case .update:
                String(localized: "Update Liliree to use this setup code.", bundle: .module)
            case .unreadable:
                String(localized: "This setup code can't be read.", bundle: .module)
            case .offline:
                String(localized: "You're offline. Connect to the internet and scan the code again.", bundle: .module)
            case .alreadySetUp:
                String(localized: "This device is already set up.", bundle: .module)
            case let .differentLogin(actual, expected):
                String(localized: "You signed in as \(actual), not \(expected). Using the default sync folder.", bundle: .module)
            case let .error(message):
                message
            }
        }
    }

    public private(set) var state: State = .idle
    @ObservationIgnored private var superseded = false
    @ObservationIgnored private var payload: DeviceSetupPayload?
    @ObservationIgnored private let login: any CloudLoginService
    @ObservationIgnored private let accounts: AccountStore
    @ObservationIgnored private let sync: SyncController
    @ObservationIgnored private let browser: SignInModel.Browser

    public init(
        login: any CloudLoginService,
        accounts: AccountStore,
        sync: SyncController,
        browser: @escaping SignInModel.Browser = WebLoginSession.present
    ) {
        self.login = login
        self.accounts = accounts
        self.sync = sync
        self.browser = browser
    }

    var isRunning: Bool {
        switch state {
        case .connecting: true
        case let .signIn(model): model.startsAutomatically || model.phase != .idle
        default: false
        }
    }

    // A button action or view task from the previous sheet may still be scheduled.
    func supersede() { superseded = true }

    public func receive(_ url: URL) async {
        guard !superseded, case .idle = state else { return }
        let payload: DeviceSetupPayload
        do {
            payload = try DeviceSetupLink.decode(url)
            guard payload.provider == .nextcloud else {
                state = .message(.unreadable)
                return
            }
        } catch SyncSchemaError.newerSetupSchema {
            state = .message(.update)
            return
        } catch {
            state = .message(.unreadable)
            return
        }
        self.payload = payload
        if let current = accounts.account {
            let next = CloudAccount(provider: payload.provider, serverURL: payload.serverURL, loginName: payload.loginName)
            if current.provider == next.provider,
               current.loginName.utf8.elementsEqual(next.loginName.utf8),
               Self.matchesServer(current.serverURL, next.serverURL) {
                state = sync.savedConfiguration(for: current).folderPath == payload.syncFolderPath
                    ? .message(.alreadySetUp) : .confirmFolder(payload.syncFolderPath)
            } else {
                state = .confirmAccount(current: current, next: next)
            }
        } else {
            await restore(payload)
        }
    }

    public func confirm(library: LibraryStore) async {
        guard !superseded, let payload else { return }
        switch state {
        case .confirmFolder:
            state = .connecting(server: payload.serverURL.absoluteString)
            do {
                try await sync.changeSyncFolder(to: payload.syncFolderPath, libraryFolders: library.folders)
                state = .finished
            } catch {
                show(error)
            }
        case .confirmAccount:
            state = .connecting(server: payload.serverURL.absoluteString)
            await accounts.signOut(using: login, sync: sync, library: library)
            await restore(payload)
        default:
            break
        }
    }

    private func restore(_ payload: DeviceSetupPayload) async {
        state = .connecting(server: payload.serverURL.absoluteString)
        do {
            let account = try await login.restoreSignIn(
                provider: payload.provider, serverURL: payload.serverURL, loginName: payload.loginName
            )
            try Task.checkCancellation()
            if let account {
                try signIn(account, configuration: SyncConfiguration(folderPath: payload.syncFolderPath))
                state = .finished
            } else {
                let model = SignInModel(login: login, browser: browser)
                model.prefillForAutomaticSignIn(payload.serverURL)
                state = .signIn(model)
            }
        } catch {
            show(error)
        }
    }

    public func completedLogin(_ account: CloudAccount) {
        guard !superseded, let payload, case let .signIn(model) = state else { return }
        let matchesLogin = account.loginName.utf8.elementsEqual(payload.loginName.utf8)
        let matchesServer = account.provider == payload.provider
            && SignInModel.serverURL(from: model.serverAddress).map { Self.matchesServer($0, payload.serverURL) } == true
        do {
            if !matchesServer {
                accounts.signedIn(account)
                state = .finished
            } else if matchesLogin {
                try signIn(account, configuration: SyncConfiguration(folderPath: payload.syncFolderPath))
                state = .finished
            } else {
                try signIn(account, configuration: SyncConfiguration())
                state = .message(.differentLogin(actual: account.loginName, expected: payload.loginName))
            }
        } catch {
            show(error)
        }
    }

    private func signIn(_ account: CloudAccount, configuration: SyncConfiguration) throws {
        do {
            try sync.saveConfigurationBeforeSignIn(configuration, for: account)
        } catch {
            throw ConfigurationSaveError()
        }
        accounts.signedIn(account)
    }

    private func show(_ error: any Error) {
        switch error {
        case is CancellationError: state = .finished
        case CloudError.offline: state = .message(.offline)
        case let error as ConfigurationSaveError: state = .message(.error(error.message))
        default: state = .message(.error(SignInModel.message(for: error)))
        }
    }

    private struct ConfigurationSaveError: Error {
        var message: String {
            String(localized: "Couldn't save the sync folder on this device. Try scanning the code again.", bundle: .module)
        }
    }

    private static func matchesServer(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let normalized = normalizedServer(lhs) else { return false }
        return normalized == normalizedServer(rhs)
    }

    // Keep this in step with NextcloudSupport.normalizeServer, used to build the Keychain account key.
    private static func normalizedServer(_ url: URL) -> String? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return nil }
        components.scheme = "https"
        components.host = host.lowercased()
        if components.port == 443 { components.port = nil }
        while components.percentEncodedPath.hasSuffix("/") {
            components.percentEncodedPath.removeLast()
        }
        return components.url?.absoluteString
    }
}
