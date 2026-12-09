import Foundation
import SQLite3

enum BackupCatalog {
    private struct BookRow {
        let path: String
        var serverPath: String?
        var positionPath: String?
        var title: String?
        var author: String?
        var annotations: [MoonBackup.Annotation] = []
    }

    static func read(_ data: Data, includeAnnotations: Bool) throws -> [MoonBackup.Book] {
        guard data.starts(with: Data("SQLite format 3\0".utf8)) else { throw MoonBackupError.invalidCatalog }
        var data = data
        return try data.withUnsafeMutableBytes { buffer in
            var database: OpaquePointer?
            let status = sqlite3_open(":memory:", &database)
            defer { sqlite3_close(database) }
            guard status == SQLITE_OK, let database,
                  sqlite3_deserialize(database, "main", buffer.bindMemory(to: UInt8.self).baseAddress,
                                      Int64(buffer.count), Int64(buffer.count), UInt32(SQLITE_DESERIALIZE_READONLY)) == SQLITE_OK,
                  sqlite3_exec(database, "PRAGMA trusted_schema=OFF; PRAGMA query_only=ON; PRAGMA temp_store=MEMORY;",
                               nil, nil, nil) == SQLITE_OK else { throw MoonBackupError.invalidCatalog }
            sqlite3_limit(database, SQLITE_LIMIT_LENGTH, 1024 * 1024)
            return try read(database, includeAnnotations: includeAnnotations)
        }
    }

    private static func read(_ database: OpaquePointer, includeAnnotations: Bool) throws -> [MoonBackup.Book] {
        var tables = Set<String>()
        try query(database, "SELECT name FROM pragma_table_list WHERE schema = 'main' AND type = 'table'") { row in
            if let name = try text(row, 0) { tables.insert(name) }
        }
        guard tables.contains("books") || tables.contains("tmpbooks") else { throw MoonBackupError.invalidCatalog }

        // Keep exact Android paths distinct, even if Unicode-equivalent names compare equal in Swift.
        var books: [Data: BookRow] = [:]
        for table in ["books", "tmpbooks"] where tables.contains(table) {
            var columns = Set<String>()
            try query(database, "SELECT name FROM pragma_table_info('\(table)', 'main')") { row in
                if let name = try text(row, 0) { columns.insert(name.lowercased()) }
            }
            let lowerFilename = columns.contains("lowerfilename") ? "lowerFilename" : "NULL"
            let downloadURL = columns.contains("downloadurl") ? "downloadUrl" : "NULL"
            try query(database, "SELECT filename, book, author, \(lowerFilename), \(downloadURL) FROM main.\(table) ORDER BY _id") { row in
                guard let path = try bookPath(row, 0) else { return }
                let key = Data(path.utf8)
                var book = books[key] ?? BookRow(path: path)
                if book.title == nil { book.title = try text(row, 1) }
                if book.author == nil { book.author = try text(row, 2) }
                if book.positionPath == nil { book.positionPath = try bookPath(row, 3) ?? path }
                if book.serverPath == nil { book.serverPath = try serverPath(text(row, 4), phonePath: path) }
                books[key] = book
            }
        }
        if includeAnnotations, tables.contains("notes") {
            try query(database, """
                SELECT filename, book, lastChapter, lastSplitIndex, lastPosition, bookmark, note,
                       original, highlightLength, highlightColor, underline, strikethrough, time
                FROM main.notes ORDER BY _id
                """) { row in
                guard let path = try bookPath(row, 0) else { return }
                let key = Data(path.utf8)
                var book = try books[key] ?? BookRow(path: path, title: text(row, 1))
                book.annotations.append(try .init(
                    position: .annotation(chapter: integer(row, 2), splitIndex: integer(row, 3), offset: integer(row, 4)),
                    bookmark: text(row, 5), note: text(row, 6), highlightedText: text(row, 7),
                    highlightLength: integer(row, 8), highlightColor: integer(row, 9),
                    underline: (integer(row, 10) ?? 0) != 0, strikethrough: (integer(row, 11) ?? 0) != 0,
                    timestamp: integer(row, 12)
                ))
                books[key] = book
            }
        }

        return books.values.sorted(by: { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }).map {
            .init(path: $0.path, serverPath: $0.serverPath, positionPath: $0.positionPath,
                  size: nil, title: $0.title, author: $0.author, annotations: $0.annotations)
        }
    }

    private static func serverPath(_ downloadURL: String?, phonePath: String) -> String? {
        let prefix = "[WebDav]"
        guard let downloadURL, downloadURL.hasPrefix(prefix) else { return nil }
        let raw = String(downloadURL.dropFirst(prefix.count))
        // Moon+ can save a plain path. Preserve literal percent escapes in a name
        // when it already matches the name Moon+ saved on the phone.
        let rawName = (raw as NSString).lastPathComponent
        let phoneName = (phonePath as NSString).lastPathComponent
        let decoded = raw.removingPercentEncoding ?? raw
        let decodedName = (decoded as NSString).lastPathComponent
        let hasLiteralEscape = rawName != decodedName && MoonBackup.normalized(rawName) == MoonBackup.normalized(phoneName)
        let path = hasLiteralEscape ? raw : decoded
        guard path.hasPrefix("/"), path != "/", path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") }),
            path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return path
    }

    private static func query(_ database: OpaquePointer, _ sql: String, row: (OpaquePointer) throws -> Void) throws {
        var statement: OpaquePointer?
        let status = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        guard status == SQLITE_OK, let statement else { throw MoonBackupError.invalidCatalog }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return
            case SQLITE_ROW: try row(statement)
            default: throw MoonBackupError.invalidCatalog
            }
        }
    }

    private static func bookPath(_ row: OpaquePointer, _ column: Int32) throws -> String? {
        guard let path = try text(row, column), !path.hasSuffix("/"),
              path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let name = (path as NSString).lastPathComponent
        return name.isEmpty || name == "." || name == ".." ? nil : path
    }

    private static func text(_ row: OpaquePointer, _ column: Int32) throws -> String? {
        guard sqlite3_column_type(row, column) != SQLITE_NULL else { return nil }
        guard let pointer = sqlite3_column_text(row, column),
              let text = String(bytes: UnsafeBufferPointer(start: pointer, count: Int(sqlite3_column_bytes(row, column))),
                                encoding: .utf8) else { throw MoonBackupError.invalidCatalog }
        return text.isEmpty ? nil : text
    }

    private static func integer(_ row: OpaquePointer, _ column: Int32) -> Int64? {
        guard sqlite3_column_type(row, column) == SQLITE_INTEGER else { return nil }
        return sqlite3_column_int64(row, column)
    }
}
