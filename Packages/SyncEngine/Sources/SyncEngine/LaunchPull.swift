import Core
import Foundation

/// One invocation's observations, accessed only by SyncEngine's actor-isolated helpers.
/// Independent of thrown errors: helpers may continue after failure or suppress offline errors.
final class LaunchPullAttempt {
    var outcome: LaunchPullStatus.Outcome = .completed
    var localIssuePaths = Set<String>()
    var rootStates: [SharedSyncFile: RemoteFileState] = [:]
    var rootRevisions: [SharedSyncFile: UUID] = [:]

    func record(_ error: any Error) {
        if case CloudError.offline = error { outcome = .offline }
        else if outcome != .offline { outcome = .incomplete }
    }

    /// Continue server checks when a cache write fails. Outside launch the same operation throws.
    @discardableResult
    static func cache(_ path: String, on attempt: LaunchPullAttempt?, _ operation: () throws -> Void) throws -> Bool {
        do {
            try operation()
            return true
        } catch {
            guard let attempt else { throw error }
            attempt.localIssuePaths.insert(path)
            if case SyncEngineError.unreadableLocalFile(let blockedPath) = error {
                attempt.localIssuePaths.insert(blockedPath)
            }
            return false
        }
    }
}

extension SyncEngine {
    public func lastLaunchPull() async -> LaunchPullStatus { launchPullStatus }

    public func remoteState(ofSharedFile name: SharedSyncFile) async -> RemoteFileState {
        remoteFileStates[name, default: .unknown]
    }

    func setRemoteState(_ state: RemoteFileState, for file: SharedSyncFile) {
        remoteFileStates[file] = state
        remoteStateRevisions[file] = UUID()
    }

    func sharedFile(at path: String) -> SharedSyncFile? {
        Self.sharedFileNames.first { remotePath($0.value) == path }?.key
    }

    static let sharedFileNames: [SharedSyncFile: String] = [
        .library: "library.json", .settings: "settings.json", .collections: "collections.json"
    ]
}
