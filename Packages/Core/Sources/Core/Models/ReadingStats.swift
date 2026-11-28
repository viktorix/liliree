import Foundation

/// One stretch of reading on one device. Sessions are additive: each device appends to
/// its own file per book, and stats sum all devices' sessions.
public struct ReadingSession: Hashable, Codable, Sendable {
    public var bookKey: BookKey
    public var deviceID: String
    public var startedAt: Date
    /// Active reading time in seconds, idle time excluded.
    public var activeDuration: TimeInterval
    public var pagesRead: Int
    public var startLocator: BookLocator
    public var endLocator: BookLocator

    public init(
        bookKey: BookKey,
        deviceID: String,
        startedAt: Date,
        activeDuration: TimeInterval,
        pagesRead: Int,
        startLocator: BookLocator,
        endLocator: BookLocator
    ) {
        self.bookKey = bookKey
        self.deviceID = deviceID
        self.startedAt = startedAt
        self.activeDuration = activeDuration
        self.pagesRead = pagesRead
        self.startLocator = startLocator
        self.endLocator = endLocator
    }
}

/// Stats for one book, derived from all devices' sessions.
public struct BookStats: Hashable, Sendable {
    public var totalReadingTime: TimeInterval
    public var startedAt: Date?
    public var finishedAt: Date?
    public var pagesRead: Int

    public init(sessions: [ReadingSession], finishedAt: Date? = nil) {
        totalReadingTime = sessions.reduce(0) { $0 + $1.activeDuration }
        pagesRead = sessions.reduce(0) { $0 + $1.pagesRead }
        startedAt = sessions.map(\.startedAt).min()
        self.finishedAt = finishedAt
    }

    /// Whole calendar days from start to finish, counting both days. `nil` until finished.
    public func daysToFinish(calendar: Calendar = .current) -> Int? {
        guard let startedAt, let finishedAt else { return nil }
        let days = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: startedAt),
            to: calendar.startOfDay(for: finishedAt)
        ).day ?? 0
        return max(days, 0) + 1
    }

    public var averageTimePerPage: TimeInterval? {
        pagesRead > 0 ? totalReadingTime / Double(pagesRead) : nil
    }
}

/// Reading speed for time-left estimates, from all sessions across all books and devices.
public enum ReadingSpeed {
    /// Used until there's enough reading data.
    public static let defaultTimePerPage: TimeInterval = 90
    /// Minimum pages read before the measured speed replaces the default.
    public static let minimumPagesForMeasurement = 20

    public static func averageTimePerPage(from sessions: [ReadingSession]) -> TimeInterval {
        let pages = sessions.reduce(0) { $0 + $1.pagesRead }
        guard pages >= minimumPagesForMeasurement else { return defaultTimePerPage }
        return sessions.reduce(0) { $0 + $1.activeDuration } / Double(pages)
    }

    public static func timeLeft(remainingPages: Int, sessions: [ReadingSession]) -> TimeInterval {
        Double(max(remainingPages, 0)) * averageTimePerPage(from: sessions)
    }
}
