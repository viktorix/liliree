import Core
import CoreMocks
import Foundation
@preconcurrency import ReadiumShared
import Testing
@testable import ReaderUI

private let phone = DeviceIdentity(id: "sample-iphone", name: "iPhone")

private func offer(page: Int?, percent: Double, device: String = "iPad") -> ReadingProgress {
    ReadingProgress(
        bookKey: BookKey(rawValue: "aa"), locator: .init(totalProgression: percent),
        percent: percent, positionIndex: page, updatedAt: .now, deviceName: device, deviceID: "ipad"
    )
}

@MainActor
@Suite struct ReadingPositionTests {
    let key = SampleBooks.downloaded[0].key!

    @Test func promptUsesPageWhenKnown() {
        #expect(ResumePrompt.message(for: offer(page: 212, percent: 0.44)) == "You're on page 212 on iPad. Go there?")
    }

    @Test func promptUsesPercentWithoutPage() {
        #expect(ResumePrompt.message(for: offer(page: nil, percent: 0.42)) == "You're at 42% on iPad. Go there?")
    }

    @Test func openOffersFurtherPositionAndStartsFromLocal() async {
        let sync = MockProgressSyncService.phase2Preview()
        let opening = await ReadingPosition(key: key, device: { phone }, sync: sync).open()
        #expect(opening.start?.percent == 0.2)
        #expect(opening.offer?.deviceName == "Viktor's iPad")
        #expect(opening.offer.map(ResumePrompt.message) == "You're on page 7 on Viktor's iPad. Go there?")
    }

    @Test func goThereSavesAFreshPositionAsThisDevice() async throws {
        let sync = MockProgressSyncService.phase2Preview()
        let position = ReadingPosition(key: key, device: { phone }, sync: sync)
        let opening = await position.open()
        let offered = try #require(opening.offer)
        let before = Date.now
        position.accept(offered, at: offered.locator)
        await position.saved()
        let saved = try #require(try await sync.progress(for: key))
        #expect(saved.locator == offered.locator)
        #expect(saved.percent == 0.75)
        #expect(saved.deviceID == phone.id)
        #expect(saved.deviceName == "iPhone")
        #expect(saved.updatedAt >= before)
        #expect(saved.updatedAt > offered.updatedAt)
    }

    @Test func staySavesNothing() async throws {
        let sync = MockProgressSyncService.phase2Preview()
        let before = try await sync.progress(for: key)
        _ = await ReadingPosition(key: key, device: { phone }, sync: sync).open()
        // "Stay" only dismisses the prompt.
        #expect(try await sync.progress(for: key) == before)
    }

    @Test func offlineOpensFromLocalWithoutPrompt() async {
        let sync = MockProgressSyncService.phase2Preview()
        await sync.setFailure(.offline)
        let opening = await ReadingPosition(key: key, device: { phone }, sync: sync).open()
        #expect(opening.offer == nil)
    }

    @Test func slowServerDoesNotHoldTheBookAndOffersLater() async throws {
        let slow = SlowPull(offer: offer(page: 9, percent: 0.9))
        let position = ReadingPosition(key: key, device: { phone }, sync: slow.service)
        await slow.service.save(slow.local)
        let opening = await position.open(timeout: .milliseconds(50))
        #expect(opening.offer == nil)
        #expect(opening.start == slow.local)
        let late = try #require(opening.latePull)
        let pulled = await late.value
        #expect(await position.offer(afterLatePull: pulled, openedAt: opening.start)?.positionIndex == 9)
    }

    // MARK: Sync still starting (device ID not readable yet)

    @Test func pageTurnBeforeTheDeviceIsKnownIsSavedWithTheRealIDInOrder() async throws {
        let sync = MockProgressSyncService()
        let gate = DeviceGate()
        let position = ReadingPosition(key: key, device: { await gate.device() }, sync: sync)
        let first = BookLocator(href: "c1.xhtml", type: "application/xhtml+xml", locations: .init(progression: 0.2, totalProgression: 0.1))
        let second = BookLocator(href: "c1.xhtml", type: "application/xhtml+xml", locations: .init(progression: 0.4, totalProgression: 0.2))
        let before = Date.now
        position.save(first)
        position.save(second)
        try await Task.sleep(for: .milliseconds(50))
        #expect(try await sync.progress(for: key) == nil)

        gate.open(with: phone)
        await position.saved()
        let saved = try #require(try await sync.progress(for: key))
        // The later page turn wins, stamped when it happened, with the real device.
        #expect(saved.locator == second)
        #expect(saved.deviceID == phone.id)
        #expect(saved.deviceName == "iPhone")
        #expect(saved.updatedAt >= before && saved.updatedAt < gate.openedAt!)
    }

    @Test func openingWhileSyncIsStartingDoesNotHang() async throws {
        let sync = PendingSync()
        let position = ReadingPosition(key: key, device: { phone }, sync: sync)
        let clock = ContinuousClock()
        let started = clock.now
        let opening = await position.open(timeout: .milliseconds(100), localTimeout: .milliseconds(100))
        let (override, lateOverride) = await position.metadataOverride(timeout: .milliseconds(100))
        // "Doesn't hang": three 100 ms waits, not the pending sync. The limit leaves room for a
        // loaded CI runner, where the waits' timers can be scheduled late.
        #expect(clock.now - started < .seconds(10))
        #expect(opening.start == nil && opening.offer == nil && override == nil)
        // Opens at the start; the saved position and metadata still arrive afterwards.
        let saved = ReadingProgress(bookKey: key, locator: .init(totalProgression: 0.5), percent: 0.5,
                                    updatedAt: .now, deviceName: "iPhone", deviceID: phone.id)
        await sync.start(with: saved)
        #expect(await opening.lateStart?.value == saved)
        #expect(await opening.latePull?.value == nil)
        #expect(await lateOverride?.value?.readingMode == .scroll)
    }

    @Test func lateStartPositionIsNotSavedAgainWhenTheBookMovesToIt() {
        let opened = Date(timeIntervalSince1970: 1_000)
        var gate = ProgressSaveGate(openedAt: opened)
        let chapterStart = BookLocator(href: "c1.xhtml", type: "application/xhtml+xml", locations: .init(progression: 0, position: 1))
        let saved = BookLocator(href: "c2.xhtml", type: "application/xhtml+xml", locations: .init(progression: 0.5, position: 9))
        let next = BookLocator(href: "c2.xhtml", type: "application/xhtml+xml", locations: .init(progression: 0.6, position: 9))
        let atStart = gate.shouldSave(chapterStart, at: opened.addingTimeInterval(0.2))
        gate.reopen(at: saved, now: opened.addingTimeInterval(4))
        let results = [atStart, gate.shouldSave(saved, at: opened.addingTimeInterval(4.1)),
                       gate.shouldSave(saved, at: opened.addingTimeInterval(8)), gate.shouldSave(next, at: opened.addingTimeInterval(9))]
        #expect(results == [false, false, false, true])
    }

    @Test func timeoutReturnsFinishedResults() async {
        let task = Task { 5 }
        #expect(await ReadingPosition.result(of: task, within: .seconds(5)) == 5)
        let slow = Task { () -> Int in try? await Task.sleep(for: .seconds(5)); return 1 }
        #expect(await ReadingPosition.result(of: slow, within: .milliseconds(20)) == nil)
        slow.cancel()
    }

    // MARK: Saving

    @Test func openingPositionIsNotSavedUntilTheReaderMoves() {
        var gate = ProgressSaveGate()
        let first = BookLocator(href: "c1.xhtml", type: "application/xhtml+xml", locations: .init(progression: 0, totalProgression: 0.1, position: 3))
        var relaid = first
        relaid.locations.totalProgression = 0.1000001
        let next = BookLocator(href: "c1.xhtml", type: "application/xhtml+xml", locations: .init(progression: 0.2, totalProgression: 0.12, position: 4))
        // Same Readium position, next page: still a move.
        var samePositionNextPage = first
        samePositionNextPage.locations.progression = 0.2
        var other = ProgressSaveGate()
        let samePosition = [first, samePositionNextPage].map { other.shouldSave($0) }
        #expect(samePosition == [false, true])
        let results = [first, relaid, next, first].map { gate.shouldSave($0) }
        // Going back after a move is a move too.
        #expect(results == [false, false, true, true])
    }

    @Test func reportsWhileTheBookSettlesAreNotSaved() {
        let opened = Date(timeIntervalSince1970: 1_000)
        var gate = ProgressSaveGate(openedAt: opened)
        let chapterStart = BookLocator(href: "c1.xhtml", type: "application/xhtml+xml", locations: .init(progression: 0, position: 1))
        let restored = BookLocator(href: "c1.xhtml", type: "application/xhtml+xml", locations: .init(progression: 0.2, position: 1))
        let nextPage = BookLocator(href: "c1.xhtml", type: "application/xhtml+xml", locations: .init(progression: 0.4, position: 1))
        let results = [
            gate.shouldSave(chapterStart, at: opened.addingTimeInterval(0.1)),
            gate.shouldSave(restored, at: opened.addingTimeInterval(0.3)),
            gate.shouldSave(restored, at: opened.addingTimeInterval(3)),
            gate.shouldSave(nextPage, at: opened.addingTimeInterval(5)),
        ]
        #expect(results == [false, false, false, true])
    }

    @Test func lateReportOfTheOpeningPositionIsNotSaved() {
        let opened = Date(timeIntervalSince1970: 1_000)
        let restored = BookLocator(href: "c1.xhtml", type: "application/xhtml+xml", locations: .init(progression: 0.2, position: 1))
        var gate = ProgressSaveGate(openedAt: opened, start: restored)
        let chapterStart = BookLocator(href: "c1.xhtml", type: "application/xhtml+xml", locations: .init(progression: 0, position: 1))
        let nextPage = BookLocator(href: "c1.xhtml", type: "application/xhtml+xml", locations: .init(progression: 0.4, position: 1))
        let results = [
            gate.shouldSave(chapterStart, at: opened.addingTimeInterval(1)),
            gate.shouldSave(restored, at: opened.addingTimeInterval(4)),
            gate.shouldSave(nextPage, at: opened.addingTimeInterval(6)),
        ]
        #expect(results == [false, false, true])
    }

    // MARK: Percent-only

    @Test func percentOnlyPositionResolvesWithReadium() async throws {
        let publication = try await PublicationLoader().open(fileAt: SampleBooks.epubURL)
        let resolved = try #require(await publication.resolve(BookLocator(totalProgression: 0.75)))
        #expect(!resolved.href.string.isEmpty)
        #expect(resolved.locations.totalProgression != nil)
        let start = try #require(await publication.resolve(BookLocator(totalProgression: 0)))
        #expect(start.href.isEquivalentTo(publication.readingOrder[0].url()))
    }

    @Test func unresolvablePercentOpensAtTheStart() async throws {
        let publication = try await PublicationLoader().open(fileAt: SampleBooks.epubURL)
        #expect(await publication.resolve(BookLocator(totalProgression: 1.5)) == nil)
    }

    @Test func fullLocatorsPassThrough() async throws {
        let publication = try await PublicationLoader().open(fileAt: SampleBooks.epubURL)
        let last = try #require(try await publication.positions().get().last)
        #expect(await publication.resolve(try BookLocator(last)) == last)
    }

    // MARK: Imported positions (built by hand: ReaderUI doesn't depend on MoonImport)

    @Test func importedPDFPageOpensOnThatPage() async throws {
        let publication = try await PublicationLoader().open(fileAt: SampleBooks.pdfURL)
        let imported = BookLocator(href: "publication.pdf", type: "application/pdf", locations: .init(totalProgression: 0.5, position: 2))
        // The importer's href is the one Readium uses, so the page isn't left to the fallback.
        let hrefs = publication.readingOrder.map { $0.url().string }
        let converted = try #require(try Locator(imported))
        #expect(
            publication.readingOrder.contains { $0.url().isEquivalentTo(converted.href) },
            "Reading order hrefs: \(hrefs)"
        )
        let resolved = try #require(await publication.resolve(imported))
        #expect(resolved.href.isEquivalentTo(converted.href))
        #expect(resolved.locations.position == 2)
    }

    @Test func importedEPUBPercentOpensNearIt() async throws {
        let publication = try await PublicationLoader().open(fileAt: SampleBooks.epubURL)
        let resolved = try #require(await publication.resolve(BookLocator(totalProgression: 0.42)))
        #expect(publication.readingOrder.contains { $0.url().isEquivalentTo(resolved.href) })
        let total = try #require(resolved.locations.totalProgression)
        #expect(abs(total - 0.42) < 0.05, "Resolved at \(total)")
    }

    // MARK: Unknown href

    @Test func unknownHrefFallsBackToTotalProgression() async throws {
        let publication = try await PublicationLoader().open(fileAt: SampleBooks.epubURL)
        let imported = BookLocator(
            href: "OEBPS/missing-chapter.xhtml", type: "application/xhtml+xml",
            locations: .init(progression: 0.3, totalProgression: 0.75)
        )
        let resolved = try #require(await publication.resolve(imported))
        let expected = try #require(await publication.locate(progression: 0.75))
        #expect(resolved.href.isEquivalentTo(expected.href))
        #expect(publication.readingOrder.contains { $0.url().isEquivalentTo(resolved.href) })
    }

    @Test func unknownHrefWithoutTotalProgressionIsNil() async throws {
        let publication = try await PublicationLoader().open(fileAt: SampleBooks.epubURL)
        let imported = BookLocator(
            href: "OEBPS/missing-chapter.xhtml", type: "application/xhtml+xml",
            locations: .init(progression: 0.3)
        )
        #expect(await publication.resolve(imported) == nil)
    }

    @Test func unknownHrefWithOutOfRangeTotalProgressionIsNil() async throws {
        let publication = try await PublicationLoader().open(fileAt: SampleBooks.epubURL)
        let imported = BookLocator(
            href: "OEBPS/missing-chapter.xhtml", type: "application/xhtml+xml",
            locations: .init(totalProgression: 1.5)
        )
        #expect(await publication.resolve(imported) == nil)
    }

    @Test func knownHrefIsUnchanged() async throws {
        let publication = try await PublicationLoader().open(fileAt: SampleBooks.epubURL)
        let position = try #require(try await publication.positions().get().first)
        var locator = try BookLocator(position)
        // A total progression that points elsewhere must not move a valid locator.
        locator.locations.totalProgression = 0.9
        let resolved = try #require(await publication.resolve(locator))
        #expect(resolved.href.isEquivalentTo(position.href))
        #expect(resolved.locations.totalProgression == 0.9)
    }
}

/// A sync service whose `pullOnOpen` takes a while.
private struct SlowPull {
    let local = ReadingProgress(
        bookKey: SampleBooks.downloaded[0].key!, locator: .init(totalProgression: 0.1),
        percent: 0.1, updatedAt: Date(timeIntervalSince1970: 1_000), deviceName: "iPhone", deviceID: "sample-iphone"
    )
    let service: SlowService

    init(offer: ReadingProgress) {
        service = SlowService(offer: offer)
    }

    actor SlowService: ProgressSyncService {
        let offer: ReadingProgress
        let inner = MockProgressSyncService()
        init(offer: ReadingProgress) { self.offer = offer }

        func save(_ progress: ReadingProgress) async { try? await inner.save(progress) }

        func pullOnOpen(for bookKey: BookKey) async throws -> ReadingProgress? {
            try await Task.sleep(for: .milliseconds(300))
            return offer
        }

        func register(_ identities: [BookIdentity]) async throws {}
        func relinkCandidates(for identity: BookIdentity) async throws -> [RelinkCandidate] { [] }
        func hasSyncedData(for bookKey: BookKey) async throws -> Bool { false }
        func relink(_ newKey: BookKey, continuing previousKey: BookKey) async throws {}
        func progress(for bookKey: BookKey) async throws -> ReadingProgress? { try await inner.progress(for: bookKey) }
        func pullOnLaunch() async throws {}
        func flush() async throws {}
        func library() async throws -> SyncedLibrary? { nil }
        func save(_ library: SyncedLibrary) async throws {}
        func settings() async throws -> SyncedReaderSettings? { nil }
        func save(_ settings: SyncedReaderSettings) async throws {}
        func applyImport(_ selection: ImportSelection) async throws -> Bool { false }
        func marker(for bookKey: BookKey) async throws -> StopMarker? { nil }
        func save(_ marker: StopMarker) async throws {}
        func removeMarker(for bookKey: BookKey) async throws {}
        func metadataOverride(for bookKey: BookKey) async throws -> MetadataOverride? { nil }
        func save(_ override: MetadataOverride) async throws {}
        func sessions(for bookKey: BookKey) async throws -> [ReadingSession] { [] }
        func append(_ session: ReadingSession) async throws {}
        func collections() async throws -> [BookCollection] { [] }
        func save(_ collections: [BookCollection]) async throws {}
    }
}

/// A device ID that becomes known when the test says so.
@MainActor
private final class DeviceGate {
    private var identity: DeviceIdentity?
    private var waiters: [CheckedContinuation<DeviceIdentity, Never>] = []
    private(set) var openedAt: Date?

    func device() async -> DeviceIdentity {
        if let identity { return identity }
        return await withCheckedContinuation { waiters.append($0) }
    }

    func open(with identity: DeviceIdentity) {
        self.identity = identity
        openedAt = .now
        waiters.forEach { $0.resume(returning: identity) }
        waiters = []
    }
}

/// Sync that hasn't started: every call waits until `start(with:)`, like the app's proxy
/// before the device ID can be read.
private actor PendingSync: ProgressSyncService {
    private var progress: ReadingProgress?
    private var started = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func start(with progress: ReadingProgress) {
        self.progress = progress
        started = true
        waiters.forEach { $0.resume() }
        waiters = []
    }

    private func ready() async {
        if started { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func progress(for bookKey: BookKey) async throws -> ReadingProgress? { await ready(); return progress }
    func pullOnOpen(for bookKey: BookKey) async throws -> ReadingProgress? { await ready(); return nil }
    func metadataOverride(for bookKey: BookKey) async throws -> MetadataOverride? {
        await ready()
        return MetadataOverride(bookKey: bookKey, readingMode: .scroll, updatedAt: .now)
    }
    func save(_ progress: ReadingProgress) async throws { await ready(); self.progress = progress }

    func register(_ identities: [BookIdentity]) async throws {}
    func relinkCandidates(for identity: BookIdentity) async throws -> [RelinkCandidate] { [] }
    func hasSyncedData(for bookKey: BookKey) async throws -> Bool { true }
    func relink(_ newKey: BookKey, continuing previousKey: BookKey) async throws {}
    func pullOnLaunch() async throws {}
    func flush() async throws {}
    func library() async throws -> SyncedLibrary? { nil }
    func save(_ library: SyncedLibrary) async throws {}
    func settings() async throws -> SyncedReaderSettings? { nil }
    func save(_ settings: SyncedReaderSettings) async throws {}
    func applyImport(_ selection: ImportSelection) async throws -> Bool { false }
    func marker(for bookKey: BookKey) async throws -> StopMarker? { nil }
    func save(_ marker: StopMarker) async throws {}
    func removeMarker(for bookKey: BookKey) async throws {}
    func save(_ override: MetadataOverride) async throws {}
    func sessions(for bookKey: BookKey) async throws -> [ReadingSession] { [] }
    func append(_ session: ReadingSession) async throws {}
    func collections() async throws -> [BookCollection] { [] }
    func save(_ collections: [BookCollection]) async throws {}
}
