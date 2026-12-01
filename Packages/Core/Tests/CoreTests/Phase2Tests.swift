import Core
import CoreMocks
import Foundation
import Testing

@Suite struct SyncModelTests {
    @Test func deviceAndProgressRoundTrip() throws {
        let device = DeviceIdentity(id: "phone-id", name: "Viktor's iPhone")
        #expect(try roundTrip(device) == device)
        let legacy = Data(#"{"bookKey":"abc","locator":{"href":"chapter.xhtml","type":"application/xhtml+xml","locations":{}},"percent":0.2,"updatedAt":10,"deviceName":"iPhone","future":true}"#.utf8)
        var progress = try JSONDecoder().decode(ReadingProgress.self, from: legacy)
        #expect(progress.deviceID == nil)
        #expect(progress.deviceName == "iPhone")
        progress.deviceID = device.id
        #expect(try roundTrip(progress) == progress)
    }

    @Test func libraryRoundTripsAndReadsOlderFiles() throws {
        let device = SyncedDevice(identity: .init(id: "tablet-id", name: "iPad"), lastSeen: Date(timeIntervalSinceReferenceDate: 123))
        let library = SyncedLibrary(folders: ["/Books"], devices: [device])
        #expect(try roundTrip(device) == device)
        #expect(try roundTrip(library) == library)

        let older = Data(#"{"schemaVersion":0,"folders":["/Books"],"extras":true}"#.utf8)
        let decoded = try JSONDecoder().decode(SyncedLibrary.self, from: older)
        #expect(decoded.schemaVersion == 0)
        #expect(decoded.folders == ["/Books"])
        #expect(decoded.devices.isEmpty)
        #expect(try roundTrip(decoded) == decoded)
        #expect(try JSONDecoder().decode(SyncedLibrary.self, from: library.encodedForWrite(replacing: older)) == library)
    }

    @Test func settingsRoundTripWithReaderPreferencesRawValues() throws {
        let settings = SyncedReaderSettings(
            font: .newYork, fontSize: 1.3, lineSpacing: .compact, margins: .relaxed, theme: .dark, defaultReadingMode: .scroll
        )
        #expect(try roundTrip(settings) == settings)
        let data = try JSONEncoder().encode(settings)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["font"] as? String == "newYork")
        #expect(object["fontSize"] as? Double == 1.3)
        #expect(object["lineSpacing"] as? String == "compact")
        #expect(object["margins"] as? String == "relaxed")
        #expect(object["theme"] as? String == "dark")
        #expect(object["defaultReadingMode"] as? String == "scroll")
        #expect(object["syncTypography"] == nil)
    }

    @Test func progressForApplyUsesSourceNameAndDeviceID() throws {
        let book = try #require(SampleBooks.downloaded.first)
        let match = ImportPreview.Match(
            book: book, imported: .init(fileName: book.fileName, percent: 0.5), localIsNewer: false
        )
        let selection = ImportSelection(match: match, sourceName: "Another Reader")
        let device = DeviceIdentity(id: "phone-id", name: "Phone")
        let progress = try #require(try selection.progressForApply(device: device, local: nil))
        #expect(progress.deviceName == "Another Reader")
        #expect(progress.deviceID == device.id)
    }

    @Test func fontSizeClampsOnMutation() {
        var settings = SyncedReaderSettings()
        settings.fontSize = 3.0
        #expect(settings.fontSize == 2.5)
        settings.fontSize = 0.1
        #expect(settings.fontSize == 0.7)
        settings.fontSize = .nan
        #expect(settings.fontSize == 1)
    }

    @Test func settingsFallbackForUnknownValuesAndOlderFiles() throws {
        let json = Data(#"{"schemaVersion":0,"font":"future","fontSize":3,"lineSpacing":"wide","margins":"wide","theme":"sepia","defaultReadingMode":"flip","other":true}"#.utf8)
        let settings = try JSONDecoder().decode(SyncedReaderSettings.self, from: json)
        #expect(settings.schemaVersion == 0)
        #expect(settings.font == .system)
        #expect(settings.fontSize == 2.5)
        #expect(settings.lineSpacing == .normal)
        #expect(settings.margins == .normal)
        #expect(settings.theme == .system)
        #expect(settings.defaultReadingMode == .paged)
        #expect(try roundTrip(settings) == settings)

        let unversioned = try JSONDecoder().decode(SyncedReaderSettings.self, from: Data("{}".utf8))
        #expect(unversioned.schemaVersion == 0)
        #expect(unversioned.fontSize == 1)
        #expect(SyncedReaderSettings(fontSize: 0.5).fontSize == 0.7)
        #expect(SyncedReaderSettings(fontSize: .infinity).fontSize == 1)
    }

    @Test func newerFilesDecodeButCannotBeReplaced() async throws {
        let error = SyncSchemaError.newerSchema(found: 2, supported: 1)
        let futureSettings = Data(#"{"schemaVersion":2,"font":"future","theme":"dark","other":"keep me"}"#.utf8)
        let futureLibrary = Data(#"{"schemaVersion":2,"folders":["/Books"],"devices":[{"id":"abc","name":"iPad","lastSeen":0,"other":true}]}"#.utf8)
        let settings = try JSONDecoder().decode(SyncedReaderSettings.self, from: futureSettings)
        let library = try JSONDecoder().decode(SyncedLibrary.self, from: futureLibrary)
        #expect(settings.schemaVersion == 2)
        #expect(settings.font == .system)
        #expect(settings.theme == .dark)
        #expect(library.devices.map(\.name) == ["iPad"])
        #expect(throws: error) { try SyncedReaderSettings().encodedForWrite(replacing: futureSettings) }
        #expect(throws: error) { try SyncedLibrary().encodedForWrite(replacing: futureLibrary) }
        #expect(throws: error) { try settings.encodedForWrite(replacing: nil) }
        #expect(throws: error) { try library.encodedForWrite(replacing: nil) }
        #expect(throws: error) {
            try SyncedReaderSettings().encodedForWrite(replacing: Data(#"{"schemaVersion":2,"font":{"new":"shape"}}"#.utf8))
        }
        #expect(error.localizedDescription == "Update Liliree to keep syncing settings.")

        let sync = MockProgressSyncService(library: library, settings: settings)
        await #expect(throws: error) { try await sync.save(SyncedReaderSettings()) }
        await #expect(throws: error) { try await sync.save(SyncedLibrary()) }
        #expect(try await sync.settings() == settings)
        #expect(try await sync.library() == library)
    }

    @Test func localConfigurationRoundTripsAndValidatesPaths() throws {
        #expect(SyncConfiguration().folderPath == "/.liliree")
        #expect(!SyncConfiguration().syncTypography)
        let configuration = try SyncConfiguration(folderPath: "/Sync/On My Devices/", syncTypography: true)
        #expect(configuration.folderPath == "/Sync/On My Devices")
        #expect(try roundTrip(configuration) == configuration)
        let older = Data(#"{"folderPath":"/Sync/","extra":true}"#.utf8)
        #expect(try JSONDecoder().decode(SyncConfiguration.self, from: older) == SyncConfiguration(folderPath: "/Sync"))
        for path in ["", "Books", "/../Books", "/Books/./Sync", "/Books//Sync", "/Books\\Sync", "/Books\n"] {
            #expect(throws: SyncFolderError.invalidPath(path: path)) {
                try SyncConfiguration(folderPath: path)
            }
        }
        #expect(throws: SyncFolderError.invalidPath(path: "/a/..")) {
            try JSONDecoder().decode(SyncConfiguration.self, from: Data(#"{"folderPath":"/a/.."}"#.utf8))
        }
    }

    @Test func rejectsStorageRootAndNormalizesDefaultFolder() throws {
        for path in ["/", "//"] {
            #expect(throws: SyncFolderError.invalidPath(path: path)) {
                try SyncConfiguration(folderPath: path)
            }
        }
        #expect(try SyncConfiguration(folderPath: "/.liliree/").folderPath == "/.liliree")
    }

    @Test func setupPayloadRejectsStorageRoot() {
        let payload = Data(#"{"schemaVersion":1,"provider":"nextcloud","serverURL":"https://cloud.example","loginName":"reader","syncFolderPath":"/"}"#.utf8)
        #expect(throws: SyncFolderError.invalidPath(path: "/")) {
            try JSONDecoder().decode(DeviceSetupPayload.self, from: payload)
        }
    }

    @Test func setupPayloadOnlyEncodesHandoffFields() throws {
        let configuration = try SyncConfiguration(folderPath: "/Sync/", syncTypography: true)
        let account = CloudAccount(provider: .nextcloud, serverURL: URL(string: "https://cloud.example/nc")!, loginName: "reader")
        let payload = try DeviceSetupPayload(account: account, configuration: configuration)
        #expect(try roundTrip(payload) == payload)
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any])
        #expect(Set(object.keys) == ["schemaVersion", "provider", "serverURL", "loginName", "syncFolderPath"])
        #expect(payload.syncFolderPath == "/Sync")

        let older = Data(#"{"schemaVersion":0,"provider":"nextcloud","serverURL":"https://cloud.example","loginName":"reader","extra":1}"#.utf8)
        let restored = try JSONDecoder().decode(DeviceSetupPayload.self, from: older)
        #expect(restored.schemaVersion == 0)
        #expect(restored.syncFolderPath == SyncConfiguration.defaultFolderPath)
        #expect(throws: SyncSchemaError.newerSetupSchema(found: 2, supported: 1)) {
            try JSONDecoder().decode(DeviceSetupPayload.self, from: Data(#"{"schemaVersion":2}"#.utf8))
        }
        for address in ["https://reader:password@cloud.example", "https://cloud.example?token=secret", "https://cloud.example#secret"] {
            let unsafe = CloudAccount(provider: .nextcloud, serverURL: URL(string: address)!, loginName: "reader")
            #expect(throws: CloudError.invalidServerURL) { try DeviceSetupPayload(account: unsafe) }
        }
        let unsafeQR = Data(#"{"schemaVersion":1,"provider":"nextcloud","serverURL":"https://reader:password@cloud.example","loginName":"reader"}"#.utf8)
        #expect(throws: CloudError.invalidServerURL) { try JSONDecoder().decode(DeviceSetupPayload.self, from: unsafeQR) }
    }

    private func roundTrip<Value: Codable>(_ value: Value) throws -> Value {
        try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(value))
    }
}

@Suite struct Phase2MockTests {
    @Test func previewsSyncedSettingsLibraryAndRemoteResume() async throws {
        let sync = MockProgressSyncService.phase2Preview()
        let book = try #require(SampleBooks.downloaded.first)
        let key = try #require(book.key)
        try await sync.pullOnLaunch()
        #expect(try await sync.library()?.folders == ["/Books"])
        #expect(try await sync.library()?.devices.map(\.name) == ["iPhone", "Viktor's iPad"])
        #expect(try await sync.settings()?.font == .georgia)
        try await sync.save(SyncedReaderSettings(theme: .light))
        try await sync.save(SyncedLibrary(folders: ["/Other"]))
        #expect(try await sync.settings()?.theme == .light)
        #expect(try await sync.library()?.folders == ["/Other"])

        let remote = try #require(try await sync.pullOnOpen(for: key))
        #expect(remote.deviceName == "Viktor's iPad")
        #expect(try await sync.progress(for: key)?.percent == 0.2)
        try await sync.flush()
        #expect(try await sync.pullOnOpen(for: key) == remote)
        var accepted = remote
        accepted.updatedAt = remote.updatedAt.addingTimeInterval(1)
        accepted.deviceID = "sample-iphone"
        accepted.deviceName = "iPhone"
        try await sync.save(accepted)
        try await sync.flush()
        #expect(try await sync.pullOnOpen(for: key) == nil)
        #expect(try await sync.progress(for: key) == accepted)
    }

    @Test func bookOpenRestoresAndPromptsForNewerAheadProgressIncludingLegacy() async throws {
        let key = BookKey(rawValue: "sample")
        let local = ReadingProgress(bookKey: key, locator: .init(totalProgression: 0.2), percent: 0.2,
                                    updatedAt: Date(timeIntervalSinceReferenceDate: 10), deviceName: "iPhone", deviceID: "sample-iphone")
        var remote = local
        remote.updatedAt += 10
        remote.percent = 0.5
        remote.deviceName = "iPad"
        remote.deviceID = "sample-ipad"

        let fresh = MockProgressSyncService(remoteProgress: [key: remote])
        #expect(try await fresh.pullOnOpen(for: key) == nil)
        #expect(try await fresh.progress(for: key) == remote)

        let stale = MockProgressSyncService(localProgress: [key: remote], remoteProgress: [key: local])
        #expect(try await stale.pullOnOpen(for: key) == nil)
        let ownProgress = MockProgressSyncService(device: .init(id: "sample-ipad", name: "iPad"),
                                                  localProgress: [key: local], remoteProgress: [key: remote])
        #expect(try await ownProgress.pullOnOpen(for: key) == nil)
        remote.percent = 0.1
        let behind = MockProgressSyncService(localProgress: [key: local], remoteProgress: [key: remote])
        #expect(try await behind.pullOnOpen(for: key) == nil)
        #expect(try await behind.progress(for: key) == local)
        remote.percent = 0.5
        remote.deviceID = nil
        let legacy = MockProgressSyncService(localProgress: [key: local], remoteProgress: [key: remote])
        #expect(try await legacy.pullOnOpen(for: key) == remote)
    }

    @Test func folderSettingsRejectEncryptedFoldersDescendantsAndFiles() async throws {
        let settings = MockSyncFolderSettings()
        let defaultConfiguration = await settings.configuration
        #expect(defaultConfiguration == SyncConfiguration())
        for path in ["/Private", "/Private/Hidden/Sync"] {
            await #expect(throws: CloudError.endToEndEncrypted(path: "/Private")) {
                try await settings.setFolderPath(path)
            }
        }
        await #expect(throws: SyncFolderError.invalidPath(path: "/Books/Notes.txt")) {
            try await settings.setFolderPath("/Books/Notes.txt")
        }
        #expect(await settings.configuration == defaultConfiguration)
        await settings.setSyncTypography(true)
        try await settings.setFolderPath("/Books/Sync/")
        #expect(try await settings.configuration == SyncConfiguration(folderPath: "/Books/Sync", syncTypography: true))
    }

    @Test func confirmedOverwriteWinsAndResolvesPercentOnlyOnOpen() async throws {
        let sync = MockProgressSyncService.phase2Preview()
        let importer = MockProgressImporter(sync: sync)
        let source = try #require(try await importer.locateSourceFolder())
        let library = SampleBooks.downloaded
        let key = try #require(library.first?.key)
        let local = try #require(try await sync.progress(for: key))
        let remote = try #require(try await sync.pullOnOpen(for: key))
        let preview = try await importer.preview(folder: source, library: library, localProgress: [key: local])
        let match = try #require(preview.matches.first)
        #expect(match.localIsNewer)
        #expect(preview.sourceName == "Moon+ Reader")

        #expect(await importer.apply([.init(match: match, sourceName: preview.sourceName)]) == [.init(bookID: match.id, outcome: .skipped)])
        #expect(try await sync.progress(for: key) == local)

        #expect(await importer.apply([.init(match: match, sourceName: preview.sourceName, overwriteNewerLocal: true)]) == [.init(bookID: match.id, outcome: .applied)])
        let applied = try #require(try await sync.progress(for: key))
        #expect(applied.isNewer(than: local))
        #expect(applied.isNewer(than: remote))
        #expect(applied.deviceName == "Moon+ Reader")
        #expect(applied.deviceID == "sample-iphone")
        #expect(applied.positionIndex == nil)
        let stored = try JSONDecoder().decode(ReadingProgress.self, from: JSONEncoder().encode(applied))
        #expect(stored.locator.href == "")
        #expect(stored.locator.type == "")
        #expect(stored.locator.locations == .init(totalProgression: 0.42))
        #expect(stored.locator.unresolvedTotalProgression == 0.42)
    }

    @Test func importedProgressPromptsOnOtherDevice() async throws {
        let book = try #require(SampleBooks.downloaded.first)
        let key = try #require(book.key)
        let phone = DeviceIdentity(id: "phone-id", name: "Phone")
        let tablet = DeviceIdentity(id: "tablet-id", name: "Tablet")
        let phoneSync = MockProgressSyncService(device: phone)
        let importer = MockProgressImporter(sync: phoneSync)
        let folder = try #require(try await importer.locateSourceFolder())
        let preview = try await importer.preview(folder: folder, library: [book], localProgress: [:])
        let match = try #require(preview.matches.first)
        let results = await importer.apply([.init(match: match, sourceName: preview.sourceName)])
        #expect(results.map(\.outcome) == [.applied])
        try await phoneSync.flush()
        let applied = try #require(try await phoneSync.progress(for: key))
        let remote = try JSONDecoder().decode(ReadingProgress.self, from: JSONEncoder().encode(applied))
        let local = ReadingProgress(
            bookKey: key, locator: .init(totalProgression: 0.1), percent: 0.1,
            updatedAt: applied.updatedAt.addingTimeInterval(-60), deviceName: tablet.name, deviceID: tablet.id
        )
        let tabletSync = MockProgressSyncService(device: tablet, localProgress: [key: local], remoteProgress: [key: remote])
        let candidate = try #require(try await tabletSync.pullOnOpen(for: key))
        #expect(candidate == remote)
        #expect(candidate.deviceID == phone.id)
        #expect(candidate.deviceName == preview.sourceName)
        #expect(try await tabletSync.progress(for: key) == local)
    }

    @Test func importRechecksLocalProgressAfterPreviewAndReportsFailures() async throws {
        let sync = MockProgressSyncService.phase2Preview()
        let importer = MockProgressImporter(sync: sync)
        let library = SampleBooks.downloaded
        let source = try #require(try await importer.locateSourceFolder())
        let preview = try await importer.preview(folder: source, library: library, localProgress: [:])
        let match = try #require(preview.matches.first)
        #expect(!match.localIsNewer)
        #expect(await importer.apply([.init(match: match, sourceName: preview.sourceName)]).map(\.outcome) == [.skipped])

        var unkeyed = match
        unkeyed.book.key = nil
        let failed = await importer.apply([.init(match: unkeyed, sourceName: preview.sourceName)])
        #expect(failed == [.init(bookID: unkeyed.id, outcome: .failed(message: ProgressImportError.missingBookKey.localizedDescription))])
    }
}
