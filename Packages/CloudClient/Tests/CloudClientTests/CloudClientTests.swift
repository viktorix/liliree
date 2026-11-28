import Core
import Foundation
import NextcloudKit
import Testing
@testable import CloudClient

@Test func validatesAndNormalizesServerAddress() throws {
    let server = try NextcloudSupport.normalizeServer(try #require(URL(string: "https://Cloud.Example:443/nextcloud///")))
    #expect(server.absoluteString == "https://cloud.example/nextcloud")
    for address in ["http://cloud.example", "https://user@cloud.example", "https://cloud.example/?q=x", "file:///tmp"] {
        let url = try #require(URL(string: address))
        #expect(throws: CloudError.invalidServerURL) { try NextcloudSupport.normalizeServer(url) }
    }
}

@Test func buildsWebDAVPathsWithoutTreatingFileNamesAsURLSyntax() throws {
    let root = DAVRoot(server: try #require(URL(string: "https://cloud.example:8443/my%20cloud")), userID: "reader@example.com")
    let book = try DAVPath("/Books/Résumé + 50% #1?.EPUB")
    let address = try #require(root.sdkURL(book).encodedToUrl)
    let url = try address.asURL()

    #expect(url.host() == "cloud.example")
    #expect(url.port == 8443)
    #expect(url.path(percentEncoded: false) == "/my cloud/remote.php/dav/files/reader@example.com/Books/Résumé + 50% #1?.EPUB")
    #expect(url.query() == nil)
    #expect(url.fragment() == nil)
    #expect(book.parent.value == "/Books")
}

@Test func rejectsInvalidPathsAndLimitsMutationsToSyncJSON() throws {
    for path in ["", "Books/a.epub", "/Books/../other", "/Books//a.epub", "/./file", "/folder/", "/folder\\file", "/letter\n"] {
        #expect(throws: CloudError.notFound(path: path)) { try DAVPath(path) }
    }

    let state = try DAVPath("/.liliree/stats/book/device.json")
    #expect(state.isSyncJSON)
    #expect(state.parent.ancestors.map(\.value) == ["/.liliree", "/.liliree/stats", "/.liliree/stats/book"])
    #expect(try !DAVPath("/Books/book.epub").isSyncJSON)
    #expect(try !DAVPath("/.liliree/book.pdf").isSyncJSON)
}

@Test func mapsWebDAVEntriesAndRejectsEncryptedFolders() throws {
    let root = DAVRoot(server: try #require(URL(string: "https://cloud.example/nc")), userID: "abc123")
    let davRoot = "/nc/remote.php/dav/files/abc123"
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let book = NKFile(
        date: date, etag: "book-etag", fileId: "42", fileName: "Book #1.PDF",
        path: davRoot + "/Library/", size: 1234
    )
    #expect(root.item(book, rootSentinel: "root") == CloudItem(
        path: "/Library/Book #1.PDF", isFolder: false, fileID: "42", size: 1234, modifiedAt: date, etag: "book-etag"
    ))
    #expect(root.item(book, rootSentinel: "root")?.bookFormat == .pdf)
    var outsideRoot = book
    outsideRoot.path = davRoot + "-elsewhere/"
    #expect(root.item(outsideRoot, rootSentinel: "root") == nil)

    let folder = NKFile(directory: true, e2eEncrypted: true, fileName: "Private", path: davRoot + "/")
    let item = try #require(root.item(folder, rootSentinel: "root"))
    #expect(item.path == "/Private")
    #expect(item.isEndToEndEncrypted)
    #expect(throws: CloudError.endToEndEncrypted(path: "/Private")) {
        try CloudClient.requireFolder(at: DAVPath("/Private"), in: [item])
    }
    try CloudClient.requireFolder(at: DAVPath("/Library"), in: [CloudItem(path: "/Library", isFolder: true), item])
}

@Test func recognizesTheWebDAVRootSentinel() throws {
    let root = DAVRoot(server: try #require(URL(string: "https://cloud.example")), userID: "reader")
    let entry = NKFile(directory: true, fileName: ".__NC_ROOT__", path: "/remote.php/dav/files/")
    #expect(root.item(entry, rootSentinel: ".__NC_ROOT__")?.path == "/")
}

@Test func translatesStorageErrors() {
    #expect(throws: CloudError.offline) {
        try NextcloudSupport.check(NKError(errorCode: NSURLErrorNotConnectedToInternet))
    }
    #expect(throws: CloudError.unauthorized) {
        try NextcloudSupport.check(NKError(errorCode: 401))
    }
    #expect(throws: CloudError.notFound(path: "/Library")) {
        try NextcloudSupport.check(NKError(errorCode: 404), path: "/Library")
    }
    #expect(throws: CancellationError.self) {
        try NextcloudSupport.check(NKError.cancelled)
    }
}

@Test func signsOutAndRevokesLocalAccessToTheStoredCredential() async throws {
    let account = CloudAccount(
        provider: .nextcloud, serverURL: try #require(URL(string: "https://cloud.example")),
        loginName: UUID().uuidString
    )
    let keychain = NextcloudKeychain()
    defer { try? keychain.remove(account) }

    try keychain.save(NextcloudCredential(userID: "reader", appPassword: "old-test-password"), for: account)
    try keychain.save(NextcloudCredential(userID: "reader", appPassword: "new-test-password"), for: account)
    #expect(try keychain.load(account)?.appPassword == "new-test-password")

    let service: any CloudLoginService = NextcloudLoginService()
    try await service.signOut(account)
    try await service.signOut(account)
    #expect(try keychain.load(account) == nil)

    let files: any CloudFileService = try CloudClient(account: account)
    await #expect(throws: CloudError.unauthorized) { try await files.listFolder(at: "/") }
}
