import Core
import CoreMocks
import Foundation
import Testing
@testable import LibraryUI

@MainActor
struct AccountStoreTests {
    private let account = CloudAccount(
        provider: .nextcloud, serverURL: URL(string: "https://cloud.example:8443/nextcloud")!, loginName: "reader"
    )

    @Test func successfulSignOutLeavesNoNotice() async {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        fixture.accounts.signedIn(account)

        await fixture.signOut()

        #expect(fixture.accounts.account == nil)
        #expect(fixture.accounts.failedRevocationHost == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.noticeFile.path))
    }

    @Test func offlineSignOutRecordsOnlyTheHostAfterSwitchingLibraryAndSync() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        fixture.accounts.signedIn(account)
        await fixture.sync.setAccount(account, books: [])
        await fixture.library.addFolder("/Books")
        try #require(fixture.sync.configuration != nil)
        try #require(!fixture.library.folders.isEmpty)
        try #require(!fixture.library.books.isEmpty)

        await fixture.signOut(throwing: CloudError.offline) { signedOutAccount in
            #expect(signedOutAccount == account)
            #expect(fixture.accounts.account == nil)
            #expect(fixture.library.folders.isEmpty)
            #expect(fixture.library.books.isEmpty)
            #expect(fixture.sync.configuration == nil)
        }

        #expect(fixture.accounts.account == nil)
        #expect(fixture.accounts.failedRevocationHost == "cloud.example")
        let savedHost = try JSONDecoder().decode(String.self, from: Data(contentsOf: fixture.noticeFile))
        #expect(savedHost == "cloud.example")
        let reloaded = AccountStore(directory: fixture.directory)
        #expect(reloaded.account == nil)
        #expect(reloaded.failedRevocationHost == "cloud.example")
    }

    @Test(arguments: [CloudError.server(statusCode: 500) as any Error, CancellationError()])
    func otherSignOutErrorsAlsoRecordANotice(error: any Error) async {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        fixture.accounts.signedIn(account)

        await fixture.signOut(throwing: error)

        #expect(fixture.accounts.failedRevocationHost == "cloud.example")
    }

    @Test func signInKeepsTheNoticeAndAnotherFailureReplacesItUntilDismissed() async {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        fixture.accounts.signedIn(account)
        await fixture.signOut(throwing: CloudError.offline)

        let other = CloudAccount(provider: .nextcloud, serverURL: URL(string: "https://books.example")!, loginName: "bookworm")
        fixture.accounts.signedIn(other)
        #expect(fixture.accounts.failedRevocationHost == "cloud.example")
        #expect(AccountStore(directory: fixture.directory).failedRevocationHost == "cloud.example")

        await fixture.signOut(throwing: CloudError.offline)
        #expect(fixture.accounts.failedRevocationHost == "books.example")
        #expect(AccountStore(directory: fixture.directory).failedRevocationHost == "books.example")

        fixture.accounts.dismissRevocationNotice()
        #expect(fixture.accounts.failedRevocationHost == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.noticeFile.path))
        #expect(AccountStore(directory: fixture.directory).failedRevocationHost == nil)
    }

    @MainActor
    private struct Fixture {
        let directory = LibraryDirectory(root: URL.temporaryDirectory.appending(path: "AccountStoreTests-\(UUID())"))
        let accounts: AccountStore
        let library: LibraryStore
        let sync: SyncController
        var noticeFile: URL { directory.root.appending(path: "failed-revocation.json") }

        init() {
            let cloud = MockCloudFileService()
            accounts = AccountStore(directory: directory)
            library = LibraryStore(cloud: cloud, directory: directory) { _, _ in nil }
            sync = SyncController(
                deviceStore: InMemoryDeviceIDStore(), deviceName: "iPhone", protectedDataAvailable: { true },
                directory: SyncDirectory(root: directory.root.appending(path: "Sync")),
                makeEngine: { _, _, device, _ in MockProgressSyncService(device: device) },
                storage: { _, _ in cloud }
            )
        }

        func signOut(
            throwing error: (any Error)? = nil,
            onSignOut: @escaping @MainActor @Sendable (CloudAccount) -> Void = { _ in }
        ) async {
            let login = FakeLogin(signOutError: error, onSignOut: onSignOut)
            await accounts.signOut(using: login, sync: sync, library: library)
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: directory.root)
        }
    }

    private struct FakeLogin: CloudLoginService {
        let signOutError: (any Error)?
        let onSignOut: @MainActor @Sendable (CloudAccount) -> Void

        func beginLogin(serverURL: URL) async throws -> LoginFlow { throw CloudError.invalidServerURL }
        func completeLogin(_ flow: LoginFlow) async throws -> CloudAccount { throw CloudError.invalidServerURL }

        func signOut(_ account: CloudAccount) async throws {
            await onSignOut(account)
            if let signOutError { throw signOutError }
        }
    }
}
