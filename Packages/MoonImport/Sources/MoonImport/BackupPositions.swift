import Foundation

final class BackupPositions: NSObject, XMLParserDelegate {
    private var depth = 0
    private var key: String?
    private var value = ""
    private var invalidValue = false
    private var positions: [MoonBackup.SavedPosition] = []

    static func read(_ data: Data) throws -> [MoonBackup.SavedPosition] {
        let delegate = BackupPositions()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        guard parser.parse() else { throw MoonBackupError.invalidPositions }
        return delegate.positions
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes attributeDict: [String: String]) {
        depth += 1
        if depth == 1 && elementName != "map" {
            parser.abortParsing()
            return
        }
        if depth > 2, key != nil { invalidValue = true }
        if depth == 2, elementName == "string", let name = attributeDict["name"], name.hasPrefix("/") {
            key = name
            value = ""
            invalidValue = false
        }
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { append(string) }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard let string = String(data: CDATABlock, encoding: .utf8) else { invalidValue = true; return }
        append(string)
    }

    private func append(_ string: String) {
        guard key != nil, !invalidValue else { return }
        guard value.utf8.count + string.utf8.count <= 32_768 else {
            invalidValue = true
            return
        }
        value += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        if depth == 2, let key {
            positions.append(.init(key: key, position: .preference(invalidValue ? "" : value)))
            self.key = nil
        }
        depth -= 1
    }
}
