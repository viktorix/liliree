import Core
import Foundation
@preconcurrency import ReadiumShared

/// Reading position for one open book: what to open at, whether to offer another device's
/// position, and saving.
///
/// Open flow:
/// 1. `pullOnOpen` first. It can restore a position (no prompt) or return one to offer.
/// 2. Then the saved position is the start position.
/// 3. An offered position becomes a "Go there?" prompt after the book opens.
@MainActor
final class ReadingPosition {
    struct Opening {
        /// Where to open, from this device's saved position.
        var start: ReadingProgress?
        /// Another device's position to offer.
        var offer: ReadingProgress?
        /// Still running when opening stopped waiting for it. Its result can be offered later.
        var latePull: Task<ReadingProgress?, Never>?
    }

    let key: BookKey
    let device: DeviceIdentity
    private let sync: any ProgressSyncService

    init(key: BookKey, device: DeviceIdentity, sync: any ProgressSyncService) {
        self.key = key
        self.device = device
        self.sync = sync
    }

    /// Opening waits this long for the server before using what's on this device.
    static let pullTimeout: Duration = .seconds(3)

    func open(timeout: Duration = pullTimeout) async -> Opening {
        let sync = sync
        let key = key
        // Offline and server problems open from this device's position, without a prompt.
        let pull = Task { (try? await sync.pullOnOpen(for: key)) ?? nil }
        let pulled = await Self.result(of: pull, within: timeout)
        let start = (try? await sync.progress(for: key)) ?? nil
        switch pulled {
        case let .some(offer):
            return Opening(start: start, offer: offer)
        case .none:
            return Opening(start: start, offer: nil, latePull: pull)
        }
    }

    /// A late pull's result, as a position to offer: a prompt it returned, or a position it
    /// restored from another device after the book had already opened without one.
    func offer(afterLatePull offer: ReadingProgress?, openedAt start: ReadingProgress?) async -> ReadingProgress? {
        if let offer { return offer }
        guard start == nil, let restored = (try? await sync.progress(for: key)) ?? nil,
              restored.deviceID != device.id else { return nil }
        return restored
    }

    /// "Go there": after navigating, saves the position as this device's, newest.
    func accept(_ offer: ReadingProgress, at locator: BookLocator) async throws {
        try await sync.save(ReadingProgress(
            bookKey: key,
            locator: locator,
            percent: locator.locations.totalProgression ?? offer.percent,
            positionIndex: locator.locations.position ?? offer.positionIndex,
            updatedAt: .now,
            deviceName: device.name,
            deviceID: device.id
        ))
    }

    /// Saves a page turn.
    func save(_ locator: BookLocator) async throws {
        try await sync.save(ReadingProgress(
            bookKey: key,
            locator: locator,
            percent: locator.locations.totalProgression ?? 0,
            positionIndex: locator.locations.position,
            updatedAt: .now,
            deviceName: device.name,
            deviceID: device.id
        ))
    }

    /// The task's result, or `nil` if it takes longer than `timeout`. The task keeps running.
    static func result<T: Sendable>(of task: Task<T, Never>, within timeout: Duration) async -> T? {
        let race = Race<T>()
        return await withCheckedContinuation { continuation in
            race.start(continuation)
            Task { race.finish(await task.value) }
            Task {
                try? await Task.sleep(for: timeout)
                race.finish(nil)
            }
        }
    }

    /// Resumes once, with whichever finishes first.
    private final class Race<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T?, Never>?

        func start(_ continuation: CheckedContinuation<T?, Never>) {
            lock.withLock { self.continuation = continuation }
        }

        func finish(_ value: T?) {
            let continuation = lock.withLock {
                defer { self.continuation = nil }
                return self.continuation
            }
            continuation?.resume(returning: value)
        }
    }
}

// MARK: Prompt

enum ResumePrompt {
    /// "You're on page 212 on iPad. Go there?", or "You're at 42% on iPad. Go there?" without a page.
    static func message(for offer: ReadingProgress) -> String {
        if let page = offer.positionIndex {
            return String(localized: "You're on page \(page) on \(offer.deviceName). Go there?", bundle: .module)
        }
        let percent = offer.percent.formatted(.percent.precision(.fractionLength(0)))
        return String(localized: "You're at \(percent) on \(offer.deviceName). Go there?", bundle: .module)
    }
}

// MARK: Saving

/// Saves only positions the reader moved to.
///
/// Readium reports the opening position, sometimes after an in-between location while it
/// restores, and again after layout changes. Saving those would give an old position a new
/// timestamp and, at the next sync, replace a newer position from another device that the
/// reader chose not to go to. Reports of the opening position, and any report in the first
/// moments after opening, only set the baseline; after that, nothing is saved until a report
/// differs from it.
struct ProgressSaveGate {
    static let settleTime: TimeInterval = 1.5

    private var openedAt: Date?
    /// The position the book opened at. Reaching it is never a move, however late it's reported.
    private var start: BookLocator?
    private var baseline: BookLocator?
    private var moved = false

    init(openedAt: Date? = nil, start: BookLocator? = nil) {
        self.openedAt = openedAt
        self.start = start
    }

    mutating func shouldSave(_ locator: BookLocator, at now: Date = .now) -> Bool {
        if moved { return true }
        if let start, Self.samePlace(start, locator) {
            baseline = locator
            return false
        }
        if let openedAt, now.timeIntervalSince(openedAt) < Self.settleTime {
            baseline = locator
            return false
        }
        guard let baseline else {
            baseline = locator
            return false
        }
        if Self.samePlace(baseline, locator) { return false }
        moved = true
        return true
    }

    static func samePlace(_ a: BookLocator, _ b: BookLocator) -> Bool {
        // Readium positions are coarse: several pages can share one, so progression decides too.
        guard a.href == b.href, a.locations.position == b.locations.position else { return false }
        return abs((a.locations.progression ?? 0) - (b.locations.progression ?? 0)) < 0.0001
    }
}

// MARK: Resolving

extension Publication {
    /// A Readium locator for a saved position. A percent-only position (from an import) is
    /// located by its total progression. `nil` if it can't be resolved.
    func resolve(_ locator: BookLocator) async -> Locator? {
        if let progression = locator.unresolvedTotalProgression {
            guard (0 ... 1).contains(progression) else { return nil }
            return await locate(progression: progression)
        }
        return (try? Locator(locator)) ?? nil
    }
}
