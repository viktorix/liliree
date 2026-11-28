import CryptoKit
import Foundation

/// Provider-agnostic identity of a book file: the SHA-256 of its contents, as lowercase hex.
///
/// Computed on download. It is the same on every server and device and survives renames
/// and moves, so it is the sync key for progress, markers, metadata and stats.
public struct BookKey: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue.lowercased()
    }

    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

extension BookKey {
    /// Hashes in-memory data.
    public init(data: Data) {
        self.init(digest: SHA256.hash(data: data))
    }

    /// Hashes a file on disk in chunks, so large PDFs don't need to fit in memory.
    public init(fileAt url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        self.init(digest: hasher.finalize())
    }

    private init(digest: SHA256.Digest) {
        self.init(rawValue: digest.map { String(format: "%02x", $0) }.joined())
    }
}
