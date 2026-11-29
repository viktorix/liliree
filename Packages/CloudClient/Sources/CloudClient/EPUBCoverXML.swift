import Foundation

enum EPUBCoverXML {
    static func packagePath(in container: Data) -> String? {
        var path: String?
        guard parse(container, start: { stack, attrs in
            if path == nil, stack == ["container", "rootfiles", "rootfile"],
               attrs["media-type"] == "application/oebps-package+xml" {
                path = attrs["full-path"]
            }
        }), let path, !path.hasPrefix("/") else { return nil }

        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        return components.allSatisfy({ DAVPath.isValidComponent(String($0)) }) ? path : nil
    }

    static func coverPath(in package: Data, packagePath: String) -> String? {
        var coverID: String?
        var coverImage: String?
        var manifest: [String: String] = [:]
        guard parse(package, start: { stack, attrs in
            if stack == ["package", "metadata", "meta"], attrs["name"] == "cover" {
                coverID = attrs["content"]
            } else if stack == ["package", "manifest", "item"],
                      let id = attrs["id"], let href = attrs["href"] {
                manifest[id] = href
                if coverImage == nil, attrs["properties"]?.split(whereSeparator: \.isWhitespace).contains("cover-image") == true {
                    coverImage = href
                }
            }
        }), let href = coverImage ?? coverID.flatMap({ manifest[$0] }) else { return nil }

        return resolve(href, from: packagePath)
    }

    private static func resolve(_ href: String, from packagePath: String) -> String? {
        guard let url = URLComponents(string: href), url.scheme == nil, url.host == nil,
              url.query == nil, !url.percentEncodedPath.hasPrefix("/") else { return nil }
        var components = packagePath.split(separator: "/").dropLast().map(String.init)
        for part in url.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false) {
            guard let name = String(part).removingPercentEncoding else { return nil }
            if name == "." { continue }
            if name == ".." {
                guard !components.isEmpty else { return nil }
                components.removeLast()
            } else {
                guard DAVPath.isValidComponent(name) else { return nil }
                components.append(name)
            }
        }
        return components.isEmpty ? nil : components.joined(separator: "/")
    }

    private static func parse(_ data: Data, start: ([String], [String: String]) -> Void) -> Bool {
        withoutActuallyEscaping(start) { start in
            let delegate = ElementReader(start: start)
            let parser = XMLParser(data: data)
            parser.shouldProcessNamespaces = true
            parser.externalEntityResolvingPolicy = .never
            parser.delegate = delegate
            return parser.parse()
        }
    }

    private final class ElementReader: NSObject, XMLParserDelegate {
        private var stack: [String] = []
        private let start: ([String], [String: String]) -> Void

        init(start: @escaping ([String], [String: String]) -> Void) {
            self.start = start
        }

        func parser(
            _ parser: XMLParser, didStartElement elementName: String,
            namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String]
        ) {
            // The relevant OCF and OPF elements are at depths 1 through 3.
            guard stack.count < 64 else {
                parser.abortParsing()
                return
            }
            stack.append(elementName)
            start(stack, attributeDict)
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            _ = stack.popLast()
        }
    }
}
