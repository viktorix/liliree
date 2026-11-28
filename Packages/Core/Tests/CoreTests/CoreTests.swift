import Core
import CoreMocks
import Foundation
import Testing

@Suite struct BookKeyTests {
    @Test func hashesKnownValue() {
        // SHA-256("abc")
        #expect(BookKey(data: Data("abc".utf8)).rawValue == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func fileHashMatchesDataHash() throws {
        let data = try Data(contentsOf: SampleBooks.pdfURL)
        #expect(try BookKey(fileAt: SampleBooks.pdfURL) == BookKey(data: data))
    }

    @Test func encodesAsPlainString() throws {
        let key = BookKey(rawValue: "ABC")
        #expect(String(decoding: try JSONEncoder().encode(key), as: UTF8.self) == "\"abc\"")
        #expect(try JSONDecoder().decode(BookKey.self, from: Data("\"abc\"".utf8)) == key)
    }
}

@Suite struct ModelTests {
    @Test func formatFromFileName() {
        #expect(BookFormat(fileName: "Book.EPUB") == .epub)
        #expect(BookFormat(fileName: "/a/b.pdf") == .pdf)
        #expect(BookFormat(fileName: "notes.txt") == nil)
    }

    @Test func locatorMatchesReadiumJSONShape() throws {
        let json = #"{"href":"OEBPS/chapter1.xhtml","locations":{"position":3,"progression":0.5,"totalProgression":0.25},"type":"application/xhtml+xml"}"#
        let locator = try BookLocator(jsonString: json)
        #expect(locator.locations.position == 3)
        #expect(try locator.jsonString() == json)
    }

    @Test func newerProgressWins() {
        let locator = BookLocator(href: "a", type: "text/html")
        let key = BookKey(rawValue: "k")
        let old = ReadingProgress(bookKey: key, locator: locator, percent: 0.1, updatedAt: .init(timeIntervalSince1970: 1), deviceName: "iPhone")
        let new = ReadingProgress(bookKey: key, locator: locator, percent: 0.2, updatedAt: .init(timeIntervalSince1970: 2), deviceName: "iPad")
        #expect(new.isNewer(than: old))
        #expect(!old.isNewer(than: new))
        #expect(old.isNewer(than: nil))
    }
}

@Suite struct StatsTests {
    let key = BookKey(rawValue: "k")
    let locator = BookLocator(href: "a", type: "text/html")

    func session(day: Int, seconds: TimeInterval, pages: Int, device: String = "A") -> ReadingSession {
        ReadingSession(
            bookKey: key, deviceID: device,
            startedAt: Date(timeIntervalSince1970: TimeInterval(day) * 86_400 + 3_600),
            activeDuration: seconds, pagesRead: pages,
            startLocator: locator, endLocator: locator
        )
    }

    @Test func sumsAcrossDevices() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let sessions = [session(day: 0, seconds: 600, pages: 10, device: "A"), session(day: 2, seconds: 1_200, pages: 10, device: "B")]
        let stats = BookStats(sessions: sessions, finishedAt: Date(timeIntervalSince1970: 2 * 86_400 + 7_200))
        #expect(stats.totalReadingTime == 1_800)
        #expect(stats.averageTimePerPage == 90)
        #expect(stats.daysToFinish(calendar: calendar) == 3)
    }

    @Test func speedUsesDefaultUntilEnoughData() {
        #expect(ReadingSpeed.averageTimePerPage(from: [session(day: 0, seconds: 100, pages: 5)]) == ReadingSpeed.defaultTimePerPage)
        let enough = [session(day: 0, seconds: 1_200, pages: 20)]
        #expect(ReadingSpeed.averageTimePerPage(from: enough) == 60)
        #expect(ReadingSpeed.timeLeft(remainingPages: 10, sessions: enough) == 600)
    }
}

@Suite struct MockTests {
    @Test func listsSampleLibrary() async throws {
        let service = MockCloudFileService()
        let items = try await service.listFolder(at: "/Books")
        #expect(items.compactMap(\.bookFormat) == [.epub, .pdf])
        let root = try await service.listFolder(at: "/")
        #expect(root.first { $0.name == "Private" }?.isEndToEndEncrypted == true)
        await #expect(throws: CloudError.endToEndEncrypted(path: "/Private")) {
            try await service.listFolder(at: "/Private")
        }
    }

    @Test func downloadedSampleHashesToSampleKey() async throws {
        let service = MockCloudFileService()
        let destination = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".epub")
        defer { try? FileManager.default.removeItem(at: destination) }
        try await service.download("/Books/A Small Sample Book.epub", to: destination)
        #expect(try BookKey(fileAt: destination) == SampleBooks.downloaded[0].key)
    }

    @Test func writesSyncFilesAndCreatesFolders() async throws {
        let service = MockCloudFileService(includeSampleLibrary: false)
        try await service.writeFile(Data("{}".utf8), to: "/.liliree/progress/abc.json")
        #expect(try await service.readFile(at: "/.liliree/progress/abc.json") == Data("{}".utf8))
        #expect(try await service.listFolder(at: "/.liliree").map(\.name) == ["progress"])
        try await service.deleteItem(at: "/.liliree")
        await #expect(throws: CloudError.self) { try await service.readFile(at: "/.liliree/progress/abc.json") }
    }

    @Test func offlineFailure() async {
        let service = MockCloudFileService()
        await service.setFailure(.offline)
        await #expect(throws: CloudError.offline) { try await service.listFolder(at: "/") }
    }

    @Test func syncKeepsNewestProgress() async throws {
        let sync = MockProgressSyncService()
        let key = BookKey(rawValue: "k")
        let locator = BookLocator(href: "a", type: "text/html")
        try await sync.save(ReadingProgress(bookKey: key, locator: locator, percent: 0.5, updatedAt: .init(timeIntervalSince1970: 2), deviceName: "iPad"))
        try await sync.save(ReadingProgress(bookKey: key, locator: locator, percent: 0.1, updatedAt: .init(timeIntervalSince1970: 1), deviceName: "iPhone"))
        #expect(try await sync.progress(for: key)?.percent == 0.5)
    }

    @Test func importerMatchesByFileName() async throws {
        let preview = try await MockProgressImporter().preview(folder: "/x", library: SampleBooks.downloaded, localProgress: [:])
        #expect(preview.matches.map(\.book.title) == ["A Small Sample Book"])
        #expect(preview.unmatched.count == 1)
    }

    @Test func loginReturnsAccountForServer() async throws {
        let login = MockCloudLoginService()
        let flow = try await login.beginLogin(serverURL: URL(string: "https://cloud.example.com")!)
        let account = try await login.completeLogin(flow)
        #expect(account.serverURL.absoluteString == "https://cloud.example.com")
        await #expect(throws: CloudError.invalidServerURL) {
            try await login.beginLogin(serverURL: URL(string: "cloud.example.com")!)
        }
    }

    @Test func errorsHavePlainLanguageMessages() {
        #expect(CloudError.endToEndEncrypted(path: "/x").localizedDescription == "This folder is end-to-end encrypted and isn't supported yet.")
    }
}
