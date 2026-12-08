import Core
import Foundation

struct MoonReadingPosition: Equatable, Sendable {
    enum Location: Equatable, Sendable {
        case epub(chapter: Int, split: Int, offset: Int)
        case pdf(page: Int)
    }

    let location: Location
    let percent: Double

    var format: BookFormat {
        switch location {
        case .epub: .epub
        case .pdf: .pdf
        }
    }

    init?(_ position: MoonPosition) {
        guard case let .preference(raw) = position else { return nil }
        let fields = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 2, fields[1].last == "%" else { return nil }
        let percentField = fields[1].dropLast()
        guard percentField.utf8.allSatisfy({ $0 == 46 || (48...57).contains($0) }),
              let percent = Double(percentField), (0...100).contains(percent) else { return nil }
        self.percent = percent / 100

        if let page = Self.coordinate(fields[0]), page < Int.max {
            location = .pdf(page: page)
            return
        }

        let chapterFields = fields[0].split(separator: "@", omittingEmptySubsequences: false)
        guard chapterFields.count == 2, let chapter = Self.coordinate(chapterFields[0]) else { return nil }
        let offsetFields = chapterFields[1].split(separator: "#", omittingEmptySubsequences: false)
        guard offsetFields.count == 2, let split = Self.coordinate(offsetFields[0]),
              let offset = Self.coordinate(offsetFields[1]) else { return nil }
        location = .epub(chapter: chapter, split: split, offset: offset)
    }

    private static func coordinate(_ field: Substring) -> Int? {
        guard field.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(field)
    }

    func locator(localFileURL: URL?, useEPUBChapterOffsets: Bool) -> BookLocator {
        switch location {
        case let .pdf(page):
            return BookLocator(href: "publication.pdf", type: "application/pdf",
                               locations: .init(totalProgression: percent, position: page + 1))
        case let .epub(chapter, split, offset):
            guard useEPUBChapterOffsets, split == 0, let localFileURL,
                  let resource = try? EPUBChapter.read(from: localFileURL, index: chapter),
                  let progression = resource.progression(at: offset) else {
                return BookLocator(totalProgression: percent)
            }
            return BookLocator(href: resource.href, type: resource.type,
                               locations: .init(progression: progression, totalProgression: percent))
        }
    }
}
