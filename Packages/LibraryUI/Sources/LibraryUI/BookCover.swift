import Core
import ImageIO
import SwiftUI
import UIKit

/// A book's cover at its own aspect ratio, bottom-aligned in a 2:3 slot so rows line up.
/// Books without a cover (not downloaded yet, or no cover in the file) get a plain placeholder.
struct BookCover: View {
    let book: Book

    @State private var image: UIImage?

    var body: some View {
        Color.clear
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .overlay(alignment: .bottom) {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
                } else {
                    Placeholder(book: book)
                }
            }
            .task(id: book.coverURL) {
                image = nil
                guard let url = book.coverURL else { return }
                image = await CoverCache.shared.image(at: url)
            }
    }
}

private struct Placeholder: View {
    let book: Book

    var body: some View {
        RoundedRectangle(cornerRadius: 4)
            .fill(.fill.tertiary)
            .overlay {
                VStack(spacing: 8) {
                    Image(systemName: book.format == .pdf ? "doc.richtext" : "book.closed")
                        .font(.title2)
                    Text(book.title)
                        .font(.caption)
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                }
                .foregroundStyle(.secondary)
                .padding(8)
            }
    }
}

/// Decodes covers off the main thread, downsampled to grid size, and keeps them in memory.
actor CoverCache {
    static let shared = CoverCache()

    private let cache = NSCache<NSURL, UIImage>()
    /// Longest side in pixels. Covers are small in the grid; full-size covers waste memory.
    private let maxPixelSize = 600

    init() {
        cache.countLimit = 300
    }

    func image(at url: URL) async -> UIImage? {
        if let cached = cache.object(forKey: url as NSURL) { return cached }
        let maxPixelSize = maxPixelSize
        let image = await Task.detached(priority: .utility) { () -> UIImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            return UIImage(cgImage: cgImage)
        }.value
        if let image { cache.setObject(image, forKey: url as NSURL) }
        return image
    }
}
