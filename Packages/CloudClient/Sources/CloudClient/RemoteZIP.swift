import Foundation
import zlib

/// An index over the remote ZIP. Reads are limited to the central directory and
/// explicitly requested local entries. Unsupported ZIP variants are cover misses.
struct RemoteZIP {
    private static let endSize = 22
    private static let maxDirectorySize = 2 * 1024 * 1024

    private let resource: HTTPRangeResource
    private let fileSize: Int
    private let etag: String?
    private let directoryOffset: Int
    private let entries: [String: Entry]

    static func open(_ resource: HTTPRangeResource) async throws -> Self {
        let last = try await resource.read(.tail(endSize))
        guard last.total > endSize else { throw CoverUnavailable.archive }
        var directory = findDirectory(in: last)
        var tailSize = endSize
        // A ZIP comment moves the end record away from the last 22 bytes. Try a
        // short suffix first so small books with a comment still need few bytes.
        for commentLimit in [256, Int(UInt16.max)] where directory == nil {
            let count = min(last.total - 1, endSize + commentLimit)
            guard count > tailSize else { break }
            let tail = try await resource.read(.tail(count), etag: last.etag)
            guard tail.total == last.total else { throw CoverUnavailable.archive }
            directory = findDirectory(in: tail)
            tailSize = count
        }
        guard let end = directory else { throw CoverUnavailable.archive }

        let central = try await resource.read(.bytes(end.offset..<(end.offset + end.size)), etag: last.etag)
        guard central.total == last.total else { throw CoverUnavailable.archive }
        let entries = try index(central.data, count: end.count)
        return Self(resource: resource, fileSize: last.total, etag: last.etag, directoryOffset: end.offset, entries: entries)
    }

    func read(_ name: String, limit: Int) async throws -> Data? {
        guard let entry = entries[name], entry.flags & 0x41 == 0, [0, 8].contains(entry.method),
              entry.uncompressedSize > 0, entry.uncompressedSize <= limit,
              entry.compressedSize > 0, entry.compressedSize <= limit else { return nil }

        let headerEnd = entry.offset + 30
        guard headerEnd <= directoryOffset else { throw CoverUnavailable.archive }
        let header = try await readBytes(entry.offset..<headerEnd)
        guard header.le32(0) == 0x04034b50, header.le16(6) == entry.flags,
              header.le16(8) == entry.method else { throw CoverUnavailable.archive }

        let nameLength = Int(header.le16(26))
        let payloadOffset = nameLength + Int(header.le16(28))
        let entryEnd = headerEnd + payloadOffset + entry.compressedSize
        guard nameLength > 0, entryEnd <= directoryOffset else { throw CoverUnavailable.archive }
        let bytes = try await readBytes(headerEnd..<entryEnd)
        guard bytes.prefix(nameLength) == Data(name.utf8) else { throw CoverUnavailable.archive }
        let compressed = bytes.subdata(in: payloadOffset..<bytes.count)
        let data: Data
        if entry.method == 0 {
            data = compressed
        } else {
            data = try Self.inflate(compressed, size: entry.uncompressedSize)
        }
        let checksum = data.withUnsafeBytes { raw in crc32(0, raw.bindMemory(to: Bytef.self).baseAddress, UInt32(data.count)) }
        guard data.count == entry.uncompressedSize, checksum == entry.crc else { throw CoverUnavailable.archive }
        return data
    }

    private func readBytes(_ bounds: Range<Int>) async throws -> Data {
        let chunk = try await resource.read(.bytes(bounds), etag: etag)
        guard chunk.total == fileSize else { throw CoverUnavailable.archive }
        return chunk.data
    }

    private struct Directory {
        let offset: Int
        let size: Int
        let count: Int
    }

    private static func findDirectory(in tail: HTTPRangeResource.Chunk) -> Directory? {
        let bytes = tail.data
        guard bytes.count >= endSize else { return nil }
        for cursor in stride(from: bytes.count - endSize, through: 0, by: -1) {
            guard bytes.le32(cursor) == 0x06054b50,
                  cursor + endSize + Int(bytes.le16(cursor + 20)) == bytes.count,
                  bytes.le16(cursor + 4) == 0, bytes.le16(cursor + 6) == 0 else { continue }
            let entryCount = bytes.le16(cursor + 10)
            let size = Int(bytes.le32(cursor + 12))
            let offset = Int(bytes.le32(cursor + 16))
            guard entryCount > 0, entryCount < UInt16.max, bytes.le16(cursor + 8) == entryCount,
                  size >= Int(entryCount) * 46, size <= maxDirectorySize,
                  offset + size == tail.offset + cursor else { continue }
            return Directory(offset: offset, size: size, count: Int(entryCount))
        }
        return nil
    }

    private struct Entry {
        let flags: UInt16
        let method: UInt16
        let crc: UInt32
        let compressedSize: Int
        let uncompressedSize: Int
        let offset: Int
    }

    private static func index(_ directory: Data, count: Int) throws -> [String: Entry] {
        var entries: [String: Entry] = [:]
        var cursor = 0
        for _ in 0..<count {
            guard cursor + 46 <= directory.count, directory.le32(cursor) == 0x02014b50 else {
                throw CoverUnavailable.archive
            }
            let nameStart = cursor + 46
            let nameEnd = nameStart + Int(directory.le16(cursor + 28))
            let next = nameEnd + Int(directory.le16(cursor + 30)) + Int(directory.le16(cursor + 32))
            guard nameEnd > nameStart, next <= directory.count, directory.le16(cursor + 34) == 0,
                  let name = String(data: directory.subdata(in: nameStart..<nameEnd), encoding: .utf8),
                  entries[name] == nil else { throw CoverUnavailable.archive }
            entries[name] = Entry(
                flags: directory.le16(cursor + 8), method: directory.le16(cursor + 10),
                crc: directory.le32(cursor + 16), compressedSize: Int(directory.le32(cursor + 20)),
                uncompressedSize: Int(directory.le32(cursor + 24)), offset: Int(directory.le32(cursor + 42))
            )
            cursor = next
        }
        guard cursor == directory.count else { throw CoverUnavailable.archive }
        return entries
    }

    private static func inflate(_ input: Data, size: Int) throws -> Data {
        var stream = z_stream()
        // ZIP compression method 8 stores raw DEFLATE, without a zlib wrapper.
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw CoverUnavailable.archive
        }
        defer { inflateEnd(&stream) }

        var output = Data(count: size + 1)
        let status = input.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { destination in
                stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = UInt32(source.count)
                stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = UInt32(destination.count)
                return zlib.inflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END, stream.total_out == size, stream.total_in == input.count else {
            throw CoverUnavailable.archive
        }
        output.removeLast()
        return output
    }
}

private extension Data {
    func le16(_ offset: Int) -> UInt16 {
        withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self)) }
    }

    func le32(_ offset: Int) -> UInt32 {
        withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }
}
