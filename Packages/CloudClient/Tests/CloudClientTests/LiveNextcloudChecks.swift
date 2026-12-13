import Core
import Foundation
import XCTest
@testable import CloudClient

/// Uses the production CloudClient transports. Direct DAV is only for ownership
/// of the scratch collection, since CloudClient does not delete folders.
final class LiveNextcloudChecks: XCTestCase {
    func testLiveNextcloud() async throws {
        let settings = try liveSettings()
        try await settings.run()
        let account = settings.account
        let credentials = TestCredentialStore()
        credentials.save(settings.credential, for: account)
        let service = NextcloudLoginService(credentials: credentials)
        let restored = try await service.restoreSignIn(
            provider: account.provider, serverURL: account.serverURL, loginName: account.loginName
        )
        guard restored == account else {
            XCTFail("The stored app password should restore the test account.")
            return
        }

        if ProcessInfo.processInfo.environment["LILIREE_LIVE_REVOKE"] == "1" {
            print("Revoking the supplied Nextcloud app password now.")
            try await service.signOut(account)
            XCTAssertTrue(credentials.load(account) == nil, "Sign-out should clear the local credential.")

            credentials.save(settings.credential, for: account)
            let revoked = try await service.restoreSignIn(
                provider: account.provider, serverURL: account.serverURL, loginName: account.loginName
            )
            XCTAssertTrue(revoked == nil, "The server should reject the revoked app password.")
        }
    }

    private func liveSettings() throws -> LiveSettings {
        #if os(macOS)
        let environment = ProcessInfo.processInfo.environment
        guard environment["CI"] == nil, environment["GITHUB_ACTIONS"] == nil else {
            throw XCTSkip("Live Nextcloud checks are disabled in CI.")
        }
        guard LiveSettings.requiredVariables.allSatisfy({ !(environment[$0] ?? "").isEmpty }) else {
            throw XCTSkip("Set LILIREE_LIVE_URL, LILIREE_LIVE_USER, LILIREE_LIVE_APP_PASSWORD and LILIREE_LIVE_FOLDER.")
        }
        return try LiveSettings(environment: environment)
        #else
        throw XCTSkip("Live Nextcloud checks run only in a local macOS SwiftPM test process.")
        #endif
    }
}

private struct LiveSettings: Sendable {
    static let requiredVariables = [
        "LILIREE_LIVE_URL", "LILIREE_LIVE_USER", "LILIREE_LIVE_APP_PASSWORD", "LILIREE_LIVE_FOLDER"
    ]

    let account: CloudAccount
    let credential: NextcloudCredential
    let parent: DAVPath

    init(environment: [String: String]) throws {
        guard let rawURL = environment["LILIREE_LIVE_URL"], let url = URL(string: rawURL),
              let server = try? NextcloudSupport.normalizeServer(url),
              let user = environment["LILIREE_LIVE_USER"], DAVPath.isValidComponent(user), !user.contains(":"),
              let password = environment["LILIREE_LIVE_APP_PASSWORD"], !password.isEmpty,
              let rawParent = environment["LILIREE_LIVE_FOLDER"], let parent = try? DAVPath(rawParent),
              !parent.components.isEmpty,
              !parent.components.contains(where: { $0.lowercased() == ".liliree" }) else {
            throw LiveFailure.configuration
        }
        let login = environment["LILIREE_LIVE_LOGIN"] ?? user
        guard DAVPath.isValidComponent(login), !login.contains(":") else {
            throw LiveFailure.configuration
        }
        account = CloudAccount(provider: .nextcloud, serverURL: server, loginName: login)
        credential = NextcloudCredential(userID: user, appPassword: password)
        self.parent = parent
    }

    func run() async throws {
        let name = "liliree-live-" + UUID().uuidString.lowercased()
        let directory = parent.value + "/" + name
        let configuration = try SyncConfiguration(folderPath: directory)
        let cloud = try CloudClient(account: account, syncConfiguration: configuration,
                                    credentials: LiveCredentials(credential: credential))
        let collection = try ScratchCollection(account: account, credential: credential, folder: DAVPath(directory))

        print("Live Nextcloud checks | \(name)")
        print("Result | Check")
        // An exact 201 proves this run owns the new folder. Existing folders are
        // never reused or deleted, even if the server reports a name collision.
        guard (try? await collection.status(for: "MKCOL")) == 201 else {
            print("FAIL | Create scratch folder")
            throw LiveFailure.setup
        }

        let rootListed = await checkRoot(using: cloud)
        let outcomes = [("Root listing includes the test folder and uses root-relative paths", rootListed)]
            + (await checkFiles(using: cloud, directory: directory))
            + (await checkDownloads(using: cloud, directory: directory))
        // A separate task keeps cleanup alive if the test task was cancelled.
        let cleaned = await Task.detached {
            for _ in 0..<2 {
                if let status = try? await collection.status(for: "DELETE"),
                   (200..<300).contains(status) || status == 404 { return true }
            }
            return false
        }.value
        for (label, passed) in outcomes {
            print("\(passed ? "PASS" : "FAIL") | \(label)")
        }
        print("\(cleaned ? "PASS" : "FAIL") | Delete scratch folder")

        if !cleaned { throw LiveFailure.cleanup }
        if outcomes.contains(where: { !$0.1 }) { throw LiveFailure.checks }
    }

    private func checkRoot(using cloud: CloudClient) async -> Bool {
        guard let items = try? await cloud.listFolder(at: "/"),
              let topLevelFolder = parent.components.first,
              items.contains(where: { $0.isFolder && $0.path == "/" + topLevelFolder }),
              items.allSatisfy({ item in
                  guard let path = try? DAVPath(item.path) else { return false }
                  if path.components.isEmpty { return item.isFolder }
                  return path.components.count == 1 && path.components.first != credential.userID
              }) else { return false }

        // A depth-one root listing can only show the first component of a nested parent.
        if parent.components.count == 1 { return true }
        let siblings = try? await cloud.listFolder(at: parent.parent.value)
        return siblings?.contains(where: { $0.isFolder && $0.path == parent.value }) == true
    }

    private func checkFiles(using cloud: CloudClient, directory: String) async -> [(String, Bool)] {
        let file = directory + "/state.json"
        let first = Data(#"{"value":1}"#.utf8)
        // Make this representation large enough to exercise common compression thresholds.
        let second = Data((#"{"value":2,"text":""# + String(repeating: "a", count: 2048) + #""}"#).utf8)
        let unwanted = Data(#"{"value":3}"#.utf8)

        let originalETag = try? await cloud.writeFile(first, to: file, condition: .ifAbsent)
        var updatedETag: String?
        var staleRejected = false
        if let originalETag, !originalETag.isEmpty {
            updatedETag = try? await cloud.writeFile(second, to: file, condition: .ifMatch(originalETag))
            if let updatedETag, !updatedETag.isEmpty, updatedETag != originalETag {
                staleRejected = await matches(.preconditionFailed(path: file)) {
                    _ = try await cloud.writeFile(unwanted, to: file, condition: .ifMatch(originalETag))
                }
            }
        }

        let currentBytes = updatedETag == nil ? first : second
        let stalePreserved = (try? await cloud.readFile(at: file)) == currentBytes
        let createRejected = await matches(.preconditionFailed(path: file)) {
            _ = try await cloud.writeFile(unwanted, to: file, condition: .ifAbsent)
        }
        let createPreserved = (try? await cloud.readFile(at: file)) == currentBytes

        let versionedRead = try? await cloud.readVersionedFile(at: file)
        let readETagIsStrongOrAbsent = versionedRead.map { read in
            guard let tag = read.etag else { return true }
            return tag.hasPrefix("\"") && tag.hasSuffix("\"") && !tag.hasSuffix("-gzip\"") && !tag.hasSuffix("-br\"")
        } ?? false
        var readETagAccepted = false
        if let versionedRead, versionedRead.data == currentBytes, let etag = versionedRead.etag {
            do {
                _ = try await cloud.writeFile(unwanted, to: file, condition: .ifMatch(etag))
                readETagAccepted = try await cloud.readFile(at: file) == unwanted
            } catch {
                readETagAccepted = false
            }
        }

        let missingParent = directory + "/missing-parent"
        let missingNested = missingParent + "/state.json"
        let parentRejected = await matches(.preconditionFailed(path: missingNested)) {
            _ = try await cloud.writeFile(first, to: missingNested, condition: .ifMatch(originalETag ?? "\"absent\""))
        }
        let parentStillMissing = await matches(.notFound(path: missingParent)) {
            _ = try await cloud.listFolder(at: missingParent)
        }
        let missingFile = directory + "/missing.json"
        let missingRead = await matches(.notFound(path: missingFile)) {
            _ = try await cloud.readVersionedFile(at: missingFile)
        }

        return [
            ("PUT returns an ETag", originalETag?.isEmpty == false),
            ("Stale If-Match returns preconditionFailed and preserves the file", staleRejected && stalePreserved),
            ("If-None-Match: * returns preconditionFailed and preserves the file", createRejected && createPreserved),
            ("Current If-Match writes new bytes and returns a new ETag",
             updatedETag?.isEmpty == false && updatedETag != originalETag && stalePreserved),
            ("GET ETag works for If-Match and writes new bytes", readETagAccepted),
            ("GET ETag is strong and has no compression suffix, or is absent", readETagIsStrongOrAbsent),
            ("Missing parent returns preconditionFailed without creating a folder", parentRejected && parentStillMissing),
            ("Missing file read returns notFound", missingRead)
        ]
    }

    private func checkDownloads(using cloud: CloudClient, directory: String) async -> [(String, Bool)] {
        let file = directory + "/download.json"
        let missing = directory + "/missing-download.json"
        let bytes = Data(#"{"download":true}"#.utf8)
        let existingBytes = Data("existing local data".utf8)
        let manager = FileManager.default
        let localFolder = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let destination = localFolder.appending(path: "download.json")
        var downloaded = false
        var missingPreserved = false

        if (try? manager.createDirectory(at: localFolder, withIntermediateDirectories: false)) != nil {
            defer { try? manager.removeItem(at: localFolder) }
            do {
                _ = try await cloud.writeFile(bytes, to: file, condition: .ifAbsent)
                try await cloud.download(file, to: destination)
                downloaded = try Data(contentsOf: destination) == bytes
            } catch {
                downloaded = false
            }

            if (try? existingBytes.write(to: destination)) != nil {
                let missingRejected = await matches(.notFound(path: missing)) {
                    try await cloud.download(missing, to: destination)
                }
                missingPreserved = missingRejected && (try? Data(contentsOf: destination)) == existingBytes
            }
        }

        return [
            ("Download returns the uploaded bytes", downloaded),
            ("Missing download returns notFound and preserves the local file", missingPreserved)
        ]
    }

    private func matches(_ expected: CloudError, _ operation: () async throws -> Void) async -> Bool {
        do { try await operation(); return false }
        catch { return error as? CloudError == expected }
    }
}

private struct LiveCredentials: NextcloudCredentialStore {
    let credential: NextcloudCredential

    func load(_ account: CloudAccount) -> NextcloudCredential? { credential }
    func loadDeviceOnly(_ account: CloudAccount) -> NextcloudCredential? { credential }
    func save(_ credential: NextcloudCredential, for account: CloudAccount) {}
    func remove(_ account: CloudAccount) {}
}

private struct ScratchCollection: Sendable {
    let url: URL
    let authorization: String

    init(account: CloudAccount, credential: NextcloudCredential, folder: DAVPath) throws {
        let root = account.serverURL.appending(path: "remote.php/dav/files", directoryHint: .isDirectory)
        let components = [credential.userID] + folder.components
        url = components.reduce(root) { $0.appending(component: $1, directoryHint: .notDirectory) }
        authorization = "Basic " + Data((account.loginName + ":" + credential.appPassword).utf8).base64EncodedString()
    }

    func status(for method: String) async throws -> Int {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        let (_, response) = try await session.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private enum LiveFailure: Error, LocalizedError {
    case configuration, setup, checks, cleanup

    var errorDescription: String? {
        switch self {
        case .configuration: "Use an HTTPS Nextcloud URL, a valid WebDAV user ID and optional login name, and an existing dedicated test parent outside the sync folder."
        case .setup: "The server did not confirm creation of the new scratch folder."
        case .checks: "One or more live Nextcloud checks failed. See the result table."
        case .cleanup: "Scratch cleanup failed. Remove only the generated folder named in the result table."
        }
    }
}
