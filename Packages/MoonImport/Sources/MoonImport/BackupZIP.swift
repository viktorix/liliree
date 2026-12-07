import Foundation
import zlib

/// Bounded reader for the stored and Deflate ZIP members used by Moon+ backups.
struct BackupZIP {
    private struct Entry {
        let flags: UInt16
        let method: UInt16
        let crc: UInt32
        let compressedSize: Int
        let size: Int
        let offset: Int
    }

    private let data: Data
    private let directoryOffset: Int
    private let entries: [String: Entry]

    var names: [String] { Array(entries.keys) }

    init(_ data: Data) throws {
        let endSize = 22
        guard data.count >= endSize else { throw MoonBackupError.invalidArchive }
        let searchStart = max(0, data.count - endSize - Int(UInt16.max))
        let end = stride(from: data.count - endSize, through: searchStart, by: -1).first {
            data.le32($0) == 0x06054b50 && $0 + endSize + Int(data.le16($0 + 20)) == data.count
        }
        guard let end, data.le16(end + 4) == 0, data.le16(end + 6) == 0 else {
            throw MoonBackupError.invalidArchive
        }
        let count = Int(data.le16(end + 10))
        let offset = Int(data.le32(end + 16))
        guard (1...8_192).contains(count), data.le16(end + 8) == count,
              offset + Int(data.le32(end + 12)) == end else { throw MoonBackupError.invalidArchive }
        var entries: [String: Entry] = [:]
        var cursor = offset
        for _ in 0..<count {
            guard cursor + 46 <= end, data.le32(cursor) == 0x02014b50, data.le16(cursor + 34) == 0 else {
                throw MoonBackupError.invalidArchive
            }
            let nameStart = cursor + 46
            let nameEnd = nameStart + Int(data.le16(cursor + 28))
            let next = nameEnd + Int(data.le16(cursor + 30)) + Int(data.le16(cursor + 32))
            guard nameEnd > nameStart, next <= end,
                  let name = String(data: data[nameStart..<nameEnd], encoding: .utf8),
                  entries[name] == nil else { throw MoonBackupError.invalidArchive }
            entries[name] = Entry(flags: data.le16(cursor + 8), method: data.le16(cursor + 10),
                                  crc: data.le32(cursor + 16), compressedSize: Int(data.le32(cursor + 20)),
                                  size: Int(data.le32(cursor + 24)), offset: Int(data.le32(cursor + 42)))
            cursor = next
        }
        guard cursor == end else { throw MoonBackupError.invalidArchive }
        self.data = data
        self.directoryOffset = offset
        self.entries = entries
    }

    func read(_ name: String, limit: Int) throws -> Data? {
        guard let entry = entries[name] else { return nil }
        let header = entry.offset
        guard entry.size <= limit, entry.compressedSize <= limit,
              entry.flags & 0x41 == 0, entry.method == 0 || entry.method == 8,
              header + 30 <= directoryOffset, data.le32(header) == 0x04034b50,
              data.le16(header + 6) == entry.flags, data.le16(header + 8) == entry.method else {
            throw MoonBackupError.invalidArchive
        }
        let nameEnd = header + 30 + Int(data.le16(header + 26))
        let start = nameEnd + Int(data.le16(header + 28))
        let end = start + entry.compressedSize
        guard end <= directoryOffset, data[(header + 30)..<nameEnd].elementsEqual(name.utf8) else {
            throw MoonBackupError.invalidArchive
        }
        let compressed = Data(data[start..<end])
        let bytes = entry.method == 0 ? compressed : try Self.inflate(compressed, size: entry.size)
        let checksum = bytes.withUnsafeBytes {
            crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, UInt32(bytes.count))
        }
        guard bytes.count == entry.size, checksum == entry.crc else { throw MoonBackupError.invalidArchive }
        return bytes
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
