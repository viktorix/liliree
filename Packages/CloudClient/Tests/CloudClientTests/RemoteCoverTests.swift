import Core
import Foundation
import ImageIO
import Testing
@testable import CloudClient

@Test func cloudFileServiceDispatchesToCloudClientPreview() async throws {
    let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAAGCAIAAABrW6giAAAAEElEQVR4nGPQDdgCRwyUcgBPChyZjrue+QAAAABJRU5ErkJggg=="))
    let server = MockCoverHTTP(preview: CoverHTTPResponse(status: 200, data: png))
    let service: any CloudFileService = try makeCoverClient(server)

    let cover = try await service.fetchCover(for: book("book.pdf"), maxPixelSize: 3)

    let data = try #require(cover)
    #expect(longestSide(data) == 3)
    #expect(await server.calls == [.preview("42", 3, "source%2Detag")])
}

@Test(arguments: ["epub2", "epub3"])
func fallsBackFromPreview404ToReadingOnlyTheEPUBCover(_ fixture: String) async throws {
    let archive = try loadFixture(fixture)
    let server = MockCoverHTTP(preview: CoverHTTPResponse(status: 404), archive: archive)
    let service: any CloudFileService = try makeCoverClient(server)

    let cover = try await service.fetchCover(for: book("book.epub"), maxPixelSize: 128)

    let data = try #require(cover)
    #expect(longestSide(data) == 6)
    let calls = await server.calls
    #expect(calls.prefix(2) == [
        .preview("42", 128, "source%2Detag"),
        .range("bytes=-22", ifMatch: nil),
    ])
    #expect(calls.dropFirst(2).allSatisfy { call in
        if case .range(_, ifMatch: "\"archive\"") = call { return true }
        return false
    })
    #expect(await server.transferredBytes < archive.count / 2)
}

@Test(arguments: ["no-cover", "malformed"])
func returnsNilForEPUBWithoutAnExtractableCover(_ fixture: String) async throws {
    let server = MockCoverHTTP(preview: CoverHTTPResponse(status: 200), archive: try loadFixture(fixture))
    let client = try makeCoverClient(server)

    let cover = try await client.fetchCover(for: book("book.epub"), maxPixelSize: 128)

    #expect(cover == nil)
    #expect(await server.calls.count > 1)
}

@Test func skipsTheEPUBFallbackForPDF() async throws {
    let server = MockCoverHTTP(preview: CoverHTTPResponse(status: 204))
    let service: any CloudFileService = try makeCoverClient(server)

    #expect(try await service.fetchCover(for: book("book.pdf"), maxPixelSize: 64) == nil)
    #expect(await server.calls == [.preview("42", 64, "source%2Detag")])
}

@Test func stopsAfterOneRequestWhenTheServerIgnoresRange() async throws {
    let server = MockCoverHTTP(
        preview: CoverHTTPResponse(status: 404),
        archive: try loadFixture("epub3"),
        ignoreRange: true
    )
    let client = try makeCoverClient(server)
    var item = book("book.epub")
    item.fileID = nil

    #expect(try await client.fetchCover(for: item, maxPixelSize: 64) == nil)
    #expect(await server.calls == [.range("bytes=-22", ifMatch: nil)])
}

@Test func rejectsTruncatedRangeResponse() async throws {
    let server = MockCoverHTTP(
        preview: CoverHTTPResponse(status: 404),
        archive: try loadFixture("epub3"),
        truncateRange: true
    )
    let client = try makeCoverClient(server)
    #expect(try await client.fetchCover(for: book("book.epub"), maxPixelSize: 64) == nil)
    #expect(await server.calls.count == 2)
}

private func loadFixture(_ name: String) throws -> Data {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "epub", subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

private func longestSide(_ data: Data) -> Int? {
    guard let image = CGImageSourceCreateWithData(data as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
    return max(width, height)
}

private func book(_ fileName: String) -> CloudItem {
    CloudItem(path: "/Books/" + fileName, isFolder: false, fileID: "42", etag: "source-etag")
}

private func makeCoverClient(_ server: MockCoverHTTP) throws -> CloudClient {
    let account = CloudAccount(
        provider: .nextcloud,
        serverURL: try #require(URL(string: "https://cover.example/nextcloud")),
        loginName: "reader@example.com"
    )
    let credentials = TestCredentialStore()
    credentials.save(NextcloudCredential(userID: "account-id", appPassword: "test-app-password"), for: account)
    return try CloudClient(
        account: account, credentials: credentials,
        coverTransport: CoverTransport(
            preview: { id, size, etag in await server.requestPreview(id, size, etag) },
            range: { request, limit in try await server.requestRange(request, limit) }
        )
    )
}

private actor MockCoverHTTP {
    enum Call: Equatable {
        case preview(String, Int, String)
        case range(String, ifMatch: String?)
    }

    private let preview: CoverHTTPResponse
    private let archive: Data
    private let ignoreRange: Bool
    private let truncateRange: Bool
    private(set) var calls: [Call] = []
    private(set) var transferredBytes = 0

    init(preview: CoverHTTPResponse, archive: Data = Data(), ignoreRange: Bool = false, truncateRange: Bool = false) {
        self.preview = preview
        self.archive = archive
        self.ignoreRange = ignoreRange
        self.truncateRange = truncateRange
    }

    func requestPreview(_ fileID: String, _ size: Int, _ etag: String) -> CoverHTTPResponse {
        calls.append(.preview(fileID, size, etag))
        return preview
    }

    func requestRange(_ request: URLRequest, _ limit: Int) throws -> CoverHTTPResponse {
        #expect(request.httpMethod == "GET")
        #expect(request.url?.host() == "cover.example")
        #expect(request.url?.path().hasPrefix("/nextcloud/remote.php/dav/files/account-id/Books/") == true)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("reader@example.com:test-app-password".utf8).base64EncodedString())
        #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
        let header = try #require(request.value(forHTTPHeaderField: "Range"))
        #expect(header.hasPrefix("bytes="))
        calls.append(.range(header, ifMatch: request.value(forHTTPHeaderField: "If-Match")))
        if ignoreRange { return CoverHTTPResponse(status: 200, data: archive) }

        let bounds = header.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
        try #require(bounds.count == 2)
        let end = try #require(Int(bounds[1]))
        let range: Range<Int>
        if bounds[0].isEmpty {
            range = max(0, archive.count - end)..<archive.count
        } else {
            let start = try #require(Int(bounds[0]))
            range = start..<(end + 1)
        }
        try #require(range.upperBound <= archive.count)
        #expect(range.count <= limit)
        let data = Data(archive[range])
        transferredBytes += data.count
        return CoverHTTPResponse(
            status: 206,
            data: truncateRange ? Data(data.dropLast()) : data,
            contentRange: "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(archive.count)",
            etag: "\"archive\""
        )
    }
}
