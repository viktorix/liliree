import Foundation

/// What the engine knows about its last launch pull.
/// Only `.completed` means the cache matches the server as of `finishedAt`.
/// Every other outcome means callers must not treat absence as final.
public struct LaunchPullStatus: Hashable, Sendable {
    public enum Outcome: Hashable, Sendable {
        /// No launch pull has run since this engine started.
        case notRun
        /// Every listing and read of the pull reached the server.
        case completed
        /// The pull stopped because the server couldn't be reached.
        case offline
        /// The pull reached the server but some step failed (an unreadable file, a server error).
        case incomplete
    }

    public var outcome: Outcome
    /// When the pull finished; nil for `.notRun`.
    public var finishedAt: Date?

    public init(outcome: Outcome, finishedAt: Date? = nil) {
        self.outcome = outcome
        self.finishedAt = finishedAt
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
