import Foundation

/// Server outcome and local diagnostics from the same launch pull.
/// Only `.completed` establishes that the server checks finished as of `finishedAt`.
/// Use the per-file server state for shared files and `hasSyncedData` for re-linking.
public struct LaunchPullStatus: Hashable, Sendable {
    public enum Outcome: Hashable, Sendable {
        /// No launch pull has run since this engine started.
        case notRun
        /// The server checks needed to establish presence and absence finished.
        case completed
        /// The pull stopped because the server couldn't be reached.
        case offline
        /// A server check failed, such as a read error or an invalid remote payload.
        case incomplete
    }

    public var outcome: Outcome
    /// When the pull finished; nil for `.notRun`.
    public var finishedAt: Date?

    /// Paths relative to the local sync store that had active cache or re-link failures.
    /// A pull can complete its server checks with local issue paths.
    public var localIssuePaths: [String]

    public init(outcome: Outcome, finishedAt: Date? = nil, localIssuePaths: [String] = []) {
        self.outcome = outcome
        self.finishedAt = finishedAt
        self.localIssuePaths = localIssuePaths
    }
}

/// A shared JSON file in the sync folder.
public enum SharedSyncFile: Hashable, Sendable {
    case library
    case settings
    case collections
}

/// Whether a sync file exists on the server, as of the last completed launch pull.
/// `.unknown` means callers must not treat absence as final.
public enum RemoteFileState: Hashable, Sendable {
    case present
    case absent
    /// No completed pull has listed it this session, or this device wrote it since.
    case unknown
}
