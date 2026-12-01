import Core
import Foundation
import NextcloudKit

struct DAVPath: Hashable, Sendable {
    let components: [String]

    init(_ path: String) throws {
        if path == "/" {
            components = []
            return
        }
        let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard path.hasPrefix("/"), parts.allSatisfy(Self.isValidComponent) else {
            throw CloudError.notFound(path: path)
        }
        components = parts
    }

    private init(components: [String]) {
        self.components = components
    }

    var value: String { "/" + components.joined(separator: "/") }
    var parent: Self { Self(components: Array(components.dropLast())) }

    var ancestors: [Self] {
        components.indices.map { Self(components: Array(components.prefix($0 + 1))) }
    }

    func isAtOrUnder(_ folder: DAVPath) -> Bool {
        components.starts(with: folder.components)
    }

    func isSyncJSON(in folder: DAVPath) -> Bool {
        components.count > folder.components.count && isAtOrUnder(folder)
            && components.last?.hasSuffix(".json") == true
    }

    static func isValidComponent(_ component: String) -> Bool {
        !component.isEmpty && component != "." && component != ".."
            && !component.contains("/") && !component.contains("\\")
            && component.rangeOfCharacter(from: .controlCharacters) == nil
    }
}

struct DAVRoot: Sendable {
    let server: URL
    let userID: String

    private var rootComponents: [String] {
        server.path(percentEncoded: false).split(separator: "/").map(String.init)
            + ["remote.php", "dav", "files", userID]
    }

    func sdkURL(_ path: DAVPath, isFolder: Bool = false) -> String {
        let suffix = path.components.isEmpty ? "" : path.value
        return NextcloudSupport.sdkBaseURL(server) + "/remote.php/dav/files/" + userID + suffix + (isFolder ? "/" : "")
    }

    func item(_ file: NKFile, rootSentinel: String) -> CloudItem? {
        let parent = file.path.split(separator: "/").map(String.init)
        let name = file.directory && file.fileName == rootSentinel && parent.elementsEqual(rootComponents.dropLast())
            ? userID : file.fileName
        guard DAVPath.isValidComponent(name) else { return nil }
        let components = parent + [name]
        guard components.starts(with: rootComponents),
              let path = try? DAVPath("/" + components.dropFirst(rootComponents.count).joined(separator: "/")) else { return nil }

        return CloudItem(
            path: path.value,
            isFolder: file.directory,
            fileID: file.fileId.isEmpty ? nil : file.fileId,
            size: file.directory ? nil : file.size,
            modifiedAt: file.date,
            etag: file.etag.isEmpty ? nil : file.etag,
            isEndToEndEncrypted: file.e2eEncrypted
        )
    }
}
