import Core
import Foundation
import Observation

/// The signed-in account on this device, or `nil` when signed out.
///
/// Saved as `account.json` next to the library. It holds only the server address and login
/// name; the app password stays in the Keychain (see `CloudLoginService`).
@MainActor
@Observable
public final class AccountStore {
    public private(set) var account: CloudAccount?
    public private(set) var failedRevocationHost: String?

    @ObservationIgnored private let file: URL
    @ObservationIgnored private let revocationNoticeFile: URL

    public init(directory: LibraryDirectory = .default) {
        file = directory.root.appending(path: "account.json")
        revocationNoticeFile = directory.root.appending(path: "failed-revocation.json")
        account = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(CloudAccount.self, from: $0) }
        failedRevocationHost = (try? Data(contentsOf: revocationNoticeFile)).flatMap {
            try? JSONDecoder().decode(String.self, from: $0)
        }
    }

    public func signedIn(_ account: CloudAccount) {
        self.account = account
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(account).write(to: file, options: .atomic)
        } catch {
            // Not saved: the user signs in again on the next launch.
        }
    }

    /// Leaves local books in place and lets sync flush before removing the app password.
    public func signOut(using login: any CloudLoginService, sync: SyncController, library: LibraryStore) async {
        guard let account else { return }
        library.removeServerLibrary()
        signedOut()
        await sync.setAccount(nil, books: library.books)
        do {
            try await login.signOut(account)
        } catch {
            // The local credential is gone even if the revoke was cancelled.
            guard let host = account.serverURL.host() else { return }
            failedRevocationHost = host
            try? JSONEncoder().encode(host).write(to: revocationNoticeFile, options: .atomic)
        }
    }

    public func dismissRevocationNotice() {
        failedRevocationHost = nil
        try? FileManager.default.removeItem(at: revocationNoticeFile)
    }

    public func signedOut() {
        account = nil
        try? FileManager.default.removeItem(at: file)
    }
}
