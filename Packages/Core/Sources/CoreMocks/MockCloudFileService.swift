import Core
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// An in-memory file tree. Starts with a sample library:
///
/// ```
/// /Books/A Small Sample Book.epub
/// /Books/A Small Sample PDF.pdf
/// /Books/Notes.txt                 (not a book; should be filtered out)
/// /Private                          (end-to-end encrypted folder)
/// ```
///
/// Both sample books have a cover for `fetchCover(for:maxPixelSize:)`.
public actor MockCloudFileService: CloudFileService {
    private var tree = Tree()
    private var changesBeforeWrite: [String: Data] = [:]

    /// Simulates another device replacing this file immediately before the next write checks its condition.
    public func changeFileBeforeNextWrite(at path: String, to data: Data) {
        changesBeforeWrite[Tree.normalize(path)] = data
    }

    /// When set, every call throws this error. Use `.offline` to preview offline states.
    public var failure: CloudError?
    /// Artificial delay per call, to preview loading states.
    public var latency: Duration

    public init(latency: Duration = .zero, includeSampleLibrary: Bool = true) {
        self.latency = latency
        var tree = Tree()
        if includeSampleLibrary {
            tree.addFolder("/Books")
            if let epub = try? Data(contentsOf: SampleBooks.epubURL) {
                tree.addFile("/Books/A Small Sample Book.epub", data: epub, fileID: "101")
                tree.covers["/Books/A Small Sample Book.epub"] = SampleBooks.epubCoverPNG
            }
            if let pdf = try? Data(contentsOf: SampleBooks.pdfURL) {
                tree.addFile("/Books/A Small Sample PDF.pdf", data: pdf, fileID: "102")
                tree.covers["/Books/A Small Sample PDF.pdf"] = SampleBooks.pdfCoverPNG
            }
            tree.addFile("/Books/Notes.txt", data: Data("Not a book.".utf8))
            tree.addFolder("/Private", isEndToEndEncrypted: true)
        }
        self.tree = tree
    }

    public func setFailure(_ failure: CloudError?) { self.failure = failure }
    public func setLatency(_ latency: Duration) { self.latency = latency }

    public func addFolder(_ path: String, isEndToEndEncrypted: Bool = false) {
        tree.addFolder(path, isEndToEndEncrypted: isEndToEndEncrypted)
    }

    public func addFile(_ path: String, data: Data, fileID: String? = nil, modifiedAt: Date = .now) {
        tree.addFile(path, data: data, fileID: fileID, modifiedAt: modifiedAt)
    }

    /// Sets (or with `nil`, removes) the cover `fetchCover` returns for a file.
    public func setCover(_ imageData: Data?, for path: String) {
        tree.covers[Tree.normalize(path)] = imageData
    }

    /// Number of `fetchCover` calls, to check callers cache covers.
    public private(set) var coverFetchCount = 0

    // MARK: CloudFileService

    public func listFolder(at path: String) async throws -> [CloudItem] {
        try await simulateCall()
        let path = Tree.normalize(path)
        guard let folder = tree.nodes[path], folder.item.isFolder else { throw CloudError.notFound(path: path) }
        if folder.item.isEndToEndEncrypted { throw CloudError.endToEndEncrypted(path: path) }
        return tree.nodes.values
            .map(\.item)
            .filter { $0.path != path && Tree.parent(of: $0.path) == path }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    public func download(_ path: String, to destination: URL, progress: (@Sendable (Double) -> Void)?) async throws {
        let data = try await readFile(at: path)
        progress?(0)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: destination, options: .atomic)
        progress?(1)
    }

    public func readFile(at path: String) async throws -> Data {
        try await simulateCall()
        let path = Tree.normalize(path)
        guard let data = tree.nodes[path]?.data else { throw CloudError.notFound(path: path) }
        return data
    }

    public func readVersionedFile(at path: String) async throws -> VersionedData {
        try await simulateCall()
        let path = Tree.normalize(path)
        guard let node = tree.nodes[path], let data = node.data else { throw CloudError.notFound(path: path) }
        return VersionedData(data: data, etag: node.item.etag)
    }

    public func writeFile(_ data: Data, to path: String) async throws {
        _ = try await writeFile(data, to: path, condition: .always)
    }

    public func writeFile(_ data: Data, to path: String, condition: WriteCondition) async throws -> String? {
        try await simulateCall()
        let path = Tree.normalize(path)
        if let changed = changesBeforeWrite.removeValue(forKey: path) {
            tree.addFile(path, data: changed, fileID: tree.nodes[path]?.item.fileID)
        }
        switch condition {
        case .always: break
        case .ifMatch(let etag):
            guard tree.nodes[path]?.data != nil, tree.nodes[path]?.item.etag == etag else {
                throw CloudError.preconditionFailed(path: path)
            }
        case .ifAbsent:
            guard tree.nodes[path] == nil else { throw CloudError.preconditionFailed(path: path) }
        }
        // No suspension between checking the condition and replacing the bytes/version.
        tree.addFile(path, data: data, fileID: tree.nodes[path]?.item.fileID)
        return tree.nodes[path]?.item.etag
    }

    public func deleteItem(at path: String) async throws {
        try await simulateCall()
        let path = Tree.normalize(path)
        guard tree.nodes[path] != nil else { throw CloudError.notFound(path: path) }
        tree.nodes = tree.nodes.filter { $0.key != path && !$0.key.hasPrefix(path + "/") }
        tree.covers = tree.covers.filter { $0.key != path && !$0.key.hasPrefix(path + "/") }
    }

    /// Returns the file's cover, if one was set, downsampled to `maxPixelSize`.
    public func fetchCover(for item: CloudItem, maxPixelSize: Int) async throws -> Data? {
        coverFetchCount += 1
        try await simulateCall()
        let path = Tree.normalize(item.path)
        guard tree.nodes[path] != nil else { throw CloudError.notFound(path: path) }
        guard !item.isFolder, let cover = tree.covers[path] else { return nil }
        return CoverRenderer.downsample(cover, maxPixelSize: maxPixelSize)
    }

    // MARK: Helpers

    private func simulateCall() async throws {
        if latency > .zero { try await Task.sleep(for: latency) }
        if let failure { throw failure }
    }

}

private struct Tree {
    struct Node {
        var item: CloudItem
        var data: Data?
    }

    var nodes: [String: Node] = ["/": Node(item: CloudItem(path: "/", isFolder: true, fileID: "1"))]
    /// Cover image data by file path.
    var covers: [String: Data] = [:]
    private var nextFileID = 1000

    mutating func addFolder(_ path: String, isEndToEndEncrypted: Bool = false) {
        let path = Self.normalize(path)
        createParents(of: path)
        nodes[path] = Node(item: CloudItem(path: path, isFolder: true, fileID: makeFileID(), isEndToEndEncrypted: isEndToEndEncrypted))
    }

    mutating func addFile(_ path: String, data: Data, fileID: String? = nil, modifiedAt: Date = .now) {
        let path = Self.normalize(path)
        createParents(of: path)
        let item = CloudItem(
            path: path,
            isFolder: false,
            fileID: fileID ?? makeFileID(),
            size: Int64(data.count),
            modifiedAt: modifiedAt,
            etag: UUID().uuidString
        )
        nodes[path] = Node(item: item, data: data)
    }

    private mutating func createParents(of path: String) {
        guard path != "/" else { return }
        let parent = Self.parent(of: path)
        if nodes[parent] == nil { addFolder(parent) }
    }

    private mutating func makeFileID() -> String {
        nextFileID += 1
        return String(nextFileID)
    }

    static func normalize(_ path: String) -> String {
        "/" + path.split(separator: "/", omittingEmptySubsequences: true).joined(separator: "/")
    }

    static func parent(of path: String) -> String {
        normalize((path as NSString).deletingLastPathComponent)
    }
}

/// Draws and resizes the mock's cover images with CoreGraphics, so it works on iOS and macOS.
enum CoverRenderer {
    /// A plain 2:3 cover in one color, encoded as PNG.
    static func png(width: Int, height: Int, red: CGFloat, green: CGFloat, blue: CGFloat) -> Data {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return Data() }
        context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // A lighter band where a title would be, so the cover isn't a flat block.
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.85)
        context.fill(CGRect(x: width / 10, y: height * 6 / 10, width: width * 8 / 10, height: height / 8))
        guard let image = context.makeImage() else { return Data() }
        return encode(image)
    }

    /// Scales an image down so its longest side is at most `maxPixelSize`. Smaller images are
    /// returned as they are.
    static func downsample(_ data: Data, maxPixelSize: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        guard max(width, height) > maxPixelSize else { return data }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPixelSize, 1),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return encode(image)
    }

    private static func encode(_ image: CGImage) -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return Data() }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }
}
