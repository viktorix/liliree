import Core
import CoreMocks
import Foundation
import XCTest
@testable import MoonImport

final class PrivateMoonSmokeTests: XCTestCase {
    func testLocalSamples() async throws {
        #if os(macOS)
        let environment = ProcessInfo.processInfo.environment
        guard environment["CI"] == nil, environment["GITHUB_ACTIONS"] == nil,
              let path = environment["LILIREE_MOON_SAMPLES"], !path.isEmpty else {
            throw XCTSkip("Set LILIREE_MOON_SAMPLES in a local macOS test process.")
        }
        do {
            try await Self.run(in: URL(fileURLWithPath: path, isDirectory: true))
        } catch {
            XCTFail("The private Moon+ smoke check could not read the samples.")
        }
        #else
        throw XCTSkip("Private Moon+ checks use the local macOS filesystem.")
        #endif
    }

    private static func run(in folder: URL) async throws {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys))
        let files = (enumerator?.allObjects as? [URL] ?? []).sorted { $0.path < $1.path }
        let epubFiles = files.filter { $0.pathExtension.lowercased() == "epub" }
        let cloud = MockCloudFileService(includeSampleLibrary: false)
        let root = "/Apps/Books/.Moon+"
        await cloud.addFolder(root + "/Cache")
        for file in files {
            let subfolder = file.deletingLastPathComponent().lastPathComponent
            let ext = file.pathExtension.lowercased()
            let limit: Int
            switch (subfolder, ext) {
            case ("Cache", "po"): limit = 4 * 1024
            case ("Backup", "mrpro"): limit = MoonImport.backupSizeLimit
            default: continue
            }
            let values = try file.resourceValues(forKeys: keys)
            guard values.isRegularFile == true, let size = values.fileSize, size <= limit else { continue }
            await cloud.addFile(
                root + "/" + subfolder + "/" + file.lastPathComponent,
                data: try Data(contentsOf: file), modifiedAt: values.contentModificationDate ?? .distantPast
            )
        }

        let importer = MoonProgressImporter(cloud: cloud, sync: MockProgressSyncService())
        let positions = try await importer.readPositions(in: root)
        let byName = Dictionary(uniqueKeysWithValues: positions.entries.map { (MoonBackup.normalized($0.fileName), $0.position) })
        let notes = try String(contentsOf: folder.appending(path: "positions.md"), encoding: .utf8)
        let observations = notes.split(whereSeparator: \.isNewline).compactMap { NoteRow($0) }
        var resolved = 0
        var matched = 0
        for (index, file) in epubFiles.enumerated() {
            let name = MoonBackup.normalized(file.lastPathComponent)
            let selected = byName[name]
            if let selected {
                if report(selected, file: file, sample: index + 1, note: nil) != nil { resolved += 1 }
            } else {
                print("Private Moon+ sample \(index + 1): no selected position")
            }
            let citedPositions = observations.filter { name.hasPrefix(MoonBackup.normalized($0.title) + ".")
                || name.hasPrefix(MoonBackup.normalized($0.title) + " ") }
            // The copied cache can have moved on since the in-app observations were recorded.
            // Verify the coordinates recorded alongside those observations as well.
            let confirmations = citedPositions.map {
                report($0.position, file: file, sample: index + 1, note: $0) == true
            }
            if !confirmations.isEmpty, confirmations.allSatisfy({ $0 }) { matched += 1 }
        }
        print("Moon+ smoke counts: \(positions.entries.count) selected, \(positions.skipped) skipped, "
              + "\(resolved) of \(epubFiles.count) sample EPUBs resolved at the selected offset, "
              + "\(matched) of \(epubFiles.count) matched all noted excerpts.")
    }

    private static func report(
        _ position: MoonReadingPosition, file: URL, sample: Int, note: NoteRow?
    ) -> Bool? {
        let label = "Private Moon+ sample \(sample) (\(note == nil ? "selected" : "recorded"))"
        guard case let .epub(index, split, offset) = position.location else {
            print("\(label): incompatible position format")
            return nil
        }
        guard split == 0, let chapter = try? EPUBChapter.read(from: file, index: index) else {
            print("\(label): chapter \(index), href and excerpt unavailable")
            return nil
        }
        let locator = position.locator(localFileURL: file, useEPUBChapterOffsets: true)
        guard locator.href == chapter.href else {
            print("\(label): chapter \(index), href \(chapter.href), excerpt unavailable at the offset")
            return nil
        }
        let text = String(decoding: chapter.text.utf16.dropFirst(offset), as: UTF16.self)
        let firstWords = text.split(whereSeparator: \.isWhitespace).prefix(8).joined(separator: " ")
        print("\(label): chapter \(index), href \(chapter.href), first words \(firstWords)")
        return note.map { normalizeWords(text).prefix($0.words.count).elementsEqual($0.words) } ?? false
    }

    private static func normalizeWords(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: \.isWhitespace).compactMap { word in
            let trimmed = word.trimmingCharacters(in: .punctuationCharacters)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    private struct NoteRow {
        let title: String
        let position: MoonReadingPosition
        let words: [String]

        init?(_ line: Substring) {
            let cells = line.dropFirst().dropLast().split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard line.first == "|", line.last == "|", cells.count == 7,
                  cells[2].caseInsensitiveCompare("EPUB") == .orderedSame, !cells[1].isEmpty,
                  let position = MoonReadingPosition(.preference(cells[3].trimmingCharacters(in: CharacterSet(charactersIn: "`"))))
            else { return nil }
            let words = Array(PrivateMoonSmokeTests.normalizeWords(cells[6]).prefix(8))
            guard !words.isEmpty else { return nil }
            self.title = cells[1]
            self.position = position
            self.words = words
        }
    }
}
