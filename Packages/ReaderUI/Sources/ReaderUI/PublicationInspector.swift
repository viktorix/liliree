import Foundation
@preconcurrency import ReadiumShared
import UIKit

/// What a book file says about itself, read with Readium.
public struct PublicationDetails: Sendable, Equatable {
    public var title: String?
    public var author: String?
    public var identifier: String?
    /// JPEG. The EPUB's cover image, or the first page of a PDF.
    public var coverJPEG: Data?
}

/// Reads metadata and the cover from a downloaded book, for the library.
@MainActor
public struct PublicationInspector {
    /// Covers are shown in the grid, so they don't need to be bigger than this.
    private let coverSize = CGSize(width: 600, height: 900)

    public init() {}

    public func inspect(fileAt url: URL) async -> PublicationDetails? {
        guard let publication = try? await PublicationLoader().open(fileAt: url) else { return nil }
        defer { publication.close() }
        let metadata = publication.metadata
        let authors = metadata.authors.map(\.name).filter { !$0.isEmpty }
        let cover = try? await publication.coverFitting(maxSize: coverSize).get()
        return PublicationDetails(
            title: metadata.title,
            author: authors.isEmpty ? nil : ListFormatter.localizedString(byJoining: authors),
            identifier: metadata.identifier,
            coverJPEG: cover?.jpegData(compressionQuality: 0.8)
        )
    }
}
