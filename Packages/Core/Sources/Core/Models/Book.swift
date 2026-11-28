import Foundation

public enum BookFormat: String, Codable, Sendable, CaseIterable {
    case epub
    case pdf

    /// The format for a file name, by extension. `nil` for files the app doesn't read.
    public init?(fileName: String) {
        let ext = (fileName as NSString).pathExtension.lowercased()
        self.init(rawValue: ext)
    }
}

public enum BookStatus: String, Codable, Sendable {
    case reading
    case finished
}

/// Where a book's file lives.
public struct BookSource: Hashable, Codable, Sendable {
    public enum Provider: String, Codable, Sendable {
        case nextcloud
        /// Opened from another app and copied into the app ("On this device").
        case local
    }

    public var provider: Provider
    /// Path on the provider. For `nextcloud`, the path relative to the user's WebDAV root.
    /// For `local`, the path relative to the app's local books folder.
    public var path: String

    public init(provider: Provider, path: String) {
        self.provider = provider
        self.path = path
    }

    public var fileName: String { (path as NSString).lastPathComponent }
}

/// The identifiers used to find and re-link a book, in order of preference:
/// book key, Nextcloud file ID, then EPUB identifier + file name.
///
/// Stored alongside every per-book sync file, so a book can be re-linked if its hash changes.
public struct BookIdentity: Hashable, Codable, Sendable {
    public var key: BookKey?
    /// Nextcloud `oc:fileid`, when available.
    public var nextcloudFileID: String?
    /// EPUB `dc:identifier` (ISBN, UUID, ...), when available.
    public var epubIdentifier: String?
    public var fileName: String

    public init(key: BookKey?, nextcloudFileID: String? = nil, epubIdentifier: String? = nil, fileName: String) {
        self.key = key
        self.nextcloudFileID = nextcloudFileID
        self.epubIdentifier = epubIdentifier
        self.fileName = fileName
    }
}

public struct Book: Identifiable, Hashable, Codable, Sendable {
    /// Local identity for this device's library. Not synced; sync uses `key`.
    public var id: UUID
    /// `nil` until the file has been downloaded and hashed. Before that, the library
    /// tracks the book by `source` only.
    public var key: BookKey?
    public var source: BookSource
    public var nextcloudFileID: String?
    public var format: BookFormat
    public var title: String
    public var author: String?
    public var epubIdentifier: String?
    /// Cached cover image on disk.
    public var coverURL: URL?
    /// Downloaded file on disk. `nil` when not downloaded or offloaded.
    public var localFileURL: URL?
    public var status: BookStatus

    public init(
        id: UUID = UUID(),
        key: BookKey? = nil,
        source: BookSource,
        nextcloudFileID: String? = nil,
        format: BookFormat,
        title: String,
        author: String? = nil,
        epubIdentifier: String? = nil,
        coverURL: URL? = nil,
        localFileURL: URL? = nil,
        status: BookStatus = .reading
    ) {
        self.id = id
        self.key = key
        self.source = source
        self.nextcloudFileID = nextcloudFileID
        self.format = format
        self.title = title
        self.author = author
        self.epubIdentifier = epubIdentifier
        self.coverURL = coverURL
        self.localFileURL = localFileURL
        self.status = status
    }

    public var fileName: String { source.fileName }
    public var isDownloaded: Bool { localFileURL != nil }

    public var identity: BookIdentity {
        BookIdentity(key: key, nextcloudFileID: nextcloudFileID, epubIdentifier: epubIdentifier, fileName: fileName)
    }
}
