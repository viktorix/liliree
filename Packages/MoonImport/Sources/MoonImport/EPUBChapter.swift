import Foundation

struct EPUBChapter {
    let href: String
    let type: String
    let text: String

    func progression(at offset: Int) -> Double? {
        let length = text.utf16.count
        guard length > 0, (0...length).contains(offset) else { return nil }
        return min(1, Double(offset) / Double(length))
    }

    static func read(from url: URL, index: Int) throws -> EPUBChapter? {
        guard url.isFileURL else { return nil }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        let zip = try BackupZIP(file, size: size)
        guard let container = try zip.read("META-INF/container.xml", limit: 256 * 1024),
              let packagePath = EPUBXML.read(container, as: .container)?.packagePath,
              let package = try zip.read(packagePath, limit: 2 * 1024 * 1024),
              let opf = EPUBXML.read(package, as: .package),
              opf.spine.indices.contains(index),
              let id = opf.spine[index],
              let item = opf.manifest[id],
              let resource = resolve(item.href, relativeTo: packagePath),
              let chapter = try zip.read(resource.member, limit: 8 * 1024 * 1024),
              let content = EPUBXML.read(chapter, as: .chapter) else { return nil }
        return EPUBChapter(href: resource.href, type: item.type, text: content.text)
    }

    /// Readium resolves OPF resource hrefs against the OPF's location in the container.
    private static func resolve(_ href: String, relativeTo packagePath: String) -> (href: String, member: String)? {
        guard let reference = URLComponents(string: href),
              reference.scheme == nil, reference.host == nil,
              reference.query == nil, reference.fragment == nil,
              !reference.path.isEmpty, !reference.path.hasPrefix("/") else { return nil }
        var base = URLComponents()
        base.scheme = "https"
        base.host = "epub.invalid"
        base.path = "/" + packagePath
        guard let url = URL(string: reference.percentEncodedPath, relativeTo: base.url)?.absoluteURL.standardized,
              let path = URLComponents(url: url, resolvingAgainstBaseURL: true),
              path.host == base.host, path.percentEncodedPath.hasPrefix("/") else { return nil }
        let member = String(path.path.dropFirst())
        guard !member.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        return (String(path.percentEncodedPath.dropFirst()), member)
    }
}

private final class EPUBXML: NSObject, XMLParserDelegate {
    enum Document {
        case container, package, chapter
    }

    private static let blockElements: Set<String> = [
        "address", "article", "aside", "blockquote", "br", "dd", "div", "dl", "dt",
        "figcaption", "figure", "footer", "h1", "h2", "h3", "h4", "h5", "h6",
        "header", "hr", "li", "main", "nav", "ol", "p", "pre", "section", "table", "td", "th", "tr", "ul",
    ]

    private let document: Document
    private var elements: [String] = []
    private var hiddenDepth: Int?
    private var bodyDepth: Int?
    private var chapterText = ""
    private var validRoot = false
    private(set) var packagePath: String?
    private(set) var manifest: [String: (href: String, type: String)] = [:]
    private(set) var spine: [String?] = []

    var text: String { chapterText.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    private init(document: Document) {
        self.document = document
    }

    static func read(_ data: Data, as document: Document) -> EPUBXML? {
        let delegate = EPUBXML(document: document)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        guard parser.parse(), delegate.validRoot else { return nil }
        return delegate
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        elements.append(elementName)
        switch document {
        case .container:
            if elements == ["container"] { validRoot = true }
            if elements == ["container", "rootfiles", "rootfile"], packagePath == nil,
               attributes["media-type"] == "application/oebps-package+xml" {
                packagePath = attributes["full-path"]
            }
        case .package:
            if elements == ["package"] { validRoot = true }
            if elements == ["package", "manifest", "item"],
               let id = attributes["id"], let href = attributes["href"], let type = attributes["media-type"] {
                guard manifest[id] == nil else { parser.abortParsing(); return }
                manifest[id] = (href, type)
            }
            if elements == ["package", "spine", "itemref"] {
                spine.append(attributes["linear"]?.lowercased() == "no" ? nil : attributes["idref"])
            }
        case .chapter:
            if elements == ["html"] { validRoot = true }
            if elements == ["html", "body"] { bodyDepth = elements.count }
            guard bodyDepth != nil, hiddenDepth == nil else { return }
            if elementName == "script" || elementName == "style" {
                hiddenDepth = elements.count
            } else if Self.blockElements.contains(elementName) {
                chapterText.append(" ")
            }
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        if bodyDepth != nil, hiddenDepth == nil, Self.blockElements.contains(elementName) {
            chapterText.append(" ")
        }
        if hiddenDepth == elements.count { hiddenDepth = nil }
        if bodyDepth == elements.count { bodyDepth = nil }
        _ = elements.popLast()
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if bodyDepth != nil, hiddenDepth == nil { chapterText.append(string) }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        if let text = String(data: data, encoding: .utf8) {
            self.parser(parser, foundCharacters: text)
        } else {
            parser.abortParsing()
        }
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
        parser.abortParsing()
    }
}
