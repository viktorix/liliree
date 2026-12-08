import Foundation
import zlib

/// Bounded reader for stored and Deflate ZIP members in Moon+ backups and EPUBs.
struct BackupZIP {
    private struct Entry {
        let flags: UInt16
        let method: UInt16
        let crc: UInt32
        let compressedSize: Int
        let size: Int
        let offset: Int
    }

    private let file: FileHandle
    private let directoryOffset: Int
    private let entries: [String: Entry]

    var names: [String] { Array(entries.keys) }

    /// The caller keeps the handle open for the lifetime of the archive.
    init(_ file: FileHandle, size: UInt64) throws {
        let endSize = 22
        guard size >= endSize, size <= UInt64(Int.max) else { throw MoonBackupError.invalidArchive }
        let tailSize = min(Int(size), endSize + Int(UInt16.max))
        let tailOffset = Int(size) - tailSize
        let tail = try Self.read(file, at: tailOffset, count: tailSize)
        let end = stride(from: tail.count - endSize, through: 0, by: -1).first {
            tail.le32($0) == 0x06054b50 && $0 + endSize + Int(tail.le16($0 + 20)) == tail.count
        }
        guard let end, tail.le16(end + 4) == 0, tail.le16(end + 6) == 0 else {
            throw MoonBackupError.invalidArchive
        }
        let count = Int(tail.le16(end + 10))
        let offset = Int(tail.le32(end + 16))
        let directorySize = Int(tail.le32(end + 12))
        guard (1...8_192).contains(count), tail.le16(end + 8) == count,
              directorySize <= 8 * 1024 * 1024, offset + directorySize == tailOffset + end else {
            throw MoonBackupError.invalidArchive
        }
        let data = try Self.read(file, at: offset, count: directorySize)
        var entries: [String: Entry] = [:]
        var cursor = 0
        for _ in 0..<count {
            guard cursor + 46 <= data.count, data.le32(cursor) == 0x02014b50, data.le16(cursor + 34) == 0 else {
                throw MoonBackupError.invalidArchive
            }
            let nameStart = cursor + 46
            let nameEnd = nameStart + Int(data.le16(cursor + 28))
            let next = nameEnd + Int(data.le16(cursor + 30)) + Int(data.le16(cursor + 32))
            guard nameEnd > nameStart, next <= data.count,
                  let name = String(data: data[nameStart..<nameEnd], encoding: .utf8),
                  entries[name] == nil else { throw MoonBackupError.invalidArchive }
            entries[name] = Entry(flags: data.le16(cursor + 8), method: data.le16(cursor + 10),
                                  crc: data.le32(cursor + 16), compressedSize: Int(data.le32(cursor + 20)),
                                  size: Int(data.le32(cursor + 24)), offset: Int(data.le32(cursor + 42)))
            cursor = next
        }
        guard cursor == data.count else { throw MoonBackupError.invalidArchive }
        self.file = file
        self.directoryOffset = offset
        self.entries = entries
    }

    func read(_ name: String, limit: Int) throws -> Data? {
        guard let entry = entries[name] else { return nil }
        guard entry.size <= limit, entry.compressedSize <= limit,
              entry.flags & 0x41 == 0, entry.method == 0 || entry.method == 8,
              entry.offset + 30 <= directoryOffset else { throw MoonBackupError.invalidArchive }

        let header = try Self.read(file, at: entry.offset, count: 30)
        guard header.le32(0) == 0x04034b50, header.le16(6) == entry.flags,
              header.le16(8) == entry.method else { throw MoonBackupError.invalidArchive }
        let nameStart = entry.offset + 30
        let nameSize = Int(header.le16(26))
        let start = nameStart + nameSize + Int(header.le16(28))
        guard start + entry.compressedSize <= directoryOffset, nameSize == name.utf8.count,
              try Self.read(file, at: nameStart, count: nameSize).elementsEqual(name.utf8) else {
            throw MoonBackupError.invalidArchive
        }
        let compressed = try Self.read(file, at: start, count: entry.compressedSize)
        let bytes = entry.method == 0 ? compressed : try Self.inflate(compressed, size: entry.size)
        let checksum = bytes.withUnsafeBytes {
            crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, UInt32(bytes.count))
        }
        guard bytes.count == entry.size, checksum == entry.crc else { throw MoonBackupError.invalidArchive }
        return bytes
    }

    private static func read(_ file: FileHandle, at offset: Int, count: Int) throws -> Data {
        try file.seek(toOffset: UInt64(offset))
        let data = try file.read(upToCount: count) ?? Data()
        guard data.count == count else { throw MoonBackupError.invalidArchive }
        return data
    }

    private static func inflate(_ input: Data, size: Int) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw MoonBackupError.invalidArchive
        }
        defer { inflateEnd(&stream) }
        var output = Data(count: size + 1)
        let result = input.withUnsafeBytes { source in
            output.withUnsafeMutableBytes { destination in
                stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = UInt32(source.count)
                stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = UInt32(destination.count)
                return zlib.inflate(&stream, Z_FINISH)
            }
        }
        guard result == Z_STREAM_END, stream.total_out == size, stream.total_in == input.count else {
            throw MoonBackupError.invalidArchive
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
