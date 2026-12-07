import Foundation

final class BackupPositions: NSObject, XMLParserDelegate {
    private var depth = 0
    private var key: String?
    private var value = ""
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
        if (depth == 1 && elementName != "map") || (depth > 2 && key != nil) {
            parser.abortParsing()
            return
        }
        if depth == 2, elementName == "string", let name = attributeDict["name"], name.hasPrefix("/") {
            key = name
            value = ""
        }
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { append(string, using: parser) }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard let string = String(data: CDATABlock, encoding: .utf8) else { parser.abortParsing(); return }
        append(string, using: parser)
    }

    private func append(_ string: String, using parser: XMLParser) {
        guard key != nil else { return }
        value += string
        if value.utf8.count > 32_768 { parser.abortParsing() }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        if depth == 2, let key {
            positions.append(.init(key: key, position: .preference(value)))
            self.key = nil
        }
        depth -= 1
    }
}
