import Core
import CoreMocks
import Foundation
import SyncEngine
import Testing
@testable import LibraryUI

private let account = CloudAccount(provider: .nextcloud, serverURL: URL(string: "https://cloud.example.com")!, loginName: "reader")
private let phoneID = "0F8B1C4E-2D7A-4E59-9B3C-6A1D2E3F4A5B"
private let tabletID = "7C2D9E1F-3A4B-4C5D-8E6F-1A2B3C4D5E6F"
private let key = BookKey(rawValue: String(repeating: "cd", count: 32))

private func temporaryDirectory() -> URL {
    URL.temporaryDirectory.appending(path: "SharedSettingsTests-\(UUID().uuidString)", directoryHint: .isDirectory)
}

@MainActor
private final class NoBackground: BackgroundExecution {
    func begin(_ name: String, expiration: @escaping @MainActor () -> Void) -> Int { 1 }
    func end(_ id: Int) {}
}

@MainActor
private func makeController(cloud: MockCloudFileService, root: URL, deviceID: String = phoneID) -> SyncController {
    SyncController(
        deviceStore: InMemoryDeviceIDStore(id: deviceID),
        deviceName: "iPhone",
        protectedDataAvailable: { true },
        directory: SyncDirectory(root: root),
        makeEngine: { storage, configuration, device, directory in
            try SyncEngine(storage: storage, configuration: configuration, device: device, localDirectory: directory)
        },
        storage: { _, _ in cloud },
        background: NoBackground()
    )
}

@MainActor
private func makeLibrary(cloud: MockCloudFileService, root: URL) -> LibraryStore {
    LibraryStore(cloud: cloud, directory: LibraryDirectory(root: root)) { _, _ in nil }
}

private func progress(_ percent: Double) -> ReadingProgress {
    ReadingProgress(bookKey: key, locator: .init(totalProgression: percent), percent: percent,
                    updatedAt: .now, deviceName: "iPhone", deviceID: phoneID)
}

// MARK: Library folders

@MainActor
@Suite struct LibraryFolderSyncTests {
    let root = temporaryDirectory()

    /// A mock server with a second book folder.
    func makeCloud() async -> MockCloudFileService {
        let cloud = MockCloudFileService()
        await cloud.addFile("/Comics/A Comic.epub", data: try! Data(contentsOf: SampleBooks.epubURL), fileID: "201")
        return cloud
    }

    @Test func folderListRoundTripsBetweenDevices() async throws {
        let cloud = await makeCloud()
        let phone = makeController(cloud: cloud, root: root.appending(path: "phone"))
        await phone.setAccount(account, books: [])
        let phoneLibrary = makeLibrary(cloud: cloud, root: root.appending(path: "phone-library"))
        var edited: [[String]] = []
        phoneLibrary.onFoldersEdited = { edited.append($0) }
        await phoneLibrary.addFolder("/Books")
        #expect(edited == [["/Books"]])
        // First sync, server known empty: publishes.
        await phone.applyLibraryFolders(to: phoneLibrary)
        await phone.flush()

        // A device with no folders just takes the synced list.
        let tablet = makeController(cloud: cloud, root: root.appending(path: "tablet"), deviceID: tabletID)
        await tablet.setAccount(account, books: [])
        await tablet.launchPull?.value
        #expect(tablet.accountPulls == 1)
        let tabletLibrary = makeLibrary(cloud: cloud, root: root.appending(path: "tablet-library"))
        var tabletEdits = 0
        tabletLibrary.onFoldersEdited = { _ in tabletEdits += 1 }
        await tablet.applyLibraryFolders(to: tabletLibrary)
        #expect(tabletLibrary.folders == ["/Books"])
        #expect(tabletLibrary.books.map(\.fileName) == ["A Small Sample Book.epub", "A Small Sample PDF.pdf"])
        // Applying the synced list isn't a user edit, so it isn't saved back.
        #expect(tabletEdits == 0)
    }

    @Test func firstSyncMergesThisDevicesFoldersWithTheSyncedList() async throws {
        let cloud = await makeCloud()
        let phone = makeController(cloud: cloud, root: root.appending(path: "phone"))
        await phone.setAccount(account, books: [])
        let phoneLibrary = makeLibrary(cloud: cloud, root: root.appending(path: "phone-library"))
        await phoneLibrary.addFolder("/Books")
        await phone.applyLibraryFolders(to: phoneLibrary)
        await phone.flush()

        // The iPad set up /Comics before syncing, and has a comic downloaded.
        let tablet = makeController(cloud: cloud, root: root.appending(path: "tablet"), deviceID: tabletID)
        await tablet.setAccount(account, books: [])
        await tablet.launchPull?.value
        let tabletLibrary = makeLibrary(cloud: cloud, root: root.appending(path: "tablet-library"))
        await tabletLibrary.addFolder("/Comics")
        let comic = try #require(tabletLibrary.books.first { $0.fileName == "A Comic.epub" })
        let downloaded = try #require(try await tabletLibrary.prepareForReading(comic).localFileURL)

        await tablet.applyLibraryFolders(to: tabletLibrary)
        #expect(tabletLibrary.folders == ["/Books", "/Comics"])
        #expect(FileManager.default.fileExists(atPath: downloaded.path))
        #expect(tabletLibrary.books.first { $0.fileName == "A Comic.epub" }?.isDownloaded == true)
        #expect(SyncDirectory(root: root.appending(path: "tablet")).hasJoinedFolderSync(account))
        await tablet.flush()

        // The union reaches the iPhone too.
        try await phone.service.pullOnLaunch()
        await phone.applyLibraryFolders(to: phoneLibrary)
        #expect(phoneLibrary.folders == ["/Books", "/Comics"])
    }

    @Test func afterJoiningTheSyncedListWinsIncludingRemovals() async throws {
        let cloud = await makeCloud()
        let phone = makeController(cloud: cloud, root: root.appending(path: "phone"))
        await phone.setAccount(account, books: [])
        let phoneLibrary = makeLibrary(cloud: cloud, root: root.appending(path: "phone-library"))
        await phoneLibrary.addFolder("/Books")
        await phoneLibrary.addFolder("/Comics")
        await phone.applyLibraryFolders(to: phoneLibrary)
        await phone.flush()

        let tablet = makeController(cloud: cloud, root: root.appending(path: "tablet"), deviceID: tabletID)
        await tablet.setAccount(account, books: [])
        await tablet.launchPull?.value
        let tabletLibrary = makeLibrary(cloud: cloud, root: root.appending(path: "tablet-library"))
        await tablet.applyLibraryFolders(to: tabletLibrary)
        tabletLibrary.removeFolder("/Comics")
        await tablet.saveEditedFolders(tabletLibrary.folders)
        await tablet.flush()

        // The iPhone has joined: the removal applies.
        try await phone.service.pullOnLaunch()
        await phone.applyLibraryFolders(to: phoneLibrary)
        #expect(phoneLibrary.folders == ["/Books"])
        #expect(!phoneLibrary.books.contains { $0.fileName == "A Comic.epub" })
    }

    @Test func unknownServerStateDoesNotJoin() async throws {
        let cloud = await makeCloud()
        await cloud.setFailure(.offline)
        let phone = makeController(cloud: cloud, root: root.appending(path: "phone"))
        await phone.setAccount(account, books: [])
        await phone.launchPull?.value
        let library = makeLibrary(cloud: cloud, root: root.appending(path: "library"))
        await cloud.setFailure(nil)
        await library.addFolder("/Comics")
        await cloud.setFailure(.offline)

        await phone.applyLibraryFolders(to: library)
        #expect(!SyncDirectory(root: root.appending(path: "phone")).hasJoinedFolderSync(account))
        #expect(library.folders == ["/Comics"])
        #expect(try await phone.service.library() == nil)

        // Online again: the server is known to have none, so this device publishes and joins.
        await cloud.setFailure(nil)
        await phone.applyLibraryFolders(to: library)
        #expect(SyncDirectory(root: root.appending(path: "phone")).hasJoinedFolderSync(account))
        #expect(try await phone.service.library()?.folders == ["/Comics"])
    }

    @Test func joinedStateIsPerAccount() async throws {
        let directory = SyncDirectory(root: root)
        let other = CloudAccount(provider: .nextcloud, serverURL: account.serverURL, loginName: "someone")
        #expect(!directory.hasJoinedFolderSync(account))
        try directory.markJoinedFolderSync(account)
        #expect(directory.hasJoinedFolderSync(account))
        #expect(!directory.hasJoinedFolderSync(other))

        // So a device joined on one account still merges on the next.
        let library = makeLibrary(cloud: MockCloudFileService(), root: root.appending(path: "library"))
        await library.addFolder("/Books")
        let sync = MockProgressSyncService(library: SyncedLibrary(folders: ["/Comics"], updatedAt: .now))
        let outcome = await LibraryFolderSync.afterLaunch(
            library: library, sync: sync, joined: directory.hasJoinedFolderSync(other), syncFolder: "/.liliree") { true }
        #expect(outcome.joined)
        #expect(library.folders == ["/Books", "/Comics"])
        #expect(try await sync.library()?.folders == ["/Books", "/Comics"])
    }

    @Test func syncedListWinsAndIsNotSavedBack() async throws {
        let library = makeLibrary(cloud: MockCloudFileService(), root: root)
        await library.addFolder("/Books")
        var edits = 0
        library.onFoldersEdited = { _ in edits += 1 }
        let sync = MockProgressSyncService(library: SyncedLibrary(folders: ["/Other/"], updatedAt: .now))
        let outcome = await LibraryFolderSync.afterLaunch(library: library, sync: sync, joined: true, syncFolder: "/.liliree") { true }
        #expect(outcome == .init(joined: true, skipped: []))
        #expect(library.folders == ["/Other"])
        #expect(library.books.isEmpty)
        #expect(edits == 0)
        #expect(try await sync.library()?.folders == ["/Other/"])
    }

    @Test func nothingSyncedPublishesOnlyWhenTheServerIsKnownToHaveNone() async throws {
        let library = makeLibrary(cloud: MockCloudFileService(), root: root)
        await library.addFolder("/Books")
        let sync = MockProgressSyncService()

        // Can't tell (offline): this device's list could replace another device's. Leave it.
        var outcome = await LibraryFolderSync.afterLaunch(library: library, sync: sync, joined: false, syncFolder: nil) { nil }
        #expect(!outcome.joined)
        #expect(try await sync.library() == nil)
        // The server has one this device couldn't read: leave it too.
        outcome = await LibraryFolderSync.afterLaunch(library: library, sync: sync, joined: false, syncFolder: nil) { true }
        #expect(!outcome.joined)
        #expect(try await sync.library() == nil)

        outcome = await LibraryFolderSync.afterLaunch(library: library, sync: sync, joined: false, syncFolder: nil) { false }
        #expect(outcome.joined)
        #expect(try await sync.library()?.folders == ["/Books"])
        #expect(library.folders == ["/Books"])
    }

    @Test func signedOutFolderEditsAreNotSynced() async throws {
        let controller = makeController(cloud: MockCloudFileService(), root: root)
        await controller.setAccount(nil, books: [])
        await controller.saveEditedFolders(["/Books"])
        #expect(try await controller.service.library() == nil)
        #expect(controller.configuration == nil)
    }

    @Test func serverHasFileTellsYesNoAndDontKnow() async throws {
        let cloud = MockCloudFileService()
        let controller = makeController(cloud: cloud, root: root)
        await controller.setAccount(account, books: [])
        #expect(await controller.serverHasFile("library.json") == false)
        await controller.saveEditedFolders(["/Books"])
        await controller.flush()
        #expect(await controller.serverHasFile("library.json") == true)
        await cloud.setFailure(.offline)
        #expect(await controller.serverHasFile("library.json") == nil)
    }

    // MARK: Overlap with the sync folder

    @Test func syncedFolderOverlappingTheSyncFolderIsSkippedWithAStatusLine() async throws {
        let cloud = await makeCloud()
        // Another device, from before this rule, has the whole storage as a library folder.
        let tablet = makeController(cloud: cloud, root: root.appending(path: "tablet"), deviceID: tabletID)
        await tablet.setAccount(account, books: [])
        let tabletLibrary = makeLibrary(cloud: cloud, root: root.appending(path: "tablet-library"))
        await tabletLibrary.addFolder("/")
        await tablet.applyLibraryFolders(to: tabletLibrary)
        await tablet.flush()

        let phone = makeController(cloud: cloud, root: root.appending(path: "phone"))
        await phone.setAccount(account, books: [])
        await phone.launchPull?.value
        let phoneLibrary = makeLibrary(cloud: cloud, root: root.appending(path: "phone-library"))
        await phoneLibrary.addFolder("/Books")
        var edits = 0
        phoneLibrary.onFoldersEdited = { _ in edits += 1 }
        await phone.applyLibraryFolders(to: phoneLibrary)
        #expect(phoneLibrary.folders == ["/Books"])
        #expect(phone.skippedFolders == ["/"])
        #expect(phone.statusLines == ["The library folder / isn't used on this device because it overlaps the sync folder."])
        #expect(edits == 0)
        // The other device's folder stays in the synced list.
        #expect(try await phone.service.library()?.folders == ["/", "/Books"])

        // After joining, the skipped folder still isn't applied or removed from the list.
        await phone.applyLibraryFolders(to: phoneLibrary)
        #expect(phoneLibrary.folders == ["/Books"])
        #expect(try await phone.service.library()?.folders == ["/", "/Books"])
    }

    @Test func libraryScanSkipsACustomSyncFolder() async throws {
        let cloud = MockCloudFileService()
        let epub = try Data(contentsOf: SampleBooks.epubURL)
        await cloud.addFile("/Data/Book.epub", data: epub)
        await cloud.addFile("/Data/Sync/progress/Stray.epub", data: epub)
        let library = makeLibrary(cloud: cloud, root: root)
        await library.addFolder("/Data")
        #expect(library.books.count == 2)
        // A sync folder inside a library folder (set up before the rule) is never scanned.
        library.syncFolder = { "/Data/Sync" }
        await library.refresh()
        #expect(library.books.map(\.fileName) == ["Book.epub"])
    }

    @Test func libraryFolderCantOverlapTheSyncFolder() async {
        let cloud = MockCloudFileService()
        await cloud.addFolder("/Sync2")
        let library = makeLibrary(cloud: cloud, root: root)
        library.syncFolder = { "/Sync" }
        #expect(library.canAddFolder("/Sync") == .libraryFolderOverlapsSyncFolder("/Sync"))
        #expect(library.canAddFolder("/Sync/Books") != nil)
        #expect(library.canAddFolder("/") != nil)
        #expect(await library.addFolder("/Sync/Books") == false)
        #expect(library.folders.isEmpty)
        #expect(library.canAddFolder("/Sync2") == nil)
        #expect(await library.addFolder("/Sync2"))
        #expect(library.folders == ["/Sync2"])
        #expect(FolderOverlapError.libraryFolderOverlapsSyncFolder("/Sync").errorDescription == "Choose a folder outside your sync folder.")
    }
}

@Suite struct FolderOverlapTests {
    @Test func equalInsideAndContainingOverlapBothWays() {
        for (a, b) in [("/Books", "/Books"), ("/Books/Sync", "/Books"), ("/Media", "/Media/Books"), ("/", "/.liliree"), ("/Books/", "/Books")] {
            #expect(FolderOverlap.overlaps(a, b))
            #expect(FolderOverlap.overlaps(b, a))
        }
    }

    @Test func similarNamesDontOverlap() {
        #expect(!FolderOverlap.overlaps("/Books2", "/Books"))
        #expect(!FolderOverlap.overlaps("/Books", "/Books2"))
        #expect(!FolderOverlap.overlaps("/A/Books", "/B/Books"))
        #expect(FolderOverlap.isInside("/Books/A", "/Books"))
        #expect(!FolderOverlap.isInside("/Books", "/Books/A"))
    }
}

// MARK: Sync folder and typography toggle

@MainActor
@Suite struct SyncFolderTests {
    let root = temporaryDirectory()

    @Test func rootEncryptedAndInvalidFoldersAreRejected() async throws {
        let cloud = MockCloudFileService()
        await cloud.addFolder("/Sync")
        let controller = makeController(cloud: cloud, root: root)
        await controller.setAccount(account, books: [])
        await #expect(throws: SyncFolderError.self) { try await controller.validateSyncFolder("/", libraryFolders: []) }
        await #expect(throws: SyncFolderError.self) { try await controller.validateSyncFolder("/a/../b", libraryFolders: []) }
        await #expect(throws: CloudError.endToEndEncrypted(path: "/Private")) { try await controller.validateSyncFolder("/Private", libraryFolders: []) }
        await #expect(throws: CloudError.endToEndEncrypted(path: "/Private")) { try await controller.validateSyncFolder("/Private/Liliree", libraryFolders: []) }
        #expect(try await controller.validateSyncFolder("/Sync/", libraryFolders: []).folderPath == "/Sync")
        // A folder that doesn't exist yet is fine: sync creates it.
        #expect(try await controller.validateSyncFolder("/Sync/Liliree", libraryFolders: []).folderPath == "/Sync/Liliree")
        // Not the same as, inside or containing a library folder.
        let overlap = FolderOverlapError.self
        await #expect(throws: overlap) { try await controller.validateSyncFolder("/Books", libraryFolders: ["/Books"]) }
        await #expect(throws: overlap) { try await controller.validateSyncFolder("/Books/Sync", libraryFolders: ["/Books"]) }
        await #expect(throws: overlap) { try await controller.validateSyncFolder("/Media", libraryFolders: ["/Media/Books"]) }
        await #expect(throws: overlap) { try await controller.changeSyncFolder(to: "/Books/Sync", libraryFolders: ["/Books"]) }
        #expect(controller.configuration?.folderPath == "/.liliree")
        #expect(try await controller.validateSyncFolder("/Books2", libraryFolders: ["/Books"]).folderPath == "/Books2")
        #expect(FolderOverlapError.syncFolderOverlapsLibrary("/Books").errorDescription == "Choose a folder outside your library folders.")
    }

    @Test func changingTheFolderFlushesAndStartsAFreshEngine() async throws {
        let cloud = MockCloudFileService()
        await cloud.addFolder("/Sync")
        let controller = makeController(cloud: cloud, root: root)
        await controller.setAccount(account, books: [])
        try await controller.service.save(progress(0.3))

        try await controller.changeSyncFolder(to: "/Sync", libraryFolders: [])
        // The old engine uploaded before it was dropped.
        let old = String(decoding: try await cloud.readFile(at: "/.liliree/progress/\(key.rawValue).json"), as: UTF8.self)
        #expect(old.contains("0.3"))
        // Nothing is copied between folders: the new folder's engine starts empty.
        #expect(try await controller.service.progress(for: key) == nil)
        #expect(controller.configuration?.folderPath == "/Sync")
        #expect(SyncDirectory(root: root).configuration(for: account).folderPath == "/Sync")

        try await controller.service.save(progress(0.6))
        await controller.flush()
        let new = String(decoding: try await cloud.readFile(at: "/Sync/progress/\(key.rawValue).json"), as: UTF8.self)
        #expect(new.contains("0.6"))
        let oldAgain = String(decoding: try await cloud.readFile(at: "/.liliree/progress/\(key.rawValue).json"), as: UTF8.self)
        #expect(oldAgain == old)

        // The next launch keeps the chosen folder.
        let relaunched = makeController(cloud: cloud, root: root)
        await relaunched.setAccount(account, books: [])
        #expect(relaunched.configuration?.folderPath == "/Sync")
        #expect(try await relaunched.service.progress(for: key)?.percent == 0.6)
    }

    @Test func aRejectedFolderKeepsTheCurrentEngine() async throws {
        let cloud = MockCloudFileService()
        let controller = makeController(cloud: cloud, root: root)
        await controller.setAccount(account, books: [])
        try await controller.service.save(progress(0.3))
        await #expect(throws: CloudError.self) { try await controller.changeSyncFolder(to: "/Private/Sync", libraryFolders: []) }
        #expect(controller.configuration?.folderPath == "/.liliree")
        #expect(try await controller.service.progress(for: key)?.percent == 0.3)
    }

    @Test func typographyToggleIsStoredPerAccountOnThisDevice() async throws {
        let cloud = MockCloudFileService()
        let controller = makeController(cloud: cloud, root: root)
        await controller.setAccount(account, books: [])
        #expect(controller.configuration?.syncTypography == false)
        try controller.setSyncTypography(true)
        #expect(controller.configuration?.syncTypography == true)
        #expect(SyncDirectory(root: root).configuration(for: account).syncTypography == true)
        // Changing the folder keeps the toggle.
        await cloud.addFolder("/Sync")
        try await controller.changeSyncFolder(to: "/Sync", libraryFolders: [])
        #expect(controller.configuration?.syncTypography == true)
    }
}
