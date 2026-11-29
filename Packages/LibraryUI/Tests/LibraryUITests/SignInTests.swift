import Core
import CoreMocks
import Foundation
import Testing
@testable import LibraryUI

@MainActor
@Suite struct SignInModelTests {
    /// A browser the user never closes. Records what it opened and whether it was closed.
    final class FakeBrowser: @unchecked Sendable {
        var opened: [URL] = []
        var closedByApp = false
        /// When set, the user closes the page after this long.
        var userClosesAfter: Duration?

        var present: SignInModel.Browser {
            { @MainActor url in
                self.opened.append(url)
                do {
                    try await Task.sleep(for: self.userClosesAfter ?? .seconds(600))
                } catch {
                    self.closedByApp = true
                    throw error
                }
            }
        }
    }

    @Test func signsInAndClosesTheBrowser() async throws {
        let browser = FakeBrowser()
        let model = SignInModel(login: MockCloudLoginService(approvalDelay: .milliseconds(50)), browser: browser.present)
        model.serverAddress = "  cloud.example.com "
        let account = try #require(await model.signIn())
        #expect(account.serverURL == URL(string: "https://cloud.example.com"))
        #expect(account.loginName == "reader")
        #expect(browser.opened == [URL(string: "https://cloud.example.com/index.php/login/v2/flow/mock")])
        #expect(browser.closedByApp)
        #expect(model.phase == .idle)
        #expect(model.errorMessage == nil)
    }

    @Test func closingTheBrowserWithoutApprovingCancelsQuietly() async {
        let browser = FakeBrowser()
        browser.userClosesAfter = .milliseconds(20)
        let model = SignInModel(
            login: MockCloudLoginService(approvalDelay: .seconds(600)),
            browser: browser.present,
            closeGrace: .milliseconds(50)
        )
        model.serverAddress = "cloud.example.com"
        #expect(await model.signIn() == nil)
        #expect(model.errorMessage == nil, "Cancelling isn't an error")
        #expect(model.phase == .idle)
    }

    @Test func approvalArrivingJustAfterTheBrowserClosesStillSignsIn() async {
        let browser = FakeBrowser()
        browser.userClosesAfter = .milliseconds(20)
        let model = SignInModel(
            login: MockCloudLoginService(approvalDelay: .milliseconds(100)),
            browser: browser.present,
            closeGrace: .seconds(5)
        )
        model.serverAddress = "cloud.example.com"
        #expect(await model.signIn() != nil)
    }

    @Test func invalidAddressExplainsWhy() async {
        let browser = FakeBrowser()
        let model = SignInModel(login: MockCloudLoginService(), browser: browser.present)
        model.serverAddress = "not a server"
        #expect(await model.signIn() == nil)
        #expect(model.errorMessage == CloudError.invalidServerURL.errorDescription)
        #expect(browser.opened.isEmpty)
    }

    @Test func offlineExplainsWhy() async {
        let model = SignInModel(login: MockCloudLoginService(failure: .offline), browser: FakeBrowser().present)
        model.serverAddress = "cloud.example.com"
        #expect(await model.signIn() == nil)
        #expect(model.errorMessage == "You're offline. Connect to the internet to sign in.")
    }

    @Test func cancellingTheTaskStopsQuietly() async {
        let browser = FakeBrowser()
        let model = SignInModel(login: MockCloudLoginService(approvalDelay: .seconds(600)), browser: browser.present)
        model.serverAddress = "cloud.example.com"
        let task = Task { await model.signIn() }
        while browser.opened.isEmpty { await Task.yield() }
        #expect(model.phase == .waitingForApproval)
        task.cancel()
        #expect(await task.value == nil)
        #expect(model.errorMessage == nil)
        #expect(browser.closedByApp)
    }

    @Test func serverAddresses() {
        #expect(SignInModel.serverURL(from: "cloud.example.com")?.absoluteString == "https://cloud.example.com")
        #expect(SignInModel.serverURL(from: "https://example.com/nextcloud")?.absoluteString == "https://example.com/nextcloud")
        #expect(SignInModel.serverURL(from: "http://192.168.1.10:8080")?.absoluteString == "http://192.168.1.10:8080")
        #expect(SignInModel.serverURL(from: "") == nil)
        #expect(SignInModel.serverURL(from: "two words") == nil)
        #expect(SignInModel.serverURL(from: "ftp://example.com") == nil)
    }

    @Test func plainLanguageErrors() {
        #expect(SignInModel.message(for: CloudError.server(statusCode: 404)).contains("no Nextcloud server"))
        #expect(SignInModel.message(for: CloudError.server(statusCode: 408)).contains("too long"))
        #expect(SignInModel.message(for: URLError(.cannotFindHost)).contains("Check the address"))
    }

    @Test func signInViewBuilds() {
        _ = SignInView(login: MockCloudLoginService()) { _ in }.body
    }
}

@MainActor
@Suite struct AccountTests {
    let root = URL.temporaryDirectory.appending(path: "AccountTests-\(UUID().uuidString)")

    @Test func accountIsSavedUntilSignOut() {
        let directory = LibraryDirectory(root: root)
        let account = CloudAccount(provider: .nextcloud, serverURL: URL(string: "https://cloud.example.com")!, loginName: "reader")
        AccountStore(directory: directory).signedIn(account)
        let restored = AccountStore(directory: directory)
        #expect(restored.account == account)
        restored.signedOut()
        #expect(restored.account == nil)
        #expect(AccountStore(directory: directory).account == nil)
    }

    @Test func removingServerLibraryKeepsBooksOnThisDevice() async throws {
        let store = LibraryStore(cloud: MockCloudFileService(), directory: LibraryDirectory(root: root)) { _, _ in nil }
        await store.addFolder("/Books")
        let downloaded = try await store.prepareForReading(try #require(store.books.first))
        let local = try await store.importFile(at: SampleBooks.pdfURL)

        store.removeServerLibrary()
        #expect(store.folders.isEmpty)
        #expect(store.books.map(\.id) == [local.id])
        #expect(!FileManager.default.fileExists(atPath: try #require(downloaded.localFileURL).path))
    }
}
