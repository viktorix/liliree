import Core
import CoreMocks
import Foundation
import Security
import SyncEngine
import Testing
@testable import LibraryUI

private let account = CloudAccount(provider: .nextcloud, serverURL: URL(string: "https://cloud.example.com")!, loginName: "reader")
private let phone = DeviceIdentity(id: "0F8B1C4E-2D7A-4E59-9B3C-6A1D2E3F4A5B", name: "iPhone")
private let tablet = DeviceIdentity(id: "7C2D9E1F-3A4B-4C5D-8E6F-1A2B3C4D5E6F", name: "iPad")
private let key = BookKey(rawValue: String(repeating: "ab", count: 32))

private func progress(_ percent: Double, at date: Date, device: DeviceIdentity = phone) -> ReadingProgress {
    ReadingProgress(
        bookKey: key,
        locator: BookLocator(href: "c1.xhtml", type: "application/xhtml+xml", locations: .init(progression: percent, totalProgression: percent)),
        percent: percent, updatedAt: date, deviceName: device.name, deviceID: device.id
    )
}

private func temporaryDirectory() -> URL {
    URL.temporaryDirectory.appending(path: "SyncTests-\(UUID().uuidString)", directoryHint: .isDirectory)
}

private func engine(_ storage: any CloudFileService, _ device: DeviceIdentity, _ directory: URL) throws -> SyncEngine {
    try SyncEngine(storage: storage, configuration: SyncConfiguration(), device: device, localDirectory: directory)
}

private let makeEngine: SyncEngineFactory = { storage, configuration, device, directory in
    try SyncEngine(storage: storage, configuration: configuration, device: device, localDirectory: directory)
}

@MainActor
final class FakeBackground: BackgroundExecution {
    var begun: [Int] = []
    var ended: [Int] = []
    var expiration: (@MainActor () -> Void)?

    func begin(_ name: String, expiration: @escaping @MainActor () -> Void) -> Int {
        let id = begun.count + 1
        begun.append(id)
        self.expiration = expiration
        return id
    }

    func end(_ id: Int) { ended.append(id) }
}

private struct FailingIDStore: DeviceIDStore {
    func load() throws -> String? { nil }
    func save(_ id: String) throws { throw DeviceIDError.keychain(-34018) }
}

/// A Keychain that fails like the real one before the first unlock ("interaction not
/// allowed"), or with a real error, until told otherwise.
final class ScriptedIDStore: DeviceIDStore, @unchecked Sendable {
    enum State { case locked, broken, open }

    private let lock = NSLock()
    private var state: State
    private var id: String?
    private(set) var reads = 0

    init(_ state: State, id: String? = phone.id) {
        self.state = state
        self.id = id
    }

    func set(_ state: State) { lock.withLock { self.state = state } }

    func load() throws -> String? {
        try lock.withLock {
            reads += 1
            switch state {
            case .locked: throw DeviceIDError(errSecInteractionNotAllowed)
            case .broken: throw DeviceIDError(-34018)
            case .open: return id
            }
        }
    }

    func save(_ id: String) throws {
        try lock.withLock {
            guard state == .open else { throw DeviceIDError(errSecInteractionNotAllowed) }
            self.id = id
        }
    }
}

/// Whether protected data is available, switchable by a test.
@MainActor
final class ProtectedData {
    var available: Bool
    init(_ available: Bool) { self.available = available }
}

// MARK: Device identity

@Suite struct DeviceIdentityTests {
    @Test func sameIDAcrossLaunches() throws {
        let store = InMemoryDeviceIDStore()
        let first = try DeviceIdentity.current(store: store, name: "iPhone")
        let second = try DeviceIdentity.current(store: store, name: "iPhone")
        #expect(first.id == second.id)
        #expect(!first.id.isEmpty)
        #expect(UUID(uuidString: first.id) != nil)
    }

    @Test func newStoreGetsNewID() throws {
        let a = try DeviceIdentity.current(store: InMemoryDeviceIDStore(), name: "iPhone")
        let b = try DeviceIdentity.current(store: InMemoryDeviceIDStore(), name: "iPhone")
        #expect(a.id != b.id)
    }

    @Test func emptyStoredIDIsReplaced() throws {
        let store = InMemoryDeviceIDStore(id: "")
        let identity = try DeviceIdentity.current(store: store, name: "iPad")
        #expect(!identity.id.isEmpty)
        #expect(try store.load() == identity.id)
        #expect(identity.name == "iPad")
    }

    @Test func unsavableIDThrowsInsteadOfUsingATemporaryOne() {
        #expect(throws: DeviceIDError.self) { try DeviceIdentity.current(store: FailingIDStore(), name: "iPhone") }
    }
}

// MARK: Local directory

@Suite struct SyncDirectoryTests {
    @Test func storePathUsesHashesAndDeviceID() throws {
        let root = temporaryDirectory()
        let directory = SyncDirectory(root: root)
        let store = directory.store(account: account, folderPath: "/.liliree", device: phone)
        let relative = String(store.path.dropFirst(root.path.count))
        let components = relative.split(separator: "/").map(String.init)
        #expect(components.count == 3)
        #expect(components[0] == SyncDirectory.accountHash(account))
        #expect(components[1] == SyncDirectory.hash("/.liliree"))
        #expect(components[2] == phone.id)
        #expect(components[0].count == 64 && components[1].count == 64)
        #expect(!relative.contains("cloud.example.com"))
        #expect(!relative.contains("reader"))
        #expect(!relative.contains("liliree"))
    }

    @Test func storesDifferByAccountFolderAndDevice() {
        let directory = SyncDirectory(root: temporaryDirectory())
        let other = CloudAccount(provider: .nextcloud, serverURL: account.serverURL, loginName: "someone")
        let base = directory.store(account: account, folderPath: "/.liliree", device: phone)
        #expect(base != directory.store(account: other, folderPath: "/.liliree", device: phone))
        #expect(base != directory.store(account: account, folderPath: "/Sync", device: phone))
        #expect(base != directory.store(account: account, folderPath: "/.liliree", device: tablet))
        #expect(directory.localOnlyStore(device: phone).pathComponents.suffix(2) == ["local", phone.id])
    }

    @Test func rootIsExcludedFromBackup() throws {
        let directory = SyncDirectory(root: temporaryDirectory())
        try directory.prepare()
        let values = try directory.root.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
    }

    @Test func configurationDefaultsAndPersistsPerAccount() throws {
        let directory = SyncDirectory(root: temporaryDirectory())
        #expect(directory.configuration(for: account) == SyncConfiguration())
        try directory.save(SyncConfiguration(folderPath: "/Sync", syncTypography: true), for: account)
        #expect(directory.configuration(for: account).folderPath == "/Sync")
        let other = CloudAccount(provider: .nextcloud, serverURL: account.serverURL, loginName: "someone")
        #expect(directory.configuration(for: other) == SyncConfiguration())
    }
}

// MARK: Signed out → signed in

@Suite struct SignedOutCopyTests {
    let root = temporaryDirectory()

    @Test func signedOutSavesReachTheAccountAndUpload() async throws {
        let local = try engine(OfflineFileService(), phone, root.appending(path: "local"))
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        try await local.save(progress(0.4, at: date))
        try await local.save(StopMarker(bookKey: key, locator: progress(0.4, at: date).locator, createdAt: date))
        try await local.save(MetadataOverride(bookKey: key, readingMode: .scroll, updatedAt: date))
        let session = ReadingSession(bookKey: key, deviceID: phone.id, startedAt: date, activeDuration: 60, pagesRead: 3,
                                     startLocator: .init(totalProgression: 0.3), endLocator: .init(totalProgression: 0.4))
        try await local.append(session)
        try await local.flush() // Offline: stays queued, no error.

        let cloud = MockCloudFileService(includeSampleLibrary: false)
        let remote = try engine(cloud, phone, root.appending(path: "account"))
        let result = await LocalStoreTransfer.copyForward(
            from: local, to: remote, keys: [key], device: phone, recordURL: root.appending(path: "record.json"))
        #expect(result.failed == 0)
        #expect(try await remote.progress(for: key)?.updatedAt == date)
        #expect(try await remote.marker(for: key)?.createdAt == date)
        #expect(try await remote.metadataOverride(for: key)?.readingMode == .scroll)

        try await remote.flush()
        // Another device sees all of it.
        let other = try engine(cloud, tablet, root.appending(path: "tablet"))
        try await other.pullOnLaunch()
        #expect(try await other.progress(for: key)?.percent == 0.4)
        #expect(try await other.marker(for: key)?.createdAt == date)
        #expect(try await other.metadataOverride(for: key)?.readingMode == .scroll)
        #expect(try await other.sessions(for: key) == [session])
    }

    @Test func newerAccountPositionIsNotOverwritten() async throws {
        let local = try engine(OfflineFileService(), phone, root.appending(path: "local"))
        try await local.save(progress(0.2, at: Date(timeIntervalSince1970: 1_000)))
        let remote = try engine(MockCloudFileService(includeSampleLibrary: false), phone, root.appending(path: "account"))
        let newer = progress(0.7, at: Date(timeIntervalSince1970: 2_000), device: tablet)
        try await remote.save(newer)

        await LocalStoreTransfer.copyForward(from: local, to: remote, keys: [key], device: phone, recordURL: root.appending(path: "record.json"))
        #expect(try await remote.progress(for: key) == newer)
    }

    @Test func removedMarkerDoesNotComeBackAtTheNextSignIn() async throws {
        let local = try engine(OfflineFileService(), phone, root.appending(path: "local"))
        let date = Date(timeIntervalSince1970: 1_000)
        try await local.save(StopMarker(bookKey: key, locator: .init(totalProgression: 0.1), createdAt: date))
        let remote = try engine(MockCloudFileService(includeSampleLibrary: false), phone, root.appending(path: "account"))
        let record = root.appending(path: "record.json")

        await LocalStoreTransfer.copyForward(from: local, to: remote, keys: [key], device: phone, recordURL: record)
        try await remote.removeMarker(for: key)
        await LocalStoreTransfer.copyForward(from: local, to: remote, keys: [key], device: phone, recordURL: record)
        #expect(try await remote.marker(for: key) == nil)
    }

    @Test func signingOutSeedsBooksOnThisDeviceWithoutCopyingBack() async throws {
        let remote = try engine(MockCloudFileService(includeSampleLibrary: false), phone, root.appending(path: "account"))
        let far = progress(0.8, at: Date(timeIntervalSince1970: 2_000))
        try await remote.save(far)
        let local = try engine(OfflineFileService(), phone, root.appending(path: "local"))
        let record = root.appending(path: "record.json")

        await LocalStoreTransfer.seed(local, from: remote, keys: [key], recordURL: record)
        #expect(try await local.progress(for: key) == far)

        // Back at sign-in, the seeded copy isn't sent again; a later local save is.
        await LocalStoreTransfer.copyForward(from: local, to: remote, keys: [key], device: phone, recordURL: record)
        #expect(try await remote.progress(for: key) == far)
        let later = progress(0.85, at: Date(timeIntervalSince1970: 3_000))
        try await local.save(later)
        await LocalStoreTransfer.copyForward(from: local, to: remote, keys: [key], device: phone, recordURL: record)
        #expect(try await remote.progress(for: key) == later)
    }
}

// MARK: Two devices

@Suite struct TwoDeviceTests {
    @Test func furtherAheadPositionFromAnotherDeviceIsOffered() async throws {
        let root = temporaryDirectory()
        let cloud = MockCloudFileService(includeSampleLibrary: false)
        let ipad = try engine(cloud, tablet, root.appending(path: "ipad"))
        let iphone = try engine(cloud, phone, root.appending(path: "iphone"))
        try await iphone.save(progress(0.3, at: Date(timeIntervalSince1970: 1_000)))
        try await ipad.save(progress(0.6, at: Date(timeIntervalSince1970: 2_000), device: tablet))
        try await ipad.flush()

        let offer = try #require(try await iphone.pullOnOpen(for: key))
        #expect(offer.deviceName == "iPad")
        #expect(offer.percent == 0.6)
        // The local position stays until the reader accepts.
        #expect(try await iphone.progress(for: key)?.percent == 0.3)
    }
}

// MARK: Controller

@MainActor
@Suite struct SyncControllerTests {
    let root = temporaryDirectory()
    let cloud = MockCloudFileService(includeSampleLibrary: false)
    let background = FakeBackground()

    func makeController(
        deviceStore: any DeviceIDStore = InMemoryDeviceIDStore(id: phone.id),
        protectedData: ProtectedData = ProtectedData(true),
        storage: SyncStorageFactory? = nil
    ) -> SyncController {
        let cloud = cloud
        return SyncController(
            deviceStore: deviceStore,
            deviceName: phone.name,
            protectedDataAvailable: { protectedData.available },
            directory: SyncDirectory(root: root),
            makeEngine: makeEngine,
            storage: storage ?? { _, _ in cloud },
            background: background
        )
    }

    var localBook: Book {
        Book(key: key, source: .init(provider: .local, path: "Local/a.epub"), format: .epub, title: "A")
    }

    @Test func signedOutSavesPersistAndMoveToTheAccountAtSignIn() async throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        do {
            let controller = makeController()
            await controller.setAccount(nil, books: [localBook])
            try await controller.service.save(progress(0.4, at: date))
        }
        // Relaunch, still signed out: the position is still there.
        let controller = makeController()
        await controller.setAccount(nil, books: [localBook])
        #expect(try await controller.service.progress(for: key)?.updatedAt == date)

        await controller.setAccount(account, books: [localBook])
        #expect(try await controller.service.progress(for: key)?.updatedAt == date)
        await controller.flush()
        let stored = try await cloud.readFile(at: "/.liliree/progress/\(key.rawValue).json")
        #expect(String(decoding: stored, as: UTF8.self).contains(phone.id))
        #expect(controller.statusLines.isEmpty)
    }

    @Test func signedOutSaveForABookNoLongerInTheLibraryStillMovesToTheAccount() async throws {
        let controller = makeController()
        await controller.setAccount(nil, books: [])
        let saved = progress(0.6, at: Date(timeIntervalSince1970: 1_800_000_000))
        try await controller.service.save(saved)
        await controller.setAccount(account, books: [])
        #expect(try await controller.service.progress(for: key) == saved)
    }

    @Test func accountEngineFailureKeepsSavingAndSaysSo() async throws {
        struct Broken: Error, LocalizedError { var errorDescription: String? { "No password." } }
        let controller = makeController(storage: { _, _ in throw Broken() })
        await controller.setAccount(account, books: [])
        #expect(controller.statusLines == ["Sync isn't available: No password."])
        // Not a store that forgets: the save lands in the signed-out store.
        try await controller.service.save(progress(0.5, at: .now))
        #expect(try await controller.service.progress(for: key)?.percent == 0.5)
    }

    // MARK: Device ID before the first unlock

    @Test func saveMadeBeforeTheIDIsReadableIsPersistedOnceItIs() async throws {
        let store = ScriptedIDStore(.locked)
        let protectedData = ProtectedData(false)
        let controller = makeController(deviceStore: store, protectedData: protectedData)
        await controller.setAccount(account, books: [])
        #expect(controller.device == nil)
        // Launched before the first unlock: the Keychain isn't even tried, and nothing is shown.
        #expect(store.reads == 0)
        #expect(controller.statusLines.isEmpty)

        // A page turn while sync waits for the ID, stamped the way ReaderUI does it.
        let turned = Date(timeIntervalSince1970: 1_800_000_000)
        let save = Task { @MainActor in
            let device = await controller.waitForDevice()
            try await controller.service.save(ReadingProgress(
                bookKey: key, locator: .init(totalProgression: 0.3), percent: 0.3,
                updatedAt: turned, deviceName: device.name, deviceID: device.id))
        }

        // Protected data arrives, but the read races the unlock: still not a failure.
        protectedData.available = true
        await controller.retryDevice()
        #expect(controller.device == nil)
        #expect(controller.statusLines.isEmpty)

        store.set(.open)
        await controller.retryDevice()
        try await save.value
        #expect(controller.device?.id == phone.id)
        let saved = try #require(try await controller.service.progress(for: key))
        #expect(saved.updatedAt == turned)
        #expect(saved.deviceID == phone.id)
        await controller.flush()
        let uploaded = String(decoding: try await cloud.readFile(at: "/.liliree/progress/\(key.rawValue).json"), as: UTF8.self)
        #expect(uploaded.contains(phone.id))
        #expect(!uploaded.contains("unavailable"))
    }

    @Test func noSaveCarriesAPlaceholderID() async throws {
        let store = ScriptedIDStore(.locked, id: nil)
        let protectedData = ProtectedData(false)
        let controller = makeController(deviceStore: store, protectedData: protectedData)
        await controller.setAccount(nil, books: [])
        let waiting = Task { @MainActor in await controller.waitForDevice() }
        try await Task.sleep(for: .milliseconds(100))
        // No ID was invented while locked.
        #expect(controller.device == nil)

        protectedData.available = true
        store.set(.open)
        await controller.retryDevice()
        let device = await waiting.value
        #expect(UUID(uuidString: device.id) != nil)
        #expect(try store.load() == device.id)
    }

    @Test func readsWhileTheIDIsPendingFinishOnceItIsReadable() async throws {
        let store = ScriptedIDStore(.locked)
        let protectedData = ProtectedData(false)
        let controller = makeController(deviceStore: store, protectedData: protectedData)
        await controller.setAccount(nil, books: [])
        let read = Task { try await controller.service.progress(for: key) }
        protectedData.available = true
        store.set(.open)
        await controller.retryDevice()
        #expect(try await read.value == nil)
    }

    @Test func realKeychainErrorShowsTheSettingsMessageAndRetries() async throws {
        let store = ScriptedIDStore(.broken)
        let controller = makeController(deviceStore: store)
        await controller.setAccount(account, books: [])
        #expect(controller.statusLines.first?.hasPrefix("Sync isn't available") == true)
        #expect(controller.device == nil)

        // The next activation tries again.
        store.set(.open)
        await controller.retryDevice()
        #expect(controller.statusLines.isEmpty)
        try await controller.service.save(progress(0.5, at: .now))
        #expect(try await controller.service.progress(for: key)?.percent == 0.5)
    }

    @Test func newerSchemaOnServerAsksForAnUpdate() async throws {
        let newer = #"{"schemaVersion":99,"identity":null,"value":{"bookKey":"\#(key.rawValue)","locator":{"href":"","type":"","locations":{"totalProgression":0.1}},"percent":0.1,"updatedAt":"2020-01-01T00:00:00.000Z","deviceName":"iPad","deviceID":"\#(tablet.id)"}}"#
        await cloud.addFile("/.liliree/progress/\(key.rawValue).json", data: Data(newer.utf8))
        let controller = makeController()
        await controller.setAccount(account, books: [])
        await controller.launchPull?.value
        try await controller.service.save(progress(0.5, at: .now))
        await controller.flush()
        #expect(controller.needsUpdate)
        #expect(controller.statusLines == ["Update Liliree to keep syncing."])
    }

    @Test func offlineFlushIsQuiet() async throws {
        let controller = makeController()
        await controller.setAccount(account, books: [])
        try await controller.service.save(progress(0.5, at: .now))
        await cloud.setFailure(.offline)
        await controller.flush()
        #expect(controller.statusLines.isEmpty)
    }

    @Test func backgroundFlushEndsItsTaskOnce() async throws {
        let controller = makeController()
        await controller.setAccount(account, books: [])
        controller.flushInBackground()
        #expect(background.begun == [1])
        // The system's time runs out before the flush returns; ending again later does nothing.
        background.expiration?()
        #expect(background.ended == [1])
        try await Task.sleep(for: .seconds(3))
        #expect(background.ended == [1])
    }

    @Test func repeatingTheSameAccountKeepsTheEngine() async throws {
        let controller = makeController()
        await controller.setAccount(account, books: [])
        try await controller.service.save(progress(0.5, at: .now))
        await controller.setAccount(account, books: [])
        #expect(try await controller.service.progress(for: key)?.percent == 0.5)
    }
}
