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

    @ObservationIgnored private let file: URL

    public init(directory: LibraryDirectory = .default) {
        file = directory.root.appending(path: "account.json")
        account = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(CloudAccount.self, from: $0) }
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

    public func signedOut() {
        account = nil
        try? FileManager.default.removeItem(at: file)
    }
}
