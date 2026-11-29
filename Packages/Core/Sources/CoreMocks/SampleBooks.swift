import Core
import Foundation

/// Bundled sample files (original text, no third-party content), for previews and tests.
public enum SampleBooks {
    /// A two-chapter EPUB 3: "A Small Sample Book" by Liliree Contributors.
    public static var epubURL: URL { resource("sample.epub") }
    /// A three-page PDF: "A Small Sample PDF".
    public static var pdfURL: URL { resource("sample.pdf") }

    /// 600×900 PNG covers the mock cloud returns from `fetchCover`. Generated, not bundled:
    /// the sample files themselves have no cover image.
    public static let epubCoverPNG = CoverRenderer.png(width: 600, height: 900, red: 0.20, green: 0.33, blue: 0.55)
    public static let pdfCoverPNG = CoverRenderer.png(width: 600, height: 900, red: 0.55, green: 0.27, blue: 0.20)

    public static let epubIdentifier = "urn:uuid:7d1c2f0e-4b8a-4c55-9a51-6c1f6b0f2a11"

    /// Library entries for the samples, already "downloaded" (pointing at the bundled files).
    public static var downloaded: [Book] {
        [
            Book(
                key: try? BookKey(fileAt: epubURL),
                source: BookSource(provider: .nextcloud, path: "/Books/A Small Sample Book.epub"),
                nextcloudFileID: "101",
                format: .epub,
                title: "A Small Sample Book",
                author: "Liliree Contributors",
                epubIdentifier: epubIdentifier,
                localFileURL: epubURL
            ),
            Book(
                key: try? BookKey(fileAt: pdfURL),
                source: BookSource(provider: .nextcloud, path: "/Books/A Small Sample PDF.pdf"),
                nextcloudFileID: "102",
                format: .pdf,
                title: "A Small Sample PDF",
                author: "Liliree Contributors",
                localFileURL: pdfURL
            ),
        ]
    }

    private static func resource(_ name: String) -> URL {
        guard let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "SampleBooks") else {
            preconditionFailure("Missing bundled sample \(name)")
        }
        return url
    }
}
