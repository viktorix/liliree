import Core
import Foundation
@preconcurrency import ReadiumShared

/// Supplies this device's identity, waiting until it's known. Sync can't start before the
/// iPhone's first unlock after a restart; saves wait for the real ID rather than use a stand-in.
public typealias DeviceProvider = @MainActor () async -> DeviceIdentity

/// Reading position for one open book: what to open at, whether to offer another device's
/// position, and saving.
///
/// Open flow:
/// 1. `pullOnOpen` first. It can restore a position (no prompt) or return one to offer.
/// 2. Then the saved position is the start position.
/// 3. An offered position becomes a "Go there?" prompt after the book opens.
///
/// Every wait is bounded, so the book opens even while sync is still starting. What arrives
/// late is still used: see `Opening`.
@MainActor
final class ReadingPosition {
    struct Opening {
        /// Where to open, from this device's saved position.
        var start: ReadingProgress?
        /// Another device's position to offer.
        var offer: ReadingProgress?
        /// Still running when opening stopped waiting for it. Its result can be offered later.
        var latePull: Task<ReadingProgress?, Never>?
        /// This device's saved position, still being read when the book opened at the start.
        var lateStart: Task<ReadingProgress?, Never>?
    }

    let key: BookKey
    private let device: DeviceProvider
    private let sync: any ProgressSyncService
    /// Saves run one after another, so a page turn made while sync is starting can't land
    /// after a later one.
    private var lastSave: Task<Void, Never>?

    init(key: BookKey, device: @escaping DeviceProvider, sync: any ProgressSyncService) {
        self.key = key
        self.device = device
        self.sync = sync
    }

    /// Opening waits this long for the server before using what's on this device.
    static let pullTimeout: Duration = .seconds(3)
    /// After the server check gave up, how long to wait for this device's saved position. It's
    /// local and normally instant; it only waits while sync is still starting.
    static let localTimeout: Duration = .seconds(1)

    func open(timeout: Duration = pullTimeout, localTimeout: Duration = localTimeout) async -> Opening {
        let sync = sync
        let key = key
        // Offline and server problems open from this device's position, without a prompt.
        let pull = Task { (try? await sync.pullOnOpen(for: key)) ?? nil }
        let pulled = await Self.result(of: pull, within: timeout)
        // Read after the pull, which can restore a position.
        let read = Task { (try? await sync.progress(for: key)) ?? nil }
        let start = await Self.result(of: read, within: pulled == nil ? localTimeout : timeout)
        var opening = Opening()
        switch pulled {
        case let .some(offer): opening.offer = offer
        case .none: opening.latePull = pull
        }
        switch start {
        case let .some(start): opening.start = start
        case .none: opening.lateStart = read
        }
        return opening
    }

    /// The book's metadata override, waiting at most `timeout`. A late value comes in the task.
    func metadataOverride(timeout: Duration = pullTimeout) async -> (MetadataOverride?, late: Task<MetadataOverride?, Never>?) {
        let sync = sync
        let key = key
        let read = Task { (try? await sync.metadataOverride(for: key)) ?? nil }
        switch await Self.result(of: read, within: timeout) {
        case let .some(value): return (value, nil)
        case .none: return (nil, read)
        }
    }

    /// A late pull's result, as a position to offer: a prompt it returned, or a position it
    /// restored from another device after the book had already opened without one.
    func offer(afterLatePull offer: ReadingProgress?, openedAt start: ReadingProgress?) async -> ReadingProgress? {
        if let offer { return offer }
        guard start == nil, let restored = (try? await sync.progress(for: key)) ?? nil else { return nil }
        let device = await device()
        return restored.deviceID == device.id ? nil : restored
    }

    /// "Go there": after navigating, saves the position as this device's, newest.
    func accept(_ offer: ReadingProgress, at locator: BookLocator) {
        enqueue(locator, percent: locator.locations.totalProgression ?? offer.percent,
                positionIndex: locator.locations.position ?? offer.positionIndex, at: .now)
    }

    /// Saves a page turn, timestamped now even if the device ID arrives later.
    func save(_ locator: BookLocator) {
        enqueue(locator, percent: locator.locations.totalProgression ?? 0, positionIndex: locator.locations.position, at: .now)
    }

    /// Waits for every save so far.
    func saved() async {
        await lastSave?.value
    }

    private func enqueue(_ locator: BookLocator, percent: Double, positionIndex: Int?, at date: Date) {
        let previous = lastSave
        let sync = sync
        let key = key
        let device = device
        lastSave = Task { @MainActor in
            await previous?.value
            let identity = await device()
            try? await sync.save(ReadingProgress(
                bookKey: key, locator: locator, percent: percent, positionIndex: positionIndex,
                updatedAt: date, deviceName: identity.name, deviceID: identity.id
            ))
        }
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

    var hasMoved: Bool { moved }

    /// The book moved to its saved position after opening (the position arrived late). That
    /// position is the new opening position: reaching it is not a move.
    mutating func reopen(at start: BookLocator, now: Date = .now) {
        guard !moved else { return }
        self.start = start
        openedAt = now
        baseline = nil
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
    /// located by its total progression. So is a locator whose `href` isn't in this
    /// publication's reading order, or that Readium can't read: an imported `href` worked out
    /// from the file may not match, and Readium would otherwise open the book at the start.
    /// `nil` if it can't be resolved.
    func resolve(_ locator: BookLocator) async -> Locator? {
        if let progression = locator.unresolvedTotalProgression {
            return await locate(totalProgression: progression)
        }
        if let converted = (try? Locator(locator)) ?? nil,
           readingOrder.contains(where: { $0.url().isEquivalentTo(converted.href) }) {
            return converted
        }
        guard let progression = locator.locations.totalProgression else { return nil }
        return await locate(totalProgression: progression)
    }

    private func locate(totalProgression progression: Double) async -> Locator? {
        guard (0 ... 1).contains(progression) else { return nil }
        return await locate(progression: progression)
    }
}
