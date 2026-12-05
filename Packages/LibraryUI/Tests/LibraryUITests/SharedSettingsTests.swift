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

    @Test func folderListRoundTripsBetweenDevices() async throws {
        let cloud = MockCloudFileService()
        let phone = makeController(cloud: cloud, root: root.appending(path: "phone"))
        await phone.setAccount(account, books: [])
        let phoneLibrary = makeLibrary(cloud: cloud, root: root.appending(path: "phone-library"))
        var edited: [[String]] = []
        phoneLibrary.onFoldersEdited = { edited.append($0) }
        await phoneLibrary.addFolder("/Books")
        #expect(edited == [["/Books"]])
        await phone.saveEditedFolders(phoneLibrary.folders)
        await phone.flush()

        let tablet = makeController(cloud: cloud, root: root.appending(path: "tablet"), deviceID: tabletID)
        await tablet.setAccount(account, books: [])
        await tablet.launchPull?.value
        #expect(tablet.accountPulls == 1)
        let tabletLibrary = makeLibrary(cloud: cloud, root: root.appending(path: "tablet-library"))
        var tabletEdits = 0
        tabletLibrary.onFoldersEdited = { _ in tabletEdits += 1 }
        await LibraryFolderSync.afterLaunch(library: tabletLibrary, sync: tablet.service) { await tablet.serverHasFile("library.json") }
        #expect(tabletLibrary.folders == ["/Books"])
        #expect(tabletLibrary.books.map(\.fileName) == ["A Small Sample Book.epub", "A Small Sample PDF.pdf"])
        // Applying the synced list isn't a user edit, so it isn't saved back.
        #expect(tabletEdits == 0)

        // Removing it on the tablet reaches the phone.
        tabletLibrary.removeFolder("/Books")
        #expect(tabletEdits == 1)
        await tablet.saveEditedFolders(tabletLibrary.folders)
        await tablet.flush()
        try await phone.service.pullOnLaunch()
        await LibraryFolderSync.afterLaunch(library: phoneLibrary, sync: phone.service) { await phone.serverHasFile("library.json") }
        #expect(phoneLibrary.folders.isEmpty)
        #expect(phoneLibrary.books.isEmpty)
    }

    @Test func syncedListWinsAndIsNotSavedBack() async {
        let cloud = MockCloudFileService()
        let library = makeLibrary(cloud: cloud, root: root)
        await library.addFolder("/Books")
        var edits = 0
        library.onFoldersEdited = { _ in edits += 1 }
        let sync = MockProgressSyncService(library: SyncedLibrary(folders: ["/Other/"], updatedAt: .now))
        await LibraryFolderSync.afterLaunch(library: library, sync: sync) { true }
        #expect(library.folders == ["/Other"])
        #expect(library.books.isEmpty)
        #expect(edits == 0)
    }

    @Test func nothingSyncedPublishesOnlyWhenTheServerIsKnownToHaveNone() async throws {
        let library = makeLibrary(cloud: MockCloudFileService(), root: root)
        await library.addFolder("/Books")
        let sync = MockProgressSyncService()

        // Can't tell (offline): this device's list could replace another device's. Leave it.
        await LibraryFolderSync.afterLaunch(library: library, sync: sync) { nil }
        #expect(try await sync.library() == nil)
        // The server has one this device couldn't read: leave it too.
        await LibraryFolderSync.afterLaunch(library: library, sync: sync) { true }
        #expect(try await sync.library() == nil)

        await LibraryFolderSync.afterLaunch(library: library, sync: sync) { false }
        #expect(try await sync.library()?.folders == ["/Books"])
        #expect(library.folders == ["/Books"])
    }

    @Test func signedOutFolderEditsAreNotSynced() async throws {
        let cloud = MockCloudFileService()
        let controller = makeController(cloud: cloud, root: root)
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
        await #expect(throws: SyncFolderError.self) { try await controller.validateSyncFolder("/") }
        await #expect(throws: SyncFolderError.self) { try await controller.validateSyncFolder("/a/../b") }
        await #expect(throws: CloudError.endToEndEncrypted(path: "/Private")) { try await controller.validateSyncFolder("/Private") }
        await #expect(throws: CloudError.endToEndEncrypted(path: "/Private")) { try await controller.validateSyncFolder("/Private/Liliree") }
        #expect(try await controller.validateSyncFolder("/Sync/").folderPath == "/Sync")
        // A folder that doesn't exist yet is fine: sync creates it.
        #expect(try await controller.validateSyncFolder("/Sync/Liliree").folderPath == "/Sync/Liliree")
    }

    @Test func changingTheFolderFlushesAndStartsAFreshEngine() async throws {
        let cloud = MockCloudFileService()
        await cloud.addFolder("/Sync")
        let controller = makeController(cloud: cloud, root: root)
        await controller.setAccount(account, books: [])
        try await controller.service.save(progress(0.3))

        try await controller.changeSyncFolder(to: "/Sync")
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
        await #expect(throws: CloudError.self) { try await controller.changeSyncFolder(to: "/Private/Sync") }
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
        try await controller.changeSyncFolder(to: "/Sync")
        #expect(controller.configuration?.syncTypography == true)
    }
}
