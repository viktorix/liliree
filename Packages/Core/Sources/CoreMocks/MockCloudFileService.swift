import Core
import Foundation

/// An in-memory file tree. Starts with a sample library:
///
/// ```
/// /Books/A Small Sample Book.epub
/// /Books/A Small Sample PDF.pdf
/// /Books/Notes.txt                 (not a book; should be filtered out)
/// /Private                          (end-to-end encrypted folder)
/// ```
public actor MockCloudFileService: CloudFileService {
    private var tree = Tree()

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
            }
            if let pdf = try? Data(contentsOf: SampleBooks.pdfURL) {
                tree.addFile("/Books/A Small Sample PDF.pdf", data: pdf, fileID: "102")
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

    public func writeFile(_ data: Data, to path: String) async throws {
        try await simulateCall()
        tree.addFile(path, data: data, fileID: tree.nodes[Tree.normalize(path)]?.item.fileID)
    }

    public func deleteItem(at path: String) async throws {
        try await simulateCall()
        let path = Tree.normalize(path)
        guard tree.nodes[path] != nil else { throw CloudError.notFound(path: path) }
        tree.nodes = tree.nodes.filter { $0.key != path && !$0.key.hasPrefix(path + "/") }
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
