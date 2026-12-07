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
        await phone.launchPull?.value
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
        await phone.launchPull?.value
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
        #expect(SyncDirectory(root: root.appending(path: "tablet")).hasJoinedFolderSync(account, folderPath: "/.liliree"))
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
        await phone.launchPull?.value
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
        #expect(!SyncDirectory(root: root.appending(path: "phone")).hasJoinedFolderSync(account, folderPath: "/.liliree"))
        #expect(library.folders == ["/Comics"])
        #expect(try await phone.service.library() == nil)

        // Online again isn't enough: absence is final only after a launch pull completes.
        await cloud.setFailure(nil)
        await phone.applyLibraryFolders(to: library)
        #expect(!SyncDirectory(root: root.appending(path: "phone")).hasJoinedFolderSync(account, folderPath: "/.liliree"))
        // The next pull completes: the server is known to have none, so this device publishes and joins.
        try await phone.service.pullOnLaunch()
        await phone.applyLibraryFolders(to: library)
        #expect(SyncDirectory(root: root.appending(path: "phone")).hasJoinedFolderSync(account, folderPath: "/.liliree"))
        #expect(try await phone.service.library()?.folders == ["/Comics"])
    }

    @Test func joinedStateIsPerAccount() async throws {
        let directory = SyncDirectory(root: root)
        let other = CloudAccount(provider: .nextcloud, serverURL: account.serverURL, loginName: "someone")
        #expect(!directory.hasJoinedFolderSync(account, folderPath: "/.liliree"))
        try directory.markJoinedFolderSync(account, folderPath: "/.liliree")
        #expect(directory.hasJoinedFolderSync(account, folderPath: "/.liliree"))
        #expect(!directory.hasJoinedFolderSync(other, folderPath: "/.liliree"))
        // And per sync folder: each has its own library.json.
        #expect(!directory.hasJoinedFolderSync(account, folderPath: "/Shared"))

        // So a device joined on one account still merges on the next.
        let library = makeLibrary(cloud: MockCloudFileService(), root: root.appending(path: "library"))
        await library.addFolder("/Books")
        let sync = MockProgressSyncService(library: SyncedLibrary(folders: ["/Comics"], updatedAt: .now))
        let outcome = await LibraryFolderSync.afterLaunch(
            library: library, sync: sync, joined: directory.hasJoinedFolderSync(other, folderPath: "/.liliree"), syncFolder: "/.liliree") { .present }
        #expect(outcome.joined)
        #expect(library.folders == ["/Books", "/Comics"])
        #expect(try await sync.library()?.folders == ["/Books", "/Comics"])
    }

    @Test func existingAccountFlagMigratesToTheCurrentFolder() throws {
        let directory = SyncDirectory(root: root)
        try directory.save(try SyncConfiguration(folderPath: "/Shared"), for: account)
        // The flag an earlier build kept per account.
        let legacy = root.appending(path: SyncDirectory.accountHash(account)).appending(path: "folder-sync.json")
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"joined":true}"#.utf8).write(to: legacy)

        #expect(directory.hasJoinedFolderSync(account, folderPath: "/Shared"))
        #expect(!directory.hasJoinedFolderSync(account, folderPath: "/.liliree"))
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
        // Changing the folder later doesn't move the flag.
        try directory.save(SyncConfiguration(), for: account)
        #expect(directory.hasJoinedFolderSync(account, folderPath: "/Shared"))
        #expect(!directory.hasJoinedFolderSync(account, folderPath: "/.liliree"))
    }

    @Test func changingTheSyncFolderMergesWithThatFoldersList() async throws {
        let cloud = await makeCloud()
        await cloud.addFolder("/Shared")
        // The iPad syncs through /Shared with /Comics.
        let tablet = makeController(cloud: cloud, root: root.appending(path: "tablet"), deviceID: tabletID)
        await tablet.setAccount(account, books: [])
        await tablet.launchPull?.value
        let tabletLibrary = makeLibrary(cloud: cloud, root: root.appending(path: "tablet-library"))
        await tabletLibrary.addFolder("/Comics")
        try await tablet.changeSyncFolder(to: "/Shared", libraryFolders: tabletLibrary.folders)
        // As in the app: applied after the new folder's launch pull.
        await tablet.launchPull?.value
        await tablet.applyLibraryFolders(to: tabletLibrary)
        await tablet.flush()

        // The iPhone joined /.liliree with /Books, and has a book downloaded.
        let phone = makeController(cloud: cloud, root: root.appending(path: "phone"))
        await phone.setAccount(account, books: [])
        await phone.launchPull?.value
        let phoneLibrary = makeLibrary(cloud: cloud, root: root.appending(path: "phone-library"))
        await phoneLibrary.addFolder("/Books")
        await phone.applyLibraryFolders(to: phoneLibrary)
        let book = try #require(phoneLibrary.books.first { $0.fileName == "A Small Sample Book.epub" })
        let downloaded = try #require(try await phoneLibrary.prepareForReading(book).localFileURL)

        // Moving to /Shared is a first sync there: merge, don't replace.
        try await phone.changeSyncFolder(to: "/Shared", libraryFolders: phoneLibrary.folders)
        await phone.launchPull?.value
        #expect(!SyncDirectory(root: root.appending(path: "phone")).hasJoinedFolderSync(account, folderPath: "/Shared"))
        await phone.applyLibraryFolders(to: phoneLibrary)
        #expect(phoneLibrary.folders == ["/Books", "/Comics"])
        #expect(FileManager.default.fileExists(atPath: downloaded.path))
        #expect(SyncDirectory(root: root.appending(path: "phone")).hasJoinedFolderSync(account, folderPath: "/Shared"))
        await phone.flush()

        try await tablet.service.pullOnLaunch()
        await tablet.applyLibraryFolders(to: tabletLibrary)
        #expect(tabletLibrary.folders == ["/Books", "/Comics"])
    }

    @Test func changingToAnEmptySyncFolderPublishesThisDevicesFolders() async throws {
        let cloud = await makeCloud()
        let phone = makeController(cloud: cloud, root: root.appending(path: "phone"))
        await phone.setAccount(account, books: [])
        await phone.launchPull?.value
        let library = makeLibrary(cloud: cloud, root: root.appending(path: "library"))
        await library.addFolder("/Books")
        await phone.applyLibraryFolders(to: library)

        try await phone.changeSyncFolder(to: "/Empty", libraryFolders: library.folders)
        await phone.launchPull?.value
        #expect(await phone.remoteState(of: .library) == .absent)
        await phone.applyLibraryFolders(to: library)
        await phone.flush()
        #expect(await phone.remoteState(of: .library) == .present)
        #expect(try await phone.service.library()?.folders == ["/Books"])
        let published = String(decoding: try await cloud.readFile(at: "/Empty/library.json"), as: UTF8.self)
        #expect(published.contains("/Books"))
    }

    @Test func syncedListWinsAndIsNotSavedBack() async throws {
        let library = makeLibrary(cloud: MockCloudFileService(), root: root)
        await library.addFolder("/Books")
        var edits = 0
        library.onFoldersEdited = { _ in edits += 1 }
        let sync = MockProgressSyncService(library: SyncedLibrary(folders: ["/Other/"], updatedAt: .now))
        let outcome = await LibraryFolderSync.afterLaunch(library: library, sync: sync, joined: true, syncFolder: "/.liliree") { .present }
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
        var outcome = await LibraryFolderSync.afterLaunch(library: library, sync: sync, joined: false, syncFolder: nil) { .unknown }
        #expect(!outcome.joined)
        #expect(try await sync.library() == nil)
        // The server has one this device couldn't read: leave it too.
        outcome = await LibraryFolderSync.afterLaunch(library: library, sync: sync, joined: false, syncFolder: nil) { .present }
        #expect(!outcome.joined)
        #expect(try await sync.library() == nil)

        outcome = await LibraryFolderSync.afterLaunch(library: library, sync: sync, joined: false, syncFolder: nil) { .absent }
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

    @Test func remoteStateComesFromTheEngine() async throws {
        let cloud = MockCloudFileService()
        let controller = makeController(cloud: cloud, root: root)
        await controller.setAccount(account, books: [])
        await controller.launchPull?.value
        #expect(await controller.remoteState(of: .library) == .absent)
        await controller.saveEditedFolders(["/Books"])
        await controller.flush()
        // This device wrote it.
        #expect(await controller.remoteState(of: .library) == .present)
        // Signed out there's no account engine to ask.
        await controller.setAccount(nil, books: [])
        #expect(await controller.remoteState(of: .library) == .unknown)
    }

    // MARK: Overlap with the sync folder

    @Test func syncedFolderInsideTheSyncFolderIsSkippedWithAStatusLine() async throws {
        let cloud = await makeCloud()
        // Another device, from before this rule, has a library folder inside the sync folder.
        let tablet = makeController(cloud: cloud, root: root.appending(path: "tablet"), deviceID: tabletID)
        await tablet.setAccount(account, books: [])
        await tablet.launchPull?.value
        let tabletLibrary = makeLibrary(cloud: cloud, root: root.appending(path: "tablet-library"))
        await tabletLibrary.addFolder("/.liliree/Books")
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
        #expect(phone.skippedFolders == ["/.liliree/Books"])
        #expect(phone.statusLines == ["The library folder /.liliree/Books isn't used on this device because it's the sync folder or inside it."])
        #expect(edits == 0)
        // The other device's folder stays in the synced list.
        #expect(try await phone.service.library()?.folders == ["/.liliree/Books", "/Books"])

        // After joining, the skipped folder still isn't applied or removed from the list.
        await phone.applyLibraryFolders(to: phoneLibrary)
        #expect(phoneLibrary.folders == ["/Books"])
        #expect(try await phone.service.library()?.folders == ["/.liliree/Books", "/Books"])
    }

    @Test func existingEqualOverlapShowsAStatusLine() async throws {
        let cloud = await makeCloud()
        let phone = makeController(cloud: cloud, root: root.appending(path: "phone"))
        await phone.setAccount(account, books: [])
        await phone.launchPull?.value
        let library = makeLibrary(cloud: cloud, root: root.appending(path: "library"))
        await library.addFolder("/Books")
        // Set up before the rule: the sync folder became a library folder.
        try await phone.changeSyncFolder(to: "/Books", libraryFolders: [])
        await phone.launchPull?.value
        await phone.applyLibraryFolders(to: library)
        #expect(library.folders == ["/Books"])
        #expect(phone.conflictingFolders == ["/Books"])
        #expect(phone.statusLines == ["The library folder /Books is your sync folder or inside it. Choose a different sync folder, or remove that library folder."])
        // Fixed by removing the library folder.
        library.removeFolder("/Books")
        await phone.saveEditedFolders(library.folders)
        #expect(phone.statusLines.isEmpty)
    }

    @Test func homeCanBeALibraryFolderWithTheDefaultSyncFolder() async {
        let library = makeLibrary(cloud: MockCloudFileService(), root: root)
        library.syncFolder = { "/.liliree" }
        #expect(library.canAddFolder("/") == nil)
        #expect(await library.addFolder("/"))
        #expect(library.folders == ["/"])
    }

    @Test func scanOfHomeSkipsTheSyncFolder() async throws {
        let cloud = MockCloudFileService()
        let epub = try Data(contentsOf: SampleBooks.epubURL)
        await cloud.addFile("/Sync/progress/Stray.epub", data: epub)
        await cloud.addFile("/.liliree/progress/Hidden.epub", data: epub)
        let library = makeLibrary(cloud: cloud, root: root)
        library.syncFolder = { "/Sync" }
        #expect(await library.addFolder("/"))
        let names = library.books.map(\.fileName)
        #expect(names.contains("A Small Sample Book.epub"))
        #expect(!names.contains("Stray.epub"))
        #expect(!names.contains("Hidden.epub"))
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

    @Test func libraryFolderCantBeOrBeInsideTheSyncFolder() async {
        let cloud = MockCloudFileService()
        await cloud.addFolder("/Sync2")
        let library = makeLibrary(cloud: cloud, root: root)
        library.syncFolder = { "/Sync" }
        #expect(library.canAddFolder("/Sync") == .libraryFolderOverlapsSyncFolder("/Sync"))
        #expect(library.canAddFolder("/Sync/Books") != nil)
        #expect(await library.addFolder("/Sync/Books") == false)
        #expect(library.folders.isEmpty)
        // Containing it is fine: the scan skips it.
        #expect(library.canAddFolder("/") == nil)
        #expect(library.canAddFolder("/Sync2") == nil)
        #expect(await library.addFolder("/Sync2"))
        #expect(library.folders == ["/Sync2"])
        #expect(FolderOverlapError.libraryFolderOverlapsSyncFolder("/Sync").errorDescription == "Choose a folder that isn't your sync folder or inside it.")
    }
}

@Suite struct FolderOverlapTests {
    @Test func sameFolderOrLibraryInsideSyncConflicts() {
        #expect(FolderOverlap.conflicts(libraryFolder: "/Books", syncFolder: "/Books"))
        #expect(FolderOverlap.conflicts(libraryFolder: "/Books/", syncFolder: "/Books"))
        #expect(FolderOverlap.conflicts(libraryFolder: "/Sync/Books", syncFolder: "/Sync"))
    }

    @Test func libraryContainingSyncIsAllowed() {
        #expect(!FolderOverlap.conflicts(libraryFolder: "/", syncFolder: "/.liliree"))
        #expect(!FolderOverlap.conflicts(libraryFolder: "/Books", syncFolder: "/Books/Liliree"))
    }

    @Test func similarNamesDontConflict() {
        #expect(!FolderOverlap.conflicts(libraryFolder: "/Books2", syncFolder: "/Books"))
        #expect(!FolderOverlap.conflicts(libraryFolder: "/Books", syncFolder: "/Books2"))
        #expect(!FolderOverlap.conflicts(libraryFolder: "/A/Books", syncFolder: "/B/Books"))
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
        await controller.launchPull?.value
        await #expect(throws: SyncFolderError.self) { try await controller.validateSyncFolder("/", libraryFolders: []) }
        await #expect(throws: SyncFolderError.self) { try await controller.validateSyncFolder("/a/../b", libraryFolders: []) }
        await #expect(throws: CloudError.endToEndEncrypted(path: "/Private")) { try await controller.validateSyncFolder("/Private", libraryFolders: []) }
        await #expect(throws: CloudError.endToEndEncrypted(path: "/Private")) { try await controller.validateSyncFolder("/Private/Liliree", libraryFolders: []) }
        #expect(try await controller.validateSyncFolder("/Sync/", libraryFolders: []).folderPath == "/Sync")
        // A folder that doesn't exist yet is fine: sync creates it.
        #expect(try await controller.validateSyncFolder("/Sync/Liliree", libraryFolders: []).folderPath == "/Sync/Liliree")
        // Not a library folder, and not containing one.
        let overlap = FolderOverlapError.self
        await #expect(throws: overlap) { try await controller.validateSyncFolder("/Books", libraryFolders: ["/Books"]) }
        await #expect(throws: overlap) { try await controller.validateSyncFolder("/Media", libraryFolders: ["/Media/Books"]) }
        await #expect(throws: overlap) { try await controller.changeSyncFolder(to: "/Books", libraryFolders: ["/Books"]) }
        #expect(controller.configuration?.folderPath == "/.liliree")
        #expect(try await controller.validateSyncFolder("/Books2", libraryFolders: ["/Books"]).folderPath == "/Books2")
        #expect(FolderOverlapError.syncFolderOverlapsLibrary("/Books").errorDescription == "Choose a folder that isn't a library folder and doesn't contain one.")
    }

    @Test func syncFolderInsideALibraryFolderIsAllowed() async throws {
        let cloud = MockCloudFileService()
        let controller = makeController(cloud: cloud, root: root)
        await controller.setAccount(account, books: [])
        await controller.launchPull?.value
        let library = makeLibrary(cloud: cloud, root: root.appending(path: "library"))
        library.syncFolder = { controller.configuration?.folderPath }
        await library.addFolder("/Books")
        #expect(SyncController.syncFolderProblem("/Books/Liliree", libraryFolders: library.folders) == nil)
        try await controller.changeSyncFolder(to: "/Books/Liliree", libraryFolders: library.folders)
        await controller.launchPull?.value
        #expect(controller.configuration?.folderPath == "/Books/Liliree")
        try await controller.service.save(progress(0.4))
        await controller.flush()
        // The sync data is in /Books/Liliree, and the scan of /Books doesn't see it.
        #expect(try await cloud.readFile(at: "/Books/Liliree/progress/\(key.rawValue).json").isEmpty == false)
        await library.refresh()
        #expect(library.books.map(\.fileName) == ["A Small Sample Book.epub", "A Small Sample PDF.pdf"])
    }

    @Test func changingTheFolderFlushesAndStartsAFreshEngine() async throws {
        let cloud = MockCloudFileService()
        await cloud.addFolder("/Sync")
        let controller = makeController(cloud: cloud, root: root)
        await controller.setAccount(account, books: [])
        await controller.launchPull?.value
        try await controller.service.save(progress(0.3))

        try await controller.changeSyncFolder(to: "/Sync", libraryFolders: [])
        await controller.launchPull?.value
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
        await relaunched.launchPull?.value
        #expect(relaunched.configuration?.folderPath == "/Sync")
        #expect(try await relaunched.service.progress(for: key)?.percent == 0.6)
    }

    @Test func aRejectedFolderKeepsTheCurrentEngine() async throws {
        let cloud = MockCloudFileService()
        let controller = makeController(cloud: cloud, root: root)
        await controller.setAccount(account, books: [])
        await controller.launchPull?.value
        try await controller.service.save(progress(0.3))
        await #expect(throws: CloudError.self) { try await controller.changeSyncFolder(to: "/Private/Sync", libraryFolders: []) }
        #expect(controller.configuration?.folderPath == "/.liliree")
        #expect(try await controller.service.progress(for: key)?.percent == 0.3)
    }

    @Test func typographyToggleIsStoredPerAccountOnThisDevice() async throws {
        let cloud = MockCloudFileService()
        let controller = makeController(cloud: cloud, root: root)
        await controller.setAccount(account, books: [])
        await controller.launchPull?.value
        #expect(controller.configuration?.syncTypography == false)
        try controller.setSyncTypography(true)
        #expect(controller.configuration?.syncTypography == true)
        #expect(SyncDirectory(root: root).configuration(for: account).syncTypography == true)
        // Changing the folder keeps the toggle.
        await cloud.addFolder("/Sync")
        try await controller.changeSyncFolder(to: "/Sync", libraryFolders: [])
        await controller.launchPull?.value
        #expect(controller.configuration?.syncTypography == true)
    }
}
