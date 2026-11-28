import Core
import Foundation
import ReadiumShared
import ReadiumStreamer

public enum ReaderError: Error, LocalizedError {
    case notDownloaded
    case unreadable(underlying: String)

    public var errorDescription: String? {
        switch self {
        case .notDownloaded:
            String(localized: "Download this book to read it.", bundle: .module)
        case .unreadable:
            String(localized: "This book couldn't be opened. The file may be damaged.", bundle: .module)
        }
    }
}

/// Opens EPUB and PDF files with Readium.
///
/// Readium's types aren't `Sendable`, so each call builds its own retriever and opener.
/// They're lightweight.
@MainActor
public struct PublicationLoader {
    public init() {}

    public func open(_ book: Book) async throws -> Publication {
        guard let url = book.localFileURL else { throw ReaderError.notDownloaded }
        return try await open(fileAt: url)
    }

    public func open(fileAt url: URL) async throws -> Publication {
        guard let fileURL = FileURL(url: url) else {
            throw ReaderError.unreadable(underlying: "Not a file URL: \(url)")
        }
        let httpClient = DefaultHTTPClient()
        let assetRetriever = AssetRetriever(httpClient: httpClient)
        let opener = PublicationOpener(
            parser: DefaultPublicationParser(
                httpClient: httpClient,
                assetRetriever: assetRetriever,
                pdfFactory: DefaultPDFDocumentFactory()
            )
        )
        let asset: Asset
        switch await assetRetriever.retrieve(url: fileURL) {
        case let .success(value): asset = value
        case let .failure(error): throw ReaderError.unreadable(underlying: String(describing: error))
        }
        switch await opener.open(asset: asset, allowUserInteraction: false) {
        case let .success(publication): return publication
        case let .failure(error): throw ReaderError.unreadable(underlying: String(describing: error))
        }
    }
}
