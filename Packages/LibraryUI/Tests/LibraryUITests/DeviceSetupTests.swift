import Core
import CoreMocks
import Foundation
import Synchronization
import Testing
@testable import LibraryUI

private let account = CloudAccount(provider: .nextcloud, serverURL: URL(string: "https://cloud.example")!, loginName: "reader")
private let other = CloudAccount(provider: .nextcloud, serverURL: URL(string: "https://books.example")!, loginName: "bookworm")
private let writer = CloudAccount(provider: .nextcloud, serverURL: account.serverURL, loginName: "writer")
private let folder = "/Reading/.liliree"

private func setupURL(for account: CloudAccount = account, folder: String = folder) throws -> URL {
    try DeviceSetupLink.encode(DeviceSetupPayload(account: account, configuration: SyncConfiguration(folderPath: folder)))
}

private struct RawLink {
    static func url(_ json: String) -> URL {
        let encoded = Data(json.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return URL(string: "liliree://setup?v=1&d=\(encoded)")!
    }
}

struct DeviceSetupLinkTests {
    @Test func roundTripWithUnpaddedBase64URL() throws {
        let payload = try DeviceSetupPayload(
            account: account, configuration: SyncConfiguration(folderPath: "/Bibliothèque/📚/.liliree")
        )
        let url = try DeviceSetupLink.encode(payload)
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(items.map(\.name) == ["v", "d"])
        #expect(items.first?.value == "1")
        let data = try #require(items.last?.value)
        #expect(!data.contains("="))
        #expect(!data.contains("+"))
        #expect(!data.contains("/"))
        #expect(data.count % 4 != 0)
        #expect(try DeviceSetupLink.decode(url) == payload)
    }

    @Test(arguments: [
        "https://setup?v=1&d=e30", "liliree://other?v=1&d=e30", "liliree://setup?v=1",
        "liliree://setup?v=1&d=bad%2Fcode", "liliree://setup?v=1&d=e%3D",
        "liliree://setup?v=1&d=a", "liliree://setup?v=1&d=e30&d=e30"
    ])
    func invalidLinks(_ address: String) {
        #expect(throws: (any Error).self) { try DeviceSetupLink.decode(URL(string: address)!) }
    }

    @Test func malformedJSON() {
        #expect(throws: (any Error).self) { try DeviceSetupLink.decode(RawLink.url("{")) }
    }

    @Test func newerVersions() {
        let newer = SyncSchemaError.newerSetupSchema(found: 2, supported: 1)
        #expect(throws: newer) { try DeviceSetupLink.decode(URL(string: "liliree://setup?v=2&d=e30")!) }
        #expect(throws: newer) { try DeviceSetupLink.decode(RawLink.url(#"{"schemaVersion":2}"#)) }
    }

    @Test(arguments: [
        "https://reader:secret@cloud.example", "https://reader@cloud.example",
        "https://cloud.example?token=example", "https://cloud.example#token", "http://cloud.example"
    ])
    func serverMustBeShareable(_ address: String) {
        let unsafe = CloudAccount(provider: .nextcloud, serverURL: URL(string: address)!, loginName: account.loginName)
        #expect(throws: CloudError.invalidServerURL) { try DeviceSetupPayload(account: unsafe) }
        let json = #"{"provider":"nextcloud","serverURL":"\#(address)","loginName":"reader"}"#
        #expect(throws: CloudError.invalidServerURL) { try DeviceSetupLink.decode(RawLink.url(json)) }
    }
}

@MainActor
struct DeviceSetupModelTests {
    @Test func restoresWithoutLoginAndSavesBeforeCreatingTheEngine() async throws {
        let fixture = Fixture(restoring: .success(account))
        // Typography is local even when an old configuration for this account already exists.
        try fixture.directory.save(SyncConfiguration(syncTypography: true), for: account)
        await fixture.model.receive(try setupURL())
        #expect(fixture.accounts.account == account)
        #expect(AccountStore(directory: fixture.libraryDirectory).account == account)
        guard case .finished = fixture.model.state else { Issue.record("Expected setup to finish"); return }

        // This is the same account-change entry point the app calls when AccountStore publishes.
        await fixture.sync.setAccount(fixture.accounts.account, books: [])
        let expected = try SyncConfiguration(folderPath: folder)
        #expect(fixture.starts.values.withLock { $0 } == [EngineStart(input: expected, saved: expected)])
        #expect(await fixture.login.events == [.restore(account)])
    }

    @Test func missingPasswordStartsLoginWithTheServerPrefilled() async throws {
        let fixture = Fixture()
        let router = DeviceSetupRouter()
        let url = try setupURL()
        router.receive(url) { fixture.model }
        await fixture.model.receive(url)
        guard case let .signIn(signIn) = fixture.model.state else { Issue.record("Expected Login Flow"); return }
        #expect(signIn.serverAddress == account.serverURL.absoluteString)
        #expect(signIn.startsAutomatically)
        router.receive(try setupURL(for: writer)) { fixture.makeModel() }
        expectSetup(router, url: url, model: fixture.model)
        let approved = try #require(await signIn.signIn(automatically: true))
        #expect(await signIn.signIn(automatically: true) == nil)
        fixture.model.completedLogin(approved)
        #expect(fixture.accounts.account == account)
        #expect(fixture.directory.configuration(for: account).folderPath == folder)
        #expect(await fixture.login.events == [.restore(account), .login(account.serverURL)])
    }

    @Test func offlineLeavesAccountAndConfigurationAlone() async throws {
        let fixture = Fixture(restoring: .failure(.offline))
        await fixture.model.receive(try setupURL())
        #expect(message(in: fixture.model) == .offline)
        #expect(message(in: fixture.model)?.text == "You're offline. Connect to the internet and scan the code again.")
        #expect(fixture.accounts.account == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.configurationFile(account: account).path))
        #expect(fixture.starts.values.withLock { $0 }.isEmpty)
        #expect(await fixture.login.events == [.restore(account)])
    }

    @Test(arguments: [
        (CloudError.server(statusCode: 500), "The server had a problem. Try again later."),
        (CloudError.unauthorized, "The server didn't accept the sign-in. Try again.")
    ])
    func restoreFailureLeavesAccountAndConfigurationAlone(_ error: CloudError, _ text: String) async throws {
        let fixture = Fixture(restoring: .failure(error))
        await fixture.model.receive(try setupURL())
        #expect(message(in: fixture.model) == .error(text))
        #expect(fixture.accounts.account == nil)
        #expect(AccountStore(directory: fixture.libraryDirectory).account == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.configurationFile(account: account).path))
        #expect(fixture.starts.values.withLock { $0 }.isEmpty)
        #expect(await fixture.login.events == [.restore(account)])
    }

    @Test(arguments: [
        "HTTPS://cloud.example/nextcloud", "https://CLOUD.EXAMPLE/nextcloud",
        "https://cloud.example/nextcloud//", "https://cloud.example:443/nextcloud"
    ])
    func equivalentServerAddressesUseTheCurrentAccount(_ address: String) async throws {
        let fixture = Fixture()
        var current = account
        current.serverURL = URL(string: "https://cloud.example/nextcloud")!
        fixture.accounts.signedIn(current)
        var incoming = current
        incoming.serverURL = URL(string: address)!
        await fixture.model.receive(try setupURL(for: incoming))
        guard case let .confirmFolder(proposed) = fixture.model.state else {
            Issue.record("Expected folder confirmation")
            return
        }
        #expect(proposed == folder)
        #expect(await fixture.login.events.isEmpty)
    }

    @Test(arguments: [
        ("https://cloud.example/other", "reader"),
        ("https://cloud.example:8443/nextcloud", "reader"),
        ("https://cloud.example/nextcloud", "Reader"),
        ("https://cloud.example/nextcloud", "writer")
    ])
    func differentServerOrLoginRequiresAccountConfirmation(_ address: String, _ loginName: String) async throws {
        let fixture = Fixture()
        var current = account
        current.serverURL = URL(string: "https://cloud.example/nextcloud")!
        fixture.accounts.signedIn(current)
        let incoming = CloudAccount(provider: .nextcloud, serverURL: URL(string: address)!, loginName: loginName)
        await fixture.model.receive(try setupURL(for: incoming))
        guard case let .confirmAccount(from, to) = fixture.model.state else {
            Issue.record("Expected account confirmation")
            return
        }
        #expect(from == current)
        #expect(to == incoming)
        #expect(from.setupAccountLabel == "reader on cloud.example/nextcloud")
        #expect(to.setupAccountLabel == "\(loginName) on \(address.dropFirst("https://".count))")
        #expect(await fixture.login.events.isEmpty)
    }

    @Test func sameAccountAndFolderDoesNothing() async throws {
        let fixture = Fixture()
        fixture.accounts.signedIn(account)
        let configured = try SyncConfiguration(folderPath: folder, syncTypography: true)
        try fixture.directory.save(configured, for: account)
        await fixture.model.receive(try setupURL())
        #expect(message(in: fixture.model) == .alreadySetUp)
        #expect(fixture.accounts.account == account)
        #expect(fixture.directory.configuration(for: account) == configured)
        #expect(await fixture.login.events.isEmpty)
    }

    @Test func sameAccountRequiresConfirmationBeforeChangingFolder() async throws {
        let fixture = Fixture()
        fixture.accounts.signedIn(account)
        try fixture.directory.save(SyncConfiguration(syncTypography: true), for: account)
        await fixture.sync.setAccount(account, books: [])
        await fixture.model.receive(try setupURL())
        guard case let .confirmFolder(proposed) = fixture.model.state else { Issue.record("Expected folder confirmation"); return }
        #expect(proposed == folder)
        #expect(fixture.sync.configuration?.folderPath == SyncConfiguration.defaultFolderPath)
        await fixture.model.confirm(library: fixture.library)
        #expect(fixture.sync.configuration == (try SyncConfiguration(folderPath: folder, syncTypography: true)))
        #expect(fixture.accounts.account == account)
        #expect(await fixture.login.events.isEmpty)
    }

    @Test(arguments: [nil, CloudError.offline])
    func differentAccountSignsOutBeforeRestoring(revokeError: CloudError?) async throws {
        let fixture = Fixture(restoring: .success(account), revokeError: revokeError)
        fixture.accounts.signedIn(other)
        await fixture.sync.setAccount(other, books: [])
        await fixture.library.addFolder("/Books")
        await fixture.model.receive(try setupURL())
        guard case let .confirmAccount(current, next) = fixture.model.state else { Issue.record("Expected account confirmation"); return }
        #expect(current == other)
        #expect(next == account)
        #expect(fixture.accounts.account == other)
        #expect(!fixture.library.folders.isEmpty)
        #expect(await fixture.login.events.isEmpty)
        await fixture.model.confirm(library: fixture.library)
        #expect(await fixture.login.events == [.signOut(other), .restore(account)])
        #expect(fixture.library.folders.isEmpty)
        #expect(fixture.accounts.account == account)
        #expect(fixture.accounts.failedRevocationHost == (revokeError == nil ? nil : "books.example"))
        #expect(fixture.directory.configuration(for: account).folderPath == folder)
    }

    @Test func differentLoginKeepsTheAccountAndUsesTheDefaultFolder() async throws {
        let fixture = Fixture()
        var codeAccount = account
        codeAccount.loginName = other.loginName
        await fixture.model.receive(try setupURL(for: codeAccount))
        guard case let .signIn(signIn) = fixture.model.state else { Issue.record("Expected Login Flow"); return }
        fixture.model.completedLogin(try #require(await signIn.signIn(automatically: true)))
        #expect(fixture.accounts.account == account)
        #expect(fixture.directory.configuration(for: account) == SyncConfiguration())
        #expect(message(in: fixture.model) == .differentLogin(actual: "reader", expected: "bookworm"))
    }

    @Test func decodingErrorsHaveDistinctMessages() async {
        let unreadable = Fixture()
        await unreadable.model.receive(URL(string: "liliree://setup?v=1")!)
        #expect(message(in: unreadable.model) == .unreadable)
        let newer = Fixture()
        await newer.model.receive(URL(string: "liliree://setup?v=2")!)
        #expect(message(in: newer.model) == .update)
        #expect(await unreadable.login.events.isEmpty)
        #expect(await newer.login.events.isEmpty)
    }

    @Test func replacesAFlowShowingItsResult() async throws {
        let fixture = Fixture()
        fixture.accounts.signedIn(account)
        try fixture.directory.save(SyncConfiguration(folderPath: folder), for: account)
        let router = DeviceSetupRouter()
        let original = try setupURL()
        router.receive(original) { fixture.model }
        await fixture.model.receive(original)
        #expect(message(in: fixture.model) == .alreadySetUp)

        let replacement = fixture.makeModel()
        let newFolder = "/Books/.liliree"
        let incoming = try setupURL(folder: newFolder)
        router.receive(incoming) { replacement }
        expectSetup(router, url: incoming, model: replacement)
        await replacement.receive(incoming)
        guard case let .confirmFolder(proposed) = replacement.state else {
            Issue.record("Expected folder confirmation")
            return
        }
        #expect(proposed == newFolder)
    }

    @Test func replacesAFlowWaitingForAnAnswer() async throws {
        let fixture = Fixture()
        fixture.accounts.signedIn(account)
        let router = DeviceSetupRouter()
        let original = try setupURL(for: writer)
        router.receive(original) { fixture.model }
        await fixture.model.receive(original)
        guard case .confirmAccount = fixture.model.state else {
            Issue.record("Expected account confirmation")
            return
        }

        let replacement = fixture.makeModel()
        let incoming = try setupURL()
        router.receive(incoming) { replacement }
        expectSetup(router, url: incoming, model: replacement)
        // A confirmation action already scheduled by the old view has no effect.
        await fixture.model.confirm(library: fixture.library)
        await replacement.receive(incoming)
        guard case .confirmFolder = replacement.state else {
            Issue.record("Expected folder confirmation")
            return
        }
        #expect(fixture.accounts.account == account)
        #expect(await fixture.login.events.isEmpty)
    }

    @Test func ignoresALinkDuringRestoreAndAcceptsOneAfterItFinishes() async throws {
        let started = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let fixture = Fixture(restoring: .success(account)) {
            started.continuation.finish()
            for await _ in resume.stream { break }
        }
        let router = DeviceSetupRouter()
        let original = try setupURL()
        router.receive(original) { fixture.model }
        let restore = Task { await fixture.model.receive(original) }
        for await _ in started.stream {}
        let replacement = fixture.makeModel()
        let incoming = try setupURL(for: writer)
        router.receive(incoming) { replacement }
        resume.continuation.finish()
        await restore.value

        expectSetup(router, url: original, model: fixture.model)
        guard case .finished = fixture.model.state else {
            Issue.record("Expected restore to finish")
            return
        }
        #expect(fixture.accounts.account == account)
        #expect(fixture.directory.configuration(for: account).folderPath == folder)
        #expect(await fixture.login.events == [.restore(account)])
        router.relinkDidDismiss { replacement }
        expectSetup(router, url: original, model: fixture.model)
        router.receive(incoming) { replacement }
        expectSetup(router, url: incoming, model: replacement)
    }

    @Test func queuesTheLatestLinkUntilRelinkDismisses() throws {
        let fixture = Fixture()
        let router = DeviceSetupRouter()
        let original = try setupURL()
        let incoming = try setupURL(for: writer)
        var dismissed = false
        router.receive(original, dismissRelink: { dismissed = true }) { fixture.model }
        #expect(dismissed)
        #expect(router.sheet == nil)
        router.receive(incoming) { fixture.model }
        #expect(router.sheet == nil)
        router.relinkDidDismiss { fixture.model }
        expectSetup(router, url: incoming, model: fixture.model)
    }

    @Test func scannerReturnsToItsPreviousSheet() {
        let fixture = Fixture()
        let router = DeviceSetupRouter()
        let signIn = SignInModel(login: fixture.login)
        router.showSignIn(signIn)
        router.showScanner()
        router.closeScanner()
        guard case let .signIn(returned) = router.sheet else {
            Issue.record("Expected to return to Sign In")
            return
        }
        #expect(returned === signIn)
        router.dismiss()
        router.showScanner()
        router.closeScanner(fallback: signIn)
        guard case .signIn = router.sheet else {
            Issue.record("Expected the manual sign-in fallback")
            return
        }
        router.dismiss()
        router.showScanner()
        router.closeScanner()
        #expect(router.sheet == nil)
    }

    @Test func linksReplaceSettingsSignInAndScanner() throws {
        let fixture = Fixture()
        let router = DeviceSetupRouter()
        let url = try setupURL()
        router.showSettings()
        router.receive(url) { fixture.model }
        expectSetup(router, url: url, model: fixture.model)
        router.showSignIn(SignInModel(login: fixture.login))
        router.receive(url) { fixture.model }
        expectSetup(router, url: url, model: fixture.model)
        router.showScanner()
        let replacement = fixture.makeModel()
        router.receive(url) { replacement }
        expectSetup(router, url: url, model: replacement)
        router.closeScanner()
        expectSetup(router, url: url, model: replacement)
    }

    @Test func replacesAnIdleFlowBeforeItCanRestore() async throws {
        let fixture = Fixture()
        let router = DeviceSetupRouter()
        let original = try setupURL()
        router.receive(original) { fixture.model }
        let incoming = try setupURL(for: writer)
        let replacement = fixture.makeModel()
        router.receive(incoming) { replacement }
        expectSetup(router, url: incoming, model: replacement)
        await fixture.model.receive(original)
        #expect(await fixture.login.events.isEmpty)
    }

    private func expectSetup(_ router: DeviceSetupRouter, url: URL, model: DeviceSetupModel) {
        guard case let .setup(actualURL, actualModel) = router.sheet else {
            Issue.record("Expected device setup sheet")
            return
        }
        #expect(actualURL == url)
        #expect(actualModel === model)
    }

    private func message(in model: DeviceSetupModel) -> DeviceSetupModel.Message? {
        if case let .message(message) = model.state { message } else { nil }
    }

    private struct EngineStart: Equatable {
        let input: SyncConfiguration
        let saved: SyncConfiguration
    }

    private final class EngineStarts: Sendable {
        let values = Mutex<[EngineStart]>([])
    }

    private struct Fixture {
        let directory: SyncDirectory
        let libraryDirectory: LibraryDirectory
        let accounts: AccountStore
        let library: LibraryStore
        let sync: SyncController
        let login: RecordingLogin
        let model: DeviceSetupModel
        let starts: EngineStarts

        @MainActor init(
            restoring result: Result<CloudAccount?, CloudError> = .success(nil),
            revokeError: CloudError? = nil,
            beforeRestoreReturns: @escaping @Sendable () async -> Void = {}
        ) {
            let root = URL.temporaryDirectory.appending(path: "DeviceSetupTests-\(UUID().uuidString)")
            let directory = SyncDirectory(root: root.appending(path: "Sync"))
            let libraryDirectory = LibraryDirectory(root: root.appending(path: "Library"))
            let accounts = AccountStore(directory: libraryDirectory)
            let storage = MockCloudFileService()
            let starts = EngineStarts()
            let sync = SyncController(
                deviceStore: InMemoryDeviceIDStore(), deviceName: "iPad", protectedDataAvailable: { true },
                directory: directory, makeEngine: { _, configuration, device, _ in
                    // The signed-out engine uses its own configuration and is recorded separately.
                    MockProgressSyncService(device: device)
                }, storage: { requested, configuration in
                    starts.values.withLock { $0.append(EngineStart(input: configuration, saved: directory.configuration(for: requested))) }
                    return storage
                }
            )
            let login = RecordingLogin(result: result, revokeError: revokeError, beforeRestoreReturns: beforeRestoreReturns)
            self.starts = starts
            self.directory = directory
            self.libraryDirectory = libraryDirectory
            self.accounts = accounts
            self.library = LibraryStore(cloud: storage, directory: libraryDirectory) { _, _ in nil }
            self.sync = sync
            self.login = login
            self.model = DeviceSetupModel(login: login, accounts: accounts, sync: sync, browser: { _ in })
        }

        @MainActor func makeModel() -> DeviceSetupModel {
            DeviceSetupModel(login: login, accounts: accounts, sync: sync, browser: { _ in })
        }
    }
}

private actor RecordingLogin: CloudLoginService {
    enum Event: Equatable {
        case restore(CloudAccount)
        case login(URL)
        case signOut(CloudAccount)
    }

    let result: Result<CloudAccount?, CloudError>
    private let revokeError: CloudError?
    private let mock = MockCloudLoginService()
    private(set) var events: [Event] = []

    private let beforeRestoreReturns: @Sendable () async -> Void

    init(
        result: Result<CloudAccount?, CloudError>,
        revokeError: CloudError?,
        beforeRestoreReturns: @escaping @Sendable () async -> Void
    ) {
        self.result = result
        self.revokeError = revokeError
        self.beforeRestoreReturns = beforeRestoreReturns
    }

    func restoreSignIn(provider: BookSource.Provider, serverURL: URL, loginName: String) async throws -> CloudAccount? {
        events.append(.restore(CloudAccount(provider: provider, serverURL: serverURL, loginName: loginName)))
        await beforeRestoreReturns()
        return try result.get()
    }

    func beginLogin(serverURL: URL) async throws -> LoginFlow {
        events.append(.login(serverURL))
        return try await mock.beginLogin(serverURL: serverURL)
    }

    func completeLogin(_ flow: LoginFlow) async throws -> CloudAccount { try await mock.completeLogin(flow) }

    func signOut(_ account: CloudAccount) async throws {
        events.append(.signOut(account))
        if let revokeError { throw revokeError }
    }
}
